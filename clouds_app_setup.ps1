#Requires -Version 7.0
<#
.SYNOPSIS
  Universal Azure-side onboarding for Dynatrace Clouds.

.DESCRIPTION
  Prompts to set up Dynatrace Azure monitoring, delete it, or select resource
  log categories again for an environment that is already onboarded. Setup
  performs the following with no environment-specific values embedded:
    1. Selects an Azure subscription and creates/reuses an Entra application.
    2. Creates/reuses its service principal and optionally configures the
       Dynatrace-generated federated credential.
    3. Registers Microsoft.Insights, Microsoft.EventHub and Microsoft.EventGrid.
    4. Assigns Monitoring Reader at subscription scope.
    5. Patches the supplied Dynatrace ARM template in memory to support an
       optional Event Hubs namespace suffix, then deploys it at subscription scope.
    6. Uses the ARM output to discover every deployed namespace. No names are
       guessed and no real tenant/configuration values are hardcoded.
    7. Verifies ARM-created resource groups, namespaces, dt-logs-evh,
       dt-events-evh, required tags, and Data Receiver RBAC.
    8. Configures subscription Activity Logs -> dt-logs-evh.
    9. Configures subscription-wide resource lifecycle events -> dt-events-evh using
       CloudEvents 1.0.
   10. Creates a dedicated "dynatrace" consumer group on both Event Hubs.
   11. Generates validation activity and checks Event Hubs incoming/outgoing
       message metrics. Optionally executes user-supplied DQL to verify Grail.

.NOTES
  Metrics do not traverse Event Hubs. Dynatrace polls Azure Monitor APIs.
  The script validates Microsoft.Insights, Monitoring Reader, and direct Azure
  Monitor metric access separately from log/event flow.
#>

[CmdletBinding()]
param(
    [ValidateSet("Setup", "Delete", "ResourceLogs")]
    [string]$Operation,
    [string]$SubscriptionId,
    [string]$AppName = "dynatrace-cloud-monitoring",
    [string]$ApplicationClientId,
    [string]$EnvironmentId,
    [ValidateSet("PROD","DEV")]
    [string]$EnvironmentType,
    [string]$MonitoringConfigurationId,
    [string[]]$Locations,
    [string]$ArmTemplatePath = (Join-Path $PSScriptRoot "armTemplate.jsonc"),
    [ValidateSet("DevTest", "Small", "Medium", "Large", "Custom")]
    [string]$Size,
    [ValidateSet("Basic", "Standard", "Premium")]
    [string]$SkuName = "Standard",
    [ValidateRange(1,20)][int]$SkuCapacity = 1,
    [ValidateRange(1,40)][int]$MaximumThroughputUnits = 4,
    [ValidateRange(1,32)][int]$LogPartitions = 4,
    [ValidateRange(1,7)][int]$LogRetentionDays = 1,
    [ValidateSet(1,2)][int]$EventPartitions = 1,
    [ValidateRange(1,7)][int]$EventRetentionDays = 1,
    [string]$EventHubNamespaceSuffix,
    [string]$ConsumerGroupName = "dynatrace",
    [hashtable]$Tags = @{},
    # No default: the issuer depends on the environment type, which is chosen at runtime.
    # PROD uses https://token.dynatrace.com, DEV uses https://hard.token.dynatracelabs.com.
    [string]$FederatedIssuer,
    [string]$FederatedSubject,
    [string]$FederatedAudience,
    [string]$MetricTestResourceId,
    [string]$MetricTestName,
    [string]$DynatraceEnvironmentHost,
    [securestring]$DynatracePlatformToken,
    [string]$MetricVerificationDql,
    [int]$ValidationTimeoutMinutes = 20,
    [switch]$NonInteractive,
    [switch]$ConfirmDelete,
    # Delete only: also remove subscription-scope Monitoring Reader assignments left by
    # older script versions for principals that are not recognizable as apps those
    # versions created (for example a reused or shared application). Principals still
    # used by another Dynatrace environment are always preserved.
    [switch]$RemoveLegacyMonitoringReader,
    [switch]$SkipWhatIf,
    [switch]$SkipProducerConfiguration,
    [switch]$SkipValidation
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# PowerShell on macOS/Linux does not guarantee that the TEMP environment
# variable is defined. Use the runtime's portable temporary directory instead.
$script:TempDirectory = [System.IO.Path]::GetTempPath()

# -------------------- Incremental troubleshooting report --------------------
$script:ReportId = [guid]::NewGuid().ToString()
$script:ReportPath = Join-Path (Get-Location) "dynatrace-azure-onboarding-$($script:ReportId).json"
$script:CurrentStep = $null
$script:ValidationChecks = [System.Collections.Generic.List[object]]::new()
$script:DeploymentReport = [ordered]@{
    ReportVersion = "2.0"
    ReportId = $script:ReportId
    Operation = $Operation
    DeploymentStatus = "RUNNING"
    StartedUtc = (Get-Date).ToUniversalTime().ToString("o")
    CompletedUtc = $null
    CurrentStep = $null
    SubscriptionId = $SubscriptionId
    EnvironmentId = $EnvironmentId
    MonitoringConfigurationId = $MonitoringConfigurationId
    Steps = [System.Collections.Generic.List[object]]::new()
    Operations = [System.Collections.Generic.List[object]]::new()
    Errors = [System.Collections.Generic.List[object]]::new()
    Outputs = [ordered]@{}
}

function Save-DeploymentReport {
    $script:DeploymentReport.CurrentStep = $script:CurrentStep
    $json = $script:DeploymentReport | ConvertTo-Json -Depth 50
    $lastError = $null

    # OneDrive can briefly hold the report while synchronizing it. Write beside
    # the target and replace it atomically, retrying transient file locks.
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $temporaryReportPath = Join-Path (Split-Path -Parent $script:ReportPath) ".tmp-$([guid]::NewGuid()).json"
        try {
            $json | Set-Content -Path $temporaryReportPath -Encoding utf8
            Move-Item -Path $temporaryReportPath -Destination $script:ReportPath -Force
            return
        }
        catch {
            $lastError = $_
            Remove-Item $temporaryReportPath -Force -ErrorAction SilentlyContinue
            if ($attempt -lt 3) { Start-Sleep -Milliseconds (250 * $attempt) }
        }
    }

    # Preserve the report even when the synchronized workspace remains locked.
    $fallbackPath = Join-Path $script:TempDirectory "dynatrace-azure-onboarding-$($script:ReportId).json"
    try {
        $json | Set-Content -Path $fallbackPath -Encoding utf8
        Write-Warning "Unable to update deployment report at '$script:ReportPath'. A fallback report was written to '$fallbackPath'. Error: $($lastError.Exception.Message)"
    }
    catch {
        Write-Warning "Unable to update deployment report: $($lastError.Exception.Message)"
    }
}

function Complete-CurrentStep {
    param(
        [ValidateSet("COMPLETED", "FAILED", "SKIPPED")]
        [string]$Status = "COMPLETED",
        [string]$Message
    )

    if ($script:CurrentStep) {
        $step = $script:DeploymentReport.Steps |
            Where-Object { $_.Id -eq $script:CurrentStep } |
            Select-Object -Last 1

        if ($step -and $step.Status -eq "RUNNING") {
            $step.Status = $Status
            $step.CompletedUtc = (Get-Date).ToUniversalTime().ToString("o")
            $step.DurationSeconds = [Math]::Round(((Get-Date).ToUniversalTime() - [datetime]$step.StartedUtc).TotalSeconds, 3)
            if ($Message) { $step.Message = $Message }
        }
    }
    Save-DeploymentReport
}

function Add-DeploymentError {
    param(
        [Parameter(Mandatory)]$ErrorRecord,
        [string]$Stage,
        [string]$Operation
    )

    $exception = $ErrorRecord.Exception
    $invocation = $ErrorRecord.InvocationInfo
    $categoryInfo = $ErrorRecord.CategoryInfo
    $commandName = if ($invocation -and $invocation.MyCommand) {
        [string]$invocation.MyCommand.Name
    } else {
        $null
    }
    $script:DeploymentReport.Errors.Add([pscustomobject]@{
        TimestampUtc = (Get-Date).ToUniversalTime().ToString("o")
        Stage = $Stage
        Operation = $Operation
        Message = if ($exception) { [string]$exception.Message } else { [string]$ErrorRecord }
        ExceptionType = if ($exception) { $exception.GetType().FullName } else { $null }
        FullyQualifiedErrorId = $ErrorRecord.FullyQualifiedErrorId
        Category = if ($categoryInfo) { [string]$categoryInfo.Category } else { $null }
        TargetName = if ($categoryInfo) { [string]$categoryInfo.TargetName } else { $null }
        ScriptName = if ($invocation) { [string]$invocation.ScriptName } else { $null }
        Line = if ($invocation) { $invocation.ScriptLineNumber } else { $null }
        PositionMessage = if ($invocation) { [string]$invocation.PositionMessage } else { $null }
        Command = $commandName
        StackTrace = $ErrorRecord.ScriptStackTrace
        InnerException = if ($exception -and $exception.InnerException) { $exception.InnerException.Message } else { $null }
    })
    Save-DeploymentReport
}

function Get-SafeCommandText {
    param([string[]]$Arguments)

    $safe = [System.Collections.Generic.List[string]]::new()
    $redactNext = $false
    foreach ($argument in $Arguments) {
        if ($redactNext) {
            $safe.Add("<redacted>")
            $redactNext = $false
            continue
        }

        if ($argument -match '^(--password|--client-secret|--token|--access-token)$') {
            $safe.Add($argument)
            $redactNext = $true
            continue
        }

        if ($argument -match '(?i)(password|client_secret|access_token|authorization)=') {
            $safe.Add("<redacted>")
            continue
        }

        $safe.Add($argument)
    }

    return "az " + ($safe -join " ")
}

# Capture any terminating error not already handled, persist it, and stop safely.
trap {
    Add-DeploymentError -ErrorRecord $_ -Stage $script:CurrentStep -Operation "Unhandled terminating error"
    Complete-CurrentStep -Status "FAILED" -Message $_.Exception.Message
    $script:DeploymentReport.DeploymentStatus = "FAILED"
    $script:DeploymentReport.CompletedUtc = (Get-Date).ToUniversalTime().ToString("o")
    Save-DeploymentReport
    Write-Host "" 
    Write-Host "[FAILED] Deployment stopped." -ForegroundColor Red
    Write-Host "Troubleshooting report: $script:ReportPath" -ForegroundColor Yellow
    exit 1
}

function Write-Step([string]$Text) {
    Complete-CurrentStep -Status "COMPLETED"

    $stepId = [guid]::NewGuid().ToString()
    $script:CurrentStep = $stepId
    $script:DeploymentReport.Steps.Add([pscustomobject]@{
        Id = $stepId
        Name = $Text
        Status = "RUNNING"
        StartedUtc = (Get-Date).ToUniversalTime().ToString("o")
        CompletedUtc = $null
        DurationSeconds = $null
        Message = $null
    })
    Save-DeploymentReport

    Write-Host "`n============================================================" -ForegroundColor Cyan
    Write-Host $Text -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan
}

function Read-Required([string]$Prompt, [string]$Current) {
    if (-not [string]::IsNullOrWhiteSpace($Current)) { return $Current }
    if ($NonInteractive) { throw "A required value was not supplied: $Prompt" }
    do { $Current = Read-Host $Prompt } while ([string]::IsNullOrWhiteSpace($Current))
    return $Current.Trim()
}

function Invoke-Az {
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$Json,
        [switch]$AllowEmpty,
        # Probing calls (for example "does this resource have diagnostic settings?")
        # return $null on failure instead of throwing, and are not logged as errors.
        [switch]$SoftFail
    )

    $operationId = [guid]::NewGuid().ToString()
    $started = (Get-Date).ToUniversalTime()
    $safeCommand = Get-SafeCommandText -Arguments $Arguments
    $operationRecord = [pscustomobject]@{
        Id = $operationId
        StepId = $script:CurrentStep
        Command = $safeCommand
        Status = "RUNNING"
        StartedUtc = $started.ToString("o")
        CompletedUtc = $null
        DurationSeconds = $null
        ExitCode = $null
        OutputPreview = $null
        Error = $null
    }
    $script:DeploymentReport.Operations.Add($operationRecord)
    Save-DeploymentReport

    try {
        $output = & az @Arguments 2>&1
        $exitCode = $LASTEXITCODE
        $text = ($output -join "`n").Trim()

        $operationRecord.ExitCode = $exitCode
        $operationRecord.CompletedUtc = (Get-Date).ToUniversalTime().ToString("o")
        $operationRecord.DurationSeconds = [Math]::Round(((Get-Date).ToUniversalTime() - $started).TotalSeconds, 3)
        if ($text) {
            $operationRecord.OutputPreview = if ($text.Length -gt 2000) { $text.Substring(0, 2000) + "...<truncated>" } else { $text }
        }

        if ($exitCode -ne 0) {
            $operationRecord.Status = "FAILED"
            $operationRecord.Error = $text
            Save-DeploymentReport
            throw "Azure CLI command failed with exit code ${exitCode}: $safeCommand`n$text"
        }

        $operationRecord.Status = "COMPLETED"
        Save-DeploymentReport

        if (-not $text) {
            if ($AllowEmpty) { return $null }
            return $null
        }
        if ($Json) { return $text | ConvertFrom-Json -Depth 100 }
        return $text
    }
    catch {
        if ($operationRecord.Status -ne "FAILED") {
            $operationRecord.Status = "FAILED"
            $operationRecord.CompletedUtc = (Get-Date).ToUniversalTime().ToString("o")
            $operationRecord.DurationSeconds = [Math]::Round(((Get-Date).ToUniversalTime() - $started).TotalSeconds, 3)
            $operationRecord.Error = $_.Exception.Message
        }
        if ($SoftFail) {
            # Callers treat a failure as "no result", so return $null. The error text is
            # kept aside for the caller that needs to tell an already-deleted resource
            # apart from a real failure.
            $script:LastAzSoftFail = $text
            Save-DeploymentReport
            return $null
        }
        Add-DeploymentError -ErrorRecord $_ -Stage $script:CurrentStep -Operation $safeCommand
        Save-DeploymentReport
        throw
    }
}
function Ensure-Provider([string]$Namespace) {
    $state = Invoke-Az @("provider","show","--namespace",$Namespace,"--query","registrationState","-o","tsv")
    if ($state -ne "Registered") {
        Invoke-Az @("provider","register","--namespace",$Namespace,"--wait","-o","none") -AllowEmpty | Out-Null
    }
    Write-Host "${Namespace}: Registered" -ForegroundColor Green
}

function Ensure-ConsumerGroup {
    param(
        [Parameter(Mandatory)][string]$ResourceGroup,
        [Parameter(Mandatory)][string]$Namespace,
        [Parameter(Mandatory)][string]$EventHub,
        [Parameter(Mandatory)][string]$Name
    )

    $existing = Invoke-Az @(
        "eventhubs", "eventhub", "consumer-group", "list",
        "--resource-group", $ResourceGroup,
        "--namespace-name", $Namespace,
        "--eventhub-name", $EventHub,
        "--query", "[?name=='$Name'] | [0]",
        "-o", "json"
    ) -Json -AllowEmpty

    $action = "Reused"
    if (-not $existing) {
        Invoke-Az @(
            "eventhubs", "eventhub", "consumer-group", "create",
            "--resource-group", $ResourceGroup,
            "--namespace-name", $Namespace,
            "--eventhub-name", $EventHub,
            "--name", $Name,
            "-o", "none"
        ) -AllowEmpty | Out-Null
        $action = "Created"
    }

    $verified = Invoke-Az @(
        "eventhubs", "eventhub", "consumer-group", "show",
        "--resource-group", $ResourceGroup,
        "--namespace-name", $Namespace,
        "--eventhub-name", $EventHub,
        "--name", $Name,
        "-o", "json"
    ) -Json

    if (-not $verified -or $verified.name -ne $Name) {
        throw "Consumer group '$Name' failed validation on $Namespace/$EventHub."
    }

    return [pscustomobject]@{
        ResourceGroup = $ResourceGroup
        Namespace = $Namespace
        EventHub = $EventHub
        Name = $verified.name
        Action = $action
        Valid = $true
    }
}

function Assert-EnvironmentId([string]$Value) {
    # The ID is embedded in resource-group, deployment and producer names and
    # used for prefix matching during Delete. Keep it strictly alphanumeric so
    # one environment's prefix can never match another environment's resources.
    if ($Value -notmatch '^[A-Za-z0-9]+$') {
        throw "EnvironmentId '$Value' is invalid. Use only letters and digits (example: abc12345)."
    }
}

function Test-EnvironmentOwnedResourceId {
    # True only when the resource ID lives in one of this environment's
    # rg-dt-<EnvironmentId>-<location> resource groups in this subscription.
    param(
        [string]$ResourceId,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$EnvironmentId
    )
    if ([string]::IsNullOrWhiteSpace($ResourceId)) { return $false }
    $pattern = '^/subscriptions/{0}/resourceGroups/rg-dt-{1}-[A-Za-z0-9]+(/|$)' -f `
        [regex]::Escape($SubscriptionId), [regex]::Escape($EnvironmentId)
    return [regex]::IsMatch($ResourceId, $pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

function Get-DiagnosticSettingEventHubRuleId($Setting) {
    # Diagnostic settings may target a workspace or storage account instead of
    # an Event Hub, in which case the property is absent (StrictMode-safe read).
    if (-not $Setting -or -not $Setting.PSObject.Properties["properties"]) { return $null }
    $props = $Setting.properties
    if ($props -and $props.PSObject.Properties["eventHubAuthorizationRuleId"]) {
        return [string]$props.eventHubAuthorizationRuleId
    }
    return $null
}

function Get-OnboardingMarker([string]$EnvironmentId) {
    # Stored in the description of Azure role assignments that this script
    # creates for an Entra application that this script created. Delete only
    # removes assignments carrying this marker for the same environment.
    return "dynatrace-onboarding;env=$EnvironmentId;app=created-by-script"
}

function Test-PrincipalUsedByOtherEnvironment {
    # True when the principal still holds Data Receiver on another Dynatrace
    # environment's resource group, i.e. removing its access would break that setup.
    param(
        [Parameter(Mandatory)][string]$PrincipalId,
        [array]$OtherResourceGroups = @()
    )
    foreach ($otherGroup in $OtherResourceGroups) {
        $found = Invoke-Az @(
            "role", "assignment", "list",
            "--assignee-object-id", $PrincipalId,
            "--role", "Azure Event Hubs Data Receiver",
            "--scope", $otherGroup.id,
            "--query", "[?scope=='$($otherGroup.id)'].id | [0]",
            "-o", "tsv"
        ) -AllowEmpty
        if ($found) { return $true }
    }
    return $false
}

function Get-DeterministicNamespaceSuffix {
    # Stable per subscription + environment so that re-runs (for example after a
    # failure) converge on the same Event Hubs namespaces instead of deploying
    # a new set each time. 6 hex characters satisfy the suffix validation.
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$EnvironmentId
    )
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("$($SubscriptionId.ToLowerInvariant())|$($EnvironmentId.ToLowerInvariant())"))
    }
    finally { $sha256.Dispose() }
    return ([System.BitConverter]::ToString($bytes)).Replace("-", "").Substring(0, 6).ToLowerInvariant()
}

function Add-ValidationCheck {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet("PASS", "FAIL", "SKIPPED")][string]$Status,
        [string]$Detail
    )
    $script:ValidationChecks.Add([pscustomobject]@{ Name = $Name; Status = $Status; Detail = $Detail })
    $color = switch ($Status) { "PASS" { "Green" } "FAIL" { "Red" } default { "Yellow" } }
    Write-Host ("[{0}] {1}{2}" -f $Status, $Name, $(if ($Detail) { " - $Detail" } else { "" })) -ForegroundColor $color
}

function Ensure-Role {
    param(
        [Parameter(Mandatory)][string]$ObjectId,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][string]$Scope,
        # Optional marker stored on assignments created by this script.
        [string]$Description
    )

    # Exact-scope lookup makes reruns safe: do not create a duplicate assignment.
    $existing = Invoke-Az @(
        "role", "assignment", "list",
        "--assignee-object-id", $ObjectId,
        "--role", $Role,
        "--scope", $Scope,
        "--query", "[?scope=='$Scope'].{id:id,role:roleDefinitionName,scope:scope} | [0]",
        "-o", "json"
    ) -Json -AllowEmpty

    if ($existing -and $existing.id) {
        Write-Host "[OK] ${Role} already assigned at exact scope $Scope" -ForegroundColor Green
    }
    else {
        Write-Host "${Role} is missing at $Scope. Assigning it..." -ForegroundColor Yellow
        $createArguments = @(
            "role", "assignment", "create",
            "--assignee-object-id", $ObjectId,
            "--assignee-principal-type", "ServicePrincipal",
            "--role", $Role,
            "--scope", $Scope,
            "-o", "none"
        )
        if (-not [string]::IsNullOrWhiteSpace($Description)) {
            $createArguments += @("--description", $Description)
        }
        Invoke-Az $createArguments -AllowEmpty | Out-Null
    }

    # Re-read Azure after create/reuse and fail closed if the required assignment
    # is not observable. Retry briefly for Azure RBAC propagation.
    $verified = $null
    for ($attempt = 1; $attempt -le 6; $attempt++) {
        $verified = Invoke-Az @(
            "role", "assignment", "list",
            "--assignee-object-id", $ObjectId,
            "--role", $Role,
            "--scope", $Scope,
            "--query", "[?scope=='$Scope'].{id:id,role:roleDefinitionName,scope:scope} | [0]",
            "-o", "json"
        ) -Json -AllowEmpty

        if ($verified -and $verified.id -and $verified.role -eq $Role -and $verified.scope -eq $Scope) {
            break
        }

        if ($attempt -lt 6) {
            Write-Host "Waiting for Azure RBAC propagation ($attempt/6)..." -ForegroundColor DarkGray
            Start-Sleep -Seconds 5
        }
    }

    if (-not $verified -or -not $verified.id -or $verified.role -ne $Role -or $verified.scope -ne $Scope) {
        $message = "RBAC validation failed. Service principal $ObjectId does not have '$Role' at exact scope $Scope."
        Write-Error $message -ErrorAction Continue
        return [pscustomobject]@{
            Role = $Role
            Scope = $Scope
            AssignmentId = $null
            ObjectId = $ObjectId
            Valid = $false
            Status = "FAILED"
            Error = $message
        }
    }

    Write-Host "[PASS] ${Role} validated for service principal $ObjectId" -ForegroundColor Green
    Write-Host "       Scope: $Scope" -ForegroundColor Green

    return [pscustomobject]@{
        Role = $verified.role
        Scope = $verified.scope
        AssignmentId = $verified.id
        ObjectId = $ObjectId
        Valid = $true
        Status = "PASS"
        Error = $null
    }
}

function Add-SuffixSupportToTemplate {
    param([Parameter(Mandatory)]$Template)

    if (-not $Template.parameters.PSObject.Properties["evhnsSuffix"]) {
        $Template.parameters | Add-Member -NotePropertyName evhnsSuffix -NotePropertyValue ([pscustomobject]@{
            type = "string"
            defaultValue = ""
            metadata = [pscustomobject]@{ description = "Optional suffix appended to Event Hubs namespace names" }
        })
    }

    $nested = @($Template.resources | Where-Object { $_.copy.name -eq "namespaceDeployments" })[0]
    if (-not $nested) { throw "Could not find the namespaceDeployments nested deployment in the ARM template." }

    if (-not $nested.properties.template.parameters.PSObject.Properties["evhnsSuffix"]) {
        $nested.properties.template.parameters | Add-Member -NotePropertyName evhnsSuffix -NotePropertyValue ([pscustomobject]@{ type = "string" })
    }
    if (-not $nested.properties.parameters.PSObject.Properties["evhnsSuffix"]) {
        $nested.properties.parameters | Add-Member -NotePropertyName evhnsSuffix -NotePropertyValue ([pscustomobject]@{ value = "[parameters('evhnsSuffix')]" })
    }

    $oldName = "[format('evhns-dt-{0}-{1}', parameters('dtTenantId'), parameters('location'))]"
    $newName = "[if(empty(parameters('evhnsSuffix')), format('evhns-dt-{0}-{1}', parameters('dtTenantId'), parameters('location')), format('evhns-dt-{0}-{1}-{2}', parameters('dtTenantId'), parameters('location'), parameters('evhnsSuffix')))]"
    $oldNameExpression = $oldName.Substring(1, $oldName.Length - 2)
    $newNameExpression = $newName.Substring(1, $newName.Length - 2)
    $oldLog = "[format('evhns-dt-{0}-{1}/dt-logs-evh', parameters('dtTenantId'), parameters('location'))]"
    $newLog = "[format('{0}/dt-logs-evh', if(empty(parameters('evhnsSuffix')), format('evhns-dt-{0}-{1}', parameters('dtTenantId'), parameters('location')), format('evhns-dt-{0}-{1}-{2}', parameters('dtTenantId'), parameters('location'), parameters('evhnsSuffix'))))]"
    $oldEvents = "[format('evhns-dt-{0}-{1}/dt-events-evh', parameters('dtTenantId'), parameters('location'))]"
    $newEvents = "[format('{0}/dt-events-evh', if(empty(parameters('evhnsSuffix')), format('evhns-dt-{0}-{1}', parameters('dtTenantId'), parameters('location')), format('evhns-dt-{0}-{1}-{2}', parameters('dtTenantId'), parameters('location'), parameters('evhnsSuffix'))))]"

    foreach ($r in @($nested.properties.template.resources)) {
        if ($r.type -eq "Microsoft.EventHub/namespaces") { $r.name = $newName }
        elseif ($r.name -eq $oldLog) { $r.name = $newLog }
        elseif ($r.name -eq $oldEvents) { $r.name = $newEvents }
        if ($r.PSObject.Properties["dependsOn"] -and $r.dependsOn) {
            for ($i=0; $i -lt $r.dependsOn.Count; $i++) {
                $r.dependsOn[$i] = $r.dependsOn[$i].Replace($oldNameExpression, $newNameExpression)
            }
        }
    }

    # Use exactly the same suffix logic in deployment output.
    $Template.outputs.deployedNamespaces.copy.input = "[if(empty(parameters('evhnsSuffix')), format('evhns-dt-{0}-{1}', parameters('dtTenantId'), parameters('locations')[copyIndex()]), format('evhns-dt-{0}-{1}-{2}', parameters('dtTenantId'), parameters('locations')[copyIndex()], parameters('evhnsSuffix')))]"

    # Guarantee the dt-environment tag no matter which armTemplate.jsonc version is on
    # disk (script and template are often copied separately). Skipped when the template
    # already sets it.
    $tagFrom = "'managed-by', 'dynatrace')"
    $tagTo = "'managed-by', 'dynatrace', 'dt-environment', parameters('dtTenantId'))"
    foreach ($resource in @($Template.resources | Where-Object { $_.PSObject.Properties["copy"] -and $_.copy.name -eq "resourceGroups" })) {
        if ($resource.PSObject.Properties["tags"] -and "$($resource.tags)" -notlike "*dt-environment*") {
            $resource.tags = "$($resource.tags)".Replace($tagFrom, $tagTo)
        }
    }
    foreach ($resource in @($nested.properties.template.resources)) {
        if ($resource.type -eq "Microsoft.EventHub/namespaces" -and $resource.PSObject.Properties["tags"] -and "$($resource.tags)" -notlike "*dt-environment*") {
            $resource.tags = "$($resource.tags)".Replace($tagFrom, $tagTo)
        }
    }
    return $Template
}

function Read-MultiSelectIndexes {
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [Parameter(Mandatory)][int]$Maximum
    )

    do {
        $selection = Read-Host $Prompt
        $indexes = [System.Collections.Generic.List[int]]::new()
        $valid = $true

        foreach ($part in ($selection -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
            if ($part -match '^(\d+)-(\d+)$') {
                $start = [int]$Matches[1]
                $end = [int]$Matches[2]
                if ($start -lt 1 -or $end -gt $Maximum -or $start -gt $end) {
                    $valid = $false
                    break
                }
                foreach ($number in $start..$end) { $indexes.Add($number - 1) }
            }
            elseif ($part -match '^\d+$') {
                $number = [int]$part
                if ($number -lt 1 -or $number -gt $Maximum) {
                    $valid = $false
                    break
                }
                $indexes.Add($number - 1)
            }
            else {
                $valid = $false
                break
            }
        }

        if (-not $valid -or $indexes.Count -eq 0) {
            Write-Warning "Invalid selection. Enter one or more numbers/ranges from the displayed list."
        }
    } until ($valid -and $indexes.Count -gt 0)

    return @($indexes | Select-Object -Unique)
}

function Get-ExistingEnvironmentInfrastructure {
    # Event Hubs created by Setup for this environment. Resource-log selection
    # reuses them and does not deploy anything.
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$EnvironmentId
    )

    $resourceGroupPrefix = "rg-dt-$EnvironmentId-"
    $groups = @(
        Invoke-Az @("group", "list", "--subscription", $SubscriptionId, "-o", "json") -Json |
            Where-Object {
                $managedBy = if ($_.tags -and $_.tags.PSObject.Properties["managed-by"]) { $_.tags.'managed-by' } else { $null }
                $_.name.StartsWith($resourceGroupPrefix, [System.StringComparison]::OrdinalIgnoreCase) -and $managedBy -eq "dynatrace"
            }
    )

    $infra = [System.Collections.Generic.List[object]]::new()
    foreach ($group in $groups) {
        $namespaces = @(
            Invoke-Az @(
                "eventhubs", "namespace", "list",
                "--resource-group", $group.name,
                "--subscription", $SubscriptionId,
                "-o", "json"
            ) -Json -AllowEmpty
        )
        foreach ($ns in $namespaces) {
            if (-not $ns -or [string]::IsNullOrWhiteSpace([string]$ns.name)) { continue }
            $envTag = if ($ns.tags -and $ns.tags.PSObject.Properties["dt-environment"]) { [string]$ns.tags.'dt-environment' } else { $null }
            if ($envTag -and ($envTag -ne $EnvironmentId)) { continue }

            $logsHub = Invoke-Az @(
                "eventhubs", "eventhub", "show",
                "--resource-group", $group.name,
                "--namespace-name", $ns.name,
                "--name", "dt-logs-evh",
                "--query", "name",
                "-o", "tsv"
            ) -AllowEmpty -SoftFail
            if ([string]$logsHub -ne "dt-logs-evh") {
                Write-Warning "Skipping namespace '$($ns.name)' in '$($group.name)' because dt-logs-evh is not present."
                continue
            }

            $infra.Add([pscustomobject]@{
                Location = [string]$ns.location
                ResourceGroup = [string]$group.name
                Namespace = [string]$ns.name
                NamespaceId = [string]$ns.id
            })
        }
    }

    $duplicates = @(
        $infra | Group-Object { $_.Location.ToLowerInvariant() } | Where-Object { $_.Count -gt 1 }
    )
    if ($duplicates.Count -gt 0) {
        $detail = ($duplicates | ForEach-Object { "$($_.Name): $($_.Group.Namespace -join ', ')" }) -join "; "
        throw "More than one Event Hubs namespace was found for the same region ($detail). Resource logs can be sent to only one namespace per region."
    }

    return @($infra)
}

function Get-AzureResourceLogOptions {
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][array]$Infrastructure
    )

    Write-Step "Discovering Azure resource log categories"

    $resources = @(
        Invoke-Az @(
            "resource", "list",
            "--subscription", $SubscriptionId,
            "--query", "[].{Id:id,Name:name,Type:type,Location:location}",
            "-o", "json"
        ) -Json
    )

    # Global resources follow the first selected region. Every other resource is
    # eligible only when that region has an Event Hub from this run.
    $infrastructureByLocation = @{}
    foreach ($item in $Infrastructure) {
        if ([string]::IsNullOrWhiteSpace([string]$item.Location)) { continue }
        $infrastructureByLocation[$item.Location.ToLowerInvariant()] = $item
    }
    $primaryInfrastructure = $Infrastructure[0]

    $options = [System.Collections.Generic.List[object]]::new()
    $skipped = [System.Collections.Generic.List[object]]::new()
    $inScope = [System.Collections.Generic.List[object]]::new()

    foreach ($resource in $resources) {
        $resourceLocation = [string]$resource.Location
        $locationKey = if ([string]::IsNullOrWhiteSpace($resourceLocation) -or $resourceLocation -eq "global") {
            "global"
        }
        else {
            $resourceLocation.ToLowerInvariant()
        }

        $target = if ($locationKey -eq "global") {
            $primaryInfrastructure
        }
        elseif ($infrastructureByLocation.ContainsKey($locationKey)) {
            $infrastructureByLocation[$locationKey]
        }
        else {
            $null
        }

        if (-not $target) {
            $skipped.Add([pscustomobject]@{
                ResourceId = $resource.Id
                Name = $resource.Name
                Type = $resource.Type
                Location = $resourceLocation
                Reason = "No selected Dynatrace Event Hubs region matches this resource"
            })
            continue
        }

        $inScope.Add([pscustomobject]@{
            Id = [string]$resource.Id
            Name = [string]$resource.Name
            Type = [string]$resource.Type
            Location = $resourceLocation
            LocationKey = $locationKey
            Target = $target
        })
    }

    # Log categories belong to the resource type in a region. One successful
    # sample covers every instance of that type. The calls go straight to ARM
    # with one token: a new az process per type is most of the wait, and
    # Invoke-Az would also rewrite the onboarding report on every call.
    $samples = @(
        $inScope | Group-Object Type, LocationKey | ForEach-Object {
            $members = @($_.Group)
            [pscustomobject]@{
                Type = [string]$members[0].Type
                LocationKey = [string]$members[0].LocationKey
                SampleIds = @($members | Select-Object -First 3 -ExpandProperty Id)
            }
        }
    )

    Write-Host "Checking log categories for $($samples.Count) resource types ($($inScope.Count) resources in the selected regions)..." -ForegroundColor Cyan

    $probeByKey = @{}
    if ($samples.Count -gt 0) {
        $tokenJson = & az account get-access-token --resource https://management.azure.com --subscription $SubscriptionId -o json 2>$null | Out-String
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($tokenJson)) {
            throw "Could not get an Azure Resource Manager token for diagnostic category discovery. Run az login and rerun."
        }
        $accessToken = ($tokenJson | ConvertFrom-Json).accessToken
        if ([string]::IsNullOrWhiteSpace([string]$accessToken)) {
            throw "Azure Resource Manager token was empty. Run az login and rerun."
        }

        try {
            $probes = @(
                $samples | ForEach-Object -ThrottleLimit 8 -Parallel {
                    $ProgressPreference = "SilentlyContinue"
                    $sample = $_
                    $headers = @{ Authorization = "Bearer $($using:accessToken)"; Accept = "application/json" }
                    $categories = @()
                    $ok = $false
                    $authFailed = $false

                    foreach ($sampleId in @($sample.SampleIds)) {
                        $resourceId = [string]$sampleId
                        if (-not $resourceId.StartsWith("/")) { $resourceId = "/$resourceId" }
                        $uri = "https://management.azure.com$resourceId/providers/microsoft.insights/diagnosticSettingsCategories?api-version=2017-05-01-preview"

                        for ($attempt = 1; $attempt -le 4; $attempt++) {
                            try {
                                $parsed = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers -TimeoutSec 30
                                $ok = $true
                                # ARM nests categoryType under properties. The Azure CLI
                                # flattens it, so accept either shape.
                                $categories = @(
                                    @($parsed.value) |
                                        Where-Object {
                                            $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.name) -and (
                                                $_.categoryType -eq "Logs" -or $_.properties.categoryType -eq "Logs"
                                            )
                                        } |
                                        ForEach-Object { [string]$_.name } |
                                        Select-Object -Unique
                                )
                                break
                            }
                            catch {
                                $status = 0
                                $response = $_.Exception.Response
                                if ($response -and $response.StatusCode) { $status = [int]$response.StatusCode }
                                if ($status -eq 401 -or $status -eq 403) {
                                    $authFailed = $true
                                    break
                                }
                                if (($status -eq 429 -or $status -eq 503) -and $attempt -lt 4) {
                                    Start-Sleep -Seconds ([Math]::Min(8, [int][Math]::Pow(2, $attempt)))
                                    continue
                                }
                                break
                            }
                        }

                        if ($ok -or $authFailed) { break }
                    }

                    [pscustomobject]@{
                        Type = [string]$sample.Type
                        LocationKey = [string]$sample.LocationKey
                        Ok = $ok
                        AuthFailed = $authFailed
                        Categories = ($categories -join "`n")
                    }
                }
            )
        }
        finally {
            $accessToken = $null
        }

        $denied = @($probes | Where-Object { $_.AuthFailed } | Select-Object -First 1)
        if ($denied.Count -gt 0) {
            throw "Azure denied diagnostic category reads for resource type '$($denied[0].Type)'. The signed-in user needs permission to read Microsoft.Insights/diagnosticSettingsCategories on this subscription."
        }

        foreach ($probe in $probes) {
            $probeByKey["$($probe.Type)|$($probe.LocationKey)"] = $probe
        }
    }

    foreach ($resource in $inScope) {
        $probe = $probeByKey["$($resource.Type)|$($resource.LocationKey)"]
        $categoryNames = @()
        if ($probe -and $probe.Ok -and -not [string]::IsNullOrWhiteSpace([string]$probe.Categories)) {
            $categoryNames = @(([string]$probe.Categories) -split "`n" | Where-Object { $_ })
        }

        if (-not $probe -or -not $probe.Ok) {
            $skipped.Add([pscustomobject]@{
                ResourceId = $resource.Id
                Name = $resource.Name
                Type = $resource.Type
                Location = $resource.Location
                Reason = "Diagnostic categories unavailable"
            })
            continue
        }

        foreach ($category in $categoryNames) {
            $options.Add([pscustomobject]@{
                ResourceId = $resource.Id
                ResourceName = $resource.Name
                ResourceType = $resource.Type
                ResourceLocation = $resource.Location
                Category = $category
                TargetResourceGroup = $resource.Target.ResourceGroup
                TargetNamespace = $resource.Target.Namespace
                TargetNamespaceId = $resource.Target.NamespaceId
                TargetLocation = $resource.Target.Location
            })
        }
    }

    Write-Host "Found $($options.Count) resource log categories across $($samples.Count) resource types." -ForegroundColor Green

    return [pscustomobject]@{
        Options = @($options)
        Skipped = @($skipped)
    }
}

function Select-AzureResourceLogOptions {
    param([Parameter(Mandatory)][array]$Options)

    if ($Options.Count -eq 0) {
        Write-Warning "No Azure resource log categories are available for the selected subscription and Event Hubs regions."
        return @()
    }

    $groups = @(
        $Options |
            Group-Object ResourceType, Category, ResourceLocation, TargetNamespace |
            Sort-Object { $_.Group[0].ResourceType }, { $_.Group[0].ResourceLocation }, { $_.Group[0].Category }
    )

    Write-Step "Select Azure resource logs to enable"
    Write-Host "Each line is one log category applied to every resource of that type in that region." -ForegroundColor Cyan
    Write-Host "Examples: 1   1,4,7   2-5   1,3-5   A=all   N=none" -ForegroundColor DarkGray
    Write-Host ""

    for ($i = 0; $i -lt $groups.Count; $i++) {
        $item = $groups[$i].Group[0]
        $resourceCount = @($groups[$i].Group).Count
        $locationLabel = if ([string]::IsNullOrWhiteSpace($item.ResourceLocation)) { "global" } else { $item.ResourceLocation }
        $resourceLabel = if ($resourceCount -eq 1) { "1 resource" } else { "$resourceCount resources" }
        Write-Host ("[{0,3}] {1} | {2} | {3} | {4}" -f ($i + 1), $item.ResourceType, $item.Category, $locationLabel, $resourceLabel)
    }

    do {
        $selection = (Read-Host "Resource log selection").Trim()
        if ($selection -match '^(?i:a|all)$') { return @($Options) }
        if ($selection -match '^(?i:n|none)$') { return @() }

        $indexes = [System.Collections.Generic.List[int]]::new()
        $valid = $true
        foreach ($part in ($selection -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
            if ($part -match '^(\d+)-(\d+)$') {
                $start = [int]$Matches[1]
                $end = [int]$Matches[2]
                if ($start -lt 1 -or $end -gt $groups.Count -or $start -gt $end) {
                    $valid = $false
                    break
                }
                foreach ($number in $start..$end) { $indexes.Add($number - 1) }
            }
            elseif ($part -match '^\d+$') {
                $number = [int]$part
                if ($number -lt 1 -or $number -gt $groups.Count) {
                    $valid = $false
                    break
                }
                $indexes.Add($number - 1)
            }
            else {
                $valid = $false
                break
            }
        }

        if ($valid -and $indexes.Count -gt 0) {
            return @(
                $indexes |
                    Select-Object -Unique |
                    ForEach-Object { $groups[$_].Group }
            )
        }

        Write-Warning "Invalid selection. Enter one or more numbers/ranges, A for all, or N for none."
    } while ($true)
}

function Ensure-RegionalDiagnosticSendRule {
    param(
        [Parameter(Mandatory)][string]$ResourceGroup,
        [Parameter(Mandatory)][string]$Namespace
    )

    $ruleName = "dynatrace-diagnostic-send"
    Invoke-Az @(
        "eventhubs", "namespace", "authorization-rule", "create",
        "--resource-group", $ResourceGroup,
        "--namespace-name", $Namespace,
        "--name", $ruleName,
        "--rights", "Send",
        "-o", "none"
    ) -AllowEmpty | Out-Null

    return Invoke-Az @(
        "eventhubs", "namespace", "authorization-rule", "show",
        "--resource-group", $ResourceGroup,
        "--namespace-name", $Namespace,
        "--name", $ruleName,
        "--query", "id",
        "-o", "tsv"
    )
}

function Enable-SelectedAzureResourceLogs {
    param(
        [Parameter(Mandatory)][array]$SelectedOptions,
        [Parameter(Mandatory)][string]$EnvironmentId
    )

    if ($SelectedOptions.Count -eq 0) { return @() }

    Write-Step "Enabling selected Azure resource logs"
    $results = [System.Collections.Generic.List[object]]::new()
    $ruleIds = @{}
    $resourceGroups = @($SelectedOptions | Group-Object ResourceId)

    foreach ($resourceGroup in $resourceGroups) {
        $items = @($resourceGroup.Group)
        $first = $items[0]
        $namespaceKey = "$($first.TargetResourceGroup)|$($first.TargetNamespace)"

        if (-not $ruleIds.ContainsKey($namespaceKey)) {
            $ruleIds[$namespaceKey] = Ensure-RegionalDiagnosticSendRule `
                -ResourceGroup $first.TargetResourceGroup `
                -Namespace $first.TargetNamespace
        }

        $logs = @(
            $items |
                Select-Object -ExpandProperty Category -Unique |
                ForEach-Object { @{ category = $_; enabled = $true } }
        )

        $sha256 = [System.Security.Cryptography.SHA256]::Create()
        try {
            # Include the environment so two environments can each forward the same
            # resource without overwriting each other's diagnostic setting.
            $hashBytes = $sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("$EnvironmentId|$($first.ResourceId)"))
            $settingHash = ([System.BitConverter]::ToString($hashBytes)).Replace("-", "").Substring(0, 12).ToLowerInvariant()
        }
        finally {
            $sha256.Dispose()
        }
        $settingName = "dynatrace-resource-logs-$settingHash"
        $body = @{
            properties = @{
                eventHubAuthorizationRuleId = $ruleIds[$namespaceKey]
                eventHubName = "dt-logs-evh"
                logs = $logs
            }
        }

        $bodyPath = Join-Path $script:TempDirectory "dt-resource-logs-$([guid]::NewGuid()).json"
        $body | ConvertTo-Json -Depth 20 | Set-Content -Path $bodyPath -Encoding utf8

        try {
            $uri = "$($first.ResourceId)/providers/Microsoft.Insights/diagnosticSettings/${settingName}?api-version=2021-05-01-preview"
            Invoke-Az @(
                "rest", "--method", "put",
                "--url", $uri,
                "--body", "@$bodyPath",
                "-o", "none"
            ) -AllowEmpty | Out-Null

            $results.Add([pscustomobject]@{
                ResourceName = $first.ResourceName
                ResourceId = $first.ResourceId
                ResourceType = $first.ResourceType
                Location = $first.ResourceLocation
                Categories = @($logs.category) -join ","
                EventHubNamespace = $first.TargetNamespace
                Status = "Enabled"
                Reason = ""
            })
        }
        catch {
            $results.Add([pscustomobject]@{
                ResourceName = $first.ResourceName
                ResourceId = $first.ResourceId
                ResourceType = $first.ResourceType
                Location = $first.ResourceLocation
                Categories = @($logs.category) -join ","
                EventHubNamespace = $first.TargetNamespace
                Status = "Failed"
                Reason = $_.Exception.Message
            })
        }
        finally {
            Remove-Item $bodyPath -Force -ErrorAction SilentlyContinue
        }
    }

    return @($results)
}

function Select-EventHubsSizing {
    $profiles = @(
        [pscustomobject]@{
            Name = "Dev/Test"
            Description = "Standard SKU, 1 baseline TU, 1 log partition, 1 event partition, 1-day retention"
            Size = "DevTest"; SkuName = "Standard"; SkuCapacity = 1; MaximumThroughputUnits = 1
            LogPartitions = 1; EventPartitions = 1; LogRetentionDays = 1; EventRetentionDays = 1
        },
        [pscustomobject]@{
            Name = "Small"
            Description = "Standard SKU, 1 baseline TU, auto-inflate to 4 TUs, 4 log partitions, 1 event partition"
            Size = "Small"; SkuName = "Standard"; SkuCapacity = 1; MaximumThroughputUnits = 4
            LogPartitions = 4; EventPartitions = 1; LogRetentionDays = 1; EventRetentionDays = 1
        },
        [pscustomobject]@{
            Name = "Medium"
            Description = "Standard SKU, 1 baseline TU, auto-inflate to 16 TUs, 16 log partitions, 1 event partition"
            Size = "Medium"; SkuName = "Standard"; SkuCapacity = 1; MaximumThroughputUnits = 16
            LogPartitions = 16; EventPartitions = 1; LogRetentionDays = 1; EventRetentionDays = 1
        },
        [pscustomobject]@{
            Name = "Large"
            Description = "Standard SKU, 1 baseline TU, auto-inflate to 32 TUs, 32 log partitions, 2 event partitions"
            Size = "Large"; SkuName = "Standard"; SkuCapacity = 1; MaximumThroughputUnits = 32
            LogPartitions = 32; EventPartitions = 2; LogRetentionDays = 1; EventRetentionDays = 1
        }
    )

    Write-Step "Select Event Hubs sizing"
    for ($i = 0; $i -lt $profiles.Count; $i++) {
        Write-Host ("[{0}] {1} - {2}" -f ($i + 1), $profiles[$i].Name, $profiles[$i].Description)
    }

    do {
        $selection = Read-Host "Event Hubs sizing selection"
        $number = 0
        $valid = [int]::TryParse($selection, [ref]$number) -and $number -ge 1 -and $number -le $profiles.Count
        if (-not $valid) { Write-Warning "Select one sizing option from the list." }
    } until ($valid)

    return $profiles[$number - 1]
}

function Select-OrCreate-DynatraceEntraIdentity {
    param(
        [Parameter(Mandatory)][string]$EnvironmentId,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$TenantId,
        [string]$ConfiguredClientId,
        [string]$RequestedAppName,
        [switch]$NonInteractive
    )

    if (-not [string]::IsNullOrWhiteSpace($ConfiguredClientId)) {
        $configuredApp = Invoke-Az @(
            "ad", "app", "show", "--id", $ConfiguredClientId,
            "--query", "{DisplayName:displayName,AppId:appId}",
            "-o", "json"
        ) -Json
        if (-not $configuredApp -or -not $configuredApp.AppId) {
            throw "The application client ID '$ConfiguredClientId' configured in Dynatrace was not found in Microsoft Entra ID."
        }

        $configuredObjectId = Invoke-Az @(
            "ad", "sp", "show", "--id", $configuredApp.AppId,
            "--query", "id", "-o", "tsv"
        ) -AllowEmpty
        if (-not $configuredObjectId) {
            $configuredObjectId = Invoke-Az @(
                "ad", "sp", "create", "--id", $configuredApp.AppId,
                "--query", "id", "-o", "tsv"
            )
        }

        return [pscustomobject]@{
            Action = "Reused from Dynatrace monitoring configuration"
            DisplayName = $configuredApp.DisplayName
            ClientId = $configuredApp.AppId
            TenantId = $TenantId
            ObjectId = $configuredObjectId
        }
    }

    if ($NonInteractive) {
        if ([string]::IsNullOrWhiteSpace($RequestedAppName)) {
            throw "AppName is required in non-interactive mode."
        }
        $existingAppId = Invoke-Az @(
            "ad", "app", "list", "--display-name", $RequestedAppName,
            "--query", "[0].appId", "-o", "tsv"
        ) -AllowEmpty
        if ($existingAppId) {
            $clientId = $existingAppId
            $displayName = $RequestedAppName
            $identityAction = "Reused"
        }
        else {
            $created = Invoke-Az @(
                "ad", "sp", "create-for-rbac",
                "--name", $RequestedAppName,
                "--create-password", "false",
                "--query", "{CLIENT_ID:appId,TENANT_ID:tenant}",
                "-o", "json"
            ) -Json
            $clientId = $created.CLIENT_ID
            $displayName = $RequestedAppName
            $identityAction = "Created"
        }
    }
    else {
        Write-Step "Select Microsoft Entra identity"
        Write-Host "[1] Create a new dedicated Dynatrace application and service principal"
        Write-Host "[2] Reuse the application configured in Dynatrace (recommended)"

        do {
            $identityChoice = (Read-Host "Create or reuse? [1/2]").Trim()
            $validChoice = $identityChoice -in @("1", "2")
            if (-not $validChoice) { Write-Warning "Enter 1 to create or 2 to reuse an application." }
        } until ($validChoice)

        if ($identityChoice -eq "1") {
            $subscriptionToken = $SubscriptionId.Replace("-", "").Substring(0, 8)
            $safeEnvironment = ($EnvironmentId.ToLowerInvariant() -replace '[^a-z0-9-]', '-')
            $baseName = "dynatrace-$safeEnvironment-$subscriptionToken"
            $appName = $baseName
            $nameCounter = 1
            while (Invoke-Az @("ad", "app", "list", "--display-name", $appName, "--query", "[0].appId", "-o", "tsv") -AllowEmpty) {
                $nameCounter++
                $appName = "$baseName-$nameCounter"
            }

            $created = Invoke-Az @(
                "ad", "sp", "create-for-rbac",
                "--name", $appName,
                "--create-password", "false",
                "--query", "{CLIENT_ID:appId,TENANT_ID:tenant}",
                "-o", "json"
            ) -Json
            $clientId = $created.CLIENT_ID
            $identityAction = "Created"
            $displayName = $appName
        }
        else {
            do {
                $searchTerm = (Read-Host "Search existing application by name or application ID").Trim()
                $matches = @()

                if ($searchTerm -match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') {
                    $matches = @(Invoke-Az @(
                        "ad", "app", "show", "--id", $searchTerm,
                        "--query", "{DisplayName:displayName,AppId:appId,ObjectId:id}",
                        "-o", "json"
                    ) -Json)
                }
                else {
                    $matches = @(Invoke-Az @(
                        "ad", "app", "list", "--all",
                        "--query", "[?contains(to_string(displayName), '$searchTerm') || contains(to_string(appId), '$searchTerm')].{DisplayName:displayName,AppId:appId,ObjectId:id} | sort_by(@, &DisplayName)",
                        "-o", "json"
                    ) -Json)
                }

                if ($matches.Count -eq 0) {
                    Write-Warning "No Microsoft Entra applications matched '$searchTerm'. Try another name or application ID."
                }
            } until ($matches.Count -gt 0)

            Write-Host ""
            Write-Host "Matching Microsoft Entra applications:" -ForegroundColor Cyan
            for ($i = 0; $i -lt $matches.Count; $i++) {
                Write-Host ("[{0}] {1} ({2})" -f ($i + 1), $matches[$i].DisplayName, $matches[$i].AppId)
            }

            do {
                $selection = Read-Host "Microsoft Entra application selection"
                $number = 0
                $valid = [int]::TryParse($selection, [ref]$number) -and $number -ge 1 -and $number -le $matches.Count
                if (-not $valid) { Write-Warning "Select one application from the matching results." }
            } until ($valid)

            $selectedApp = $matches[$number - 1]
            $clientId = $selectedApp.AppId
            $displayName = $selectedApp.DisplayName
            $identityAction = "Reused"
        }
    }

    $objectId = Invoke-Az @("ad", "sp", "show", "--id", $clientId, "--query", "id", "-o", "tsv") -AllowEmpty
    if (-not $objectId) {
        $objectId = Invoke-Az @("ad", "sp", "create", "--id", $clientId, "--query", "id", "-o", "tsv")
    }

    return [pscustomobject]@{
        Action = $identityAction
        DisplayName = $displayName
        ClientId = $clientId
        TenantId = $TenantId
        ObjectId = $objectId
    }
}

function Select-DynatraceMonitoringConfiguration {
    param(
        [Parameter(Mandatory)][string]$EnvironmentHost,
        [Parameter(Mandatory)][string]$Token
    )

    $hostName = $EnvironmentHost -replace '^https://','' -replace '/$',''
    $uri = "https://$hostName/platform/extensions/v2/extensions/com.dynatrace.extension.da-azure/monitoring-configurations"
    $headers = @{
        Authorization = "Bearer $Token"
        Accept = "application/json"
    }

    try {
        $response = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers
    }
    catch {
        throw "Unable to retrieve Dynatrace Azure monitoring configurations from $hostName. Verify the environment URL and that the Platform token has the required Settings and Extensions permissions. $($_.Exception.Message)"
    }

    $items = @($response.items)
    if ($items.Count -eq 0) {
        throw "No Azure monitoring configurations were returned by Dynatrace. Create the Azure connection/monitoring configuration first, then rerun this script."
    }

    Write-Step "Select Dynatrace Azure monitoring configuration"
    for ($i = 0; $i -lt $items.Count; $i++) {
        $description = $items[$i].value.description
        if ([string]::IsNullOrWhiteSpace($description)) { $description = "<no description>" }
        Write-Host ("[{0,2}] {1}  ({2})" -f ($i + 1), $description, $items[$i].objectId)
    }

    do {
        $selection = Read-Host "Monitoring configuration selection"
        $number = 0
        $valid = [int]::TryParse($selection, [ref]$number) -and $number -ge 1 -and $number -le $items.Count
        if (-not $valid) { Write-Warning "Select one number from the list." }
    } until ($valid)

    return $items[$number - 1]
}

function Get-PlainText([securestring]$Value) {
    if (-not $Value) { return $null }
    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Value)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
}

function Normalize-FederatedAudience([string]$Audience) {
    if ([string]::IsNullOrWhiteSpace($Audience)) { return $null }
    $normalized = $Audience.Trim()

    # Accept the common copied representation ['audience'] but never store its
    # brackets or quotes as part of the Entra federated credential audience.
    if ($normalized -match '^\[\s*[''"](?<Audience>[^''"]+)[''"]\s*\]$') {
        $normalized = $Matches.Audience.Trim()
        Write-Warning "Removed list brackets and quotes from the federated credential audience."
    }
    elseif ($normalized.StartsWith("[") -or $normalized.EndsWith("]")) {
        throw "FederatedAudience must be one audience value, not a list. Paste only the value inside the brackets."
    }

    if ($normalized -notmatch '^[A-Za-z0-9.-]+/svc-id/com\.dynatrace\.da$') {
        throw "FederatedAudience has an unexpected format. Expected '<environment-host>/svc-id/com.dynatrace.da' without brackets or quotes."
    }
    return $normalized
}

function Invoke-Dql([string]$Query, [string]$HostName, [string]$Token) {
    $hostName = $HostName -replace '^https://','' -replace '/$',''
    $headers = @{ Authorization = "Bearer $Token"; "Content-Type" = "application/json"; "dt-client-context" = "azure-onboarding-validation" }
    $body = @{ query=$Query; requestTimeoutMilliseconds=30000; fetchTimeoutSeconds=60 } | ConvertTo-Json
    $response = Invoke-RestMethod -Method Post -Uri "https://$hostName/platform/storage/query/v1/query:execute" -Headers $headers -Body $body -TimeoutSec 90
    if ($response.state -eq "SUCCEEDED") { return $response }
    if (-not $response.requestToken) { throw "DQL execution returned neither results nor a request token." }
    for ($i=0; $i -lt 30; $i++) {
        Start-Sleep 5
        $poll = Invoke-RestMethod -Method Get -Uri "https://$hostName/platform/storage/query/v1/query:poll?request-token=$($response.requestToken)" -Headers $headers -TimeoutSec 60
        if ($poll.state -eq "SUCCEEDED") { return $poll }
        if ($poll.state -eq "FAILED") { throw "DQL query failed: $($poll.error)" }
    }
    throw "Timed out waiting for DQL results."
}

function Wait-DqlRecords {
    # Polls a DQL query until it returns at least one record or the deadline
    # passes. Ingestion into Grail lags the Azure side, so a single immediate
    # query would give false negatives.
    param(
        [Parameter(Mandatory)][string]$Query,
        [Parameter(Mandatory)][string]$HostName,
        [Parameter(Mandatory)][string]$Token,
        [Parameter(Mandatory)][datetime]$Deadline,
        [string]$Label = "Dynatrace query"
    )

    $count = 0
    $lastError = $null
    $attempt = 0
    Write-Host "Waiting for: $Label (polling Grail every 30s, until $($Deadline.ToString('HH:mm:ss')))" -ForegroundColor Cyan
    do {
        $attempt++
        try {
            $response = Invoke-Dql $Query $HostName $Token
            $count = @($response.result.records).Count
            $lastError = $null
            Write-Host "  attempt ${attempt}: $count record(s)" -ForegroundColor DarkGray
            if ($count -gt 0) { break }
        }
        catch {
            $lastError = $_.Exception.Message
            Write-Host "  attempt ${attempt}: error - $lastError" -ForegroundColor Yellow
        }
        if ((Get-Date) -lt $Deadline) { Start-Sleep -Seconds 30 }
    } while ((Get-Date) -lt $Deadline)

    return [pscustomobject]@{ Count = $count; Error = $lastError }
}

function Get-NamespaceMetric([string]$ResourceId, [string]$Metric, [string]$EntityName) {
    $start = (Get-Date).ToUniversalTime().AddMinutes(-30).ToString("o")
    $end = (Get-Date).ToUniversalTime().ToString("o")
    $metricArguments = @("monitor","metrics","list","--resource",$ResourceId,"--metric",$Metric,"--interval","PT1M","--aggregation","Total","--start-time",$start,"--end-time",$end,"-o","json")
    # Optionally restrict to one Event Hub inside the namespace (dimension EntityName).
    if (-not [string]::IsNullOrWhiteSpace($EntityName)) {
        $metricArguments += @("--filter","EntityName eq '$EntityName'")
    }
    $m = Invoke-Az $metricArguments -Json
    $total = 0.0
    foreach ($v in @($m.value)) { foreach ($s in @($v.timeseries)) { foreach ($d in @($s.data)) { if ($null -ne $d.total) { $total += [double]$d.total } } } }
    return $total
}

# Interactive mode prompts for every value the runner must supply:
#   - Azure subscription (numbered selection from accessible subscriptions)
#   - Dynatrace environment ID
#   - Dynatrace environment URL/host and Platform token, then monitoring configuration is selected from Dynatrace API
#   - Azure location(s), multi-selected from locations returned by the selected subscription
#   - Dynatrace federated credential issuer, subject, and audience
# Optional switches/parameters retain defaults and are not prompted.

# -------------------- Inputs and prerequisites --------------------
if (-not $Operation) {
    if ($NonInteractive) { throw "Operation (Setup, Delete, or ResourceLogs) is required in non-interactive mode." }
    Write-Host "[1] Set up Dynatrace monitoring"
    Write-Host "[2] Delete Dynatrace monitoring"
    Write-Host "[3] Select resource log categories"
    do {
        $operationSelection = (Read-Host "Operation selection").Trim()
        $validOperation = $operationSelection -in @("1", "2", "3")
        if (-not $validOperation) { Write-Warning "Enter 1 to set up, 2 to delete, or 3 to select resource log categories." }
    } until ($validOperation)
    $Operation = switch ($operationSelection) {
        "1" { "Setup" }
        "2" { "Delete" }
        "3" { "ResourceLogs" }
    }
}
$script:DeploymentReport.Operation = $Operation

if ($Operation -eq "ResourceLogs" -and $NonInteractive) {
    throw "Operation ResourceLogs runs only from the interactive menu. Category selection cannot be supplied with -NonInteractive."
}

Write-Step "Collecting universal deployment inputs"
if (-not (Get-Command az -ErrorAction SilentlyContinue)) { throw "Azure CLI 2.40 or later is required." }
try { Invoke-Az @("account","show","-o","none") -AllowEmpty | Out-Null } catch { Invoke-Az @("login","-o","none") -AllowEmpty | Out-Null }

if (-not $SubscriptionId) {
    $subs = @(Invoke-Az @("account","list","--query","[].{Name:name,Id:id,Default:isDefault}","-o","json") -Json)
    if ($NonInteractive) { throw "SubscriptionId is required in non-interactive mode." }
    if ($subs.Count -eq 0) { throw "No accessible Azure subscriptions were returned by Azure CLI." }

    Write-Host "Accessible Azure subscriptions:" -ForegroundColor Cyan
    for ($i = 0; $i -lt $subs.Count; $i++) {
        $defaultLabel = if ($subs[$i].Default) { " [default]" } else { "" }
        Write-Host ("[{0}] {1} ({2}){3}" -f ($i + 1), $subs[$i].Name, $subs[$i].Id, $defaultLabel)
    }

    do {
        $selection = (Read-Host "Azure subscription selection").Trim()
        $number = 0
        $valid = [int]::TryParse($selection, [ref]$number) -and $number -ge 1 -and $number -le $subs.Count
        if (-not $valid) { Write-Warning "Select one subscription by number." }
    } until ($valid)

    $SubscriptionId = $subs[$number - 1].Id
}
Invoke-Az @("account","set","--subscription",$SubscriptionId,"-o","none") -AllowEmpty | Out-Null
$account = Invoke-Az @("account","show","-o","json") -Json
$subscriptionScope = "/subscriptions/$SubscriptionId"

if ($Operation -eq "Delete") {
    if ($NonInteractive -and [string]::IsNullOrWhiteSpace($EnvironmentId)) {
        throw "EnvironmentId is required with Operation Delete in non-interactive mode."
    }
    $EnvironmentId = Read-Required "Dynatrace environment ID used during setup (example: abc12345)" $EnvironmentId
    Assert-EnvironmentId $EnvironmentId
    $script:DeploymentReport.SubscriptionId = $SubscriptionId
    $script:DeploymentReport.EnvironmentId = $EnvironmentId

    # Everything below is scoped to THIS environment. A resource is only deleted
    # when it is provably owned by $EnvironmentId: by resource-group name + tag,
    # by the Event Hub it points to, by the deployment's dtTenantId parameter, or
    # by the onboarding marker on the role assignment. Anything else is preserved.
    Write-Step "Discovering Dynatrace monitoring resources to delete"
    $resourceGroupPrefix = "rg-dt-$EnvironmentId-"
    $allResourceGroups = @(Invoke-Az @("group", "list", "--subscription", $SubscriptionId, "-o", "json") -Json)

    $dynatraceResourceGroups = @(
        $allResourceGroups | Where-Object {
            $managedBy = if ($_.tags -and $_.tags.PSObject.Properties["managed-by"]) { $_.tags.'managed-by' } else { $null }
            $_.name.StartsWith("rg-dt-", [System.StringComparison]::OrdinalIgnoreCase) -and $managedBy -eq "dynatrace"
        }
    )
    $monitoringResourceGroups = @(
        $dynatraceResourceGroups | Where-Object { $_.name.StartsWith($resourceGroupPrefix, [System.StringComparison]::OrdinalIgnoreCase) }
    )
    $otherEnvironmentResourceGroups = @(
        $dynatraceResourceGroups | Where-Object { -not $_.name.StartsWith($resourceGroupPrefix, [System.StringComparison]::OrdinalIgnoreCase) }
    )

    # Subscription deployment records: only those whose dtTenantId parameter is this environment.
    $monitoringDeployments = [System.Collections.Generic.List[object]]::new()
    $legacyPrincipalIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $deploymentCandidates = @(
        Invoke-Az @("deployment", "sub", "list", "--subscription", $SubscriptionId, "-o", "json") -Json |
            Where-Object { $_.name -like "dynatrace-eventhubs-*" }
    )
    foreach ($candidate in $deploymentCandidates) {
        $deploymentTenant = Invoke-Az @(
            "deployment", "sub", "show",
            "--subscription", $SubscriptionId,
            "--name", $candidate.name,
            "--query", "properties.parameters.dtTenantId.value",
            "-o", "tsv"
        ) -AllowEmpty -SoftFail
        if ($deploymentTenant -and $deploymentTenant -ieq $EnvironmentId) {
            $monitoringDeployments.Add($candidate)
            # Older script versions recorded the monitoring principal only here.
            $deploymentPrincipal = Invoke-Az @(
                "deployment", "sub", "show",
                "--subscription", $SubscriptionId,
                "--name", $candidate.name,
                "--query", "properties.parameters.dtMonitoringServicePrincipalId.value",
                "-o", "tsv"
            ) -AllowEmpty -SoftFail
            if ($deploymentPrincipal) { [void]$legacyPrincipalIds.Add($deploymentPrincipal.Trim()) }
        }
    }

    # Subscription-wide Event Grid subscriptions: only those delivering to this environment's Event Hubs.
    $preservedProducers = [System.Collections.Generic.List[string]]::new()
    $eventGridCandidates = @(
        Invoke-Az @(
            "eventgrid", "event-subscription", "list",
            "--source-resource-id", $subscriptionScope,
            "--query", "[?starts_with(name,'dynatrace-subscription-events')].{name:name,destination:destination.resourceId}",
            "-o", "json"
        ) -Json -AllowEmpty
    )
    $subscriptionEventGridEntries = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $eventGridCandidates) {
        if (Test-EnvironmentOwnedResourceId -ResourceId $entry.destination -SubscriptionId $SubscriptionId -EnvironmentId $EnvironmentId) {
            $subscriptionEventGridEntries.Add($entry)
        }
        else { $preservedProducers.Add("Event Grid subscription '$($entry.name)' -> $($entry.destination)") }
    }

    # Subscription Activity Log diagnostic settings: only those sending to this environment's Event Hubs.
    $subscriptionDiagnosticResponse = Invoke-Az @(
        "rest", "--method", "get",
        "--url", "$subscriptionScope/providers/Microsoft.Insights/diagnosticSettings?api-version=2021-05-01-preview",
        "-o", "json"
    ) -Json
    $subscriptionDiagnosticEntries = [System.Collections.Generic.List[object]]::new()
    foreach ($setting in @($subscriptionDiagnosticResponse.value | Where-Object { $_.name -like "dynatrace-activity-logs*" })) {
        $ruleId = Get-DiagnosticSettingEventHubRuleId $setting
        if (Test-EnvironmentOwnedResourceId -ResourceId $ruleId -SubscriptionId $SubscriptionId -EnvironmentId $EnvironmentId) {
            $subscriptionDiagnosticEntries.Add($setting)
        }
        else { $preservedProducers.Add("Activity Log setting '$($setting.name)' -> $ruleId") }
    }

    # Per-resource log settings. Diagnostic settings are extension resources, so
    # they are discovered per resource rather than with "az resource list".
    # Resources inside this environment's own resource groups are skipped; they
    # are removed together with the resource groups.
    $resourceDiagnosticEntries = [System.Collections.Generic.List[object]]::new()
    $subscriptionResourceIds = @(
        Invoke-Az @("resource", "list", "--subscription", $SubscriptionId, "--query", "[].id", "-o", "json") -Json -AllowEmpty
    )
    Write-Host "Scanning $($subscriptionResourceIds.Count) resources for Dynatrace resource-log settings..." -ForegroundColor DarkGray
    foreach ($resourceId in $subscriptionResourceIds) {
        if (Test-EnvironmentOwnedResourceId -ResourceId $resourceId -SubscriptionId $SubscriptionId -EnvironmentId $EnvironmentId) { continue }
        $settingsResponse = Invoke-Az @(
            "rest", "--method", "get",
            "--url", "$resourceId/providers/Microsoft.Insights/diagnosticSettings?api-version=2021-05-01-preview",
            "-o", "json"
        ) -Json -AllowEmpty -SoftFail
        if (-not $settingsResponse -or -not $settingsResponse.PSObject.Properties["value"]) { continue }
        foreach ($setting in @($settingsResponse.value | Where-Object { $_.name -like "dynatrace-resource-logs-*" })) {
            $ruleId = Get-DiagnosticSettingEventHubRuleId $setting
            if (Test-EnvironmentOwnedResourceId -ResourceId $ruleId -SubscriptionId $SubscriptionId -EnvironmentId $EnvironmentId) {
                $resourceDiagnosticEntries.Add([pscustomobject]@{ ResourceId = $resourceId; Name = $setting.name })
            }
            else { $preservedProducers.Add("Resource log setting '$($setting.name)' on $resourceId -> $ruleId") }
        }
    }

    # Monitoring Reader. Access is only removed when it is provably this tool's to
    # remove, and never while another Dynatrace environment still uses the principal.
    #   1. Marked assignments: created by this script version for an Entra app that
    #      this script created (marker in the assignment description).
    #   2. Legacy assignments: created by older versions, which left no marker. The
    #      principal is taken from this environment's deployment records and resource
    #      groups, and the assignment is removed only if the app's display name matches
    #      the name older versions generated (dynatrace-<env>-<subscription prefix>[-N]),
    #      or when -RemoveLegacyMonitoringReader is supplied.
    $marker = Get-OnboardingMarker $EnvironmentId
    $markedMonitoringReaderAssignments = @(
        Invoke-Az @(
            "role", "assignment", "list",
            "--role", "Monitoring Reader",
            "--scope", $subscriptionScope,
            "--query", "[?scope=='$subscriptionScope' && starts_with(to_string(description), '$marker')].{id:id,principalId:principalId}",
            "-o", "json"
        ) -Json -AllowEmpty
    )
    $monitoringReaderToRemove = [System.Collections.Generic.List[object]]::new()
    $monitoringReaderPreserved = [System.Collections.Generic.List[string]]::new()
    $handledPrincipals = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($assignment in $markedMonitoringReaderAssignments) {
        [void]$handledPrincipals.Add([string]$assignment.principalId)
        if (Test-PrincipalUsedByOtherEnvironment -PrincipalId $assignment.principalId -OtherResourceGroups $otherEnvironmentResourceGroups) {
            $monitoringReaderPreserved.Add("$($assignment.principalId) is still used by another Dynatrace environment")
        }
        else {
            $markedAppName = Invoke-Az @("ad", "sp", "show", "--id", $assignment.principalId, "--query", "displayName", "-o", "tsv") -AllowEmpty -SoftFail
            $monitoringReaderToRemove.Add([pscustomobject]@{ id = $assignment.id; principalId = $assignment.principalId; AppName = $markedAppName; Source = "created by this script" })
        }
    }

    # Older versions also granted Data Receiver on the environment's resource groups.
    foreach ($group in $monitoringResourceGroups) {
        $groupPrincipals = @(
            Invoke-Az @(
                "role", "assignment", "list",
                "--scope", $group.id,
                "--role", "Azure Event Hubs Data Receiver",
                "--query", "[].principalId",
                "-o", "json"
            ) -Json -AllowEmpty -SoftFail
        )
        foreach ($groupPrincipal in $groupPrincipals) { if ($groupPrincipal) { [void]$legacyPrincipalIds.Add([string]$groupPrincipal) } }
    }

    $subscriptionToken = $SubscriptionId.Replace("-", "").Substring(0, 8).ToLowerInvariant()
    $legacyAppNamePattern = '^dynatrace-{0}-{1}(-\d+)?$' -f [regex]::Escape($EnvironmentId.ToLowerInvariant()), [regex]::Escape($subscriptionToken)

    # Also catch Monitoring Reader assignments left by earlier failed runs that
    # never reached the ARM deployment or Data Receiver stage.
    $allSubscriptionMonitoringReader = @(
        Invoke-Az @(
            "role", "assignment", "list",
            "--role", "Monitoring Reader",
            "--scope", $subscriptionScope,
            "--query", "[?scope=='$subscriptionScope'].principalId",
            "-o", "json"
        ) -Json -AllowEmpty -SoftFail | Where-Object { $_ }
    )
    foreach ($subPrincipalId in $allSubscriptionMonitoringReader) {
        if ($handledPrincipals.Contains([string]$subPrincipalId) -or $legacyPrincipalIds.Contains([string]$subPrincipalId)) { continue }
        $candidateName = Invoke-Az @("ad", "sp", "show", "--id", [string]$subPrincipalId, "--query", "displayName", "-o", "tsv") -AllowEmpty -SoftFail
        if ($candidateName -and ($candidateName -imatch $legacyAppNamePattern)) {
            [void]$legacyPrincipalIds.Add([string]$subPrincipalId)
        }
    }

    foreach ($legacyPrincipalId in $legacyPrincipalIds) {
        if ($handledPrincipals.Contains($legacyPrincipalId)) { continue }
        $legacyAssignments = @(
            Invoke-Az @(
                "role", "assignment", "list",
                "--assignee-object-id", $legacyPrincipalId,
                "--role", "Monitoring Reader",
                "--scope", $subscriptionScope,
                "--query", "[?scope=='$subscriptionScope'].{id:id,principalId:principalId,description:description}",
                "-o", "json"
            ) -Json -AllowEmpty -SoftFail | Where-Object { $_ }
        )
        if ($legacyAssignments.Count -eq 0) { continue }

        # An assignment marked for a different environment belongs to that environment.
        $foreign = @($legacyAssignments | Where-Object { ([string]$_.description).StartsWith("dynatrace-onboarding;") -and -not ([string]$_.description).StartsWith($marker) })
        if ($foreign.Count -gt 0) {
            $monitoringReaderPreserved.Add("$legacyPrincipalId has an assignment marked for another environment")
            continue
        }

        if (Test-PrincipalUsedByOtherEnvironment -PrincipalId $legacyPrincipalId -OtherResourceGroups $otherEnvironmentResourceGroups) {
            $monitoringReaderPreserved.Add("$legacyPrincipalId (legacy) is still used by another Dynatrace environment")
            continue
        }

        $legacyDisplayName = Invoke-Az @("ad", "sp", "show", "--id", $legacyPrincipalId, "--query", "displayName", "-o", "tsv") -AllowEmpty -SoftFail
        $createdByOlderScript = [bool]$legacyDisplayName -and ($legacyDisplayName -imatch $legacyAppNamePattern)
        if ($createdByOlderScript -or $RemoveLegacyMonitoringReader) {
            $source = if ($createdByOlderScript) { "legacy; app '$legacyDisplayName' was created by an older script version" } else { "legacy; removed because -RemoveLegacyMonitoringReader was supplied (app '$legacyDisplayName')" }
            foreach ($legacyAssignment in $legacyAssignments) {
                $monitoringReaderToRemove.Add([pscustomobject]@{ id = $legacyAssignment.id; principalId = $legacyPrincipalId; AppName = $legacyDisplayName; Source = $source })
            }
        }
        else {
            $shownName = if ($legacyDisplayName) { $legacyDisplayName } else { "<unknown>" }
            $monitoringReaderPreserved.Add("$legacyPrincipalId (legacy, app '$shownName') - not recognized as created by an older script version; rerun with -RemoveLegacyMonitoringReader to remove")
        }
    }

    # ---- Itemized deletion plan -------------------------------------------------
    # Every item that will be deleted is listed by name and ID BEFORE confirmation.
    # Deleting a resource group deletes everything inside it, so its contents are
    # enumerated too (including anything someone added to the group later).
    $deletionPlan = [System.Collections.Generic.List[object]]::new()
    foreach ($group in $monitoringResourceGroups) {
        $groupContents = @(
            Invoke-Az @(
                "resource", "list",
                "--resource-group", $group.name,
                "--subscription", $SubscriptionId,
                "--query", "[].{name:name,type:type,id:id}",
                "-o", "json"
            ) -Json -AllowEmpty -SoftFail | Where-Object { $_ }
        )
        $deletionPlan.Add([pscustomobject]@{
            Category = "Resource groups (everything inside is deleted)"
            Name = $group.name
            Detail = "location $($group.location); $($group.id)"
            Children = @($groupContents | ForEach-Object { "$($_.type)  $($_.name)" })
        })
    }
    foreach ($entry in $subscriptionEventGridEntries) {
        $deletionPlan.Add([pscustomobject]@{
            Category = "Event Grid subscriptions (subscription scope)"
            Name = $entry.name
            Detail = "delivers to $($entry.destination)"
            Children = @()
        })
    }
    foreach ($entry in $subscriptionDiagnosticEntries) {
        $deletionPlan.Add([pscustomobject]@{
            Category = "Activity Log diagnostic settings (subscription scope)"
            Name = $entry.name
            Detail = "sends to $(Get-DiagnosticSettingEventHubRuleId $entry)"
            Children = @()
        })
    }
    foreach ($entry in $resourceDiagnosticEntries) {
        $deletionPlan.Add([pscustomobject]@{
            Category = "Resource log diagnostic settings"
            Name = $entry.Name
            Detail = "on $($entry.ResourceId)"
            Children = @()
        })
    }
    foreach ($entry in $monitoringDeployments) {
        $deletionPlan.Add([pscustomobject]@{
            Category = "Subscription deployment records (history only; no Azure resources)"
            Name = $entry.name
            Detail = [string]$entry.id
            Children = @()
        })
    }
    foreach ($entry in $monitoringReaderToRemove) {
        $appLabel = if ($entry.AppName) { "app '$($entry.AppName)'" } else { "app name unknown" }
        $deletionPlan.Add([pscustomobject]@{
            Category = "Monitoring Reader role assignments (subscription scope)"
            Name = "principal $($entry.principalId) - $appLabel"
            Detail = "$($entry.id) [$($entry.Source)]"
            Children = @()
        })
    }

    $childResourceCount = 0
    foreach ($planItem in $deletionPlan) { $childResourceCount += @($planItem.Children).Count }
    $totalItems = $deletionPlan.Count + $childResourceCount

    Write-Host ""
    Write-Host "================================================================" -ForegroundColor Red
    Write-Host " THE FOLLOWING WILL BE PERMANENTLY DELETED" -ForegroundColor Red
    Write-Host "================================================================" -ForegroundColor Red
    Write-Host "Subscription : $($account.name) ($SubscriptionId)"
    Write-Host "Environment  : $EnvironmentId"

    if ($deletionPlan.Count -eq 0) {
        Write-Host ""
        Write-Host "Nothing owned by environment '$EnvironmentId' was found in this subscription." -ForegroundColor Green
        # Check whether this environment exists in another accessible subscription so the user knows immediately.
        $otherSubs = @(
            Invoke-Az @("account", "list", "--query", "[?id!='$SubscriptionId'].{Name:name,Id:id}", "-o", "json") -Json -AllowEmpty -SoftFail | Where-Object { $_ }
        )
        $foundElsewhere = [System.Collections.Generic.List[string]]::new()
        foreach ($otherSub in $otherSubs) {
            $otherRgs = @(
                Invoke-Az @("group", "list", "--subscription", $otherSub.Id, "--query", "[?starts_with(name, '$resourceGroupPrefix')].name", "-o", "json") -Json -AllowEmpty -SoftFail | Where-Object { $_ }
            )
            if ($otherRgs.Count -gt 0) {
                $foundElsewhere.Add("$($otherSub.Name) ($($otherSub.Id)): $($otherRgs -join ', ')")
            }
        }
        if ($foundElsewhere.Count -gt 0) {
            Write-Host "Note: environment '$EnvironmentId' WAS found in another subscription:" -ForegroundColor Yellow
            foreach ($hit in $foundElsewhere) { Write-Host "  - $hit" -ForegroundColor Yellow }
            Write-Host "Rerun Delete and select that subscription if you meant to remove it there." -ForegroundColor Yellow
        }
    }
    else {
        $itemNumber = 0
        foreach ($categoryGroup in ($deletionPlan | Group-Object Category)) {
            Write-Host ""
            Write-Host "$($categoryGroup.Name) [$($categoryGroup.Count)]" -ForegroundColor Yellow
            foreach ($planItem in $categoryGroup.Group) {
                $itemNumber++
                Write-Host ("  [{0,2}] {1}" -f $itemNumber, $planItem.Name) -ForegroundColor White
                Write-Host "       $($planItem.Detail)" -ForegroundColor DarkGray
                $children = @($planItem.Children)
                if ($children.Count -gt 0) {
                    Write-Host "       Contains $($children.Count) resource(s) that will also be deleted:" -ForegroundColor DarkYellow
                    foreach ($child in $children) { Write-Host "         - $child" -ForegroundColor DarkYellow }
                }
                elseif ($planItem.Category -like "Resource groups*") {
                    Write-Host "       (empty or contents could not be listed)" -ForegroundColor DarkGray
                }
            }
        }
        Write-Host ""
        Write-Host "Total: $($deletionPlan.Count) item(s) listed above plus $childResourceCount resource(s) inside resource groups = $totalItems." -ForegroundColor Red
    }

    if ($preservedProducers.Count -gt 0 -or $monitoringReaderPreserved.Count -gt 0) {
        Write-Host ""
        Write-Host "PRESERVED (will NOT be deleted):" -ForegroundColor Cyan
        foreach ($item in $preservedProducers) { Write-Host "  - $item" -ForegroundColor Cyan }
        foreach ($item in $monitoringReaderPreserved) { Write-Host "  - Monitoring Reader: $item" -ForegroundColor Cyan }
    }
    Write-Host ""
    Write-Host "Never deleted: Entra applications, federated credentials and Dynatrace configurations. Monitoring Reader is removed only for apps that this or an older script version created (or with -RemoveLegacyMonitoringReader), and never while another environment uses the app." -ForegroundColor Cyan
    Write-Host ""

    # Record exactly what was shown, even if the run is cancelled at the prompt.
    $script:DeploymentReport.Outputs.DeletionPlan = @($deletionPlan)
    Save-DeploymentReport

    if ($deletionPlan.Count -eq 0) {
        $script:DeploymentReport.DeploymentStatus = "NOTHING_TO_DELETE"
        $script:DeploymentReport.CompletedUtc = (Get-Date).ToUniversalTime().ToString("o")
        Complete-CurrentStep -Status "COMPLETED"
        Save-DeploymentReport
        Write-Host "No deletion performed. Report: $script:ReportPath" -ForegroundColor Green
        return
    }

    if ($NonInteractive) {
        if (-not $ConfirmDelete) {
            throw "ConfirmDelete is required with Operation Delete in non-interactive mode. The $totalItems item(s) listed above were NOT deleted."
        }
    }
    else {
        $deleteConfirmation = (Read-Host "Type DELETE to permanently delete the $totalItems item(s) listed above").Trim()
        if ($deleteConfirmation -cne "DELETE") {
            throw "Deletion cancelled because confirmation was not entered exactly as DELETE. Nothing was deleted."
        }
    }

    Write-Step "Deleting Dynatrace monitoring resources"
    foreach ($eventGridEntry in $subscriptionEventGridEntries) {
        Invoke-Az @(
            "eventgrid", "event-subscription", "delete",
            "--name", $eventGridEntry.name,
            "--source-resource-id", $subscriptionScope
        ) -AllowEmpty | Out-Null
    }
    foreach ($diagnosticEntry in $subscriptionDiagnosticEntries) {
        Invoke-Az @(
            "rest", "--method", "delete",
            "--url", "$subscriptionScope/providers/Microsoft.Insights/diagnosticSettings/$($diagnosticEntry.name)?api-version=2021-05-01-preview",
            "-o", "none"
        ) -AllowEmpty | Out-Null
    }
    foreach ($diagnosticEntry in $resourceDiagnosticEntries) {
        # The setting's parent resource can disappear between discovery and deletion
        # (for example an Event Grid system topic that Azure removes on its own). The
        # setting is then already gone, so a 404 is the result we wanted.
        $script:LastAzSoftFail = $null
        $deleteResult = Invoke-Az @(
            "rest", "--method", "delete",
            "--url", "$($diagnosticEntry.ResourceId)/providers/Microsoft.Insights/diagnosticSettings/$($diagnosticEntry.Name)?api-version=2021-05-01-preview",
            "-o", "none"
        ) -AllowEmpty -SoftFail
        if ($null -eq $deleteResult -and $script:LastAzSoftFail -match 'ResourceNotFound') {
            Write-Host "[OK] Diagnostic setting '$($diagnosticEntry.Name)' was already gone: $($diagnosticEntry.ResourceId)" -ForegroundColor Green
            continue
        }
        if ($null -eq $deleteResult -and $script:LastAzSoftFail) {
            throw "Failed to delete diagnostic setting '$($diagnosticEntry.Name)' on $($diagnosticEntry.ResourceId): $($script:LastAzSoftFail)"
        }
    }

    foreach ($assignment in $monitoringReaderToRemove) {
        Invoke-Az @("role", "assignment", "delete", "--ids", $assignment.id) -AllowEmpty | Out-Null
    }

    foreach ($deployment in $monitoringDeployments) {
        Invoke-Az @(
            "deployment", "sub", "delete",
            "--subscription", $SubscriptionId,
            "--name", $deployment.name
        ) -AllowEmpty | Out-Null
    }
    foreach ($group in $monitoringResourceGroups) {
        Invoke-Az @(
            "group", "delete",
            "--subscription", $SubscriptionId,
            "--name", $group.name,
            "--yes"
        ) -AllowEmpty | Out-Null
    }

    $deletionReport = [pscustomobject]@{
        DeploymentStatus = "DELETED"
        SubscriptionId = $SubscriptionId
        EnvironmentId = $EnvironmentId
        ResourceGroupsDeleted = @($monitoringResourceGroups | ForEach-Object { $_.name })
        EventGridSubscriptionsDeleted = @($subscriptionEventGridEntries | ForEach-Object { $_.name })
        ActivityLogSettingsDeleted = @($subscriptionDiagnosticEntries | ForEach-Object { $_.name })
        ResourceLogSettingsDeleted = @($resourceDiagnosticEntries | ForEach-Object { $_.Name })
        DeploymentRecordsDeleted = @($monitoringDeployments | ForEach-Object { $_.name })
        MonitoringReaderAssignmentsRemoved = @($monitoringReaderToRemove | ForEach-Object { "$($_.id) [$($_.Source)]" })
        MonitoringReaderAssignmentsPreserved = @($monitoringReaderPreserved)
        ProducersPreservedForOtherEnvironments = @($preservedProducers)
        SharedIdentityPreserved = $true
    }
    $script:DeploymentReport.Outputs.Deletion = $deletionReport
    $script:DeploymentReport.DeploymentStatus = "DELETED"
    $script:DeploymentReport.CompletedUtc = (Get-Date).ToUniversalTime().ToString("o")
    Complete-CurrentStep -Status "COMPLETED"
    Save-DeploymentReport
    $deletionReport | Format-List
    Write-Host "Deletion completed. Report: $script:ReportPath" -ForegroundColor Green
    return
}

if ($Operation -eq "ResourceLogs") {
    $EnvironmentId = Read-Required "Dynatrace environment ID used during setup (example: abc12345)" $EnvironmentId
    Assert-EnvironmentId $EnvironmentId
    $script:DeploymentReport.SubscriptionId = $SubscriptionId
    $script:DeploymentReport.EnvironmentId = $EnvironmentId

    Write-Host ""
    Write-Host "This only updates resource-log diagnostic settings for environment '$EnvironmentId'." -ForegroundColor Cyan
    Write-Host "Activity Logs, Event Grid, the Entra app, and Event Hubs are left as they are." -ForegroundColor Cyan
    Write-Host "A resource you do not select keeps the categories it already forwards." -ForegroundColor Cyan
    Write-Host "A resource you select is set to only the categories you pick this time." -ForegroundColor Cyan
    Write-Host ""

    Write-Step "Discovering existing Event Hubs for this environment"
    $infra = @(Get-ExistingEnvironmentInfrastructure -SubscriptionId $SubscriptionId -EnvironmentId $EnvironmentId)
    if ($infra.Count -eq 0) {
        throw "No Event Hubs for environment '$EnvironmentId' were found in subscription '$SubscriptionId'. Run Setup before selecting resource logs."
    }
    $infra | Format-Table Location, ResourceGroup, Namespace -AutoSize

    $resourceLogDiscovery = Get-AzureResourceLogOptions `
        -SubscriptionId $SubscriptionId `
        -Infrastructure $infra
    $selectedResourceLogOptions = @(Select-AzureResourceLogOptions -Options $resourceLogDiscovery.Options)
    $resourceLogResults = @(
        Enable-SelectedAzureResourceLogs `
            -SelectedOptions $selectedResourceLogOptions `
            -EnvironmentId $EnvironmentId
    )

    if ($resourceLogResults.Count -gt 0) {
        $resourceLogResults |
            Format-Table ResourceName, ResourceType, Location, Categories, EventHubNamespace, Status -AutoSize
    }
    else {
        Write-Host "No resource log categories were changed." -ForegroundColor Green
    }

    $failedResourceLogs = @($resourceLogResults | Where-Object { $_.Status -eq "Failed" })
    $script:DeploymentReport.Outputs.ResourceLogInfrastructure = @($infra)
    $script:DeploymentReport.Outputs.ResourceLogOptionsDiscovered = @($resourceLogDiscovery.Options)
    $script:DeploymentReport.Outputs.ResourceLogResourcesSkipped = @($resourceLogDiscovery.Skipped)
    $script:DeploymentReport.Outputs.ResourceLogForwarding = @($resourceLogResults)
    $script:DeploymentReport.CompletedUtc = (Get-Date).ToUniversalTime().ToString("o")

    if ($failedResourceLogs.Count -gt 0) {
        $script:DeploymentReport.DeploymentStatus = "FAILED"
        Complete-CurrentStep -Status "FAILED" -Message "$($failedResourceLogs.Count) resource log setting(s) failed."
        Save-DeploymentReport
        throw "$($failedResourceLogs.Count) resource log setting(s) failed. Report: $script:ReportPath"
    }

    $script:DeploymentReport.DeploymentStatus = "SUCCEEDED"
    Complete-CurrentStep -Status "COMPLETED"
    Save-DeploymentReport
    Write-Host "Resource log selection completed. Report: $script:ReportPath" -ForegroundColor Green
    return
}

# ---- Dynatrace environment type (PROD / DEV) --------------------------------
if (-not $EnvironmentType) {
    if ($NonInteractive) { throw "EnvironmentType (PROD or DEV) is required in non-interactive mode." }
    do {
        $envTypeInput = (Read-Host "Dynatrace environment type? [PROD/DEV]").Trim().ToUpper()
    } until ($envTypeInput -eq 'PROD' -or $envTypeInput -eq 'DEV')
    $EnvironmentType = $envTypeInput
}

# ---- Dynatrace environment ID -----------------------------------------------
$EnvironmentId = Read-Required "Dynatrace environment ID (example: abc12345)" $EnvironmentId
Assert-EnvironmentId $EnvironmentId

# ---- Derive the full Dynatrace host from type + ID --------------------------
$DynatraceEnvironmentHost = switch ($EnvironmentType) {
    'PROD' { "$EnvironmentId.apps.dynatrace.com" }
    'DEV'  { "$EnvironmentId.sprint.apps.dynatracelabs.com" }
}
Write-Host ""
Write-Host "Dynatrace environment host : $DynatraceEnvironmentHost" -ForegroundColor Cyan
Write-Host ""
if (-not $Locations -or $Locations.Count -eq 0) {
    if ($NonInteractive) { throw "At least one Azure location is required." }

    Write-Step "Select Azure location(s) available to this subscription"

    $availableLocations = @(
        Invoke-Az @(
            "account","list-locations",
            "--query","sort_by([].{Name:name,DisplayName:displayName}, &DisplayName)",
            "-o","json"
        ) -Json
    )

    if ($availableLocations.Count -eq 0) {
        throw "Azure returned no locations for subscription $SubscriptionId."
    }

    # Build a location → resource-count lookup (single API call, best-effort)
    $locationCounts = @{}
    try {
        $allResources = @(Invoke-Az @("resource","list","--subscription",$SubscriptionId,"--query","[].location","-o","json") -Json)
        foreach ($loc in $allResources) { $locationCounts[$loc] = ($locationCounts[$loc] ?? 0) + 1 }
    } catch {
        Write-Verbose "Could not retrieve resource counts: $_"
    }

    for ($i = 0; $i -lt $availableLocations.Count; $i++) {
        $locName  = $availableLocations[$i].Name
        $count    = $locationCounts[$locName] ?? 0
        $countStr = if ($count -gt 0) { " — $count resource$(if ($count -ne 1) {'s'})" } else { "" }
        Write-Host ("[{0,2}] {1} ({2}){3}" -f ($i + 1), $availableLocations[$i].DisplayName, $locName, $countStr)
    }

    Write-Host ""
    Write-Host "Select one or more locations by number." -ForegroundColor Cyan
    Write-Host "Examples: 1   1,4,7   2-5   1,3-5" -ForegroundColor DarkGray

    do {
        $selection = Read-Host "Azure location selection"
        $selectedIndexes = New-Object System.Collections.Generic.List[int]
        $validSelection = $true

        foreach ($part in ($selection -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
            if ($part -match '^(\d+)-(\d+)$') {
                $start = [int]$Matches[1]
                $end = [int]$Matches[2]
                if ($start -lt 1 -or $end -gt $availableLocations.Count -or $start -gt $end) {
                    $validSelection = $false; break
                }
                foreach ($n in $start..$end) { $selectedIndexes.Add($n - 1) }
            }
            elseif ($part -match '^\d+$') {
                $n = [int]$part
                if ($n -lt 1 -or $n -gt $availableLocations.Count) {
                    $validSelection = $false; break
                }
                $selectedIndexes.Add($n - 1)
            }
            else {
                $validSelection = $false; break
            }
        }

        if (-not $validSelection -or $selectedIndexes.Count -eq 0) {
            Write-Warning "Invalid selection. Enter one or more numbers/ranges from the list."
        }
    } until ($validSelection -and $selectedIndexes.Count -gt 0)

    $Locations = @(
        $selectedIndexes |
            Select-Object -Unique |
            ForEach-Object { $availableLocations[$_].Name }
    )

    Write-Host "Selected Azure location(s): $($Locations -join ', ')" -ForegroundColor Green
}
$configuredClientId = $ApplicationClientId
if (-not $MonitoringConfigurationId) {
    if ($NonInteractive) {
        throw "MonitoringConfigurationId must be supplied in non-interactive mode."
    }

# DynatraceEnvironmentHost is already derived from EnvironmentType + EnvironmentId above.

    if (-not $DynatracePlatformToken) {
        $DynatracePlatformToken = Read-Host "Dynatrace Platform token (Settings + Extensions permissions)" -AsSecureString
    }

    $plainSelectionToken = Get-PlainText $DynatracePlatformToken
    if ([string]::IsNullOrWhiteSpace($plainSelectionToken)) {
        throw "Dynatrace Platform token is required to retrieve monitoring configurations."
    }

    $selectedMonitoringConfiguration = Select-DynatraceMonitoringConfiguration `
        -EnvironmentHost $DynatraceEnvironmentHost `
        -Token $plainSelectionToken

    $MonitoringConfigurationId = $selectedMonitoringConfiguration.objectId
    if (
        $selectedMonitoringConfiguration.value.PSObject.Properties["azure"] -and
        $selectedMonitoringConfiguration.value.azure.PSObject.Properties["credentials"]
    ) {
        $configuredClientIds = @(
            $selectedMonitoringConfiguration.value.azure.credentials |
                Where-Object {
                    -not $_.PSObject.Properties["enabled"] -or $_.enabled
                } |
                Where-Object { $_.PSObject.Properties["servicePrincipalId"] } |
                ForEach-Object { $_.servicePrincipalId } |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
                Select-Object -Unique
        )
        if ($configuredClientIds.Count -eq 1) {
            $configuredClientId = $configuredClientIds[0]
            Write-Host "Dynatrace-configured application ID: $configuredClientId" -ForegroundColor Green
        }
        elseif ($configuredClientIds.Count -gt 1) {
            throw "The selected monitoring configuration has multiple enabled Azure identities. Supply -ApplicationClientId to select the identity for this subscription."
        }
    }

    Write-Host "Selected Monitoring Configuration ID: $MonitoringConfigurationId" -ForegroundColor Green
}

if (-not (Test-Path $ArmTemplatePath -PathType Leaf)) { throw "ARM template not found: $ArmTemplatePath" }

$sizing = $null
if (-not $Size -and -not $NonInteractive) {
    $sizing = Select-EventHubsSizing
    $Size = $sizing.Size
    $SkuName = $sizing.SkuName
    $SkuCapacity = $sizing.SkuCapacity
    $MaximumThroughputUnits = $sizing.MaximumThroughputUnits
    $LogPartitions = $sizing.LogPartitions
    $EventPartitions = $sizing.EventPartitions
    $LogRetentionDays = $sizing.LogRetentionDays
    $EventRetentionDays = $sizing.EventRetentionDays
}
elseif (-not $Size -and $NonInteractive) {
    $Size = "Small"
}

if ($Size -ne "Custom" -and -not $sizing) {
    switch ($Size) {
        "DevTest" { $SkuName="Standard"; $SkuCapacity=1; $MaximumThroughputUnits=1; $LogPartitions=1; $EventPartitions=1 }
        "Small"   { $SkuName="Standard"; $SkuCapacity=1; $MaximumThroughputUnits=4; $LogPartitions=4; $EventPartitions=1 }
        "Medium"  { $SkuName="Standard"; $SkuCapacity=1; $MaximumThroughputUnits=16; $LogPartitions=16; $EventPartitions=1 }
        "Large"   { $SkuName="Standard"; $SkuCapacity=1; $MaximumThroughputUnits=32; $LogPartitions=32; $EventPartitions=2 }
    }
}
if ([string]::IsNullOrWhiteSpace($ConsumerGroupName)) { throw "ConsumerGroupName cannot be empty." }
if ($SkuName -eq "Basic") { throw "Basic Event Hubs SKU supports only the default consumer group. Use Standard or Premium to create the '$ConsumerGroupName' consumer group." }
if (-not $PSBoundParameters.ContainsKey('EventHubNamespaceSuffix')) {
    # Deterministic (subscription + environment) so re-runs reuse the same namespaces.
    $EventHubNamespaceSuffix = Get-DeterministicNamespaceSuffix -SubscriptionId $SubscriptionId -EnvironmentId $EnvironmentId
}
if ($EventHubNamespaceSuffix -and $EventHubNamespaceSuffix -notmatch '^[a-z0-9-]{1,12}$') { throw "EventHubNamespaceSuffix must contain 1-12 lowercase letters, digits, or hyphens." }

Write-Host "Subscription: $($account.name)"
Write-Host "Regions: $($Locations -join ', ')"
Write-Host "Namespace suffix: $(if($EventHubNamespaceSuffix){$EventHubNamespaceSuffix}else{'<none>'})"

Write-Step "Registering Azure resource providers"
@("Microsoft.Insights","Microsoft.EventHub","Microsoft.EventGrid","Microsoft.Authorization") | ForEach-Object { Ensure-Provider $_ }

# -------------------- Identity --------------------
Write-Step "Creating or reusing the Microsoft Entra application"
$identity = Select-OrCreate-DynatraceEntraIdentity `
    -EnvironmentId $EnvironmentId `
    -SubscriptionId $SubscriptionId `
    -TenantId $account.tenantId `
    -ConfiguredClientId $configuredClientId `
    -RequestedAppName $AppName `
    -NonInteractive:$NonInteractive

$clientId = $identity.ClientId
$objectId = $identity.ObjectId
Write-Host "Identity action:        $($identity.Action)" -ForegroundColor Green
Write-Host "Application name:       $($identity.DisplayName)"
Write-Host "Application (client) ID: $clientId" -ForegroundColor Yellow
Write-Host "Directory (tenant) ID:  $($identity.TenantId)" -ForegroundColor Yellow
Write-Host "Principal (object) ID:  $objectId" -ForegroundColor Yellow

if (-not $NonInteractive) {
    Write-Step "Configure Dynatrace federated credential"
    Write-Host "Paste the exact issuer, subject, and audience generated by the Dynatrace Azure connection wizard. These are Dynatrace-generated values, not Azure selections." -ForegroundColor Cyan
    if (-not $FederatedIssuer) {
        # A DEV environment issues tokens from the labs issuer, PROD from token.dynatrace.com.
        $FederatedIssuer = if ($EnvironmentType -eq "DEV") { "https://hard.token.dynatracelabs.com" } else { "https://token.dynatrace.com" }
        Write-Host "Suggested issuer for ${EnvironmentType}: $FederatedIssuer" -ForegroundColor Cyan
        $FederatedIssuer = Read-Required "Dynatrace federated credential issuer" $FederatedIssuer
    }
    if (-not $FederatedSubject)  { $FederatedSubject  = Read-Required "Dynatrace federated credential subject" $FederatedSubject }
    if (-not $FederatedAudience) { $FederatedAudience = Read-Required "Dynatrace federated credential audience" $FederatedAudience }
}

$FederatedIssuer = if ($FederatedIssuer) { $FederatedIssuer.Trim() } else { $null }
$FederatedSubject = if ($FederatedSubject) { $FederatedSubject.Trim() } else { $null }
$FederatedAudience = Normalize-FederatedAudience $FederatedAudience

if ($FederatedIssuer -and $FederatedSubject -and $FederatedAudience) {
    $fcName = "Dynatrace-Federated-Credential"
    $fc = @{ name=$fcName; issuer=$FederatedIssuer; subject=$FederatedSubject; audiences=@($FederatedAudience); description="Dynatrace Clouds Azure connection" }
    $fcPath = Join-Path $script:TempDirectory "dt-federated-$([guid]::NewGuid()).json"
    $fc | ConvertTo-Json -Depth 5 | Set-Content $fcPath -Encoding utf8
    try {
        $existingFc = Invoke-Az @("ad","app","federated-credential","list","--id",$clientId,"--query","[?name=='$fcName'].name | [0]","-o","tsv") -AllowEmpty
        if ($existingFc) {
            Invoke-Az @("ad","app","federated-credential","update","--id",$clientId,"--federated-credential-id",$fcName,"--parameters","@$fcPath","-o","none") -AllowEmpty | Out-Null
        }
        else {
            Invoke-Az @("ad","app","federated-credential","create","--id",$clientId,"--parameters","@$fcPath","-o","none") -AllowEmpty | Out-Null
        }
    }
    finally {
        Remove-Item $fcPath -Force -ErrorAction SilentlyContinue
    }
    Write-Host "Federated credential configured." -ForegroundColor Green
}
else {
    throw "Federated issuer, subject, and audience are required to complete the Dynatrace workload identity."
}

Write-Step "Assigning Azure Monitoring Reader"
# Mark the assignment only when this script created the Entra application.
# Delete removes Monitoring Reader solely when it carries this marker, so an
# application created elsewhere (for example in the Dynatrace wizard) and shared
# with other environments never loses its access.
$monitoringReaderMarker = if ($identity.Action -eq "Created") { Get-OnboardingMarker $EnvironmentId } else { $null }
$monitoringReaderValidation = Ensure-Role `
    -ObjectId $objectId `
    -Role "Monitoring Reader" `
    -Scope $subscriptionScope `
    -Description $monitoringReaderMarker

if (-not $monitoringReaderValidation.Valid) {
    $failureReport = [pscustomobject]@{
        DeploymentStatus = "FAILED"
        FailureStage = "Azure RBAC"
        SubscriptionId = $SubscriptionId
        TenantId = $account.tenantId
        IdentityAction = $identity.Action
        IdentityDisplayName = $identity.DisplayName
        ApplicationClientId = $clientId
        PrincipalObjectId = $objectId
        EnvironmentId = $EnvironmentId
        MonitoringConfigurationId = $MonitoringConfigurationId
        Locations = $Locations
        MonitoringReader = $monitoringReaderValidation
        TimestampUtc = (Get-Date).ToUniversalTime().ToString("o")
    }

    $failureReportPath = Join-Path (Get-Location) "dynatrace-azure-onboarding-RBAC-FAILED-$([guid]::NewGuid()).json"
    $failureReport | ConvertTo-Json -Depth 20 | Set-Content $failureReportPath -Encoding utf8

    Write-Host "" 
    Write-Host "[FAILED] Monitoring Reader RBAC validation failed." -ForegroundColor Red
    $script:DeploymentReport.Outputs.RbacFailureReport = $failureReportPath
    Save-DeploymentReport
    Write-Host "RBAC failure report: $failureReportPath" -ForegroundColor Yellow
    Write-Host "Full troubleshooting report: $script:ReportPath" -ForegroundColor Yellow
    throw "Stopping before ARM deployment because Monitoring Reader validation failed."
}

# -------------------- Patch and deploy ARM --------------------
Write-Step "Preparing the ARM template with universal namespace suffix support"
$raw = Get-Content $ArmTemplatePath -Raw
$template = $raw | ConvertFrom-Json -Depth 100
$template = Add-SuffixSupportToTemplate $template
$tempTemplate = Join-Path $script:TempDirectory "dynatrace-eventhubs-$([guid]::NewGuid()).json"
$template | ConvertTo-Json -Depth 100 | Set-Content $tempTemplate -Encoding utf8

# Environment-scoped deployment name so Delete can attribute records to this environment.
$deploymentName = "dynatrace-eventhubs-$EnvironmentId-$(Get-Date -Format yyyyMMdd-HHmmss)"

# The template names its Data Receiver role assignment with a deterministic GUID.
# Azure rejects a second assignment for the same principal/role/scope under a
# different name (RoleAssignmentUpdateNotPermitted), so find locations where one
# already exists and tell the template to leave them alone.
$existingDataReceiverLocations = [System.Collections.Generic.List[string]]::new()
foreach ($location in $Locations) {
    $candidateGroup = "rg-dt-$EnvironmentId-$location"
    $groupExists = Invoke-Az @("group","exists","--name",$candidateGroup,"--subscription",$SubscriptionId,"-o","tsv")
    if ($groupExists -ne "true") { continue }
    $candidateScope = "/subscriptions/$SubscriptionId/resourceGroups/$candidateGroup"
    $existingAssignment = Invoke-Az @(
        "role","assignment","list",
        "--assignee-object-id",$objectId,
        "--role","Azure Event Hubs Data Receiver",
        "--scope",$candidateScope,
        "--query","[?scope=='$candidateScope'].id | [0]",
        "-o","tsv"
    ) -AllowEmpty
    if ($existingAssignment) {
        $existingDataReceiverLocations.Add($location)
        Write-Host "[OK] Data Receiver already assigned on $candidateGroup; the template will not recreate it." -ForegroundColor Green
    }
}

# Standard-tier Event Hubs cannot change partitionCount once the hub exists. A hub can
# exist before the template writes it (for example Azure Monitor auto-creates a missing
# hub with 4 partitions / 7 days as soon as a diagnostic setting delivers to it), and
# ARM then fails with "PartitionCount can only be changed on a Dedicated Event Hub
# cluster or Premium namespace". Adopt the partition count of any existing hub instead
# of sending a conflicting value. Returns $true when a requested value was changed.
function Get-ExistingHubPartitionCount {
    param([Parameter(Mandatory)][string]$ResourceGroup, [Parameter(Mandatory)][string]$HubName)

    $raw = Invoke-Az @("eventhubs","namespace","list","-g",$ResourceGroup,"--query","[].name","-o","tsv") -AllowEmpty -SoftFail
    $names = if ($raw) { @($raw -split "\r?\n" | Where-Object { $_ }) } else { @() }
    foreach ($name in $names) {
        $count = Invoke-Az @("eventhubs","eventhub","show","-g",$ResourceGroup,"--namespace-name",$name,"-n",$HubName,"--query","partitionCount","-o","tsv") -AllowEmpty -SoftFail
        $parsed = 0
        if ($count -and [int]::TryParse($count.Trim(), [ref]$parsed)) { $parsed }
    }
}

function Resolve-ExistingHubPartitionCounts {
    $existingLogs = [System.Collections.Generic.List[int]]::new()
    $existingEvents = [System.Collections.Generic.List[int]]::new()
    foreach ($location in $Locations) {
        $group = "rg-dt-$EnvironmentId-$location"
        $groupPresent = Invoke-Az @("group","exists","--name",$group,"--subscription",$SubscriptionId,"-o","tsv")
        if ($groupPresent -ne "true") { continue }
        foreach ($count in @(Get-ExistingHubPartitionCount -ResourceGroup $group -HubName "dt-logs-evh")) { $existingLogs.Add([int]$count) }
        foreach ($count in @(Get-ExistingHubPartitionCount -ResourceGroup $group -HubName "dt-events-evh")) { $existingEvents.Add([int]$count) }
    }

    $changed = $false
    $logValues = @($existingLogs | Select-Object -Unique)
    if ($logValues.Count -gt 1) {
        throw "dt-logs-evh already exists with different partition counts ($($logValues -join ', ')) across locations, but one value is deployed to all locations. Run Delete for environment '$EnvironmentId' and then Setup again."
    }
    if ($logValues.Count -eq 1 -and $logValues[0] -ne $script:LogPartitions) {
        Write-Warning "dt-logs-evh already exists with $($logValues[0]) partition(s). Standard-tier partition count cannot be changed, so $($logValues[0]) is kept instead of the requested $($script:LogPartitions). Run Delete and then Setup to recreate it with a different count."
        $script:LogPartitions = $logValues[0]
        $changed = $true
    }

    $eventValues = @($existingEvents | Select-Object -Unique)
    if ($eventValues.Count -gt 1) {
        throw "dt-events-evh already exists with different partition counts ($($eventValues -join ', ')) across locations, but one value is deployed to all locations. Run Delete for environment '$EnvironmentId' and then Setup again."
    }
    if ($eventValues.Count -eq 1 -and $eventValues[0] -ne $script:EventPartitions) {
        if ($eventValues[0] -lt 1 -or $eventValues[0] -gt 2) {
            throw "dt-events-evh already exists with $($eventValues[0]) partitions, but the template supports 1 or 2 and Standard-tier partition count cannot be changed. Run Delete for environment '$EnvironmentId' and then Setup again."
        }
        Write-Warning "dt-events-evh already exists with $($eventValues[0]) partition(s). Standard-tier partition count cannot be changed, so $($eventValues[0]) is kept instead of the requested $($script:EventPartitions)."
        $script:EventPartitions = $eventValues[0]
        $changed = $true
    }
    return $changed
}

[void](Resolve-ExistingHubPartitionCounts)

$parameterDocument = @{
    '$schema'="https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#"
    contentVersion="1.0.0.0"
    parameters=@{
        locations=@{value=@($Locations)}
        dtTenantId=@{value=$EnvironmentId}
        dtConfigId=@{value=$MonitoringConfigurationId}
        dtMonitoringServicePrincipalId=@{value=$objectId}
        existingDataReceiverLocations=@{value=@($existingDataReceiverLocations)}
        evhnsSuffix=@{value=$EventHubNamespaceSuffix}
        skuName=@{value=$SkuName}
        skuCapacity=@{value=$SkuCapacity}
        maximumThroughputUnits=@{value=$MaximumThroughputUnits}
        evhLogsPartitionCount=@{value=$LogPartitions}
        evhLogsRetentionInDays=@{value=$LogRetentionDays}
        evhEventsPartitionCount=@{value=$EventPartitions}
        evhEventsRetentionInDays=@{value=$EventRetentionDays}
        tags=@{value=$Tags}
    }
}
$parameterPath = Join-Path $script:TempDirectory "$deploymentName.parameters.json"
$parameterDocument | ConvertTo-Json -Depth 20 | Set-Content $parameterPath -Encoding utf8
try {
    if (-not $SkipWhatIf) { Invoke-Az @("deployment","sub","what-if","--name",$deploymentName,"--location",$Locations[0],"--template-file",$tempTemplate,"--parameters","@$parameterPath","-o","none") -AllowEmpty | Out-Null }
    Write-Step "Deploying Event Hubs with the subscription-level ARM template"
    try {
        $deployment = Invoke-Az @("deployment","sub","create","--name",$deploymentName,"--location",$Locations[0],"--template-file",$tempTemplate,"--parameters","@$parameterPath","-o","json") -Json
    }
    catch {
        # A hub appeared between the pre-check and the template write. Adopt its
        # partition count and retry once; anything else is a real failure.
        if ($_.Exception.Message -notmatch 'PartitionCount can only be changed') { throw }
        Write-Warning "Azure rejected the partition count because an Event Hub already exists. Re-reading existing hubs and retrying once."
        if (-not (Resolve-ExistingHubPartitionCounts)) { throw }
        $parameterDocument.parameters.evhLogsPartitionCount.value = $LogPartitions
        $parameterDocument.parameters.evhEventsPartitionCount.value = $EventPartitions
        $parameterDocument | ConvertTo-Json -Depth 20 | Set-Content $parameterPath -Encoding utf8
        $deployment = Invoke-Az @("deployment","sub","create","--name",$deploymentName,"--location",$Locations[0],"--template-file",$tempTemplate,"--parameters","@$parameterPath","-o","json") -Json
    }
} finally {
    Remove-Item $tempTemplate,$parameterPath -Force -ErrorAction SilentlyContinue
}
if ($deployment.properties.provisioningState -ne "Succeeded") { throw "ARM deployment state: $($deployment.properties.provisioningState)" }
$namespaces = @($deployment.properties.outputs.deployedNamespaces.value)
if ($namespaces.Count -ne $Locations.Count) { throw "ARM returned $($namespaces.Count) namespaces for $($Locations.Count) locations." }

# -------------------- Discover and validate ARM output --------------------
Write-Step "Validating ARM resources, tags, Event Hubs, and resource-group RBAC"
$infra = for ($i=0; $i -lt $Locations.Count; $i++) {
    $location = $Locations[$i]
    $rg = "rg-dt-$EnvironmentId-$location"
    $nsName = $namespaces[$i]
    $rgObj = Invoke-Az @("group","show","-n",$rg,"-o","json") -Json
    $ns = Invoke-Az @("eventhubs","namespace","show","-g",$rg,"-n",$nsName,"-o","json") -Json
    $logs = Invoke-Az @("eventhubs","eventhub","show","-g",$rg,"--namespace-name",$nsName,"-n","dt-logs-evh","-o","json") -Json
    $events = Invoke-Az @("eventhubs","eventhub","show","-g",$rg,"--namespace-name",$nsName,"-n","dt-events-evh","-o","json") -Json
    $rgId = "/subscriptions/$SubscriptionId/resourceGroups/$rg"
    $role = Invoke-Az @("role","assignment","list","--assignee-object-id",$objectId,"--scope",$rgId,"--role","Azure Event Hubs Data Receiver","--query","[0].id","-o","tsv") -AllowEmpty
    $rgEnvTag = if ($rgObj.tags -and $rgObj.tags.PSObject.Properties["dt-environment"]) { $rgObj.tags.'dt-environment' } else { $null }
    $nsEnvTag = if ($ns.tags -and $ns.tags.PSObject.Properties["dt-environment"]) { $ns.tags.'dt-environment' } else { $null }
    [pscustomobject]@{
        Location=$location; ResourceGroup=$rg; Namespace=$nsName; NamespaceId=$ns.id
        LogsHub=$logs.name; EventsHub=$events.name
        ManagedBy=$ns.tags.'managed-by'; ConfigId=$ns.tags.'dt-log-ingest-activated'; EnvironmentTag=$nsEnvTag
        DataReceiverRole=[bool]$role
        RgEnvironmentTag=$rgEnvTag
        ProvisioningState=$ns.provisioningState
        Failed=@(
            if ($ns.provisioningState -ne "Succeeded") { "namespace provisioningState is '$($ns.provisioningState)'" }
            if ($logs.name -ne "dt-logs-evh") { "event hub dt-logs-evh missing" }
            if ($events.name -ne "dt-events-evh") { "event hub dt-events-evh missing" }
            if ($ns.tags.'managed-by' -ne "dynatrace") { "namespace tag managed-by is '$($ns.tags.'managed-by')', expected 'dynatrace'" }
            if ($ns.tags.'dt-log-ingest-activated' -ne $MonitoringConfigurationId) { "namespace tag dt-log-ingest-activated is '$($ns.tags.'dt-log-ingest-activated')', expected '$MonitoringConfigurationId'" }
            if ($rgEnvTag -ne $EnvironmentId) { "resource group $rg tag dt-environment is '$rgEnvTag', expected '$EnvironmentId'" }
            if ($nsEnvTag -ne $EnvironmentId) { "namespace tag dt-environment is '$nsEnvTag', expected '$EnvironmentId'" }
            if (-not [bool]$role) { "Azure Event Hubs Data Receiver is not assigned on $rg" }
        )
        Valid=($ns.provisioningState -eq "Succeeded" -and $logs.name -eq "dt-logs-evh" -and $events.name -eq "dt-events-evh" -and $ns.tags.'managed-by' -eq "dynatrace" -and $ns.tags.'dt-log-ingest-activated' -eq $MonitoringConfigurationId -and $rgEnvTag -eq $EnvironmentId -and $nsEnvTag -eq $EnvironmentId -and [bool]$role)
    }
}
$infra | Format-Table Location,Namespace,LogsHub,EventsHub,DataReceiverRole,EnvironmentTag,RgEnvironmentTag,Valid -AutoSize
$invalidInfra = @($infra | Where-Object {-not $_.Valid})
if ($invalidInfra.Count) {
    $reasons = foreach ($bad in $invalidInfra) { foreach ($reason in $bad.Failed) { "  - [$($bad.Location)] $reason" } }
    throw ("One or more regional Event Hubs deployments failed infrastructure validation:`n" + ($reasons -join "`n"))
}

# -------------------- Consumer groups --------------------
Write-Step "Creating dedicated Dynatrace consumer groups"
$consumerGroups = @(
    foreach ($item in $infra) {
        foreach ($hub in @("dt-logs-evh", "dt-events-evh")) {
            Ensure-ConsumerGroup `
                -ResourceGroup $item.ResourceGroup `
                -Namespace $item.Namespace `
                -EventHub $hub `
                -Name $ConsumerGroupName
        }
    }
)
$consumerGroups | Format-Table ResourceGroup,Namespace,EventHub,Name,Action,Valid -AutoSize
if ($consumerGroups.Count -ne ($infra.Count * 2) -or @($consumerGroups | Where-Object { -not $_.Valid }).Count) {
    throw "One or more dedicated Dynatrace consumer groups failed validation."
}

# -------------------- Producers --------------------
if (-not $SkipProducerConfiguration) {
    Write-Step "Configuring Activity Log and Event Grid producers"
    $primary = $infra[0]
    $sendRule = "dynatrace-diagnostic-send"
    Invoke-Az @("eventhubs","namespace","authorization-rule","create","-g",$primary.ResourceGroup,"--namespace-name",$primary.Namespace,"-n",$sendRule,"--rights","Send","-o","none") -AllowEmpty | Out-Null
    $ruleId = Invoke-Az @("eventhubs","namespace","authorization-rule","show","-g",$primary.ResourceGroup,"--namespace-name",$primary.Namespace,"-n",$sendRule,"--query","id","-o","tsv")
    $categories = @("Administrative","Security","ServiceHealth","Alert","Recommendation","Policy","Autoscale","ResourceHealth") | ForEach-Object { @{category=$_;enabled=$true} }
    $diagBody = @{properties=@{eventHubAuthorizationRuleId=$ruleId;eventHubName="dt-logs-evh";logs=$categories}}
    $diagPath = Join-Path $script:TempDirectory "dt-diag-$([guid]::NewGuid()).json"
    $diagBody | ConvertTo-Json -Depth 10 | Set-Content $diagPath -Encoding utf8
    # Producer names include the environment ID so a second environment in the
    # same subscription gets its own producers instead of overwriting the first.
    $activityLogSettingName = "dynatrace-activity-logs-$EnvironmentId"
    try { Invoke-Az @("rest","--method","put","--url","$subscriptionScope/providers/Microsoft.Insights/diagnosticSettings/${activityLogSettingName}?api-version=2021-05-01-preview","--body","@$diagPath","-o","none") -AllowEmpty | Out-Null }
    finally { Remove-Item $diagPath -Force -ErrorAction SilentlyContinue }

    $hubId = "$($primary.NamespaceId)/eventhubs/dt-events-evh"
    $eventSub = "dynatrace-subscription-events-$EnvironmentId"
    $exists = Invoke-Az @(
        "eventgrid", "event-subscription", "list",
        "--source-resource-id", $subscriptionScope,
        "--query", "[?name=='$eventSub'].name | [0]",
        "-o", "tsv"
    ) -AllowEmpty
    # "az eventgrid event-subscription update" cannot change the delivery schema (only
    # "create" accepts --event-delivery-schema). Update in place when the existing
    # subscription already uses CloudEvents 1.0; otherwise recreate it.
    $needsCreate = -not $exists
    if ($exists) {
        $currentSchema = Invoke-Az @(
            "eventgrid", "event-subscription", "show",
            "--name", $eventSub,
            "--source-resource-id", $subscriptionScope,
            "--query", "eventDeliverySchema",
            "-o", "tsv"
        ) -AllowEmpty
        if ($currentSchema -ne "CloudEventSchemaV1_0") {
            Write-Host "Event Grid subscription '$eventSub' uses schema '$currentSchema'; recreating it with CloudEvents 1.0." -ForegroundColor Yellow
            Invoke-Az @("eventgrid", "event-subscription", "delete", "--name", $eventSub, "--source-resource-id", $subscriptionScope) -AllowEmpty | Out-Null
            $needsCreate = $true
        }
    }

    if ($needsCreate) {
        Invoke-Az @(
            "eventgrid", "event-subscription", "create",
            "--name", $eventSub,
            "--source-resource-id", $subscriptionScope,
            "--endpoint-type", "eventhub",
            "--endpoint", $hubId,
            "--event-delivery-schema", "cloudeventschemav1_0",
            "--labels", "dt-environment=$EnvironmentId", "managed-by=dynatrace",
            "-o", "none"
        ) -AllowEmpty | Out-Null
    }
    else {
        Invoke-Az @(
            "eventgrid", "event-subscription", "update",
            "--name", $eventSub,
            "--source-resource-id", $subscriptionScope,
            "--endpoint-type", "eventhub",
            "--endpoint", $hubId,
            "--labels", "dt-environment=$EnvironmentId", "managed-by=dynatrace",
            "-o", "none"
        ) -AllowEmpty | Out-Null
    }

    # Migrate fixed-name producers created by older script versions. They are
    # removed only if they point at THIS environment's Event Hubs; a legacy
    # producer that belongs to another environment is left untouched.
    $legacyEventSub = Invoke-Az @(
        "eventgrid", "event-subscription", "list",
        "--source-resource-id", $subscriptionScope,
        "--query", "[?name=='dynatrace-subscription-events'].{name:name,destination:destination.resourceId} | [0]",
        "-o", "json"
    ) -Json -AllowEmpty
    if ($legacyEventSub -and (Test-EnvironmentOwnedResourceId -ResourceId $legacyEventSub.destination -SubscriptionId $SubscriptionId -EnvironmentId $EnvironmentId)) {
        Invoke-Az @("eventgrid", "event-subscription", "delete", "--name", "dynatrace-subscription-events", "--source-resource-id", $subscriptionScope) -AllowEmpty | Out-Null
        Write-Host "Migrated legacy Event Grid subscription 'dynatrace-subscription-events' to '$eventSub'." -ForegroundColor Green
    }
    $legacyDiagnostic = Invoke-Az @(
        "rest", "--method", "get",
        "--url", "$subscriptionScope/providers/Microsoft.Insights/diagnosticSettings/dynatrace-activity-logs?api-version=2021-05-01-preview",
        "-o", "json"
    ) -Json -AllowEmpty -SoftFail
    if ($legacyDiagnostic -and (Test-EnvironmentOwnedResourceId -ResourceId (Get-DiagnosticSettingEventHubRuleId $legacyDiagnostic) -SubscriptionId $SubscriptionId -EnvironmentId $EnvironmentId)) {
        Invoke-Az @("rest", "--method", "delete", "--url", "$subscriptionScope/providers/Microsoft.Insights/diagnosticSettings/dynatrace-activity-logs?api-version=2021-05-01-preview", "-o", "none") -AllowEmpty | Out-Null
        Write-Host "Migrated legacy Activity Log setting 'dynatrace-activity-logs' to '$activityLogSettingName'." -ForegroundColor Green
    }

    # Remove resource-group-scoped subscriptions created by older script versions
    # only after the subscription-scoped replacement succeeds.
    foreach ($item in $infra) {
        $legacySource = "/subscriptions/$SubscriptionId/resourceGroups/$($item.ResourceGroup)"
        $legacyName = "dynatrace-events-$($item.Location)"
        $legacyExists = Invoke-Az @(
            "eventgrid", "event-subscription", "list",
            "--source-resource-id", $legacySource,
            "--query", "[?name=='$legacyName'].name | [0]",
            "-o", "tsv"
        ) -AllowEmpty
        if ($legacyExists) {
            Invoke-Az @(
                "eventgrid", "event-subscription", "delete",
                "--name", $legacyName,
                "--source-resource-id", $legacySource,
                "-o", "none"
            ) -AllowEmpty | Out-Null
        }
    }
    Write-Host "Subscription-wide Activity Logs and CloudEvents 1.0 producers configured with dedicated Dynatrace consumer groups." -ForegroundColor Green
}

# -------------------- Resource log selection and forwarding --------------------
$resourceLogDiscovery = Get-AzureResourceLogOptions `
    -SubscriptionId $SubscriptionId `
    -Infrastructure $infra

$selectedResourceLogOptions = @()
$resourceLogResults = @()

if (-not $NonInteractive) {
    $selectedResourceLogOptions = Select-AzureResourceLogOptions `
        -Options $resourceLogDiscovery.Options

    $resourceLogResults = Enable-SelectedAzureResourceLogs `
        -SelectedOptions $selectedResourceLogOptions `
        -EnvironmentId $EnvironmentId

    if ($resourceLogResults.Count -gt 0) {
        $resourceLogResults |
            Format-Table ResourceName, ResourceType, Location, Categories, EventHubNamespace, Status -AutoSize
    }
}
else {
    Write-Warning "Resource-log selection was skipped in non-interactive mode. Run interactively to select resource log categories."
}

# -------------------- Validation --------------------
# Every check records PASS, FAIL or SKIPPED. A run is only reported as SUCCEEDED
# when no check failed.
$validationId = [guid]::NewGuid().ToString()
$results = @()
if ($SkipValidation) {
    Add-ValidationCheck -Name "Validation" -Status SKIPPED -Detail "-SkipValidation was supplied"
}
else {
    if (-not $NonInteractive) {
        Write-Step "Enter these values in the Dynatrace wizard"
        Write-Host "Open the Dynatrace Azure connection wizard and enter the identity created above:" -ForegroundColor Cyan
        Write-Host "  Application (client) ID : $clientId" -ForegroundColor Yellow
        Write-Host "  Directory (tenant) ID   : $($identity.TenantId)" -ForegroundColor Yellow
        Write-Host "  Principal (object) ID   : $objectId" -ForegroundColor Yellow
        Write-Host ""
        Read-Host "Press Enter after the wizard is saved to continue"
    }

    Write-Step "Generating traffic and validating metrics, logs, and events"
    $primary = $infra[0]

    # Tagging a resource group writes to the subscription Activity Log and emits
    # an Event Grid resource event. Both producers target the PRIMARY region's
    # namespace only, so only the primary namespace is expected to receive this
    # traffic; secondary namespaces receive data only from resources in their region.
    foreach ($item in $infra) {
        Invoke-Az @("group","update","-n",$item.ResourceGroup,"--set","tags.dynatrace-validation-id=$validationId","tags.dynatrace-validation-time=$((Get-Date).ToUniversalTime().ToString('o'))","-o","none") -AllowEmpty | Out-Null
    }
    $deadline = (Get-Date).AddMinutes($ValidationTimeoutMinutes)

    if ($SkipProducerConfiguration) {
        Add-ValidationCheck -Name "Activity Logs reach dt-logs-evh ($($primary.Namespace))" -Status SKIPPED -Detail "-SkipProducerConfiguration was supplied"
        Add-ValidationCheck -Name "Event Grid events reach dt-events-evh ($($primary.Namespace))" -Status SKIPPED -Detail "-SkipProducerConfiguration was supplied"
    }
    else {
        $primaryLogsIncoming = 0.0
        $primaryEventsIncoming = 0.0
        do {
            $primaryLogsIncoming = Get-NamespaceMetric $primary.NamespaceId "IncomingMessages" "dt-logs-evh"
            $primaryEventsIncoming = Get-NamespaceMetric $primary.NamespaceId "IncomingMessages" "dt-events-evh"
            if ($primaryLogsIncoming -gt 0 -and $primaryEventsIncoming -gt 0) { break }
            if ((Get-Date) -lt $deadline) {
                Write-Host "Waiting for Activity Log / Event Grid traffic on $($primary.Namespace) (logs=$primaryLogsIncoming, events=$primaryEventsIncoming)..." -ForegroundColor DarkGray
                Start-Sleep 30
            }
        } while ((Get-Date) -lt $deadline)

        $logsStatus = if ($primaryLogsIncoming -gt 0) { "PASS" } else { "FAIL" }
        $eventsStatus = if ($primaryEventsIncoming -gt 0) { "PASS" } else { "FAIL" }
        Add-ValidationCheck -Name "Activity Logs reach dt-logs-evh ($($primary.Namespace))" -Status $logsStatus -Detail "IncomingMessages=$primaryLogsIncoming in the last 30 minutes"
        Add-ValidationCheck -Name "Event Grid events reach dt-events-evh ($($primary.Namespace))" -Status $eventsStatus -Detail "IncomingMessages=$primaryEventsIncoming in the last 30 minutes"
    }

    # Informational per-namespace traffic table (secondary regions are not required to have traffic).
    $results = foreach ($item in $infra) {
        [pscustomobject]@{
            Location = $item.Location
            Namespace = $item.Namespace
            Primary = ($item.Namespace -eq $primary.Namespace)
            IncomingMessages = (Get-NamespaceMetric $item.NamespaceId "IncomingMessages")
            OutgoingMessages = (Get-NamespaceMetric $item.NamespaceId "OutgoingMessages")
        }
    }
    $results | Format-Table -AutoSize

    if ($MetricTestResourceId -and $MetricTestName) {
        try {
            $metric = Invoke-Az @("monitor","metrics","list","--resource",$MetricTestResourceId,"--metric",$MetricTestName,"--offset","30m","-o","json") -Json
            $pointCount = 0
            foreach ($v in @($metric.value)) {
                foreach ($ts in @($v.timeseries)) {
                    foreach ($dp in @($ts.data)) {
                        if ($null -ne $dp.average -or $null -ne $dp.total -or $null -ne $dp.maximum) { $pointCount++ }
                    }
                }
            }
            $metricStatus = if ($pointCount -gt 0) { "PASS" } else { "FAIL" }
            Add-ValidationCheck -Name "Direct Azure Monitor metric '$MetricTestName'" -Status $metricStatus -Detail "datapoints=$pointCount"
        }
        catch {
            Add-ValidationCheck -Name "Direct Azure Monitor metric '$MetricTestName'" -Status FAIL -Detail $_.Exception.Message
        }
    }
    else {
        Add-ValidationCheck -Name "Direct Azure Monitor metric" -Status SKIPPED -Detail "Supply -MetricTestResourceId and -MetricTestName for an end-to-end metric sample"
    }

    $token = Get-PlainText $DynatracePlatformToken
    if ($DynatraceEnvironmentHost -and $token) {
        # Grail ingestion lags Azure, so poll rather than query once. Always allow
        # at least 5 minutes even if the Azure wait consumed the whole budget.
        $minimumDynatraceDeadline = (Get-Date).AddMinutes(5)
        $dynatraceDeadline = if ($deadline -gt $minimumDynatraceDeadline) { $deadline } else { $minimumDynatraceDeadline }

        $logDql = "fetch logs, from: now()-30m | filter contains(toString(content), `"$validationId`") or contains(toString(azure.subscription.id), `"$SubscriptionId`") | limit 10"
        $logResult = Wait-DqlRecords -Query $logDql -HostName $DynatraceEnvironmentHost -Token $token -Deadline $dynatraceDeadline -Label "Azure logs in Grail"
        $logDetail = if ($logResult.Error) { "records=$($logResult.Count); last error: $($logResult.Error)" } else { "records=$($logResult.Count)" }
        Add-ValidationCheck -Name "Dynatrace received Azure logs" -Status $(if ($logResult.Count -gt 0) { "PASS" } else { "FAIL" }) -Detail $logDetail

        $eventDql = "fetch events, from: now()-30m | filter dt.da.source == `"azure-event-ingest`" | limit 10"
        $eventResult = Wait-DqlRecords -Query $eventDql -HostName $DynatraceEnvironmentHost -Token $token -Deadline $dynatraceDeadline -Label "Azure events in Grail"
        $eventDetail = if ($eventResult.Error) { "records=$($eventResult.Count); last error: $($eventResult.Error)" } else { "records=$($eventResult.Count)" }
        Add-ValidationCheck -Name "Dynatrace received Azure events" -Status $(if ($eventResult.Count -gt 0) { "PASS" } else { "FAIL" }) -Detail $eventDetail

        if ($MetricVerificationDql) {
            $metricDqlResult = Wait-DqlRecords -Query $MetricVerificationDql -HostName $DynatraceEnvironmentHost -Token $token -Deadline $dynatraceDeadline -Label "metric verification query"
            $metricDqlDetail = if ($metricDqlResult.Error) { "records=$($metricDqlResult.Count); last error: $($metricDqlResult.Error)" } else { "records=$($metricDqlResult.Count)" }
            Add-ValidationCheck -Name "Dynatrace metric verification query" -Status $(if ($metricDqlResult.Count -gt 0) { "PASS" } else { "FAIL" }) -Detail $metricDqlDetail
        }
    }
    else {
        Add-ValidationCheck -Name "Dynatrace Grail checks (logs, events)" -Status SKIPPED -Detail "No Dynatrace Platform token supplied; Azure-side checks only"
    }
}

$failedChecks = @($script:ValidationChecks | Where-Object { $_.Status -eq "FAIL" })
$finalStatus = if ($failedChecks.Count -gt 0) { "VALIDATION_FAILED" } else { "SUCCEEDED" }

# -------------------- Report --------------------
Write-Step "Deployment summary"
$report = [pscustomobject]@{
    DeploymentStatus=$finalStatus
    SubscriptionId=$SubscriptionId
    TenantId=$account.tenantId
    IdentityAction=$identity.Action
    IdentityDisplayName=$identity.DisplayName
    ApplicationClientId=$clientId
    PrincipalObjectId=$objectId
    EnvironmentId=$EnvironmentId
    MonitoringConfigurationId=$MonitoringConfigurationId
    Locations=$Locations
    MonitoringReader=$monitoringReaderValidation
    EventHubsSizing=$Size
    EventHubsSku=$SkuName
    EventHubsMaximumThroughputUnits=$MaximumThroughputUnits
    NamespaceSuffix=$EventHubNamespaceSuffix
    Namespaces=$namespaces
    ConsumerGroupName=$ConsumerGroupName
    ConsumerGroupCreated=$true
    ConsumerGroups=$consumerGroups
    ValidationId=$validationId
    ValidationChecks=@($script:ValidationChecks)
    Infrastructure=$infra
    EventHubTraffic=$results
    ResourceLogOptionsDiscovered=$resourceLogDiscovery.Options
    ResourceLogResourcesSkipped=$resourceLogDiscovery.Skipped
    ResourceLogForwarding=$resourceLogResults
}
$report | Format-List DeploymentStatus,SubscriptionId,ApplicationClientId,PrincipalObjectId,EnvironmentId,MonitoringConfigurationId,Locations,MonitoringReader,NamespaceSuffix,Namespaces,ConsumerGroupCreated,ValidationId
$script:ValidationChecks | Format-Table Status,Name,Detail -AutoSize -Wrap
$script:DeploymentReport.Outputs.Deployment = $report
$script:DeploymentReport.SubscriptionId = $SubscriptionId
$script:DeploymentReport.EnvironmentId = $EnvironmentId
$script:DeploymentReport.MonitoringConfigurationId = $MonitoringConfigurationId
$script:DeploymentReport.DeploymentStatus = $finalStatus
$script:DeploymentReport.CompletedUtc = (Get-Date).ToUniversalTime().ToString("o")
Complete-CurrentStep -Status $(if ($failedChecks.Count -gt 0) { "FAILED" } else { "COMPLETED" })
Save-DeploymentReport
Write-Host "Report: $script:ReportPath" -ForegroundColor Cyan

if ($failedChecks.Count -gt 0) {
    Write-Host ""
    Write-Host "[FAILED] Infrastructure was deployed, but $($failedChecks.Count) validation check(s) failed:" -ForegroundColor Red
    foreach ($check in $failedChecks) { Write-Host "  - $($check.Name): $($check.Detail)" -ForegroundColor Red }
    Write-Host "Re-running the script is safe: namespaces, role assignments and producers are reused." -ForegroundColor Yellow
    exit 1
}

