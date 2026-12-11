#!/usr/bin/env bash
# Template T5 "Data platform (Fabric)": the deploy helper the data family's deploy.yml runs (M12 S12-25; design
# team/m13-delivery-templates.md 3.6; scope of 3 Dec 2026: Fabric only, no Power BI). It is PLATFORM code: deploy.yml
# checks it out from the platform workflow repository at the pinned commit (never from the solution repository), so a
# solution cannot change how it deploys.
#
# It runs after the deploy job has verified the release's digest and attestation and signed in to Azure as THIS
# environment's deploy identity, which is Contributor on THIS environment's Fabric workspace only. It:
#   1. reads the workspace and the last deploy's record (OneLake: <state lakehouse>/Files/_deploy/state.json);
#   2. DRIFT CHECK: refuses to deploy when any managed item was added, removed or edited in the workspace since the
#      last deploy (a direct edit by a person or an AI stops the next deploy; M12 D27);
#   3. creates or updates every item of the release through the public item-definition APIs, in dependency order
#      (lakehouse, warehouse, environment, notebook, pipeline), filling the environment's IDs into the definitions'
#      placeholders. A new warehouse is created empty and then given its tables and views with updateDefinition (the
#      path spike round 7 proved, 3 Dec 2026);
#   4. reads every item back and records what is now there (the next deploy's drift baseline);
#   5. runs the load (bronze, silver, gold, then the warehouse publish), syncs each lakehouse's SQL endpoint and runs
#      the data tests (data-tests), only where the data is synthetic (Meera's decision). Any failure fails the deploy.
# It never deletes an item: an item the release no longer has is reported for the owner to remove.
#
# Every HTTP call it makes is one of the curl lines below, listed in templates/catalogue/t5.calls.json. A bearer token
# reaches curl on stdin (-H @-), never on a command line; a long-running-operation address is followed only when it
# is on the Fabric API host or the regional Fabric operations host, so a token is never sent anywhere else.
#
# Usage: fabric-deploy.sh <items dir> ; environment: ENV_NAME, FABRIC_WORKSPACE_ID, ARTIFACT_DIGEST, RUNNER_TEMP.
# The release's data-platform.json names the lakehouse that holds the deploy record (stateLakehouse) and, under
# "fabric", the load and data-test items.
set -euo pipefail

ITEMS="${1:?items dir}"
FABRIC_API="https://api.fabric.microsoft.com/v1"
ONELAKE="https://onelake.dfs.fabric.microsoft.com"
WS="${FABRIC_WORKSPACE_ID:?}"
TMP="${RUNNER_TEMP:?}/t5"
mkdir -p "$TMP"
# Dependency order: a notebook names its lakehouse (and writes the warehouse), a pipeline its notebooks.
TYPES=(Lakehouse Warehouse Environment Notebook DataPipeline)
# Items Fabric makes by itself next to a lakehouse or warehouse; never managed, never drift.
AUTO_TYPES='["SQLEndpoint","SQLAnalyticsEndpoint"]'

uuid='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
[[ "$WS" =~ $uuid ]] || { echo "FABRIC_WORKSPACE_ID is not a workspace ID"; exit 1; }
[[ "${ENV_NAME:-}" =~ ^(dev|qa|uat|prod)$ ]] || { echo "ENV_NAME must be dev, qa, uat or prod"; exit 1; }
[[ -d "$ITEMS/fabric" ]] || { echo "the release has no fabric/ folder"; exit 1; }
config="$ITEMS/data-platform.json"
[[ -f "$config" ]] || { echo "the release has no data-platform.json"; exit 1; }
T5_STATE_LAKEHOUSE="$(jq -r '.stateLakehouse // ""' "$config")"
[[ "$T5_STATE_LAKEHOUSE" =~ ^[A-Za-z][A-Za-z0-9_]{0,99}$ ]] || { echo "data-platform.json: stateLakehouse must be a lakehouse name"; exit 1; }
[[ -d "$ITEMS/fabric/$T5_STATE_LAKEHOUSE.Lakehouse" ]] || { echo "data-platform.json: stateLakehouse is not a lakehouse of this release"; exit 1; }
# T5 deploys these item types only (no semantic models or reports: Power BI analytics is T6). Anything else is
# refused rather than silently left out.
for dir in "$ITEMS/fabric"/*/; do
  t="$(basename "$dir")"; t="${t##*.}"
  [[ " ${TYPES[*]} " == *" $t "* ]] || { echo "fabric/$(basename "$dir"): T5 does not deploy items of type $t"; exit 1; }
done

fabric_token="$(az account get-access-token --resource https://api.fabric.microsoft.com --query accessToken -o tsv)"
storage_token="$(az account get-access-token --resource https://storage.azure.com --query accessToken -o tsv)"
# Omar A3: a mask line is only meaningful inside GitHub Actions; anywhere else it would print the token.
if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then echo "::add-mask::$fabric_token"; echo "::add-mask::$storage_token"; fi
# Omar B2: in uat and prod no text a notebook wrote (job failure reasons, test results) is printed, so no data from
# those environments reaches the run log.
quiet=false; [[ "$ENV_NAME" == "uat" || "$ENV_NAME" == "prod" ]] && quiet=true
bearer() { printf 'Authorization: Bearer %s\n' "$1"; }

# A Fabric token is only ever sent to the Fabric API itself, or to the regional Fabric operations host that the API
# names in a Location header (rehearsal 24 Nov: wabi-<region>-redirect.analysis.windows.net/v1/operations/<id>).
fabric_host() {
  [[ "$1" == "$FABRIC_API/"* ]] || [[ "$1" =~ ^https://wabi-[a-z0-9-]{2,40}-redirect\.analysis\.windows\.net/v1/operations/[0-9a-f-]{36}(/result)?$ ]]
}

# fab METHOD PATH [BODY_FILE] -> body in $TMP/out.json, status code on stdout; follows a 202 to its result.
# Rehearsal 24 Nov: a POST without a body needs Content-Length: 0 (HTTP 411 otherwise).
fab() {
  local method="$1" path="$2" body="${3:-}" code loc
  if [[ -n "$body" ]]; then
    code="$(bearer "$fabric_token" | curl -sS --max-time 120 -o "$TMP/out.json" -D "$TMP/headers.txt" -w '%{http_code}' -X "$method" -H @- -H "Content-Type: application/json" --data-binary "@$body" "$FABRIC_API/$path" || echo 000)"
  else
    code="$(bearer "$fabric_token" | curl -sS --max-time 120 -o "$TMP/out.json" -D "$TMP/headers.txt" -w '%{http_code}' -X "$method" -H "Content-Length: 0" -H @- "$FABRIC_API/$path" || echo 000)"
  fi
  if [[ "$code" == "202" ]]; then
    loc="$(grep -i '^location:' "$TMP/headers.txt" | tail -1 | cut -d' ' -f2 | tr -d '\r')"
    fabric_host "$loc" || { echo "refused: a long-running operation on another host ($loc)" >&2; echo 000; return; }
    for _ in $(seq 1 120); do
      sleep 5
      code="$(bearer "$fabric_token" | curl -sS --max-time 60 -o "$TMP/out.json" -D "$TMP/headers.txt" -w '%{http_code}' -H @- "$loc" || echo 000)"
      local state; state="$(jq -r '.status // ""' "$TMP/out.json" 2>/dev/null || true)"
      if [[ "$state" == "Succeeded" ]]; then
        local result; result="$(grep -i '^location:' "$TMP/headers.txt" | tail -1 | cut -d' ' -f2 | tr -d '\r')"
        if [[ -n "$result" ]]; then
          fabric_host "$result" || { echo "refused: an operation result on another host" >&2; echo 000; return; }
          loc="$result"; continue
        fi
        echo 200; return
      fi
      [[ "$state" == "Failed" || "$state" == "Cancelled" ]] && { echo 500; return; }
      [[ "$code" == "200" && -z "$state" ]] && { echo 200; return; }
    done
    echo 504; return
  fi
  echo "$code"
}

fail_with() { { echo "$1"; jq -c '.error // .errorCode // .' "$TMP/out.json" 2>/dev/null | head -c 1500 || true; echo; } | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}" >&2; exit 1; }

# ---------------------------------------------------------------- 1. the workspace and the last deploy's record
list_items() {
  [[ "$(fab GET "workspaces/$WS/items")" == "200" ]] || fail_with "cannot list the workspace's items"
  jq --argjson auto "$AUTO_TYPES" '[.value[] | select(.type as $t | $auto | index($t) | not) | {key: "\(.displayName).\(.type)", id, type, displayName}]' "$TMP/out.json"
}
list_items > "$TMP/before.json"

state_lh_id="$(jq -r --arg n "$T5_STATE_LAKEHOUSE.Lakehouse" '.[] | select(.key == $n) | .id' "$TMP/before.json")"
state_url=""
if [[ -n "$state_lh_id" ]]; then
  state_url="$ONELAKE/$WS/$state_lh_id/Files/_deploy/state.json"
  code="$(bearer "$storage_token" | curl -sS --max-time 60 -o "$TMP/state.json" -w '%{http_code}' -H @- "$state_url" || echo 000)"
  case "$code" in
    200) ;;
    404) echo '{"items":{}}' > "$TMP/state.json" ;;
    *) echo "could not read the last deploy's record ($code)"; exit 1 ;;
  esac
else
  echo '{"items":{}}' > "$TMP/state.json"
fi

# hash_of KEY ID -> sha256 of the item's definition as Fabric returns it (sorted parts). A warehouse comes back as
# Fabric's own .sqlproj plus one .sql file per table and view (spike round 7: byte-stable read-back).
hash_of() {
  local key="$1" id="$2" type="${1##*.}" fmt=""
  case "$type" in Notebook) fmt="?format=ipynb" ;; esac
  local code; code="$(fab POST "workspaces/$WS/items/$id/getDefinition$fmt")"
  [[ "$code" == "200" ]] || fail_with "cannot read back $key ($code)"
  jq -c '[.definition.parts[] | [.path, .payload]] | sort' "$TMP/out.json" | sha256sum | cut -d' ' -f1
}

# ---------------------------------------------------------------- 2. drift check
drift=()
while read -r key id; do
  want="$(jq -r --arg k "$key" '.items[$k].sha256 // ""' "$TMP/state.json")"
  if [[ -z "$want" ]]; then drift+=("$key is in the workspace but no deploy made it"); continue; fi
  got="$(hash_of "$key" "$id")"
  [[ "$got" == "$want" ]] || drift+=("$key was changed in the workspace since the last deploy")
done < <(jq -r '.[] | "\(.key) \(.id)"' "$TMP/before.json")
while read -r key; do
  if ! jq -e --arg k "$key" 'any(.[]; .key == $k)' "$TMP/before.json" > /dev/null; then
    # The owner may remove an item a release no longer has (the deploy reports those and never deletes); removing
    # one this release still deploys is drift.
    if [[ -d "$ITEMS/fabric/$key" ]]; then drift+=("$key was removed from the workspace since the last deploy")
    else echo "$key: removed by the owner (no longer in the release)"; fi
  fi
done < <(jq -r '.items | keys[]' "$TMP/state.json")
if (( ${#drift[@]} )); then
  printf 'DRIFT: %s\n' "${drift[@]}" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
  echo "Deploy stopped: the workspace no longer matches the last deploy. The owner reviews the change; the fix goes through the repository."
  exit 1
fi
echo "Drift check: the workspace matches the last deploy ($(jq '.items | length' "$TMP/state.json") items)" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"

# ---------------------------------------------------------------- 3. create or update, in dependency order
cp "$TMP/before.json" "$TMP/now.json"
id_of() { jq -r --arg k "$1" '.[] | select(.key == $k) | .id' "$TMP/now.json"; }

# sql_endpoint LAKEHOUSE_KEY -> "<host> <endpoint id>" of the lakehouse's SQL analytics endpoint.
sql_endpoint() {
  local lid; lid="$(id_of "$1")"
  [[ "$lid" =~ $uuid ]] || { echo "$1 is not deployed before the item that uses it" >&2; exit 1; }
  for _ in $(seq 1 40); do
    [[ "$(fab GET "workspaces/$WS/lakehouses/$lid")" == "200" ]] || fail_with "cannot read $1"
    local host id st
    host="$(jq -r '.properties.sqlEndpointProperties.connectionString // ""' "$TMP/out.json")"
    id="$(jq -r '.properties.sqlEndpointProperties.id // ""' "$TMP/out.json")"
    st="$(jq -r '.properties.sqlEndpointProperties.provisioningStatus // ""' "$TMP/out.json")"
    if [[ "$st" == "Success" && "$host" =~ ^[a-z0-9-]+\.datawarehouse\.fabric\.microsoft\.com$ && "$id" =~ $uuid ]]; then echo "$host $id"; return; fi
    sleep 15
  done
  echo "the SQL endpoint of $1 was not ready in 10 minutes" >&2; exit 1
}

render() { # render ITEM_DIR KEY -> definition request body in $TMP/def.json
  local dir="$1" key="$2" type="${2##*.}"
  local parts="$TMP/parts.ndjson"; : > "$parts"
  while IFS= read -r -d '' f; do
    local rel="${f#"$dir"/}"
    [[ "$rel" == ".platform" ]] && continue
    local text; text="$(cat "$f")"
    text="${text//__VQ_WORKSPACE_ID__/$WS}"
    text="${text//__VQ_STATE_LAKEHOUSE_ID__/$(id_of "$T5_STATE_LAKEHOUSE.Lakehouse")}"
    text="${text//__VQ_STATE_LAKEHOUSE__/$T5_STATE_LAKEHOUSE}"
    while [[ "$text" =~ __VQ_ITEM_ID__([A-Za-z0-9_]+\.[A-Za-z]+)__ ]]; do
      local ref="${BASH_REMATCH[1]}" rid; rid="$(id_of "$ref")"
      [[ "$rid" =~ $uuid ]] || { echo "$key refers to $ref, which is not deployed before it"; exit 1; }
      text="${text//__VQ_ITEM_ID__${ref}__/$rid}"
    done
    while [[ "$text" =~ __VQ_SQL_ENDPOINT(_ID)?__([A-Za-z0-9_]+\.Lakehouse)__ ]]; do
      local which="${BASH_REMATCH[1]}" lref="${BASH_REMATCH[2]}" ep
      ep="$(sql_endpoint "$lref")"
      if [[ "$which" == "_ID" ]]; then text="${text//__VQ_SQL_ENDPOINT_ID__${lref}__/${ep#* }}"; else text="${text//__VQ_SQL_ENDPOINT__${lref}__/${ep%% *}}"; fi
    done
    printf '%s' "$text" | jq -Rs --arg p "$rel" '{path: $p, payload: (. | @base64), payloadType: "InlineBase64"}' >> "$parts"
  done < <(find "$dir" -type f -print0 | sort -z)
  local fmt=""; [[ "$type" == "Notebook" ]] && fmt='ipynb'
  jq -s --arg fmt "$fmt" '{definition: ({parts: .} + (if $fmt == "" then {} else {format: $fmt} end))}' "$parts" > "$TMP/def.json"
}

declare -A deployed=()
for type in "${TYPES[@]}"; do
  while IFS= read -r -d '' dir; do
    name="$(basename "$dir")"; key="$name"; display="${name%.*}"
    [[ "$display" =~ ^[A-Za-z][A-Za-z0-9_]{0,99}$ ]] || { echo "item name $display is not allowed"; exit 1; }
    render "$dir" "$key"
    id="$(id_of "$key")"
    if [[ -z "$id" && "$type" == "Warehouse" ]]; then
      # Spike round 7: a warehouse is created empty; its .sqlproj, tables and views arrive with updateDefinition next.
      jq -n --arg n "$display" --arg t "$type" '{displayName: $n, type: $t}' > "$TMP/create.json"
      code="$(fab POST "workspaces/$WS/items" "$TMP/create.json")"
      [[ "$code" =~ ^20[01]$ ]] || fail_with "creating $key failed ($code)"
      list_items > "$TMP/now.json"
      echo "created $key (empty)" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
      id="$(id_of "$key")"
      [[ "$id" =~ $uuid ]] || fail_with "$key was created but is not in the workspace's item list"
    fi
    if [[ -z "$id" ]]; then
      jq --arg n "$display" --arg t "$type" '{displayName: $n, type: $t} + .' "$TMP/def.json" > "$TMP/create.json"
      code="$(fab POST "workspaces/$WS/items" "$TMP/create.json")"
      [[ "$code" =~ ^20[01]$ ]] || fail_with "creating $key failed ($code)"
      list_items > "$TMP/now.json"
      echo "created $key" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
    else
      code="$(fab POST "workspaces/$WS/items/$id/updateDefinition" "$TMP/def.json")"
      [[ "$code" == "200" ]] || fail_with "updating $key failed ($code)"
      echo "updated $key" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
    fi
    deployed["$key"]=1
  done < <(find "$ITEMS/fabric" -mindepth 1 -maxdepth 1 -type d -name "*.$type" -print0 | sort -z)
done
while read -r key; do
  [[ -n "${deployed[$key]:-}" ]] || echo "NOT IN THIS RELEASE (left in place for the owner to remove): $key" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
done < <(jq -r '.[].key' "$TMP/now.json")

# ---------------------------------------------------------------- 4. read back and record
list_items > "$TMP/after.json"
state_lh_id="$(jq -r --arg n "$T5_STATE_LAKEHOUSE.Lakehouse" '.[] | select(.key == $n) | .id' "$TMP/after.json")"
[[ "$state_lh_id" =~ $uuid ]] || { echo "the release has no lakehouse $T5_STATE_LAKEHOUSE for the deploy record"; exit 1; }
echo '{}' > "$TMP/hashes.json"
while read -r key id; do
  h="$(hash_of "$key" "$id")"
  jq --arg k "$key" --arg id "$id" --arg h "$h" '.[$k] = {id: $id, sha256: $h}' "$TMP/hashes.json" > "$TMP/h2.json" && mv "$TMP/h2.json" "$TMP/hashes.json"
done < <(jq -r '.[] | "\(.key) \(.id)"' "$TMP/after.json")
jq -n --arg d "${ARTIFACT_DIGEST:-}" --arg e "$ENV_NAME" --arg r "${GITHUB_RUN_ID:-}" --slurpfile i "$TMP/hashes.json" \
  '{release: $d, environment: $e, run: $r, items: $i[0]}' > "$TMP/new-state.json"
state_url="$ONELAKE/$WS/$state_lh_id/Files/_deploy/state.json"
len="$(wc -c < "$TMP/new-state.json" | tr -d ' ')"
for step in "?resource=file" "?action=append&position=0" "?action=flush&position=$len"; do
  case "$step" in
    *append*) code="$(bearer "$storage_token" | curl -sS --max-time 60 -o /dev/null -w '%{http_code}' -X PATCH -H @- --data-binary "@$TMP/new-state.json" "$state_url$step" || echo 000)" ;;
    *flush*) code="$(bearer "$storage_token" | curl -sS --max-time 60 -o /dev/null -w '%{http_code}' -X PATCH -H @- --data-binary '' "$state_url$step" || echo 000)" ;;
    *) code="$(bearer "$storage_token" | curl -sS --max-time 60 -o /dev/null -w '%{http_code}' -X PUT -H @- --data-binary '' "$state_url$step" || echo 000)" ;;
  esac
  [[ "$code" =~ ^20[012]$ ]] || { echo "could not write the deploy record ($step: $code)"; exit 1; }
done
echo "Deploy record written: $(jq '.items | length' "$TMP/new-state.json") items" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"

# ---------------------------------------------------------------- 5. load, sync, test
run_job() { # run_job KEY JOBTYPE [EXECUTION_DATA_FILE]
  # Second guard (Meera's decision): solution notebooks and pipelines run only where the data is synthetic.
  if [[ "${synthetic_here:-false}" != "true" ]]; then echo "refused: $1 is solution code and $ENV_NAME does not hold synthetic data"; return 1; fi
  local key="$1" job="$2" data="${3:-}" id; id="$(jq -r --arg k "$1" '.[] | select(.key == $k) | .id' "$TMP/after.json")"
  [[ "$id" =~ $uuid ]] || { echo "$key is not deployed"; exit 1; }
  local code; code="$(bearer "$fabric_token" | curl -sS --max-time 60 -o /dev/null -D "$TMP/job-headers.txt" -w '%{http_code}' -X POST -H @- -H "Content-Type: application/json" --data-binary "@${data:-/dev/null}" "$FABRIC_API/workspaces/$WS/items/$id/jobs/instances?jobType=$job" || echo 000)"
  [[ "$code" == "202" ]] || { echo "$key: the job did not start ($code)"; exit 1; }
  local loc; loc="$(grep -i '^location:' "$TMP/job-headers.txt" | tail -1 | cut -d' ' -f2 | tr -d '\r')"
  fabric_host "$loc" || { echo "refused: a job address on another host"; exit 1; }
  for _ in $(seq 1 160); do
    sleep 15
    bearer "$fabric_token" | curl -sS --max-time 60 -o "$TMP/job.json" -H @- "$loc" || continue
    case "$(jq -r '.status // ""' "$TMP/job.json")" in
      Completed) echo "$key: completed" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"; return 0 ;;
      Failed|Cancelled|Deduped)
        if [[ "$quiet" == "true" ]]; then echo "$key: $(jq -r '.status' "$TMP/job.json") (details stay in the workspace's run history in $ENV_NAME)" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
        else echo "$key: $(jq -r '.status' "$TMP/job.json"): $(jq -c '.failureReason' "$TMP/job.json" | head -c 1500)" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"; fi
        return 1 ;;
    esac
  done
  echo "$key: did not finish in 40 minutes"; return 1
}

# Meera's decision (24 Nov, m13 3.6, Omar B3): AI-written solution notebooks and pipelines run only on synthetic data:
# dev and qa always; uat only while data-platform.json says "uatData": "synthetic" (a rehearsal or a new build).
# Otherwise uat holds the customer's data, loaded by the data owner's own schedules (readiness item load-schedule),
# and nothing runs from here. prod never loads from the pipeline.
uat_data="$(jq -r '.fabric.uatData // "real"' "$config")"
[[ "$uat_data" =~ ^(synthetic|real)$ ]] || { echo "data-platform.json: fabric.uatData must be synthetic or real"; exit 1; }
synthetic_here=false
[[ "$ENV_NAME" == "dev" || "$ENV_NAME" == "qa" || ( "$ENV_NAME" == "uat" && "$uat_data" == "synthetic" ) ]] && synthetic_here=true
if [[ "$synthetic_here" == "true" ]]; then
  for key in $(jq -r '.fabric.load[]? // empty' "$config"); do run_job "$key" "$(jq -r --arg k "$key" 'if ($k | endswith(".DataPipeline")) then "Pipeline" else "RunNotebook" end' -n)"; done
fi

# Rehearsal 24 Nov: a lakehouse's SQL analytics endpoint shows new tables only after it has synced. Sync each
# lakehouse's endpoint, so SQL readers (and cross-database queries from the warehouse) see this deploy's tables.
while read -r key; do
  ep="$(sql_endpoint "$key")"
  code="$(fab POST "workspaces/$WS/sqlEndpoints/${ep#* }/refreshMetadata")"
  [[ "$code" =~ ^20[02]$ ]] || fail_with "$key: the SQL endpoint metadata sync failed ($code)"
done < <(jq -r '.[] | select(.type == "Lakehouse") | .key' "$TMP/after.json")

if [[ "$synthetic_here" == "true" ]]; then
  failed=0
  for key in $(jq -r '.fabric.dataTests[]' "$config"); do run_job "$key" RunNotebook || failed=1; done
  (( failed == 0 )) || { echo "data-tests: FAILED" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"; exit 1; }
  echo "data-tests: passed" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
else
  echo "data-tests: solution notebooks are not run in $ENV_NAME (its data is not synthetic); the reviewed definitions were deployed and read back" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
fi
