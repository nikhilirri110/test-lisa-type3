[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$PreflightOnly,
    [switch]$ValidateOnly,
    [switch]$Yes,
    [ValidateLength(10, 255)]
    [ValidatePattern('^ns-type3-[A-Za-z0-9_-]+$')]
    [string]$SourceSecretId = 'ns-type3-source-base-env'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$projectId = 'main-i59jif'
$region = 'asia-south1'
$zone = 'asia-south1-a'
$workerAccountId = 'ns-type3-worker'
$workerEmail = "$workerAccountId@$projectId.iam.gserviceaccount.com"
$workerMember = "serviceAccount:$workerEmail"
$bucketName = 'main-i59jif-nyayasetu-type3-state'
$bucketUri = "gs://$bucketName"
$sourceSecretResource = "projects/$projectId/secrets/$SourceSecretId"
$sourceSecretVersionResource = "$sourceSecretResource/versions/latest"

$projectRoleId = 'nsType3WorkerServices'
$secretRoleId = 'nsType3SecretLifecycle'
$serviceAccountRoleId = 'nsType3FirmVmServiceAccounts'
$computeRoleId = 'nsType3FirmCompute'
$computeReadRoleId = 'nsType3ComputeLookup'
$bucketRoleId = 'nsType3StateAccess'

$projectRolePermissions = @(
    'serviceusage.services.get'
    'serviceusage.services.enable'
    'serviceusage.services.list'
    'resourcemanager.projects.get'
    # The firm VM identity gets roles/aiplatform.user (voice, transcription,
    # Gemini) through google_project_iam_member, which needs these two. They are
    # project-level IAM rights, so review this role before granting it.
    'resourcemanager.projects.getIamPolicy'
    'resourcemanager.projects.setIamPolicy'
)

$secretRolePermissions = @(
    'secretmanager.secrets.create'
    'secretmanager.secrets.get'
    'secretmanager.secrets.delete'
    'secretmanager.secrets.getIamPolicy'
    'secretmanager.secrets.setIamPolicy'
)

$serviceAccountRolePermissions = @(
    'iam.serviceAccounts.create'
    'iam.serviceAccounts.get'
    'iam.serviceAccounts.delete'
    'iam.serviceAccounts.actAs'
)

$computeRolePermissions = @(
    'compute.instances.create'
    'compute.instances.get'
    'compute.instances.delete'
    'compute.instances.setMetadata'
    'compute.instances.setServiceAccount'
    'compute.instances.setTags'
    'compute.disks.create'
    'compute.disks.get'
    'compute.disks.delete'
    'compute.disks.use'
    'compute.firewalls.create'
    'compute.firewalls.get'
    'compute.firewalls.update'
    'compute.firewalls.delete'
    'compute.networks.get'
    'compute.networks.use'
    'compute.networks.useExternalIp'
    'compute.subnetworks.get'
    'compute.subnetworks.use'
    'compute.subnetworks.useExternalIp'
)

$computeReadRolePermissions = @(
    'compute.projects.get'
    'compute.firewalls.list'
    'compute.zones.get'
    'compute.machineTypes.get'
    'compute.images.get'
    'compute.zoneOperations.get'
    'compute.globalOperations.get'
)

$bucketRolePermissions = @(
    'storage.buckets.get'
    'storage.objects.create'
    'storage.objects.delete'
    'storage.objects.get'
    'storage.objects.list'
    'storage.objects.update'
)

$requiredApis = @(
    'compute.googleapis.com'
    'secretmanager.googleapis.com'
    'serviceusage.googleapis.com'
    'iam.googleapis.com'
    'storage.googleapis.com'
    'aiplatform.googleapis.com'
    'cloudresourcemanager.googleapis.com'
)

# IAM Conditions evaluate CEL without regular expressions, so naming rules use
# startsWith/endsWith only. Firm and resource names are validated for shape
# before Terraform runs; these conditions keep every grant inside the Type 3
# naming scheme without falling back to project-wide roles.
$secretCondition = "resource.type == 'secretmanager.googleapis.com/Secret' && resource.name.startsWith('projects/$projectId/secrets/') && resource.name.endsWith('-base-env') && resource.name != '$sourceSecretResource'"
$serviceAccountCondition = "resource.name.startsWith('projects/$projectId/serviceAccounts/ns-') && resource.name.endsWith('-vm@$projectId.iam.gserviceaccount.com')"
$computeCondition = @(
    "(resource.type == 'compute.googleapis.com/Instance' && resource.name.startsWith('projects/$projectId/zones/$zone/instances/ns-'))"
    "(resource.type == 'compute.googleapis.com/Disk' && resource.name.startsWith('projects/$projectId/zones/$zone/disks/ns-'))"
    "(resource.type == 'compute.googleapis.com/Firewall' && resource.name.startsWith('projects/$projectId/global/firewalls/') && (resource.name.endsWith('-web') || resource.name.endsWith('-ssh-iap')))"
    "(resource.type == 'compute.googleapis.com/Network' && resource.name == 'projects/$projectId/global/networks/default')"
) -join ' || '
$computeReadCondition = @(
    "(resource.name == 'projects/$projectId')"
    "((resource.type == 'compute.googleapis.com/Zone' || resource.type == 'compute.googleapis.com/MachineType') && resource.name.startsWith('projects/$projectId/zones/$zone'))"
    "(resource.type == 'compute.googleapis.com/Image' && (resource.name == 'projects/ubuntu-os-cloud/global/images/ubuntu-2204-lts' || resource.name == 'projects/ubuntu-os-cloud/global/images/family/ubuntu-2204-lts'))"
    "(resource.type == 'compute.googleapis.com/ZoneOperation' && resource.name.startsWith('projects/$projectId/zones/$zone/operations/'))"
    "(resource.type == 'compute.googleapis.com/GlobalOperation' && resource.name.startsWith('projects/$projectId/global/operations/'))"
    "(resource.type == 'compute.googleapis.com/Firewall' && resource.name == 'projects/$projectId/global/firewalls')"
) -join ' || '
$bucketCondition = "(resource.type == 'storage.googleapis.com/Bucket' && resource.name == 'projects/_/buckets/$bucketName') || (resource.type == 'storage.googleapis.com/Object' && resource.name.startsWith('projects/_/buckets/$bucketName/objects/nyayasetu/type3/'))"

$projectRoleName = "projects/$projectId/roles/$projectRoleId"
$secretRoleName = "projects/$projectId/roles/$secretRoleId"
$serviceAccountRoleName = "projects/$projectId/roles/$serviceAccountRoleId"
$computeRoleName = "projects/$projectId/roles/$computeRoleId"
$computeReadRoleName = "projects/$projectId/roles/$computeReadRoleId"
$bucketRoleName = "projects/$projectId/roles/$bucketRoleId"

$projectRoles = @(
    @{
        Id = $projectRoleId
        Name = $projectRoleName
        Title = 'Nyaya Setu Type 3 Worker Service Usage'
        Description = 'Type 3 worker project service-usage permissions; managed by scripts/bootstrap-type3.ps1.'
        Permissions = $projectRolePermissions
        Condition = $null
        ConditionTitle = $null
        ConditionDescription = $null
    }
    @{
        Id = $secretRoleId
        Name = $secretRoleName
        Title = 'Nyaya Setu Type 3 Firm Secret Lifecycle'
        Description = 'Type 3 firm base.env secret lifecycle permissions; managed by scripts/bootstrap-type3.ps1.'
        Permissions = $secretRolePermissions
        Condition = $secretCondition
        ConditionTitle = 'Type 3 firm base.env secrets only'
        ConditionDescription = 'Restrict to the Terraform module base.env secret naming convention and exclude the configured source secret.'
    }
    @{
        Id = $serviceAccountRoleId
        Name = $serviceAccountRoleName
        Title = 'Nyaya Setu Type 3 Firm VM Service Accounts'
        Description = 'Type 3 firm VM service-account permissions; managed by scripts/bootstrap-type3.ps1.'
        Permissions = $serviceAccountRolePermissions
        Condition = $serviceAccountCondition
        ConditionTitle = 'Generated Type 3 VM service accounts only'
        ConditionDescription = 'Restrict service-account creation and use to the Terraform module ns-*-vm identities.'
    }
    @{
        Id = $computeRoleId
        Name = $computeRoleName
        Title = 'Nyaya Setu Type 3 Firm Compute'
        Description = 'Type 3 firm VM, disk, firewall, and default-network permissions; managed by scripts/bootstrap-type3.ps1.'
        Permissions = $computeRolePermissions
        Condition = $computeCondition
        ConditionTitle = 'Type 3 firm compute resources only'
        ConditionDescription = 'Restrict compute changes to the Type 3 zone and its generated instance disk firewall and default-network resources.'
    }
    @{
        Id = $computeReadRoleId
        Name = $computeReadRoleName
        Title = 'Nyaya Setu Type 3 Compute Lookup'
        Description = 'Read-only Type 3 Compute Engine lookups; managed by scripts/bootstrap-type3.ps1.'
        Permissions = $computeReadRolePermissions
        Condition = $computeReadCondition
        ConditionTitle = 'Type 3 compute lookups only'
        ConditionDescription = 'Restrict read-only lookups to project metadata and the Type 3 zone resources including the configured Ubuntu image.'
    }
)

$bucketRole = @{
    Id = $bucketRoleId
    Name = $bucketRoleName
    Title = 'Nyaya Setu Type 3 State Access'
    Description = 'Nyaya Setu Type 3 state bucket permissions; managed by scripts/bootstrap-type3.ps1.'
    Permissions = $bucketRolePermissions
    Condition = $bucketCondition
    ConditionTitle = 'Type 3 state bucket and prefix only'
    ConditionDescription = 'Allow bucket-level listing for the dedicated bucket and object access only under nyayasetu/type3/.'
}

$apiProjectPermissions = @(
    'resourcemanager.projects.get'
    'resourcemanager.projects.getIamPolicy'
    'resourcemanager.projects.setIamPolicy'
    'serviceusage.services.get'
    'serviceusage.services.enable'
    'serviceusage.services.list'
    'iam.roles.get'
    'iam.roles.create'
    'iam.serviceAccounts.get'
    'iam.serviceAccounts.create'
    'storage.buckets.create'
    'secretmanager.secrets.create'
)

function ConvertTo-WindowsProcessArgument {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Argument)

    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('"')
    $backslashCount = 0
    foreach ($character in $Argument.ToCharArray()) {
        if ($character -eq [char]92) {
            $backslashCount++
            continue
        }

        if ($character -eq [char]34) {
            for ($index = 0; $index -lt (2 * $backslashCount + 1); $index++) {
                [void]$builder.Append([char]92)
            }
            [void]$builder.Append([char]34)
            $backslashCount = 0
            continue
        }

        for ($index = 0; $index -lt $backslashCount; $index++) {
            [void]$builder.Append([char]92)
        }
        [void]$builder.Append($character)
        $backslashCount = 0
    }

    for ($index = 0; $index -lt (2 * $backslashCount); $index++) {
        [void]$builder.Append([char]92)
    }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function Get-PowerShellHostPath {
    $hostName = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }
    $hostPath = Join-Path $PSHOME $hostName
    if (Test-Path -LiteralPath $hostPath -PathType Leaf) {
        return $hostPath
    }

    $hostCommand = Get-Command -Name $hostName -ErrorAction SilentlyContinue
    if ($null -ne $hostCommand -and -not [string]::IsNullOrWhiteSpace($hostCommand.Source)) {
        return $hostCommand.Source
    }
    throw "Could not locate $hostName to run the Google Cloud CLI PowerShell wrapper."
}

function Resolve-GcloudCommandPath {
    param([Parameter(Mandatory = $true)][System.Management.Automation.CommandInfo]$Command)

    if ($Command.CommandType -eq 'Application') {
        return $Command.Source
    }
    if ($Command.CommandType -eq 'ExternalScript') {
        return $Command.Path
    }
    if ($Command.CommandType -eq 'Function') {
        return $Command.Name
    }
    throw "Unsupported gcloud command type '$($Command.CommandType)'. Expected an application, PowerShell script, or test function."
}

function Invoke-GcloudCapture {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments
    )

    $command = Get-Command -Name $script:gcloudPath -ErrorAction SilentlyContinue
    if ($null -ne $command -and $command.CommandType -eq 'Function') {
        $ProgressPreference = 'SilentlyContinue'
        try {
            $rawOutput = & $script:gcloudPath @Arguments
            $exitCode = $LASTEXITCODE
            $standardError = ''
        }
        catch {
            $rawOutput = @()
            $standardError = $_.Exception.Message
            $exitCode = 1
        }
        if ($null -eq $exitCode) {
            throw "gcloud did not provide an exit code for: gcloud $($Arguments -join ' ')"
        }
        $standardOutput = (($rawOutput | ForEach-Object { "$_" }) -join [Environment]::NewLine).Trim()
    }
    else {
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $gcloudPathExtension = [System.IO.Path]::GetExtension($script:gcloudPath)
        if ($gcloudPathExtension -match '(?i)^\.ps1$|^\.cmd$|^\.bat$') {
            $payload = ConvertTo-Json -InputObject @{ Arguments = @($Arguments) } -Compress
            $startInfo.EnvironmentVariables['NYAYASETU_GCLOUD_WRAPPER'] = $script:gcloudPath
            $startInfo.EnvironmentVariables['NYAYASETU_GCLOUD_ARGUMENTS'] = $payload
            $runnerScript = '$ProgressPreference = ''SilentlyContinue''; $PSNativeCommandUseErrorActionPreference = $false; $payload = ConvertFrom-Json -InputObject $env:NYAYASETU_GCLOUD_ARGUMENTS; $wrapperArguments = @($payload.Arguments); & $env:NYAYASETU_GCLOUD_WRAPPER @wrapperArguments; $gcloudExitCode = $LASTEXITCODE; if ($null -eq $gcloudExitCode) { if ($Error.Count -gt 0) { exit 1 }; exit 0 }; exit $gcloudExitCode'
            $encodedRunner = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($runnerScript))
            $startInfo.FileName = Get-PowerShellHostPath
            $startInfo.Arguments = @(
                (ConvertTo-WindowsProcessArgument '-NoLogo')
                (ConvertTo-WindowsProcessArgument '-NoProfile')
                (ConvertTo-WindowsProcessArgument '-NonInteractive')
                (ConvertTo-WindowsProcessArgument '-EncodedCommand')
                (ConvertTo-WindowsProcessArgument $encodedRunner)
            ) -join ' '
        }
        else {
            $startInfo.FileName = $script:gcloudPath
            $startInfo.Arguments = ($Arguments | ForEach-Object {
                    ConvertTo-WindowsProcessArgument -Argument $_
                }) -join ' '
        }
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $process = New-Object System.Diagnostics.Process
        $process.StartInfo = $startInfo
        try {
            if (-not $process.Start()) {
                throw "Could not start gcloud: $script:gcloudPath"
            }
            $stdoutTask = $process.StandardOutput.ReadToEndAsync()
            $stderrTask = $process.StandardError.ReadToEndAsync()
            $process.WaitForExit()
            $standardOutput = $stdoutTask.GetAwaiter().GetResult().Trim()
            $standardError = $stderrTask.GetAwaiter().GetResult().Trim()
            $exitCode = $process.ExitCode
        }
        finally {
            $process.Dispose()
        }
    }

    $outputParts = @()
    if (-not [string]::IsNullOrWhiteSpace($standardOutput)) {
        $outputParts += $standardOutput
    }
    if (-not [string]::IsNullOrWhiteSpace($standardError)) {
        $outputParts += $standardError
    }
    $text = $outputParts -join [Environment]::NewLine
    return [pscustomobject]@{
        ExitCode = [int]$exitCode
        StandardOutput = $standardOutput
        StandardError = $standardError
        Output = $text
    }
}

function Invoke-Gcloud {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,
        [switch]$AllowAlreadyExists,
        [switch]$AllowNotFound,
        [string]$NotFoundCheckName,
        [string]$NotFoundRequirement
    )

    $result = Invoke-GcloudCapture -Arguments $Arguments
    $exitCode = $result.ExitCode
    $text = $result.Output

    if ($exitCode -ne 0) {
        if ($AllowAlreadyExists -and $text -match '(?i)(already[\s_]?exists|already been created|already[\s_]?own[s]?[\s_]?it|HTTP(?:Error)?\s*409|\b409\s*Conflict\b)') {
            return $null
        }
        if ($AllowNotFound -and (Test-GcloudNotFoundError -ErrorText $text)) {
            if (-not [string]::IsNullOrWhiteSpace($NotFoundCheckName) -and
                -not [string]::IsNullOrWhiteSpace($NotFoundRequirement)) {
                Write-PreflightCheck -CheckName $NotFoundCheckName -Requirement $NotFoundRequirement -Actual $text -Status 'FAIL'
            }
            return $null
        }

        throw "gcloud command failed (exit code $exitCode): gcloud $($Arguments -join ' ')`n$text"
    }

    return [string]$result.StandardOutput
}

function Test-GcloudNotFoundError {
    param([Parameter(Mandatory = $true)][string]$ErrorText)

    if ($ErrorText -match '(?i)\b(PERMISSION_DENIED|PERMISSIONDENIED|FORBIDDEN|UNAUTHENTICATED|UNAUTHORIZED)\b') {
        return $false
    }

    return $ErrorText -match '(?i)\bNOT_FOUND\b|\bHTTPError\s+404\b|\b404\s+Not\s+Found\b|\bstatus(?:\s+code)?\s*[:=]?\s*404\b|\bnot\s+found\s*:\s*404\b'
}

function Get-GcloudJson {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,
        [switch]$AllowNotFound,
        [string]$NotFoundCheckName,
        [string]$NotFoundRequirement
    )

    $jsonText = Invoke-Gcloud -Arguments $Arguments -AllowNotFound:$AllowNotFound -NotFoundCheckName $NotFoundCheckName -NotFoundRequirement $NotFoundRequirement
    if ($null -eq $jsonText -and $AllowNotFound) {
        return $null
    }
    if ([string]::IsNullOrWhiteSpace($jsonText)) {
        throw "gcloud returned no JSON for: $($Arguments -join ' ')"
    }

    try {
        return $jsonText | ConvertFrom-Json
    }
    catch {
        throw "Could not parse gcloud JSON for '$($Arguments -join ' ')': $($_.Exception.Message)"
    }
}

function Get-BucketResource {
    param(
        [Parameter(Mandatory = $true)][string]$BucketUri,
        [switch]$AllowNotFound,
        [string]$NotFoundCheckName,
        [string]$NotFoundRequirement
    )

    $rawText = Invoke-Gcloud -Arguments @('storage', 'buckets', 'describe', $BucketUri, '--raw', '--format=json') `
        -AllowNotFound:$AllowNotFound -NotFoundCheckName $NotFoundCheckName -NotFoundRequirement $NotFoundRequirement
    if ($null -eq $rawText -and $AllowNotFound) {
        return $null
    }
    if ([string]::IsNullOrWhiteSpace($rawText)) {
        throw "gcloud returned no raw bucket resource for '$BucketUri'. No changes have been made."
    }
    try {
        return $rawText | ConvertFrom-Json
    }
    catch {
        throw "Could not parse the raw bucket resource for '$BucketUri': $($_.Exception.Message) No changes have been made."
    }
}

function Assert-StateBucket {
    param(
        [Parameter(Mandatory = $true)][string]$BucketUri,
        [Parameter(Mandatory = $true)][string]$BucketName,
        [Parameter(Mandatory = $true)][string]$ExpectedProjectNumber,
        [switch]$ReportPreflight,
        [switch]$AllowNotFound
    )

    # A single describe returns both the location and the owner project number,
    # so preflight and apply share one checked path and one API call.
    $resource = Get-BucketResource -BucketUri $BucketUri -AllowNotFound:$AllowNotFound `
        -NotFoundCheckName 'State bucket resource' -NotFoundRequirement "Bucket $BucketName in $region, owned by $projectId"
    if ($null -eq $resource) {
        return $null
    }

    $location = ([string]$resource.location).ToUpperInvariant()
    if ($location -ne $region.ToUpperInvariant()) {
        if ($ReportPreflight) {
            Write-PreflightCheck -CheckName 'State bucket location' -Requirement "Bucket $BucketName in $region" -Actual "gcloud describe returned location '$($resource.location)'" -Status 'FAIL'
        }
        throw "The bucket '$BucketName' is in location '$($resource.location)', not '$region'. No changes have been made."
    }

    $ownerProjectNumber = ([string]$resource.projectNumber).Trim()
    if ([string]::IsNullOrWhiteSpace($ownerProjectNumber)) {
        throw "The bucket '$BucketName' did not report a projectNumber in its raw resource. No changes have been made."
    }
    if ($ownerProjectNumber -ne $ExpectedProjectNumber) {
        if ($ReportPreflight) {
            Write-PreflightCheck -CheckName 'State bucket ownership' -Requirement "Project $projectId (number $ExpectedProjectNumber)" -Actual "Raw bucket resource reported projectNumber '$ownerProjectNumber'" -Status 'FAIL'
        }
        throw "The bucket '$BucketName' is owned by project number '$ownerProjectNumber', not '$projectId' (number $ExpectedProjectNumber). No changes have been made."
    }

    $listedText = Invoke-Gcloud -Arguments @('storage', 'buckets', 'list', "--project=$projectId", '--format=value(name)')
    $listedNames = @($listedText -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($listedNames -notcontains $BucketName) {
        if ($ReportPreflight) {
            Write-PreflightCheck -CheckName 'State bucket ownership' -Requirement "Bucket $BucketName listed in project $projectId" -Actual "gcloud storage buckets list --project=$projectId did not return '$BucketName'" -Status 'FAIL'
        }
        throw "The bucket '$BucketName' is not listed in project '$projectId'. No changes have been made."
    }

    if ($ReportPreflight) {
        Write-PreflightCheck -CheckName 'State bucket ownership' -Requirement "Project $projectId (number $ExpectedProjectNumber)" -Actual "Raw bucket resource reported projectNumber '$ownerProjectNumber' and the bucket appears in the project-scoped listing." -Status 'PASS'
    }
    return $resource
}

function Test-SecretOwnedName {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$ResourceName,
        [Parameter(Mandatory = $true)][string]$SecretId,
        [Parameter(Mandatory = $true)][string]$OwnerProjectNumber
    )

    # Secret Manager reports the project number in resource names, never the ID.
    if ($ResourceName -notmatch '^projects/([^/]+)/secrets/([^/]+)$') {
        return $false
    }
    $resourceProject = $Matches[1]
    $resourceSecret = $Matches[2]
    if ($resourceSecret -ne $SecretId) {
        return $false
    }
    return ($resourceProject -eq $projectId -or $resourceProject -eq $OwnerProjectNumber)
}

function Get-StateBucketObjects {
    param([Parameter(Mandatory = $true)][string]$BucketUri)

    $objectsText = Invoke-Gcloud -Arguments @('storage', 'ls', '--recursive', $BucketUri)
    $prefix = "$BucketUri/"
    $objects = @()
    foreach ($line in @($objectsText -split "`r?`n")) {
        $uri = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($uri)) { continue }
        if (-not $uri.StartsWith($prefix, [StringComparison]::Ordinal)) { continue }
        $relative = $uri.Substring($prefix.Length).TrimEnd(':')
        if ([string]::IsNullOrWhiteSpace($relative)) { continue }
        $objects += $uri
    }
    return $objects
}

function Assert-StateBucketPrefix {
    param(
        [Parameter(Mandatory = $true)][string]$BucketUri,
        [Parameter(Mandatory = $true)][string]$FailureMessage
    )

    $allowedPrefix = "$BucketUri/nyayasetu/type3/"
    foreach ($objectUri in @(Get-StateBucketObjects -BucketUri $BucketUri)) {
        if (-not $objectUri.StartsWith($allowedPrefix, [StringComparison]::Ordinal)) {
            throw $FailureMessage
        }
    }
}

function Test-GoogleApiNotFoundResponse {
    param([Parameter(Mandatory = $true)][string]$ErrorOutput)

    if ($ErrorOutput -match '(?i)\b(PERMISSION_DENIED|UNAUTHENTICATED|UNAUTHORIZED|INVALID_ARGUMENT|UNAVAILABLE|INTERNAL|RESOURCE_EXHAUSTED)\s*:') {
        return $false
    }
    return $ErrorOutput -match '(?i)(?:^|[\s:])NOT_FOUND\s*:'
}

function Get-WorkerServiceAccount {
    if ($workerEmail -cne 'ns-type3-worker@main-i59jif.iam.gserviceaccount.com') {
        throw 'Safety check failed: worker service-account lookup target is not the dedicated Type 3 identity.'
    }

    $arguments = @(
        'iam', 'service-accounts', 'describe', $workerEmail,
        "--project=$projectId",
        '--format=json'
    )
    $result = Invoke-GcloudCapture -Arguments $arguments
    if ($result.ExitCode -ne 0) {
        if ($arguments[3] -ceq $workerEmail -and
            (Test-GoogleApiNotFoundResponse -ErrorOutput $result.Output)) {
            Write-PreflightCheck -CheckName 'Worker service account existence' -Requirement $workerEmail -Actual $result.Output -Status 'FAIL'
            return $null
        }

        throw "gcloud command failed (exit code $($result.ExitCode)): gcloud $($arguments -join ' ')`n$($result.Output)"
    }
    if ([string]::IsNullOrWhiteSpace($result.Output)) {
        throw "gcloud returned no JSON for the worker service account '$workerEmail'."
    }

    try {
        $serviceAccount = $result.Output | ConvertFrom-Json
    }
    catch {
        throw "Could not parse gcloud JSON for the worker service account '$workerEmail': $($_.Exception.Message)"
    }
    return $serviceAccount
}

function Assert-SafetyConfiguration {
    foreach ($role in $projectRoles) {
        if ($role.Condition -match ',' -or $role.ConditionDescription -match ',') {
            throw "Safety check failed: IAM condition arguments for '$($role.Id)' must not contain unescaped commas."
        }
    }
    if ($bucketCondition -match ',' -or $bucketRole.ConditionDescription -match ',') {
        throw 'Safety check failed: state-bucket IAM condition arguments must not contain unescaped commas.'
    }
    foreach ($condition in @($secretCondition, $serviceAccountCondition, $computeCondition, $computeReadCondition, $bucketCondition)) {
        if ($condition -match '\.matches\(') {
            throw 'Safety check failed: IAM Conditions do not support regular expressions; use startsWith and endsWith.'
        }
    }
    if ($projectRolePermissions -contains 'iam.serviceAccounts.actAs') {
        throw 'Safety check failed: actAs must not be in an unconditional project role.'
    }
    if ($serviceAccountRolePermissions -notcontains 'iam.serviceAccounts.actAs' -or
        [string]::IsNullOrWhiteSpace($serviceAccountCondition) -or
        $serviceAccountCondition -notmatch "serviceAccounts/ns-" -or
        $serviceAccountCondition -notmatch '-vm@') {
        throw 'Safety check failed: actAs must be conditionally scoped to generated Type 3 VM service accounts.'
    }
    if ($projectRoles | Where-Object { $null -eq $_.Condition -and
            ($_.Permissions -match '^secretmanager\.' -or $_.Permissions -match '^compute\.' -or $_.Permissions -contains 'iam.serviceAccounts.actAs') }) {
        throw 'Safety check failed: Secret Manager, Compute, and actAs permissions must use conditional role bindings.'
    }
    if ($secretRolePermissions -notcontains 'secretmanager.secrets.delete' -or
        $secretCondition -notmatch [regex]::Escape($sourceSecretResource) -or
        $secretRolePermissions -contains 'secretmanager.versions.access') {
        throw 'Safety check failed: secret lifecycle permissions must exclude the configured source secret.'
    }
    if ($computeCondition -match "resource\.name == 'projects/$projectId'" -or
        $computeRolePermissions -contains 'compute.networks.updatePolicy') {
        throw 'Safety check failed: compute mutations must not be project-wide or include default-network policy updates.'
    }
    if ($bucketRolePermissions -notcontains 'storage.objects.list' -or
        $bucketCondition -notmatch [regex]::Escape("projects/_/buckets/$bucketName") -or
        $bucketCondition -notmatch [regex]::Escape('/objects/nyayasetu/type3/')) {
        throw 'Safety check failed: state listing must be bucket-scoped and object access restricted to the Type 3 prefix.'
    }
}

function Get-WorkerServiceAccountStatus {
    param(
        [object]$WorkerServiceAccount,
        [switch]$PreflightComplete
    )

    if (-not $PreflightComplete) {
        return 'NOT CHECKED (dry run)'
    }
    if ($null -eq $WorkerServiceAccount) {
        return 'NOT CREATED (will be created during bootstrap)'
    }
    return "EXISTS ($workerEmail)"
}

function Write-Plan {
    param(
        [object]$WorkerServiceAccount,
        [string[]]$EnabledApis = @(),
        [switch]$PreflightComplete
    )

    Write-Host "Project: $projectId"
    Write-Host "Region/zone: $region / $zone"
    Write-Host "Worker identity: $workerEmail"
    Write-Host "Worker service account: $(Get-WorkerServiceAccountStatus -WorkerServiceAccount $WorkerServiceAccount -PreflightComplete:$PreflightComplete)"
    Write-Host "Terraform state bucket: $bucketName (versioning, uniform access, public access prevention)"
    Write-Host "Source secret container: $sourceSecretResource"
    Write-Host "Worker source-secret setting: TYPE3_SOURCE_BASE_ENV_SECRET=$sourceSecretVersionResource"
    if ($PreflightComplete) {
        foreach ($api in $requiredApis) {
            if ($EnabledApis -contains $api) {
                Write-Host "Required API enabled: $api"
            }
            else {
                Write-Host "Required API not enabled yet (will be enabled during bootstrap): $api"
            }
        }
    }
    else {
        Write-Host "Required APIs to verify/enable after preflight: $($requiredApis -join ', ')"
    }
    Write-Host ''
    Write-Host 'The source secret container is not populated by this script; an enabled version must be provisioned separately.'
    Write-Host 'The bucket must contain only Type 3 state under nyayasetu/type3/.'
    Write-Host 'The script preserves existing bindings and aborts on broader/conflicting worker bindings or custom-role drift.'
    Write-Host 'Permission-test APIs check project and existing-target access; they are not a substitute for reviewing inherited IAM and denied-permission audit logs.'
    Write-Host 'It does not read or write secret payloads, modify Type 1/2 or Interview Bot resources, create a VM, or run Terraform.'
}

function Get-AccessToken {
    try {
        $token = (Invoke-Gcloud -Arguments @('auth', 'print-access-token', '--quiet')).Trim()
    }
    catch {
        Write-PreflightCheck -CheckName 'gcloud operator authentication' -Requirement 'Authenticated gcloud identity; API gcloud auth print-access-token' -Actual $_.Exception.Message -Status 'FAIL'
        throw
    }
    if ([string]::IsNullOrWhiteSpace($token)) {
        Write-PreflightCheck -CheckName 'gcloud operator authentication' -Requirement 'Authenticated gcloud identity; API gcloud auth print-access-token' -Actual 'gcloud returned an empty access token.' -Status 'FAIL'
        throw 'gcloud returned an empty access token; permission preflight cannot continue.'
    }
    Write-PreflightCheck -CheckName 'gcloud operator authentication' -Requirement 'Authenticated gcloud identity' -Actual 'Access token acquired; value not displayed.' -Status 'PASS'
    return $token
}

function Format-PreflightCheck {
    param(
        [Parameter(Mandatory = $true)][string]$CheckName,
        [Parameter(Mandatory = $true)][string]$Requirement,
        [Parameter(Mandatory = $true)][string]$Actual,
        [Parameter(Mandatory = $true)][ValidateSet('PASS', 'FAIL')][string]$Status
    )

    return "[$Status] $CheckName`n  Required permission/API: $Requirement`n  Actual response: $Actual"
}

function Write-PreflightCheck {
    param(
        [Parameter(Mandatory = $true)][string]$CheckName,
        [Parameter(Mandatory = $true)][string]$Requirement,
        [Parameter(Mandatory = $true)][string]$Actual,
        [Parameter(Mandatory = $true)][ValidateSet('PASS', 'FAIL')][string]$Status
    )

    Write-Host (Format-PreflightCheck -CheckName $CheckName -Requirement $Requirement -Actual $Actual -Status $Status)
}

function Get-PreflightExceptionDetails {
    param([Parameter(Mandatory = $true)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $details = @()
    if ($null -ne $ErrorRecord.ErrorDetails -and
        -not [string]::IsNullOrWhiteSpace($ErrorRecord.ErrorDetails.Message)) {
        $details += $ErrorRecord.ErrorDetails.Message
    }

    $exception = $ErrorRecord.Exception
    if ($null -ne $exception) {
        $details += "$($exception.GetType().Name): $($exception.Message)"
        $responseProperty = $exception.PSObject.Properties['Response']
        if ($null -ne $responseProperty -and $null -ne $responseProperty.Value) {
            $response = $responseProperty.Value
            $statusCodeProperty = $response.PSObject.Properties['StatusCode']
            $statusDescriptionProperty = $response.PSObject.Properties['StatusDescription']
            if ($null -ne $statusCodeProperty) {
                $statusDescription = if ($null -ne $statusDescriptionProperty) {
                    [string]$statusDescriptionProperty.Value
                }
                else {
                    ''
                }
                $details += "HTTP status: $($statusCodeProperty.Value) $statusDescription".Trim()
            }

            try {
                $responseStream = $response.GetResponseStream()
                if ($null -ne $responseStream) {
                    $reader = New-Object System.IO.StreamReader($responseStream)
                    try {
                        $body = $reader.ReadToEnd()
                    }
                    finally {
                        $reader.Dispose()
                    }
                    if (-not [string]::IsNullOrWhiteSpace($body)) {
                        $details += "Response body: $body"
                    }
                }
            }
            catch {
                $details += "Response body could not be read: $($_.Exception.Message)"
            }
        }
    }

    $details = @($details | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
    if ($details.Count -eq 0) {
        return [string]$ErrorRecord
    }
    return $details -join ' | '
}

function Get-PreflightFailureCategory {
    param([Parameter(Mandatory = $true)][string]$Details)

    if ($Details -match '(?i)(SERVICE_DISABLED|API .*not enabled|has not been used in project|is disabled)') {
        return 'DISABLED_API'
    }
    if ($Details -match '(?i)\bNOT_FOUND\b|HTTP(?:Error|\s+Error)\s+404|\b404\s+Not\s+Found\b') {
        return 'MISSING_RESOURCE'
    }
    if ($Details -match '(?i)\bPERMISSION_DENIED\b|\b403\b|forbidden') {
        return 'ACCESS_DENIED'
    }
    return 'REQUEST_ERROR'
}

function Invoke-TestIamPermissions {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Uri,
        [Parameter(Mandatory = $true)]
        [string[]]$Permissions,
        [Parameter(Mandatory = $true)]
        [string]$ResourceLabel,
        [Parameter(Mandatory = $true)]
        [string]$CheckName,
        [Parameter(Mandatory = $true)]
        [string]$ApiName,
        [ValidateSet('GET', 'POST')]
        [string]$Method = 'POST',
        [string]$Body
    )

    $headers = @{ Authorization = "Bearer $script:preflightAccessToken" }
    try {
        if ($Method -eq 'GET') {
            $response = Invoke-RestMethod -Method Get -Uri $Uri -Headers $headers
        }
        else {
            $response = Invoke-RestMethod -Method Post -Uri $Uri -Headers $headers -ContentType 'application/json' -Body $Body
        }
    }
    catch {
        $details = Get-PreflightExceptionDetails -ErrorRecord $_
        $category = Get-PreflightFailureCategory -Details $details
        $requirement = "API $ApiName at $Uri; permissions: $($Permissions -join ', ')"
        Write-PreflightCheck -CheckName "$CheckName endpoint" -Requirement $requirement -Actual "$category; $details" -Status 'FAIL'
        foreach ($permission in $Permissions) {
            Write-PreflightCheck -CheckName "$CheckName permission" -Requirement $permission -Actual "Not evaluated because the API request failed: $details" -Status 'FAIL'
        }
        throw "Read-only permission preflight failed for $ResourceLabel ($category). Actual response: $details No changes have been made."
    }

    $permissionProperty = $response.PSObject.Properties['permissions']
    $granted = if ($null -ne $permissionProperty) {
        @($permissionProperty.Value | ForEach-Object { [string]$_ })
    }
    else {
        @()
    }
    $missing = @($Permissions | Where-Object { $granted -notcontains $_ })
    $responseText = ConvertTo-Json -InputObject $response -Compress -Depth 20
    Write-PreflightCheck -CheckName "$CheckName endpoint" -Requirement "API $ApiName at $Uri" -Actual "HTTP 200; response: $responseText" -Status 'PASS'
    foreach ($permission in $Permissions) {
        if ($granted -contains $permission) {
            Write-PreflightCheck -CheckName "$CheckName permission" -Requirement $permission -Actual 'Returned in granted permissions.' -Status 'PASS'
        }
        else {
            Write-PreflightCheck -CheckName "$CheckName permission" -Requirement $permission -Actual "Not returned in granted permissions. Response: $responseText" -Status 'FAIL'
        }
    }
    if ($missing.Count -gt 0) {
        throw "Operator permission preflight failed for $ResourceLabel. Missing permissions: $($missing -join ', '). Actual response: $responseText No changes have been made."
    }
}

function Test-ProjectOperatorPermissions {
    $body = @{ permissions = $apiProjectPermissions } | ConvertTo-Json -Compress
    $uri = "https://cloudresourcemanager.googleapis.com/v1/projects/$projectId`:testIamPermissions"
    Invoke-TestIamPermissions -Uri $uri -Permissions $apiProjectPermissions -ResourceLabel "project $projectId" -CheckName 'Project operator permission check' -ApiName 'cloudresourcemanager.googleapis.com' -Method POST -Body $body
}

function Test-BucketOperatorPermissions {
    $permissions = @(
        'storage.buckets.get'
        'storage.buckets.update'
        'storage.buckets.getIamPolicy'
        'storage.buckets.setIamPolicy'
        'storage.objects.list'
    )
    $query = ($permissions | ForEach-Object { 'permissions=' + [uri]::EscapeDataString($_) }) -join '&'
    $uri = "https://storage.googleapis.com/storage/v1/b/$bucketName/iam/testPermissions?$query"
    Invoke-TestIamPermissions -Uri $uri -Permissions $permissions -ResourceLabel "bucket $bucketName" -CheckName 'State bucket operator permission check' -ApiName 'storage.googleapis.com' -Method GET
}

function Test-SecretOperatorPermissions {
    $permissions = @(
        'secretmanager.secrets.get'
        'secretmanager.secrets.getIamPolicy'
        'secretmanager.secrets.setIamPolicy'
    )
    $body = @{ permissions = $permissions } | ConvertTo-Json -Compress
    $uri = "https://secretmanager.googleapis.com/v1/$sourceSecretResource`:testIamPermissions"
    Invoke-TestIamPermissions -Uri $uri -Permissions $permissions -ResourceLabel "source secret $SourceSecretId" -CheckName 'Source secret operator permission check' -ApiName 'secretmanager.googleapis.com' -Method POST -Body $body
}

function Assert-CustomRole {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Role,
        [Parameter(Mandatory = $true)]
        [hashtable]$Definition
    )

    $permissionsProperty = $Role.PSObject.Properties['includedPermissions']
    if ($null -eq $permissionsProperty) {
        throw "Custom role '$($Definition.Id)' has no includedPermissions field. It was not changed; review it manually."
    }

    $expectedPermissions = @($Definition.Permissions | Sort-Object -Unique)
    $actualPermissions = @($permissionsProperty.Value | ForEach-Object { [string]$_ } | Sort-Object -Unique)
    $expectedText = [string]::Join("`n", $expectedPermissions)
    $actualText = [string]::Join("`n", $actualPermissions)
    if ($expectedText -cne $actualText -or
        $Role.title -cne $Definition.Title -or
        $Role.description -cne $Definition.Description -or
        $Role.stage -ne 'GA') {
        throw "Custom role '$($Definition.Id)' already exists with different permissions or metadata. It was not changed; review it manually."
    }
}

function Ensure-CustomRole {
    param([Parameter(Mandatory = $true)][hashtable]$Definition)

    $role = Get-GcloudJson -Arguments @(
        'iam', 'roles', 'describe', $Definition.Id,
        "--project=$projectId",
        '--format=json'
    ) -AllowNotFound

    if ($null -eq $role) {
        [void](Invoke-Gcloud -Arguments @(
            'iam', 'roles', 'create', $Definition.Id,
            "--project=$projectId",
            "--title=$($Definition.Title)",
            "--description=$($Definition.Description)",
            "--permissions=$($Definition.Permissions -join ',')",
            '--stage=GA',
            '--quiet'
        ) -AllowAlreadyExists)

        $role = Get-GcloudJson -Arguments @(
            'iam', 'roles', 'describe', $Definition.Id,
            "--project=$projectId",
            '--format=json'
        )
    }

    Assert-CustomRole -Role $role -Definition $Definition
}

function Test-ManagedBindings {
    param(
        [object]$Policy,
        [Parameter(Mandatory = $true)]
        [hashtable[]]$ExpectedBindings,
        [Parameter(Mandatory = $true)]
        [string]$Scope
    )

    $expectedByRole = @{}
    foreach ($expected in $ExpectedBindings) {
        $expectedByRole[$expected.Role] = $expected
    }

    $policyBindings = @()
    if ($Policy -is [System.Collections.IDictionary]) {
        if ($Policy.Contains('bindings')) {
            $policyBindings = @($Policy['bindings'])
        }
    }
    elseif ($null -ne $Policy) {
        $bindingsProperty = $Policy.PSObject.Properties['bindings']
        if ($null -ne $bindingsProperty) {
            $policyBindings = @($bindingsProperty.Value)
        }
    }

    $found = @{}
    foreach ($binding in $policyBindings) {
        if (@($binding.members) -notcontains $workerMember) {
            continue
        }

        if (-not $expectedByRole.ContainsKey([string]$binding.role)) {
            throw "A pre-existing worker binding on $Scope grants unmanaged role '$($binding.role)'. It was preserved; review it manually before retrying."
        }

        $expected = $expectedByRole[[string]$binding.role]
        $actualCondition = $null
        if ($binding -is [System.Collections.IDictionary]) {
            if ($binding.Contains('condition') -and $null -ne $binding['condition']) {
                $actualCondition = [string]$binding['condition'].expression
            }
        }
        else {
            $conditionProperty = $binding.PSObject.Properties['condition']
            if ($null -ne $conditionProperty -and $null -ne $conditionProperty.Value) {
                $actualCondition = [string]$conditionProperty.Value.expression
            }
        }
        if ($actualCondition -cne $expected.Condition) {
            throw "A pre-existing worker binding on $Scope has a broader or conflicting condition for '$($binding.role)'. It was preserved; review it manually before retrying."
        }
        $found[[string]$binding.role] = $true
    }

    $missingBindings = @($ExpectedBindings | Where-Object { -not $found.ContainsKey($_.Role) })
    return ,$missingBindings
}

function Get-RoleBindingDefinitions {
    $bindings = @()
    foreach ($role in $projectRoles) {
        $bindings += @{
            Role = $role.Name
            Condition = $role.Condition
            ConditionTitle = $role.ConditionTitle
            ConditionDescription = $role.ConditionDescription
        }
    }
    return $bindings
}

function Get-IamPolicy {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments
    )
    return Get-GcloudJson -Arguments $Arguments
}

function Get-ActiveGcloudProject {
    try {
        $activeProject = [string](Invoke-Gcloud -Arguments @('config', 'get-value', 'project', '--quiet'))
    }
    catch {
        Write-PreflightCheck -CheckName 'Active gcloud project' -Requirement "Project $projectId" -Actual $_.Exception.Message -Status 'FAIL'
        throw
    }
    $activeProject = $activeProject.Trim()
    if ($activeProject -ne $projectId) {
        Write-PreflightCheck -CheckName 'Active gcloud project' -Requirement "Project $projectId" -Actual "Reported project ID: '$activeProject'" -Status 'FAIL'
        throw "The active gcloud project is '$activeProject', not '$projectId'. Set it with 'gcloud config set project $projectId'. No changes have been made."
    }
    Write-PreflightCheck -CheckName 'Active gcloud project' -Requirement "Project $projectId" -Actual "Project ID: $activeProject" -Status 'PASS'
    return $activeProject
}

function Get-ReadOnlyPlan {
    $activeProject = Get-ActiveGcloudProject

    try {
        $project = Get-GcloudJson -Arguments @('projects', 'describe', $projectId, '--format=json')
    }
    catch {
        Write-PreflightCheck -CheckName 'Project metadata access' -Requirement 'API cloudresourcemanager.googleapis.com; permission resourcemanager.projects.get' -Actual $_.Exception.Message -Status 'FAIL'
        throw
    }
    $projectNumber = [string]$project.projectNumber
    if ([string]::IsNullOrWhiteSpace($projectNumber)) {
        Write-PreflightCheck -CheckName 'Project metadata access' -Requirement 'API cloudresourcemanager.googleapis.com; permission resourcemanager.projects.get' -Actual 'gcloud projects describe returned no project number.' -Status 'FAIL'
        throw "Could not determine the project number for '$projectId'. No changes have been made."
    }
    Write-PreflightCheck -CheckName 'Project metadata access' -Requirement 'API cloudresourcemanager.googleapis.com; permission resourcemanager.projects.get' -Actual "Project number: $projectNumber" -Status 'PASS'

    $script:preflightAccessToken = Get-AccessToken
    try {
        Test-ProjectOperatorPermissions
    }
    finally {
        $script:preflightAccessToken = $null
    }

    $projectPolicy = Get-IamPolicy -Arguments @('projects', 'get-iam-policy', $projectId, '--format=json')
    [void](Test-ManagedBindings -Policy $projectPolicy -ExpectedBindings (Get-RoleBindingDefinitions) -Scope "project $projectId")

    $serviceAccount = Get-WorkerServiceAccount
    if ($null -ne $serviceAccount -and
        ($serviceAccount.email -ne $workerEmail -or
            $serviceAccount.displayName -ne 'Nyaya Setu Type 3 Terraform worker' -or
            $serviceAccount.description -ne 'Dedicated identity for the Nyaya Setu Type 3 Terraform worker.')) {
        Write-PreflightCheck -CheckName 'Worker service account identity' -Requirement $workerEmail -Actual "gcloud describe returned email='$($serviceAccount.email)', displayName='$($serviceAccount.displayName)', description='$($serviceAccount.description)'" -Status 'FAIL'
        throw "The existing service account '$workerEmail' does not match the dedicated Type 3 worker identity. No changes have been made."
    }
    if ($null -ne $serviceAccount) {
        Write-PreflightCheck -CheckName 'Worker service account identity' -Requirement $workerEmail -Actual 'gcloud describe returned the expected dedicated Type 3 identity.' -Status 'PASS'
    }

    $apiListRequirement = 'API serviceusage.googleapis.com; permission serviceusage.services.list'
    try {
        $enabledApisText = Invoke-Gcloud -Arguments @(
            'services', 'list', '--enabled',
            "--project=$projectId",
            '--format=value(config.name)'
        )
    }
    catch {
        $details = $_.Exception.Message
        $category = Get-PreflightFailureCategory -Details $details
        Write-PreflightCheck -CheckName 'List enabled project APIs' -Requirement $apiListRequirement -Actual "$category; $details" -Status 'FAIL'
        throw "Required API listing failed ($category). Actual response: $details No changes have been made."
    }
    $enabledApis = @($enabledApisText -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    Write-PreflightCheck -CheckName 'List enabled project APIs' -Requirement $apiListRequirement -Actual "Enabled APIs returned: $($enabledApis -join ', ')" -Status 'PASS'
    foreach ($api in $requiredApis) {
        if ($enabledApis -contains $api) {
            Write-PreflightCheck -CheckName "Required API $api" -Requirement $api -Actual 'Enabled in the project.' -Status 'PASS'
        }
        else {
            Write-PreflightCheck -CheckName "Required API $api" -Requirement $api -Actual 'Not enabled; bootstrap will enable it only after confirmation.' -Status 'FAIL'
        }
    }

    $bucket = Assert-StateBucket -BucketUri $bucketUri -BucketName $bucketName -ExpectedProjectNumber $projectNumber -ReportPreflight -AllowNotFound
    if ($null -ne $bucket) {
        Write-PreflightCheck -CheckName 'State bucket resource' -Requirement "Bucket $bucketName in $region, owned by $projectId" -Actual 'gcloud describe returned the expected bucket location and the raw resource reported the expected owner project number.' -Status 'PASS'

        $script:preflightAccessToken = Get-AccessToken
        try {
            Test-BucketOperatorPermissions
        }
        finally {
            $script:preflightAccessToken = $null
        }

        $bucketPolicy = Get-IamPolicy -Arguments @('storage', 'buckets', 'get-iam-policy', $bucketUri, '--format=json')
        [void](Test-ManagedBindings -Policy $bucketPolicy -ExpectedBindings @(@{
            Role = $bucketRoleName
            Condition = $bucketCondition
            ConditionTitle = $bucketRole.ConditionTitle
            ConditionDescription = $bucketRole.ConditionDescription
        }) -Scope "bucket $bucketName")

        Assert-StateBucketPrefix -BucketUri $bucketUri -FailureMessage "The dedicated state bucket contains an object outside nyayasetu/type3/. No changes have been made."
    }
    $secret = Get-GcloudJson -Arguments @('secrets', 'describe', $SourceSecretId, "--project=$projectId", '--format=json') -AllowNotFound `
        -NotFoundCheckName 'Source secret resource' -NotFoundRequirement $sourceSecretResource
    if ($null -ne $secret) {
        if (-not (Test-SecretOwnedName -ResourceName ([string]$secret.name) -SecretId $SourceSecretId -OwnerProjectNumber $projectNumber)) {
            Write-PreflightCheck -CheckName 'Source secret identity' -Requirement $sourceSecretResource -Actual "gcloud describe returned '$($secret.name)'" -Status 'FAIL'
            throw "The existing source secret does not match '$sourceSecretResource'. No changes have been made."
        }
        Write-PreflightCheck -CheckName 'Source secret resource' -Requirement $sourceSecretResource -Actual 'gcloud describe returned the expected secret.' -Status 'PASS'

        $script:preflightAccessToken = Get-AccessToken
        try {
            Test-SecretOperatorPermissions
        }
        finally {
            $script:preflightAccessToken = $null
        }

        $secretPolicy = Get-IamPolicy -Arguments @('secrets', 'get-iam-policy', $SourceSecretId, "--project=$projectId", '--format=json')
        [void](Test-ManagedBindings -Policy $secretPolicy -ExpectedBindings @(@{
            Role = 'roles/secretmanager.secretAccessor'
            Condition = $null
            ConditionTitle = $null
            ConditionDescription = $null
        }) -Scope "source secret $SourceSecretId")
    }

    foreach ($roleDefinition in $projectRoles) {
        $roleObject = Get-GcloudJson -Arguments @(
            'iam', 'roles', 'describe', $roleDefinition.Id,
            "--project=$projectId",
            '--format=json'
        ) -AllowNotFound
        if ($null -ne $roleObject) {
            Assert-CustomRole -Role $roleObject -Definition $roleDefinition
        }
    }
    $bucketRoleObject = Get-GcloudJson -Arguments @(
        'iam', 'roles', 'describe', $bucketRole.Id,
        "--project=$projectId",
        '--format=json'
    ) -AllowNotFound
    if ($null -ne $bucketRoleObject) {
        Assert-CustomRole -Role $bucketRoleObject -Definition $bucketRole
    }

    return @{
        ProjectNumber = $projectNumber
        ServiceAccount = $serviceAccount
        EnabledApis = $enabledApis
    }
}

function Add-ProjectBinding {
    param([Parameter(Mandatory = $true)][hashtable]$Binding)

    $arguments = @(
        'projects', 'add-iam-policy-binding', $projectId,
        "--member=$workerMember",
        "--role=$($Binding.Role)",
        '--quiet'
    )
    if (-not [string]::IsNullOrWhiteSpace($Binding.Condition)) {
        $arguments += "--condition=expression=$($Binding.Condition),title=$($Binding.ConditionTitle),description=$($Binding.ConditionDescription)"
    }
    [void](Invoke-Gcloud -Arguments $arguments)
}

function Add-BucketBinding {
    [void](Invoke-Gcloud -Arguments @(
        'storage', 'buckets', 'add-iam-policy-binding', $bucketUri,
        "--member=$workerMember",
        "--role=$bucketRoleName",
        "--condition=expression=$bucketCondition,title=$($bucketRole.ConditionTitle),description=$($bucketRole.ConditionDescription)",
        '--quiet'
    ))
}

function Add-SourceSecretBinding {
    [void](Invoke-Gcloud -Arguments @(
        'secrets', 'add-iam-policy-binding', $SourceSecretId,
        "--project=$projectId",
        "--member=$workerMember",
        '--role=roles/secretmanager.secretAccessor',
        '--quiet'
    ))
}

function Apply-Bootstrap {
    param([Parameter(Mandatory = $true)][hashtable]$Plan)

    foreach ($api in $requiredApis) {
        [void](Invoke-Gcloud -Arguments @(
            'services', 'enable', $api,
            "--project=$projectId",
            '--quiet'
        ))
        Write-Host "Enabled API: $api"
    }

    if ($null -eq $Plan.ServiceAccount) {
        [void](Invoke-Gcloud -Arguments @(
            'iam', 'service-accounts', 'create', $workerAccountId,
            "--project=$projectId",
            '--display-name=Nyaya Setu Type 3 Terraform worker',
            '--description=Dedicated identity for the Nyaya Setu Type 3 Terraform worker.',
            '--quiet'
        ) -AllowAlreadyExists)
    }
    $account = Get-GcloudJson -Arguments @(
        'iam', 'service-accounts', 'describe', $workerEmail,
        "--project=$projectId",
        '--format=json'
    )
    if ($account.email -ne $workerEmail -or
        $account.displayName -ne 'Nyaya Setu Type 3 Terraform worker' -or
        $account.description -ne 'Dedicated identity for the Nyaya Setu Type 3 Terraform worker.') {
        throw "The worker service account '$workerEmail' failed post-create verification."
    }

    [void](Invoke-Gcloud -Arguments @(
        'storage', 'buckets', 'create', $bucketUri,
        "--project=$projectId",
        "--location=$region",
        '--uniform-bucket-level-access',
        '--public-access-prevention',
        '--quiet'
    ) -AllowAlreadyExists)

    [void](Assert-StateBucket -BucketUri $bucketUri -BucketName $bucketName -ExpectedProjectNumber ([string]$Plan.ProjectNumber))
    Assert-StateBucketPrefix -BucketUri $bucketUri -FailureMessage 'The state bucket contains an object outside nyayasetu/type3/. Refusing to change bucket settings.'

    [void](Invoke-Gcloud -Arguments @(
        'storage', 'buckets', 'update', $bucketUri,
        '--uniform-bucket-level-access',
        '--public-access-prevention',
        '--versioning'
    ))

    foreach ($roleDefinition in $projectRoles) {
        Ensure-CustomRole -Definition $roleDefinition
    }
    Ensure-CustomRole -Definition $bucketRole

    $currentProjectPolicy = Get-IamPolicy -Arguments @('projects', 'get-iam-policy', $projectId, '--format=json')
    $missingProjectBindings = Test-ManagedBindings -Policy $currentProjectPolicy -ExpectedBindings (Get-RoleBindingDefinitions) -Scope "project $projectId"
    foreach ($binding in $missingProjectBindings) {
        Add-ProjectBinding -Binding $binding
    }

    $currentBucketPolicy = Get-IamPolicy -Arguments @('storage', 'buckets', 'get-iam-policy', $bucketUri, '--format=json')
    $missingBucketBindings = Test-ManagedBindings -Policy $currentBucketPolicy -ExpectedBindings @(@{
        Role = $bucketRoleName
        Condition = $bucketCondition
        ConditionTitle = $bucketRole.ConditionTitle
        ConditionDescription = $bucketRole.ConditionDescription
    }) -Scope "bucket $bucketName"
    if ($missingBucketBindings.Count -gt 0) {
        Add-BucketBinding
    }

    [void](Invoke-Gcloud -Arguments @(
        'secrets', 'create', $SourceSecretId,
        "--project=$projectId",
        '--replication-policy=automatic',
        '--quiet'
    ) -AllowAlreadyExists)

    $secret = Get-GcloudJson -Arguments @('secrets', 'describe', $SourceSecretId, "--project=$projectId", '--format=json')
    if (-not (Test-SecretOwnedName -ResourceName ([string]$secret.name) -SecretId $SourceSecretId -OwnerProjectNumber ([string]$Plan.ProjectNumber))) {
        throw "The source secret could not be verified as '$sourceSecretResource'."
    }
    $currentSecretPolicy = Get-IamPolicy -Arguments @('secrets', 'get-iam-policy', $SourceSecretId, "--project=$projectId", '--format=json')
    $missingSecretBindings = Test-ManagedBindings -Policy $currentSecretPolicy -ExpectedBindings @(@{
        Role = 'roles/secretmanager.secretAccessor'
        Condition = $null
        ConditionTitle = $null
        ConditionDescription = $null
    }) -Scope "source secret $SourceSecretId"
    if ($missingSecretBindings.Count -gt 0) {
        Add-SourceSecretBinding
    }
}

Assert-SafetyConfiguration
if ($SourceSecretId -notmatch '^ns-type3-[A-Za-z0-9_-]+$') {
    throw 'SourceSecretId must start with ns-type3- so this script cannot target a Type 1, Type 2, or unrelated secret.'
}
$selectedModes = @()
if ($DryRun) { $selectedModes += 'DryRun' }
if ($PreflightOnly) { $selectedModes += 'PreflightOnly' }
if ($ValidateOnly) { $selectedModes += 'ValidateOnly' }
if ($selectedModes.Count -gt 1) {
    throw 'Choose only one of -DryRun, -PreflightOnly, or -ValidateOnly.'
}

if ($ValidateOnly) {
    Write-Host 'Local Type 3 bootstrap safety validation passed; no gcloud commands were run.'
    return
}

if ($DryRun) {
    Write-Plan
    Write-Host ''
    Write-Host 'Dry run only: no GCP calls were made and no changes were made.'
    return
}

$gcloudCommand = Get-Command 'gcloud' -ErrorAction SilentlyContinue
if ($null -eq $gcloudCommand) {
    throw 'Google Cloud CLI (gcloud) was not found on PATH. Install it and authenticate before running this script.'
}
$script:gcloudPath = Resolve-GcloudCommandPath -Command $gcloudCommand

$plan = Get-ReadOnlyPlan
Write-Plan -WorkerServiceAccount $plan.ServiceAccount -EnabledApis $plan.EnabledApis -PreflightComplete
Write-Host ''
Write-Host 'Read-only preflight passed. No changes have been made yet.'

if ($PreflightOnly) {
    Write-Host 'Preflight-only mode: no GCP mutations were run.'
    return
}

if (-not $Yes) {
    $confirmation = Read-Host "Type '$projectId' to confirm these Type 3-only changes"
    if ($confirmation -cne $projectId) {
        throw 'Confirmation did not match; no changes were made.'
    }
}

Write-Host 'Applying Type 3 bootstrap configuration...'
Apply-Bootstrap -Plan $plan

Write-Host ''
Write-Host 'Type 3 bootstrap completed.'
Write-Host "Set TYPE3_TF_STATE_BUCKET=$bucketName in the worker deployment configuration."
Write-Host "Set TYPE3_SOURCE_BASE_ENV_SECRET=$sourceSecretVersionResource in the worker deployment configuration."
Write-Host 'The script created/configured only the source secret container; it did not populate or read any secret version.'
Write-Host 'Provision and verify an enabled source version separately before apply. No VM was created; Terraform was not run.'
