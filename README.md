# Azure DevOps Service Hooks for Aha

One PowerShell script reconciles CSV-defined work-item webhooks using Microsoft
Entra ID Bearer authentication. It never uses PATs, deletes subscriptions, or
removes subscriptions absent from the CSV. There are no live changes during
development or offline validation.

## Prerequisites and permissions

- PowerShell **7.2+**, Azure DevOps **Services** (not on-premises Server), and
  network access to Microsoft Entra ID, Azure DevOps and the selected identity
  provider. The script does not call the Aha endpoint.
- Install [Azure CLI **2.69.0+**](https://learn.microsoft.com/en-us/cli/azure/install-azure-cli)
  and ensure `az` is on PATH. Neither `Az.Accounts`, the full `Az` module, nor
  the Azure DevOps CLI extension is required. Check the installed version:

  ```powershell
  az version
  ```

- An Azure DevOps organization connected to the identity's Entra tenant. Explicitly
  add the executing user, service principal, or managed identity to the organization
  and every target project, with an access level permitting Boards/Service Hooks.
  For application identities, use the **Enterprise applications service principal
  object ID**, not the app registration object ID. Azure subscription RBAC does
  not grant Azure DevOps access.
- Minimum execution permissions in each target project:
  - **View project-level information** and read access to work-item type metadata.
  - **View work items in this node** for the relevant area paths so work-item event
    delivery is permitted.
  - Service Hooks **View Subscriptions** (bit 1) and **Edit Subscription** (bit 2),
    including creation and changes to existing subscriptions. Grant through the
    ServiceHooks security namespace at the applicable project publisher token
    (`PublisherSecurity/<project-guid>`). Deny rules override allows.
  - **Delete Subscriptions**, **Publish Events**, work-item write access, Project
    Administrator and Project Collection Administrator are **not** required for
    this automation. Administrators may need to provision the identity/ACLs once.
    A pure dry run needs view/read access, not Edit Subscription.
- Discovery must be able to see **all** relevant subscriptions, including ones
  created by other identities. Partial visibility makes duplicate prevention
  impossible. Verify permissions with your administrator before adoption.
- Keep the subscription-owning identity active and authorized for event delivery.
  The Aha integration's own credentials and work-item write permissions are
  separate from this automation identity.

## Configuration and API mapping

Edit `service-hooks.csv`; project names, work-item types and Aha endpoints are
never embedded in the script. UTF-8, comma-separated CSV is required. Unknown
headers are rejected to catch typos. Required headers must be present even when
`AhaUrl` cells are empty.

| CSV field | Required | Azure DevOps mapping / behavior |
| --- | --- | --- |
| ProjectName | Yes | Resolves project name to `publisherInputs.projectId`; verifies project is well formed. |
| WorkItemType | Yes | A specific project work-item type, or `Any` (case-insensitive) to omit `publisherInputs.workItemType` and accept all types. Blank is invalid. Specific types are validated against the project. |
| EventType | Yes | `Created` = `workitem.created`; `Updated` = `workitem.updated`. |
| AhaUrl | Header | `consumerInputs.url`. Supply this **or** the runtime reference below, not both. Absolute HTTPS; no userinfo or fragment. |
| LinkChanges | Yes | Boolean `True`/`False`; Updated maps to string `publisherInputs.linksChanged`. Created requires False and omits the unsupported filter. |
| Enabled | Yes | Boolean `True`/`False`; `status` = `enabled` / `disabledByUser`. False creates a disabled subscription if missing; it does not skip the row. |
| AhaUrlEnvironmentVariable | No | Name of a process environment variable containing the entire webhook URL. Resolved at runtime, never sent as an API field. |
| SubscriptionId | No | Existing subscription GUID for explicit adoption or endpoint rotation. Not found/wrong project, type, event or consumer is an error, never a fallback create. |

The script validates organization-provided publisher/event/consumer/action input
descriptors and supported resource versions **before constructing each payload**.
It uses the documented `tfs` publisher, `webHooks` consumer, `httpRequest` action,
work-item resource version `1.0`, and `consumerInputs.url`. New hooks leave the
optional resource/message/detail delivery options at Azure DevOps defaults,
as Aha's setup instructions recommend. They are not sent as invented enum values
such as `all`; Azure DevOps documents the resource-detail default as All.
Existing delivery options are preserved on updates rather than managed by this
CSV. Review those settings when adopting an existing hook, especially if it
was configured with reduced or no resource details.
API version `7.1` is used for discovery, GET, POST and PUT (Replace Subscription).
Azure DevOps stores input values such as booleans as strings.

**Important: `LinkChanges=True` is a filter, not an instruction to include links.**
It includes only updates in which links were added or removed. Aha's current
instructions explicitly say to leave **Links are added or removed unchecked**.
The sample therefore uses False, unlike the example in the request. True is
supported for deliberate exceptions and reported in the result message.

### Aha setup and sensitive URLs

An Aha workspace owner must first configure the Azure DevOps integration, record
and field mappings, import/update policies, and copy its webhook URL from the
integration's **Enable** step. This script cannot infer those settings or invent
an endpoint. No Aha workspace ID or separate Aha API key is required by the
documented webhook procedure; the supplied URL is the receiver configuration.

Each Aha integration needs Created and Updated hooks where applicable, even when
another integration already targets the project. Add one row per required
project/type/event/endpoint. Different projects can share a URL, but confirm with
the Aha owner that the receiver really supports those mappings; the script
validates API compatibility, **not** receiver ownership or business semantics.

Treat the **whole webhook URL as a secret**, including path/query tokens.
Prefer the sample's environment-variable references, injected from your approved
secret store by the job runner. Do not commit real token-bearing URLs or put them
in command-line arguments. A direct `AhaUrl` is supported only for genuinely
non-sensitive endpoints. URL userinfo credentials are rejected. The script does
not implement arbitrary Basic authentication, custom headers, area/tag filters,
or Azure DevOps Server mTLS; if your receiver needs those, obtain its exact
requirements before extending the configuration.

Example runtime injection when your host already has an approved secret provider:

```powershell
# Example only: SecretManagement is not a dependency of this script.
$env:AHA_WEBHOOK_URL = Get-Secret -Name AhaWebhook -AsPlainText
```

Use the **same variable name** across rows for a shared endpoint. The current CSV
configures `agileproject` and `contosoproject` in organization `sbodhankar0209`,
with Created and Updated events for `WorkItemType=Any`: **four subscriptions**,
all enabled, with LinkChanges=False. All rows reference `AHA_WEBHOOK_URL`; no
webhook secret is stored in the CSV. Any includes current and future work-item
types, including unmapped types; Aha's integration mappings determine how those
events are handled. Use specific type names instead when filtering is required.

For initial testing without a secret-store module, paste the Aha webhook URL into
a masked prompt in your own PowerShell terminal, then run a dry run:

```powershell
$webhook = Read-Host "Paste the shared Aha webhook URL" -AsSecureString
try {
    $env:AHA_WEBHOOK_URL = [pscredential]::new('webhook', $webhook).GetNetworkCredential().Password
    .\Manage-ServiceHooks.ps1 -Organization "sbodhankar0209" -ConfigFile ".\service-hooks.csv" -WhatIf
}
finally {
    Remove-Item Env:\AHA_WEBHOOK_URL
    $webhook.Dispose()
}
```

The organization parameter is the name `sbodhankar0209`, not its full URL. Review
the preview before deliberately running without `-WhatIf`. The example removes
the environment variable afterward, so repeat the prompt for a later deployment.

## Single-command execution

Run in a dedicated `pwsh` process. Interactive login is initiated inside the
script; no separate login or manual token generation is needed.

```powershell
# Dry run: login, discovery and validation occur; no Azure DevOps writes.
.\Manage-ServiceHooks.ps1 `
    -Organization "my-ado-org" `
    -ConfigFile ".\service-hooks.csv" `
    -TenantId "<organization-tenant-guid>" `
    -WhatIf

# Deployment: interactive login; omit TenantId if tenant selection is unambiguous.
.\Manage-ServiceHooks.ps1 `
    -Organization "my-ado-org" `
    -ConfigFile ".\service-hooks.csv"
```

Unattended certificate-backed service principal (preferred outside Azure):

```powershell
.\Manage-ServiceHooks.ps1 `
    -Organization "my-ado-org" -ConfigFile ".\service-hooks.csv" `
    -Authentication ServicePrincipal -TenantId "<tenant-guid>" `
    -ClientId "<application-client-guid>" `
    -CertificateFile "C:\SecureCredentials\ado-service-principal.pem"
```

Provision an access-restricted PEM file containing the private key and appended
public certificate. Register the public certificate on the Entra application.
The file must be readable by the execution identity without an interactive
passphrase prompt, and must not be committed to this repository. Azure CLI uses
`--certificate`, so **CertificateFile replaces the former CertificateThumbprint
parameter**; Windows certificate-store thumbprints are no longer accepted.

Service principal with a runtime-injected client secret (when certificates or
managed identity are unavailable):

```powershell
# The runner injects ADO_AUTOMATION_CLIENT_SECRET from its secret store.
.\Manage-ServiceHooks.ps1 `
    -Organization "my-ado-org" -ConfigFile ".\service-hooks.csv" `
    -Authentication ServicePrincipal -TenantId "<tenant-guid>" `
    -ClientId "<application-client-guid>" `
    -ClientSecretEnvironmentVariable "ADO_AUTOMATION_CLIENT_SECRET"
```

The script does not print the secret, but Azure CLI requires passing it to
`az login --password`; it can therefore be visible to privileged process
inspection and command-line auditing. Prefer managed identity or a certificate
where that exposure is unacceptable. Never enable CLI debug tracing for a
secret-backed login.

Managed identity on a supported Azure host:

```powershell
# System-assigned identity.
.\Manage-ServiceHooks.ps1 `
    -Organization "my-ado-org" -ConfigFile ".\service-hooks.csv" `
    -Authentication ManagedIdentity

# User-assigned identity: append -ClientId "<managed-identity-client-guid>".
```

Add `-WhatIf` to any authentication mode. `-Confirm` supports explicit approval.
The script invokes `az login` internally, then `az account get-access-token` for
Azure DevOps resource `499b84ac-1321-427f-aa17-267ca6975798`. Tokens refresh before
expiry using the CLI's UTC `expires_on` timestamp and are only used as Bearer
headers. `--allow-no-subscriptions` supports identities with no Azure subscription.
Workload identity federation is not implemented.

Each run uses its own temporary `AZURE_CONFIG_DIR`, disables the Windows broker,
subscription-selection experience, CLI telemetry and CLI file logging, and does
not reuse or overwrite your normal CLI login/configuration. Original environment
settings are restored and the temporary authentication cache is deleted in
`finally`, including on a dry run or failure. Protect the host's temporary
directory: CLI caches may contain credentials during execution. If the process is
forcibly terminated, securely remove its remaining `aha-service-hooks-cli-*`
directory from the execution account's temporary folder. A cleanup failure is
reported as a fatal error. Browser SSO may still streamline interactive sign-in;
device-code instructions are relayed if the CLI falls back to that flow.

## Matching, updates and safety

- The implicit identity is **project GUID + work-item type + event + exact endpoint
  URL** (case-sensitive URL path/query). LinkChanges and Enabled are mutable
  desired settings, not part of identity. `Any` matches only subscriptions with
  an absent or empty work-item-type filter, never a type-specific subscription.
  Its payload omits the filter rather than sending the literal string `Any`.
- Switching from type-specific rows to Any does **not** disable or delete the
  old subscriptions. If those hooks were already deployed, review and manually
  disable/retire them to avoid overlapping notifications. The same overlap can
  occur if Any and specific types are configured for the same project/event/URL.
- Zero matches creates; one matches reconciles; multiple matches fail the row.
  Existing matching manual subscriptions can be adopted. Existing extra nonempty
  publisher filters or unmanaged consumer settings/credentials cause refusal,
  rather than silently broadening delivery or overwriting masked secrets.
  Benign empty settings and server-added publisher fields are preserved on PUT.
- Use `SubscriptionId` when rotating an endpoint, including a secret token or
  an environment variable's value. Without an ID, a new URL means a **new target**,
  not a safe inference that an existing endpoint should be overwritten. Project,
  work-item type and event cannot be changed through ID adoption; explicitly plan
  those migrations and manually retire old subscriptions if appropriate.
- Duplicate/conflicting CSV identities, repeated subscription IDs, and pinned/
  unpinned rows resolving to the same existing subscription are rejected for
  **all** affected rows before any write. Other valid rows continue.
- Unchanged subscriptions are `AlreadyExists`. Disabled-by-system, inactive-owner
  or probationary states differ from Enabled=True and trigger an enable attempt;
  root-cause permissions/delivery failures still require operator investigation.
- Every mutation is followed by GET verification. No writes are automatically
  retried: a timeout can follow a committed request. Affected scopes are blocked
  for the rest of that run after an uncertain write; inspect and rerun safely.
- GET transient failures use bounded retries and respect Retry-After up to five
  minutes. Projects/types are cached, and subscriptions are discovered once
  organization-wide, then updated in memory for 180+ rows without per-row
  organization scans. The documented subscriptions List API has no paging
  parameter; an unexpected continuation header stops discovery rather than
  risking duplicate creation.
- **Serialize runs per organization** in your scheduler/pipeline. Azure DevOps
  has no atomic uniqueness constraint or documented conditional update contract
  for these subscriptions. This script does not claim distributed locking or
  protect against concurrent manual edits. Ensure exclusive administration during
  reconciliation; don't run overlapping CSVs or simultaneous dry-run/deploy jobs.
- CSV validation failures are per-row where possible. Unreadable/invalid schema,
  authentication, discovery or logging failures stop initialization/writes.
  Nothing automatically deletes or cleans up hooks.

## Logging and operation

Each run creates a unique UTF-8 **JSON Lines** file in the current directory,
including dry runs. Override with `-LogFile "C:\SecureLogs\hooks-run.jsonl"`;
the parent directory must exist and the file must **not** already exist.
Local audit logging is intentional even with `-WhatIf`.

Every processed configuration records UTC Timestamp, Row (CSV record position,
header = 1), Project, WorkItemType, EventType, Action, Status, SubscriptionId and
Message. Actions are Created, Updated, AlreadyExists, Skipped, Failed.
Skipped has WhatIf/Declined status and states the proposed action. Failed rows
continue; fatal initialization is reported for every parsed row when possible.
Console output is redacted too. Raw HTTP errors, request/response bodies, access
tokens, credentials and endpoint URLs are never deliberately logged. Provider
error details are suppressed because they can echo secrets. Keep project/type
cells free of sensitive data and restrict CSV, environment, process memory and log
access. Do not enable HTTP tracing, PowerShell transcription or external
credential diagnostics in production runs.

The final summary reports Total, Processed and all five action counts, and is
also returned as a PowerShell object. Any row failure or fatal error ends with a
terminating error that includes the first redacted failure reason
(`pwsh -File` returns nonzero); successful runs return zero.
An unreadable CSV cannot produce individual row records. If the log cannot be
written, audit completeness is not guaranteed and further processing stops.

After an approved deployment, verify the hooks in Project settings > Service
hooks and exercise both an Aha-approved create and update test. This is separate
from script reconciliation: persisted subscriptions do not prove Aha delivery,
record mappings or business-level two-way sync. No test notifications are sent
by the script.

## Authoritative references

- [Service Hook event IDs and filters](https://learn.microsoft.com/en-us/azure/devops/service-hooks/events?view=azure-devops#work-item-updated)
- [Publisher metadata](https://learn.microsoft.com/en-us/rest/api/azure/devops/hooks/publishers/get?view=azure-devops-rest-7.1)
- [Consumer/action metadata](https://learn.microsoft.com/en-us/rest/api/azure/devops/hooks/consumers/get?view=azure-devops-rest-7.1)
- [List subscriptions](https://learn.microsoft.com/en-us/rest/api/azure/devops/hooks/subscriptions/list?view=azure-devops-rest-7.1)
- [Create subscription](https://learn.microsoft.com/en-us/rest/api/azure/devops/hooks/subscriptions/create?view=azure-devops-rest-7.1)
- [Replace subscription (PUT)](https://learn.microsoft.com/en-us/rest/api/azure/devops/hooks/subscriptions/replace-subscription?view=azure-devops-rest-7.1)
- [Web Hook payload settings](https://learn.microsoft.com/en-us/azure/devops/service-hooks/services/webhooks?view=azure-devops)
- [Service Hooks permission delegation](https://learn.microsoft.com/en-us/azure/devops/service-hooks/view-permission?view=azure-devops)
- [Entra service principals and managed identities](https://learn.microsoft.com/en-us/azure/devops/integrate/get-started/authentication/service-principal-managed-identity?view=azure-devops)
- [Azure CLI service-principal authentication](https://learn.microsoft.com/en-us/cli/azure/authenticate-azure-cli-service-principal)
- [Azure CLI token acquisition](https://learn.microsoft.com/en-us/cli/azure/account#az-account-get-access-token)
- [Aha setup and required webhooks](https://support.aha.io/aha-roadmaps/integrations/azure-devops/azure-devops-services-server-integration-version-2~7444659136297071617)
