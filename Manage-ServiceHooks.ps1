#requires -Version 7.2
<#
.SYNOPSIS
Reconciles CSV-defined Azure DevOps work-item webhooks without deleting subscriptions.
.EXAMPLE
.\Manage-ServiceHooks.ps1 -Organization my-org -ConfigFile .\service-hooks.csv -WhatIf
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9-]*$')][string]$Organization,
    [Parameter(Mandatory)][string]$ConfigFile,
    [ValidateSet('Interactive', 'ServicePrincipal', 'ManagedIdentity')][string]$Authentication = 'Interactive',
    [string]$TenantId,
    [string]$ClientId,
    [string]$CertificateFile,
    [string]$ClientSecretEnvironmentVariable,
    [string]$LogFile = (Join-Path $PWD ("service-hooks-{0}-{1}.jsonl" -f
        [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ'), [guid]::NewGuid().ToString('N')))
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$VerbosePreference = 'SilentlyContinue'
$DebugPreference = 'SilentlyContinue'
$script:BaseUri = "https://dev.azure.com/$Organization"
$script:AzureCliPath = ''
$script:CliConfigDirectory = ''
$script:CliEnvironment = @{}
$script:AccessToken = $null
$script:Results = [System.Collections.Generic.List[object]]::new()
$script:LogWriter = $null
$script:LogFailed = $false

function Invoke-AzureCli {
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [ValidateSet('json', 'none')][string]$Output = 'json',
        [switch]$Interactive
    )
    $PSNativeCommandUseErrorActionPreference = $false
    try {
        if ($Interactive) {
            Write-Host 'Complete Azure CLI sign-in in your browser. Device-code instructions will appear here if needed.'
            & $script:AzureCliPath @Arguments --output $Output 2>&1 | ForEach-Object {
                # Relay only the device-login instructions, never arbitrary provider output.
                if ($_.ToString() -match 'https://microsoft\.com/devicelogin.*?enter the code ([A-Z0-9-]{6,12})\b') {
                    Write-Host "Open https://microsoft.com/devicelogin and enter the code $($Matches[1])."
                }
            }
        }
        else {
            $text = & $script:AzureCliPath @Arguments --only-show-errors --output $Output 2>$null
        }
        if ($LASTEXITCODE -ne 0) { throw 'Azure CLI returned a nonzero exit code.' }
        if ($Output -eq 'json') {
            return ConvertFrom-Json -InputObject ($text -join "`n") -ErrorAction Stop
        }
    }
    catch {
        throw 'Azure CLI command failed or returned invalid JSON. Check CLI installation, identity settings and tenant access. Provider details are suppressed to protect credentials.'
    }
}

function Connect-ServiceHooksIdentity {
    if ($Authentication -eq 'ServicePrincipal') {
        if (!$TenantId -or !$ClientId -or
            ([bool]$CertificateFile -eq [bool]$ClientSecretEnvironmentVariable)) {
            throw 'ServicePrincipal requires TenantId, ClientId and exactly one of CertificateFile or ClientSecretEnvironmentVariable.'
        }
    }
    elseif ($CertificateFile -or $ClientSecretEnvironmentVariable -or
        ($Authentication -eq 'Interactive' -and $ClientId) -or
        ($Authentication -eq 'ManagedIdentity' -and $TenantId)) {
        throw 'Authentication parameters are inconsistent with the selected authentication mode. See README.md.'
    }
    try {
        $script:AzureCliPath = (Get-Command az -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    }
    catch {
        throw 'Azure CLI 2.69.0 or newer must be installed and az must be on PATH. Az.Accounts is not required.'
    }
    $configPath = Join-Path ([IO.Path]::GetTempPath()) ("aha-service-hooks-cli-" + [guid]::NewGuid().ToString('N'))
    try {
        $script:CliConfigDirectory = [IO.Directory]::CreateDirectory($configPath).FullName
        $settings = @{
            AZURE_CONFIG_DIR = $script:CliConfigDirectory
            AZURE_CORE_COLLECT_TELEMETRY = 'false'
            AZURE_CORE_ENABLE_BROKER_ON_WINDOWS = 'false'
            AZURE_CORE_LOGIN_EXPERIENCE_V2 = 'off'
            AZURE_LOGGING_ENABLE_LOG_FILE = 'false'
        }
        foreach ($name in $settings.Keys) {
            $script:CliEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
            [Environment]::SetEnvironmentVariable($name, $settings[$name], 'Process')
        }
    }
    catch {
        throw 'Could not initialize an isolated Azure CLI configuration directory.'
    }
    $version = Invoke-AzureCli -Arguments @('version')
    $parsedVersion = $null
    if (![version]::TryParse((Get-OptionalValue $version 'azure-cli'), [ref]$parsedVersion) -or
        $parsedVersion -lt [version]'2.69.0') {
        throw 'Azure CLI 2.69.0 or newer is required. Update Azure CLI before running this script.'
    }
    $arguments = @('login', '--allow-no-subscriptions')
    if ($TenantId) { $arguments += @('--tenant', $TenantId) }
    try {
        switch ($Authentication) {
            'Interactive' { }
            'ManagedIdentity' {
                $arguments += '--identity'
                if ($ClientId) { $arguments += @('--client-id', $ClientId) }
            }
            'ServicePrincipal' {
                $arguments += @('--service-principal', '--username', $ClientId)
                if ($CertificateFile) {
                    $certificate = Get-Item -LiteralPath $CertificateFile -ErrorAction Stop
                    if ($certificate.PSIsContainer -or $certificate.Extension -ine '.pem') {
                        throw 'Expected a PEM certificate file.'
                    }
                    $arguments += @('--certificate', $certificate.FullName)
                }
                else {
                    $secret = [Environment]::GetEnvironmentVariable($ClientSecretEnvironmentVariable)
                    if ([string]::IsNullOrWhiteSpace($secret)) { throw 'Missing runtime credential.' }
                    $arguments += "--password=$secret"
                }
            }
        }
        Invoke-AzureCli -Arguments $arguments -Output none -Interactive:($Authentication -eq 'Interactive')
    }
    catch {
        throw 'Entra sign-in through Azure CLI failed. Check identity parameters, runtime credentials or PEM certificate, tenant and CLI setup. Provider details are suppressed to protect credentials.'
    }
    finally {
        $secret = $null
        $arguments = $null
    }
}

function Clear-ServiceHooksCliContext {
    foreach ($name in $script:CliEnvironment.Keys) {
        $value = $script:CliEnvironment[$name]
        if ($null -eq $value) { $value = [System.Management.Automation.Language.NullString]::Value }
        [Environment]::SetEnvironmentVariable($name, $value, 'Process')
    }
    if ($script:CliConfigDirectory) {
        Remove-Item -LiteralPath $script:CliConfigDirectory -Recurse -Force -ErrorAction Stop -WhatIf:$false -Confirm:$false
    }
}

function Get-ServiceHooksToken {
    if (!$script:AccessToken -or
        $script:AccessToken.ExpiresOn -le [DateTimeOffset]::UtcNow.AddMinutes(5)) {
        try {
            $arguments = @('account', 'get-access-token', '--resource', '499b84ac-1321-427f-aa17-267ca6975798')
            if ($TenantId) { $arguments += @('--tenant', $TenantId) }
            $response = Invoke-AzureCli -Arguments $arguments
            $expiresOn = [long]0
            if ([string]::IsNullOrWhiteSpace([string]$response.accessToken) -or
                ![long]::TryParse([string]$response.expires_on, [ref]$expiresOn) -or
                [DateTimeOffset]::FromUnixTimeSeconds($expiresOn) -le [DateTimeOffset]::UtcNow) {
                throw 'Azure CLI returned an invalid token response.'
            }
            $script:AccessToken = [pscustomobject]@{
                Token = ConvertTo-SecureString $response.accessToken -AsPlainText -Force
                ExpiresOn = [DateTimeOffset]::FromUnixTimeSeconds($expiresOn)
            }
        }
        catch {
            throw 'Could not acquire a valid Azure DevOps Entra access token through Azure CLI. Check tenant and identity access.'
        }
        finally { $response = $null }
    }
    return $script:AccessToken.Token
}

function Invoke-AdoRequest {
    param(
        [ValidateSet('GET', 'POST', 'PUT')][string]$Method = 'GET',
        [Parameter(Mandatory)][string]$Path,
        [System.Collections.IDictionary]$Body
    )
    $uri = "$script:BaseUri/$Path"
    $separator = if ($Path.Contains('?')) { '&' } else { '?' }
    $uri += "${separator}api-version=7.1"
    for ($attempt = 0; $attempt -lt 4; $attempt++) {
        $token = Get-ServiceHooksToken
        $plainToken = [pscredential]::new('token', $token).GetNetworkCredential().Password
        $arguments = @{
            Uri = $uri; Method = $Method; Headers = @{ Authorization = "Bearer $plainToken" }
            ContentType = 'application/json; charset=utf-8'; TimeoutSec = 60
            MaximumRedirection = 0; ErrorAction = 'Stop'; Verbose = $false; Debug = $false
            ResponseHeadersVariable = 'responseHeaders'
        }
        if ($null -ne $Body) { $arguments.Body = ConvertTo-Json -InputObject $Body -Depth 30 -Compress }
        try {
            $data = Invoke-RestMethod @arguments
            return @{ Data = $data; Headers = $responseHeaders }
        }
        catch {
            $status = 0
            if ($_.Exception.PSObject.Properties['Response'] -and $_.Exception.Response) {
                $status = [int]$_.Exception.Response.StatusCode
            }
            # Never retry writes: a lost response may follow a committed POST or PUT.
            if ($Method -eq 'GET' -and $attempt -lt 3 -and
                ($status -in 429, 500, 502, 503, 504 -or $status -eq 0)) {
                $delay = [Math]::Pow(2, $attempt + 1)
                if ($status -ne 0) {
                    $retryAfter = $_.Exception.Response.Headers.RetryAfter
                    if ($retryAfter -and $retryAfter.Delta) {
                        $delay = [Math]::Max($delay, $retryAfter.Delta.TotalSeconds)
                    }
                    elseif ($retryAfter -and $retryAfter.Date) {
                        $delay = [Math]::Max($delay, ($retryAfter.Date - [DateTimeOffset]::UtcNow).TotalSeconds)
                    }
                }
                Start-Sleep -Seconds ([Math]::Min(300, $delay))
                continue
            }
            $hint = if ($Method -eq 'GET') {
                'Check project visibility and Service Hooks permissions.'
            }
            else {
                'Write outcome may be unknown; inspect subscriptions and rerun. No automatic write retry was attempted.'
            }
            throw "Azure DevOps $Method failed (HTTP $status; 0 means no response). $hint Provider details are suppressed."
        }
        finally {
            $plainToken = $null
            $arguments = $null
        }
    }
}

function Get-AdoCollection {
    param([Parameter(Mandatory)][string]$Path)
    # The subscriptions List API has no documented paging parameter; never silently truncate.
    $response = Invoke-AdoRequest -Path $Path
    if ($response.Headers['x-ms-continuationtoken']) {
        throw 'Unexpected paginated Service Hooks response. Discovery stopped to avoid duplicate creation.'
    }
    if (!$response.Data.PSObject.Properties['value']) { throw 'Unexpected Azure DevOps collection response.' }
    return $response.Data.value
}

function Get-OptionalValue {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return '' }
    if ($Object -is [System.Collections.IDictionary]) { return [string]$Object[$Name] }
    $property = $Object.PSObject.Properties[$Name]
    if ($property) { return [string]$property.Value }
    return ''
}

function Write-ConfigurationResult {
    param($Row, [string]$Action, [string]$Status, [string]$SubscriptionId, [string]$Message)
    $record = [ordered]@{
        Timestamp = [DateTimeOffset]::UtcNow.ToString('o')
        Row = $Row.Number
        Project = $Row.ProjectName
        WorkItemType = $Row.WorkItemType
        EventType = $Row.EventType
        Action = $Action
        Status = $Status
        SubscriptionId = $SubscriptionId
        Message = $Message
    }
    foreach ($key in @('Project', 'WorkItemType', 'EventType', 'Message')) {
        $record[$key] = ([string]$record[$key] -replace 'https?://\S+', '[URL REDACTED]') -replace '[\r\n\t]', ' '
    }
    $result = [pscustomobject]$record
    try {
        $script:LogWriter.WriteLine(($result | ConvertTo-Json -Compress))
        $script:LogWriter.Flush()
    }
    catch {
        $script:LogFailed = $true
        throw 'Execution log could not be written. Further processing has stopped.'
    }
    $script:Results.Add($result)
    Write-Host ("Row {0}: {1} / {2} / {3}: {4} ({5}) - {6}" -f
        $result.Row, $result.Project, $result.WorkItemType, $result.EventType,
        $Action, $Status, $Message)
}

function Read-HookConfiguration {
    try {
        $csv = @(Import-Csv -LiteralPath $ConfigFile -Encoding utf8 -ErrorAction Stop -WarningAction Stop)
    }
    catch { throw 'Cannot read configuration CSV. Check file access and CSV syntax.' }
    if (!$csv.Count) { throw 'Configuration CSV contains no rows.' }
    $required = @('ProjectName', 'WorkItemType', 'EventType', 'AhaUrl', 'LinkChanges', 'Enabled')
    $allowed = $required + @('AhaUrlEnvironmentVariable', 'SubscriptionId')
    $headers = @($csv[0].PSObject.Properties.Name)
    if (@($required | Where-Object { $_ -notin $headers }).Count -or
        @($headers | Where-Object { $_ -notin $allowed }).Count) {
        throw 'CSV has missing or unrecognized headers. Use the documented schema.'
    }
    $number = 1
    foreach ($item in $csv) {
        $number++
        $row = [pscustomobject]@{
            Number = $number; ProjectName = ([string]$item.ProjectName).Trim()
            WorkItemType = ([string]$item.WorkItemType).Trim()
            EventType = ([string]$item.EventType).Trim()
            AhaUrl = ([string]$item.AhaUrl).Trim()
            AhaUrlEnvironmentVariable = (Get-OptionalValue $item 'AhaUrlEnvironmentVariable').Trim()
            SubscriptionId = (Get-OptionalValue $item 'SubscriptionId').Trim()
            LinkChanges = $false; Enabled = $false; Error = ''
            ProjectId = ''; EventId = ''; Key = ''; MatchedId = ''
        }
        try {
            if (!$row.ProjectName -or !$row.WorkItemType) { throw 'ProjectName and WorkItemType are required.' }
            if ($row.WorkItemType -ieq 'Any') { $row.WorkItemType = 'Any' }
            if ($row.EventType -notin 'Created', 'Updated') { throw 'EventType must be Created or Updated.' }
            $row.EventType = if ($row.EventType -ieq 'Created') { 'Created' } else { 'Updated' }
            $row.EventId = "workitem.$($row.EventType.ToLowerInvariant())"
            $linkChanges = $false
            $enabled = $false
            if (![bool]::TryParse(([string]$item.LinkChanges).Trim(), [ref]$linkChanges) -or
                ![bool]::TryParse(([string]$item.Enabled).Trim(), [ref]$enabled)) {
                throw 'LinkChanges and Enabled must be True or False.'
            }
            $row.LinkChanges = $linkChanges
            $row.Enabled = $enabled
            if ($row.EventType -eq 'Created' -and $row.LinkChanges) {
                throw 'LinkChanges=True is not supported for Created events.'
            }
            if ([bool]$row.AhaUrl -eq [bool]$row.AhaUrlEnvironmentVariable) {
                throw 'Provide exactly one of AhaUrl or AhaUrlEnvironmentVariable.'
            }
            if ($row.AhaUrlEnvironmentVariable) {
                $row.AhaUrl = [Environment]::GetEnvironmentVariable($row.AhaUrlEnvironmentVariable)
                if ([string]::IsNullOrWhiteSpace($row.AhaUrl)) { throw 'Aha URL runtime environment variable is missing or empty.' }
            }
            $row.AhaUrl = $row.AhaUrl.Trim()
            $endpoint = $null
            if (![uri]::TryCreate($row.AhaUrl, [UriKind]::Absolute, [ref]$endpoint) -or
                $endpoint.Scheme -cne 'https' -or !$endpoint.Host -or $endpoint.UserInfo -or $endpoint.Fragment) {
                throw 'Aha endpoint must be an absolute HTTPS URL without userinfo or a fragment.'
            }
            if ($endpoint.Host -in 'placeholder', 'example.com', 'localhost' -or $endpoint.Host.EndsWith('.invalid')) {
                throw 'Replace the sample endpoint with the webhook URL supplied by Aha.'
            }
            if ($row.SubscriptionId) {
                $id = [guid]::Empty
                if (![guid]::TryParse($row.SubscriptionId, [ref]$id)) { throw 'SubscriptionId must be a GUID.' }
                $row.SubscriptionId = $id.ToString()
            }
        }
        catch { $row.Error = $_.Exception.Message }
        $row
    }
}

function Assert-InputDescriptors {
    param([object[]]$Descriptors, [System.Collections.IDictionary]$Inputs)
    foreach ($key in @($Inputs.Keys)) {
        $matches = @($Descriptors | Where-Object { $_.id -ceq $key })
        if ($matches.Count -ne 1) { throw "API metadata does not uniquely support required input '$key'." }
        $descriptor = $matches[0]
        if ($descriptor.PSObject.Properties['values'] -and $descriptor.values -and
            $descriptor.values.PSObject.Properties['isLimitedToPossibleValues'] -and
            $descriptor.values.isLimitedToPossibleValues -and
            $descriptor.values.PSObject.Properties['possibleValues'] -and $descriptor.values.possibleValues) {
            $values = @($descriptor.values.possibleValues | ForEach-Object { $_.value })
            if ([string]$Inputs[$key] -cnotin $values) { throw "API metadata rejects configured input '$key'." }
        }
    }
    foreach ($descriptor in $Descriptors) {
        if ($descriptor.PSObject.Properties['validation'] -and $descriptor.validation -and
            $descriptor.validation.PSObject.Properties['isRequired'] -and $descriptor.validation.isRequired -and
            !$Inputs.Contains($descriptor.id)) {
            $hasDefault = $false
            if ($descriptor.PSObject.Properties['values'] -and $descriptor.values -and
                $descriptor.values.PSObject.Properties['defaultValue'] -and
                $null -ne $descriptor.values.defaultValue) {
                $hasDefault = ![string]::IsNullOrEmpty([string]$descriptor.values.defaultValue)
                if (!$hasDefault -and $descriptor.values.PSObject.Properties['possibleValues']) {
                    $hasDefault = @($descriptor.values.possibleValues | Where-Object { $_.value -ceq '' }).Count -gt 0
                }
            }
            if (!$hasDefault) { throw 'API metadata requires an additional input not configured by this script.' }
        }
    }
}

function New-HookPayload {
    param($Row, $Publisher, $Consumer)
    if ($Publisher.id -cne 'tfs' -or $Consumer.id -cne 'webHooks') {
        throw 'Unexpected publisher or consumer metadata.'
    }
    $events = @($Publisher.supportedEvents | Where-Object { $_.id -ceq $Row.EventId })
    $actions = @($Consumer.actions | Where-Object { $_.id -ceq 'httpRequest' })
    if ($events.Count -ne 1 -or $actions.Count -ne 1) { throw 'API metadata does not support the required event/action.' }
    $event = $events[0]
    $action = $actions[0]
    if ('1.0' -cnotin @($event.supportedResourceVersions)) { throw 'Publisher does not support work-item resource version 1.0.' }
    if ($action.supportedEventTypes.Count -and '*' -notin $action.supportedEventTypes -and
        $Row.EventId -cnotin $action.supportedEventTypes) { throw 'Web Hook action does not support this event.' }
    if ($action.PSObject.Properties['supportedResourceVersions'] -and $action.supportedResourceVersions) {
        $versions = $action.supportedResourceVersions.PSObject.Properties[$Row.EventId]
        if ($versions -and '1.0' -cnotin @($versions.Value)) { throw 'Consumer does not support work-item resource version 1.0.' }
    }
    $publisherInputs = [ordered]@{ projectId = $Row.ProjectId }
    if ($Row.WorkItemType -ine 'Any') { $publisherInputs.workItemType = $Row.WorkItemType }
    if ($Row.EventType -eq 'Updated') { $publisherInputs.linksChanged = $Row.LinkChanges.ToString().ToLowerInvariant() }
    $consumerInputs = [ordered]@{ url = $Row.AhaUrl }
    Assert-InputDescriptors -Descriptors (@($Publisher.inputDescriptors) + @($event.inputDescriptors)) -Inputs $publisherInputs
    Assert-InputDescriptors -Descriptors (@($Consumer.inputDescriptors) + @($action.inputDescriptors)) -Inputs $consumerInputs
    return [ordered]@{
        publisherId = 'tfs'; eventType = $Row.EventId; resourceVersion = '1.0'
        consumerId = 'webHooks'; consumerActionId = 'httpRequest'
        publisherInputs = $publisherInputs; consumerInputs = $consumerInputs
        status = $(if ($Row.Enabled) { 'enabled' } else { 'disabledByUser' })
    }
}

function Test-HookScope {
    param($Subscription, $Row)
    $workItemType = Get-OptionalValue $Subscription.publisherInputs 'workItemType'
    $typeMatches = if ($Row.WorkItemType -ieq 'Any') {
        [string]::IsNullOrEmpty($workItemType)
    }
    else { $workItemType -ieq $Row.WorkItemType }
    return ($Subscription.publisherId -ceq 'tfs' -and $Subscription.consumerId -ceq 'webHooks' -and
        $Subscription.consumerActionId -ceq 'httpRequest' -and $Subscription.eventType -ceq $Row.EventId -and
        (Get-OptionalValue $Subscription.publisherInputs 'projectId') -ieq $Row.ProjectId -and
        $typeMatches)
}

function Find-HookSubscription {
    param([object[]]$Subscriptions, $Row)
    $scope = @($Subscriptions | Where-Object { Test-HookScope $_ $Row })
    $exact = @($scope | Where-Object {
        [string]::Equals((Get-OptionalValue $_.consumerInputs 'url'), $Row.AhaUrl, [StringComparison]::Ordinal)
    })
    if ($exact.Count -gt 1) { throw 'Ambiguous match: multiple subscriptions have the desired project, type, event and endpoint.' }
    if ($Row.SubscriptionId) {
        $pinned = @($Subscriptions | Where-Object { $_.id -ieq $Row.SubscriptionId })
        if ($pinned.Count -ne 1 -or !(Test-HookScope $pinned[0] $Row)) {
            throw 'SubscriptionId was not found uniquely in the required project/type/event/webhook scope. No fallback creation is permitted.'
        }
        if ($exact.Count -and $exact[0].id -ine $Row.SubscriptionId) {
            throw 'Endpoint rotation would duplicate an existing subscription.'
        }
        return $pinned[0]
    }
    if ($exact.Count) { return $exact[0] }
    return $null
}

function Merge-HookPayload {
    param($Existing, [System.Collections.IDictionary]$Desired)
    # Preserve server-added fields and benign consumer options on replacement.
    $merged = [ordered]@{}
    foreach ($key in $Desired.Keys) { $merged[$key] = $Desired[$key] }
    $merged.id = $Existing.id
    foreach ($group in 'publisherInputs', 'consumerInputs') {
        $inputs = [ordered]@{}
        foreach ($property in $Existing.$group.PSObject.Properties) {
            if ($group -eq 'publisherInputs' -and $property.Name -notin
                @('projectId', 'workItemType', 'linksChanged', 'hostId', 'tfsSubscriptionId') -and
                ![string]::IsNullOrEmpty([string]$property.Value)) {
                throw 'Existing subscription contains unmanaged publisher filters. Refusing to broaden or alter it.'
            }
            if ($group -eq 'consumerInputs' -and
                $property.Name -notin @('url', 'resourceDetailsToSend', 'messagesToSend', 'detailedMessagesToSend') -and
                ![string]::IsNullOrEmpty([string]$property.Value) -and
                !($property.Name -eq 'acceptUntrustedCerts' -and [string]$property.Value -ieq 'false')) {
                throw 'Existing subscription contains unmanaged consumer settings or credentials. Review it manually before adoption.'
            }
            $inputs[$property.Name] = $property.Value
        }
        foreach ($key in $Desired[$group].Keys) { $inputs[$key] = $Desired[$group][$key] }
        if ($group -eq 'publisherInputs' -and !$Desired[$group].Contains('workItemType')) {
            $inputs.Remove('workItemType')
        }
        $merged[$group] = $inputs
    }
    return $merged
}

function Test-HookDesiredState {
    param($Existing, [System.Collections.IDictionary]$Desired)
    if ((Get-OptionalValue $Existing.publisherInputs 'workItemType') -ine
        (Get-OptionalValue $Desired['publisherInputs'] 'workItemType')) { return $false }
    foreach ($key in 'publisherId', 'eventType', 'resourceVersion', 'consumerId', 'consumerActionId', 'status') {
        if ((Get-OptionalValue $Existing $key) -cne [string]$Desired[$key]) { return $false }
    }
    foreach ($group in 'publisherInputs', 'consumerInputs') {
        foreach ($key in $Desired[$group].Keys) {
            $actual = Get-OptionalValue $Existing.$group $key
            if ($key -eq 'linksChanged') {
                if (!$actual) { $actual = 'false' }
                $actual = $actual.ToLowerInvariant()
            }
            if ($actual -cne [string]$Desired[$group][$key]) { return $false }
        }
    }
    return $true
}

$rows = @()
$fatalMessage = ''
$initializationStep = 'opening the execution log'
try {
    $logPath = [IO.Path]::GetFullPath($LogFile)
    if ($logPath -ieq [IO.Path]::GetFullPath($ConfigFile)) { throw 'LogFile must not be the configuration file.' }
    # CreateNew avoids overwriting existing files; log failure stops mutations.
    $stream = [IO.FileStream]::new($logPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
    $script:LogWriter = [IO.StreamWriter]::new($stream, [Text.UTF8Encoding]::new($false))
    $initializationStep = 'reading the configuration CSV'
    $rows = @(Read-HookConfiguration)
    $valid = @($rows | Where-Object { !$_.Error })
    if ($valid.Count) {
        $initializationStep = 'authenticating with Microsoft Entra ID'
        Connect-ServiceHooksIdentity
        $initializationStep = 'discovering publisher and consumer metadata'
        $publisher = (Invoke-AdoRequest -Path '_apis/hooks/publishers/tfs').Data
        $consumer = (Invoke-AdoRequest -Path '_apis/hooks/consumers/webHooks?publisherId=tfs').Data
        $initializationStep = 'discovering existing subscriptions'
        $subscriptions = @(Get-AdoCollection '_apis/hooks/subscriptions?publisherId=tfs&consumerId=webHooks&consumerActionId=httpRequest')
        $initializationStep = 'validating projects and configuration identities'
        $projects = @{}
        foreach ($row in $valid) {
            try {
                if (!$projects.ContainsKey($row.ProjectName)) {
                    $name = [uri]::EscapeDataString($row.ProjectName)
                    $project = (Invoke-AdoRequest -Path "_apis/projects/$name").Data
                    $projectId = [guid]::Empty
                    if (![guid]::TryParse([string]$project.id, [ref]$projectId) -or $project.state -ne 'wellFormed') {
                        throw 'Project is not in a well-formed state.'
                    }
                    $projects[$row.ProjectName] = @{ Id = $projectId.ToString(); Types = $null }
                }
                $row.ProjectId = $projects[$row.ProjectName].Id
                if ($row.WorkItemType -ine 'Any') {
                    if ($null -eq $projects[$row.ProjectName].Types) {
                        $projects[$row.ProjectName].Types = @(Get-AdoCollection "$($row.ProjectId)/_apis/wit/workitemtypes")
                    }
                    $types = @($projects[$row.ProjectName].Types | Where-Object { $_.name -ieq $row.WorkItemType })
                    if ($types.Count -ne 1) { throw 'WorkItemType does not exist uniquely in the project.' }
                    $row.WorkItemType = $types[0].name
                }
                $row.Key = ConvertTo-Json -InputObject @($row.ProjectId, $row.WorkItemType.ToLowerInvariant(), $row.EventId, $row.AhaUrl) -Compress
            }
            catch { $row.Error = $_.Exception.Message }
        }
        # Reject every member of a conflicting group before any mutation.
        foreach ($group in @($rows | Where-Object { !$_.Error } | Group-Object -Property Key -CaseSensitive)) {
            if ($group.Count -gt 1) {
                foreach ($row in $group.Group) { $row.Error = 'Duplicate or conflicting desired subscription identity in the CSV.' }
            }
            $initializationStep = 'processing configurations or writing the execution log'
        }
        foreach ($group in @($rows | Where-Object { $_.SubscriptionId } | Group-Object -Property SubscriptionId)) {
            if ($group.Count -gt 1) {
                foreach ($row in $group.Group) { $row.Error = 'SubscriptionId is referenced by multiple CSV rows.' }
            }
        }
        foreach ($row in @($rows | Where-Object { !$_.Error })) {
            try {
                $match = Find-HookSubscription $subscriptions $row
                if ($match) { $row.MatchedId = $match.id }
            }
            catch { $row.Error = $_.Exception.Message }
        }
        foreach ($group in @($rows | Where-Object { $_.MatchedId } | Group-Object -Property MatchedId)) {
            if ($group.Count -gt 1) {
                foreach ($row in $group.Group) {
                    $row.Error = 'Multiple CSV rows resolve to the same existing subscription.'
                }
            }
        }
    }
    $blockedScopes = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $rows) {
        $subscriptionId = ''
        $scopeKey = "$($row.ProjectId)|$($row.WorkItemType)|$($row.EventId)"
        try {
            if ($row.Error) { throw $row.Error }
            if ($blockedScopes.Contains($scopeKey)) {
                throw 'A previous write in this scope had an uncertain outcome. Rerun after inspecting subscriptions.'
            }
            $desired = New-HookPayload $row $publisher $consumer
            $existing = Find-HookSubscription $subscriptions $row
            $action = 'Created'
            $note = if ($row.LinkChanges) { ' LinkChanges=True restricts delivery to link changes; Aha recommends False.' } else { '' }
            if ($existing) {
                $subscriptionId = $existing.id
                $payload = Merge-HookPayload $existing $desired
                if (Test-HookDesiredState $existing $desired) {
                    Write-ConfigurationResult $row 'AlreadyExists' 'Success' $subscriptionId "Subscription matches desired configuration.$note"
                    continue
                }
                $action = 'Updated'
            }
            else { $payload = $desired }
            if (!$PSCmdlet.ShouldProcess("CSV row $($row.Number) (endpoint redacted)", "$action Service Hook")) {
                $status = if ($WhatIfPreference) { 'WhatIf' } else { 'Declined' }
                Write-ConfigurationResult $row 'Skipped' $status $subscriptionId "Would be $action.$note"
                continue
            }
            try {
                if ($existing) {
                    $saved = (Invoke-AdoRequest -Method PUT -Path "_apis/hooks/subscriptions/$subscriptionId" -Body $payload).Data
                }
                else {
                    $saved = (Invoke-AdoRequest -Method POST -Path '_apis/hooks/subscriptions' -Body $payload).Data
                }
                $savedId = [guid]::Empty
                if (![guid]::TryParse([string]$saved.id, [ref]$savedId) -or
                    ($existing -and $saved.id -ine $subscriptionId)) {
                    throw 'Write response did not contain the expected subscription ID; outcome is uncertain.'
                }
                $subscriptionId = $savedId.ToString()
                $verified = (Invoke-AdoRequest -Path "_apis/hooks/subscriptions/$subscriptionId").Data
                if (!(Test-HookDesiredState $verified $desired)) {
                    throw 'Read-after-write verification did not match desired state; inspect the subscription.'
                }
                $subscriptions = @($subscriptions | Where-Object { $_.id -ine $subscriptionId }) + @($verified)
            }
            catch {
                [void]$blockedScopes.Add($scopeKey)
                throw
            }
            Write-ConfigurationResult $row $action 'Success' $subscriptionId "Subscription saved and verified.$note"
        }
        catch {
            if ($script:LogFailed) { throw }
            Write-ConfigurationResult $row 'Failed' 'Error' $subscriptionId $_.Exception.Message
        }
    }
}
catch {
    # Initialization failures can contain local paths or provider information.
    $safeSteps = @('reading the configuration CSV', 'authenticating with Microsoft Entra ID',
        'discovering publisher and consumer metadata', 'discovering existing subscriptions')
    $detail = if ($initializationStep -in $safeSteps) {
        $_.Exception.Message
    }
    else {
        'Check the configuration and writable unique log path. Further processing has stopped.'
    }
    $fatalMessage = "Failure while ${initializationStep}: $detail"
    Write-Warning $fatalMessage
    if (!$script:LogFailed -and $script:LogWriter -and $rows.Count -and !$script:Results.Count) {
        foreach ($row in $rows) {
            Write-ConfigurationResult $row 'Failed' 'Error' '' $fatalMessage
        }
    }
}
finally {
    try {
        if ($script:LogWriter) { $script:LogWriter.Dispose() }
    }
    finally {
        $script:AccessToken = $null
        try { Clear-ServiceHooksCliContext }
        catch {
            $fatalMessage = "Azure CLI authentication cache cleanup failed. Securely remove the temporary directory: $script:CliConfigDirectory"
            Write-Warning $fatalMessage
        }
    }
}

$counts = [ordered]@{ Created = 0; Updated = 0; AlreadyExists = 0; Skipped = 0; Failed = 0 }
foreach ($result in $script:Results) { $counts[$result.Action]++ }
$summary = [pscustomobject]@{
    Total = $rows.Count
    Processed = $script:Results.Count
    Created = $counts.Created; Updated = $counts.Updated; AlreadyExists = $counts.AlreadyExists
    Skipped = $counts.Skipped; Failed = $counts.Failed
    FatalError = [bool]$fatalMessage
}
Write-Host ("Summary: total={0}, processed={1}, Created={2}, Updated={3}, AlreadyExists={4}, Skipped={5}, Failed={6}" -f
    $summary.Total, $summary.Processed, $summary.Created, $summary.Updated,
    $summary.AlreadyExists, $summary.Skipped, $summary.Failed)
$summary
if ($fatalMessage -or $counts.Failed) {
    $detail = $fatalMessage
    if ($counts.Failed) {
        $firstFailure = $script:Results | Where-Object Action -eq 'Failed' | Select-Object -First 1
        $detail = "First failure at CSV row $($firstFailure.Row): $($firstFailure.Message)"
    }
    throw "Service Hook reconciliation completed with failures. $detail Review the redacted JSONL log and summary."
}
