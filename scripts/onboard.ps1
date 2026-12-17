#requires -Version 7.4

[CmdletBinding(DefaultParameterSetName = 'DryRun')]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[a-z][a-z0-9-]{0,62}$')]
    [string]$Provider,

    [Parameter(Mandatory)]
    [ValidateSet('dev', 'prd')]
    [string]$Environment,

    [Parameter(Mandatory)]
    [string]$ConfigurationPath,

    [Parameter(Mandatory)]
    [string]$ConfigurationRoot,

    [Parameter(Mandatory)]
    [string]$Repository,

    [string]$TeamName = 'DevOps',
    [string]$TeamSlug = 'devops',
    [string]$BuildkiteOrganisation = 'gurdipdevops',

    [Parameter(Mandatory)]
    [guid]$ClusterId,

    [Parameter(Mandatory)]
    [guid]$QueueId,

    [string]$Queue = 'OpenTofu',
    [hashtable]$ProviderCredentials = @{},
    [switch]$SkipProviderCredentials,

    [Parameter(ParameterSetName = 'Apply', Mandatory)]
    [switch]$Apply,

    [Parameter(ParameterSetName = 'DryRun')]
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Import each library at script scope so definitions survive the imports.
$helperFiles = @(
    'common.ps1'
    'providers/registry.ps1'
    'vault/auth.ps1'
    'vault/revoke.ps1'
    'vault/namespace.ps1'
    'vault/secrets-engine.ps1'
    'vault/policy.ps1'
    'vault/approle.ps1'
    'vault/configuration.ps1'
    'vault/provider-secret.ps1'
    'vault/mappings.ps1'
    'lynx/onboard-lynx.ps1'
    'buildkite/pipeline.ps1'
    'buildkite/secrets.ps1'
    'buildkite/configuration-secrets.ps1'
)

$importIssues = [System.Collections.Generic.List[string]]::new()
$helperSyntaxTrees = @{}

foreach ($file in $helperFiles) {
    $path = Join-Path $PSScriptRoot $file

    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $importIssues.Add("Missing helper file: scripts/$file")
        continue
    }

    $tokens = $null
    $parseErrors = $null

    $helperSyntaxTrees[$file] = [System.Management.Automation.Language.Parser]::ParseFile(
            $path, [ref]$tokens, [ref]$parseErrors
    )

    foreach ($parseError in $parseErrors) {
        $importIssues.Add(
                "Syntax error in scripts/$file (line $($parseError.Extent.StartLineNumber)): $($parseError.Message)"
        )
    }
}

if ($importIssues.Count -gt 0) {
    throw ("Onboarding helper preflight failed:`n - " + ($importIssues -join "`n - "))
}

foreach ($file in $helperFiles) {
    try {
        . (Join-Path $PSScriptRoot $file)
    }
    catch {
        # Do not echo arbitrary import exception content into CI logs.
        $importIssues.Add("Could not import scripts/$file ($($_.Exception.GetType().Name)).")
    }
}

if ($importIssues.Count -gt 0) {
    throw ("Onboarding helper imports failed:`n - " + ($importIssues -join "`n - "))
}

# All supported names are explicit. Prefer the singular function where available.
# Validate the exact named-argument contract, including parameter aliases and
# mandatory parameters, before executing any provisioning function.
$contracts = [ordered]@{
Definition = @{
Names = @('Get-ProviderDefinition')
Parameters = @('ConfigurationRoot', 'Provider')
}
Naming = @{
Names = @('Get-ServiceNaming')
Parameters = @('Provider', 'Environment')
}
ValidateConfiguration = @{
Names = @('Assert-ProviderConfiguration')
Parameters = @('Configuration', 'Definition', 'Environment')
}
Connect = @{
Names = @('Connect-Vault')
Parameters = @()
}
Disconnect = @{
Names = @('Disconnect-Vault')
Parameters = @('Session')
}
Namespace = @{
Names = @('Initialize-VaultServiceNamespace', 'Initialize-VaultServiceNamespaces')
Parameters = @('Session', 'Provider', 'Environment')
}
SecretsEngine = @{
Names = @('Initialize-VaultSecretsEngine', 'Initialize-VaultSecretEngine')
Parameters = @('Session', 'Namespace')
}
Policy = @{
Names = @('Initialize-VaultServicePolicy', 'Initialize-VaultServicePolicies')
Parameters = @('Session', 'Namespace', 'Provider')
}
AppRole = @{
Names = @('Initialize-VaultServiceAppRole', 'Initialize-VaultServiceAppRoles')
Parameters = @('Session', 'Namespace')
}
Configuration = @{
Names = @('Initialize-VaultConfiguration')
Parameters = @('Session', 'Namespace', 'Provider', 'Environment', 'ConfigurationPath', 'Definition')
}
Mapping = @{
Names = @('Initialize-VaultProviderMapping', 'Initialize-VaultProviderMappings')
Parameters = @('Session', 'Namespace', 'Definition')
}
Lynx = @{
Names = @('Initialize-LynxBackend')
Parameters = @('Session', 'Provider', 'Environment', 'TeamName', 'TeamSlug', 'LynxKeyField')
}
ProviderSecret = @{
Names = @('Initialize-VaultProviderSecret', 'Initialize-VaultProviderSecrets')
Parameters = @('Session', 'Namespace', 'Provider', 'Definition', 'Credentials')
}
BuildkitePipeline = @{
Names = @('Initialize-BuildkitePipeline')
Parameters = @('Session', 'Provider', 'Environment', 'Organisation', 'Repository', 'ClusterId', 'Queue')
}
BuildkiteDeploymentSecret = @{
Names = @('Publish-BuildkiteAppRoleSecret', 'Publish-BuildkiteAppRoleSecrets')
Parameters = @('Session', 'Provider', 'Environment', 'Organisation', 'ClusterId', 'QueueId', 'PipelineSlug')
}
BuildkiteConfigurationSecret = @{
Names = @('Publish-BuildkiteConfigurationSecret', 'Publish-BuildkiteConfigurationSecrets')
Parameters = @('Session', 'Provider', 'Environment', 'Organisation', 'ClusterId', 'QueueId')
}
Cleanup = @{
Names = @('Clear-PlatformEnvironment')
Parameters = @('Names')
}
}

$allowedHelperPaths = @(
foreach ($file in $helperFiles) {
[System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot $file))
}
)

$resolved = @{}
$contractIssues = [System.Collections.Generic.List[string]]::new()

foreach ($step in $contracts.Keys) {
$contract = $contracts[$step]
$candidateIssues = [System.Collections.Generic.List[string]]::new()

foreach ($candidate in $contract.Names) {
$command = Get-Command -Name $candidate -CommandType Function -ErrorAction SilentlyContinue

if ($null -eq $command) {
$candidateIssues.Add("$candidate not found")
continue
}

# Require the function to come from a helper imported by this script,
# not from an unrelated profile or module.
$sourcePath = $command.ScriptBlock.File

if ([string]::IsNullOrWhiteSpace($sourcePath)) {
$candidateIssues.Add("$candidate has no source file")
continue
}

$fullSource = [System.IO.Path]::GetFullPath($sourcePath)
if ($fullSource -notin $allowedHelperPaths) {
$candidateIssues.Add("$candidate was not imported from the approved helpers")
continue
}

$parameterSetMatches = $false

foreach ($parameterSet in $command.ParameterSets) {
$validSet = $true
$boundNames = @()

foreach ($expected in $contract.Parameters) {
$parameter = $parameterSet.Parameters |
Where-Object { $_.Name -eq $expected -or $expected -in $_.Aliases } |
Select-Object -First 1

if ($null -eq $parameter) {
$validSet = $false
break
}

$boundNames += $parameter.Name
}

if ($validSet) {
$unboundMandatory = @(
$parameterSet.Parameters |
Where-Object { $_.IsMandatory -and $_.Name -notin $boundNames }
)

if ($unboundMandatory.Count -eq 0) {
$parameterSetMatches = $true
break
}
}
}

# A simple parameterless function has no required named arguments.
if ($contract.Parameters.Count -eq 0 -and
$command.ParameterSets.Count -eq 0) {
$parameterSetMatches = $true
}

if (-not $parameterSetMatches) {
$candidateIssues.Add("$candidate incompatible parameters: expected $($contract.Parameters -join ', ')")
continue
}

$resolved[$step] = $command
break
}

if (-not $resolved.ContainsKey($step)) {
$contractIssues.Add("$step : $($candidateIssues -join '; ')")
}
}

# Check core helper dependencies used by the provisioning API and mappings.
# These checks do not call Vault or any other remote system.
$dependencies = @(
'Assert-VaultNamespace'
'Assert-ProviderDefinition'
'Assert-HttpsUri'
'Invoke-PlatformApi'
'Invoke-VaultApi'
'Get-VaultKvSecret'
'Get-VaultKvMetadata'
'Set-VaultKvSecret'
'New-VaultKvSecret'
'Assert-VaultKvFields'
'ConvertFrom-PlatformSecureString'
'Get-BuildkiteManagementToken'
'Invoke-BuildkiteApi'
)

foreach ($name in $dependencies) {
if (-not (Get-Command -Name $name -CommandType Function, Alias -ErrorAction SilentlyContinue)) {
$contractIssues.Add("Missing shared dependency: $name")
}
}

# Scan the helpers for direct custom command calls as well. This catches
# missing dependencies within the helpers before Apply (including spelling changes).
$dependencyIssues = [System.Collections.Generic.HashSet[string]]::new(
[System.StringComparer]::OrdinalIgnoreCase
)

foreach ($file in $helperSyntaxTrees.Keys) {
$tree = $helperSyntaxTrees[$file]

$localDefinitions = @(
$tree.FindAll({
param($node)
$node -is [System.Management.Automation.Language.FunctionDefinitionAst]
}, $true) | ForEach-Object { $_.Name }
)

$commandNodes = $tree.FindAll({
param($node)
$node -is [System.Management.Automation.Language.CommandAst]
}, $true)

foreach ($node in $commandNodes) {
$name = $node.GetCommandName()

if ($name -and
$name -match '^[A-Za-z]+-(Vault|Lynx|Buildkite|Platform|Provider|Service|Onboarding)' -and
$name -notin $localDefinitions -and
-not (Get-Command -Name $name -CommandType Function, Alias, Cmdlet -ErrorAction SilentlyContinue)) {
[void]$dependencyIssues.Add("scripts/${file}:$($node.Extent.StartLineNumber) calls missing function $name")
}
}
}

foreach ($message in ($dependencyIssues | Sort-Object)) {
$contractIssues.Add($message)
}

if ($contractIssues.Count -gt 0) {
throw ("Onboarding function preflight failed. No provisioning started:`n - " +
($contractIssues -join "`n - "))
}

Write-Host "[OK] Helper preflight passed ($($resolved.Count) workflow functions; $($dependencies.Count) shared dependencies)."

# Validate approved inputs in both DryRun and Apply.
$definition = & $resolved.Definition -ConfigurationRoot $ConfigurationRoot -Provider $Provider

if ($Repository -cne $definition.repository -or
$ClusterId -eq [guid]::Empty -or $QueueId -eq [guid]::Empty) {
throw 'Invalid provisioning inputs.'
}

$naming = & $resolved.Naming -Provider $Provider -Environment $Environment

$raw = Get-Content -LiteralPath $ConfigurationPath -Raw
$schemaPath = Join-Path $PSScriptRoot '../schemas/onboarding.schema.json'

if (-not (Test-Json -Json $raw -SchemaFile $schemaPath -ErrorAction Stop)) {
throw 'Invalid environment schema.'
}

$configuration = ConvertFrom-Json -InputObject $raw -AsHashtable

& $resolved.ValidateConfiguration `
    -Configuration $configuration `
    -Definition $definition `
    -Environment $Environment

if (-not $Apply.IsPresent) {
Write-Host '[OK] Dry-run validation completed. No provisioning APIs invoked.'

$naming | Select-Object Namespace, PipelineSlug, ConfigurationPath,
BackendPath, MappingsPath, ProviderSecretPath

return
}

$session = $null
$stage = 'Vault authentication'

try {
Write-Host "[1/10] $stage"
$session = & $resolved.Connect

$stage = 'Vault namespaces'
Write-Host "[2/10] $stage"
& $resolved.Namespace -Session $session -Provider $Provider -Environment $Environment

$stage = 'Vault secrets engine'
Write-Host "[3/10] $stage"
& $resolved.SecretsEngine -Session $session -Namespace $naming.Namespace

$stage = 'Vault policies'
Write-Host "[4/10] $stage"
& $resolved.Policy -Session $session -Namespace $naming.Namespace -Provider $Provider

$stage = 'Vault AppRoles'
Write-Host "[5/10] $stage"
& $resolved.AppRole -Session $session -Namespace $naming.Namespace

$stage = 'Vault configuration and provider mappings'
Write-Host "[6/10] $stage"
& $resolved.Configuration -Session $session -Namespace $naming.Namespace `
        -Provider $Provider -Environment $Environment -ConfigurationPath $ConfigurationPath `
        -Definition $definition

& $resolved.Mapping -Session $session -Namespace $naming.Namespace -Definition $definition

$stage = 'Lynx backend'
Write-Host "[7/10] $stage"
& $resolved.Lynx -Session $session -Provider $Provider -Environment $Environment `
        -TeamName $TeamName -TeamSlug $TeamSlug -LynxKeyField 'value'

$stage = 'Provider credentials'
Write-Host "[8/10] $stage"
if ($SkipProviderCredentials) {
Write-Host '[SKIP] Provider credential creation requested to be skipped.'
}
else {
& $resolved.ProviderSecret -Session $session -Namespace $naming.Namespace `
            -Provider $Provider -Definition $definition -Credentials $ProviderCredentials
}

$stage = 'Buildkite deployment pipeline'
Write-Host "[9/10] $stage"
& $resolved.BuildkitePipeline -Session $session -Provider $Provider -Environment $Environment `
        -Organisation $BuildkiteOrganisation -Repository $Repository -ClusterId $ClusterId -Queue $Queue

$stage = 'Buildkite credential publication'
Write-Host "[10/10] $stage"
& $resolved.BuildkiteDeploymentSecret -Session $session -Provider $Provider -Environment $Environment `
        -Organisation $BuildkiteOrganisation -ClusterId $ClusterId -QueueId $QueueId `
        -PipelineSlug $naming.PipelineSlug

& $resolved.BuildkiteConfigurationSecret -Session $session -Provider $Provider -Environment $Environment `
        -Organisation $BuildkiteOrganisation -ClusterId $ClusterId -QueueId $QueueId

Write-Host "[OK] Onboarding complete: $Provider/$Environment"
}
catch {
Write-Warning "Onboarding failed during: $stage"
throw
}
finally {
try {
if ($null -ne $session) {
& $resolved.Disconnect -Session $session
}
}
finally {
& $resolved.Cleanup -Names @('VAULT_APPROLE_ROLE_ID', 'VAULT_APPROLE_SECRET_ID')
}
}
