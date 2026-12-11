// Template T5 "Data platform (Fabric)", landing step 2: the DEPLOY identity's custom Azure role (Omar S12-5c, P2A-4). Run ONCE
// per solution per environment by the environment OWNER (it needs Microsoft.Authorization rights the pipeline never
// has), into the solution's DATA resource group (the one holding the Fabric capacity), after landing.bicep.
//
// T5 deploys no Azure resources from the pipeline: the deploy workflow talks to Fabric (item-definition APIs), where
// the identity's rights are the workspace role the owner grants (README step 3).
// Its Azure role therefore only lets it see whether the capacity is running and, in dev and qa only, resume a
// capacity the schedule paused, so an approved merge out of hours still deploys. It cannot suspend, resize, delete
// or re-administer a capacity, and cannot grant anything.

targetScope = 'resourceGroup'

@allowed(['dev', 'qa', 'uat', 'prod'])
param environmentName string

@minLength(3)
@maxLength(12)
param solution string

@description('Object (principal) ID of this environment\'s deploy identity (landing.bicep output deployIdentityPrincipalId).')
param deployIdentityPrincipalId string

// test/t5-template.test.ts checks both ways against t5.calls.json.
var deployActions = [
  'Microsoft.Fabric/capacities/read'
  'Microsoft.Fabric/capacities/resume/action'
]

var deployNotActions = [
  'Microsoft.Authorization/*'
  'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/*'
  'Microsoft.Fabric/capacities/write'
  'Microsoft.Fabric/capacities/delete'
  'Microsoft.Fabric/capacities/suspend/action'
]

// uat and prod never resume a capacity from the pipeline: the owner runs those capacities.
var actions = environmentName == 'dev' || environmentName == 'qa' ? deployActions : ['Microsoft.Fabric/capacities/read']

resource deployRole 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(resourceGroup().id, solution, environmentName, 't5-deploy')
  properties: {
    roleName: 'T5 data deploy (${solution}-${environmentName})'
    description: 'T5 data deploy identity: read the Fabric capacity; dev and qa may resume it. Nothing else.'
    type: 'CustomRole'
    assignableScopes: [resourceGroup().id]
    permissions: [
      {
        actions: actions
        notActions: deployNotActions
      }
    ]
  }
}

resource deployRoleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(resourceGroup().id, deployIdentityPrincipalId, deployRole.id)
  properties: {
    principalId: deployIdentityPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: deployRole.id
  }
}

output roleName string = deployRole.properties.roleName
