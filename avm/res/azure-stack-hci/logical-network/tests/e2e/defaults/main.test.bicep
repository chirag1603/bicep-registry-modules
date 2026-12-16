targetScope = 'subscription'

import { preparedHciEnvironmentType } from '../../../../../../../utilities/e2e-template-assets/module-specific/azure-stack-hci/consumer.types.bicep'

metadata name = 'Using only defaults'
metadata description = 'This instance deploys the module with the minimum set of required parameters.'

@description('Optional. The name of the resource group to deploy for testing purposes.')
@maxLength(90)
param resourceGroupName string = 'dep-${namePrefix}-azurestackhci.logicalnetwork-${serviceShort}-rg'

@description('Optional. A short identifier for the kind of deployment. Should be kept short to not run into resource-name length-constraints.')
param serviceShort string = 'ashlnmin'

@description('Optional. A token to inject into the name of each resource. This value can be automatically injected by the CI.')
param namePrefix string = '#_namePrefix_#'

@description('Required. Validated persistent dependencies supplied by reserved Azure Local CI.')
param preparedHciEnvironment preparedHciEnvironmentType

var enforcedLocation = loadJsonContent(
  '../../../../../../../utilities/e2e-template-assets/module-specific/azure-stack-hci/environment.json',
  'location'
)

resource resourceGroup 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: resourceGroupName
  location: enforcedLocation
}

module testDeployment '../../../main.bicep' = {
  name: '${uniqueString(deployment().name, enforcedLocation)}-test-logicalNetwork-${serviceShort}'
  scope: resourceGroup
  params: {
    name: '${namePrefix}${serviceShort}logicalnetwork'
    customLocationResourceId: preparedHciEnvironment.customLocationResourceId
    vmSwitchName: preparedHciEnvironment.vSwitchName
  }
}
