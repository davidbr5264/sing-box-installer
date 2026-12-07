<#
.SYNOPSIS
    Interactive & unattended Windows background runner for sing-box (Native Scheduled Task + SHA256 verification + Hardened DoH/TLS + vless:// import + Proxy Bypass).
.USAGE
    Interactive (one-liner):
        irm https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1 | iex

    Unattended with config.json (local path or HTTPS URL):
        & ([scriptblock]::Create((irm https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1))) -Action install -ConfigPath "C:\path\to\config.json"

    Unattended with vless:// link or Base64 subscription URL + proxy bypass rules:
        & ([scriptblock]::Create((irm https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1))) -Action import-vless -VlessUrl "vless://..." -BypassDomains "ac.lk","*.local" -BypassApps "steam.exe","FL64.exe"

    Manage & test proxy bypass rules directly:
        & "C:\Program Files\sing-box\install.ps1" -Action add-bypass -BypassDomains "example.com","full:login.live.com" -BypassApps "discord.exe"
        & "C:\Program Files\sing-box\install.ps1" -Action remove-bypass -BypassDomains "example.com" -BypassApps "discord.exe"
        & "C:\Program Files\sing-box\install.ps1" -Action test-bypass -BypassDomains "ac.lk"
        & "C:\Program Files\sing-box\install.ps1" -Action list-bypass
#>

param(
    [Parameter(Mandatory = $false)]
    [ValidateSet("", "install", "import-vless", "add-bypass", "remove-bypass", "list-bypass", "test-bypass", "update", "update-script", "update-core", "restart", "start", "stop", "status", "edit", "logs", "errors", "check-ip", "refresh-config", "rollback", "uninstall")]
    [string]$Action = "",

    [Parameter(Mandatory = $false)]
    [string]$ConfigPath = "",

    [Parameter(Mandatory = $false)]
    [string]$VlessUrl = "",

    [Parameter(Mandatory = $false)]
    [string[]]$BypassDomains = @(),

    [Parameter(Mandatory = $false)]
    [string[]]$BypassApps = @(),

    [Parameter(Mandatory = $false)]
    [switch]$PreRelease,

    [Parameter(Mandatory = $false)]
    [switch]$AllowInsecureTls,

    [Parameter(Mandatory = $false)]
    [string]$InstallDir = "$env:ProgramFiles\sing-box",

    [Parameter(Mandatory = $false)]
    [string]$ServiceName = "sing-box",

    [Parameter(Mandatory = $false)]
    [string]$ScriptUrl = "https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1"
)

$ScriptVersion = "2.3.0"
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

    $flatBypassDomains = @($BypassDomains | ForEach-Object { $_ -split '[,;\r\n]+' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $flatBypassApps    = @($BypassApps    | ForEach-Object { $_ -split '[,;\r\n]+' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

    if ($PSCommandPath -and (Test-Path $PSCommandPath)) {
        $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
        if ($Action)                                { $argList += " -Action `"$Action`"" }
        if ($ConfigPath)                            { $argList += " -ConfigPath `"$ConfigPath`"" }
        if ($VlessUrl)                              { $argList += " -VlessUrl `"$VlessUrl`"" }
        if ($flatBypassDomains.Count -gt 0)         { $argList += " -BypassDomains " + (($flatBypassDomains | ForEach-Object { "`"$_`"" }) -join ",") }
        if ($flatBypassApps.Count -gt 0)            { $argList += " -BypassApps "    + (($flatBypassApps    | ForEach-Object { "`"$_`"" }) -join ",") }
        if ($PreRelease)                            { $argList += " -PreRelease" }
        if ($AllowInsecureTls)                      { $argList += " -AllowInsecureTls" }
        if ($InstallDir -ne $defaultInstallDir)     { $argList += " -InstallDir `"$InstallDir`"" }
        if ($ServiceName -ne $defaultServiceName)   { $argList += " -ServiceName `"$ServiceName`"" }
        if ($ScriptUrl -ne $defaultScriptUrl)       { $argList += " -ScriptUrl `"$ScriptUrl`"" }
        Start-Process powershell.exe -Verb RunAs -ArgumentList $argList
    } else {
        $escapedUrl = $ScriptUrl.Replace("'", "''")
        $hasCustomParams = $Action -or $PreRelease -or $AllowInsecureTls -or $ConfigPath -or $VlessUrl -or ($flatBypassDomains.Count -gt 0) -or ($flatBypassApps.Count -gt 0) -or ($InstallDir -ne $defaultInstallDir) -or ($ServiceName -ne $defaultServiceName) -or ($ScriptUrl -ne $defaultScriptUrl)
        $cmd = if ($hasCustomParams) {
            $parts = @("& ([scriptblock]::Create((irm '$escapedUrl').TrimStart([char]0xFEFF)))")
            if ($Action)                              { $parts += "-Action '$($Action.Replace("'", "''"))'" }
            if ($ConfigPath)                          { $parts += "-ConfigPath '$($ConfigPath.Replace("'", "''"))'" }
            if ($VlessUrl)                            { $parts += "-VlessUrl '$($VlessUrl.Replace("'", "''"))'" }
            if ($flatBypassDomains.Count -gt 0)       { $parts += "-BypassDomains @(" + (($flatBypassDomains | ForEach-Object { "'$($_.Replace("'", "''"))'" }) -join ",") + ")" }
            if ($flatBypassApps.Count -gt 0)          { $parts += "-BypassApps @("    + (($flatBypassApps    | ForEach-Object { "'$($_.Replace("'", "''"))'" }) -join ",") + ")" }
            if ($PreRelease)                          { $parts += "-PreRelease" }
            if ($AllowInsecureTls)                    { $parts += "-AllowInsecureTls" }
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
$BypassStoreFile  = Join-Path $InstallDir "bypass.json"
$LocalScript      = Join-Path $InstallDir "install.ps1"
$BackupScript     = Join-Path $InstallDir "install.ps1.bak"
$ScriptMetaFile   = Join-Path $InstallDir "script-meta.json"
$ChannelFile      = Join-Path $InstallDir "channel.txt"
$UpdateTaskName   = "$ServiceName-auto-update"
$RestartTaskName  = "$ServiceName-auto-restart"

function Write-Info([string]$msg) { Write-Host "[INFO]  $msg" -ForegroundColor Cyan }
function Write-Ok([string]$msg)   { Write-Host "[OK]    $msg" -ForegroundColor Green }
function Write-Warn([string]$msg) { Write-Host "[WARN]  $msg" -ForegroundColor Yellow }

function Remove-SensitiveTokensFromText([string]$Text) {
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $sanitized = [regex]::Replace($Text, '(?i)(vless://)([^@\s]+)@', '$1[REDACTED]@')
    $sanitized = [regex]::Replace($sanitized, '(?i)([?&](?:pbk|sid|password|secret)=)([^&\s#]+)', '$1[REDACTED]')
    return $sanitized
}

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
        throw "curl.exe failed to download remote resource (exit code $code): $($errOut -join ' ')"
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

function Protect-SensitiveFile([string]$TargetPath) {
    if (-not (Test-Path $TargetPath)) { return }
    try {
        $item = Get-Item -Path $TargetPath -Force
        if ($item.PSIsContainer) {
            & icacls.exe $TargetPath /inheritance:r /grant:r "*S-1-5-18:(OI)(CI)(F)" "*S-1-5-32-544:(OI)(CI)(F)" 2>$null | Out-Null
        } else {
            & icacls.exe $TargetPath /inheritance:r /grant:r "*S-1-5-18:(F)" "*S-1-5-32-544:(F)" 2>$null | Out-Null
        }
    } catch {
        Write-Warn "Could not tighten ACLs on ${TargetPath}: $_"
    }
}

function Clear-WindowsDnsCacheQuietly {
    try {
        if (Get-Command Clear-DnsClientCache -ErrorAction SilentlyContinue) {
            Clear-DnsClientCache -ErrorAction SilentlyContinue
        } else {
            & ipconfig.exe /flushdns 2>$null | Out-Null
        }
    } catch {}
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

function Normalize-DomainOrHost([string]$HostName) {
    $h = $HostName.Trim().Trim('[', ']')
    if ([string]::IsNullOrWhiteSpace($h)) { return $h }
    $ipObj = $null
    if ([System.Net.IPAddress]::TryParse($h, [ref]$ipObj)) {
        return $h
    }
    try {
        $idn = New-Object System.Globalization.IdnMapping
        return $idn.GetAscii($h.ToLowerInvariant())
    } catch {
        return $h.ToLowerInvariant()
    }
}

# ==============================================================================
# Proxy Bypass Store & Live Config Rule Injector (Domains & Applications)
# ==============================================================================

function Normalize-BypassDomainEntry([string]$RawEntry) {
    if ([string]::IsNullOrWhiteSpace($RawEntry)) { return $null }
    $s = $RawEntry.Trim().Trim('"').Trim("'")
    if (-not $s) { return $null }

    $isExact = $false
    if ($s -match '(?i)^full:(.+)$') {
        $isExact = $true
        $s = $Matches[1].Trim()
    } elseif ($s -match '(?i)^domain:(.+)$') {
        $s = $Matches[1].Trim()
    }

    if ($s -match '^[a-zA-Z][a-zA-Z0-9+\-.]*://') {
        $u = $null
        if ([Uri]::TryCreate($s, [UriKind]::Absolute, [ref]$u) -and $u.Host) {
            $s = $u.Host
        }
    } else {
        $s = ($s -split '[/?#]')[0]
        $s = ($s -split ':')[0]
    }

    $s = $s.Trim()
    if ($s.StartsWith("*.")) {
        $s = $s.Substring(2)
    } elseif ($s.StartsWith(".")) {
        $s = $s.Substring(1)
    }
    $s = $s.TrimEnd(".")
    if ([string]::IsNullOrWhiteSpace($s)) { return $null }

    $asciiHost = Normalize-DomainOrHost $s
    if ($asciiHost -notmatch '^[a-z0-9]([a-z0-9\-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9\-]*[a-z0-9])?)*$') {
        throw "Invalid bypass domain '$RawEntry'."
    }
    if ($isExact) { return "full:$asciiHost" }
    return $asciiHost
}

function Normalize-BypassAppEntry([string]$RawEntry) {
    if ([string]::IsNullOrWhiteSpace($RawEntry)) { return $null }
    $s = $RawEntry.Trim().Trim('"').Trim("'")
    if (-not $s) { return $null }

    if (($s -match '^[a-zA-Z]:\\') -or $s.StartsWith('\\') -or ($s -match '[\\/]')) {
        $winPath = $s.Replace('/', '\')
        if ($winPath -notmatch '\.exe$') {
            $winPath = "$winPath.exe"
        }
        return $winPath
    }

    if ($s -notmatch '\.exe$') {
        $s = "$s.exe"
    }
    return $s
}

function Get-BypassConfig {
    $domains = @()
    $apps    = @()
    if (Test-Path $BypassStoreFile) {
        try {
            $obj = Get-Content -Path $BypassStoreFile -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            if ($obj.domains) {
                $domains = @($obj.domains | ForEach-Object { Normalize-BypassDomainEntry "$_" } | Where-Object { $_ } | Select-Object -Unique)
            }
            if ($obj.apps) {
                $apps = @($obj.apps | ForEach-Object { Normalize-BypassAppEntry "$_" } | Where-Object { $_ } | Select-Object -Unique)
            }
        } catch {
            Write-Warn "Could not parse ${BypassStoreFile}: $_"
        }
    }
    return [pscustomobject]@{
        Domains = $domains
        Apps    = $apps
    }
}

function Save-BypassConfig {
    param(
        [string[]]$Domains = @(),
        [string[]]$Apps    = @()
    )
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null

    $cleanDomains = @()
    $seenDom = @{}
    foreach ($d in $Domains) {
        $norm = Normalize-BypassDomainEntry $d
        if ($norm -and -not $seenDom.ContainsKey($norm.ToLowerInvariant())) {
            $seenDom[$norm.ToLowerInvariant()] = $true
            $cleanDomains += $norm
        }
    }

    $cleanApps = @()
    $seenApp = @{}
    foreach ($a in $Apps) {
        $norm = Normalize-BypassAppEntry $a
        if ($norm -and -not $seenApp.ContainsKey($norm.ToLowerInvariant())) {
            $seenApp[$norm.ToLowerInvariant()] = $true
            $cleanApps += $norm
        }
    }

    $payload = [ordered]@{
        domains = $cleanDomains
        apps    = $cleanApps
    } | ConvertTo-Json -Depth 4
    [System.IO.File]::WriteAllText($BypassStoreFile, $payload, (New-Object System.Text.UTF8Encoding($false)))
    Protect-SensitiveFile $BypassStoreFile

    return [pscustomobject]@{
        Domains = $cleanDomains
        Apps    = $cleanApps
    }
}

function Split-BypassInputs([string[]]$RawItems) {
    $out = @()
    if (-not $RawItems) { return $out }
    foreach ($item in $RawItems) {
        if ([string]::IsNullOrWhiteSpace($item)) { continue }
        foreach ($token in ($item -split '[,;\r\n]+')) {
            $t = $token.Trim()
            if ($t) { $out += $t }
        }
    }
    return $out
}

function Add-BypassEntries {
    param(
        [string[]]$DomainsToAdd = @(),
        [string[]]$AppsToAdd    = @()
    )
    $current = Get-BypassConfig
    $mergedDomains = @($current.Domains) + @(Split-BypassInputs $DomainsToAdd)
    $mergedApps    = @($current.Apps)    + @(Split-BypassInputs $AppsToAdd)
    $saved = Save-BypassConfig -Domains $mergedDomains -Apps $mergedApps
    return [pscustomobject]@{
        Previous = $current
        Current  = $saved
    }
}

function Remove-BypassEntries {
    param(
        [string[]]$DomainsToRemove = @(),
        [string[]]$AppsToRemove    = @()
    )
    $current = Get-BypassConfig

    $remDomSet = @{}
    foreach ($d in (Split-BypassInputs $DomainsToRemove)) {
        $norm = Normalize-BypassDomainEntry $d
        if ($norm) {
            $remDomSet[$norm.ToLowerInvariant()] = $true
            $bare = $norm -replace '^full:', ''
            $remDomSet[$bare.ToLowerInvariant()] = $true
            $remDomSet["full:$($bare.ToLowerInvariant())"] = $true
        }
    }

    $remAppSet = @{}
    foreach ($a in (Split-BypassInputs $AppsToRemove)) {
        $norm = Normalize-BypassAppEntry $a
        if ($norm) {
            $remAppSet[$norm.ToLowerInvariant()] = $true
        }
    }

    $keptDomains = @($current.Domains | Where-Object { -not $remDomSet.ContainsKey($_.ToLowerInvariant()) })
    $keptApps    = @($current.Apps    | Where-Object { -not $remAppSet.ContainsKey($_.ToLowerInvariant()) })
    $saved = Save-BypassConfig -Domains $keptDomains -Apps $keptApps

    return [pscustomobject]@{
        Previous = $current
        Current  = $saved
    }
}

function Build-BypassRuleLists($BypassCfg) {
    $exactDomains  = @()
    $suffixDomains = @()
    foreach ($d in $BypassCfg.Domains) {
        if ($d -match '^full:(.+)$') {
            $exactDomains += $Matches[1]
        } else {
            $suffixDomains += $d
        }
    }

    $procNames = @()
    $procPaths = @()
    foreach ($a in $BypassCfg.Apps) {
        if ($a -match '[\\]') {
            $procPaths += $a
        } else {
            $procNames += $a
        }
    }

    return [pscustomobject]@{
        ExactDomains  = @($exactDomains)
        SuffixDomains = @($suffixDomains)
        ProcNames     = @($procNames)
        ProcPaths     = @($procPaths)
        HasDomains    = ($exactDomains.Count -gt 0 -or $suffixDomains.Count -gt 0)
        HasApps       = ($procNames.Count -gt 0 -or $procPaths.Count -gt 0)
    }
}

function Remove-ManagedBypassItemsFromRule {
    param(
        [object]$Rule,
        [string]$ActionKey,
        [string]$ActionTarget,
        [hashtable]$KnownExactSet,
        [hashtable]$KnownSuffixSet,
        [hashtable]$KnownProcNameSet,
        [hashtable]$KnownProcPathSet
    )
    if ($null -eq $Rule) { return $null }
    $props = @($Rule.PSObject.Properties.Name)

    if ($props -contains "_managed_by") { return $null }

    if ($props -notcontains $ActionKey) { return $Rule }
    if ("$($Rule.$ActionKey)" -ne $ActionTarget) { return $Rule }

    $allowedKeys = @($ActionKey, "action", "domain", "domain_suffix", "process_name", "process_path")
    foreach ($p in $props) {
        if ($allowedKeys -notcontains $p) {
            return $Rule
        }
    }
    if (($props -contains "action") -and ("$($Rule.action)" -ne "route")) {
        return $Rule
    }

    $matcherKeys = @("domain", "domain_suffix", "process_name", "process_path")
    $hasAnyMatcher = $false
    foreach ($mk in $matcherKeys) {
        if ($props -contains $mk) { $hasAnyMatcher = $true }
    }
    if (-not $hasAnyMatcher) { return $Rule }

    $cloned = [ordered]@{}
    if ($props -contains "action") {
        $cloned["action"] = "$($Rule.action)"
    }
    $cloned[$ActionKey] = $ActionTarget
    $remainingMatchers = 0

    if ($props -contains "domain") {
        $kept = @($Rule.domain | Where-Object { -not $KnownExactSet.ContainsKey("$_".ToLowerInvariant()) })
        if ($kept.Count -gt 0) {
            $cloned["domain"] = @($kept)
            $remainingMatchers += $kept.Count
        }
    }
    if ($props -contains "domain_suffix") {
        $kept = @($Rule.domain_suffix | Where-Object { -not $KnownSuffixSet.ContainsKey("$_".ToLowerInvariant()) })
        if ($kept.Count -gt 0) {
            $cloned["domain_suffix"] = @($kept)
            $remainingMatchers += $kept.Count
        }
    }
    if ($props -contains "process_name") {
        $kept = @($Rule.process_name | Where-Object { -not $KnownProcNameSet.ContainsKey("$_".ToLowerInvariant()) })
        if ($kept.Count -gt 0) {
            $cloned["process_name"] = @($kept)
            $remainingMatchers += $kept.Count
        }
    }
    if ($props -contains "process_path") {
        $kept = @($Rule.process_path | Where-Object { -not $KnownProcPathSet.ContainsKey("$_".ToLowerInvariant()) })
        if ($kept.Count -gt 0) {
            $cloned["process_path"] = @($kept)
            $remainingMatchers += $kept.Count
        }
    }

    if ($remainingMatchers -eq 0) { return $null }
    return [pscustomobject]$cloned
}

function Merge-BypassRulesIntoConfigObject {
    param(
        [Parameter(Mandatory = $true)][object]$CfgObj,
        [object]$PreviousBypass = $null
    )
    $bypass = Get-BypassConfig
    $lists  = Build-BypassRuleLists $bypass

    $knownExactSet    = @{}
    $knownSuffixSet   = @{}
    $knownProcNameSet = @{}
    $knownProcPathSet = @{}

    foreach ($cfgToIndex in @($PreviousBypass, $bypass)) {
        if ($null -eq $cfgToIndex) { continue }
        $idxLists = Build-BypassRuleLists $cfgToIndex
        foreach ($x in $idxLists.ExactDomains)  { $knownExactSet[$x.ToLowerInvariant()]    = $true }
        foreach ($x in $idxLists.SuffixDomains) { $knownSuffixSet[$x.ToLowerInvariant()]   = $true }
        foreach ($x in $idxLists.ProcNames)     { $knownProcNameSet[$x.ToLowerInvariant()] = $true }
        foreach ($x in $idxLists.ProcPaths)     { $knownProcPathSet[$x.ToLowerInvariant()] = $true }
    }

    $directOutTag = "direct"
    if ($CfgObj.outbounds) {
        $dirOut = $CfgObj.outbounds | Where-Object { $_.type -eq "direct" } | Select-Object -First 1
        if ($dirOut -and $dirOut.tag) { $directOutTag = $dirOut.tag }
    }

    # --- 1. Harden & update dns (reverse_mapping, client_subnet strip, remove deprecated independent_cache, block Type 65 HTTPS/ECH) ---
    if ($CfgObj.dns) {
        $dnsProps = @($CfgObj.dns.PSObject.Properties.Name)
        if ($dnsProps -contains "independent_cache") {
            $CfgObj.dns.PSObject.Properties.Remove("independent_cache")
        }
        $CfgObj.dns | Add-Member -MemberType NoteProperty -Name "reverse_mapping" -Value $true -Force
        if ($dnsProps -notcontains "client_subnet") {
            $CfgObj.dns | Add-Member -MemberType NoteProperty -Name "client_subnet" -Value "0.0.0.0/0" -Force
        }

        $directDnsTag = "direct_dns"
        if ($CfgObj.dns.servers) {
            foreach ($srv in $CfgObj.dns.servers) {
                $sProps = @($srv.PSObject.Properties.Name)
                if (($sProps -contains "detour") -and ("$($srv.detour)" -eq $directOutTag)) {
                    $srv.PSObject.Properties.Remove("detour")
                }
                if ("$($srv.type)" -in @("https", "tls", "quic", "h3")) {
                    if ($sProps -notcontains "tls") {
                        $sniHint = if ("$($srv.server)" -eq "1.1.1.1" -or "$($srv.server)" -eq "1.0.0.1") {
                            "cloudflare-dns.com"
                        } elseif ("$($srv.server)" -eq "8.8.8.8" -or "$($srv.server)" -eq "8.8.4.4") {
                            "dns.google"
                        } else {
                            "$($srv.server)"
                        }
                        $srv | Add-Member -MemberType NoteProperty -Name "tls" -Value ([pscustomobject]([ordered]@{
                            enabled     = $true
                            server_name = $sniHint
                            min_version = "1.3"
                            utls        = [ordered]@{
                                enabled     = $true
                                fingerprint = "chrome"
                            }
                        })) -Force
                    }
                }
            }
            $hasDirectDns = $null -ne ($CfgObj.dns.servers | Where-Object { $_.tag -eq "direct_dns" } | Select-Object -First 1)
            if (-not $hasDirectDns) {
                $fallbackSrv = $CfgObj.dns.servers | Where-Object { $_.tag -in @("direct", "local", "bootstrap_dns") } | Select-Object -First 1
                if ($fallbackSrv) { $directDnsTag = $fallbackSrv.tag }
            }
        }

        $existingDnsRules = @()
        $hasHttpsReject = $false
        if ($CfgObj.dns.rules) {
            foreach ($r in $CfgObj.dns.rules) {
                $cleaned = Remove-ManagedBypassItemsFromRule -Rule $r -ActionKey "server" -ActionTarget $directDnsTag `
                    -KnownExactSet $knownExactSet -KnownSuffixSet $knownSuffixSet `
                    -KnownProcNameSet $knownProcNameSet -KnownProcPathSet $knownProcPathSet
                if ($null -ne $cleaned) {
                    $cProps = @($cleaned.PSObject.Properties.Name)
                    if (($cProps -contains "action") -and ("$($cleaned.action)" -eq "reject") -and ($cProps -contains "query_type") -and ($cleaned.query_type -contains "HTTPS")) {
                        $hasHttpsReject = $true
                    }
                    $existingDnsRules += $cleaned
                }
            }
        }

        $prefixDnsRules = @()
        if (-not $hasHttpsReject -and ($lists.HasDomains -or $lists.HasApps)) {
            $prefixDnsRules += [pscustomobject]([ordered]@{
                query_type = @("HTTPS")
                action     = "reject"
            })
        }

        $newDnsRules = @()
        if ($lists.HasDomains) {
            $domDnsRule = [ordered]@{
                action = "route"
                server = $directDnsTag
            }
            if ($lists.ExactDomains.Count -gt 0)  { $domDnsRule["domain"]        = @($lists.ExactDomains) }
            if ($lists.SuffixDomains.Count -gt 0) { $domDnsRule["domain_suffix"] = @($lists.SuffixDomains) }
            $newDnsRules += [pscustomobject]$domDnsRule
        }
        if ($lists.HasApps) {
            $appDnsRule = [ordered]@{
                action = "route"
                server = $directDnsTag
            }
            if ($lists.ProcNames.Count -gt 0) { $appDnsRule["process_name"] = @($lists.ProcNames) }
            if ($lists.ProcPaths.Count -gt 0) { $appDnsRule["process_path"] = @($lists.ProcPaths) }
            $newDnsRules += [pscustomobject]$appDnsRule
        }

        $CfgObj.dns | Add-Member -MemberType NoteProperty -Name "rules" -Value @($prefixDnsRules + $existingDnsRules + $newDnsRules) -Force
    }

    # --- 2. Update route (enable find_process, sniff first, reject QUIC UDP 443, then bypass rules) ---
    if ($CfgObj.route) {
        if ($lists.HasApps) {
            $CfgObj.route | Add-Member -MemberType NoteProperty -Name "find_process" -Value $true -Force
        }

        $existingRouteRules = @()
        if ($CfgObj.route.rules) {
            foreach ($r in $CfgObj.route.rules) {
                $cleaned = Remove-ManagedBypassItemsFromRule -Rule $r -ActionKey "outbound" -ActionTarget $directOutTag `
                    -KnownExactSet $knownExactSet -KnownSuffixSet $knownSuffixSet `
                    -KnownProcNameSet $knownProcNameSet -KnownProcPathSet $knownProcPathSet
                if ($null -ne $cleaned) {
                    $existingRouteRules += $cleaned
                }
            }
        }

        $managedRouteRules = @()
        if ($lists.HasDomains) {
            $domRouteRule = [ordered]@{ outbound = $directOutTag }
            if ($lists.ExactDomains.Count -gt 0)  { $domRouteRule["domain"]        = @($lists.ExactDomains) }
            if ($lists.SuffixDomains.Count -gt 0) { $domRouteRule["domain_suffix"] = @($lists.SuffixDomains) }
            $managedRouteRules += [pscustomobject]$domRouteRule
        }
        if ($lists.HasApps) {
            $appRouteRule = [ordered]@{ outbound = $directOutTag }
            if ($lists.ProcNames.Count -gt 0) { $appRouteRule["process_name"] = @($lists.ProcNames) }
            if ($lists.ProcPaths.Count -gt 0) { $appRouteRule["process_path"] = @($lists.ProcPaths) }
            $managedRouteRules += [pscustomobject]$appRouteRule
        }

        $hasSniff = $false
        $hasQuicReject = $false
        foreach ($r in $existingRouteRules) {
            $rProps = @($r.PSObject.Properties.Name)
            if (($rProps -contains "action") -and ("$($r.action)" -eq "sniff")) {
                $hasSniff = $true
            }
            if (($rProps -contains "action") -and ("$($r.action)" -eq "reject")) {
                if ((($rProps -contains "protocol") -and ($r.protocol -contains "quic")) -or
                    (($rProps -contains "network") -and ($r.network -contains "udp") -and ($rProps -contains "port") -and ($r.port -contains 443))) {
                    $hasQuicReject = $true
                }
            }
        }

        $rebuiltRouteRules = @()
        if ($managedRouteRules.Count -gt 0) {
            if (-not $hasSniff) {
                $rebuiltRouteRules += [pscustomobject]([ordered]@{
                    action  = "sniff"
                    timeout = "500ms"
                })
                $hasSniff = $true
            }
            if (-not $hasQuicReject) {
                $rebuiltRouteRules += [pscustomobject]([ordered]@{
                    network = @("udp")
                    port    = @(443)
                    action  = "reject"
                })
                $hasQuicReject = $true
            }

            $insertAfterIdx = -1
            for ($idx = 0; $idx -lt $existingRouteRules.Count; $idx++) {
                $r = $existingRouteRules[$idx]
                $rProps = @($r.PSObject.Properties.Name)
                $rAction = if ($rProps -contains "action") { "$($r.action)" } else { "" }
                $isPrivateDirect = ($rProps -contains "ip_is_private") -and ($r.ip_is_private -eq $true)
                if ($rAction -in @("sniff", "hijack-dns") -or $isPrivateDirect) {
                    $insertAfterIdx = $idx
                }
            }

            if ($insertAfterIdx -ge 0) {
                for ($idx = 0; $idx -lt $existingRouteRules.Count; $idx++) {
                    $rebuiltRouteRules += $existingRouteRules[$idx]
                    if ($idx -eq $insertAfterIdx) {
                        $rebuiltRouteRules += $managedRouteRules
                    }
                }
            } else {
                $rebuiltRouteRules += $managedRouteRules
                $rebuiltRouteRules += $existingRouteRules
            }
        } else {
            $rebuiltRouteRules = $existingRouteRules
        }

        $CfgObj.route | Add-Member -MemberType NoteProperty -Name "rules" -Value $rebuiltRouteRules -Force
    }

    return $CfgObj
}

function Apply-BypassRulesToConfigFile {
    param(
        [Parameter(Mandatory = $true)][string]$ConfigFilePath,
        [object]$PreviousBypass = $null,
        [switch]$InPlaceLiveReload
    )
    if (-not (Test-Path $ConfigFilePath)) { return }

    $rawJson = Get-Content -Path $ConfigFilePath -Raw -Encoding UTF8
    $cfgObj  = $rawJson | ConvertFrom-Json -ErrorAction Stop
    $updatedObj = Merge-BypassRulesIntoConfigObject -CfgObj $cfgObj -PreviousBypass $PreviousBypass
    $newJson = $updatedObj | ConvertTo-Json -Depth 16

    if ($InPlaceLiveReload) {
        New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
        $staged = Join-Path $TempDir "config.bypass.staged.json"
        [System.IO.File]::WriteAllText($staged, $newJson, (New-Object System.Text.UTF8Encoding($false)))

        if (Test-Path $ExePath) {
            Test-SingBoxConfigFile $staged
        }

        Copy-Item -Path $ConfigFilePath -Destination $BackupConfig -Force
        Protect-SensitiveFile $BackupConfig
        Move-Item -Path $staged -Destination $ConfigFilePath -Force
        Protect-SensitiveFile $ConfigFilePath
        Clear-WindowsDnsCacheQuietly
        Write-Ok "Applied proxy bypass rules to $ConfigFilePath and flushed Windows DNS cache."

        if ((Get-RunnerState) -eq "Running") {
            Stop-RunnerCleanly
            Start-And-VerifyRunner
        }
    } else {
        [System.IO.File]::WriteAllText($ConfigFilePath, $newJson, (New-Object System.Text.UTF8Encoding($false)))
    }
}

function Show-BypassSummary {
    $bypass = Get-BypassConfig
    Write-Host ""
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "   Active Proxy Bypass Rules (Direct Route & Direct DNS)  " -ForegroundColor Cyan
    Write-Host "==========================================================" -ForegroundColor Cyan
    if ($bypass.Domains.Count -eq 0) {
        Write-Host "  Domains      : (none)" -ForegroundColor DarkGray
    } else {
        Write-Host "  Domains ($($bypass.Domains.Count))  :" -ForegroundColor White
        foreach ($d in $bypass.Domains) {
            $matchType = if ($d.StartsWith("full:")) { "exact" } else { "suffix" }
            Write-Host "    - $d  [$matchType]" -ForegroundColor Green
        }
    }
    Write-Host ""
    if ($bypass.Apps.Count -eq 0) {
        Write-Host "  Applications : (none)" -ForegroundColor DarkGray
    } else {
        Write-Host "  Applications ($($bypass.Apps.Count)):" -ForegroundColor White
        foreach ($a in $bypass.Apps) {
            $matchType = if ($a -match '[\\]') { "process_path" } else { "process_name" }
            Write-Host "    - $a  [$matchType]" -ForegroundColor Green
        }
    }
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host ""
}

function Show-CompiledBypassRulesInConfig {
    if (-not (Test-Path $TargetConfig)) {
        Write-Warn "No config.json found at $TargetConfig."
        return
    }
    $cfgObj = Get-Content -Path $TargetConfig -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    Write-Host ""
    Write-Host "--- Active dns config in config.json ---" -ForegroundColor Cyan
    if ($cfgObj.dns) {
        Write-Host ($cfgObj.dns | ConvertTo-Json -Depth 6)
    } else {
        Write-Host "(none)" -ForegroundColor DarkGray
    }
    Write-Host ""
    Write-Host "--- Active route.rules in config.json ---" -ForegroundColor Cyan
    if ($cfgObj.route -and $cfgObj.route.rules) {
        Write-Host ($cfgObj.route.rules | ConvertTo-Json -Depth 6)
    } else {
        Write-Host "(none)" -ForegroundColor DarkGray
    }
    Write-Host ""
}

function Test-BypassDomainDiagnostic([string[]]$CandidateDomains = @()) {
    $targets = @(Split-BypassInputs $CandidateDomains)
    if ($targets.Count -eq 0) {
        $saved = Get-BypassConfig
        $targets = @($saved.Domains)
    }
    if ($targets.Count -eq 0) {
        Write-Warn "No bypass domains configured or specified to test."
        return
    }

    Write-Host ""
    Write-Info "Running Proxy Bypass & DNS Security Diagnostics..."
    $state = Get-RunnerState
    Write-Host "  Task State      : $state" -ForegroundColor $(if ($state -eq "Running") { "Green" } else { "Red" })

    if (Test-Path $TargetConfig) {
        $cfg = Get-Content -Path $TargetConfig -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction SilentlyContinue
        $hasSniffRule = $false
        $directRuleCount = 0
        $blocksExternalDns = $false
        if ($cfg.route -and $cfg.route.rules) {
            foreach ($r in $cfg.route.rules) {
                if ($r.action -eq "sniff") { $hasSniffRule = $true }
                if ($r.outbound -eq "direct" -and ($r.domain -or $r.domain_suffix)) { $directRuleCount++ }
                if ($r.action -eq "reject" -and $r.port -and ($r.port -contains 853)) { $blocksExternalDns = $true }
            }
        }
        $revMap = if ($cfg.dns -and $cfg.dns.reverse_mapping -eq $true) { $true } else { $false }
        $findProc = if ($cfg.route -and $cfg.route.find_process -eq $true) { $true } else { $false }
        $hasUdpBootstrap = $false
        $dohTlsHardened = $false
        if ($cfg.dns -and $cfg.dns.servers) {
            foreach ($s in $cfg.dns.servers) {
                if ($s.type -eq "udp") { $hasUdpBootstrap = $true }
                if ($s.tag -eq "remote_dns" -and $s.tls -and $s.tls.min_version -eq "1.3" -and $s.tls.utls -and $s.tls.utls.enabled) {
                    $dohTlsHardened = $true
                }
            }
        }
        Write-Host "  Sniff Rule      : $hasSniffRule" -ForegroundColor $(if ($hasSniffRule) { "Green" } else { "Red" })
        Write-Host "  reverse_mapping : $revMap" -ForegroundColor $(if ($revMap) { "Green" } else { "Red" })
        Write-Host "  find_process    : $findProc" -ForegroundColor $(if ($findProc) { "Green" } else { "Yellow" })
        Write-Host "  DoH Hardening   : TLS1.3+uTLS=$dohTlsHardened | No-UDP-Bootstrap=$(-not $hasUdpBootstrap) | Port853-Drop=$blocksExternalDns" -ForegroundColor $(if ($dohTlsHardened -and -not $hasUdpBootstrap -and $blocksExternalDns) { "Green" } else { "Yellow" })
        Write-Host "  Direct Rules    : $directRuleCount domain route rule(s) in config.json" -ForegroundColor $(if ($directRuleCount -gt 0) { "Green" } else { "Red" })
    }

    Clear-WindowsDnsCacheQuietly
    foreach ($rawDom in $targets) {
        $probeHost = $rawDom -replace '^full:', ''
        Write-Host ""
        Write-Info "Testing host: $probeHost"
        try {
            $ips = [System.Net.Dns]::GetHostAddresses($probeHost) | ForEach-Object { $_.IPAddressToString }
            Write-Ok "DNS resolved $probeHost -> $($ips -join ', ')"
        } catch {
            Write-Warn "DNS resolution failed for ${probeHost}: $_"
        }

        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $resp = Invoke-WebRequest -Uri "https://$probeHost" -Method Head -TimeoutSec 8 -UseBasicParsing -ErrorAction Stop
            $sw.Stop()
            Write-Ok "HTTPS HEAD https://$probeHost -> HTTP $($resp.StatusCode) in $([math]::Round($sw.Elapsed.TotalMilliseconds))ms"
        } catch {
            Write-Warn "HTTPS probe for https://$probeHost returned: $($_.Exception.Message)"
        }
    }
    Write-Host ""
    Write-Info "Tip: In Chrome/Edge/Firefox, keep browser 'Secure DNS (DoH)' turned OFF so all DNS queries pass through sing-box's hardened DoH stack."
}

function Manage-BypassInteractive {
    while ($true) {
        Show-BypassSummary
        Write-Host "  [1] Add Bypass Domain(s) (e.g. ac.lk, *.corp.local, full:login.live.com)"
        Write-Host "  [2] Add Bypass Application(s) by Name or Path (e.g. steam.exe, FL64.exe)"
        Write-Host "  [3] Pick Running Windows Application(s) to Bypass"
        Write-Host "  [4] Remove Bypass Domain(s)"
        Write-Host "  [5] Remove Bypass Application(s)"
        Write-Host "  [6] Clear All Bypass Rules"
        Write-Host "  [7] Inspect Compiled dns & route.rules in config.json"
        Write-Host "  [8] Test / Diagnose Domain Bypass & DNS Hardening"
        Write-Host "  [0] Back to Main Menu"
        Write-Host ""
        $sub = Read-Host "Select bypass action"

        switch ($sub.Trim()) {
            "1" {
                $raw = Read-Host "Enter domain(s) separated by commas (prefix 'full:' for exact host match)"
                if (-not [string]::IsNullOrWhiteSpace($raw)) {
                    $res = Add-BypassEntries -DomainsToAdd @($raw)
                    if (Test-Path $TargetConfig) {
                        Apply-BypassRulesToConfigFile -ConfigFilePath $TargetConfig -PreviousBypass $res.Previous -InPlaceLiveReload
                    } else {
                        Write-Ok "Saved bypass domain(s) to $BypassStoreFile (will apply when config.json is installed)."
                    }
                }
            }
            "2" {
                $raw = Read-Host "Enter application executable name(s) or full path(s) separated by commas"
                if (-not [string]::IsNullOrWhiteSpace($raw)) {
                    $res = Add-BypassEntries -AppsToAdd @($raw)
                    if (Test-Path $TargetConfig) {
                        Apply-BypassRulesToConfigFile -ConfigFilePath $TargetConfig -PreviousBypass $res.Previous -InPlaceLiveReload
                    } else {
                        Write-Ok "Saved bypass application(s) to $BypassStoreFile (will apply when config.json is installed)."
                    }
                }
            }
            "3" {
                $procs = @(Get-Process | Where-Object { $_.MainWindowHandle -ne 0 -and $_.ProcessName -and $_.ProcessName -ne "sing-box" } |
                    Sort-Object ProcessName -Unique)
                if ($procs.Count -eq 0) {
                    Write-Warn "No windowed desktop applications detected."
                } else {
                    Write-Host ""
                    Write-Host "Running Desktop Applications:" -ForegroundColor Cyan
                    for ($i = 0; $i -lt $procs.Count; $i++) {
                        $p = $procs[$i]
                        $title = if ($p.MainWindowTitle) { " - $($p.MainWindowTitle)" } else { "" }
                        Write-Host ("  [{0,2}] {1}.exe{2}" -f ($i + 1), $p.ProcessName, $title)
                    }
                    Write-Host ""
                    $pickRaw = Read-Host "Enter number(s) separated by commas (e.g. 1,3) or press Enter to cancel"
                    if (-not [string]::IsNullOrWhiteSpace($pickRaw)) {
                        $chosenApps = @()
                        foreach ($tok in ($pickRaw -split ',')) {
                            $idx = 0
                            if ([int]::TryParse($tok.Trim(), [ref]$idx) -and $idx -ge 1 -and $idx -le $procs.Count) {
                                $chosenApps += "$($procs[$idx - 1].ProcessName).exe"
                            }
                        }
                        if ($chosenApps.Count -gt 0) {
                            $res = Add-BypassEntries -AppsToAdd $chosenApps
                            if (Test-Path $TargetConfig) {
                                Apply-BypassRulesToConfigFile -ConfigFilePath $TargetConfig -PreviousBypass $res.Previous -InPlaceLiveReload
                            } else {
                                Write-Ok "Saved $($chosenApps -join ', ') to $BypassStoreFile."
                            }
                        }
                    }
                }
            }
            "4" {
                $raw = Read-Host "Enter domain(s) to remove (comma-separated)"
                if (-not [string]::IsNullOrWhiteSpace($raw)) {
                    $res = Remove-BypassEntries -DomainsToRemove @($raw)
                    if (Test-Path $TargetConfig) {
                        Apply-BypassRulesToConfigFile -ConfigFilePath $TargetConfig -PreviousBypass $res.Previous -InPlaceLiveReload
                    } else {
                        Write-Ok "Updated $BypassStoreFile."
                    }
                }
            }
            "5" {
                $raw = Read-Host "Enter application(s) to remove (comma-separated)"
                if (-not [string]::IsNullOrWhiteSpace($raw)) {
                    $res = Remove-BypassEntries -AppsToRemove @($raw)
                    if (Test-Path $TargetConfig) {
                        Apply-BypassRulesToConfigFile -ConfigFilePath $TargetConfig -PreviousBypass $res.Previous -InPlaceLiveReload
                    } else {
                        Write-Ok "Updated $BypassStoreFile."
                    }
                }
            }
            "6" {
                $confirm = Read-Host "Type YES to clear all bypass domains and applications"
                if ($confirm -eq "YES") {
                    $prev = Get-BypassConfig
                    $null = Save-BypassConfig -Domains @() -Apps @()
                    if (Test-Path $TargetConfig) {
                        Apply-BypassRulesToConfigFile -ConfigFilePath $TargetConfig -PreviousBypass $prev -InPlaceLiveReload
                    } else {
                        Write-Ok "Cleared all bypass rules."
                    }
                }
            }
            "7" {
                Show-CompiledBypassRulesInConfig
                Read-Host "Press Enter to return"
            }
            "8" {
                $testDom = Read-Host "Enter domain or subdomain to test (e.g. www.mrt.ac.lk) [Press Enter to test saved domains]"
                if ([string]::IsNullOrWhiteSpace($testDom)) {
                    Test-BypassDomainDiagnostic
                } else {
                    Test-BypassDomainDiagnostic -CandidateDomains @($testDom)
                }
                Read-Host "Press Enter to return"
            }
            "0" { return }
            default { Write-Warn "Invalid selection." }
        }
    }
}

# ==============================================================================
# Native vless:// & Base64 Subscription Parser -> Hardened sing-box 1.15+ Config
# ==============================================================================

function Decode-UrlSafeBase64([string]$InputStr) {
    if ([string]::IsNullOrWhiteSpace($InputStr)) { return "" }
    $s = $InputStr.Trim() -replace '\s+', ''
    $s = $s.Replace('-', '+').Replace('_', '/')
    switch ($s.Length % 4) {
        2 { $s += "==" }
        3 { $s += "=" }
    }
    try {
        $bytes = [Convert]::FromBase64String($s)
        return [System.Text.Encoding]::UTF8.GetString($bytes)
    } catch {
        return ""
    }
}

function Resolve-EchConfigFromDns([string]$Domain) {
    try {
        $cleanDomain = Normalize-DomainOrHost $Domain
        $dohUrl = "https://dns.google/resolve?name=$cleanDomain&type=HTTPS"
        $resp = Invoke-SafeRestMethod -Uri $dohUrl -TimeoutSec 8
        if ($resp -and $resp.Answer) {
            foreach ($ans in $resp.Answer) {
                if ($ans.type -eq 65 -and $ans.data -match 'ech=([A-Za-z0-9+/=]+)') {
                    return $Matches[1]
                }
            }
        }
    } catch {}
    return $null
}

function Parse-QueryStringPreservingPlus([string]$RawQuery) {
    $map = @{}
    if ([string]::IsNullOrWhiteSpace($RawQuery)) { return $map }
    $q = $RawQuery.TrimStart('?')
    foreach ($pair in ($q -split '&')) {
        if ([string]::IsNullOrWhiteSpace($pair)) { continue }
        $idx = $pair.IndexOf('=')
        if ($idx -ge 0) {
            $k = [Uri]::UnescapeDataString($pair.Substring(0, $idx)).ToLowerInvariant()
            $v = [Uri]::UnescapeDataString($pair.Substring($idx + 1))
            $map[$k] = $v
        } else {
            $k = [Uri]::UnescapeDataString($pair).ToLowerInvariant()
            $map[$k] = ""
        }
    }
    return $map
}

function Convert-VlessUriToOutbound {
    param(
        [Parameter(Mandatory = $true)][string]$UriString,
        [Parameter(Mandatory = $true)][string]$Tag
    )

    $raw = $UriString.Trim()
    if ($raw -notmatch '^vless://([^@]+)@(\[[^\]]+\]|[^:/?#]+):(\d+)(?:/[^?#]*)?(\?[^#]*)?(?:#(.*))?$') {
        throw "Invalid vless:// URI syntax."
    }

    $uuid      = [Uri]::UnescapeDataString($Matches[1]).Trim()
    $server    = Normalize-DomainOrHost $Matches[2]
    $port      = [int]$Matches[3]
    $rawQuery  = $Matches[4]
    $fragment  = if ($Matches[5]) { [Uri]::UnescapeDataString($Matches[5]).Trim() } else { "" }

    if ([string]::IsNullOrWhiteSpace($uuid) -or [string]::IsNullOrWhiteSpace($server) -or $port -lt 1 -or $port -gt 65535) {
        throw "Invalid UUID, host, or port in vless:// URI."
    }

    $q = Parse-QueryStringPreservingPlus $rawQuery
    $netType  = if ($q.ContainsKey("type") -and $q["type"]) { $q["type"].ToLowerInvariant() } else { "tcp" }
    if ($netType -eq "raw") { $netType = "tcp" }
    $security = if ($q.ContainsKey("security") -and $q["security"]) { $q["security"].ToLowerInvariant() } else { "none" }
    $flow     = if ($q.ContainsKey("flow")) { $q["flow"].Trim() } else { "" }
    if ($flow -eq "xtls-rprx-vision-udp443") { $flow = "xtls-rprx-vision" }

    $outbound = [ordered]@{
        type            = "vless"
        tag             = $Tag
        server          = $server
        server_port     = $port
        uuid            = $uuid
        packet_encoding = "xudp"
    }

    if ($flow -and ($netType -eq "tcp") -and ($security -in @("tls", "reality"))) {
        $outbound["flow"] = $flow
    }

    switch ($netType) {
        "tcp" { }
        "ws" {
            $wsPath = if ($q.ContainsKey("path") -and $q["path"]) { $q["path"] } else { "/" }
            $maxEarlyData = 0
            $earlyDataHeader = ""
            if ($wsPath -match '^(.*?)([?&]ed=(\d+))(.*)$') {
                $maxEarlyData = [int]$Matches[3]
                $wsPath = ($Matches[1] + $Matches[4]) -replace '\?&', '?'
                $wsPath = $wsPath.TrimEnd('?', '&')
                if (-not $wsPath) { $wsPath = "/" }
            }
            if ($q.ContainsKey("ed") -and ($q["ed"] -match '^\d+$')) {
                $maxEarlyData = [int]$q["ed"]
            }
            if ($q.ContainsKey("eh") -and $q["eh"]) {
                $earlyDataHeader = $q["eh"]
            } elseif ($maxEarlyData -gt 0) {
                $earlyDataHeader = "Sec-WebSocket-Protocol"
            }

            $transport = [ordered]@{
                type = "ws"
                path = $wsPath
            }
            $wsHost = if ($q.ContainsKey("host") -and $q["host"]) { $q["host"] } elseif ($q.ContainsKey("sni") -and $q["sni"]) { $q["sni"] } else { "" }
            if ($wsHost) {
                $transport["headers"] = [ordered]@{ Host = $wsHost }
            }
            if ($maxEarlyData -gt 0) {
                $transport["max_early_data"] = $maxEarlyData
                $transport["early_data_header_name"] = $earlyDataHeader
            }
            $outbound["transport"] = $transport
        }
        "grpc" {
            $svcName = if ($q.ContainsKey("servicename") -and $q["servicename"]) { $q["servicename"] } elseif ($q.ContainsKey("path") -and $q["path"]) { $q["path"].TrimStart('/') } else { "" }
            $transport = [ordered]@{ type = "grpc" }
            if ($svcName) { $transport["service_name"] = $svcName }
            $outbound["transport"] = $transport
        }
        { $_ -in @("http", "h2") } {
            $httpPath = if ($q.ContainsKey("path") -and $q["path"]) { $q["path"] } else { "/" }
            $transport = [ordered]@{
                type = "http"
                path = $httpPath
            }
            if ($q.ContainsKey("host") -and $q["host"]) {
                $transport["host"] = @($q["host"] -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            }
            $outbound["transport"] = $transport
        }
        "httpupgrade" {
            $huPath = if ($q.ContainsKey("path") -and $q["path"]) { $q["path"] } else { "/" }
            $transport = [ordered]@{
                type = "httpupgrade"
                path = $huPath
            }
            if ($q.ContainsKey("host") -and $q["host"]) {
                $transport["host"] = $q["host"]
            }
            $outbound["transport"] = $transport
        }
        default {
            throw "Unsupported VLESS transport type '$netType'."
        }
    }

    if ($security -in @("tls", "reality")) {
        $sni = if ($q.ContainsKey("sni") -and $q["sni"]) {
            Normalize-DomainOrHost $q["sni"]
        } elseif ($q.ContainsKey("host") -and $q["host"]) {
            Normalize-DomainOrHost (($q["host"] -split ',')[0])
        } else {
            $server
        }

        $fp = if ($q.ContainsKey("fp") -and $q["fp"]) { $q["fp"].ToLowerInvariant() } else { "chrome" }
        $tls = [ordered]@{
            enabled     = $true
            server_name = $sni
            min_version = "1.3"
        }

        if ($q.ContainsKey("alpn") -and $q["alpn"]) {
            $alpnList = @($q["alpn"] -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            if ($alpnList.Count -gt 0) { $tls["alpn"] = $alpnList }
        }

        if ($fp -and $fp -ne "none") {
            $tls["utls"] = [ordered]@{
                enabled     = $true
                fingerprint = $fp
            }
        }

        if ($security -eq "reality") {
            $pbk = if ($q.ContainsKey("pbk")) { $q["pbk"].Trim() } else { "" }
            $sid = if ($q.ContainsKey("sid")) { $q["sid"].Trim() } else { "" }
            if ([string]::IsNullOrWhiteSpace($pbk)) {
                throw "VLESS Reality link is missing required 'pbk' (public key) parameter."
            }
            $tls["insecure"] = $false
            $tls["reality"] = [ordered]@{
                enabled    = $true
                public_key = $pbk
                short_id   = $sid
            }
        } else {
            $wantsInsecure = $false
            if ($q.ContainsKey("allowinsecure") -and ($q["allowinsecure"] -in @("1", "true", "yes"))) { $wantsInsecure = $true }
            if ($q.ContainsKey("insecure") -and ($q["insecure"] -in @("1", "true", "yes"))) { $wantsInsecure = $true }
            if ($wantsInsecure) {
                if ($AllowInsecureTls) {
                    Write-Warn "Security notice: allowInsecure enabled on '$Tag' via explicit -AllowInsecureTls flag."
                    $tls["insecure"] = $true
                } else {
                    Write-Warn "Security hardening: Ignored allowInsecure=1 on '$Tag' (pass -AllowInsecureTls to override)."
                    $tls["insecure"] = $false
                }
            } else {
                $tls["insecure"] = $false
            }
        }

        if ($q.ContainsKey("ech") -and -not [string]::IsNullOrWhiteSpace($q["ech"])) {
            $echVal = $q["ech"].Trim()
            $echConfigB64 = $null
            if ($echVal -in @("1", "true", "yes")) {
                $echConfigB64 = Resolve-EchConfigFromDns -Domain $sni
            } elseif ($echVal.Length -gt 16) {
                $echConfigB64 = $echVal
            }
            if ($echConfigB64) {
                $tls["ech"] = [ordered]@{
                    enabled = $true
                    config  = @("-----BEGIN ECH CONFIGS-----", $echConfigB64, "-----END ECH CONFIGS-----")
                }
            }
        }

        $outbound["tls"] = $tls

        # Enable padded h2mux on non-Vision TCP/WS/HTTPUpgrade nodes to mask packet lengths
        if (-not $flow -and ($netType -in @("tcp", "ws", "httpupgrade"))) {
            $outbound["multiplex"] = [ordered]@{
                enabled         = $true
                protocol        = "h2mux"
                max_connections = 4
                min_streams     = 4
                padding         = $true
            }
        }
    }

    return [pscustomobject]@{
        Outbound = $outbound
        Server   = $server
        Remark   = if ($fragment) { $fragment } else { $Tag }
    }
}

function Extract-VlessLinksFromText([string]$RawText) {
    if ([string]::IsNullOrWhiteSpace($RawText)) { return @() }
    $trimmed = $RawText.Trim()

    if ($trimmed -notmatch '(?i)vless://') {
        $decoded = Decode-UrlSafeBase64 $trimmed
        if ($decoded -match '(?i)vless://') {
            $trimmed = $decoded
        }
    }

    $links = @()
    $matches = [regex]::Matches($trimmed, '(?i)vless://[^\s"'',;<>]+')
    foreach ($m in $matches) {
        $links += $m.Value.Trim()
    }
    return $links
}

function Build-SingBoxConfigFromVless([string[]]$VlessLinks) {
    if (-not $VlessLinks -or $VlessLinks.Count -eq 0) {
        throw "No valid vless:// links found to generate config.json."
    }

    $nodeOutbounds = @()
    $nodeTags      = @()
    $proxyDomains  = @()
    $usedTags      = @{}

    for ($i = 0; $i -lt $VlessLinks.Count; $i++) {
        $baseTag = if ($VlessLinks.Count -eq 1) { "proxy" } else { "vless-$($i + 1)" }
        $parsed  = Convert-VlessUriToOutbound -UriString $VlessLinks[$i] -Tag $baseTag

        if ($VlessLinks.Count -gt 1 -and -not [string]::IsNullOrWhiteSpace($parsed.Remark)) {
            $cleanRemark = ($parsed.Remark -replace '[^\w\-\.\(\)\[\] ]', '').Trim()
            if ($cleanRemark.Length -gt 36) { $cleanRemark = $cleanRemark.Substring(0, 36).Trim() }
            if ($cleanRemark -and ($cleanRemark -notin @("proxy", "auto", "direct", "block"))) {
                $candidateTag = $cleanRemark
                $suffix = 2
                while ($usedTags.ContainsKey($candidateTag.ToLowerInvariant())) {
                    $candidateTag = "$cleanRemark ($suffix)"
                    $suffix++
                }
                $parsed.Outbound["tag"] = $candidateTag
            }
        }

        $finalTag = $parsed.Outbound["tag"]
        $usedTags[$finalTag.ToLowerInvariant()] = $true
        $nodeOutbounds += $parsed.Outbound
        $nodeTags      += $finalTag

        $ipTest = $null
        if (-not [System.Net.IPAddress]::TryParse($parsed.Server, [ref]$ipTest)) {
            if ($proxyDomains -notcontains $parsed.Server) {
                $proxyDomains += $parsed.Server
            }
        }
    }

    $outbounds = @()
    if ($nodeOutbounds.Count -gt 1) {
        $selectorTags = @("auto") + $nodeTags
        $outbounds += [ordered]@{
            type      = "selector"
            tag       = "proxy"
            outbounds = $selectorTags
            default   = "auto"
        }
        $outbounds += [ordered]@{
            type      = "urltest"
            tag       = "auto"
            outbounds = $nodeTags
            url       = "https://www.gstatic.com/generate_204"
            interval  = "3m"
            tolerance = 50
        }
    }
    $outbounds += $nodeOutbounds
    $outbounds += [ordered]@{
        type = "direct"
        tag  = "direct"
    }

    $bypass = Get-BypassConfig
    $lists  = Build-BypassRuleLists $bypass

    # Pure IP-addressed DoH (TLS 1.3 + uTLS Chrome, zero UDP bootstrap, EDNS0 client_subnet stripped)
    $dnsRules = @(
        [ordered]@{
            query_type = @("HTTPS")
            action     = "reject"
        }
    )
    if ($proxyDomains.Count -gt 0) {
        $dnsRules += [ordered]@{
            action = "route"
            domain = @($proxyDomains)
            server = "direct_dns"
        }
    }
    if ($lists.HasDomains) {
        $domDns = [ordered]@{
            action = "route"
            server = "direct_dns"
        }
        if ($lists.ExactDomains.Count -gt 0)  { $domDns["domain"]        = @($lists.ExactDomains) }
        if ($lists.SuffixDomains.Count -gt 0) { $domDns["domain_suffix"] = @($lists.SuffixDomains) }
        $dnsRules += $domDns
    }
    if ($lists.HasApps) {
        $appDns = [ordered]@{
            action = "route"
            server = "direct_dns"
        }
        if ($lists.ProcNames.Count -gt 0) { $appDns["process_name"] = @($lists.ProcNames) }
        if ($lists.ProcPaths.Count -gt 0) { $appDns["process_path"] = @($lists.ProcPaths) }
        $dnsRules += $appDns
    }

    $routeRules = @(
        [ordered]@{
            action  = "sniff"
            timeout = "500ms"
        },
        [ordered]@{
            network = @("udp")
            port    = @(135, 137, 138, 139, 443, 5353)
            action  = "reject"
        },
        [ordered]@{
            ip_cidr = @("224.0.0.0/3", "ff00::/8")
            action  = "reject"
        },
        [ordered]@{
            ip_cidr = @("172.18.0.1/32", "fdfe:dcba:9876::1/128")
            action  = "reject"
            method  = "drop"
        },
        [ordered]@{
            port         = @(53)
            action       = "hijack-dns"
            process_name = @("sing-box.exe")
        },
        [ordered]@{
            outbound     = "direct"
            process_name = @("sing-box.exe")
        },
        [ordered]@{
            port   = @(853)
            action = "reject"
            method = "drop"
        },
        [ordered]@{
            ip_cidr = @(
                "1.1.1.1/32", "1.0.0.1/32",
                "8.8.8.8/32", "8.8.4.4/32",
                "9.9.9.9/32", "149.112.112.112/32",
                "2606:4700:4700::1111/128", "2606:4700:4700::1001/128",
                "2001:4860:4860::8888/128", "2001:4860:4860::8844/128",
                "2620:fe::fe/128", "2620:fe::9/128"
            )
            port    = @(53, 443, 853)
            action  = "reject"
            method  = "drop"
        },
        [ordered]@{
            type   = "logical"
            mode   = "or"
            rules  = @(
                [ordered]@{ port     = @(53) },
                [ordered]@{ protocol = @("dns") }
            )
            action = "hijack-dns"
        },
        [ordered]@{
            outbound      = "direct"
            ip_is_private = $true
        }
    )

    if ($lists.HasDomains) {
        $domRoute = [ordered]@{ outbound = "direct" }
        if ($lists.ExactDomains.Count -gt 0)  { $domRoute["domain"]        = @($lists.ExactDomains) }
        if ($lists.SuffixDomains.Count -gt 0) { $domRoute["domain_suffix"] = @($lists.SuffixDomains) }
        $routeRules += $domRoute
    }
    if ($lists.HasApps) {
        $appRoute = [ordered]@{ outbound = "direct" }
        if ($lists.ProcNames.Count -gt 0) { $appRoute["process_name"] = @($lists.ProcNames) }
        if ($lists.ProcPaths.Count -gt 0) { $appRoute["process_path"] = @($lists.ProcPaths) }
        $routeRules += $appRoute
    }

    $configObj = [ordered]@{
        log = [ordered]@{
            level     = "warn"
            timestamp = $true
        }
        dns = [ordered]@{
            servers = @(
                [ordered]@{
                    type   = "https"
                    tag    = "direct_dns"
                    server = "1.1.1.1"
                    path   = "/dns-query"
                    tls    = [ordered]@{
                        enabled     = $true
                        server_name = "cloudflare-dns.com"
                        min_version = "1.3"
                        utls        = [ordered]@{
                            enabled     = $true
                            fingerprint = "chrome"
                        }
                    }
                },
                [ordered]@{
                    type   = "https"
                    tag    = "direct_dns_backup"
                    server = "1.0.0.1"
                    path   = "/dns-query"
                    tls    = [ordered]@{
                        enabled     = $true
                        server_name = "cloudflare-dns.com"
                        min_version = "1.3"
                        utls        = [ordered]@{
                            enabled     = $true
                            fingerprint = "chrome"
                        }
                    }
                },
                [ordered]@{
                    type   = "https"
                    tag    = "remote_dns"
                    server = "8.8.8.8"
                    path   = "/dns-query"
                    detour = "proxy"
                    tls    = [ordered]@{
                        enabled     = $true
                        server_name = "dns.google"
                        min_version = "1.3"
                        utls        = [ordered]@{
                            enabled     = $true
                            fingerprint = "chrome"
                        }
                    }
                },
                [ordered]@{
                    type   = "https"
                    tag    = "remote_dns_backup"
                    server = "8.8.4.4"
                    path   = "/dns-query"
                    detour = "proxy"
                    tls    = [ordered]@{
                        enabled     = $true
                        server_name = "dns.google"
                        min_version = "1.3"
                        utls        = [ordered]@{
                            enabled     = $true
                            fingerprint = "chrome"
                        }
                    }
                }
            )
            rules           = $dnsRules
            final           = "remote_dns"
            strategy        = "prefer_ipv4"
            client_subnet   = "0.0.0.0/0"
            reverse_mapping = $true
        }
        inbounds = @(
            [ordered]@{
                type                     = "tun"
                tag                      = "singbox_tun"
                interface_name           = "singbox_tun"
                address                  = @("172.18.0.1/30", "fdfe:dcba:9876::1/126")
                auto_route               = $true
                strict_route             = $true
                endpoint_independent_nat = $true
            }
        )
        outbounds = $outbounds
        route = [ordered]@{
            auto_detect_interface   = $true
            find_process            = $true
            default_domain_resolver = "direct_dns"
            rules                   = $routeRules
            final                   = "proxy"
        }
    }

    return ($configObj | ConvertTo-Json -Depth 12)
}

# ==============================================================================
# Manager Script Lifecycle: CLI Shim, Metadata, Multi-Source Update & Hot-Reload
# ==============================================================================

function Get-ScriptVersionFromFile([string]$FilePath) {
    if (-not (Test-Path $FilePath)) { return $null }
    try {
        $head = (Get-Content -Path $FilePath -TotalCount 65 -ErrorAction SilentlyContinue) -join "`n"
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

    $rawText = (Get-Content -Path $StagedPath -Raw -Encoding UTF8).TrimStart([char]0xFEFF)
    if ($rawText -match "(?i)^\s*(<!DOCTYPE|<html|\{)") {
        throw "Remote source returned non-PowerShell content (HTML/JSON) instead of install.ps1."
    }
    $normalizedText = ($rawText -replace "`r?`n", "`r`n")
    [System.IO.File]::WriteAllText($StagedPath, $normalizedText, (New-Object System.Text.UTF8Encoding($false)))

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

        $rawPinnedUrl = "https://raw.githubusercontent.com/$($spec.Owner)/$($spec.Repo)/$targetRef/$($spec.Path)"
        try {
            $null = Invoke-SafeWebRequest -Uri $rawPinnedUrl -OutFile $staged -TimeoutSec 15
            return (Install-StagedManagerScript -StagedPath $staged -CommitSha $commitSha -SourceLabel "raw.githubusercontent.com")
        } catch {
            $errors += "raw.githubusercontent.com: $_"
            if (Test-Path $staged) { Remove-Item $staged -Force -ErrorAction SilentlyContinue }
        }

        $ghWebRawUrl = "https://github.com/$($spec.Owner)/$($spec.Repo)/raw/$targetRef/$($spec.Path)"
        try {
            $null = Invoke-SafeWebRequest -Uri $ghWebRawUrl -OutFile $staged -TimeoutSec 15
            return (Install-StagedManagerScript -StagedPath $staged -CommitSha $commitSha -SourceLabel "github.com/raw")
        } catch {
            $errors += "github.com/raw: $_"
            if (Test-Path $staged) { Remove-Item $staged -Force -ErrorAction SilentlyContinue }
        }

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
    if ($AllowInsecureTls)                      { $reloadArgs += "-AllowInsecureTls" }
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
        if ($cfgObj.dns -and $cfgObj.dns.servers) {
            foreach ($srv in $cfgObj.dns.servers) {
                if ($srv.type -eq "udp") {
                    Write-Warn "Security notice: DNS server '$($srv.tag)' uses plaintext UDP ($($srv.server))."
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
        throw "Security error: Plaintext HTTP URLs are blocked. Use HTTPS, a local file path, or vless:// link(s)."
    } elseif ($trimmedInput -match "(?i)^vless://") {
        $vlessLinks = Extract-VlessLinksFromText $trimmedInput
        Write-Info "Compiling $($vlessLinks.Count) vless:// link(s) into hardened TUN + pure IP-DoH config.json..."
        $compiledJson = Build-SingBoxConfigFromVless -VlessLinks $vlessLinks
        [System.IO.File]::WriteAllText($stagedConfig, $compiledJson, (New-Object System.Text.UTF8Encoding($false)))
    } elseif (Test-ValidHttpsUri $trimmedInput) {
        Write-Info "Downloading config or subscription over HTTPS..."
        $rawDownload = Join-Path $TempDir "download.staged.raw"
        $null = Invoke-SafeWebRequest -Uri $trimmedInput -OutFile $rawDownload -Headers @{ "User-Agent" = "sing-box" } -TimeoutSec 20
        $rawBody = (Get-Content -Path $rawDownload -Raw -Encoding UTF8 -ErrorAction SilentlyContinue).TrimStart([char]0xFEFF)
        if ($rawBody -match "(?i)^\s*(<!DOCTYPE|<html)") {
            throw "Remote URL returned an HTML webpage instead of a JSON config or vless:// subscription."
        }
        if ($rawBody -match "^\s*\{") {
            [System.IO.File]::WriteAllText($stagedConfig, $rawBody, (New-Object System.Text.UTF8Encoding($false)))
            Apply-BypassRulesToConfigFile -ConfigFilePath $stagedConfig
        } else {
            $vlessLinks = Extract-VlessLinksFromText $rawBody
            if ($vlessLinks.Count -eq 0) {
                throw "Remote URL did not return valid sing-box JSON or any vless:// links."
            }
            Write-Info "Decoded $($vlessLinks.Count) vless:// node(s) from subscription URL; compiling hardened config.json..."
            $compiledJson = Build-SingBoxConfigFromVless -VlessLinks $vlessLinks
            [System.IO.File]::WriteAllText($stagedConfig, $compiledJson, (New-Object System.Text.UTF8Encoding($false)))
        }
        $isRemote = $true
    } elseif (Test-Path $trimmedInput) {
        $fileBody = (Get-Content -Path $trimmedInput -Raw -Encoding UTF8 -ErrorAction SilentlyContinue).TrimStart([char]0xFEFF)
        if ($fileBody -match "^\s*\{") {
            Copy-Item -Path $trimmedInput -Destination $stagedConfig -Force
            Apply-BypassRulesToConfigFile -ConfigFilePath $stagedConfig
        } else {
            $vlessLinks = Extract-VlessLinksFromText $fileBody
            if ($vlessLinks.Count -eq 0) {
                throw "File '$trimmedInput' is neither valid JSON nor a vless:// link list."
            }
            Write-Info "Compiled $($vlessLinks.Count) vless:// link(s) from $trimmedInput into hardened config.json..."
            $compiledJson = Build-SingBoxConfigFromVless -VlessLinks $vlessLinks
            [System.IO.File]::WriteAllText($stagedConfig, $compiledJson, (New-Object System.Text.UTF8Encoding($false)))
        }
    } else {
        throw "Config source not found (expected existing file path, valid https:// URL, or vless:// link)."
    }

    Test-SingBoxConfigFile $stagedConfig

    if (Test-Path $TargetConfig) {
        Copy-Item -Path $TargetConfig -Destination $BackupConfig -Force
        Protect-SensitiveFile $BackupConfig
        Write-Info "Backed up previous config to $BackupConfig"
    }
    Move-Item -Path $stagedConfig -Destination $TargetConfig -Force
    Protect-SensitiveFile $TargetConfig
    Clear-WindowsDnsCacheQuietly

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

    $existingRule = Get-NetFirewallRule -DisplayName "sing-box Core" -ErrorAction SilentlyContinue
    if ($existingRule) {
        Set-NetFirewallRule -DisplayName "sing-box Core" -Program $ExePath -Profile Private,Domain -Action Allow | Out-Null
    } else {
        New-NetFirewallRule -DisplayName "sing-box Core" -Direction Inbound -Program $ExePath -Action Allow -Profile Private,Domain | Out-Null
    }
    Write-Ok "Scheduled Task '$ServiceName' registered."
}

function Rotate-LogIfNeeded {
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
    Protect-SensitiveFile $LogDir
    if (Test-Path $LogFile) {
        $size = (Get-Item $LogFile).Length
        if ($size -gt 10485760) {
            $oldLog = "$LogFile.old"
            Move-Item -Path $LogFile -Destination $oldLog -Force -ErrorAction SilentlyContinue
            Protect-SensitiveFile $oldLog
        }
    }
}

function Stop-RunnerCleanly {
    $task = Get-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue
    if ($task -and $task.State -eq "Running") {
        Stop-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue
    }

    $deadline = (Get-Date).AddSeconds(3)
    while ((Get-Date) -lt $deadline) {
        $running = Get-CimInstance Win32_Process -Filter "Name = 'sing-box.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.ExecutablePath -and $_.ExecutablePath.Equals($ExePath, [System.StringComparison]::OrdinalIgnoreCase) }
        if (-not $running) { break }
        Start-Sleep -Milliseconds 250
    }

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

    if ($task.State -eq "Disabled") {
        Enable-ScheduledTask -TaskName $ServiceName | Out-Null
    }
    Start-ScheduledTask -TaskName $ServiceName

    $state = "Stopped"
    for ($i = 0; $i -lt 5; $i++) {
        Start-Sleep -Milliseconds 500
        $state = Get-RunnerState
    }

    if (Test-Path $LogFile) {
        Protect-SensitiveFile $LogFile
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
                Uri             = "https://www.cloudflare.com/cdn-cgi/trace"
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
            Write-Warn "$($t.Label) -> Check failed: $(Remove-SensitiveTokensFromText "$_")"
        }
    }
}

function Invoke-ConfigRefresh {
    $savedUrl = Get-SavedConfigSourceUrl
    if (-not $savedUrl) {
        throw "No remote HTTPS config or subscription URL saved. Install or import from an HTTPS URL first."
    }
    Write-Info "Refreshing config.json from saved HTTPS URL..."
    Stage-And-InstallConfig $savedUrl
    Stop-RunnerCleanly
    Start-And-VerifyRunner
}

function Invoke-VlessImportInteractive {
    Write-Host ""
    Write-Host "Paste one or more vless:// links (or an https:// Base64 subscription URL)." -ForegroundColor Cyan
    Write-Host "Press Enter on an empty line when finished:" -ForegroundColor DarkGray

    $lines = @()
    while ($true) {
        $line = Read-Host
        if ([string]::IsNullOrWhiteSpace($line)) {
            if ($lines.Count -gt 0) { break }
            Write-Info "Import cancelled."
            return
        }
        $lines += $line.Trim().Trim('"')
    }

    $joinedInput = $lines -join "`n"
    if (-not (Test-Path $ExePath)) {
        Write-Info "sing-box core is not installed yet; installing core and registering task..."
        $selectedChan = Resolve-ChannelInteractive
        $null = Invoke-Action -SelectedAction "install" -SelectedConfig $joinedInput -SelectedChannel $selectedChan
    } else {
        Stage-And-InstallConfig $joinedInput
        if (Get-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue) {
            Stop-RunnerCleanly
            Start-And-VerifyRunner
        } else {
            Register-SingBoxTask
            $null = Sync-LocalScriptToInstallDir
            Start-And-VerifyRunner
        }
    }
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
        $inputPath = Read-Host "Enter config.json path, HTTPS URL, or vless:// link [Press Enter for: $detected]"
        if ([string]::IsNullOrWhiteSpace($inputPath)) { return $detected }
        return $inputPath.Trim('"')
    } else {
        $inputPath = Read-Host "Enter config.json path, HTTPS URL, or vless:// link (blank for binaries only)"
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
            Protect-SensitiveFile $LogDir

            if (($BypassDomains -and $BypassDomains.Count -gt 0) -or ($BypassApps -and $BypassApps.Count -gt 0)) {
                $null = Add-BypassEntries -DomainsToAdd $BypassDomains -AppsToAdd $BypassApps
            }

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
                Write-Warn "No config.json supplied. Place it at $TargetConfig or import a vless:// link."
            }
        }

        "import-vless" {
            if ($VlessUrl) {
                Write-Warn "Security notice: Passing vless:// links via -VlessUrl records the URI in PowerShell command history. Prefer interactive [2] or a file path."
            }
            $importSource = if ($VlessUrl) { $VlessUrl } else { $SelectedConfig }
            if ([string]::IsNullOrWhiteSpace($importSource)) {
                throw "Provide -VlessUrl or -ConfigPath with a vless:// link or Base64 subscription URL."
            }
            if (($BypassDomains -and $BypassDomains.Count -gt 0) -or ($BypassApps -and $BypassApps.Count -gt 0)) {
                $null = Add-BypassEntries -DomainsToAdd $BypassDomains -AppsToAdd $BypassApps
            }
            if (-not (Test-Path $ExePath)) {
                Invoke-Action -SelectedAction "install" -SelectedConfig $importSource -SelectedChannel $SelectedChannel | Out-Null
                return
            }
            Stage-And-InstallConfig $importSource
            if (-not (Get-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue)) {
                Register-SingBoxTask
                $null = Sync-LocalScriptToInstallDir
            } else {
                Stop-RunnerCleanly
            }
            Start-And-VerifyRunner
        }

        "add-bypass" {
            if ((-not $BypassDomains -or $BypassDomains.Count -eq 0) -and (-not $BypassApps -or $BypassApps.Count -eq 0)) {
                throw "Specify -BypassDomains and/or -BypassApps to add."
            }
            $res = Add-BypassEntries -DomainsToAdd $BypassDomains -AppsToAdd $BypassApps
            Write-Ok "Saved bypass rules ($($res.Current.Domains.Count) domain(s), $($res.Current.Apps.Count) app(s))."
            if (Test-Path $TargetConfig) {
                Apply-BypassRulesToConfigFile -ConfigFilePath $TargetConfig -PreviousBypass $res.Previous -InPlaceLiveReload
            }
            Show-BypassSummary
        }

        "remove-bypass" {
            if ((-not $BypassDomains -or $BypassDomains.Count -eq 0) -and (-not $BypassApps -or $BypassApps.Count -eq 0)) {
                throw "Specify -BypassDomains and/or -BypassApps to remove."
            }
            $res = Remove-BypassEntries -DomainsToRemove $BypassDomains -AppsToRemove $BypassApps
            Write-Ok "Updated bypass rules ($($res.Current.Domains.Count) domain(s), $($res.Current.Apps.Count) app(s) remaining)."
            if (Test-Path $TargetConfig) {
                Apply-BypassRulesToConfigFile -ConfigFilePath $TargetConfig -PreviousBypass $res.Previous -InPlaceLiveReload
            }
            Show-BypassSummary
        }

        "list-bypass" {
            Show-BypassSummary
        }

        "test-bypass" {
            Test-BypassDomainDiagnostic -CandidateDomains $BypassDomains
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
                Write-Host "[ERROR] $(Remove-SensitiveTokensFromText "$_")" -ForegroundColor Red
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
            $bypass = Get-BypassConfig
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
                Write-Host "  Proxy Bypass : $($bypass.Domains.Count) domain(s), $($bypass.Apps.Count) application(s)"
                Write-Host "  Auto-Update  : $autoUpd"
                Write-Host "  Auto-Restart : $autoRst"
                Write-Host "  Config       : $TargetConfig"
                if ($savedUrl) {
                    Write-Host "  Source URL   : $savedUrl"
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
        $cfgOrUrl = if ($VlessUrl) { $VlessUrl } else { $ConfigPath }
        $null = Invoke-Action -SelectedAction $Action -SelectedConfig $cfgOrUrl -SelectedChannel $chan
    } else {
        $null = Sync-LocalScriptToInstallDir

        while ($true) {
            try {
                Clear-Host
                $statusLabel = Get-RunnerState
                $ver = Get-InstalledSingBoxVersion
                $chan = Get-ReleaseChannel
                $sMeta = Get-ScriptMetadata
                $bypass = Get-BypassConfig
                $verSuffix = if ($ver) { " | Core: v$ver ($chan) | Script: v$($sMeta.version)" } else { " | Channel: $chan | Script: v$($sMeta.version)" }
                $updTask = Get-ScheduledTask -TaskName $UpdateTaskName -ErrorAction SilentlyContinue
                $autoLabel = if ($updTask) { "ON" } else { "OFF" }
                $rstTask = Get-ScheduledTask -TaskName $RestartTaskName -ErrorAction SilentlyContinue
                $restartLabel = if ($rstTask) { "ON" } else { "OFF" }
                $hasRemoteUrl = $null -ne (Get-SavedConfigSourceUrl)
                $bypassBadge = "$($bypass.Domains.Count) domains, $($bypass.Apps.Count) apps"

                Write-Host "==========================================================" -ForegroundColor Cyan
                Write-Host "   sing-box Windows Manager (Native Scheduled Task)       " -ForegroundColor Cyan
                Write-Host "   Status: $statusLabel$verSuffix" -ForegroundColor White
                Write-Host "==========================================================" -ForegroundColor Cyan
                Write-Host "  [1] Install / Reconfigure Background Task"
                Write-Host "  [2] Import vless:// Link(s) or Subscription URL"
                Write-Host "  [3] Update Manager Script & sing-box Core ($chan)"
                Write-Host "  [4] Switch Release Channel [Stable <-> Pre-Release]"
                Write-Host "  [5] Validate Config & Restart Task"
                Write-Host "  [6] Start / Stop Task"
                Write-Host "  [7] Edit config.json (with Auto-Validation)"
                if ($hasRemoteUrl) {
                    Write-Host "  [8] Refresh Config / Subscription from Saved HTTPS URL"
                } else {
                    Write-Host "  [8] Refresh Config / Subscription from Saved URL (none)" -ForegroundColor DarkGray
                }
                Write-Host "  [9] Manage Proxy Bypass ($bypassBadge)"
                Write-Host " [10] Rollback Previous Config / Core / Script Backup"
                Write-Host " [11] Test Proxy Connectivity & Exit IP"
                Write-Host " [12] Show Status & Details"
                Write-Host " [13] View Logs (Recent / Errors / Live Tail)"
                Write-Host " [14] Toggle Weekly Auto-Update [Currently: $autoLabel]"
                Write-Host " [15] Toggle 6-Hour Auto-Restart [Currently: $restartLabel]"
                Write-Host " [16] Uninstall & Clean Up"
                Write-Host "  [0] Exit"
                Write-Host "==========================================================" -ForegroundColor Cyan

                $choice = Read-Host "Select an option"
                switch ($choice) {
                    "1" {
                        $selectedChan = Resolve-ChannelInteractive
                        $cfg = Resolve-ConfigInteractive -ProvidedPath $(if ($VlessUrl) { $VlessUrl } else { $ConfigPath })
                        $null = Invoke-Action -SelectedAction "install" -SelectedConfig $cfg -SelectedChannel $selectedChan
                    }
                    "2" { Invoke-VlessImportInteractive }
                    "3" {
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
                    "4" { Switch-ChannelAndUpdate }
                    "5" { $null = Invoke-Action -SelectedAction "restart" -SelectedConfig "" }
                    "6" {
                        $state = Get-RunnerState
                        if ($state -eq "Not Installed") { Write-Warn "Task is not installed." }
                        elseif ($state -eq "Running") { $null = Invoke-Action -SelectedAction "stop" -SelectedConfig "" }
                        else { $null = Invoke-Action -SelectedAction "start" -SelectedConfig "" }
                    }
                    "7" { $null = Invoke-Action -SelectedAction "edit" -SelectedConfig "" }
                    "8" { Invoke-ConfigRefresh }
                    "9" { Manage-BypassInteractive }
                    "10" {
                        $rbResult = Invoke-RollbackInteractive
                        if ($rbResult -eq "script-reloaded") {
                            Restart-ManagerScript
                            return
                        }
                    }
                    "11" { Test-ProxyConnectivity }
                    "12" { $null = Invoke-Action -SelectedAction "status" -SelectedConfig "" }
                    "13" { Show-LogView }
                    "14" { Toggle-AutoUpdateTask }
                    "15" { Toggle-AutoRestartTask }
                    "16" {
                        $confirm = Read-Host "Type YES to completely remove sing-box"
                        if ($confirm -eq "YES") { $null = Invoke-Action -SelectedAction "uninstall" -SelectedConfig "" }
                    }
                    "0" { return }
                    default { Write-Warn "Invalid selection." }
                }
            } catch {
                Write-Host "[ERROR] $(Remove-SensitiveTokensFromText "$_")" -ForegroundColor Red
            }
            Write-Host ""
            Read-Host "Press Enter to continue"
        }
    }
}
catch {
    Write-Host "[FATAL ERROR] $(Remove-SensitiveTokensFromText "$_")" -ForegroundColor Red
    if (-not $Action) {
        Read-Host "Press Enter to close"
    }
}
finally {
    if (Test-Path $TempDir) {
        Remove-Item -Path $TempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}