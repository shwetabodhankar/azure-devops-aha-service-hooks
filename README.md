# Azure DevOps Service Hooks for Aha

Create and update Aha webhooks from a CSV. Repeated runs skip matching hooks.
Nothing is automatically deleted.

## What you need

- PowerShell **7.2+** and [Azure CLI **2.69+**](https://learn.microsoft.com/en-us/cli/azure/install-azure-cli). No Az.Accounts module or PAT.
- An [Aha integration](https://support.aha.io/aha-roadmaps/integrations/azure-devops/azure-devops-services-server-integration-version-2~7444659136297071617) already configured, with its webhook URL.
- An identity added to your Azure DevOps organization and target projects, with:
  - View project information and read work-item metadata.
  - View work items in the relevant area paths.
  - Service Hooks **View Subscriptions** and **Edit Subscription** permissions.
    It must be able to see all relevant hooks, including those created by others.
    A dry run only needs read/view permissions; delete permission is not required.

## Quick start

Run these commands in PowerShell from this folder. The script handles Azure CLI sign-in.

```powershell
# Paste the Aha URL securely; do not save it in the CSV.
$webhook = Read-Host "Aha webhook URL" -AsSecureString
$env:AHA_WEBHOOK_URL = [pscredential]::new('webhook', $webhook).GetNetworkCredential().Password
$webhook.Dispose()

# Preview without changing Azure DevOps.
.\Manage-ServiceHooks.ps1 -Organization "sbodhankar0209" -ConfigFile ".\service-hooks.csv" -WhatIf
```

Review the preview, then apply in the same terminal:

```powershell
.\Manage-ServiceHooks.ps1 -Organization "sbodhankar0209" -ConfigFile ".\service-hooks.csv"

# Clear the URL when finished.
Remove-Item Env:\AHA_WEBHOOK_URL
```

Use the organization **name**, not its full URL. Add `-TenantId "<tenant-guid>"`
if needed to select the correct Entra tenant.

## CSV configuration

[service-hooks.csv](./service-hooks.csv) currently defines **four hooks**:
Created and Updated for both `agileproject` and `contosoproject`, covering all work-item types.

| Column | What to enter |
| --- | --- |
| ProjectName | Azure DevOps project name. |
| WorkItemType | `Any` for all types, or a specific type such as `Feature`. |
| EventType | `Created` or `Updated`. |
| AhaUrl | Leave blank when using an environment variable. Use directly only for non-sensitive URLs. |
| LinkChanges | Keep `False` for Aha. `True` restricts Updated events to link changes. |
| Enabled | `True` to enable; `False` to create or maintain a disabled hook. |
| AhaUrlEnvironmentVariable | Variable containing the URL, such as `AHA_WEBHOOK_URL`. |
| SubscriptionId | Normally blank. Set an existing hook's GUID when rotating its URL. |

Keep all supplied headers. Use exactly one URL source per row.
Projects can share an endpoint by referencing the same environment variable.
`Any` includes future and unmapped work-item types too; Aha mappings control how events are handled.

## Unattended runs (optional)

Inject `AHA_WEBHOOK_URL` from your job runner's secret store, then use either:

**Managed identity** on a supported Azure host:

```powershell
.\Manage-ServiceHooks.ps1 -Organization "sbodhankar0209" -ConfigFile ".\service-hooks.csv" `
    -Authentication ManagedIdentity
# For a user-assigned identity, also pass -ClientId "<identity-client-guid>".
```

**Service principal** with a PEM file containing its private key and public certificate:

```powershell
.\Manage-ServiceHooks.ps1 -Organization "sbodhankar0209" -ConfigFile ".\service-hooks.csv" `
    -Authentication ServicePrincipal -TenantId "<tenant-guid>" -ClientId "<app-client-guid>" `
    -CertificateFile "C:\SecureCredentials\ado.pem"
```

Register the public certificate in Entra and restrict access to the private key.
Alternatively, replace `-CertificateFile` with
`-ClientSecretEnvironmentVariable "ADO_CLIENT_SECRET"` for a runtime-injected
secret. Azure CLI passes that secret as a process argument; prefer certificates
or managed identity if command-line inspection is a concern.

## Important notes

- Never commit webhook URLs containing tokens, credentials, or private keys.
- Run only one reconciliation at a time per organization.
- Switching to `Any` does not remove older type-specific hooks. Review them to avoid duplicate notifications.
- Pin `SubscriptionId` before changing a hook's URL; otherwise it is treated as a new target.
- New hooks use Azure DevOps delivery defaults. Existing delivery settings are preserved.
- CLI sign-in uses a temporary cache, removed when the script exits normally or handles an error. Forced termination may require manual cleanup.
- Verify delivery in **Project settings > Service hooks** after deployment.

## Results

Every run prints a summary and writes a redacted `service-hooks-*.jsonl` log.
Actions are `Created`, `Updated`, `AlreadyExists`, `Skipped`, or `Failed`.
Failures return a nonzero exit code and include the first failure reason.
Logs and local Copilot memories are excluded by [.gitignore](./.gitignore).
