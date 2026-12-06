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
    [ValidateSet("", "install", "update", "restart", "start", "stop", "status", "edit", "logs", "errors", "check-ip", "refresh-config", "rollback", "uninstall")]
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

function Save-SelfForCli {
    param([switch]$ForceRemoteRefresh)
    $scriptUpdated = $false
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null

    try {
        Ensure-CliWrapperAndPath
    } catch {
        Write-Warn "Could not configure 'sing-box' CLI wrapper in PATH: $_"
    }

    try {
        $stagedScript = Join-Path $TempDir "install.ps1.new"
        New-Item -ItemType Directory -Path $TempDir -Force | Out-Null

        if ((-not $ForceRemoteRefresh) -and $PSCommandPath -and (Test-Path $PSCommandPath) -and ($PSCommandPath -ne $LocalScript)) {
            Copy-Item -Path $PSCommandPath -Destination $stagedScript -Force
        } else {
            $cleanUrl = $ScriptUrl.Trim()
            if (-not (Test-ValidHttpsUri $cleanUrl)) {
                throw "Invalid -ScriptUrl '$cleanUrl'. Set `$ScriptUrl to a valid https://raw.githubusercontent.com/.../install.ps1 URL."
            }
            $fetchUrl = if ($cleanUrl -match "\?") {
                "$cleanUrl&t=$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())"
            } else {
                "$cleanUrl?t=$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())"
            }
            $null = Invoke-SafeWebRequest -Uri $fetchUrl -OutFile $stagedScript -TimeoutSec 15
        }

        if ((Test-Path $stagedScript) -and ((Get-Item $stagedScript).Length -gt 1024)) {
            # Strip UTF-8 BOM if present before validating & saving
            $rawText = (Get-Content -Path $stagedScript -Raw -Encoding UTF8).TrimStart([char]0xFEFF)
            [System.IO.File]::WriteAllText($stagedScript, $rawText, (New-Object System.Text.UTF8Encoding($false)))

            Test-PowerShellSyntax $stagedScript
            $newHash = (Get-FileHash -Path $stagedScript -Algorithm SHA256).Hash
            $oldHash = if (Test-Path $LocalScript) { (Get-FileHash -Path $LocalScript -Algorithm SHA256).Hash } else { "" }
            if ($newHash -ne $oldHash) {
                Move-Item -Path $stagedScript -Destination $LocalScript -Force
                $scriptUpdated = $true
                Write-Ok "Updated local manager script at $LocalScript"
            } else {
                Remove-Item -Path $stagedScript -Force -ErrorAction SilentlyContinue
                if ($ForceRemoteRefresh) {
                    Write-Info "Manager script is already up to date."
                }
            }
        }
    } catch {
        Write-Warn "Could not update local manager script from GitHub: $_"
    }
    return $scriptUpdated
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

    if (-not $hasCfgBak -and -not $hasExeBak) {
        throw "No backup files found ($BackupConfig or $BackupExe)."
    }

    if ($TargetMode -eq "auto") {
        if ($hasCfgBak -and $hasExeBak) { $TargetMode = "both" }
        elseif ($hasCfgBak)            { $TargetMode = "config" }
        else                           { $TargetMode = "core" }
    }

    if (-not $TargetMode) {
        $curVer = Get-InstalledSingBoxVersion
        $bakVer = if ($hasExeBak) { Get-SingBoxBinaryVersion $BackupExe } else { $null }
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
        if ($hasCfgBak -and $hasExeBak) {
            Write-Host "  [3] Restore BOTH config.json and sing-box.exe"
        }
        Write-Host "  [0] Cancel"
        $sel = Read-Host "Choose rollback target"
        switch ($sel) {
            "1" { $TargetMode = "config" }
            "2" { $TargetMode = "core" }
            "3" { $TargetMode = "both" }
            default { Write-Info "Rollback cancelled."; return }
        }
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
            $null = Save-SelfForCli

            if (Test-Path $TargetConfig) {
                Protect-SensitiveFile $TargetConfig
                Test-SingBoxConfigFile $TargetConfig
                Start-And-VerifyRunner
            } else {
                Write-Warn "No config.json supplied. Place it at $TargetConfig and run Restart."
            }
        }

        "update" {
            if (-not (Test-Path $ExePath)) { throw "sing-box is not installed in $InstallDir." }
            $scriptRefreshed = Save-SelfForCli -ForceRemoteRefresh
            $channel = if ($PreRelease) { "prerelease" } else { Get-ReleaseChannel }
            $updated = Install-SingBoxBinary -SkipIfLatest -Channel $channel
            if ($updated) {
                if (Test-Path $TargetConfig) {
                    Test-SingBoxConfigFile $TargetConfig
                    Start-And-VerifyRunner
                }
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
                Write-Host "  Task         : $ServiceName [$state] (Native Scheduled Task)" -ForegroundColor $color
                Write-Host "  Core         : $verLabel ($chan)"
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
        # Self-heal CLI wrapper & local script whenever interactive menu starts
        $null = Save-SelfForCli

        while ($true) {
            try {
                Clear-Host
                $statusLabel = Get-RunnerState
                $ver = Get-InstalledSingBoxVersion
                $chan = Get-ReleaseChannel
                $verSuffix = if ($ver) { " | Core: v$ver ($chan)" } else { " | Channel: $chan" }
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
                Write-Host "  [2] Update sing-box Core ($chan) & Manager Script"
                Write-Host "  [3] Switch Release Channel [Stable <-> Pre-Release]"
                Write-Host "  [4] Validate Config & Restart Task"
                Write-Host "  [5] Start / Stop Task"
                Write-Host "  [6] Edit config.json (with Auto-Validation)"
                if ($hasRemoteUrl) {
                    Write-Host "  [7] Refresh Config from Saved HTTPS URL"
                } else {
                    Write-Host "  [7] Refresh Config from Saved URL (none)" -ForegroundColor DarkGray
                }
                Write-Host "  [8] Rollback Previous Config / Core Backup"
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
                        $reloaded = Invoke-Action -SelectedAction "update" -SelectedConfig ""
                        if ($reloaded -and (Test-Path $LocalScript)) {
                            Write-Info "Hot-reloading updated manager script..."
                            Start-Sleep -Milliseconds 700
                            & $LocalScript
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
                    "8" { Invoke-RollbackInteractive }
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
