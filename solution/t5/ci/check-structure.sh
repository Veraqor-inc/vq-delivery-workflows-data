#!/usr/bin/env bash
# Template T5 "Data platform (Fabric)": the STRUCTURE CHECKS of a T5 solution repository (M12 5A.4 "Tests": CI static
# checks plus the dev-workspace test run). PLATFORM code: the data family's build-and-test.yml (every pull request)
# and release.yml (every release) run it from the platform repository, never from the solution. No identity, no
# network.
#
# Fails when:
#   - data-platform.json is missing or wrong (variant, state lakehouse, load / data-test items that do not exist in
#     fabric/, uatData);
#   - a .json or .ipynb file does not parse; an item folder is not <Name>.<Type> of a supported type; a link exists;
#   - a warehouse folder holds anything but one .sqlproj and .sql object files (tables, views);
#   - a definition uses a placeholder the deploy does not know, or refers to an item the release does not have;
#   - a notebook installs packages, opens network connections, fetches credentials, runs shell commands, names a
#     workspace, host or ID directly, or keeps stored outputs; a notebook code cell does not compile (python3,
#     magics skipped);
#   - anything looks like a secret (keys, SAS, passwords, private keys, tokens), or a Power BI .pbix/.pbit is present.
# With JUNIT_OUT set, it also writes a JUnit report (the engine counts passed and failed checks from it).
set -uo pipefail

SOL="${1:?solution folder}"
# jq on Windows ends lines with CR; strip it so the same checks run on a workstation and on the runner.
jq() { command jq "$@" | tr -d '\r'; }
cd "$SOL" || exit 1
failures=(); passes=()
ok() { passes+=("$1"); }
bad() { failures+=("$1"); }

# T5 is Fabric only: no semantic models or reports (Power BI analytics is T6).
TYPES='Lakehouse|Warehouse|Environment|Notebook|DataPipeline'

# ---- links and parse
links="$(find . -path ./.git -prune -o -type l -print)"
[[ -z "$links" ]] && ok "no links" || bad "links are not allowed: $links"
while IFS= read -r -d '' f; do
  jq empty "$f" 2>/dev/null && ok "parses: $f" || bad "does not parse as JSON: $f"
done < <(find . -path ./.git -prune -o -type f \( -name '*.json' -o -name '*.ipynb' \) -print0)

# ---- data-platform.json
cfg=data-platform.json
if [[ ! -f "$cfg" ]]; then bad "data-platform.json is missing"; else
  variant="$(jq -r '.variant // ""' "$cfg")"
  [[ "$variant" == "fabric" ]] && ok "variant is fabric" || bad "data-platform.json: variant must be fabric"
  [[ -d fabric ]] && ok "the fabric folder exists" || bad "there is no fabric/ folder"
  lh="$(jq -r '.stateLakehouse // ""' "$cfg")"
  [[ -n "$lh" && -d "fabric/$lh.Lakehouse" ]] && ok "stateLakehouse exists" || bad "data-platform.json: stateLakehouse $lh is not a lakehouse in fabric/"
  for key in $(jq -r '[.fabric.load[]?, .fabric.dataTests[]?] | map(select(. != null))[]' "$cfg"); do
    [[ -d "fabric/$key" ]] && ok "exists: $key" || bad "data-platform.json names $key, which is not in fabric/"
  done
  [[ "$(jq '.fabric.dataTests | length' "$cfg")" -ge 1 ]] && ok "has data tests" || bad "data-platform.json: fabric.dataTests must name at least one notebook (data-tests)"
  [[ "$(jq -r '.fabric.uatData // "real"' "$cfg")" =~ ^(synthetic|real)$ ]] && ok "uatData" || bad "data-platform.json: fabric.uatData must be synthetic or real"
fi

# ---- Fabric items
if [[ -d fabric ]]; then
  declare -A have=()
  for d in fabric/*/; do
    n="$(basename "$d")"
    if [[ "$n" =~ ^[A-Za-z][A-Za-z0-9_]{0,99}\.($TYPES)$ ]]; then have["$n"]=1; ok "item name: $n"; else bad "fabric/$n is not <Name>.<Type> of a supported type ($TYPES)"; fi
  done
  # Warehouses (spike round 7): Fabric's own .sqlproj and one .sql file per table or view; nothing else is deployed.
  for d in fabric/*.Warehouse/; do
    [[ -d "$d" ]] || continue
    projects="$(find "$d" -maxdepth 1 -type f -name '*.sqlproj' | wc -l | tr -d ' ')"
    [[ "$projects" == "1" ]] && ok "one .sqlproj: $d" || bad "$d must hold exactly one .sqlproj at its top ($projects found)"
    others="$(find "$d" -type f ! -name '*.sql' ! -name '*.sqlproj' -print | head -3)"
    nested="$(find "$d" -mindepth 2 -type f -name '*.sqlproj' -print | head -3)"
    [[ -z "$others" && -z "$nested" ]] && ok "warehouse holds .sqlproj and .sql files only: $d" || bad "$d may hold only its .sqlproj and .sql object files: $(tr '\n' ' ' <<<"$others$nested")"
    [[ -n "$(find "$d" -type f -name '*.sql' -print -quit)" ]] && ok "warehouse has objects: $d" || bad "$d has no .sql table or view"
  done
  while IFS= read -r -d '' f; do
    while read -r ph; do
      [[ -z "$ph" ]] && continue
      case "$ph" in
        __VQ_WORKSPACE_ID__) ;;
        __VQ_ITEM_ID__*__) ref="${ph#__VQ_ITEM_ID__}"; ref="${ref%__}"; [[ -n "${have[$ref]:-}" ]] || bad "$f refers to $ref, which is not in fabric/" ;;
        __VQ_SQL_ENDPOINT__*__|__VQ_SQL_ENDPOINT_ID__*__) ref="${ph#__VQ_SQL_ENDPOINT_ID__}"; ref="${ref#__VQ_SQL_ENDPOINT__}"; ref="${ref%__}"; [[ "$ref" == *.Lakehouse && -n "${have[$ref]:-}" ]] || bad "$f: $ph does not name a lakehouse in fabric/" ;;
        *) bad "$f uses an unknown placeholder $ph" ;;
      esac
    done < <(grep -oE '__VQ_[A-Z_]+__([A-Za-z0-9_]+\.[A-Za-z]+__)?' "$f" | sort -u)
  done < <(find fabric -type f -print0)
  ok "placeholders checked"
  # Omar B3 (part): notebooks run as the deploy identity. They may not install packages, open network connections,
  # fetch credentials, run shell commands, write the deploy record, or name a workspace or host directly. Omar B10
  # (part): no stored outputs (they can carry data).
  while IFS= read -r -d '' nb; do
    code="$(jq -r '.cells[] | select(.cell_type == "code") | (if (.source | type) == "array" then .source | join("") else .source end)' "$nb")"
    hits="$(grep -nE '^[[:space:]]*[%!]|\b(pip|conda)[[:space:]]+install|\b(import|from)[[:space:]]+(requests|urllib|http\.client|socket|subprocess|paramiko|ftplib|smtplib|azure\.identity|msal)\b|getToken|get_token|credentials\.|getSecret|get_secret|_deploy/|abfss://|https?://|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' <<<"$code" | head -3 || true)"
    [[ -z "$hits" ]] && ok "notebook rules: $nb" || bad "$nb uses something a solution notebook may not (packages, network, credentials, shell, direct addresses or IDs): $(tr '\n' ' ' <<<"$hits" | head -c 200)"
    [[ "$(jq '[.cells[] | select(.cell_type == "code") | (.outputs // []) | length] | add // 0' "$nb")" == "0" ]] && ok "no stored outputs: $nb" || bad "$nb holds stored outputs (clear them; outputs can carry data)"
  done < <(find fabric -name 'notebook-content.ipynb' -print0)
  # notebook code compiles (magics and shell escapes skipped). python3 may be a Windows Store stub on a workstation:
  # only when it really runs.
  if python3 -c "pass" >/dev/null 2>&1; then
    while IFS= read -r -d '' nb; do
      tmp="$(mktemp --suffix=.py)"
      jq -r '.cells[] | select(.cell_type == "code") | (if (.source | type) == "array" then .source | join("") else .source end) + "\n"' "$nb" | grep -vE '^[[:space:]]*[%!]' > "$tmp"
      python3 -m py_compile "$tmp" 2>/dev/null && ok "compiles: $nb" || bad "a code cell does not compile: $nb"
      rm -f "$tmp"
    done < <(find fabric -name 'notebook-content.ipynb' -print0)
  fi
fi

# ---- secrets
# Omar B10: also unquoted or capitalised passwords, JWTs (Entra tokens) and Entra client secret shapes.
secrets="$(grep -rIilE 'AccountKey=|SharedAccessSignature=|[?&]sig=[A-Za-z0-9%]{20,}|-----BEGIN [A-Z ]*PRIVATE KEY-----|(password|passwd|pwd)[[:space:]]*[=:][[:space:]]*["'"'"']?[^[:space:]"'"'"'$<{][^[:space:]"'"'"']{3,}|client_?secret|eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.|[A-Za-z0-9_~.-]{3}8Q~[A-Za-z0-9_~.-]{31,}|dapi[0-9a-f]{32}|ghp_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}' --exclude-dir=.git . || true)"
[[ -z "$secrets" ]] && ok "no secrets" || bad "something that looks like a secret is in: $secrets"
pbix="$(find . -path ./.git -prune -o -type f \( -iname '*.pbix' -o -iname '*.pbit' \) -print)"
[[ -z "$pbix" ]] && ok "no .pbix files" || bad "Power BI files with embedded data are not allowed (use the item definitions): $pbix"

# ---- report
if [[ -n "${JUNIT_OUT:-}" ]]; then
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo "<testsuite name=\"t5-structure\" tests=\"$(( ${#passes[@]} + ${#failures[@]} ))\" failures=\"${#failures[@]}\">"
    for p in "${passes[@]}"; do printf '  <testcase name="%s"/>\n' "$(sed 's/&/\&amp;/g; s/</\&lt;/g; s/"/\&quot;/g' <<<"$p")"; done
    for p in "${failures[@]}"; do printf '  <testcase name="%s"><failure message="%s"/></testcase>\n' "$(sed 's/&/\&amp;/g; s/</\&lt;/g; s/"/\&quot;/g' <<<"${p:0:120}")" "$(sed 's/&/\&amp;/g; s/</\&lt;/g; s/"/\&quot;/g' <<<"$p")"; done
    echo '</testsuite>'
  } > "$JUNIT_OUT"
fi
echo "T5 structure checks: ${#passes[@]} passed, ${#failures[@]} failed"
if (( ${#failures[@]} )); then printf 'FAIL: %s\n' "${failures[@]}"; exit 1; fi
