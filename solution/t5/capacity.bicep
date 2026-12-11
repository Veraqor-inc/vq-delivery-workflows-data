// Template T5 "Data platform (Fabric)", landing step 0 (run ONCE per capacity by the capacity OWNER, never by the pipeline;
// design team/m13-delivery-templates.md 3.6, team/m12-customer-delivery.md 5A.4 and 10.6). Deploy it into the
// solution's DATA resource group.
//
// It creates:
//   - the Fabric capacity (F2 to start). dev and qa share one capacity paused out of hours; uat gets its own or
//     shares it during UAT windows; prod has its own, always on (design 3.6 "Cost");
//   - when pauseSchedule is on: two Logic Apps (Consumption) that suspend the capacity in the evening and resume it
//     in the morning on working days, each signed in as its own system-assigned identity (no key, no secret);
//   - a custom role "Fabric capacity pause and resume" with exactly the three Microsoft.Fabric/capacities actions the
//     schedule needs, assignable on this resource group only, assigned on THIS capacity to the two schedule
//     identities only (M12 5A.4: "Pause and resume of the capacity use a custom Azure role").
//
// Billing (Microsoft, pause and resume): a paused capacity is not charged; resuming "also resumes billing"; smoothed
// usage still pending is billed at the pause. The schedule never runs for prod (pauseSchedule is refused there).

targetScope = 'resourceGroup'

@allowed(['devqa', 'dev', 'qa', 'uat', 'prod'])
@description('Which environments run on this capacity. devqa = one capacity shared by the dev and qa workspaces.')
param capacityFor string

@minLength(3)
@maxLength(12)
param solution string

param location string = resourceGroup().location

@allowed(['F2', 'F4', 'F8', 'F16', 'F32', 'F64'])
param sku string = 'F2'

@minLength(1)
@description('Capacity administrators: user principal names or object IDs of the customer\'s people (never a deploy identity).')
param capacityAdmins array

@description('Pause out of hours. Refused for prod.')
param pauseSchedule bool = true

@description('Windows time zone of the schedule, for example "Arabian Standard Time" or "Eastern Standard Time".')
param timeZone string = 'UTC'

@minValue(0)
@maxValue(23)
param resumeHour int = 7

@minValue(0)
@maxValue(23)
param pauseHour int = 19

@description('Working days the capacity resumes on.')
param workDays array = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday']

param extraTags object = {}

var tags = union(extraTags, {
  solution: solution
  environment: capacityFor
  template: 't5'
  'managed-by': 'environment-owner'
})

// prod never pauses; json() of a non-JSON message fails the deployment with that message (ARM evaluates one branch).
var schedule = capacityFor == 'prod' && pauseSchedule ? json('refused: the ${capacityFor} capacity is always on; set pauseSchedule false') : pauseSchedule

resource capacity 'Microsoft.Fabric/capacities@2023-11-01' = {
  name: 'fc${solution}${capacityFor}'
  location: location
  tags: tags
  sku: {
    name: sku
    tier: 'Fabric'
  }
  properties: {
    administration: {
      members: capacityAdmins
    }
  }
}

// Exactly what a suspend or resume call needs, and nothing that changes the capacity's size, admins or existence.
resource pauseRole 'Microsoft.Authorization/roleDefinitions@2022-04-01' = if (schedule) {
  name: guid(resourceGroup().id, 't5-capacity-pause-resume')
  properties: {
    roleName: 'Fabric capacity pause and resume (${solution}, ${resourceGroup().name})'
    description: 'T5: read, suspend and resume a Fabric capacity. Nothing else.'
    type: 'CustomRole'
    assignableScopes: [resourceGroup().id]
    permissions: [
      {
        actions: [
          'Microsoft.Fabric/capacities/read'
          'Microsoft.Fabric/capacities/suspend/action'
          'Microsoft.Fabric/capacities/resume/action'
        ]
        notActions: []
      }
    ]
  }
}

var scheduleRuns = [
  { name: 'pause', action: 'suspend', hour: pauseHour }
  { name: 'resume', action: 'resume', hour: resumeHour }
]

resource scheduleApps 'Microsoft.Logic/workflows@2019-05-01' = [for run in scheduleRuns: if (schedule) {
  name: 'la-${solution}-${capacityFor}-capacity-${run.name}'
  location: location
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    state: 'Enabled'
    definition: {
      '$schema': 'https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#'
      contentVersion: '1.0.0.0'
      triggers: {
        schedule: {
          type: 'Recurrence'
          recurrence: {
            frequency: 'Week'
            interval: 1
            timeZone: timeZone
            schedule: {
              weekDays: run.name == 'resume' ? workDays : ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday']
              hours: [run.hour]
              minutes: [0]
            }
          }
        }
      }
      actions: {
        capacity: {
          type: 'Http'
          inputs: {
            method: 'POST'
            uri: '${environment().resourceManager}${substring(capacity.id, 1)}/${run.action}?api-version=2023-11-01'
            authentication: {
              type: 'ManagedServiceIdentity'
              audience: environment().resourceManager
            }
          }
          // A suspend of an already paused capacity (or a resume of a running one) answers 400; that is not a failure.
          runAfter: {}
        }
      }
      outputs: {}
    }
  }
}]

resource scheduleMayPause 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for (run, i) in scheduleRuns: if (schedule) {
  scope: capacity
  name: guid(capacity.id, run.name, 't5-capacity-pause-resume')
  properties: {
    principalId: scheduleApps[i]!.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: pauseRole.id
  }
}]

output capacityName string = capacity.name
output capacityId string = capacity.id
output scheduled bool = schedule
