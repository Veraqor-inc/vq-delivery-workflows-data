// Template T5 "Data platform (Fabric)", landing step 1 (run ONCE per solution per environment by the environment OWNER, never
// by the pipeline; same rules as T1's landing.bicep: Omar S12-5b, S12-5d, P2A-4; M12 S12-25 for the data identities).
// Deploy it into the solution's IDENTITY resource group.
//
// It creates, for ONE environment, the DEPLOY identity: the only identity the data family's deploy workflow signs in
// as, through ONE federated credential whose subject is checked here character for character (immutable owner and
// repository IDs, environment:<env>, job_workflow_ref = the data family's deploy.yml at a full commit SHA). After
// this, the owner makes it Contributor on THIS environment's Fabric workspace only (never Admin or Member; README
// step 3). T5 has no masking identity (no masked copy: below production the data is synthetic).
//
// The deploy identity gets no Azure role here. Its only Azure role is deploy-role.bicep on the data resource group
// (read the capacity; in dev and qa also resume it), an owner step.

targetScope = 'resourceGroup'

@allowed(['dev', 'qa', 'uat', 'prod'])
param environmentName string

@minLength(3)
@maxLength(12)
param solution string

param location string = resourceGroup().location

@description('The exact OIDC subject from the dry run for the platform deploy workflow in this repository and environment. It must equal the subject composed from the parts below.')
param deploySubject string

@minLength(1)
@maxLength(39)
@description('The solution repository\'s owner (GitHub organisation) name.')
param repositoryOwner string

@minLength(1)
@maxLength(20)
@description('The owner\'s numeric GitHub ID (immutable).')
param repositoryOwnerId string

@minLength(1)
@maxLength(100)
@description('The solution repository\'s name.')
param repositoryName string

@minLength(1)
@maxLength(20)
@description('The repository\'s numeric GitHub ID (immutable).')
param repositoryId string

@minLength(3)
@maxLength(140)
@description('owner/name of the platform workflow repository.')
param platformRepository string

@minLength(40)
@maxLength(40)
@description('The full commit SHA the solution calls the platform deploy workflow at (its job_workflow_ref).')
param platformSha string

@description('GitHub\'s token issuer.')
param deployIssuer string = 'https://token.actions.githubusercontent.com'

param extraTags object = {}

var base = '${solution}-${environmentName}'
var tags = union(extraTags, {
  solution: solution
  environment: environmentName
  template: 't5'
  'managed-by': 'environment-owner'
})

// ---------- The deploy subject, composed and checked (P2A-4; mirrors checkDeploySubject in the engine) ----------
var digits = '0123456789'
var hex = '0123456789abcdef'
var ownerChars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-'
var repoChars = '${ownerChars}._'

@description('True when value is not empty and every character of it is in allowed.')
func onlyChars(value string, allowed string) bool => !empty(value) && empty(filter(map(range(0, length(value)), i => substring(value, i, 1)), c => !contains(allowed, c)))

var platformParts = split(platformRepository, '/')
var jobWorkflowRef = '${platformRepository}/.github/workflows/deploy.yml@${platformSha}'
var expectedSubject = 'repo:${repositoryOwner}@${repositoryOwnerId}/${repositoryName}@${repositoryId}:environment:${environmentName}:job_workflow_ref:${jobWorkflowRef}'

var subjectChecks = [
  { ok: onlyChars(repositoryOwner, ownerChars), problem: 'repositoryOwner is not a GitHub owner name' }
  { ok: onlyChars(repositoryOwnerId, digits), problem: 'repositoryOwnerId is not a numeric ID' }
  { ok: onlyChars(repositoryName, repoChars), problem: 'repositoryName is not a GitHub repository name' }
  { ok: onlyChars(repositoryId, digits), problem: 'repositoryId is not a numeric ID' }
  { ok: length(platformParts) == 2 && onlyChars(first(platformParts), ownerChars) && onlyChars(last(platformParts), repoChars), problem: 'platformRepository is not owner/name' }
  { ok: onlyChars(platformSha, hex), problem: 'platformSha is not a full lower-case commit SHA' }
  { ok: deploySubject == expectedSubject, problem: 'deploySubject is not exactly the expected subject (immutable IDs, environment, platform deploy workflow at its commit)' }
]
var subjectProblems = map(filter(subjectChecks, c => !c.ok), c => c.problem)
// ARM evaluates only the branch taken: with any problem, json() of a non-JSON message fails the deployment
// before the credential exists, and the error carries the message.
var checkedSubject = empty(subjectProblems) ? deploySubject : json('deploy subject refused: ${join(subjectProblems, '; ')}')

resource deployIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-${base}-deploy'
  location: location
  tags: tags
}

resource deployCredential 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2023-01-31' = {
  parent: deployIdentity
  name: 'github-deploy-${environmentName}'
  properties: {
    issuer: deployIssuer
    subject: checkedSubject
    audiences: ['api://AzureADTokenExchange']
  }
}

output deployIdentityClientId string = deployIdentity.properties.clientId
output deployIdentityPrincipalId string = deployIdentity.properties.principalId
// For the read-back: this must be in the gate's RELEASE_GATE_DEPLOY_WORKFLOWS_DATA.
output jobWorkflowRef string = jobWorkflowRef
output deploySubject string = deployCredential.properties.subject
