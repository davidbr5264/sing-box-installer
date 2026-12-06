<#
.SYNOPSIS
    Interactive & unattended Windows background runner for sing-box (Native Scheduled Task + SHA256 verification).
.USAGE
    Interactive (one-liner):
        irm https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1 | iex

    Unattended with config.json (local path or HTTPS URL):
        & ([scriptblock]::Create((irm https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1))) -Action install -ConfigPath "C:\path\to\config.json"
#>

param(
    [Parameter(Mandatory = $false)]
    [ValidateSet("", "install", "update", "update-script", "update-core", "restart", "start", "stop", "status", "edit", "logs", "errors", "check-ip", "refresh-config", "rollback", "uninstall")]
    [string]$Action = "",

    [Parameter(Mandatory = $false)]
    [string]$ConfigPath = "",

    [Parameter(Mandatory = $false)]
    [switch]$PreRelease,

    [Parameter(Mandatory = $false)]
    [string]$InstallDir = "$env:ProgramFiles\sing-box",

    [Parameter(Mandatory = $false)]
    [string]$ServiceName = "sing-box",

    [Parameter(Mandatory = $false)]
    [string]$ScriptUrl = "https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1"
)

$ScriptVersion = "2.0.0"
$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

function Reset-DeadDefaultWebProxy {
    try {
        if ([System.Net.WebRequest]::DefaultWebProxy) {
            $probeProxy = [System.Net.WebRequest]::DefaultWebProxy.GetProxy([Uri]"https://api.github.com")
            if ($probeProxy -and ($probeProxy.Host -in @("127.0.0.1", "localhost", "::1")) -and ($probeProxy.Port -gt 0)) {
                $tcp = New-Object System.Net.Sockets.TcpClient
                $iar = $tcp.BeginConnect($probeProxy.Host, $probeProxy.Port, $null, $null)
                $connected = $iar.AsyncWaitHandle.WaitOne(300, $false)
                if (-not $connected -or -not $tcp.Connected) {
                    $tcp.Close()
                    [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy
                } else {
                    $tcp.Close()
                }
            }
        }
    } catch {
        [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy
    }
}

Reset-DeadDefaultWebProxy

$parsedScriptUri = $null
if (-not [Uri]::TryCreate($ScriptUrl.Trim(), [UriKind]::Absolute, [ref]$parsedScriptUri) -or $parsedScriptUri.Scheme -ne "https" -or [string]::IsNullOrWhiteSpace($parsedScriptUri.Host)) {
    throw "Security error: -ScriptUrl '$ScriptUrl' must be a valid absolute HTTPS URL."
}

# --- Auto-Elevate to Administrator (EncodedCommand-safe) ---
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin) {
    Write-Host "[INFO] Requesting Administrator privileges..." -ForegroundColor Yellow
    $defaultInstallDir  = "$env:ProgramFiles\sing-box"
    $defaultServiceName = "sing-box"
    $defaultScriptUrl   = "https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1"

    if ($PSCommandPath -and (Test-Path $PSCommandPath)) {
        $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
        if ($Action)                                { $argList += " -Action `"$Action`"" }
        if ($ConfigPath)                            { $argList += " -ConfigPath `"$ConfigPath`"" }
        if ($PreRelease)                            { $argList += " -PreRelease" }
        if ($InstallDir -ne $defaultInstallDir)     { $argList += " -InstallDir `"$InstallDir`"" }
        if ($ServiceName -ne $defaultServiceName)   { $argList += " -ServiceName `"$ServiceName`"" }
        if ($ScriptUrl -ne $defaultScriptUrl)       { $argList += " -ScriptUrl `"$ScriptUrl`"" }
        Start-Process powershell.exe -Verb RunAs -ArgumentList $argList
    } else {
        $escapedUrl = $ScriptUrl.Replace("'", "''")
        $hasCustomParams = $Action -or $PreRelease -or $ConfigPath -or ($InstallDir -ne $defaultInstallDir) -or ($ServiceName -ne $defaultServiceName) -or ($ScriptUrl -ne $defaultScriptUrl)
        $cmd = if ($hasCustomParams) {
            $parts = @("& ([scriptblock]::Create((irm '$escapedUrl').TrimStart([char]0xFEFF)))")
            if ($Action)                              { $parts += "-Action '$($Action.Replace("'", "''"))'" }
            if ($ConfigPath)                          { $parts += "-ConfigPath '$($ConfigPath.Replace("'", "''"))'" }
            if ($PreRelease)                          { $parts += "-PreRelease" }
            if ($InstallDir -ne $defaultInstallDir)   { $parts += "-InstallDir '$($InstallDir.Replace("'", "''"))'" }
            if ($ServiceName -ne $defaultServiceName) { $parts += "-ServiceName '$($ServiceName.Replace("'", "''"))'" }
            if ($ScriptUrl -ne $defaultScriptUrl)     { $parts += "-ScriptUrl '$escapedUrl'" }
            $parts -join " "
        } else {
            "(irm '$escapedUrl').TrimStart([char]0xFEFF) | iex"
        }
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
        Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
    }
    return
}

$TempDir          = Join-Path $env:TEMP ("singbox-setup-" + [System.IO.Path]::GetRandomFileName())
$LogDir           = Join-Path $InstallDir "logs"
$LogFile          = Join-Path $LogDir "sing-box.log"
$ExePath          = Join-Path $InstallDir "sing-box.exe"
$BackupExe        = Join-Path $InstallDir "sing-box.exe.bak"
$LegacyNssmExe    = Join-Path $InstallDir "nssm.exe"
$TargetConfig     = Join-Path $InstallDir "config.json"
$BackupConfig     = Join-Path $InstallDir "config.json.bak"
$ConfigSourceFile = Join-Path $InstallDir "config-source.txt"
$LocalScript      = Join-Path $InstallDir "install.ps1"
$BackupScript     = Join-Path $InstallDir "install.ps1.bak"
$ScriptMetaFile   = Join-Path $InstallDir "script-meta.json"
$ChannelFile      = Join-Path $InstallDir "channel.txt"
$UpdateTaskName   = "$ServiceName-auto-update"
$RestartTaskName  = "$ServiceName-auto-restart"

function Write-Info([string]$msg) { Write-Host "[INFO]  $msg" -ForegroundColor Cyan }
function Write-Ok([string]$msg)   { Write-Host "[OK]    $msg" -ForegroundColor Green }
function Write-Warn([string]$msg) { Write-Host "[WARN]  $msg" -ForegroundColor Yellow }

function Invoke-CurlFallback {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $false)][string]$OutFile = "",
        [Parameter(Mandatory = $false)][hashtable]$Headers = @{ "User-Agent" = "sing-box-installer" },
        [Parameter(Mandatory = $false)][int]$TimeoutSec = 20
    )
    $curlCmd = Get-Command "curl.exe" -ErrorAction SilentlyContinue
    if (-not $curlCmd) {
        throw "curl.exe is not available for IPv4 fallback."
    }

    $targetFile = if ($OutFile) { $OutFile } else { Join-Path $env:TEMP ("singbox-curl-" + [System.IO.Path]::GetRandomFileName()) }
    $curlCfgFile = Join-Path $env:TEMP ("singbox-curlcfg-" + [System.IO.Path]::GetRandomFileName())

    # Use curl -K config file so PowerShell 5.1 never splits URLs on '=' or '?'
    $escUri = $Uri.Replace("\", "\\").Replace('"', '\"')
    $escOut = $targetFile.Replace("\", "\\").Replace('"', '\"')
    $cfgLines = @(
        "url = `"$escUri`""
        "output = `"$escOut`""
        "connect-timeout = 10"
        "max-time = $TimeoutSec"
    )
    foreach ($k in $Headers.Keys) {
        $escHdr = "${k}: $($Headers[$k])".Replace("\", "\\").Replace('"', '\"')
        $cfgLines += "header = `"$escHdr`""
    }
    [System.IO.File]::WriteAllLines($curlCfgFile, $cfgLines, (New-Object System.Text.UTF8Encoding($false)))

    try {
        # Try dual-stack first, then force IPv4 (-4) if IPv6 routing is broken on this network
        $errOut = ""
        $code = 1
        foreach ($ipFlag in @(@(), @("-4"))) {
            $curlArgs = @("-fsSL") + $ipFlag + @("-K", $curlCfgFile)
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            try {
                $errOut = & $curlCmd.Source @curlArgs 2>&1
                $code = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $prevEap
            }
            if ($code -eq 0 -and (Test-Path $targetFile)) {
                if ($OutFile) {
                    return $true
                } else {
                    return (Get-Content -Path $targetFile -Raw -Encoding UTF8)
                }
            }
        }
        throw "curl.exe failed to download $Uri (exit code $code): $($errOut -join ' ')"
    } finally {
        if (Test-Path $curlCfgFile) {
            Remove-Item -Path $curlCfgFile -Force -ErrorAction SilentlyContinue
        }
        if (-not $OutFile -and (Test-Path $targetFile)) {
            Remove-Item -Path $targetFile -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-SafeWebRequest {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $false)][string]$OutFile = "",
        [Parameter(Mandatory = $false)][hashtable]$Headers = @{ "User-Agent" = "sing-box-installer" },
        [Parameter(Mandatory = $false)][int]$TimeoutSec = 20
    )
    Reset-DeadDefaultWebProxy
    $params = @{
        Uri             = $Uri
        Headers         = $Headers
        TimeoutSec      = $TimeoutSec
        UseBasicParsing = $true
    }
    if ($OutFile) { $params["OutFile"] = $OutFile }
    try {
        return Invoke-WebRequest @params
    } catch {
        [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy
        try {
            return Invoke-WebRequest @params
        } catch {
            # Fallback to curl.exe (handles Happy Eyeballs & IPv4 fallback when .NET HttpWebRequest fails on IPv6)
            return Invoke-CurlFallback -Uri $Uri -OutFile $OutFile -Headers $Headers -TimeoutSec $TimeoutSec
        }
    }
}

function Invoke-SafeRestMethod {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $false)][hashtable]$Headers = @{ "User-Agent" = "sing-box-installer" },
        [Parameter(Mandatory = $false)][int]$TimeoutSec = 15
    )
    Reset-DeadDefaultWebProxy
    $params = @{
        Uri        = $Uri
        Headers    = $Headers
        TimeoutSec = $TimeoutSec
    }
    try {
        return Invoke-RestMethod @params
    } catch {
        [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy
        try {
            return Invoke-RestMethod @params
        } catch {
            $jsonRaw = Invoke-CurlFallback -Uri $Uri -Headers $Headers -TimeoutSec $TimeoutSec
            return ($jsonRaw | ConvertFrom-Json)
        }
    }
}

function Get-CpuArch {
    switch ($env:PROCESSOR_ARCHITECTURE) {
        "AMD64" { return "amd64" }
        "ARM64" { return "arm64" }
        default { throw "Unsupported CPU architecture: $env:PROCESSOR_ARCHITECTURE" }
    }
}

function Protect-SensitiveFile([string]$FilePath) {
    if (-not (Test-Path $FilePath)) { return }
    try {
        # Restrict ACLs to SYSTEM and Builtin Administrators only
        & icacls.exe $FilePath /inheritance:r /grant:r "*S-1-5-18:(F)" "*S-1-5-32-544:(F)" 2>$null | Out-Null
    } catch {
        Write-Warn "Could not tighten ACLs on ${FilePath}: $_"
    }
}

function Test-PowerShellSyntax([string]$FilePath) {
    $tokens = $null
    $errors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($FilePath, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count -gt 0) {
        $firstErr = $errors[0].Message
        throw "Downloaded script failed PowerShell syntax check: $firstErr"
    }
}

function Get-SingBoxBinaryVersion([string]$BinaryPath) {
    if (-not (Test-Path $BinaryPath)) { return $null }
    try {
        $firstLine = (& $BinaryPath version 2>$null | Select-Object -First 1)
        if ($firstLine -match "version\s+([^\s]+)") {
            return $Matches[1].TrimStart("v")
        }
    } catch {}
    return $null
}

function Get-InstalledSingBoxVersion {
    return Get-SingBoxBinaryVersion -BinaryPath $ExePath
}

function Get-ReleaseChannel {
    if ($PreRelease) { return "prerelease" }
    if (Test-Path $ChannelFile) {
        $saved = (Get-Content $ChannelFile -Raw -ErrorAction SilentlyContinue).Trim().ToLower()
        if ($saved -in @("stable", "prerelease")) { return $saved }
    }
    $ver = Get-InstalledSingBoxVersion
    if ($ver -and ($ver -match "-(alpha|beta|rc)")) { return "prerelease" }
    return "stable"
}

function Set-ReleaseChannel([string]$Channel) {
    if ($Channel -notin @("stable", "prerelease")) {
        throw "Invalid channel '$Channel'. Must be 'stable' or 'prerelease'."
    }
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    Set-Content -Path $ChannelFile -Value $Channel -Encoding ASCII -NoNewline
}

function Test-ValidHttpsUri([string]$Candidate) {
    if ([string]::IsNullOrWhiteSpace($Candidate)) { return $false }
    $u = $null
    return ([Uri]::TryCreate($Candidate.Trim(), [UriKind]::Absolute, [ref]$u) -and ($u.Scheme -eq "https") -and (-not [string]::IsNullOrWhiteSpace($u.Host)))
}

function Get-SavedConfigSourceUrl {
    if (-not (Test-Path $ConfigSourceFile)) { return $null }
    $url = (Get-Content $ConfigSourceFile -Raw -ErrorAction SilentlyContinue).Trim()
    if (Test-ValidHttpsUri $url) { return $url }
    return $null
}

function Set-SavedConfigSourceUrl([string]$Url) {
    if (Test-ValidHttpsUri $Url) {
        New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
        Set-Content -Path $ConfigSourceFile -Value $Url.Trim() -Encoding UTF8 -NoNewline
        Protect-SensitiveFile $ConfigSourceFile
    } elseif (Test-Path $ConfigSourceFile) {
        Remove-Item -Path $ConfigSourceFile -Force -ErrorAction SilentlyContinue
    }
}

function Get-RunnerState {
    $task = Get-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue
    if (-not $task) { return "Not Installed" }
    $procRunning = $null -ne (Get-CimInstance Win32_Process -Filter "Name = 'sing-box.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ExecutablePath -and $_.ExecutablePath.Equals($ExePath, [System.StringComparison]::OrdinalIgnoreCase) })
    if ($procRunning) { return "Running" }
    if ($task.State -eq "Disabled") { return "Disabled" }
    return "Stopped"
}

# ==============================================================================
# Manager Script Lifecycle: CLI Shim, Metadata, Multi-Source Update & Hot-Reload
# ==============================================================================

function Get-ScriptVersionFromFile([string]$FilePath) {
    if (-not (Test-Path $FilePath)) { return $null }
    try {
        $head = (Get-Content -Path $FilePath -TotalCount 45 -ErrorAction SilentlyContinue) -join "`n"
        if ($head -match '\$ScriptVersion\s*=\s*"([^"]+)"') {
            return $Matches[1]
        }
    } catch {}
    return "1.x"
}

function Get-ScriptMetadata {
    $installedVer = if (Test-Path $LocalScript) { Get-ScriptVersionFromFile $LocalScript } else { $ScriptVersion }
    $installedSha = if (Test-Path $LocalScript) { (Get-FileHash -Path $LocalScript -Algorithm SHA256).Hash } else { "" }
    $meta = [ordered]@{
        version   = $installedVer
        sha256    = $installedSha
        commitSha = ""
        source    = "local"
        updatedAt = ""
    }
    if (Test-Path $ScriptMetaFile) {
        try {
            $saved = Get-Content -Path $ScriptMetaFile -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            if ($saved.commitSha) { $meta.commitSha = "$($saved.commitSha)" }
            if ($saved.source)    { $meta.source    = "$($saved.source)" }
            if ($saved.updatedAt) { $meta.updatedAt = "$($saved.updatedAt)" }
            if ($saved.sha256 -and $installedSha -and ($saved.sha256 -ne $installedSha)) {
                # Local file was edited or replaced outside Update-ManagerScript
                $meta.commitSha = ""
                $meta.source    = "local-modified"
            }
        } catch {}
    }
    return [pscustomobject]$meta
}

function Save-ScriptMetadata {
    param(
        [string]$Version,
        [string]$Sha256,
        [string]$CommitSha = "",
        [string]$Source = "local"
    )
    try {
        New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
        $payload = [ordered]@{
            version   = $Version
            sha256    = $Sha256
            commitSha = $CommitSha
            source    = $Source
            updatedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        } | ConvertTo-Json -Depth 2
        [System.IO.File]::WriteAllText($ScriptMetaFile, $payload, (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        Write-Warn "Could not write script metadata: $_"
    }
}

function Ensure-CliWrapperAndPath {
    $binDir = Join-Path $InstallDir "bin"
    New-Item -ItemType Directory -Path $binDir -Force | Out-Null

    $legacyShim = Join-Path $InstallDir "singbox.cmd"
    if (Test-Path $legacyShim) { Remove-Item $legacyShim -Force -ErrorAction SilentlyContinue }

    # Smart wrapper: no args -> local manager script (with remote fallback); with args -> native sing-box.exe
    $cmdShim = Join-Path $binDir "sing-box.cmd"
    $shimContent = @"
@echo off
if "%~1"=="" (
    if exist "%~dp0..\install.ps1" (
        powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0..\install.ps1"
    ) else (
        powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "(irm '$ScriptUrl').TrimStart([char]0xFEFF) | iex"
    )
) else (
    "%~dp0..\sing-box.exe" %*
)
"@
    Set-Content -Path $cmdShim -Value $shimContent -Encoding ASCII

    $machinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
    $pathEntries = @()
    if ($machinePath) {
        $pathEntries = $machinePath -split ";" | Where-Object {
            $_ -and ($_.Trim() -ne "") -and ($_.TrimEnd("\") -ine $InstallDir.TrimEnd("\")) -and ($_.TrimEnd("\") -ine $binDir.TrimEnd("\"))
        }
    }
    $newPath = ($pathEntries + $binDir) -join ";"
    if ($machinePath -ne $newPath) {
        [Environment]::SetEnvironmentVariable("Path", $newPath, "Machine")
    }
    if ($env:Path -notlike "*$binDir*") {
        $env:Path = "$env:Path;$binDir"
    }
}

function Resolve-GitHubScriptSpec([string]$Url) {
    $clean = $Url.Trim()
    if ($clean -match '^https://raw\.githubusercontent\.com/([^/]+)/([^/]+)/([^/]+)/(.+)$') {
        return [pscustomobject]@{
            IsGitHub = $true
            Owner    = $Matches[1]
            Repo     = $Matches[2]
            Ref      = $Matches[3]
            Path     = $Matches[4]
        }
    }
    if ($clean -match '^https://github\.com/([^/]+)/([^/]+)/(?:blob|raw)/([^/]+)/(.+)$') {
        return [pscustomobject]@{
            IsGitHub = $true
            Owner    = $Matches[1]
            Repo     = $Matches[2]
            Ref      = $Matches[3]
            Path     = $Matches[4]
        }
    }
    return [pscustomobject]@{ IsGitHub = $false }
}

function Install-StagedManagerScript {
    param(
        [Parameter(Mandatory = $true)][string]$StagedPath,
        [string]$CommitSha = "",
        [string]$SourceLabel = "local",
        [switch]$QuietIfUnchanged
    )

    if (-not (Test-Path $StagedPath)) {
        throw "Staged script file missing at $StagedPath."
    }
    $fileSize = (Get-Item $StagedPath).Length
    if ($fileSize -lt 2048) {
        throw "Downloaded script is unexpectedly small ($fileSize bytes); aborting update."
    }

    # Normalize BOM + CRLF before syntax check and hashing
    $rawText = (Get-Content -Path $StagedPath -Raw -Encoding UTF8).TrimStart([char]0xFEFF)
    if ($rawText -match "(?i)^\s*(<!DOCTYPE|<html|\{)") {
        throw "Remote source returned non-PowerShell content (HTML/JSON) instead of install.ps1."
    }
    $normalizedText = ($rawText -replace "`r?`n", "`r`n")
    [System.IO.File]::WriteAllText($StagedPath, $normalizedText, (New-Object System.Text.UTF8Encoding($false)))

    # Validate full AST syntax before touching installed script
    Test-PowerShellSyntax $StagedPath

    $newHash = (Get-FileHash -Path $StagedPath -Algorithm SHA256).Hash
    $oldHash = if (Test-Path $LocalScript) { (Get-FileHash -Path $LocalScript -Algorithm SHA256).Hash } else { "" }
    $newVer  = Get-ScriptVersionFromFile $StagedPath
    $oldVer  = if (Test-Path $LocalScript) { Get-ScriptVersionFromFile $LocalScript } else { $null }

    if ($newHash -eq $oldHash) {
        Remove-Item -Path $StagedPath -Force -ErrorAction SilentlyContinue
        if (-not $QuietIfUnchanged) {
            $shaNote = if ($CommitSha) { ", commit $($CommitSha.Substring(0, [Math]::Min(7, $CommitSha.Length)))" } else { "" }
            Write-Info "Manager script is already up to date (v$newVer$shaNote)."
        }
        return $false
    }

    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    if (Test-Path $LocalScript) {
        Copy-Item -Path $LocalScript -Destination $BackupScript -Force
        Protect-SensitiveFile $BackupScript
    }

    Move-Item -Path $StagedPath -Destination $LocalScript -Force
    Save-ScriptMetadata -Version $newVer -Sha256 $newHash -CommitSha $CommitSha -Source $SourceLabel
    Ensure-CliWrapperAndPath

    $verTransition = if ($oldVer -and ($oldVer -ne $newVer)) { "v$oldVer -> v$newVer" } else { "v$newVer" }
    $commitNote    = if ($CommitSha) { " [commit $($CommitSha.Substring(0, [Math]::Min(7, $CommitSha.Length)))]" } else { "" }
    Write-Ok "Updated manager script ($verTransition$commitNote) via $SourceLabel."
    return $true
}

function Sync-LocalScriptToInstallDir {
    try {
        Ensure-CliWrapperAndPath
    } catch {
        Write-Warn "Could not configure 'sing-box' CLI wrapper in PATH: $_"
    }

    if (-not $PSCommandPath -or -not (Test-Path $PSCommandPath)) { return $false }
    try {
        $resolvedSrc = (Resolve-Path $PSCommandPath).Path
        $resolvedDst = if (Test-Path $LocalScript) { (Resolve-Path $LocalScript).Path } else { $LocalScript }
        if ($resolvedSrc.Equals($resolvedDst, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $false
        }

        New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
        $staged = Join-Path $TempDir "install.local.staged.ps1"
        Copy-Item -Path $resolvedSrc -Destination $staged -Force
        return (Install-StagedManagerScript -StagedPath $staged -SourceLabel "local-file ($resolvedSrc)" -QuietIfUnchanged)
    } catch {
        Write-Warn "Could not sync local script to ${LocalScript}: $_"
        return $false
    }
}

function Update-ManagerScript {
    $cleanUrl = $ScriptUrl.Trim()
    if (-not (Test-ValidHttpsUri $cleanUrl)) {
        throw "Invalid -ScriptUrl '$cleanUrl'. Set -ScriptUrl to a valid https:// URL."
    }

    New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
    $staged = Join-Path $TempDir "install.remote.staged.ps1"
    $spec = Resolve-GitHubScriptSpec $cleanUrl
    $errors = @()

    if ($spec.IsGitHub) {
        $commitSha = ""
        $targetRef = $spec.Ref

        # Step 1: Resolve exact HEAD commit SHA via GitHub REST API (zero CDN staleness, no query strings needed)
        try {
            $commitApi = "https://api.github.com/repos/$($spec.Owner)/$($spec.Repo)/commits/$($spec.Ref)"
            $commitObj = Invoke-SafeRestMethod -Uri $commitApi -TimeoutSec 12
            if ($commitObj -and $commitObj.sha -and ($commitObj.sha -match '^[0-9a-fA-F]{40}$')) {
                $commitSha = $commitObj.sha.ToLowerInvariant()
                $targetRef = $commitSha
            }
        } catch {
            $errors += "GitHub commits API: $_"
        }

        # Step 2: Try commit-pinned raw.githubusercontent.com (immutable URL, zero query params)
        $rawPinnedUrl = "https://raw.githubusercontent.com/$($spec.Owner)/$($spec.Repo)/$targetRef/$($spec.Path)"
        try {
            $null = Invoke-SafeWebRequest -Uri $rawPinnedUrl -OutFile $staged -TimeoutSec 15
            return (Install-StagedManagerScript -StagedPath $staged -CommitSha $commitSha -SourceLabel "raw.githubusercontent.com")
        } catch {
            $errors += "raw.githubusercontent.com: $_"
            if (Test-Path $staged) { Remove-Item $staged -Force -ErrorAction SilentlyContinue }
        }

        # Step 3: Fallback to github.com/raw/<ref>/<path>
        $ghWebRawUrl = "https://github.com/$($spec.Owner)/$($spec.Repo)/raw/$targetRef/$($spec.Path)"
        try {
            $null = Invoke-SafeWebRequest -Uri $ghWebRawUrl -OutFile $staged -TimeoutSec 15
            return (Install-StagedManagerScript -StagedPath $staged -CommitSha $commitSha -SourceLabel "github.com/raw")
        } catch {
            $errors += "github.com/raw: $_"
            if (Test-Path $staged) { Remove-Item $staged -Force -ErrorAction SilentlyContinue }
        }

        # Step 4: Fallback to GitHub Contents API Base64 payload (works even when only api.github.com is reachable)
        try {
            $contentsApi = "https://api.github.com/repos/$($spec.Owner)/$($spec.Repo)/contents/$($spec.Path)"
            $contentObj = Invoke-SafeRestMethod -Uri $contentsApi -TimeoutSec 15
            if ($contentObj -and $contentObj.content -and ($contentObj.encoding -eq "base64")) {
                $b64Clean = ($contentObj.content -replace '\s+', '')
                $bytes = [Convert]::FromBase64String($b64Clean)
                [System.IO.File]::WriteAllBytes($staged, $bytes)
                return (Install-StagedManagerScript -StagedPath $staged -CommitSha $commitSha -SourceLabel "api.github.com/contents")
            }
            throw "Unexpected payload from GitHub Contents API."
        } catch {
            $errors += "api.github.com/contents: $_"
            if (Test-Path $staged) { Remove-Item $staged -Force -ErrorAction SilentlyContinue }
        }

        throw "All GitHub script update sources failed:`n  - $($errors -join "`n  - ")"
    } else {
        # Custom non-GitHub HTTPS -ScriptUrl
        $noCacheHeaders = @{
            "User-Agent"    = "sing-box-installer"
            "Cache-Control" = "no-cache"
        }
        $null = Invoke-SafeWebRequest -Uri $cleanUrl -OutFile $staged -Headers $noCacheHeaders -TimeoutSec 15
        return (Install-StagedManagerScript -StagedPath $staged -SourceLabel $cleanUrl)
    }
}

function Restart-ManagerScript {
    if (-not (Test-Path $LocalScript)) { return }
    Write-Info "Reloading updated manager script ($LocalScript)..."
    Start-Sleep -Milliseconds 600

    $defaultInstallDir  = "$env:ProgramFiles\sing-box"
    $defaultServiceName = "sing-box"
    $defaultScriptUrl   = "https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1"

    $reloadArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$LocalScript`"")
    if ($PreRelease)                            { $reloadArgs += "-PreRelease" }
    if ($InstallDir -ne $defaultInstallDir)     { $reloadArgs += @("-InstallDir", "`"$InstallDir`"") }
    if ($ServiceName -ne $defaultServiceName)   { $reloadArgs += @("-ServiceName", "`"$ServiceName`"") }
    if ($ScriptUrl -ne $defaultScriptUrl)       { $reloadArgs += @("-ScriptUrl", "`"$ScriptUrl`"") }

    & powershell.exe @reloadArgs
}

function Get-SingBoxRelease([string]$Channel, [string]$Arch) {
    if ($Channel -eq "prerelease") {
        $releases = Invoke-SafeRestMethod -Uri "https://api.github.com/repos/SagerNet/sing-box/releases?per_page=20"
        $target = $releases | Where-Object {
            (-not $_.draft) -and ($_.assets | Where-Object { $_.name -match "windows-$Arch\.zip$" })
        } | Select-Object -First 1
        if (-not $target) { throw "No non-draft releases with windows-$Arch assets found in SagerNet/sing-box." }
        return $target
    } else {
        return Invoke-SafeRestMethod -Uri "https://api.github.com/repos/SagerNet/sing-box/releases/latest"
    }
}

function Verify-ReleaseSha256 {
    param(
        [object]$Release,
        [string]$AssetName,
        [string]$LocalZipPath
    )
    $shaAsset = $Release.assets | Where-Object { $_.name -match "\.sha256sum$" } | Select-Object -First 1
    if (-not $shaAsset) {
        Write-Warn "Release $($Release.tag_name) has no .sha256sum file; skipping hash check."
        return
    }
    $shaFile = Join-Path $TempDir $shaAsset.name
    $null = Invoke-SafeWebRequest -Uri $shaAsset.browser_download_url -OutFile $shaFile -TimeoutSec 20
    $escapedName = [regex]::Escape($AssetName)
    $matchLine = Get-Content $shaFile | Where-Object { $_ -match "\b$escapedName\s*$" } | Select-Object -First 1
    if (-not $matchLine) {
        throw "Could not find SHA256 entry for $AssetName in $($shaAsset.name)."
    }
    $expectedHash = ($matchLine.Trim() -split "\s+")[0].ToUpperInvariant()
    $actualHash = (Get-FileHash -Path $LocalZipPath -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($actualHash -ne $expectedHash) {
        throw "SHA256 mismatch for $AssetName! Expected $expectedHash, got $actualHash."
    }
    Write-Ok "Verified SHA256 checksum for $AssetName."
}

function Install-SingBoxBinary {
    param(
        [switch]$SkipIfLatest,
        [string]$Channel = (Get-ReleaseChannel)
    )

    $arch = Get-CpuArch
    $label = if ($Channel -eq "prerelease") { "pre-release/latest" } else { "stable" }
    Write-Info "Checking latest sing-box $label release metadata ($arch)..."

    $release = Get-SingBoxRelease -Channel $Channel -Arch $arch
    $latestVer = $release.tag_name.TrimStart("v")
    $currentVer = Get-InstalledSingBoxVersion

    if ($SkipIfLatest -and $currentVer -and ($currentVer -eq $latestVer)) {
        Write-Ok "sing-box is already at the latest $label version (v$currentVer)."
        return $false
    }

    $asset = $release.assets | Where-Object { $_.name -match "windows-$arch\.zip$" } | Select-Object -First 1
    if (-not $asset) { throw "Could not find windows-$arch asset in release $($release.tag_name)." }

    New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
    $zipFile = Join-Path $TempDir $asset.name
    $tagType = if ($release.prerelease) { "pre-release" } else { "stable" }
    Write-Info "Downloading $($asset.name) ($($release.tag_name) - $tagType)..."
    $null = Invoke-SafeWebRequest -Uri $asset.browser_download_url -OutFile $zipFile -TimeoutSec 60

    Verify-ReleaseSha256 -Release $release -AssetName $asset.name -LocalZipPath $zipFile

    $extractDir = Join-Path $TempDir "extracted"
    Expand-Archive -Path $zipFile -DestinationPath $extractDir -Force
    $extractedExe = Get-ChildItem -Path $extractDir -Filter "sing-box.exe" -Recurse | Select-Object -First 1
    if (-not $extractedExe) { throw "sing-box.exe not found inside archive." }

    # Stop running core before swapping binary & preserve previous binary for rollback
    Stop-RunnerCleanly
    if (Test-Path $ExePath) {
        Copy-Item -Path $ExePath -Destination $BackupExe -Force
        Write-Info "Backed up previous core binary to $BackupExe"
    }

    Copy-Item -Path $extractedExe.FullName -Destination $ExePath -Force
    Set-ReleaseChannel $Channel
    Write-Ok "Installed sing-box $($release.tag_name) ($tagType) to $ExePath"
    return $true
}

function Test-SingBoxConfigFile([string]$PathToCheck) {
    if (-not (Test-Path $PathToCheck)) {
        throw "Config file not found at $PathToCheck."
    }
    Write-Info "Validating $PathToCheck..."
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $output = & $ExePath check -c $PathToCheck -D $InstallDir 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    if ($exitCode -ne 0) {
        throw "Configuration validation failed:`n$($output -join "`n")"
    }

    # Security posture checks on parsed JSON
    try {
        $cfgObj = Get-Content $PathToCheck -Raw | ConvertFrom-Json -ErrorAction Stop
        if ($cfgObj.experimental -and $cfgObj.experimental.clash_api) {
            $ctrl = "$($cfgObj.experimental.clash_api.external_controller)"
            $secret = "$($cfgObj.experimental.clash_api.secret)"
            if (($ctrl -match "^(0\.0\.0\.0|\[::\]|::):") -and [string]::IsNullOrWhiteSpace($secret)) {
                Write-Warn "Security notice: clash_api.external_controller ($ctrl) is bound to all interfaces without a secret."
            }
        }
        if ($cfgObj.inbounds) {
            foreach ($inb in $cfgObj.inbounds) {
                if ($inb.type -in @("mixed", "socks", "http") -and ($inb.listen -match "^(0\.0\.0\.0|\[::\]|::)$")) {
                    Write-Warn "Security notice: Inbound '$($inb.tag)' ($($inb.type)) listens on all interfaces ($($inb.listen))."
                }
            }
        }
    } catch {}

    Write-Ok "Configuration syntax and schema check passed."
}

function Stage-And-InstallConfig([string]$SourceInput) {
    if ([string]::IsNullOrWhiteSpace($SourceInput)) { return }

    New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
    $stagedConfig = Join-Path $TempDir "config.staged.json"
    $isRemote = $false
    $trimmedInput = $SourceInput.Trim()

    if ($trimmedInput -match "(?i)^http://") {
        throw "Security error: Plaintext HTTP URLs are blocked. Use HTTPS or a local file path."
    } elseif (Test-ValidHttpsUri $trimmedInput) {
        Write-Info "Downloading config.json over HTTPS..."
        $null = Invoke-SafeWebRequest -Uri $trimmedInput -OutFile $stagedConfig -Headers @{ "User-Agent" = "sing-box" } -TimeoutSec 20
        $firstSnippet = (Get-Content -Path $stagedConfig -TotalCount 5 -ErrorAction SilentlyContinue) -join "`n"
        if ($firstSnippet -match "(?i)^\s*(<!DOCTYPE|<html)") {
            throw "Remote URL returned an HTML webpage instead of a JSON config file."
        }
        $isRemote = $true
    } elseif (Test-Path $trimmedInput) {
        Copy-Item -Path $trimmedInput -Destination $stagedConfig -Force
    } else {
        throw "Config source not found (expected existing file path or valid https:// URL): $trimmedInput"
    }

    # Validate before overwriting any existing working config.json
    Test-SingBoxConfigFile $stagedConfig

    if (Test-Path $TargetConfig) {
        Copy-Item -Path $TargetConfig -Destination $BackupConfig -Force
        Protect-SensitiveFile $BackupConfig
        Write-Info "Backed up previous config to $BackupConfig"
    }
    Move-Item -Path $stagedConfig -Destination $TargetConfig -Force
    Protect-SensitiveFile $TargetConfig

    if ($isRemote) {
        Set-SavedConfigSourceUrl $trimmedInput
    } elseif ($trimmedInput -ne $TargetConfig) {
        Set-SavedConfigSourceUrl ""
    }

    Write-Ok "Installed validated config.json to $TargetConfig (ACLs restricted to SYSTEM/Admins)."
}

function Remove-LegacyNssmIfPresent {
    $legacySvc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($legacySvc) {
        Write-Info "Migrating away from legacy Windows Service '$ServiceName'..."
        if (Test-Path $LegacyNssmExe) {
            & $LegacyNssmExe stop $ServiceName 2>$null | Out-Null
            & $LegacyNssmExe remove $ServiceName confirm 2>$null | Out-Null
        }
        sc.exe stop $ServiceName 2>$null | Out-Null
        sc.exe delete $ServiceName 2>$null | Out-Null
    }
    Get-CimInstance Win32_Process -Filter "Name = 'nssm.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($InstallDir, [System.StringComparison]::OrdinalIgnoreCase) } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    if (Test-Path $LegacyNssmExe) {
        Remove-Item -Path $LegacyNssmExe -Force -ErrorAction SilentlyContinue
    }
}

function Register-SingBoxTask {
    Remove-LegacyNssmIfPresent

    if (Get-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue) {
        Stop-RunnerCleanly
        Unregister-ScheduledTask -TaskName $ServiceName -Confirm:$false
    }

    Write-Info "Registering native Windows Scheduled Task '$ServiceName' (SYSTEM @ Boot)..."

    # cmd.exe /c forwards sing-box.exe exit codes for crash recovery while capturing stdout/stderr to sing-box.log
    $cmdArgs = "/c `"`"$ExePath`" run -c `"$TargetConfig`" -D `"$InstallDir`" >> `"$LogFile`" 2>&1`""
    $taskAction  = New-ScheduledTaskAction -Execute "cmd.exe" -Argument $cmdArgs -WorkingDirectory $InstallDir
    $taskTrigger = New-ScheduledTaskTrigger -AtStartup
    $principal   = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    $settings    = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable `
        -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -RestartCount 999 `
        -RestartInterval (New-TimeSpan -Minutes 1) `
        -MultipleInstances IgnoreNew

    Register-ScheduledTask -TaskName $ServiceName -Action $taskAction -Trigger $taskTrigger -Principal $principal -Settings $settings | Out-Null

    # Scope firewall rule to Private & Domain profiles (exclude Public Wi-Fi)
    $existingRule = Get-NetFirewallRule -DisplayName "sing-box Core" -ErrorAction SilentlyContinue
    if ($existingRule) {
        Set-NetFirewallRule -DisplayName "sing-box Core" -Program $ExePath -Profile Private,Domain -Action Allow | Out-Null
    } else {
        New-NetFirewallRule -DisplayName "sing-box Core" -Direction Inbound -Program $ExePath -Action Allow -Profile Private,Domain | Out-Null
    }
    Write-Ok "Scheduled Task '$ServiceName' registered."
}

function Rotate-LogIfNeeded {
    if (Test-Path $LogFile) {
        $size = (Get-Item $LogFile).Length
        if ($size -gt 10485760) {
            $oldLog = "$LogFile.old"
            Move-Item -Path $LogFile -Destination $oldLog -Force -ErrorAction SilentlyContinue
        }
    }
}

function Stop-RunnerCleanly {
    $task = Get-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue
    if ($task -and $task.State -eq "Running") {
        Stop-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue
    }

    # Wait briefly for graceful TUN interface release
    $deadline = (Get-Date).AddSeconds(3)
    while ((Get-Date) -lt $deadline) {
        $running = Get-CimInstance Win32_Process -Filter "Name = 'sing-box.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.ExecutablePath -and $_.ExecutablePath.Equals($ExePath, [System.StringComparison]::OrdinalIgnoreCase) }
        if (-not $running) { break }
        Start-Sleep -Milliseconds 250
    }

    # Force-terminate any lingering sing-box.exe or wrapper cmd.exe from InstallDir
    Get-CimInstance Win32_Process -Filter "Name = 'sing-box.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ExecutablePath -and $_.ExecutablePath.Equals($ExePath, [System.StringComparison]::OrdinalIgnoreCase) } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

    Get-CimInstance Win32_Process -Filter "Name = 'cmd.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and ($_.CommandLine -like "*$ExePath*") } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

    Start-Sleep -Milliseconds 300
}

function Start-And-VerifyRunner {
    $task = Get-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue
    if (-not $task) {
        throw "Scheduled Task '$ServiceName' is not registered. Run Install first."
    }

    Rotate-LogIfNeeded
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null

    if ($task.State -eq "Disabled") {
        Enable-ScheduledTask -TaskName $ServiceName | Out-Null
    }
    Start-ScheduledTask -TaskName $ServiceName

    # Poll up to 2.5s to accommodate Wintun/rule-set startup while catching immediate crashes
    $state = "Stopped"
    for ($i = 0; $i -lt 5; $i++) {
        Start-Sleep -Milliseconds 500
        $state = Get-RunnerState
    }

    if ($state -ne "Running") {
        Write-Host "[ERROR] Task '$ServiceName' failed to stay running (Current state: $state)." -ForegroundColor Red
        if (Test-Path $LogFile) {
            Write-Host "--- Recent Log Output ---" -ForegroundColor Yellow
            Get-Content $LogFile -Tail 15
        }
        throw "Runner startup check failed."
    }
    Write-Ok "Background task '$ServiceName' is verified Running. Open a new terminal and type 'sing-box' anytime to manage."
}

function Test-ProxyConnectivity {
    $state = Get-RunnerState
    if ($state -ne "Running") {
        Write-Warn "Task '$ServiceName' is currently '$state' (checking outbound connectivity anyway)..."
    }
    Write-Info "Testing outbound connectivity & exit IP..."

    $localProxy = $null
    try {
        if (Test-Path $TargetConfig) {
            $cfgObj = Get-Content $TargetConfig -Raw | ConvertFrom-Json -ErrorAction Stop
            $inb = $cfgObj.inbounds | Where-Object { $_.type -in @("mixed", "http") -and $_.listen_port } | Select-Object -First 1
            if ($inb) {
                $listenHost = if ($inb.listen -and $inb.listen -notin @("0.0.0.0", "::", "[::]")) { $inb.listen } else { "127.0.0.1" }
                if (($listenHost -match ":") -and (-not $listenHost.StartsWith("["))) { $listenHost = "[$listenHost]" }
                $localProxy = "http://${listenHost}:$($inb.listen_port)"
            }
        }
    } catch {}

    $targets = @()
    if ($localProxy) {
        $targets += @{ Label = "Proxy Inbound ($localProxy)"; Proxy = $localProxy }
    }
    $targets += @{ Label = "System / TUN Route"; Proxy = $null }

    foreach ($t in $targets) {
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $reqParams = @{
                Uri             = "https://1.1.1.1/cdn-cgi/trace"
                TimeoutSec      = 8
                UseBasicParsing = $true
            }
            if ($t.Proxy) { $reqParams["Proxy"] = $t.Proxy }
            $resp = Invoke-WebRequest @reqParams
            $sw.Stop()

            $traceMap = @{}
            foreach ($line in ($resp.Content -split "`n")) {
                if ($line -match "^([^=]+)=(.+)$") {
                    $traceMap[$Matches[1].Trim()] = $Matches[2].Trim()
                }
            }
            $ip   = if ($traceMap["ip"])   { $traceMap["ip"] }   else { "unknown" }
            $loc  = if ($traceMap["loc"])  { $traceMap["loc"] }  else { "unknown" }
            $colo = if ($traceMap["colo"]) { $traceMap["colo"] } else { "unknown" }
            $ms   = [math]::Round($sw.Elapsed.TotalMilliseconds)

            Write-Ok "$($t.Label) -> Exit IP: $ip | Country: $loc | Edge: $colo | Latency: ${ms}ms"
        } catch {
            Write-Warn "$($t.Label) -> Check failed: $_"
        }
    }
}

function Invoke-ConfigRefresh {
    $savedUrl = Get-SavedConfigSourceUrl
    if (-not $savedUrl) {
        throw "No remote HTTPS config URL saved. Install or configure from an HTTPS URL first."
    }
    Write-Info "Refreshing config.json from saved HTTPS URL..."
    Stage-And-InstallConfig $savedUrl
    Stop-RunnerCleanly
    Start-And-VerifyRunner
}

function Invoke-RollbackInteractive([string]$TargetMode = "") {
    $hasCfgBak = Test-Path $BackupConfig
    $hasExeBak = Test-Path $BackupExe
    $hasScrBak = Test-Path $BackupScript

    if (-not $hasCfgBak -and -not $hasExeBak -and -not $hasScrBak) {
        throw "No backup files found ($BackupConfig, $BackupExe, or $BackupScript)."
    }

    if ($TargetMode -eq "auto") {
        if ($hasCfgBak -and $hasExeBak) { $TargetMode = "both" }
        elseif ($hasCfgBak)            { $TargetMode = "config" }
        elseif ($hasExeBak)            { $TargetMode = "core" }
        else                           { $TargetMode = "script" }
    }

    if (-not $TargetMode) {
        $curVer    = Get-InstalledSingBoxVersion
        $bakVer    = if ($hasExeBak) { Get-SingBoxBinaryVersion $BackupExe } else { $null }
        $curScrVer = if (Test-Path $LocalScript) { Get-ScriptVersionFromFile $LocalScript } else { $ScriptVersion }
        $bakScrVer = if ($hasScrBak) { Get-ScriptVersionFromFile $BackupScript } else { $null }
        Write-Host ""
        Write-Host "Available Backups for Rollback:" -ForegroundColor Cyan
        if ($hasCfgBak) {
            $cfgTime = (Get-Item $BackupConfig).LastWriteTime.ToString("yyyy-MM-dd HH:mm:ss")
            Write-Host "  [1] Restore previous config.json (saved $cfgTime)"
        }
        if ($hasExeBak) {
            $bakLabel = if ($bakVer) { "v$bakVer" } else { "unknown" }
            $curLabel = if ($curVer) { "v$curVer" } else { "unknown" }
            Write-Host "  [2] Restore previous sing-box.exe ($bakLabel, current: $curLabel)"
        }
        if ($hasScrBak) {
            $bakScrLabel = if ($bakScrVer) { "v$bakScrVer" } else { "unknown" }
            Write-Host "  [3] Restore previous install.ps1 ($bakScrLabel, current: v$curScrVer)"
        }
        if ($hasCfgBak -and $hasExeBak) {
            Write-Host "  [4] Restore BOTH config.json and sing-box.exe"
        }
        Write-Host "  [0] Cancel"
        $sel = Read-Host "Choose rollback target"
        switch ($sel) {
            "1" { $TargetMode = "config" }
            "2" { $TargetMode = "core" }
            "3" { $TargetMode = "script" }
            "4" { $TargetMode = "both" }
            default { Write-Info "Rollback cancelled."; return }
        }
    }

    if ($TargetMode -eq "script") {
        if (-not $hasScrBak) { throw "No manager script backup found at $BackupScript." }
        Test-PowerShellSyntax $BackupScript
        $tempScrSwap = Join-Path $TempDir "install.swap.ps1"
        New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
        if (Test-Path $LocalScript) { Copy-Item $LocalScript $tempScrSwap -Force }
        Copy-Item -Path $BackupScript -Destination $LocalScript -Force
        if (Test-Path $tempScrSwap) { Move-Item $tempScrSwap $BackupScript -Force }
        Protect-SensitiveFile $BackupScript
        $restoredScrVer = Get-ScriptVersionFromFile $LocalScript
        $restoredHash   = (Get-FileHash -Path $LocalScript -Algorithm SHA256).Hash
        Save-ScriptMetadata -Version $restoredScrVer -Sha256 $restoredHash -Source "rollback"
        Write-Ok "Swapped install.ps1 with backup (now v$restoredScrVer)."
        return "script-reloaded"
    }

    if ($TargetMode -in @("config", "both")) {
        if (-not $hasCfgBak) { throw "No config backup found at $BackupConfig." }
        Test-SingBoxConfigFile $BackupConfig
        $tempSwap = Join-Path $TempDir "config.swap.json"
        New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
        if (Test-Path $TargetConfig) { Copy-Item $TargetConfig $tempSwap -Force }
        Copy-Item -Path $BackupConfig -Destination $TargetConfig -Force
        if (Test-Path $tempSwap) { Move-Item $tempSwap $BackupConfig -Force }
        Protect-SensitiveFile $TargetConfig
        Protect-SensitiveFile $BackupConfig
        Write-Ok "Swapped config.json with config.json.bak."
    }

    if ($TargetMode -in @("core", "both")) {
        if (-not $hasExeBak) { throw "No core binary backup found at $BackupExe." }
        Stop-RunnerCleanly
        $tempExeSwap = Join-Path $TempDir "sing-box.swap.exe"
        New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
        if (Test-Path $ExePath) { Copy-Item $ExePath $tempExeSwap -Force }
        Copy-Item -Path $BackupExe -Destination $ExePath -Force
        if (Test-Path $tempExeSwap) { Move-Item $tempExeSwap $BackupExe -Force }
        $restoredVer = Get-InstalledSingBoxVersion
        Write-Ok "Swapped sing-box.exe with backup (now v$restoredVer)."
    }

    if (Test-Path $TargetConfig) {
        Test-SingBoxConfigFile $TargetConfig
        Stop-RunnerCleanly
        Start-And-VerifyRunner
    }
    return ""
}

function Show-LogView([string]$Mode = "") {
    if (-not (Test-Path $LogFile)) {
        Write-Warn "No log file found at $LogFile"
        return
    }
    if (-not $Mode) {
        $Mode = Read-Host "Press Enter for last 30 lines, 'errors' for ERROR/FATAL only, or 'live' to stream"
    }
    switch ($Mode.Trim().ToLower()) {
        "live" {
            Write-Info "Streaming $LogFile (Press Ctrl+C to exit)..."
            Get-Content $LogFile -Tail 30 -Wait
        }
        "errors" {
            Write-Info "Showing recent ERROR / FATAL entries from $LogFile..."
            $matches = Select-String -Path $LogFile -Pattern "\b(ERROR|FATAL)\b" | Select-Object -Last 30
            if (-not $matches) {
                Write-Ok "No ERROR or FATAL entries found in $LogFile."
            } else {
                foreach ($m in $matches) {
                    Write-Host $m.Line -ForegroundColor Red
                }
            }
        }
        default {
            Get-Content $LogFile -Tail 30
        }
    }
}

function Resolve-ChannelInteractive {
    if ($PreRelease) { return "prerelease" }
    $current = Get-ReleaseChannel
    Write-Host ""
    Write-Host "Select sing-box release channel:" -ForegroundColor Cyan
    Write-Host "  [1] Stable Release (Recommended)"
    Write-Host "  [2] Pre-Release / Alpha / Beta (Latest bleeding-edge)"
    $defaultNum = if ($current -eq "prerelease") { "2" } else { "1" }
    $sel = Read-Host "Choose channel [Press Enter for: $defaultNum]"
    if ([string]::IsNullOrWhiteSpace($sel)) { $sel = $defaultNum }
    if ($sel -eq "2") { return "prerelease" }
    return "stable"
}

function Resolve-ConfigInteractive([string]$ProvidedPath) {
    if ($ProvidedPath) { return $ProvidedPath }

    $savedUrl = Get-SavedConfigSourceUrl
    $candidates = @(
        (Join-Path (Get-Location) "config.json"),
        (Join-Path $env:USERPROFILE "Downloads\config.json"),
        $TargetConfig
    )
    $detected = if ($savedUrl) { $savedUrl } else { ($candidates | Where-Object { Test-Path $_ } | Select-Object -First 1) }

    Write-Host ""
    if ($detected) {
        $inputPath = Read-Host "Enter path or HTTPS URL to config.json [Press Enter for: $detected]"
        if ([string]::IsNullOrWhiteSpace($inputPath)) { return $detected }
        return $inputPath.Trim('"')
    } else {
        $inputPath = Read-Host "Enter path or HTTPS URL to config.json (leave blank to install binaries only)"
        return $inputPath.Trim('"')
    }
}

function Toggle-AutoUpdateTask {
    $existingTask = Get-ScheduledTask -TaskName $UpdateTaskName -ErrorAction SilentlyContinue
    if ($existingTask) {
        Unregister-ScheduledTask -TaskName $UpdateTaskName -Confirm:$false
        Write-Ok "Disabled weekly auto-update scheduled task."
    } else {
        if (-not (Test-Path $LocalScript)) {
            throw "Local script not found at $LocalScript. Run Install first."
        }
        $taskAction  = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$LocalScript`" -Action update"
        $taskTrigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At 4:00AM
        $principal   = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
        $settings    = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
        Register-ScheduledTask -TaskName $UpdateTaskName -Action $taskAction -Trigger $taskTrigger -Principal $principal -Settings $settings | Out-Null
        Write-Ok "Enabled weekly auto-update task (Sundays at 4:00 AM, follows active release channel)."
    }
}

function Toggle-AutoRestartTask {
    $existingTask = Get-ScheduledTask -TaskName $RestartTaskName -ErrorAction SilentlyContinue
    if ($existingTask) {
        Unregister-ScheduledTask -TaskName $RestartTaskName -Confirm:$false
        Write-Ok "Disabled 6-hour automatic core restart task."
    } else {
        if (-not (Test-Path $LocalScript)) {
            throw "Local script not found at $LocalScript. Run Install first."
        }
        $taskAction  = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$LocalScript`" -Action restart"
        $taskTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddHours(6) -RepetitionInterval (New-TimeSpan -Hours 6)
        $principal   = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
        $settings    = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName $RestartTaskName -Action $taskAction -Trigger $taskTrigger -Principal $principal -Settings $settings | Out-Null
        Write-Ok "Enabled automatic core restart every 6 hours (next restart at $((Get-Date).AddHours(6).ToString('HH:mm')))."
    }
}

function Switch-ChannelAndUpdate {
    if (-not (Test-Path $ExePath)) { throw "sing-box is not installed in $InstallDir. Run Install first." }
    $current = Get-ReleaseChannel
    $next = if ($current -eq "prerelease") { "stable" } else { "prerelease" }
    Write-Info "Switching release channel from '$current' to '$next'..."
    Set-ReleaseChannel $next
    $updated = Install-SingBoxBinary -SkipIfLatest -Channel $next
    if ($updated) {
        if (Test-Path $TargetConfig) {
            Test-SingBoxConfigFile $TargetConfig
            Start-And-VerifyRunner
        }
    }
}

function Invoke-Action([string]$SelectedAction, [string]$SelectedConfig, [string]$SelectedChannel = (Get-ReleaseChannel)) {
    switch ($SelectedAction) {
        "install" {
            New-Item -ItemType Directory -Path $InstallDir, $LogDir -Force | Out-Null

            Install-SingBoxBinary -Channel $SelectedChannel | Out-Null

            if ($SelectedConfig) {
                Stage-And-InstallConfig $SelectedConfig
            }

            Register-SingBoxTask
            $null = Sync-LocalScriptToInstallDir

            if (Test-Path $TargetConfig) {
                Protect-SensitiveFile $TargetConfig
                Test-SingBoxConfigFile $TargetConfig
                Start-And-VerifyRunner
            } else {
                Write-Warn "No config.json supplied. Place it at $TargetConfig and run Restart."
            }
        }

        "update-script" {
            return (Update-ManagerScript)
        }

        "update-core" {
            if (-not (Test-Path $ExePath)) { throw "sing-box is not installed in $InstallDir." }
            $channel = if ($PreRelease) { "prerelease" } else { Get-ReleaseChannel }
            $updated = Install-SingBoxBinary -SkipIfLatest -Channel $channel
            if ($updated -and (Test-Path $TargetConfig)) {
                Test-SingBoxConfigFile $TargetConfig
                Start-And-VerifyRunner
            }
            return $false
        }

        "update" {
            $scriptRefreshed = $false
            try {
                $scriptRefreshed = Update-ManagerScript
            } catch {
                Write-Warn "Manager script update check failed: $_"
            }

            if (Test-Path $ExePath) {
                $channel = if ($PreRelease) { "prerelease" } else { Get-ReleaseChannel }
                $updated = Install-SingBoxBinary -SkipIfLatest -Channel $channel
                if ($updated -and (Test-Path $TargetConfig)) {
                    Test-SingBoxConfigFile $TargetConfig
                    Start-And-VerifyRunner
                }
            } else {
                Write-Warn "sing-box core is not installed in $InstallDir yet; skipped core update."
            }
            return $scriptRefreshed
        }

        "restart" {
            Test-SingBoxConfigFile $TargetConfig
            Write-Info "Restarting '$ServiceName'..."
            Stop-RunnerCleanly
            Start-And-VerifyRunner
        }

        "start" {
            Test-SingBoxConfigFile $TargetConfig
            Write-Info "Starting '$ServiceName'..."
            Start-And-VerifyRunner
        }

        "stop" {
            Write-Info "Stopping '$ServiceName'..."
            Stop-RunnerCleanly
            Write-Ok "Background task '$ServiceName' stopped."
        }

        "edit" {
            if (-not (Test-Path $TargetConfig)) {
                throw "No config.json found at $TargetConfig. Run Install first."
            }
            Copy-Item -Path $TargetConfig -Destination $BackupConfig -Force
            Protect-SensitiveFile $BackupConfig
            Write-Info "Opening $TargetConfig in Notepad (close Notepad when finished)..."
            Start-Process notepad.exe -ArgumentList "`"$TargetConfig`"" -Wait
            try {
                Test-SingBoxConfigFile $TargetConfig
                Protect-SensitiveFile $TargetConfig
                $ans = Read-Host "Config is valid. Restart '$ServiceName' now? [Y/n]"
                if ($ans -notmatch "^[Nn]$") {
                    Stop-RunnerCleanly
                    Start-And-VerifyRunner
                }
            } catch {
                Write-Host "[ERROR] $_" -ForegroundColor Red
                $restore = Read-Host "Restore previous working backup (config.json.bak)? [Y/n]"
                if ($restore -notmatch "^[Nn]$") {
                    Copy-Item -Path $BackupConfig -Destination $TargetConfig -Force
                    Protect-SensitiveFile $TargetConfig
                    Write-Ok "Restored previous config.json from backup."
                }
            }
        }

        "refresh-config" {
            Invoke-ConfigRefresh
        }

        "rollback" {
            Invoke-RollbackInteractive -TargetMode "auto"
        }

        "check-ip" {
            Test-ProxyConnectivity
        }

        "logs" {
            Show-LogView -Mode "live"
        }

        "errors" {
            Show-LogView -Mode "errors"
        }

        "status" {
            $state = Get-RunnerState
            $updTask = Get-ScheduledTask -TaskName $UpdateTaskName -ErrorAction SilentlyContinue
            $rstTask = Get-ScheduledTask -TaskName $RestartTaskName -ErrorAction SilentlyContinue
            $savedUrl = Get-SavedConfigSourceUrl
            Write-Host ""
            if ($state -eq "Not Installed") {
                Write-Warn "Scheduled Task '$ServiceName' is not installed."
            } else {
                $ver = Get-InstalledSingBoxVersion
                $verLabel = if ($ver) { "v$ver" } else { "unknown" }
                $chan = Get-ReleaseChannel
                $autoUpd = if ($updTask) { "Enabled (Sundays 04:00)" } else { "Disabled" }
                $autoRst = if ($rstTask) { "Enabled (Every 6 hours)" } else { "Disabled" }
                $color = if ($state -eq "Running") { "Green" } else { "Yellow" }
                $sMeta = Get-ScriptMetadata
                $sCommitNote = if ($sMeta.commitSha) { " | commit $($sMeta.commitSha.Substring(0, [Math]::Min(7, $sMeta.commitSha.Length)))" } else { "" }
                Write-Host "  Task         : $ServiceName [$state] (Native Scheduled Task)" -ForegroundColor $color
                Write-Host "  Core         : $verLabel ($chan)"
                Write-Host "  Script       : v$($sMeta.version)$sCommitNote ($($sMeta.source))"
                Write-Host "  Auto-Update  : $autoUpd"
                Write-Host "  Auto-Restart : $autoRst"
                Write-Host "  Config       : $TargetConfig"
                if ($savedUrl) {
                    Write-Host "  Config URL   : $savedUrl"
                }
                Write-Host "  Logs         : $LogFile"
            }
            Write-Host ""
        }

        "uninstall" {
            Write-Info "Stopping and removing '$ServiceName'..."
            Stop-RunnerCleanly
            Remove-LegacyNssmIfPresent

            Unregister-ScheduledTask -TaskName $ServiceName -Confirm:$false -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $UpdateTaskName -Confirm:$false -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $RestartTaskName -Confirm:$false -ErrorAction SilentlyContinue
            Remove-NetFirewallRule -DisplayName "sing-box Core" -ErrorAction SilentlyContinue

            $binDir = Join-Path $InstallDir "bin"
            $machinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
            $cleanedPath = ($machinePath -split ";" | Where-Object {
                $_ -and ($_.TrimEnd("\") -ine $InstallDir.TrimEnd("\")) -and ($_.TrimEnd("\") -ine $binDir.TrimEnd("\"))
            }) -join ";"
            [Environment]::SetEnvironmentVariable("Path", $cleanedPath, "Machine")

            if (Test-Path $InstallDir) {
                Remove-Item -Path $InstallDir -Recurse -Force
            }
            Write-Ok "Uninstalled '$ServiceName' and removed $InstallDir."
        }
    }
}

try {
    if ($Action) {
        $chan = if ($PreRelease) { "prerelease" } else { Get-ReleaseChannel }
        $null = Invoke-Action -SelectedAction $Action -SelectedConfig $ConfigPath -SelectedChannel $chan
    } else {
        # Sync local script & CLI wrapper when launched from a cloned repo / Downloads folder
        $null = Sync-LocalScriptToInstallDir

        while ($true) {
            try {
                Clear-Host
                $statusLabel = Get-RunnerState
                $ver = Get-InstalledSingBoxVersion
                $chan = Get-ReleaseChannel
                $sMeta = Get-ScriptMetadata
                $verSuffix = if ($ver) { " | Core: v$ver ($chan) | Script: v$($sMeta.version)" } else { " | Channel: $chan | Script: v$($sMeta.version)" }
                $updTask = Get-ScheduledTask -TaskName $UpdateTaskName -ErrorAction SilentlyContinue
                $autoLabel = if ($updTask) { "ON" } else { "OFF" }
                $rstTask = Get-ScheduledTask -TaskName $RestartTaskName -ErrorAction SilentlyContinue
                $restartLabel = if ($rstTask) { "ON" } else { "OFF" }
                $hasRemoteUrl = $null -ne (Get-SavedConfigSourceUrl)

                Write-Host "==========================================================" -ForegroundColor Cyan
                Write-Host "   sing-box Windows Manager (Native Scheduled Task)       " -ForegroundColor Cyan
                Write-Host "   Status: $statusLabel$verSuffix" -ForegroundColor White
                Write-Host "==========================================================" -ForegroundColor Cyan
                Write-Host "  [1] Install / Reconfigure Background Task"
                Write-Host "  [2] Update Manager Script & sing-box Core ($chan)"
                Write-Host "  [3] Switch Release Channel [Stable <-> Pre-Release]"
                Write-Host "  [4] Validate Config & Restart Task"
                Write-Host "  [5] Start / Stop Task"
                Write-Host "  [6] Edit config.json (with Auto-Validation)"
                if ($hasRemoteUrl) {
                    Write-Host "  [7] Refresh Config from Saved HTTPS URL"
                } else {
                    Write-Host "  [7] Refresh Config from Saved URL (none)" -ForegroundColor DarkGray
                }
                Write-Host "  [8] Rollback Previous Config / Core / Script Backup"
                Write-Host "  [9] Test Proxy Connectivity & Exit IP"
                Write-Host " [10] Show Status & Details"
                Write-Host " [11] View Logs (Recent / Errors / Live Tail)"
                Write-Host " [12] Toggle Weekly Auto-Update [Currently: $autoLabel]"
                Write-Host " [13] Toggle 6-Hour Auto-Restart [Currently: $restartLabel]"
                Write-Host " [14] Uninstall & Clean Up"
                Write-Host "  [0] Exit"
                Write-Host "==========================================================" -ForegroundColor Cyan

                $choice = Read-Host "Select an option"
                switch ($choice) {
                    "1" {
                        $selectedChan = Resolve-ChannelInteractive
                        $cfg = Resolve-ConfigInteractive -ProvidedPath $ConfigPath
                        $null = Invoke-Action -SelectedAction "install" -SelectedConfig $cfg -SelectedChannel $selectedChan
                    }
                    "2" {
                        Write-Host ""
                        Write-Host "Update Target:" -ForegroundColor Cyan
                        Write-Host "  [1] Both Manager Script & sing-box Core [Default]"
                        Write-Host "  [2] Manager Script Only (from GitHub)"
                        Write-Host "  [3] sing-box Core Only ($chan)"
                        $updSel = Read-Host "Choose target [Press Enter for: 1]"
                        $reloaded = $false
                        switch ($updSel.Trim()) {
                            "2" { $reloaded = Invoke-Action -SelectedAction "update-script" -SelectedConfig "" }
                            "3" { $reloaded = Invoke-Action -SelectedAction "update-core" -SelectedConfig "" }
                            default { $reloaded = Invoke-Action -SelectedAction "update" -SelectedConfig "" }
                        }
                        if ($reloaded) {
                            Restart-ManagerScript
                            return
                        }
                    }
                    "3" { Switch-ChannelAndUpdate }
                    "4" { $null = Invoke-Action -SelectedAction "restart" -SelectedConfig "" }
                    "5" {
                        $state = Get-RunnerState
                        if ($state -eq "Not Installed") { Write-Warn "Task is not installed." }
                        elseif ($state -eq "Running") { $null = Invoke-Action -SelectedAction "stop" -SelectedConfig "" }
                        else { $null = Invoke-Action -SelectedAction "start" -SelectedConfig "" }
                    }
                    "6" { $null = Invoke-Action -SelectedAction "edit" -SelectedConfig "" }
                    "7" { Invoke-ConfigRefresh }
                    "8" {
                        $rbResult = Invoke-RollbackInteractive
                        if ($rbResult -eq "script-reloaded") {
                            Restart-ManagerScript
                            return
                        }
                    }
                    "9" { Test-ProxyConnectivity }
                    "10" { $null = Invoke-Action -SelectedAction "status" -SelectedConfig "" }
                    "11" { Show-LogView }
                    "12" { Toggle-AutoUpdateTask }
                    "13" { Toggle-AutoRestartTask }
                    "14" {
                        $confirm = Read-Host "Type YES to completely remove sing-box"
                        if ($confirm -eq "YES") { $null = Invoke-Action -SelectedAction "uninstall" -SelectedConfig "" }
                    }
                    "0" { return }
                    default { Write-Warn "Invalid selection." }
                }
            } catch {
                Write-Host "[ERROR] $_" -ForegroundColor Red
                if ($_.ScriptStackTrace) {
                    Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
                }
            }
            Write-Host ""
            Read-Host "Press Enter to continue"
        }
    }
}
catch {
    Write-Host "[FATAL ERROR] $_" -ForegroundColor Red
    if ($_.ScriptStackTrace) {
        Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
    }
    if (-not $Action) {
        Read-Host "Press Enter to close"
    }
}
finally {
    if (Test-Path $TempDir) {
        Remove-Item -Path $TempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
