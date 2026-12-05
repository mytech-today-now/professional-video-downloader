#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$RootPath
)

BeforeAll {
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

if (-not $RootPath) {
    $RootPath = Split-Path -Parent $PSScriptRoot
}

$script:HostMessages = [System.Collections.Generic.List[string]]::new()
$script:WebResponses = @{}
$script:WebRequestCalls = [System.Collections.Generic.List[string]]::new()
$script:ReadHostQueue = [System.Collections.Generic.Queue[string]]::new()
$script:ColorInfo = 'Cyan'
$script:ColorMuted = 'DarkGray'
$script:ColorWarning = 'Yellow'
$script:ColorError = 'Red'
$script:ColorSuccess = 'Green'

function Assert-True {
    param(
        [bool]$Condition,
        [string]$Message
    )

    if (-not $Condition) {
        throw $Message
    }
}

function Get-FileText {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Missing file: $Path"
    }

    return Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
}

function Get-MainScriptHeaderVersion {
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][string]$ScriptText
    )

    $match = [regex]::Match($ScriptText, '(?im)^\s*Version:\s*(?<version>[^\s#]+)')
    if (-not $match.Success) {
        throw "Could not find version metadata in $ScriptPath"
    }

    return $match.Groups['version'].Value.Trim()
}

function New-TestWorkspace {
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("pvd-pester-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    return $path
}

function Remove-TestWorkspace {
    param([Parameter(Mandatory)][string]$Path)

    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
}

function Get-PowerShellHost {
    foreach ($name in @('pwsh.exe', 'pwsh', 'powershell.exe')) {
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        if ($cmd -and $cmd.Source) {
            return $cmd.Source
        }
    }

    throw 'No PowerShell host found on PATH.'
}

function Import-DownloaderFunctions {
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][string[]]$FunctionNames
    )

    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($ScriptPath, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count -gt 0) {
        throw "Failed to parse helper script: $($errors[0].Message)"
    }

    $definitions = [System.Collections.Generic.List[string]]::new()
    foreach ($functionName in $FunctionNames) {
        $node = $ast.FindAll({
                param($candidate)
                $candidate -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $candidate.Name -eq $functionName
            }, $true) | Select-Object -First 1
        if (-not $node) {
            throw "Missing helper definition: $functionName"
        }

        [void]$definitions.Add($node.Extent.Text)
    }

    return ($definitions -join "`r`n`r`n")
}

function Clear-TestState {
    $script:HostMessages.Clear()
    $script:WebResponses = @{}
    $script:WebRequestCalls = [System.Collections.Generic.List[string]]::new()
    $script:ReadHostQueue = [System.Collections.Generic.Queue[string]]::new()
}

function Set-WebResponse {
    param(
        [Parameter(Mandatory)][string]$Uri,
        [string]$Body,
        [string]$ContentType = 'text/plain; charset=utf-8',
        [int]$StatusCode = 200
    )

    $script:WebResponses[$Uri] = [pscustomobject]@{
        Response     = [pscustomobject]@{
            StatusCode  = $StatusCode
            Content     = $Body
            Headers     = @{ 'Content-Type' = $ContentType }
            BaseResponse = [pscustomobject]@{ ContentType = $ContentType }
            ContentType  = $ContentType
        }
        ThrowMessage = $null
    }
}

function Set-WebResponseError {
    param(
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$Message
    )

    $script:WebResponses[$Uri] = [pscustomobject]@{
        Response     = $null
        ThrowMessage = $Message
    }
}

function Invoke-TestWebRequest {
    [CmdletBinding()]
    param(
        [string]$Uri,
        [hashtable]$Headers,
        [switch]$UseBasicParsing,
        [int]$TimeoutSec,
        [int]$OperationTimeoutSeconds,
        [int]$MaximumRedirection,
        [string]$OutFile
    )

    [void]$script:WebRequestCalls.Add($Uri)
    if (-not $script:WebResponses.ContainsKey($Uri)) {
        throw "Unexpected web request: $Uri"
    }

    $entry = $script:WebResponses[$Uri]
    if (-not $PSBoundParameters.ContainsKey('OutFile')) {
        throw "Missing OutFile guard in batch-source fetch: $Uri"
    }
    if (-not ($PSBoundParameters.ContainsKey('TimeoutSec') -or $PSBoundParameters.ContainsKey('OperationTimeoutSeconds'))) {
        throw "Missing timeout guard in batch-source fetch: $Uri"
    }
    if (-not $PSBoundParameters.ContainsKey('MaximumRedirection')) {
        throw "Missing redirect guard in batch-source fetch: $Uri"
    }
    if ($entry.ThrowMessage) {
        throw $entry.ThrowMessage
    }

    if ($OutFile) {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($OutFile, [string]$entry.Response.Content, $utf8NoBom)
    }

    return $entry.Response
}

function global:Invoke-WebRequest {
    [CmdletBinding()]
    param(
        [string]$Uri,
        [hashtable]$Headers,
        [switch]$UseBasicParsing,
        [int]$TimeoutSec,
        [int]$OperationTimeoutSeconds,
        [int]$MaximumRedirection,
        [string]$OutFile
    )

    Invoke-TestWebRequest @PSBoundParameters
}

function global:Read-Host {
    param(
        [Parameter(ValueFromRemainingArguments = $true)]
        [object[]]$RemainingArgs
    )

    if ($script:ReadHostQueue.Count -eq 0) {
        return ''
    }

    return $script:ReadHostQueue.Dequeue()
}

function global:Write-Colored {
    param(
        [string]$Message,
        [string]$Color
    )

    [void]$script:HostMessages.Add($Message)
}

function Invoke-ValidationScript {
    param([Parameter(Mandatory)][string]$FileName)

    $scriptPath = Join-Path $PSScriptRoot $FileName
    if (-not (Test-Path -LiteralPath $scriptPath)) {
        throw "Missing validation script: $scriptPath"
    }

    $hostExe = Get-PowerShellHost
    & $hostExe -NoProfile -ExecutionPolicy Bypass -File $scriptPath -RootPath $RootPath
    if ($LASTEXITCODE -ne 0) {
        throw "Validation script failed: $FileName"
    }
}

$mainScriptPath = Join-Path $RootPath 'professional-video-downloader.ps1'
$downloaderHelperCode = Import-DownloaderFunctions -ScriptPath $mainScriptPath -FunctionNames @(
    'Get-RemoteResponseContentType',
    'Get-RemoteResponseBody',
    'Get-InvokeWebRequestTimeoutParameterName',
    'Test-IsBinaryLikeText',
    'Test-IsLikelyBatchSourceUrl',
    'Get-UrlLikeTokensFromText',
    'Get-BatchSourceProbe',
    'Expand-UrlList',
    'Test-IsHttpUrl',
    'Read-UrlListInteractive',
    'Test-IsBatchSource',
    'Read-UrlsFromSource',
    'Build-YtDlpArgumentList',
    'Invoke-YtDlpDownload',
    'Format-SafeDiagnosticUrl',
    'Protect-DiagnosticText',
    'Invoke-ExitPause',
    'Get-YtDlpVersionInfo',
    'Assert-YtDlpMinimumVersion',
    'Get-YtDlpExecutablePath',
    'Get-YtDlpVersionText',
    'Invoke-YtDlpSelfUpdate',
    'Invoke-YtDlpUpdatePreflight'
)
. ([scriptblock]::Create($downloaderHelperCode))

$RemoteBatchSourceTimeoutSec = 15
$RemoteBatchSourceMaxRedirections = 5
$RemoteBatchSourceMaxBytes = 1MB
$DefaultImpersonateTarget = 'chrome'

function Invoke-UrlValidationScenario {
    Assert-True (Test-IsHttpUrl 'https://example.com/watch?v=abc') 'https URLs should be accepted.'
    Assert-True (Test-IsHttpUrl 'http://example.com/watch?v=abc') 'http URLs should be accepted.'
    Assert-True (-not (Test-IsHttpUrl 'ftp://example.com/video')) 'Unsupported schemes should be rejected.'
    Assert-True (-not (Test-IsHttpUrl 'example.com/video')) 'Bare host names should be rejected.'

    $expanded = Expand-UrlList -Raw @(
        'https://example.com/raw',
        'https://example.com/alpha,https://example.com/beta',
        'https://example.com/path;session=1',
        'https://example.com/raw',
        '   '
    )

    $expected = @(
        'https://example.com/raw',
        'https://example.com/alpha',
        'https://example.com/beta',
        'https://example.com/path;session=1'
    )

    Assert-True ($expanded.Count -eq $expected.Count) ('Expanded URL list count mismatch. Expected {0} but got {1}.' -f $expected.Count, $expanded.Count)
    for ($i = 0; $i -lt $expected.Count; $i++) {
        Assert-True ($expanded[$i] -eq $expected[$i]) ('Expanded URL order mismatch at index {0}. Expected {1} but got {2}.' -f $i, $expected[$i], $expanded[$i])
    }
}

function Invoke-BatchSourceScenario {
    Clear-TestState

    $workspace = New-TestWorkspace
    $localFile = Join-Path $workspace 'urls.txt'
    Set-Content -LiteralPath $localFile -Encoding Ascii -Value "https://example.com/local-one`nhttps://example.com/local-two"

    try {
        $localProbe = Get-BatchSourceProbe -Token $localFile
        Assert-True $localProbe.IsBatchSource 'Local files should remain valid batch sources.'

        Set-WebResponse -Uri 'https://example.com/raw' -Body "https://example.com/raw-one`nhttps://example.com/raw-two" -ContentType 'text/plain; charset=utf-8'
        $remoteProbe = Get-BatchSourceProbe -Token 'https://example.com/raw' -ForceRemoteProbe
        Assert-True $remoteProbe.IsBatchSource 'Remote raw text should be recognized as a batch source.'

        $body = Read-UrlsFromSource -Source 'https://example.com/raw' -Probe $remoteProbe
        Assert-True ($body.Count -eq 1) 'Normal small remote lists should load as a single batch body.'
        Assert-True ($body[0] -match 'https://example.com/raw-one') 'Remote raw lists should preserve the first URL.'
        Assert-True ($body[0] -match 'https://example.com/raw-two') 'Remote raw lists should preserve the second URL.'

        Set-WebResponse -Uri 'https://example.com/plain' -Body 'notes without urls' -ContentType 'text/plain; charset=utf-8'
        $plainProbe = Get-BatchSourceProbe -Token 'https://example.com/plain' -ForceRemoteProbe
        Assert-True (-not $plainProbe.IsBatchSource) 'Plain text without URL-like tokens should be rejected.'
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }
}

function Invoke-InteractiveLocalFileScenario {
    Clear-TestState

    $workspace = New-TestWorkspace
    $filePath = Join-Path $workspace 'interactive-urls.txt'
    Set-Content -LiteralPath $filePath -Encoding Ascii -Value "https://example.com/interactive-one`nhttps://example.com/interactive-two"

    try {
        [void]$script:ReadHostQueue.Enqueue($filePath)
        [void]$script:ReadHostQueue.Enqueue('')

        $result = Read-UrlListInteractive
        Assert-True ($result.Count -eq 1) 'Interactive helper should return the raw file body as a single batch token.'
        Assert-True ($result[0] -match 'interactive-one') 'Interactive helper did not read the local file body.'
        Assert-True ($result[0] -match 'interactive-two') 'Interactive helper did not preserve the full local file body.'
        Assert-True ($script:WebRequestCalls.Count -eq 0) 'Local file interactive input should not trigger web requests.'
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }
}

function Invoke-InteractiveRemoteBatchScenario {
    Clear-TestState

    Set-WebResponse -Uri 'https://example.com/raw-list.txt' -Body "https://example.com/remote-one`nhttps://example.com/remote-two" -ContentType 'text/plain; charset=utf-8'

    [void]$script:ReadHostQueue.Enqueue('https://example.com/raw-list.txt')
    [void]$script:ReadHostQueue.Enqueue('')

    $result = Read-UrlListInteractive
    Assert-True ($result.Count -eq 1) 'Remote interactive input should remain a single batch token.'
    Assert-True ($result[0] -match 'remote-one') 'Remote interactive input did not preserve the first URL.'
    Assert-True ($result[0] -match 'remote-two') 'Remote interactive input did not preserve the second URL.'
    Assert-True ($script:WebRequestCalls.Count -eq 1) 'Remote interactive input should be fetched once.'
}

function Invoke-EmptyInteractiveInputScenario {
    Clear-TestState

    [void]$script:ReadHostQueue.Enqueue('')
    [void]$script:ReadHostQueue.Enqueue('')
    [void]$script:ReadHostQueue.Enqueue('')

    $attempt = 0
    $rawUrlInput = [System.Collections.Generic.List[string]]::new()
    $elapsed = Measure-Command {
        while ($rawUrlInput.Count -eq 0 -and $attempt -lt 3) {
            $attempt++
            $lines = Read-UrlListInteractive
            foreach ($l in $lines) { [void]$rawUrlInput.Add($l) }
        }
    }

    Assert-True ($rawUrlInput.Count -eq 0) 'Empty interactive input should still produce no URLs.'
    Assert-True ($elapsed.TotalMilliseconds -lt 1000) "Empty interactive input loop should return quickly, took $([int]$elapsed.TotalMilliseconds) ms."
}

function Invoke-ArgumentBuilderScenario {
    $arguments = Build-YtDlpArgumentList `
        -TargetUrl 'https://example.com/video' `
        -OutputTemplate 'C:\Downloads\%(title)s [%(id)s].%(ext)s' `
        -AudioOnly $true `
        -AllowPlaylist $true `
        -CookiesFromBrowser 'firefox' `
        -ImpersonateTarget 'chrome' `
        -ExtractorArgs 'generic:impersonate'

    $list = @($arguments)
    $argumentText = $list -join ' '

    Assert-True ($list -contains '--format') 'Audio-only format selector missing.'
    Assert-True ($list -contains 'bestaudio/best') 'Audio-only bestaudio selector missing.'
    Assert-True ($list -contains '--extract-audio') 'Audio-only extraction flag missing.'
    Assert-True ($list -contains '--audio-format') 'Audio-only format flag missing.'
    Assert-True ($list -contains 'mp3') 'Audio-only target format missing.'
    Assert-True ($list -contains '--audio-quality') 'Audio-only quality flag missing.'
    Assert-True ($list -contains '0') 'Audio-only quality value missing.'
    Assert-True (-not ($list -contains '--no-playlist')) 'Playlist disabling flag should be omitted when playlists are allowed.'
    Assert-True ($list -contains '--cookies-from-browser') 'Browser cookie flag missing.'
    Assert-True ($list -contains 'firefox') 'Browser cookie target missing.'
    Assert-True ($list -contains '--impersonate') 'Impersonation flag missing.'
    Assert-True ($list -contains '--extractor-args') 'Extractor args flag missing.'
    Assert-True ($list -contains 'generic:impersonate') 'Extractor args value missing.'
    Assert-True ($list -contains '--output') 'Output template flag missing.'
    Assert-True ($argumentText -match [regex]::Escape('C:\Downloads\%(title)s [%(id)s].%(ext)s')) 'Output template missing from yt-dlp arguments.'
    Assert-True ($argumentText -match [regex]::Escape('https://example.com/video')) 'Target URL missing from yt-dlp arguments.'
}

function Invoke-VersionGateScenario {
    $stable = Get-YtDlpVersionInfo -VersionText 'yt-dlp 2024.01.01'
    Assert-True ($stable.Raw -eq 'yt-dlp 2024.01.01') 'Version parser did not preserve the raw text.'
    Assert-True ($stable.CoreText -eq '2024.01.01') 'Version parser did not keep the numeric core text.'
    Assert-True ($stable.Suffix -eq '') 'Stable versions should not report a suffix.'

    $prerelease = Get-YtDlpVersionInfo -VersionText 'yt-dlp 2024.01.01-alpha'
    Assert-True ($prerelease.Suffix -eq '-alpha') 'Prerelease suffix should be preserved.'

    $plainVersion = Get-YtDlpVersionInfo -VersionText '2026.08.19'
    Assert-True ($plainVersion.CoreText -eq '2026.08.19') 'Plain yt-dlp version output should be accepted.'

    $invalidRejected = $false
    try {
        $null = Get-YtDlpVersionInfo -VersionText 'warning: yt-dlp 2026.08.19 failed'
    }
    catch {
        $invalidRejected = $true
    }
    Assert-True $invalidRejected 'Version parser should reject extra text around a version.'
}

function New-YtDlpPreflightTestDependencies {
    param([Parameter(Mandatory)][hashtable]$State)

    $versionReader = {
        param($Path)
        $State.VersionCalls++
        $State.VersionPath = $Path
        if ($Path -ne $State.ExecutablePath) { throw 'Version check used a different executable path.' }
        return $State.Version
    }.GetNewClosure()
    $updateAction = {
        param($Path)
        $State.UpdateCalls++
        $State.UpdatePath = $Path
        $State.UpdateArguments = @('-U')
        if ($Path -ne $State.ExecutablePath) { throw 'Update used a different executable path.' }
        return [pscustomobject]@{ ExitCode = $State.UpdateExitCode; Output = 'synthetic updater output' }
    }.GetNewClosure()

    return [pscustomobject]@{ VersionReader = $versionReader; UpdateAction = $updateAction }
}

function Invoke-YtDlpUpdatePreflightScenarios {
    $executablePath = Join-Path ([IO.Path]::GetTempPath()) 'fake-yt-dlp.exe'
    $helperState = @{ ExecutablePath = $executablePath; UpdateCalls = 0; UpdateArguments = @() }
    $helperRunner = {
        param($ExecutablePath, [string[]]$Arguments)
        $helperState.UpdateCalls++
        $helperState.UpdatePath = $ExecutablePath
        $helperState.UpdateArguments = @($Arguments)
        return [pscustomobject]@{ ExitCode = 0; Output = 'synthetic updater output' }
    }.GetNewClosure()
    $null = Invoke-YtDlpSelfUpdate -ExecutablePath $executablePath -ProcessRunner $helperRunner
    Assert-True ($helperState.UpdateCalls -eq 1 -and $helperState.UpdatePath -eq $executablePath) 'The self-update helper must call the selected executable once.'
    Assert-True ($helperState.UpdateArguments.Count -eq 1 -and $helperState.UpdateArguments[0] -ceq '-U') 'The self-update helper must pass exactly -U.'

    foreach ($versionText in @('2024.01.01', '2026.08.19', '2026.10.26', '2027.01.01')) {
        $state = @{
            ExecutablePath = $executablePath
            Version = $versionText
            VersionCalls = 0
            UpdateCalls = 0
            UpdateExitCode = 0
        }
        $dependencies = New-YtDlpPreflightTestDependencies -State $state
        $result = Invoke-YtDlpUpdatePreflight -ExecutablePath $executablePath -VersionReader $dependencies.VersionReader -UpdateAction $dependencies.UpdateAction -MinimumVersion ([version]'2024.1.1') -MinimumVersionText '2024.01.01'
        Assert-True ($state.UpdateCalls -eq 1) "yt-dlp -U must run once for installed version $versionText."
        Assert-True ($state.UpdatePath -eq $executablePath -and $state.VersionPath -eq $executablePath) 'Update and version verification must use the same resolved executable.'
        Assert-True ($state.VersionCalls -eq 1 -and $result.UpdateInvoked) 'Successful updater must be followed by one version verification.'
        Assert-True ($result.InstalledText -eq $versionText) 'The preflight should return the version reported after update.'
    }

    $skipState = @{ ExecutablePath = $executablePath; Version = '2026.08.19'; VersionCalls = 0; UpdateCalls = 0; UpdateExitCode = 0 }
    $skipDependencies = New-YtDlpPreflightTestDependencies -State $skipState
    $skipResult = Invoke-YtDlpUpdatePreflight -ExecutablePath $executablePath -VersionReader $skipDependencies.VersionReader -UpdateAction $skipDependencies.UpdateAction -SkipLatestReleaseCheck -MinimumVersion ([version]'2024.1.1') -MinimumVersionText '2024.01.01'
    Assert-True ($skipState.UpdateCalls -eq 1) 'The deprecated skip switch must not bypass yt-dlp -U.'
    Assert-True ($skipResult.Notice -match 'deprecated and ignored') 'The deprecated skip switch should report that it is ignored.'

    $belowFloorState = @{ ExecutablePath = $executablePath; Version = '2023.12.31'; VersionCalls = 0; UpdateCalls = 0; UpdateExitCode = 0 }
    $belowFloorDependencies = New-YtDlpPreflightTestDependencies -State $belowFloorState
    $belowFloorRejected = $false
    try {
        $null = Invoke-YtDlpUpdatePreflight -ExecutablePath $executablePath -VersionReader $belowFloorDependencies.VersionReader -UpdateAction $belowFloorDependencies.UpdateAction -MinimumVersion ([version]'2024.1.1') -MinimumVersionText '2024.01.01'
    } catch { $belowFloorRejected = $_.Exception.Message -match 'too old|Minimum required' }
    Assert-True $belowFloorRejected 'A version still below the minimum after self-update must stop processing.'
    Assert-True ($belowFloorState.UpdateCalls -eq 1 -and $belowFloorState.VersionCalls -eq 1) 'The floor check must happen after yt-dlp -U and same-path version verification.'

    $invalidState = @{ ExecutablePath = $executablePath; Version = 'invalid output'; VersionCalls = 0; UpdateCalls = 0; UpdateExitCode = 0 }
    $invalidDependencies = New-YtDlpPreflightTestDependencies -State $invalidState
    $invalidRejected = $false
    try {
        $null = Invoke-YtDlpUpdatePreflight -ExecutablePath $executablePath -VersionReader $invalidDependencies.VersionReader -UpdateAction $invalidDependencies.UpdateAction -MinimumVersion ([version]'2024.1.1') -MinimumVersionText '2024.01.01'
    } catch { $invalidRejected = $_.Exception.Message -match 'version verification failed' }
    Assert-True $invalidRejected 'Malformed post-update version output must stop processing.'
    Assert-True ($invalidState.UpdateCalls -eq 1) 'Malformed version output must not prevent the initial yt-dlp -U call.'

    $failedState = @{ ExecutablePath = $executablePath; Version = '2026.08.19'; VersionCalls = 0; UpdateCalls = 0; UpdateExitCode = 7 }
    $failedDependencies = New-YtDlpPreflightTestDependencies -State $failedState
    $updateFailureRejected = $false
    try {
        $null = Invoke-YtDlpUpdatePreflight -ExecutablePath $executablePath -VersionReader $failedDependencies.VersionReader -UpdateAction $failedDependencies.UpdateAction -MinimumVersion ([version]'2024.1.1') -MinimumVersionText '2024.01.01'
    } catch { $updateFailureRejected = $_.Exception.Message -match 'exit code 7' }
    Assert-True $updateFailureRejected 'A nonzero yt-dlp -U result must stop media processing.'
    Assert-True ($failedState.UpdateCalls -eq 1 -and $failedState.VersionCalls -eq 0) 'A failed update must not proceed to version verification.'
}
function Invoke-ExitPauseScenario {
    Clear-TestState

    $script:PauseOnExit = $false
    $script:PauseSleepSeconds = $null
    function global:Start-Sleep {
        param([int]$Seconds)
        $script:PauseSleepSeconds = $Seconds
    }

    try {
        Invoke-ExitPause -Seconds 4
        Assert-True ($null -eq $script:PauseSleepSeconds) 'Pause helper should not sleep when opt-in is disabled.'

        $script:PauseOnExit = $true
        Invoke-ExitPause -Seconds 4
        Assert-True ($script:PauseSleepSeconds -eq 4) "Pause helper should request a four-second sleep when opt-in is enabled, saw '$script:PauseSleepSeconds'."
    }
    finally {
        Remove-Item function:\global:Start-Sleep -ErrorAction SilentlyContinue
        $script:PauseOnExit = $false
        $script:PauseSleepSeconds = $null
    }
}

function Assert-SyntheticMarkersAbsent {
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][string[]]$Markers,
        [Parameter(Mandatory)][string]$Surface
    )

    foreach ($marker in $Markers) {
        Assert-True (-not $Text.Contains($marker)) "$Surface exposed a synthetic private URL marker."
    }
}

function Invoke-DiagnosticRedactionScenario {
    $videoUrl = 'https://pvd-url-user-marker:pvd-url-pass-marker@media.example/private/video?token=pvd-query-marker#pvd-fragment-marker'
    $sourceUrl = 'http://pvd-source-user-marker:pvd-source-pass-marker@127.0.0.1:1/list.txt?token=pvd-source-query-marker#pvd-source-fragment-marker'
    $malformedUrl = 'https://pvd-malformed-user-marker:pvd-malformed-pass-marker@[invalid-host/path?token=pvd-malformed-query-marker#pvd-malformed-fragment-marker'
    $markers = @(
        'pvd-url-user-marker', 'pvd-url-pass-marker', 'pvd-query-marker', 'pvd-fragment-marker',
        'pvd-source-user-marker', 'pvd-source-pass-marker', 'pvd-source-query-marker', 'pvd-source-fragment-marker',
        'pvd-malformed-user-marker', 'pvd-malformed-pass-marker', 'pvd-malformed-query-marker', 'pvd-malformed-fragment-marker',
        'pvd-child-query-marker', 'pvd-child-fragment-marker'
    )

    $safeUrl = Format-SafeDiagnosticUrl -Url $videoUrl
    Assert-True ($safeUrl -eq 'https://media.example/private/video') 'Safe URL formatting should retain only scheme, host, and path.'
    $safeMalformedUrl = Format-SafeDiagnosticUrl -Url $malformedUrl
    Assert-True ($safeMalformedUrl -eq '[URL REDACTED]') 'Malformed URL formatting should return the fixed redacted marker.'
    $safeMalformedText = Protect-DiagnosticText -Text ("Source: {0}" -f $malformedUrl) -KnownUrls @($malformedUrl)
    Assert-SyntheticMarkersAbsent -Text $safeMalformedText -Markers $markers -Surface 'Malformed URL formatting'

    $workspace = New-TestWorkspace
    $environmentNames = @(
        'LOCALAPPDATA', 'PATH', 'PVD_MAIN_SCRIPT', 'PVD_DOWNLOAD_PATH', 'PVD_TEST_CAPTURE',
        'PVD_TEST_MODE', 'PVD_TEST_KIND', 'PVD_TEST_URL', 'PVD_TEST_INPUT_SOURCE', 'PVD_TEST_BATCH_BODY', 'PVD_TEST_PROGRESS'
    )
    $originalEnvironment = @{}
    foreach ($name in $environmentNames) {
        $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
    }

    try {
        $binPath = Join-Path $workspace 'bin'
        $statePath = Join-Path $workspace 'state'
        $downloadPath = Join-Path $workspace 'downloads'
        New-Item -ItemType Directory -Path $binPath, $statePath, $downloadPath -Force | Out-Null

        $fakeDownloaderPath = Join-Path $binPath 'yt-dlp.cmd'
        $fakeDownloaderLines = @(
            '@echo off',
            'if /i "%~1"=="--version" (',
            '  echo 2099.12.31',
            '  exit /b 0',
            ')',
            'if /i "%~1"=="-U" exit /b 0',
            '>>"%PVD_TEST_CAPTURE%" echo %*',
            'if /i "%PVD_TEST_MODE%"=="failure" (',
            '  echo ERROR: https://child.example/private?token=pvd-child-query-marker#pvd-child-fragment-marker',
            '  exit /b 7',
            ')',
            'echo [download] Destination: fake-video.mp4',
            'exit /b 0'
        )
        Set-Content -LiteralPath $fakeDownloaderPath -Value $fakeDownloaderLines -Encoding Ascii

        $launcherPath = Join-Path $workspace 'run-downloader.ps1'
        $launcherText = @'
[CmdletBinding()]
param()

function global:Invoke-PvdTestWebRequest {
    [CmdletBinding()]
    param(
        [string]$Uri,
        [hashtable]$Headers,
        [switch]$UseBasicParsing,
        [int]$TimeoutSec,
        [int]$MaximumRedirection,
        [string]$OutFile
    )

    if ($OutFile) {
        [System.IO.File]::WriteAllText($OutFile, [string]$env:PVD_TEST_BATCH_BODY)
        return [pscustomobject]@{
            StatusCode = [int]200
            ContentType = 'text/plain; charset=utf-8'
            Headers = @{ 'Content-Type' = 'text/plain; charset=utf-8' }
        }
    }

    throw 'Unexpected test web request.'
}
Set-Alias -Name Invoke-WebRequest -Value Invoke-PvdTestWebRequest -Scope Global -Force
function global:Write-Progress {
    param(
        [int]$Id,
        [string]$Activity,
        [string]$Status,
        [int]$PercentComplete,
        [switch]$Completed
    )

    if ($Status) {
        [System.IO.File]::AppendAllText($env:PVD_TEST_PROGRESS, ($Status + [Environment]::NewLine))
    }
}
$ErrorActionPreference = 'Stop'

if ($env:PVD_TEST_KIND -eq 'inputfile') {
    & $env:PVD_MAIN_SCRIPT -InputFile $env:PVD_TEST_INPUT_SOURCE -DownloadPath $env:PVD_DOWNLOAD_PATH
}
else {
    & $env:PVD_MAIN_SCRIPT -Url $env:PVD_TEST_URL -DownloadPath $env:PVD_DOWNLOAD_PATH
}
exit $LASTEXITCODE
'@
        Set-Content -LiteralPath $launcherPath -Value $launcherText -Encoding Ascii

        $env:LOCALAPPDATA = $statePath
        $env:PATH = $binPath + [System.IO.Path]::PathSeparator + $originalEnvironment['PATH']
        $env:PVD_MAIN_SCRIPT = Join-Path $RootPath 'professional-video-downloader.ps1'
        $env:PVD_DOWNLOAD_PATH = $downloadPath
        $env:PVD_TEST_URL = $videoUrl
        $env:PVD_TEST_INPUT_SOURCE = $sourceUrl
        $env:PVD_TEST_BATCH_BODY = $videoUrl
        $env:PVD_TEST_PROGRESS = Join-Path $workspace 'progress-capture.txt'

        $hostExe = Get-PowerShellHost
        $argumentCapture = Join-Path $workspace 'success-arguments.txt'
        $env:PVD_TEST_CAPTURE = $argumentCapture
        $env:PVD_TEST_MODE = 'success'
        $env:PVD_TEST_KIND = 'url'
        $successOutput = (& $hostExe -NoProfile -ExecutionPolicy Bypass -File $launcherPath 2>&1 | Out-String)
        $successExitCode = $LASTEXITCODE
        Assert-True ($successExitCode -eq 0) "Synthetic success run exited with code $successExitCode."
        $successArguments = Get-Content -LiteralPath $argumentCapture -Raw -ErrorAction Stop
        $forwardedSuccessUrlCount = [regex]::Matches($successArguments, [regex]::Escape($videoUrl)).Count
        Assert-True ($forwardedSuccessUrlCount -eq 1) 'The exact synthetic URL should reach the fake downloader exactly once on success.'
        Assert-True ($successOutput.Contains('https://media.example/private/video')) 'Success output should retain the safe host and path.'
        Assert-True ($successOutput.Contains('Total: 1  |  Succeeded: 1  |  Failed: 0')) 'Success counts should remain unchanged.'
        Assert-True ($successOutput.Contains("Saved to: $downloadPath")) 'Success output should retain the selected download path.'
        Assert-SyntheticMarkersAbsent -Text $successOutput -Markers $markers -Surface 'Success console output'
        $progressOutput = Get-Content -LiteralPath $env:PVD_TEST_PROGRESS -Raw -ErrorAction Stop
        Assert-True ($progressOutput.Contains('https://media.example/private/video')) 'Progress should retain the safe target host and path.'
        Assert-SyntheticMarkersAbsent -Text $progressOutput -Markers $markers -Surface 'Progress output'

        $localBatchPath = Join-Path $workspace 'batch-list.txt'
        Set-Content -LiteralPath $localBatchPath -Value $videoUrl -Encoding Ascii
        $argumentCapture = Join-Path $workspace 'failure-arguments.txt'
        $env:PVD_TEST_CAPTURE = $argumentCapture
        $env:PVD_TEST_MODE = 'failure'
        $env:PVD_TEST_KIND = 'inputfile'
        $env:PVD_TEST_INPUT_SOURCE = $localBatchPath
        $failureOutput = (& $hostExe -NoProfile -ExecutionPolicy Bypass -File $launcherPath 2>&1 | Out-String)
        $failureExitCode = $LASTEXITCODE
        Assert-True ($failureExitCode -eq 1) "Synthetic nonzero run should report one failure, got exit code $failureExitCode."
        Assert-True (Test-Path -LiteralPath $argumentCapture) ("Synthetic local batch run did not invoke the fake downloader. Output: {0}" -f $failureOutput)
        $failureArguments = Get-Content -LiteralPath $argumentCapture -Raw -ErrorAction Stop
        $forwardedFailureUrlCount = [regex]::Matches($failureArguments, [regex]::Escape($videoUrl)).Count
        Assert-True ($forwardedFailureUrlCount -eq 1) 'The exact synthetic URL from the local batch should reach the fake downloader exactly once.'
        Assert-True ($failureOutput.Contains('Total: 1  |  Succeeded: 0  |  Failed: 1')) 'Failure counts should remain unchanged.'
        Assert-True ($failureOutput.Contains('FAIL')) 'The result table should preserve the failure status.'
        Assert-True ($failureOutput.Contains('https://child.example/private')) 'Child-process errors should retain the safe host and path.'
        Assert-SyntheticMarkersAbsent -Text $failureOutput -Markers $markers -Surface 'Failure console output'

        $env:PVD_TEST_MODE = 'success'
        $env:PVD_TEST_KIND = 'inputfile'
        $env:PVD_TEST_INPUT_SOURCE = $sourceUrl
        $remoteSourceOutput = (& $hostExe -NoProfile -ExecutionPolicy Bypass -File $launcherPath 2>&1 | Out-String)
        $remoteSourceExitCode = $LASTEXITCODE
        Assert-True ($remoteSourceExitCode -eq 1) "Unreachable synthetic remote batch source should fail closed, got exit code $remoteSourceExitCode."
        Assert-True ($remoteSourceOutput.Contains('http://127.0.0.1:1/list.txt')) 'Remote -InputFile output should retain the safe source host and path.'
        Assert-SyntheticMarkersAbsent -Text $remoteSourceOutput -Markers $markers -Surface 'Remote -InputFile console output'

        $executableVariable = Get-Variable -Name YtDlpExecutable -Scope Script -ErrorAction SilentlyContinue
        $originalExecutable = if ($executableVariable) { $executableVariable.Value } else { $null }
        $originalErrorActionPreference = $ErrorActionPreference
        $Script:YtDlpExecutable = Join-Path $workspace 'missing-yt-dlp.exe'
        $ErrorActionPreference = 'Stop'
        $throwArguments = Build-YtDlpArgumentList -TargetUrl $videoUrl -OutputTemplate 'synthetic-output.%(ext)s' -AudioOnly $false -AllowPlaylist $false
        $thrownProcessError = $null
        try {
            Invoke-YtDlpDownload -Arguments $throwArguments | Out-Null
        }
        catch {
            $thrownProcessError = Protect-DiagnosticText -Text ("{0} {1}" -f $_.Exception.Message, $videoUrl) -KnownUrls @($videoUrl)
        }
        finally {
            if ($executableVariable) {
                $Script:YtDlpExecutable = $originalExecutable
            }
            else {
                Remove-Variable -Name YtDlpExecutable -Scope Script -ErrorAction SilentlyContinue
            }
            $ErrorActionPreference = $originalErrorActionPreference
        }
        Assert-True (-not [string]::IsNullOrWhiteSpace($thrownProcessError)) 'A missing child executable should produce a handled process-launch error.'
        Assert-True ($thrownProcessError.Contains('https://media.example/private/video')) 'The thrown-process diagnostic should retain the safe target host and path.'
        Assert-SyntheticMarkersAbsent -Text $thrownProcessError -Markers $markers -Surface 'Thrown-process diagnostic'

        $logDirectory = Join-Path (Join-Path (Join-Path $statePath 'myTech.Today') 'professional-video-downloader') 'logs'
        $logFiles = @(Get-ChildItem -LiteralPath $logDirectory -Filter '*.log' -File -ErrorAction Stop)
        Assert-True ($logFiles.Count -gt 0) 'The synthetic runs should write the normal daily log file.'
        $allLogText = ($logFiles | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n"
        Assert-True ([regex]::IsMatch($allLogText, '(?m)^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3} \[(INFO|WARN|ERROR|DEBUG)\] \[PID \d+\]')) 'Log timestamps and severity fields should retain their existing format.'
        Assert-True ($allLogText.Contains('https://media.example/private/video')) 'Logs should retain the safe target host and path.'
        Assert-True ($allLogText.Contains('http://127.0.0.1:1/list.txt')) 'Logs should retain the safe remote batch-source host and path.'
        Assert-SyntheticMarkersAbsent -Text $allLogText -Markers $markers -Surface 'Daily log file'
    }
    finally {
        foreach ($name in $environmentNames) {
            [Environment]::SetEnvironmentVariable($name, $originalEnvironment[$name], 'Process')
        }
        Remove-TestWorkspace -Path $workspace
    }
}

function Assert-StaticMetadata {
    $versionFilePath = Join-Path $RootPath 'VERSION'
    $mainScriptPath  = Join-Path $RootPath 'professional-video-downloader.ps1'
    $bootstrapPath   = Join-Path $RootPath 'install-bootstrap.ps1'
    $batchPath       = Join-Path $RootPath 'install.bat'
    $shellPath       = Join-Path $RootPath 'install.sh'
    $readmePath      = Join-Path $RootPath 'README.md'

    $version = (Get-FileText -Path $versionFilePath).Trim()
    $mainText = Get-FileText -Path $mainScriptPath
    $bootstrap = Get-FileText -Path $bootstrapPath
    $batch = Get-FileText -Path $batchPath
    $shell = Get-FileText -Path $shellPath
    $readme = Get-FileText -Path $readmePath
    $headerVersion = Get-MainScriptHeaderVersion -ScriptPath $mainScriptPath -ScriptText $mainText

    Assert-True ($version -eq $headerVersion) "Main script header version '$headerVersion' does not match VERSION '$version'."
    Assert-True ($mainText -match [regex]::Escape('Get-ProjectVersion -RootPath $PSScriptRoot')) 'Main script does not read VERSION at runtime.'
    Assert-True ($mainText -match [regex]::Escape('Get-DownloaderStateRoot')) 'Main script does not resolve writable runtime state separately from the install root.'
    Assert-True ($mainText -match [regex]::Escape('$Script:YtDlpExecutable = $ytDlpPreflight.ExecutablePath')) 'Main script does not use the executable path refreshed and verified by yt-dlp preflight.'
    Assert-True ($mainText -match [regex]::Escape('[switch]$SkipYtDlpLatestReleaseCheck')) 'Main script does not preserve the legacy compatibility switch.'
    Assert-True ($mainText -match [regex]::Escape('Write-Colored $ytDlpPreflight.Notice -Color $ColorWarning')) 'Main script does not visibly warn when the deprecated compatibility switch is used.'
    $parameterHelp = Get-Help -Name $mainScriptPath -Parameter SkipYtDlpLatestReleaseCheck
    $parameterHelpText = ($parameterHelp.Description | ForEach-Object { $_.Text }) -join ' '
    Assert-True ($parameterHelpText -match 'Deprecated compatibility switch' -and $parameterHelpText -match 'yt-dlp -U') 'PowerShell help does not explain the deprecated switch behavior.'
    Assert-True ($readme -match [regex]::Escape('-SkipYtDlpLatestReleaseCheck')) 'README does not document the deprecated compatibility switch.'
    Assert-True ($readme -match 'always invoked with exactly' -and $readme -match 'yt-dlp -U') 'README does not document unconditional yt-dlp self-update.'
    $preflightPosition = $mainText.IndexOf('$ytDlpPreflight = Invoke-YtDlpUpdatePreflight')
    $downloadPosition = $mainText.IndexOf('# --------------------- DOWNLOAD EXECUTION')
    Assert-True ($preflightPosition -ge 0 -and $preflightPosition -lt $downloadPosition) 'yt-dlp preflight must run before the download execution section.'
    Assert-True ($mainText -match [regex]::Escape('& $Script:YtDlpExecutable @Arguments')) 'Downloads do not use the executable resolved and verified by preflight.'
    Assert-True ($bootstrap -match [regex]::Escape('Get-ProjectVersion -RootPath $SourceDir')) 'Bootstrap does not read VERSION at runtime.'
    Assert-True ($batch -match [regex]::Escape('Professional Video Downloader v%APP_VERSION% - Setup')) 'Batch installer banner does not use the shared version placeholder.'
    Assert-True ($shell -match [regex]::Escape('Professional Video Downloader v${APP_VERSION} - Setup')) 'POSIX installer banner does not use the shared version placeholder.'
    Assert-True ($readme -match [regex]::Escape('git clone https://github.com/mytech-today-now/professional-video-downloader.git')) 'README does not provide the repository clone command.'
    Assert-True ($readme -match [regex]::Escape('.\install.bat')) 'README does not provide the Windows installer command.'
    Assert-True ($readme -match [regex]::Escape('chmod +x ./install.sh')) 'README does not provide the POSIX installer command.'
    Assert-True ($readme -notmatch 'raw\.githubusercontent\.com/mytech-today-now/professional-video-downloader/v[^/]+/install-bootstrap\.ps1') 'README points the installer example at an unverified release tag.'
    Assert-True ($readme -match [regex]::Escape('%ProgramFiles%\myTech.Today\professional-video-downloader')) 'README does not document the Windows machine-wide install root.'
    Assert-True ($readme -match [regex]::Escape('%ProgramData%\Microsoft\Windows\Start Menu\Programs\myTech.Today')) 'README does not document the machine-wide Start Menu shortcut path.'
    Assert-True ($readme -match [regex]::Escape('/Applications/mytech-today/professional-video-downloader/')) 'README does not document the macOS install root.'
    Assert-True ($readme -match [regex]::Escape('/usr/bin/mytech-today/professional-video-downloader/')) 'README does not document the Linux install root.'
    Assert-True ($readme -match 'LOCALAPPDATA|XDG_STATE_HOME|Application Support|local state') 'README does not describe the writable runtime-state location.'
    Assert-True ($mainText -match [regex]::Escape("Arguments @('-U')")) "Main script does not invoke the self-updater with exactly -U."
    Assert-True ($bootstrap -match [regex]::Escape("Arguments @('-U')")) "Bootstrap does not invoke the self-updater with exactly -U."
    Assert-True ($shell -match [regex]::Escape('-U; then')) "POSIX installer does not invoke yt-dlp with exactly -U."
    Assert-True ($readme -match 'yt-dlp -U') "README does not document unconditional yt-dlp self-update."
}

}

Describe 'Downloader helpers' {
    It 'redacts private URL values from console, progress, child output, and persistent logs' {
        Invoke-DiagnosticRedactionScenario
    }

    It 'covers URL validation and list expansion' {
        Invoke-UrlValidationScenario
    }

    It 'covers batch-source detection for local files, remote lists, and plain text rejection' {
        Invoke-BatchSourceScenario
    }

    It 'covers interactive local-file intake' {
        Invoke-InteractiveLocalFileScenario
    }

    It 'covers interactive remote batch intake' {
        Invoke-InteractiveRemoteBatchScenario
    }

    It 'covers empty interactive input without delay' {
        Invoke-EmptyInteractiveInputScenario
    }

    It 'covers yt-dlp argument building' {
        Invoke-ArgumentBuilderScenario
    }

    It 'covers yt-dlp version parsing and minimum version checks' {
        Invoke-VersionGateScenario
    }

    It 'always invokes yt-dlp -U and verifies the same executable before processing' {
        Invoke-YtDlpUpdatePreflightScenarios
    }

    It 'covers the opt-in exit pause gate' {
        Invoke-ExitPauseScenario
    }
}

Describe 'Metadata' {
    It 'keeps README install commands and version metadata aligned' {
        Assert-StaticMetadata
    }
}

Describe 'Main script smoke' {
    It 'covers runtime logging format and warning behavior' {
        Invoke-ValidationScript 'version-sync.ps1'
    }
}

Describe 'Bootstrap' {
    It 'keeps the bootstrap installer security checks intact' {
        Invoke-ValidationScript 'install-bootstrap-security.ps1'
    }
}
