targetScope = 'subscription'

import { preparedHciEnvironmentType } from '../../../../../../../utilities/e2e-template-assets/module-specific/azure-stack-hci/consumer.types.bicep'

metadata name = 'WAF-aligned'
metadata description = 'This instance deploys the module in alignment with the best-practices of the Azure Well-Architected Framework.'

@description('Optional. The name of the resource group to deploy for testing purposes.')
@maxLength(90)
param resourceGroupName string = 'dep-${namePrefix}-azurestackhci.logicalnetwork-${serviceShort}-rg'

@description('Optional. A short identifier for the kind of deployment. Should be kept short to not run into resource-name length-constraints.')
param serviceShort string = 'ashlnwaf'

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
    ipAllocationMethod: 'Static'
    addressPrefix: '172.20.0.0/24'
    ipPools: [
      {
        start: '172.20.0.171'
        end: '172.20.0.190'
      }
    ]
    defaultGateway: '172.20.0.1'
    dnsServers: ['172.20.0.1']
    routeName: 'default'
    vlanId: null
    tags: {
      'hidden-title': 'This is visible in the resource name'
      Environment: 'Non-Prod'
      Role: 'DeploymentValidation'
    }
  }
}
