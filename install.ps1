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
    [ValidateSet("", "install", "import-vless", "upgrade-config", "add-bypass", "remove-bypass", "list-bypass", "test-bypass", "update", "update-script", "update-core", "restart", "start", "stop", "status", "edit", "logs", "errors", "check-ip", "refresh-config", "rollback", "uninstall")]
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
    [ValidateSet("cloudflare", "quad9", "google", "local")]
    [string]$DirectDns = "local",

    [Parameter(Mandatory = $false)]
    [switch]$EnableIpv6,

    [Parameter(Mandatory = $false)]
    [switch]$EnableMux,

    [Parameter(Mandatory = $false)]
    [switch]$AllowInsecureTls,

    [Parameter(Mandatory = $false)]
    [string]$InstallDir = "$env:ProgramFiles\sing-box",

    [Parameter(Mandatory = $false)]
    [string]$ServiceName = "sing-box",

    [Parameter(Mandatory = $false)]
    [string]$ScriptUrl = "https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1",

    [Parameter(Mandatory = $false)]
    [switch]$PromptConfigUpgrade
)

$ScriptVersion       = "2.11.0"
$ConfigSchemaVersion = 3
$DefaultInstallDir  = "$env:ProgramFiles\sing-box"
$DefaultServiceName = "sing-box"
$DefaultScriptUrl   = "https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1"

$ErrorActionPreference = "Stop"
$ProgressPreference    = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

function Reset-DeadDefaultWebProxy {
    try {
        if ([System.Net.WebRequest]::DefaultWebProxy) {
            $probe = [System.Net.WebRequest]::DefaultWebProxy.GetProxy([Uri]"https://api.github.com")
            if ($probe -and ($probe.Host -in @("127.0.0.1", "localhost", "::1")) -and ($probe.Port -gt 0)) {
                $tcp = New-Object System.Net.Sockets.TcpClient
                $iar = $tcp.BeginConnect($probe.Host, $probe.Port, $null, $null)
                $ok  = $iar.AsyncWaitHandle.WaitOne(300, $false) -and $tcp.Connected
                $tcp.Close()
                if (-not $ok) { [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy }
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
    $flatDomains = @($BypassDomains | ForEach-Object { $_ -split '[,;\r\n]+' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $flatApps    = @($BypassApps    | ForEach-Object { $_ -split '[,;\r\n]+' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

    $fwd = [ordered]@{}
    if ($Action)                              { $fwd["Action"]           = $Action }
    if ($ConfigPath)                          { $fwd["ConfigPath"]       = $ConfigPath }
    if ($VlessUrl)                            { $fwd["VlessUrl"]         = $VlessUrl }
    if ($flatDomains.Count -gt 0)             { $fwd["BypassDomains"]    = $flatDomains }
    if ($flatApps.Count -gt 0)                { $fwd["BypassApps"]       = $flatApps }
    if ($PSBoundParameters.ContainsKey("DirectDns"))  { $fwd["DirectDns"]  = $DirectDns }
    if ($PSBoundParameters.ContainsKey("EnableIpv6")) { $fwd["EnableIpv6"] = [bool]$EnableIpv6 }
    if ($PSBoundParameters.ContainsKey("EnableMux"))  { $fwd["EnableMux"]  = [bool]$EnableMux }
    if ($AllowInsecureTls)                    { $fwd["AllowInsecureTls"] = $true }
    if ($InstallDir -ne $DefaultInstallDir)   { $fwd["InstallDir"]       = $InstallDir }
    if ($ServiceName -ne $DefaultServiceName) { $fwd["ServiceName"]      = $ServiceName }
    if ($ScriptUrl -ne $DefaultScriptUrl)     { $fwd["ScriptUrl"]        = $ScriptUrl }
    if ($PromptConfigUpgrade)                  { $fwd["PromptConfigUpgrade"] = $true }

    # One EncodedCommand path for both cases: no -File quoting pitfalls (trailing "\", arrays, -Switch:$false).
    $esc = { param($s) "$s".Replace("'", "''") }
    $parts = @()
    foreach ($k in $fwd.Keys) {
        $v = $fwd[$k]
        if ($v -is [bool])      { $parts += if ($v) { "-$k" } else { "-${k}:`$false" } }
        elseif ($v -is [array]) { $parts += "-$k @(" + (($v | ForEach-Object { "'$(& $esc $_)'" }) -join ",") + ")" }
        else                    { $parts += "-$k '$(& $esc $v)'" }
    }
    $cmd = if ($PSCommandPath -and (Test-Path $PSCommandPath)) {
        "& '$(& $esc $PSCommandPath)' $($parts -join ' ')"
    } elseif ($parts.Count -gt 0) {
        "& ([scriptblock]::Create((irm '$(& $esc $ScriptUrl)').TrimStart([char]0xFEFF))) $($parts -join ' ')"
    } else {
        "(irm '$(& $esc $ScriptUrl)').TrimStart([char]0xFEFF) | iex"
    }
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
    return
}

$TempDir          = Join-Path $env:TEMP ("singbox-setup-" + [System.IO.Path]::GetRandomFileName())
$LogDir           = Join-Path $InstallDir "logs"
$LogFile          = Join-Path $LogDir "sing-box.log"
$ExePath          = Join-Path $InstallDir "sing-box.exe"
$BackupExe        = Join-Path $InstallDir "sing-box.exe.bak"
$CronetDll        = Join-Path $InstallDir "libcronet.dll"
$BackupCronetDll  = Join-Path $InstallDir "libcronet.dll.bak"
$LegacyNssmExe    = Join-Path $InstallDir "nssm.exe"
$TargetConfig     = Join-Path $InstallDir "config.json"
$BackupConfig     = Join-Path $InstallDir "config.json.bak"
$ConfigSourceFile = Join-Path $InstallDir "config-source.txt"
$BypassStoreFile  = Join-Path $InstallDir "bypass.json"
$LocalScript      = Join-Path $InstallDir "install.ps1"
$BackupScript     = Join-Path $InstallDir "install.ps1.bak"
$ScriptMetaFile   = Join-Path $InstallDir "script-meta.json"
$OptionsFile      = Join-Path $InstallDir "options.json"

# Restore build options chosen earlier, so later runs without flags do not silently revert them.
# Explicit parameters always win. Older installs without options.json are inferred from config.json.
$saved = $null
try {
    if (Test-Path $OptionsFile) {
        $saved = Get-Content -Path $OptionsFile -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    } elseif (Test-Path $TargetConfig) {
        $old = Get-Content -Path $TargetConfig -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        $dnsIp = "$(($old.dns.servers | Where-Object { $_.tag -eq 'direct_dns' } | Select-Object -First 1).server)"
        $saved = [pscustomobject]@{
            directDns  = switch ($dnsIp) { "1.1.1.1" { "cloudflare" } "8.8.8.8" { "google" } "9.9.9.9" { "quad9" } default { "local" } }
            enableIpv6 = [bool](@($old.inbounds | Where-Object { $_.type -eq "tun" } | ForEach-Object { $_.address }) -match ':')
            enableMux  = [bool]($old.outbounds | Where-Object { $_.multiplex.enabled })
        }
    }
} catch {
    Write-Host "[WARN]  Could not read saved options: $_" -ForegroundColor Yellow
}
if ($saved) {
    if (-not $PSBoundParameters.ContainsKey("DirectDns") -and ($saved.directDns -in @("cloudflare", "quad9", "google", "local"))) { $DirectDns = $saved.directDns }
    if (-not $PSBoundParameters.ContainsKey("EnableIpv6")) { $EnableIpv6 = [switch][bool]$saved.enableIpv6 }
    if (-not $PSBoundParameters.ContainsKey("EnableMux"))  { $EnableMux  = [switch][bool]$saved.enableMux }
}

function Write-Info([string]$msg) { Write-Host "[INFO]  $msg" -ForegroundColor Cyan }
function Write-Ok([string]$msg)   { Write-Host "[OK]    $msg" -ForegroundColor Green }
function Write-Warn([string]$msg) { Write-Host "[WARN]  $msg" -ForegroundColor Yellow }

function Remove-SensitiveTokensFromText([string]$Text) {
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $s = [regex]::Replace($Text, '(?i)(vless://)([^@\s]+)@', '$1[REDACTED]@')
    return [regex]::Replace($s, '(?i)([?&](?:pbk|sid|password|secret|token|key|uuid)=)([^&\s#]+)', '$1[REDACTED]')
}

function Invoke-CurlFallback {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [string]$OutFile = "",
        [hashtable]$Headers = @{ "User-Agent" = "sing-box-installer" },
        [int]$TimeoutSec = 20
    )
    $curlCmd = Get-Command "curl.exe" -ErrorAction SilentlyContinue
    if (-not $curlCmd) { throw "curl.exe is not available for IPv4 fallback." }

    $targetFile  = if ($OutFile) { $OutFile } else { Join-Path $env:TEMP ("singbox-curl-" + [System.IO.Path]::GetRandomFileName()) }
    $curlCfgFile = Join-Path $env:TEMP ("singbox-curlcfg-" + [System.IO.Path]::GetRandomFileName())

    $cfgLines = @(
        "url = `"$($Uri.Replace('\', '\\').Replace('"', '\"'))`""
        "output = `"$($targetFile.Replace('\', '\\').Replace('"', '\"'))`""
        "connect-timeout = 10"
        "max-time = $TimeoutSec"
    )
    foreach ($k in $Headers.Keys) {
        $cfgLines += "header = `"$("${k}: $($Headers[$k])".Replace('\', '\\').Replace('"', '\"'))`""
    }
    [System.IO.File]::WriteAllLines($curlCfgFile, $cfgLines, (New-Object System.Text.UTF8Encoding($false)))

    try {
        $errOut = ""
        $code   = 1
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
                if ($OutFile) { return $true }
                return (Get-Content -Path $targetFile -Raw -Encoding UTF8)
            }
        }
        throw "curl.exe failed to download remote resource (exit code $code): $($errOut -join ' ')"
    } finally {
        Remove-Item -Path $curlCfgFile -Force -ErrorAction SilentlyContinue
        if (-not $OutFile) { Remove-Item -Path $targetFile -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-SafeWebRequest {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [string]$OutFile = "",
        [hashtable]$Headers = @{ "User-Agent" = "sing-box-installer" },
        [int]$TimeoutSec = 20
    )
    Reset-DeadDefaultWebProxy
    $params = @{ Uri = $Uri; Headers = $Headers; TimeoutSec = $TimeoutSec; UseBasicParsing = $true }
    if ($OutFile) { $params["OutFile"] = $OutFile }
    try {
        return Invoke-WebRequest @params
    } catch {
        # The server answered (403, 404, 429...): retrying over another path will not change that.
        if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -ne 407) { throw }
        [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy
        try { return Invoke-WebRequest @params }
        catch { return Invoke-CurlFallback -Uri $Uri -OutFile $OutFile -Headers $Headers -TimeoutSec $TimeoutSec }
    }
}

function Invoke-SafeRestMethod {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [hashtable]$Headers = @{ "User-Agent" = "sing-box-installer" },
        [int]$TimeoutSec = 15
    )
    $resp = Invoke-SafeWebRequest -Uri $Uri -Headers $Headers -TimeoutSec $TimeoutSec
    $raw  = if ($resp -is [string]) { $resp } else { "$($resp.Content)" }
    return ($raw | ConvertFrom-Json)
}

function Get-CpuArch {
    # A 32-bit PowerShell host on 64-bit Windows reports x86 here; PROCESSOR_ARCHITEW6432 holds the real value.
    $nativeArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    switch ($nativeArch) {
        "AMD64" { return "amd64" }
        "ARM64" { return "arm64" }
        default { throw "Unsupported CPU architecture: $nativeArch" }
    }
}

# -AllowUsersRead: for the manager script and binaries, which hold no secrets but must stay readable
# from a non-elevated terminal so the 'sing-box' command can start and self-elevate.
function Protect-SensitiveFile([string]$TargetPath, [switch]$AllowUsersRead) {
    if (-not (Test-Path $TargetPath)) { return }
    try {
        $perm = if ((Get-Item -Path $TargetPath -Force).PSIsContainer) { "(OI)(CI)(F)" } else { "(F)" }
        $grants = @("*S-1-5-18:$perm", "*S-1-5-32-544:$perm")
        if ($AllowUsersRead) { $grants += "*S-1-5-32-545:(RX)" }
        $ErrorActionPreference = "Continue"   # native stderr must not become a terminating error (PS 5.1)
        & icacls.exe $TargetPath /inheritance:r /grant:r @grants 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { Write-Warn "Could not tighten ACLs on ${TargetPath} (icacls exit code $LASTEXITCODE)." }
    } catch {
        Write-Warn "Could not tighten ACLs on ${TargetPath}: $_"
    }
}

function Invoke-AtomicFileReplace {
    param(
        [Parameter(Mandatory = $true)][string]$StagedPath,
        [Parameter(Mandatory = $true)][string]$DestinationPath,
        [string]$BackupPath = "",
        [switch]$RestrictAcl,
        [switch]$AllowUsersRead
    )
    $DestinationPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DestinationPath)
    $destDir = Split-Path -Parent $DestinationPath
    if ($destDir) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
    $localTmp = "$DestinationPath.tmp"

    Copy-Item -Path $StagedPath -Destination $localTmp -Force
    if ($BackupPath -and (Test-Path $DestinationPath)) {
        Copy-Item -Path $DestinationPath -Destination $BackupPath -Force
        if ($RestrictAcl) { Protect-SensitiveFile $BackupPath }
    }
    try {
        # Tighten the temp copy first so secrets are never exposed under inherited ACLs.
        if ($RestrictAcl) { Protect-SensitiveFile $localTmp -AllowUsersRead:$AllowUsersRead }
        # File.Replace swaps in one step; Move-Item -Force deletes the destination first.
        if (Test-Path -LiteralPath $DestinationPath) { [System.IO.File]::Replace($localTmp, $DestinationPath, [NullString]::Value) }
        else { [System.IO.File]::Move($localTmp, $DestinationPath) }
        if ($RestrictAcl) { Protect-SensitiveFile $DestinationPath -AllowUsersRead:$AllowUsersRead }
    } catch {
        Remove-Item -Path $localTmp -Force -ErrorAction SilentlyContinue
        if ($BackupPath -and (Test-Path $BackupPath) -and (-not (Test-Path $DestinationPath))) {
            Copy-Item -Path $BackupPath -Destination $DestinationPath -Force
            if ($RestrictAcl) { Protect-SensitiveFile $DestinationPath -AllowUsersRead:$AllowUsersRead }
        }
        throw
    } finally {
        Remove-Item -Path $StagedPath -Force -ErrorAction SilentlyContinue
    }
}

function Clear-WindowsDnsCacheQuietly {
    try {
        if (Get-Command Clear-DnsClientCache -ErrorAction SilentlyContinue) { Clear-DnsClientCache -ErrorAction SilentlyContinue }
        else { & ipconfig.exe /flushdns 2>$null | Out-Null }
    } catch {}
}

function Test-PowerShellSyntax([string]$FilePath) {
    $tokens = $null; $errors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($FilePath, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count -gt 0) {
        throw "Downloaded script failed PowerShell syntax check: $($errors[0].Message)"
    }
}

function Get-SingBoxBinaryVersion([string]$BinaryPath) {
    if (-not (Test-Path $BinaryPath)) { return $null }
    try {
        $item = Get-Item -LiteralPath $BinaryPath
        $key  = "$BinaryPath|$($item.Length)|$($item.LastWriteTimeUtc.Ticks)"
        if ($script:VersionCache -and $script:VersionCache.Key -eq $key) { return $script:VersionCache.Version }
        $firstLine = (& $BinaryPath version 2>$null | Select-Object -First 1)
        if ($firstLine -match "version\s+([^\s]+)") {
            $script:VersionCache = @{ Key = $key; Version = $Matches[1].TrimStart("v") }
            return $script:VersionCache.Version
        }
    } catch {}
    return $null
}

function Get-InstalledSingBoxVersion { return Get-SingBoxBinaryVersion -BinaryPath $ExePath }

function Test-SingBoxVersionAtLeast([int]$Major, [int]$Minor) {
    $verStr = Get-InstalledSingBoxVersion
    if (-not $verStr) { return $false }
    if ($verStr -match '^(\d+)\.(\d+)') {
        $vMaj = [int]$Matches[1]; $vMin = [int]$Matches[2]
        return (($vMaj -gt $Major) -or ($vMaj -eq $Major -and $vMin -ge $Minor))
    }
    return $false
}

function Get-ReleaseChannel { return "stable" }

function Test-ValidHttpsUri([string]$Candidate) {
    if ([string]::IsNullOrWhiteSpace($Candidate)) { return $false }
    $u = $null
    return ([Uri]::TryCreate($Candidate.Trim(), [UriKind]::Absolute, [ref]$u) -and ($u.Scheme -eq "https") -and (-not [string]::IsNullOrWhiteSpace($u.Host)))
}

function Get-SavedConfigSourceUrl {
    if (-not (Test-Path $ConfigSourceFile)) { return $null }
    $url = "$(Get-Content $ConfigSourceFile -Raw -ErrorAction SilentlyContinue)".Trim()
    if (Test-ValidHttpsUri $url) { return $url }
    return $null
}

function Set-SavedConfigSourceUrl([string]$Url) {
    if (Test-ValidHttpsUri $Url) {
        New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
        Set-Content -Path $ConfigSourceFile -Value $Url.Trim() -Encoding UTF8 -NoNewline
        Protect-SensitiveFile $ConfigSourceFile
    } else {
        Remove-Item -Path $ConfigSourceFile -Force -ErrorAction SilentlyContinue
    }
}

function Get-SingBoxProcesses {
    $procs = @(Get-Process -Name "sing-box" -ErrorAction SilentlyContinue)
    if ($procs.Count -eq 0) { return @() }
    $matched = @($procs | Where-Object {
        (-not $_.Path) -or $_.Path.Equals($ExePath, [System.StringComparison]::OrdinalIgnoreCase)
    })
    return $matched
}

function Get-RunnerState {
    $task = Get-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue
    if (-not $task) { return "Not Installed" }
    if ((Get-SingBoxProcesses).Count -gt 0) { return "Running" }
    if ($task.State -eq "Disabled") { return "Disabled" }
    return "Stopped"
}

function Normalize-DomainOrHost([string]$HostName) {
    $h = $HostName.Trim().Trim('[', ']')
    if ([string]::IsNullOrWhiteSpace($h)) { return $h }
    $ipObj = $null
    if ([System.Net.IPAddress]::TryParse($h, [ref]$ipObj)) { return $h }
    try { return (New-Object System.Globalization.IdnMapping).GetAscii($h.ToLowerInvariant()) }
    catch { return $h.ToLowerInvariant() }
}

# ==============================================================================
# Proxy Bypass Store & Live Config Rule Injector (Domains & Applications)
# ==============================================================================

function Normalize-BypassDomainEntry([string]$RawEntry) {
    if ([string]::IsNullOrWhiteSpace($RawEntry)) { return $null }
    $s = $RawEntry.Trim().Trim('"').Trim("'")
    if (-not $s) { return $null }

    if ($s -match '(?i)^keyword:(.+)$') {
        $kw = $Matches[1].Trim().ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($kw)) { return $null }
        return "keyword:$kw"
    }
    if ($s -match '(?i)^regexp:(.+)$') {
        $rx = $Matches[1].Trim()
        if ([string]::IsNullOrWhiteSpace($rx)) { return $null }
        return "regexp:$rx"
    }

    $isExact = $false
    if ($s -match '(?i)^full:(.+)$') {
        $isExact = $true
        $s = $Matches[1].Trim()
    } elseif ($s -match '(?i)^domain:(.+)$') {
        $s = $Matches[1].Trim()
    }

    if ($s -match '^[a-zA-Z][a-zA-Z0-9+\-.]*://') {
        $u = $null
        if ([Uri]::TryCreate($s, [UriKind]::Absolute, [ref]$u) -and $u.Host) { $s = $u.Host }
    } else {
        $s = (($s -split '[/?#]')[0] -split ':')[0]
    }

    $s = ($s.Trim() -replace '^\*\.', '' -replace '^\.', '').TrimEnd(".")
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
    $s = [Environment]::ExpandEnvironmentVariables($RawEntry.Trim().Trim('"').Trim("'")).Replace('/', '\')
    if (-not $s) { return $null }
    if ($s -match '[\\]$') { return $s }
    if ($s -notmatch '\.[a-zA-Z0-9]{1,5}$') { $s = "$s.exe" }
    return $s
}

function Get-BypassConfig {
    $domains = @(); $apps = @()
    if (Test-Path $BypassStoreFile) {
        try {
            $obj = Get-Content -Path $BypassStoreFile -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            $domains = @($obj.domains | ForEach-Object {
                try { Normalize-BypassDomainEntry "$_" } catch { Write-Warn "Skipping entry in bypass.json: $_" }
            } | Where-Object { $_ } | Select-Object -Unique)
            $apps = @($obj.apps | ForEach-Object { Normalize-BypassAppEntry "$_" } | Where-Object { $_ } | Select-Object -Unique)
        } catch {
            # Keep a copy: the next save would otherwise overwrite the unreadable file.
            Copy-Item -Path $BypassStoreFile -Destination "$BypassStoreFile.corrupt" -Force -ErrorAction SilentlyContinue
            Write-Warn "Could not parse ${BypassStoreFile} (copy kept as bypass.json.corrupt): $_"
        }
    }
    return [pscustomobject]@{ Domains = $domains; Apps = $apps }
}

function Save-BypassConfig([string[]]$Domains = @(), [string[]]$Apps = @()) {
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null

    $dedupe = {
        param($Items, $Normalizer)
        $out = @(); $seen = @{}
        foreach ($x in $Items) {
            $norm = & $Normalizer $x
            if ($norm -and -not $seen.ContainsKey($norm.ToLowerInvariant())) {
                $seen[$norm.ToLowerInvariant()] = $true
                $out += $norm
            }
        }
        return $out
    }

    $cleanDomains = & $dedupe $Domains ${function:Normalize-BypassDomainEntry}
    $cleanApps    = & $dedupe $Apps    ${function:Normalize-BypassAppEntry}

    $payload = [ordered]@{ domains = @($cleanDomains); apps = @($cleanApps) } | ConvertTo-Json -Depth 4
    [System.IO.File]::WriteAllText($BypassStoreFile, $payload, (New-Object System.Text.UTF8Encoding($false)))
    Protect-SensitiveFile $BypassStoreFile

    return [pscustomobject]@{ Domains = $cleanDomains; Apps = $cleanApps }
}

function Split-BypassInputs([string[]]$RawItems) {
    if (-not $RawItems) { return @() }
    return @($RawItems | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        ForEach-Object { $_ -split '[,;\r\n]+' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Add-BypassEntries([string[]]$DomainsToAdd = @(), [string[]]$AppsToAdd = @()) {
    $current = Get-BypassConfig
    $saved = Save-BypassConfig `
        -Domains (@($current.Domains) + @(Split-BypassInputs $DomainsToAdd)) `
        -Apps    (@($current.Apps)    + @(Split-BypassInputs $AppsToAdd))
    return [pscustomobject]@{ Previous = $current; Current = $saved }
}

function Remove-BypassEntries([string[]]$DomainsToRemove = @(), [string[]]$AppsToRemove = @()) {
    $current = Get-BypassConfig
    $remDomSet = @{}
    foreach ($d in (Split-BypassInputs $DomainsToRemove)) {
        $norm = Normalize-BypassDomainEntry $d
        if ($norm) {
            $bare = ($norm -replace '^(full|keyword|regexp):', '').ToLowerInvariant()
            $remDomSet[$norm.ToLowerInvariant()] = $true
            $remDomSet[$bare] = $true
            $remDomSet["full:$bare"] = $true
            $remDomSet["keyword:$bare"] = $true
            $remDomSet["regexp:$bare"] = $true
        }
    }
    $remAppSet = @{}
    foreach ($a in (Split-BypassInputs $AppsToRemove)) {
        $norm = Normalize-BypassAppEntry $a
        if ($norm) { $remAppSet[$norm.ToLowerInvariant()] = $true }
    }

    $saved = Save-BypassConfig `
        -Domains @($current.Domains | Where-Object { -not $remDomSet.ContainsKey($_.ToLowerInvariant()) }) `
        -Apps    @($current.Apps    | Where-Object { -not $remAppSet.ContainsKey($_.ToLowerInvariant()) })
    return [pscustomobject]@{ Previous = $current; Current = $saved }
}

function Build-BypassRuleLists($BypassCfg) {
    $exactDomains = @(); $suffixDomains = @(); $keywordDomains = @(); $regexDomains = @(); $procNames = @(); $procPaths = @(); $procPathRegexes = @()
    foreach ($d in $BypassCfg.Domains) {
        if ($d -match '^full:(.+)$') { $exactDomains += $Matches[1] }
        elseif ($d -match '^keyword:(.+)$') { $keywordDomains += $Matches[1] }
        elseif ($d -match '^regexp:(.+)$') { $regexDomains += $Matches[1] }
        else { $suffixDomains += $d }
    }
    foreach ($a in $BypassCfg.Apps) {
        if ($a -match '[\\]$') {
            $rx = "(?i)^" + [regex]::Escape($a) + ".+\.exe$"
            $procPathRegexes += $rx
        } elseif ($a -match '[\\]') {
            $procPaths += $a
        } else {
            $procNames += $a
        }
    }
    return [pscustomobject]@{
        ExactDomains    = @($exactDomains)
        SuffixDomains   = @($suffixDomains)
        KeywordDomains  = @($keywordDomains)
        RegexDomains    = @($regexDomains)
        ProcNames       = @($procNames)
        ProcPaths       = @($procPaths)
        ProcPathRegexes = @($procPathRegexes)
        HasDomains      = ($exactDomains.Count -gt 0 -or $suffixDomains.Count -gt 0 -or $keywordDomains.Count -gt 0 -or $regexDomains.Count -gt 0)
        HasApps         = ($procNames.Count -gt 0 -or $procPaths.Count -gt 0 -or $procPathRegexes.Count -gt 0)
    }
}

function New-BypassRuleEntries($Lists, [string]$ActionKey, [string]$ActionTarget, [switch]$IncludeRouteAction) {
    $rules = @()
    $matcherMap = [ordered]@{
        "domain"             = @($Lists.ExactDomains)
        "domain_suffix"      = @($Lists.SuffixDomains)
        "domain_keyword"     = @($Lists.KeywordDomains)
        "domain_regex"       = @($Lists.RegexDomains)
        "process_name"       = @($Lists.ProcNames)
        "process_path"       = @($Lists.ProcPaths)
        "process_path_regex" = @($Lists.ProcPathRegexes)
    }

    foreach ($fieldKey in $matcherMap.Keys) {
        $vals = @($matcherMap[$fieldKey] | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($vals.Count -gt 0) {
            $r = [ordered]@{}
            if ($IncludeRouteAction) { $r["action"] = "route" }
            $r[$ActionKey] = $ActionTarget
            $r[$fieldKey]  = [string[]]$vals
            $rules += [pscustomobject]$r
        }
    }
    return ,$rules
}

function Remove-ManagedBypassItemsFromRule {
    param(
        [object]$Rule,
        [string]$ActionKey,
        [string]$ActionTarget,
        [hashtable]$KnownExactSet,
        [hashtable]$KnownSuffixSet,
        [hashtable]$KnownKeywordSet,
        [hashtable]$KnownRegexSet,
        [hashtable]$KnownProcNameSet,
        [hashtable]$KnownProcPathSet,
        [hashtable]$KnownProcRegexSet
    )
    if ($null -eq $Rule) { return $null }
    $props = @($Rule.PSObject.Properties.Name)
    if ($props -contains "_managed_by") { return $null }
    if (($props -notcontains $ActionKey) -or ("$($Rule.$ActionKey)" -ne $ActionTarget)) { return $Rule }

    $allowedKeys = @($ActionKey, "action", "domain", "domain_suffix", "domain_keyword", "domain_regex", "process_name", "process_path", "process_path_regex")
    foreach ($p in $props) { if ($allowedKeys -notcontains $p) { return $Rule } }
    if (($props -contains "action") -and ("$($Rule.action)" -ne "route")) { return $Rule }

    $matcherSets = @{
        domain             = $KnownExactSet
        domain_suffix      = $KnownSuffixSet
        domain_keyword     = $KnownKeywordSet
        domain_regex       = $KnownRegexSet
        process_name       = $KnownProcNameSet
        process_path       = $KnownProcPathSet
        process_path_regex = $KnownProcRegexSet
    }
    $hasMatcher = $false
    foreach ($mk in $matcherSets.Keys) { if ($props -contains $mk) { $hasMatcher = $true } }
    if (-not $hasMatcher) { return $Rule }

    $cloned = [ordered]@{}
    if ($props -contains "action") { $cloned["action"] = "$($Rule.action)" }
    $cloned[$ActionKey] = $ActionTarget
    $remaining = 0

    foreach ($mk in @("domain", "domain_suffix", "domain_keyword", "domain_regex", "process_name", "process_path", "process_path_regex")) {
        if ($props -contains $mk) {
            $set = $matcherSets[$mk]
            $kept = @($Rule.$mk | Where-Object { -not $set.ContainsKey("$_".ToLowerInvariant()) })
            if ($kept.Count -gt 0) {
                $cloned[$mk] = @($kept)
                $remaining += $kept.Count
            }
        }
    }
    if ($remaining -eq 0) { return $null }
    return [pscustomobject]$cloned
}

# QUIC (UDP 443) must be refused BEFORE sniffing: a QUIC ClientHello that spans several packets
# otherwise gets closed silently (no ICMP), and the browser stalls instead of falling back to TCP.
# Private destinations and bypassed domains/apps are exempt, so they keep using QUIC.
function New-QuicRejectRule($Lists) {
    $exempt = @([ordered]@{ ip_is_private = $true })
    $matchers = [ordered]@{
        domain = $Lists.ExactDomains; domain_suffix = $Lists.SuffixDomains; domain_keyword = $Lists.KeywordDomains
        domain_regex = $Lists.RegexDomains; process_name = $Lists.ProcNames; process_path = $Lists.ProcPaths
        process_path_regex = $Lists.ProcPathRegexes
    }
    foreach ($key in $matchers.Keys) {
        $vals = @($matchers[$key] | Where-Object { $_ })
        if ($vals.Count -gt 0) { $exempt += [ordered]@{ $key = [string[]]$vals } }
    }
    return [pscustomobject]([ordered]@{
        type    = "logical"
        mode    = "and"
        rules   = @(
            [ordered]@{ network = @("udp"); port = @(443) },
            [ordered]@{ type = "logical"; mode = "or"; rules = @($exempt); invert = $true }
        )
        action  = "reject"
        no_drop = $true
    })
}

# sing-box silently DROPS instead of rejecting once a reject rule fires more than 50 times in 30s,
# unless no_drop is set. Applications then hang until they time out.
function Repair-RejectRules([object[]]$Rules, $Lists) {
    $out = @()
    $needQuicRule = [bool]($Lists.HasDomains -or $Lists.HasApps)
    foreach ($r in $Rules) {
        $props = @($r.PSObject.Properties.Name)
        if ("$($r.action)" -ne "reject") { $out += $r; continue }
        $extra = @($props | Where-Object { @("action", "network", "port", "protocol", "method", "no_drop") -notcontains $_ })

        # Rule previously generated by this function: rebuild it from the current bypass list
        if ("$($r.type)" -eq "logical" -and "$($r.mode)" -eq "and" -and @($r.rules).Count -eq 2 -and
            (@($r.rules[0].port) -contains 443) -and (@($r.rules[0].network) -contains "udp") -and $r.rules[1].invert) {
            $needQuicRule = $true; continue
        }
        if ($extra.Count -eq 0 -and (@($r.protocol) -contains "quic")) { $needQuicRule = $true; continue }
        if ($extra.Count -eq 0 -and (@($r.network) -contains "udp") -and (@($r.port) -contains 443)) {
            $needQuicRule = $true
            $noisePorts = @($r.port | Where-Object { $_ -ne 443 })
            if ($noisePorts.Count -gt 0) {
                $out += [pscustomobject]([ordered]@{ network = @("udp"); port = $noisePorts; action = "reject"; method = "drop" })
            }
            continue
        }
        if (@($r.ip_cidr) -contains "224.0.0.0/3") {
            $r | Add-Member -MemberType NoteProperty -Name "method" -Value "drop" -Force
            if ($props -contains "no_drop") { $r.PSObject.Properties.Remove("no_drop") }
        } elseif ("$($r.method)" -ne "drop") {
            $r | Add-Member -MemberType NoteProperty -Name "no_drop" -Value $true -Force
        }
        $out += $r
    }
    if (-not $needQuicRule) { return ,$out }

    $quic = New-QuicRejectRule $Lists
    $sniffAt = -1
    for ($i = 0; $i -lt $out.Count; $i++) { if ("$($out[$i].action)" -eq "sniff") { $sniffAt = $i; break } }
    if ($sniffAt -lt 0) { return ,(@($quic) + $out) }
    $before = @(); if ($sniffAt -gt 0) { $before = @($out[0..($sniffAt - 1)]) }
    return ,($before + @($quic) + @($out[$sniffAt..($out.Count - 1)]))
}

# Replaces values that earlier releases of this script generated. Hand-tuned values are left alone.
function Update-LegacyTuning($CfgObj) {
    foreach ($o in @($CfgObj.outbounds)) {
        if ($o.type -eq "urltest" -and $o.interval -eq "2m" -and $o.tolerance -eq 50) {
            $o.interval = "3m"; $o.tolerance = 150
        }
        if ($o.transport -and $o.transport.type -eq "grpc" -and $o.transport.idle_timeout -eq "15s" -and $o.transport.permit_without_stream) {
            $o.transport.idle_timeout = "60s"; $o.transport.ping_timeout = "20s"; $o.transport.permit_without_stream = $false
        }
    }
    foreach ($r in @($CfgObj.route.rules)) {
        if ($r.action -eq "sniff" -and $r.timeout -eq "150ms") { $r.timeout = "300ms" }
    }
}

function Merge-BypassRulesIntoConfigObject {
    param([Parameter(Mandatory = $true)][object]$CfgObj, [object]$PreviousBypass = $null)

    $bypass = Get-BypassConfig
    $lists  = Build-BypassRuleLists $bypass

    $knownExactSet = @{}; $knownSuffixSet = @{}; $knownKeywordSet = @{}; $knownRegexSet = @{}; $knownProcNameSet = @{}; $knownProcPathSet = @{}; $knownProcRegexSet = @{}
    foreach ($cfgToIndex in @($PreviousBypass, $bypass)) {
        if ($null -eq $cfgToIndex) { continue }
        $idx = Build-BypassRuleLists $cfgToIndex
        foreach ($x in $idx.ExactDomains)    { $knownExactSet[$x.ToLowerInvariant()]     = $true }
        foreach ($x in $idx.SuffixDomains)   { $knownSuffixSet[$x.ToLowerInvariant()]    = $true }
        foreach ($x in $idx.KeywordDomains)  { $knownKeywordSet[$x.ToLowerInvariant()]   = $true }
        foreach ($x in $idx.RegexDomains)    { $knownRegexSet[$x.ToLowerInvariant()]     = $true }
        foreach ($x in $idx.ProcNames)       { $knownProcNameSet[$x.ToLowerInvariant()]  = $true }
        foreach ($x in $idx.ProcPaths)       { $knownProcPathSet[$x.ToLowerInvariant()]  = $true }
        foreach ($x in $idx.ProcPathRegexes) { $knownProcRegexSet[$x.ToLowerInvariant()] = $true }
    }

    $directOutTag = "direct"
    if ($CfgObj.outbounds) {
        $dirOut = $CfgObj.outbounds | Where-Object { $_.type -eq "direct" } | Select-Object -First 1
        if ($dirOut -and $dirOut.tag) { $directOutTag = $dirOut.tag }
    }

    if ($CfgObj.dns) {
        $dnsProps = @($CfgObj.dns.PSObject.Properties.Name)
        if ($dnsProps -contains "independent_cache") { $CfgObj.dns.PSObject.Properties.Remove("independent_cache") }
        $CfgObj.dns | Add-Member -MemberType NoteProperty -Name "reverse_mapping" -Value $true -Force
        if (-not $CfgObj.dns.disable_cache -and -not $CfgObj.dns.disable_expire) {
            $CfgObj.dns | Add-Member -MemberType NoteProperty -Name "optimistic" -Value $true -Force
        }
        if ($dnsProps -notcontains "cache_capacity") {
            $CfgObj.dns | Add-Member -MemberType NoteProperty -Name "cache_capacity" -Value 4096 -Force
        }
        if (-not $EnableIpv6) {
            $CfgObj.dns | Add-Member -MemberType NoteProperty -Name "strategy" -Value "ipv4_only" -Force
        }
        if (($DirectDns -eq "local") -and ($dnsProps -contains "client_subnet")) {
            $CfgObj.dns.PSObject.Properties.Remove("client_subnet")
        }

        $directDnsTag = "direct_dns"
        if ($CfgObj.dns.servers) {
            $rewrittenServers = @()
            foreach ($srv in $CfgObj.dns.servers) {
                if (($DirectDns -eq "local") -and ("$($srv.tag)" -eq "direct_dns_backup")) {
                    continue
                }
                if (($DirectDns -eq "local") -and ("$($srv.tag)" -eq "direct_dns") -and ("$($srv.type)" -ne "local")) {
                    $rewrittenServers += [pscustomobject]([ordered]@{ type = "local"; tag = "direct_dns" })
                    continue
                }
                $sProps = @($srv.PSObject.Properties.Name)
                if (($sProps -contains "detour") -and ("$($srv.detour)" -eq $directOutTag)) {
                    $srv.PSObject.Properties.Remove("detour")
                }
                if (("$($srv.type)" -in @("https", "tls", "quic", "h3")) -and ($sProps -notcontains "tls")) {
                    $sniHint = switch ("$($srv.server)") {
                        { $_ -in @("1.1.1.1", "1.0.0.1") }           { "cloudflare-dns.com" }
                        { $_ -in @("8.8.8.8", "8.8.4.4") }           { "dns.google" }
                        { $_ -in @("9.9.9.9", "149.112.112.112") }   { "dns.quad9.net" }
                        default { "$($srv.server)" }
                    }
                    $srv | Add-Member -MemberType NoteProperty -Name "tls" -Value ([pscustomobject]([ordered]@{
                        enabled     = $true
                        server_name = $sniHint
                        min_version = "1.3"
                        utls        = [ordered]@{ enabled = $true; fingerprint = "chrome" }
                    })) -Force
                }
                $rewrittenServers += $srv
            }
            $CfgObj.dns.servers = $rewrittenServers

            if (-not ($CfgObj.dns.servers | Where-Object { $_.tag -eq "direct_dns" })) {
                $localSrv = $CfgObj.dns.servers | Where-Object { $_.type -eq "local" } | Select-Object -First 1
                if ($localSrv -and ($DirectDns -eq "local")) {
                    $directDnsTag = $localSrv.tag
                } else {
                    $CfgObj.dns.servers = @($CfgObj.dns.servers) + @([pscustomobject]([ordered]@{ type = "local"; tag = "direct_dns" }))
                    $directDnsTag = "direct_dns"
                }
            }
        } else {
            $CfgObj.dns | Add-Member -MemberType NoteProperty -Name "servers" -Value @([pscustomobject]([ordered]@{ type = "local"; tag = "direct_dns" })) -Force
        }

        $existingDnsRules = @(); $hasSvcbNoError = $false
        if ($CfgObj.dns.rules) {
            foreach ($r in $CfgObj.dns.rules) {
                $cleaned = Remove-ManagedBypassItemsFromRule -Rule $r -ActionKey "server" -ActionTarget $directDnsTag `
                    -KnownExactSet $knownExactSet -KnownSuffixSet $knownSuffixSet -KnownKeywordSet $knownKeywordSet -KnownRegexSet $knownRegexSet `
                    -KnownProcNameSet $knownProcNameSet -KnownProcPathSet $knownProcPathSet -KnownProcRegexSet $knownProcRegexSet
                if ($null -ne $cleaned) {
                    $cProps = @($cleaned.PSObject.Properties.Name)
                    if (($cProps -contains "query_type") -and ((@($cleaned.query_type) -contains "HTTPS") -or (@($cleaned.query_type) -contains 65))) {
                        if (($cProps -contains "action") -and ("$($cleaned.action)" -eq "reject")) {
                            continue
                        }
                        if (($cProps -contains "action") -and ("$($cleaned.action)" -eq "predefined") -and ("$($cleaned.rcode)" -eq "NOERROR")) {
                            $hasSvcbNoError = $true
                        }
                    }
                    $existingDnsRules += $cleaned
                }
            }
        }

        $prefixDnsRules = @()
        if (-not $hasSvcbNoError -and ($lists.HasDomains -or $lists.HasApps)) {
            $prefixDnsRules += [pscustomobject]([ordered]@{ action = "predefined"; rcode = "NOERROR"; query_type = @(64, 65) })
        }
        $newDnsRules = New-BypassRuleEntries -Lists $lists -ActionKey "server" -ActionTarget $directDnsTag -IncludeRouteAction
        $CfgObj.dns | Add-Member -MemberType NoteProperty -Name "rules" -Value @(@($prefixDnsRules) + @($newDnsRules) + @($existingDnsRules)) -Force
    }

    if ($CfgObj.inbounds) {
        $is115Plus = Test-SingBoxVersionAtLeast -Major 1 -Minor 15
        foreach ($inb in $CfgObj.inbounds) {
            if ($inb.type -eq "tun") {
                $inbProps = @($inb.PSObject.Properties.Name)
                if ($inbProps -contains "endpoint_independent_nat") { $inb.PSObject.Properties.Remove("endpoint_independent_nat") }
                if ($is115Plus -and ($inbProps -contains "stack")) { $inb.PSObject.Properties.Remove("stack") }
                if ($inbProps -contains "udp_fragment") { $inb.PSObject.Properties.Remove("udp_fragment") }
                if (-not $EnableIpv6 -and $inb.address) {
                    $ipv4Addrs = @($inb.address | Where-Object { "$_" -notmatch ':' })
                    if ($ipv4Addrs.Count -gt 0) { $inb.address = $ipv4Addrs }
                }
            }
        }
    }

    if ($CfgObj.route) {
        if ($lists.HasApps) { $CfgObj.route | Add-Member -MemberType NoteProperty -Name "find_process" -Value $true -Force }

        $existingRouteRules = @()
        if ($CfgObj.route.rules) {
            foreach ($r in $CfgObj.route.rules) {
                $cleaned = Remove-ManagedBypassItemsFromRule -Rule $r -ActionKey "outbound" -ActionTarget $directOutTag `
                    -KnownExactSet $knownExactSet -KnownSuffixSet $knownSuffixSet -KnownKeywordSet $knownKeywordSet -KnownRegexSet $knownRegexSet `
                    -KnownProcNameSet $knownProcNameSet -KnownProcPathSet $knownProcPathSet -KnownProcRegexSet $knownProcRegexSet
                if ($null -ne $cleaned) { $existingRouteRules += $cleaned }
            }
        }

        $managedRouteRules = New-BypassRuleEntries -Lists $lists -ActionKey "outbound" -ActionTarget $directOutTag
        $rebuiltRouteRules = @()

        if ($managedRouteRules.Count -gt 0) {
            $hasSniff = @($existingRouteRules | Where-Object { "$($_.action)" -eq "sniff" }).Count -gt 0
            if (-not $hasSniff) { $rebuiltRouteRules += [pscustomobject]([ordered]@{ action = "sniff"; timeout = "300ms" }) }

            $insertAfterIdx = -1
            for ($idx = 0; $idx -lt $existingRouteRules.Count; $idx++) {
                $r = $existingRouteRules[$idx]
                $rProps = @($r.PSObject.Properties.Name)
                $rAction = if ($rProps -contains "action") { "$($r.action)" } else { "" }
                if (($rProps -contains "outbound") -and ("$($r.outbound)" -eq "proxy")) { break }
                if ($rAction -in @("sniff", "hijack-dns") -or (($rProps -contains "ip_is_private") -and ($r.ip_is_private -eq $true))) {
                    $insertAfterIdx = $idx
                }
            }

            if ($insertAfterIdx -ge 0) {
                for ($idx = 0; $idx -lt $existingRouteRules.Count; $idx++) {
                    $rebuiltRouteRules += $existingRouteRules[$idx]
                    if ($idx -eq $insertAfterIdx) { $rebuiltRouteRules += $managedRouteRules }
                }
            } else {
                $rebuiltRouteRules += $existingRouteRules
                $rebuiltRouteRules += $managedRouteRules
            }
        } else {
            $rebuiltRouteRules = $existingRouteRules
        }

        $rebuiltRouteRules = Repair-RejectRules -Rules @($rebuiltRouteRules) -Lists $lists
        $CfgObj.route | Add-Member -MemberType NoteProperty -Name "rules" -Value $rebuiltRouteRules -Force
        Update-LegacyTuning $CfgObj
    }

    return $CfgObj
}

function Apply-BypassRulesToConfigFile {
    param([Parameter(Mandatory = $true)][string]$ConfigFilePath, [object]$PreviousBypass = $null, [switch]$InPlaceLiveReload)
    if (-not (Test-Path $ConfigFilePath)) { return }

    $cfgObj     = (Get-Content -Path $ConfigFilePath -Raw -Encoding UTF8) | ConvertFrom-Json -ErrorAction Stop
    $updatedObj = Merge-BypassRulesIntoConfigObject -CfgObj $cfgObj -PreviousBypass $PreviousBypass
    $newJson    = $updatedObj | ConvertTo-Json -Depth 16

    if ($InPlaceLiveReload) {
        New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
        $staged = Join-Path $TempDir "config.bypass.staged.json"
        [System.IO.File]::WriteAllText($staged, $newJson, (New-Object System.Text.UTF8Encoding($false)))

        $oldHash = (Get-FileHash -Path $ConfigFilePath -Algorithm SHA256).Hash
        $newHash = (Get-FileHash -Path $staged -Algorithm SHA256).Hash
        if ($oldHash -eq $newHash) {
            Remove-Item -Path $staged -Force -ErrorAction SilentlyContinue
            Write-Info "Bypass rules in $ConfigFilePath are already up to date; no restart needed."
            return
        }

        if (Test-Path $ExePath) { Test-SingBoxConfigFile $staged }

        Invoke-AtomicFileReplace -StagedPath $staged -DestinationPath $ConfigFilePath -BackupPath $BackupConfig -RestrictAcl

        $wasRunning = ((Get-RunnerState) -eq "Running")
        if ($wasRunning) {
            Stop-RunnerCleanly
            $cacheDbPath = Join-Path $InstallDir "cache.db"
            if (Test-Path $cacheDbPath) { Remove-Item -Path $cacheDbPath -Force -ErrorAction SilentlyContinue }
            Clear-WindowsDnsCacheQuietly
            Start-RunnerOrRestoreConfig
        } else {
            Clear-WindowsDnsCacheQuietly
        }

        Write-Ok "Applied proxy bypass rules to $ConfigFilePath, cleared cache.db, and flushed Windows DNS cache."
    } else {
        [System.IO.File]::WriteAllText($ConfigFilePath, $newJson, (New-Object System.Text.UTF8Encoding($false)))
    }
}

function Get-ScriptConfigSchemaVersion([string]$FilePath) {
    if (-not (Test-Path $FilePath)) { return 0 }
    try {
        $head = (Get-Content -Path $FilePath -TotalCount 80 -ErrorAction SilentlyContinue) -join "`n"
        if ($head -match '\$ConfigSchemaVersion\s*=\s*(\d+)') { return [int]$Matches[1] }
    } catch {}
    return 1
}

function Invoke-ConfigSyntaxUpgrade {
    param([switch]$SkipPrompt)

    if (-not (Test-Path $TargetConfig)) {
        Write-Warn "No config.json found at $TargetConfig. Nothing to upgrade."
        return
    }

    Write-Info "Inspecting $TargetConfig for sing-box schema updates (Schema v$ConfigSchemaVersion)..."
    $cfg = (Get-Content -Path $TargetConfig -Raw -Encoding UTF8) | ConvertFrom-Json -ErrorAction Stop

    # 1. Clean deprecated TUN fields (stack on 1.15+, endpoint_independent_nat no-op since 1.11)
    $is115Plus = Test-SingBoxVersionAtLeast -Major 1 -Minor 15
    if ($cfg.inbounds) {
        foreach ($inb in @($cfg.inbounds)) {
            if ($inb.type -eq "tun") {
                $props = @($inb.PSObject.Properties.Name)
                if ($is115Plus -and ($props -contains "stack"))   { $inb.PSObject.Properties.Remove("stack") }
                if ($props -contains "endpoint_independent_nat") { $inb.PSObject.Properties.Remove("endpoint_independent_nat") }
                if ($props -contains "udp_fragment")             { $inb.PSObject.Properties.Remove("udp_fragment") }
            }
        }
    }

    # 2. Upgrade DNS block to 1.14+ schema (remove detour="direct", independent_cache, legacy HTTPS reject)
    if ($cfg.dns) {
        $dnsProps = @($cfg.dns.PSObject.Properties.Name)
        if ($dnsProps -contains "independent_cache") { $cfg.dns.PSObject.Properties.Remove("independent_cache") }
        if ($cfg.dns.servers) {
            foreach ($srv in @($cfg.dns.servers)) {
                $sProps = @($srv.PSObject.Properties.Name)
                if (($sProps -contains "detour") -and ("$($srv.detour)" -eq "direct")) {
                    $srv.PSObject.Properties.Remove("detour")
                }
            }
        }
        if ($cfg.dns.rules) {
            $upgradedDnsRules = @()
            foreach ($r in @($cfg.dns.rules)) {
                $rProps = @($r.PSObject.Properties.Name)
                if (($rProps -contains "query_type") -and ($rProps -contains "action") -and ($r.action -eq "reject") -and (@($r.query_type) -contains "HTTPS")) {
                    $upgradedDnsRules += [PSCustomObject]@{ query_type = @(64, 65); action = "predefined"; rcode = "NOERROR" }
                } else {
                    $upgradedDnsRules += $r
                }
            }
            $cfg.dns.rules = $upgradedDnsRules
        }
    }

    # 3. Upgrade Route & Experimental blocks (find_process, default_domain_resolver, store_dns)
    if ($cfg.route) {
        $rtProps = @($cfg.route.PSObject.Properties.Name)
        if (-not ($rtProps -contains "find_process")) {
            $cfg.route | Add-Member -MemberType NoteProperty -Name "find_process" -Value $true
        } else {
            $cfg.route.find_process = $true
        }
        if (-not ($rtProps -contains "default_domain_resolver")) {
            $hasDirectDns = $cfg.dns -and $cfg.dns.servers -and ($null -ne ($cfg.dns.servers | Where-Object { $_.tag -eq "direct_dns" } | Select-Object -First 1))
            if ($hasDirectDns) {
                $dnsStrat = if ($EnableIpv6) { "prefer_ipv4" } else { "ipv4_only" }
                $cfg.route | Add-Member -MemberType NoteProperty -Name "default_domain_resolver" -Value ([PSCustomObject]@{ server = "direct_dns"; strategy = $dnsStrat })
            }
        }
    }
    if ($cfg.experimental -and $cfg.experimental.cache_file) {
        $cfProps = @($cfg.experimental.cache_file.PSObject.Properties.Name)
        if ($cfProps -contains "store_rdrc") {
            $cfg.experimental.cache_file.PSObject.Properties.Remove("store_rdrc")
            if (-not ($cfProps -contains "store_dns")) {
                $cfg.experimental.cache_file | Add-Member -MemberType NoteProperty -Name "store_dns" -Value $true
            }
        }
    }

    # 4. Re-apply managed bypass rules cleanly while preserving all custom outbounds
    $cfg = Merge-BypassRulesIntoConfigObject -CfgObj $cfg

    # 5. Stage, validate via sing-box check, back up, clear cache.db, and restart if running
    New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
    $staged = Join-Path $TempDir "config.upgraded.json"
    [System.IO.File]::WriteAllText($staged, ($cfg | ConvertTo-Json -Depth 16), (New-Object System.Text.UTF8Encoding($false)))
    if (Test-Path $ExePath) { Test-SingBoxConfigFile $staged }

    $wasRunning = ((Get-RunnerState) -eq "Running")
    if ($wasRunning) { Stop-RunnerCleanly }

    Invoke-AtomicFileReplace -StagedPath $staged -DestinationPath $TargetConfig -BackupPath $BackupConfig -RestrictAcl

    $cacheDbPath = Join-Path $InstallDir "cache.db"
    if (Test-Path $cacheDbPath) { Remove-Item -Path $cacheDbPath -Force -ErrorAction SilentlyContinue }
    Clear-WindowsDnsCacheQuietly
    Write-Ok "Upgraded $TargetConfig to latest syntax (Schema v$ConfigSchemaVersion). Previous config backed up to $BackupConfig."

    if ($wasRunning) { Start-RunnerOrRestoreConfig }
}

function Invoke-PendingConfigUpgradePrompt {
    if (-not $PromptConfigUpgrade -or -not (Test-Path $TargetConfig)) { return }
    $script:PromptConfigUpgrade = $false
    Write-Host ""
    Write-Warn "The updated manager script includes new config.json syntax rules (Schema v$ConfigSchemaVersion)."
    $ans = Read-Host "Upgrade existing config.json syntax now while preserving outbounds? [Y/n]"
    if ([string]::IsNullOrWhiteSpace($ans) -or ($ans.Trim().ToLower() -in @("y", "yes"))) {
        Invoke-ConfigSyntaxUpgrade
    } else {
        Write-Info "Skipped config.json upgrade. Run menu [9] or '-Action upgrade-config' anytime."
    }
}

function Sync-BypassChange($MutationResult, [string]$FallbackMsg = "Saved bypass rules to $BypassStoreFile.") {
    if (Test-Path $TargetConfig) {
        Apply-BypassRulesToConfigFile -ConfigFilePath $TargetConfig -PreviousBypass $MutationResult.Previous -InPlaceLiveReload
    } else {
        Write-Ok $FallbackMsg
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
            $matchType = if ($d.StartsWith("full:")) { "exact" } elseif ($d.StartsWith("keyword:")) { "keyword" } elseif ($d.StartsWith("regexp:")) { "regex" } else { "suffix" }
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
    if (-not (Test-Path $TargetConfig)) { Write-Warn "No config.json found at $TargetConfig."; return }
    $cfgObj = Get-Content -Path $TargetConfig -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    Write-Host "`n--- Active dns config in config.json ---" -ForegroundColor Cyan
    if ($cfgObj.dns) { Write-Host ($cfgObj.dns | ConvertTo-Json -Depth 6) } else { Write-Host "(none)" -ForegroundColor DarkGray }
    Write-Host "`n--- Active route.rules in config.json ---" -ForegroundColor Cyan
    if ($cfgObj.route -and $cfgObj.route.rules) { Write-Host ($cfgObj.route.rules | ConvertTo-Json -Depth 10) } else { Write-Host "(none)" -ForegroundColor DarkGray }
    Write-Host ""
}

function Test-BypassDomainDiagnostic([string[]]$CandidateDomains = @()) {
    $targets = @(Split-BypassInputs $CandidateDomains)
    if ($targets.Count -eq 0) { $targets = @((Get-BypassConfig).Domains) }
    if ($targets.Count -eq 0) { Write-Warn "No bypass domains configured or specified to test."; return }

    Write-Host ""
    Write-Info "Running Proxy Bypass & DNS Security Diagnostics..."
    $state = Get-RunnerState
    Write-Host "  Task State      : $state" -ForegroundColor $(if ($state -eq "Running") { "Green" } else { "Red" })

    if (Test-Path $TargetConfig) {
        $cfg = Get-Content -Path $TargetConfig -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction SilentlyContinue
        $hasSniffRule = $false; $directRuleCount = 0; $blocksExternalDns = $false
        if ($cfg.route -and $cfg.route.rules) {
            foreach ($r in $cfg.route.rules) {
                if ($r.action -eq "sniff") { $hasSniffRule = $true }
                if ($r.outbound -eq "direct" -and ($r.domain -or $r.domain_suffix -or $r.domain_keyword -or $r.domain_regex)) { $directRuleCount++ }
                if ($r.action -eq "reject" -and $r.port -and ($r.port -contains 853)) { $blocksExternalDns = $true }
            }
        }
        $revMap   = ($cfg.dns -and $cfg.dns.reverse_mapping -eq $true)
        $findProc = ($cfg.route -and $cfg.route.find_process -eq $true)
        $hasUdp = $false; $dohTlsHardened = $false; $directDnsType = "missing"; $svcbHttpsMode = "none"
        if ($cfg.dns -and $cfg.dns.servers) {
            foreach ($s in $cfg.dns.servers) {
                if ($s.type -eq "udp") { $hasUdp = $true }
                if ($s.tag -eq "direct_dns") { $directDnsType = "$($s.type)" }
                if ($s.tag -eq "remote_dns" -and ($s.type -in @("tls", "https")) -and $s.tls -and $s.tls.min_version -eq "1.3" -and $s.tls.utls -and $s.tls.utls.enabled) {
                    $dohTlsHardened = $true
                }
            }
        }
        if ($cfg.dns -and $cfg.dns.rules) {
            foreach ($dr in $cfg.dns.rules) {
                if ($dr.query_type -and ((@($dr.query_type) -contains "HTTPS") -or (@($dr.query_type) -contains 65))) {
                    $svcbHttpsMode = if ($dr.action -eq "predefined" -and $dr.rcode -eq "NOERROR") { "NOERROR" } else { "$($dr.action)" }
                    break
                }
            }
        }
        Write-Host "  Sniff Rule      : $hasSniffRule" -ForegroundColor $(if ($hasSniffRule) { "Green" } else { "Red" })
        Write-Host "  reverse_mapping : $revMap" -ForegroundColor $(if ($revMap) { "Green" } else { "Red" })
        Write-Host "  find_process    : $findProc" -ForegroundColor $(if ($findProc) { "Green" } else { "Yellow" })
        Write-Host "  Direct DNS      : $directDnsType (SVCB/HTTPS=$svcbHttpsMode)" -ForegroundColor $(if ($directDnsType -eq "local" -and $svcbHttpsMode -eq "NOERROR") { "Green" } else { "Yellow" })
        Write-Host "  DoH Hardening   : TLS1.3+uTLS=$dohTlsHardened | No-UDP-Bootstrap=$(-not $hasUdp) | Port853-Drop=$blocksExternalDns" -ForegroundColor $(if ($dohTlsHardened -and -not $hasUdp -and $blocksExternalDns) { "Green" } else { "Yellow" })
        Write-Host "  Direct Rules    : $directRuleCount domain route rule(s) in config.json" -ForegroundColor $(if ($directRuleCount -gt 0) { "Green" } else { "Red" })
    }

    Clear-WindowsDnsCacheQuietly
    foreach ($rawDom in $targets) {
        if ($rawDom -match '^(keyword|regexp):') { Write-Info "Skipping live DNS/HTTPS probe for pattern rule: $rawDom"; continue }; $probeHost = $rawDom -replace '^full:', ''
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
                if (-not [string]::IsNullOrWhiteSpace($raw)) { Sync-BypassChange (Add-BypassEntries -DomainsToAdd @($raw)) }
            }
            "2" {
                Write-Host "Tip: Enter .exe name (steam.exe), full .exe path, or folder ending in \ (C:\Program Files (x86)\Steam\)." -ForegroundColor DarkGray
                $raw = Read-Host "Enter application executable name(s), file path(s), or folder path(s) separated by commas"
                if (-not [string]::IsNullOrWhiteSpace($raw)) {
                    Sync-BypassChange (Add-BypassEntries -AppsToAdd @($raw))
                    Write-Info "Note: Windows resolves OS DNS via svchost.exe. If a bypassed app still hits geo-blocks, also add its domain(s) under [1]."
                }
            }
            "3" {
                $sysExes = @("explorer", "svchost", "dwm", "csrss", "winlogon", "services", "lsass", "smss", "conhost", "cmd", "powershell", "pwsh", "WindowsTerminal", "sing-box", "System", "Idle")
                $procs = @(Get-Process | Where-Object {
                    $_.ProcessName -and ($sysExes -notcontains $_.ProcessName) -and (
                        $_.MainWindowHandle -ne 0 -or
                        ($_.ProcessName -match '(?i)(webhelper|webview|launcher|helper|steam|discord|epic|riot|battle|spotify|qbittorrent|telegram|zoom|teams)')
                    )
                } | Sort-Object ProcessName -Unique)
                if ($procs.Count -eq 0) {
                    Write-Warn "No windowed desktop applications detected."
                } else {
                    Write-Host "`nRunning Desktop Applications:" -ForegroundColor Cyan
                    for ($i = 0; $i -lt $procs.Count; $i++) {
                        $title = if ($procs[$i].MainWindowTitle) { " - $($procs[$i].MainWindowTitle)" } else { "" }
                        Write-Host ("  [{0,2}] {1}.exe{2}" -f ($i + 1), $procs[$i].ProcessName, $title)
                    }
                    Write-Host ""
                    $pickRaw = Read-Host "Enter number(s) separated by commas (e.g. 1,3) or press Enter to cancel"
                    if (-not [string]::IsNullOrWhiteSpace($pickRaw)) {
                        $chosen = @()
                        foreach ($tok in ($pickRaw -split ',')) {
                            $idx = 0
                            if ([int]::TryParse($tok.Trim(), [ref]$idx) -and $idx -ge 1 -and $idx -le $procs.Count) {
                                $chosen += "$($procs[$idx - 1].ProcessName).exe"
                            }
                        }
                        if ($chosen.Count -gt 0) { Sync-BypassChange (Add-BypassEntries -AppsToAdd $chosen) }
                    }
                }
            }
            "4" {
                $raw = Read-Host "Enter domain(s) to remove (comma-separated)"
                if (-not [string]::IsNullOrWhiteSpace($raw)) { Sync-BypassChange (Remove-BypassEntries -DomainsToRemove @($raw)) "Updated $BypassStoreFile." }
            }
            "5" {
                $raw = Read-Host "Enter application(s) to remove (comma-separated)"
                if (-not [string]::IsNullOrWhiteSpace($raw)) { Sync-BypassChange (Remove-BypassEntries -AppsToRemove @($raw)) "Updated $BypassStoreFile." }
            }
            "6" {
                if ((Read-Host "Type YES to clear all bypass domains and applications") -eq "YES") {
                    $prev = Get-BypassConfig
                    $null = Save-BypassConfig -Domains @() -Apps @()
                    Sync-BypassChange ([pscustomobject]@{ Previous = $prev }) "Cleared all bypass rules."
                }
            }
            "7" { Show-CompiledBypassRulesInConfig; Read-Host "Press Enter to return" }
            "8" {
                $testDom = Read-Host "Enter domain or subdomain to test (e.g. www.mrt.ac.lk) [Press Enter to test saved domains]"
                if ([string]::IsNullOrWhiteSpace($testDom)) { Test-BypassDomainDiagnostic } else { Test-BypassDomainDiagnostic -CandidateDomains @($testDom) }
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
    $s = ($InputStr.Trim() -replace '\s+', '').Replace('-', '+').Replace('_', '/')
    switch ($s.Length % 4) { 2 { $s += "==" } 3 { $s += "=" } }
    try { return [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($s)) }
    catch { return "" }
}

function Resolve-EchConfigFromDns([string]$Domain) {
    # Cached: subscription nodes commonly share one SNI.
    if ($null -eq $script:EchCache) { $script:EchCache = @{} }
    if ($script:EchCache.ContainsKey($Domain)) { return $script:EchCache[$Domain] }
    try {
        $resp = Invoke-SafeRestMethod -Uri "https://dns.google/resolve?name=$(Normalize-DomainOrHost $Domain)&type=HTTPS" -TimeoutSec 8
        if ($resp -and $resp.Answer) {
            foreach ($ans in $resp.Answer) {
                if ($ans.type -eq 65 -and $ans.data -match 'ech=([A-Za-z0-9+/=]+)') { $script:EchCache[$Domain] = $Matches[1]; return $Matches[1] }
            }
        }
    } catch {}
    return $null
}

function Parse-QueryStringPreservingPlus([string]$RawQuery) {
    $map = @{}
    if ([string]::IsNullOrWhiteSpace($RawQuery)) { return $map }
    foreach ($pair in ($RawQuery.TrimStart('?') -split '&')) {
        if ([string]::IsNullOrWhiteSpace($pair)) { continue }
        $idx = $pair.IndexOf('=')
        if ($idx -ge 0) {
            $map[[Uri]::UnescapeDataString($pair.Substring(0, $idx)).ToLowerInvariant()] = [Uri]::UnescapeDataString($pair.Substring($idx + 1))
        } else {
            $map[[Uri]::UnescapeDataString($pair).ToLowerInvariant()] = ""
        }
    }
    return $map
}

function Convert-VlessUriToOutbound {
    param([Parameter(Mandatory = $true)][string]$UriString, [Parameter(Mandatory = $true)][string]$Tag)

    $raw = $UriString.Trim()
    if ($raw -notmatch '^vless://([^@]+)@(\[[^\]]+\]|[^:/?#]+):(\d+)(?:/[^?#]*)?(\?[^#]*)?(?:#(.*))?$') {
        throw "Invalid vless:// URI syntax."
    }

    $uuid     = [Uri]::UnescapeDataString($Matches[1]).Trim()
    $server   = Normalize-DomainOrHost $Matches[2]
    $port     = [int]$Matches[3]
    $rawQuery = $Matches[4]
    $fragment = if ($Matches[5]) { [Uri]::UnescapeDataString($Matches[5]).Trim() } else { "" }

    if ([string]::IsNullOrWhiteSpace($uuid) -or [string]::IsNullOrWhiteSpace($server) -or $port -lt 1 -or $port -gt 65535) {
        throw "Invalid UUID, host, or port in vless:// URI."
    }

    $q = Parse-QueryStringPreservingPlus $rawQuery
    $netType  = if ($q.ContainsKey("type") -and $q["type"]) { $q["type"].ToLowerInvariant() } else { "tcp" }
    if ($netType -eq "raw") { $netType = "tcp" }
    $security = if ($q.ContainsKey("security") -and $q["security"]) { $q["security"].ToLowerInvariant() } else { "none" }
    $flow     = if ($q.ContainsKey("flow")) { $q["flow"].Trim() } else { "" }
    if ($flow -eq "xtls-rprx-vision-udp443") { $flow = "xtls-rprx-vision" }

    $dnsStrategyForDial = if ($EnableIpv6) { "prefer_ipv4" } else { "ipv4_only" }
    $outbound = [ordered]@{
        type                    = "vless"
        tag                     = $Tag
        server                  = $server
        server_port             = $port
        uuid                    = $uuid
        packet_encoding         = "xudp"
        connect_timeout         = "5s"
        tcp_keep_alive          = "15s"
        tcp_keep_alive_interval = "15s"
        udp_fragment            = $true
    }
    $serverIpObj = $null
    if (-not [System.Net.IPAddress]::TryParse($server, [ref]$serverIpObj)) {
        $outbound["domain_resolver"] = [ordered]@{
            server   = "direct_dns"
            strategy = $dnsStrategyForDial
        }
    }
    if ($flow -and ($netType -eq "tcp") -and ($security -in @("tls", "reality"))) { $outbound["flow"] = $flow }

    switch ($netType) {
        "tcp" { }
        "ws" {
            $wsPath = if ($q.ContainsKey("path") -and $q["path"]) { $q["path"] } else { "/" }
            $maxEarlyData = 0; $earlyDataHeader = ""
            if ($wsPath -match '^(.*?)([?&]ed=(\d+))(.*)$') {
                $maxEarlyData = [int]$Matches[3]
                $wsPath = (($Matches[1] + $Matches[4]) -replace '\?&', '?').TrimEnd('?', '&')
                if (-not $wsPath) { $wsPath = "/" }
            }
            if ($q.ContainsKey("ed") -and ($q["ed"] -match '^\d+$')) { $maxEarlyData = [int]$q["ed"] }
            if ($q.ContainsKey("eh") -and $q["eh"]) { $earlyDataHeader = $q["eh"] }
            elseif ($maxEarlyData -gt 0) { $earlyDataHeader = "Sec-WebSocket-Protocol" }

            $transport = [ordered]@{ type = "ws"; path = $wsPath }
            $wsHost = if ($q.ContainsKey("host") -and $q["host"]) { $q["host"] } elseif ($q.ContainsKey("sni") -and $q["sni"]) { $q["sni"] } else { "" }
            if ($wsHost) { $transport["headers"] = [ordered]@{ Host = $wsHost } }
            if ($maxEarlyData -gt 0) {
                $transport["max_early_data"] = $maxEarlyData
                $transport["early_data_header_name"] = $earlyDataHeader
            }
            $outbound["transport"] = $transport
        }
        "grpc" {
            $svcName = if ($q.ContainsKey("servicename") -and $q["servicename"]) { $q["servicename"] } elseif ($q.ContainsKey("path") -and $q["path"]) { $q["path"].TrimStart('/') } else { "" }
            $transport = [ordered]@{
                type                  = "grpc"
                idle_timeout          = "60s"
                ping_timeout          = "20s"
                permit_without_stream = $false
            }
            if ($svcName) { $transport["service_name"] = $svcName }
            $outbound["transport"] = $transport
        }
        { $_ -in @("http", "h2") } {
            $transport = [ordered]@{
                type         = "http"
                path         = $(if ($q.ContainsKey("path") -and $q["path"]) { $q["path"] } else { "/" })
                idle_timeout = "15s"
                ping_timeout = "10s"
            }
            if ($q.ContainsKey("host") -and $q["host"]) {
                $transport["host"] = @($q["host"] -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            }
            $outbound["transport"] = $transport
        }
        "httpupgrade" {
            $transport = [ordered]@{ type = "httpupgrade"; path = $(if ($q.ContainsKey("path") -and $q["path"]) { $q["path"] } else { "/" }) }
            if ($q.ContainsKey("host") -and $q["host"]) { $transport["host"] = $q["host"] }
            $outbound["transport"] = $transport
        }
        default { throw "Unsupported VLESS transport type '$netType'." }
    }

    if ($security -in @("tls", "reality")) {
        $sni = if ($q.ContainsKey("sni") -and $q["sni"]) { Normalize-DomainOrHost $q["sni"] }
               elseif ($q.ContainsKey("host") -and $q["host"]) { Normalize-DomainOrHost (($q["host"] -split ',')[0]) }
               else { $server }
        $fp = if ($q.ContainsKey("fp") -and $q["fp"]) { $q["fp"].ToLowerInvariant() } else { "chrome" }

        $tls = [ordered]@{ enabled = $true; server_name = $sni; min_version = "1.3" }
        if ($q.ContainsKey("alpn") -and $q["alpn"]) {
            $alpnList = @($q["alpn"] -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            if ($alpnList.Count -gt 0) { $tls["alpn"] = $alpnList }
        }
        if ($security -eq "reality" -and $fp -eq "none") { $fp = "chrome" }   # sing-box requires uTLS for Reality
        if ($fp -and $fp -ne "none") {
            $tls["utls"] = [ordered]@{ enabled = $true; fingerprint = $fp }
        }

        if ($security -eq "reality") {
            $pbk = if ($q.ContainsKey("pbk")) { $q["pbk"].Trim() } else { "" }
            $sid = if ($q.ContainsKey("sid")) { $q["sid"].Trim() } else { "" }
            if ([string]::IsNullOrWhiteSpace($pbk)) { throw "VLESS Reality link is missing required 'pbk' (public key) parameter." }
            $tls["insecure"] = $false
            $tls["reality"]  = [ordered]@{ enabled = $true; public_key = $pbk; short_id = $sid }
        } else {
            $wantsInsecure = (($q.ContainsKey("allowinsecure") -and ($q["allowinsecure"] -in @("1", "true", "yes"))) -or
                              ($q.ContainsKey("insecure")      -and ($q["insecure"]      -in @("1", "true", "yes"))))
            if ($wantsInsecure -and $AllowInsecureTls) {
                Write-Warn "Security notice: allowInsecure enabled on '$Tag' via explicit -AllowInsecureTls flag."
                $tls["insecure"] = $true
            } else {
                if ($wantsInsecure) { Write-Warn "Security hardening: Ignored allowInsecure=1 on '$Tag' (pass -AllowInsecureTls to override)." }
                $tls["insecure"] = $false
            }
        }

        if ($q.ContainsKey("ech") -and -not [string]::IsNullOrWhiteSpace($q["ech"])) {
            $echVal = $q["ech"].Trim()
            $echConfigB64 = if ($echVal -in @("1", "true", "yes")) { Resolve-EchConfigFromDns -Domain $sni } elseif ($echVal.Length -gt 16) { $echVal } else { $null }
            if ($echConfigB64) {
                $tls["ech"] = [ordered]@{ enabled = $true; config = @("-----BEGIN ECH CONFIGS-----", $echConfigB64, "-----END ECH CONFIGS-----") }
            }
        }

        $outbound["tls"] = $tls
        if ($EnableMux -and -not $flow -and ($netType -in @("tcp", "ws", "httpupgrade"))) {
            $outbound["multiplex"] = [ordered]@{ enabled = $true; protocol = "h2mux"; max_connections = 4; min_streams = 4; padding = $true }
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
        if ($decoded -match '(?i)vless://') { $trimmed = $decoded }
    }
    # Commas and semicolons are legal inside a link (alpn=h2,http/1.1); they only separate links when another link follows.
    return @([regex]::Matches($trimmed, '(?i)vless://(?:(?![,;]+vless://)[^\s"<>])+') | ForEach-Object { $_.Value.TrimEnd(',', ';', "'") })
}

function New-DoHServer([string]$Tag, [string]$ServerIp, [string]$Sni, [string]$Detour = "") {
    $srv = [ordered]@{
        type                    = "https"
        tag                     = $Tag
        server                  = $ServerIp
        path                    = "/dns-query"
        connect_timeout         = "5s"
        tcp_keep_alive          = "15s"
        tcp_keep_alive_interval = "15s"
    }
    if ($Detour) { $srv["detour"] = $Detour }
    $srv["tls"] = [ordered]@{
        enabled     = $true
        server_name = $Sni
        min_version = "1.3"
        utls        = [ordered]@{ enabled = $true; fingerprint = "chrome" }
    }
    return $srv
}

function New-DoTServer([string]$Tag, [string]$ServerIp, [string]$Sni, [string]$Detour = "", [int]$Port = 853) {
    $srv = [ordered]@{
        type                    = "tls"
        tag                     = $Tag
        server                  = $ServerIp
        server_port             = $Port
        connect_timeout         = "5s"
        tcp_keep_alive          = "15s"
        tcp_keep_alive_interval = "15s"
    }
    if ($Detour) { $srv["detour"] = $Detour }
    $srv["tls"] = [ordered]@{
        enabled     = $true
        server_name = $Sni
        min_version = "1.3"
        utls        = [ordered]@{ enabled = $true; fingerprint = "chrome" }
    }
    return $srv
}

function Build-SingBoxConfigFromVless([string[]]$VlessLinks) {
    if (-not $VlessLinks -or $VlessLinks.Count -eq 0) { throw "No valid vless:// links found to generate config.json." }

    $nodeOutbounds = @(); $nodeTags = @(); $proxyDomains = @(); $proxyIpCidrs = @(); $usedTags = @{}
    # Parse each link once: one unsupported node must not reject a whole subscription.
    $valid = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $VlessLinks.Count; $i++) {
        try {
            $valid.Add((Convert-VlessUriToOutbound -UriString $VlessLinks[$i] -Tag "vless-$($i + 1)"))
        } catch {
            if ($VlessLinks.Count -eq 1) { throw }
            Write-Warn "Skipping node $($i + 1): $_"
        }
    }
    if ($valid.Count -eq 0) { throw "None of the $($VlessLinks.Count) vless:// links could be used." }

    for ($i = 0; $i -lt $valid.Count; $i++) {
        $parsed = $valid[$i]
        $parsed.Outbound["tag"] = if ($valid.Count -eq 1) { "proxy" } else { "vless-$($i + 1)" }
        if ($parsed.Remark -match '^vless-\d+$') { $parsed.Remark = "" }   # placeholder, not a real remark

        if ($valid.Count -gt 1 -and -not [string]::IsNullOrWhiteSpace($parsed.Remark)) {
            $cleanRemark = ($parsed.Remark -replace '[^\w\-\.\(\)\[\] ]', '').Trim()
            if ($cleanRemark.Length -gt 36) { $cleanRemark = $cleanRemark.Substring(0, 36).Trim() }
            if ($cleanRemark -and ($cleanRemark -notin @("proxy", "auto", "direct", "block"))) {
                $candidateTag = $cleanRemark; $suffix = 2
                while ($usedTags.ContainsKey($candidateTag.ToLowerInvariant())) {
                    $candidateTag = "$cleanRemark ($suffix)"; $suffix++
                }
                $parsed.Outbound["tag"] = $candidateTag
            }
        }

        $finalTag = $parsed.Outbound["tag"]
        for ($n = 2; $usedTags.ContainsKey($finalTag.ToLowerInvariant()); $n++) { $finalTag = "$($parsed.Outbound['tag']) ($n)" }
        $parsed.Outbound["tag"] = $finalTag
        $usedTags[$finalTag.ToLowerInvariant()] = $true
        $nodeOutbounds += $parsed.Outbound
        $nodeTags      += $finalTag

        $ipTest = $null
        if ([System.Net.IPAddress]::TryParse($parsed.Server, [ref]$ipTest)) {
            $cidr = if ($ipTest.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) { "$($parsed.Server)/128" } else { "$($parsed.Server)/32" }
            if ($proxyIpCidrs -notcontains $cidr) { $proxyIpCidrs += $cidr }
        } elseif ($proxyDomains -notcontains $parsed.Server) {
            $proxyDomains += $parsed.Server
        }
    }

    $outbounds = @()
    if ($nodeOutbounds.Count -gt 1) {
        $outbounds += [ordered]@{ type = "selector"; tag = "proxy"; outbounds = (@("auto") + $nodeTags); default = "auto" }
        $outbounds += [ordered]@{
            type         = "urltest"
            tag          = "auto"
            outbounds    = $nodeTags
            url          = "https://cp.cloudflare.com/generate_204"
            interval     = "3m"
            tolerance    = 150
            idle_timeout = "15m"
        }
    }
    $outbounds += $nodeOutbounds
    $directDialStrategy = if ($EnableIpv6) { "prefer_ipv4" } else { "ipv4_only" }
    $outbounds += [ordered]@{
        type                    = "direct"
        tag                     = "direct"
        connect_timeout         = "5s"
        tcp_keep_alive          = "15s"
        tcp_keep_alive_interval = "15s"
        udp_fragment            = $true
        domain_resolver         = [ordered]@{
            server   = "direct_dns"
            strategy = $directDialStrategy
        }
    }

    $lists = Build-BypassRuleLists (Get-BypassConfig)

    $ncsiDomains = @("dns.msftncsi.com", "www.msftconnecttest.com")
    $dnsRuleList = New-Object System.Collections.Generic.List[object]
    $dnsRuleList.Add([ordered]@{ action = "predefined"; rcode = "NOERROR"; query_type = @(64, 65) })
    $dnsRuleList.Add([ordered]@{ action = "route"; domain = $ncsiDomains; server = "direct_dns" })
    if ($proxyDomains.Count -gt 0) {
        $dnsRuleList.Add([ordered]@{ action = "route"; domain = @($proxyDomains); server = "direct_dns" })
    }
    $bypassDnsEntries = New-BypassRuleEntries -Lists $lists -ActionKey "server" -ActionTarget "direct_dns" -IncludeRouteAction
    foreach ($entry in @($bypassDnsEntries)) {
        if ($entry -is [System.Array]) {
            foreach ($sub in $entry) { if ($null -ne $sub) { $dnsRuleList.Add($sub) } }
        } elseif ($null -ne $entry) {
            $dnsRuleList.Add($entry)
        }
    }
    $dnsRules = $dnsRuleList.ToArray()

    $routeRuleList = New-Object System.Collections.Generic.List[object]
    $routeRuleList.Add([ordered]@{ ip_cidr = @("172.18.0.1/32", "fdfe:dcba:9876::1/128"); action = "reject"; method = "drop" })
    $routeRuleList.Add([ordered]@{ port = @(53); action = "hijack-dns"; process_name = @("sing-box.exe") })
    $routeRuleList.Add([ordered]@{ outbound = "direct"; process_name = @("sing-box.exe") })
    $routeRuleList.Add((New-QuicRejectRule $lists))
    $routeRuleList.Add([ordered]@{ action = "sniff"; timeout = "300ms" })
    $routeRuleList.Add([ordered]@{
        type   = "logical"
        mode   = "or"
        rules  = @([ordered]@{ port = @(53) }, [ordered]@{ protocol = @("dns") })
        action = "hijack-dns"
    })
    $routeRuleList.Add([ordered]@{ outbound = "direct"; ip_is_private = $true })
    if ($proxyIpCidrs.Count -gt 0) {
        $routeRuleList.Add([ordered]@{ outbound = "direct"; ip_cidr = @($proxyIpCidrs) })
    }
    $bypassRouteEntries = New-BypassRuleEntries -Lists $lists -ActionKey "outbound" -ActionTarget "direct"
    foreach ($entry in @($bypassRouteEntries)) {
        if ($entry -is [System.Array]) {
            foreach ($sub in $entry) { if ($null -ne $sub) { $routeRuleList.Add($sub) } }
        } elseif ($null -ne $entry) {
            $routeRuleList.Add($entry)
        }
    }
    $routeRuleList.Add([ordered]@{ network = @("udp"); port = @(135, 137, 138, 139, 5353); action = "reject"; method = "drop" })
    $routeRuleList.Add([ordered]@{ ip_cidr = @("224.0.0.0/3", "ff00::/8"); action = "reject"; method = "drop" })
    $routeRuleList.Add([ordered]@{ port = @(853); action = "reject"; no_drop = $true })
    $routeRuleList.Add([ordered]@{
        ip_cidr = @(
            "1.1.1.1/32", "1.0.0.1/32",
            "8.8.8.8/32", "8.8.4.4/32",
            "9.9.9.9/32", "149.112.112.112/32",
            "2606:4700:4700::1111/128", "2606:4700:4700::1001/128",
            "2001:4860:4860::8888/128", "2001:4860:4860::8844/128",
            "2620:fe::fe/128", "2620:fe::9/128"
        )
        port    = @(53, 853)
        action  = "reject"
        no_drop = $true
    })
    if (-not $EnableIpv6) {
        $routeRuleList.Add([ordered]@{ ip_version = 6; action = "reject"; no_drop = $true })
    }
    $routeRules = $routeRuleList.ToArray()

    $directDnsServers = switch ($DirectDns) {
        "quad9" {
            @(
                (New-DoHServer -Tag "direct_dns"        -ServerIp "9.9.9.9" -Sni "dns.quad9.net"),
                (New-DoHServer -Tag "direct_dns_backup" -ServerIp "149.112.112.112" -Sni "dns.quad9.net")
            )
        }
        "google" {
            @(
                (New-DoHServer -Tag "direct_dns"        -ServerIp "8.8.8.8" -Sni "dns.google"),
                (New-DoHServer -Tag "direct_dns_backup" -ServerIp "8.8.4.4" -Sni "dns.google")
            )
        }
        "local" {
            @(
                [ordered]@{ type = "local"; tag = "direct_dns" }
            )
        }
        default {
            @(
                (New-DoHServer -Tag "direct_dns"        -ServerIp "1.1.1.1" -Sni "cloudflare-dns.com"),
                (New-DoHServer -Tag "direct_dns_backup" -ServerIp "1.0.0.1" -Sni "cloudflare-dns.com")
            )
        }
    }

    $dnsServers = @($directDnsServers) + @(
        (New-DoHServer -Tag "remote_dns"        -ServerIp "8.8.8.8" -Sni "dns.google" -Detour "proxy"),
        (New-DoHServer -Tag "remote_dns_backup" -ServerIp "8.8.4.4" -Sni "dns.google" -Detour "proxy")
    )

    $dnsStrategy = if ($EnableIpv6) { "prefer_ipv4" } else { "ipv4_only" }
    $tunAddress  = if ($EnableIpv6) { @("172.18.0.1/30", "fdfe:dcba:9876::1/126") } else { @("172.18.0.1/30") }

    $tunInbound = [ordered]@{
        type           = "tun"
        tag            = "singbox_tun"
        interface_name = "singbox_tun"
        address        = $tunAddress
        mtu            = 9000
        auto_route     = $true
        strict_route   = $true
    }
    if (-not (Test-SingBoxVersionAtLeast -Major 1 -Minor 15)) {
        $tunInbound["stack"] = "mixed"
    }

    $configObj = [ordered]@{
        log = [ordered]@{ level = "warn"; timestamp = $true }
        dns = [ordered]@{
            servers         = $dnsServers
            rules           = $dnsRules
            final           = "remote_dns"
            strategy        = $dnsStrategy
            cache_capacity  = 4096
            optimistic      = $true
            reverse_mapping = $true
        }
        inbounds = @($tunInbound)
        outbounds = $outbounds
        route = [ordered]@{
            auto_detect_interface   = $true
            find_process            = $true
            default_domain_resolver = [ordered]@{
                server   = "direct_dns"
                strategy = $dnsStrategy
            }
            rules                   = $routeRules
            final                   = "proxy"
        }
        experimental = [ordered]@{
            cache_file = [ordered]@{
                enabled   = $true
                store_dns = $true
            }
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
        $hit = Select-String -Path $FilePath -Pattern '^\$ScriptVersion\s*=\s*"([^"]+)"' | Select-Object -First 1
        if ($hit) { return $hit.Matches[0].Groups[1].Value }
    } catch {}
    return "1.x"
}

function Get-ScriptMetadata {
    $installedVer = if (Test-Path $LocalScript) { Get-ScriptVersionFromFile $LocalScript } else { $ScriptVersion }
    $installedSha = if (Test-Path $LocalScript) { (Get-FileHash -Path $LocalScript -Algorithm SHA256).Hash } else { "" }
    $meta = [ordered]@{ version = $installedVer; sha256 = $installedSha; commitSha = ""; source = "local"; updatedAt = "" }
    if (Test-Path $ScriptMetaFile) {
        try {
            $saved = Get-Content -Path $ScriptMetaFile -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            if ($saved.commitSha) { $meta.commitSha = "$($saved.commitSha)" }
            if ($saved.source)    { $meta.source    = "$($saved.source)" }
            if ($saved.updatedAt) { $meta.updatedAt = "$($saved.updatedAt)" }
            if ($saved.sha256 -and $installedSha -and ($saved.sha256 -ne $installedSha)) {
                $meta.commitSha = ""; $meta.source = "local-modified"
            }
        } catch {}
    }
    return [pscustomobject]$meta
}

function Save-ScriptMetadata([string]$Version, [string]$Sha256, [string]$CommitSha = "", [string]$Source = "local") {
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
    Remove-Item (Join-Path $InstallDir "singbox.cmd") -Force -ErrorAction SilentlyContinue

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
    # Repair installs made by earlier versions, which locked these to Administrators only.
    foreach ($p in @($LocalScript, $ExePath, $CronetDll)) { Protect-SensitiveFile $p -AllowUsersRead }

    $shimPath = Join-Path $binDir "sing-box.cmd"
    $existingShim = if (Test-Path $shimPath) { (Get-Content -Path $shimPath -Raw -ErrorAction SilentlyContinue).Trim() } else { "" }
    if ($existingShim -ne $shimContent.Trim()) {
        Set-Content -Path $shimPath -Value $shimContent -Encoding ASCII
    }

    $machinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
    $pathEntries = @($machinePath -split ";" | Where-Object {
        $_ -and ($_.Trim() -ne "") -and ($_.TrimEnd("\") -ine $InstallDir.TrimEnd("\")) -and ($_.TrimEnd("\") -ine $binDir.TrimEnd("\"))
    })
    $newPath = ($pathEntries + $binDir) -join ";"
    if ($machinePath -ne $newPath) { [Environment]::SetEnvironmentVariable("Path", $newPath, "Machine") }
    if ($env:Path -notlike "*$binDir*") { $env:Path = "$env:Path;$binDir" }
}

function Resolve-GitHubScriptSpec([string]$Url) {
    $clean = $Url.Trim()
    if ($clean -match '^https://raw\.githubusercontent\.com/([^/]+)/([^/]+)/([^/]+)/(.+)$' -or
        $clean -match '^https://github\.com/([^/]+)/([^/]+)/(?:blob|raw)/([^/]+)/(.+)$') {
        return [pscustomobject]@{ IsGitHub = $true; Owner = $Matches[1]; Repo = $Matches[2]; Ref = $Matches[3]; Path = $Matches[4] }
    }
    return [pscustomobject]@{ IsGitHub = $false }
}

function Install-StagedManagerScript {
    param([Parameter(Mandatory = $true)][string]$StagedPath, [string]$CommitSha = "", [string]$SourceLabel = "local", [switch]$QuietIfUnchanged)

    if (-not (Test-Path $StagedPath)) { throw "Staged script file missing at $StagedPath." }
    $fileSize = (Get-Item $StagedPath).Length
    if ($fileSize -lt 2048) { throw "Downloaded script is unexpectedly small ($fileSize bytes); aborting update." }

    $rawText = (Get-Content -Path $StagedPath -Raw -Encoding UTF8).TrimStart([char]0xFEFF)
    if ($rawText -match "(?i)^\s*(<!DOCTYPE|<html|\{)") { throw "Remote source returned non-PowerShell content instead of install.ps1." }
    [System.IO.File]::WriteAllText($StagedPath, ($rawText -replace "`r?`n", "`r`n"), (New-Object System.Text.UTF8Encoding($false)))

    Test-PowerShellSyntax $StagedPath

    $newHash = (Get-FileHash -Path $StagedPath -Algorithm SHA256).Hash
    $oldHash = if (Test-Path $LocalScript) { (Get-FileHash -Path $LocalScript -Algorithm SHA256).Hash } else { "" }
    $newVer  = Get-ScriptVersionFromFile $StagedPath
    $oldVer       = if (Test-Path $LocalScript) { Get-ScriptVersionFromFile $LocalScript } else { $null }
    $oldSchemaVer = Get-ScriptConfigSchemaVersion $LocalScript
    $newSchemaVer = Get-ScriptConfigSchemaVersion $StagedPath

    if ($newHash -eq $oldHash) {
        Remove-Item -Path $StagedPath -Force -ErrorAction SilentlyContinue
        if (-not $QuietIfUnchanged) {
            $shaNote = if ($CommitSha) { ", commit $($CommitSha.Substring(0, [Math]::Min(7, $CommitSha.Length)))" } else { "" }
            Write-Info "Manager script is already up to date (v$newVer$shaNote)."
        }
        return $false
    }

    Invoke-AtomicFileReplace -StagedPath $StagedPath -DestinationPath $LocalScript -BackupPath $BackupScript -RestrictAcl -AllowUsersRead
    Save-ScriptMetadata -Version $newVer -Sha256 $newHash -CommitSha $CommitSha -Source $SourceLabel
    Ensure-CliWrapperAndPath

    if ($newSchemaVer -gt $oldSchemaVer) { $script:PendingConfigSchemaUpgrade = $true }
    $verTransition = if ($oldVer -and ($oldVer -ne $newVer)) { "v$oldVer -> v$newVer" } else { "v$newVer" }
    $commitNote    = if ($CommitSha) { " [commit $($CommitSha.Substring(0, [Math]::Min(7, $CommitSha.Length)))]" } else { "" }
    Write-Ok "Updated manager script ($verTransition$commitNote) via $SourceLabel."
    return $true
}

function Sync-LocalScriptToInstallDir {
    try { Ensure-CliWrapperAndPath } catch { Write-Warn "Could not configure 'sing-box' CLI wrapper in PATH: $_" }
    if (-not $PSCommandPath -or -not (Test-Path $PSCommandPath)) { return $false }
    try {
        $resolvedSrc = (Resolve-Path $PSCommandPath).Path
        $resolvedDst = if (Test-Path $LocalScript) { (Resolve-Path $LocalScript).Path } else { $LocalScript }
        if ($resolvedSrc.Equals($resolvedDst, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }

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
    if (-not (Test-ValidHttpsUri $cleanUrl)) { throw "Invalid -ScriptUrl '$cleanUrl'. Set -ScriptUrl to a valid https:// URL." }

    New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
    $staged = Join-Path $TempDir "install.remote.staged.ps1"
    $spec   = Resolve-GitHubScriptSpec $cleanUrl
    $errors = @()

    if ($spec.IsGitHub) {
        $commitSha = ""; $targetRef = $spec.Ref
        try {
            $commitObj = Invoke-SafeRestMethod -Uri "https://api.github.com/repos/$($spec.Owner)/$($spec.Repo)/commits/$($spec.Ref)" -TimeoutSec 12
            if ($commitObj -and $commitObj.sha -and ($commitObj.sha -match '^[0-9a-fA-F]{40}$')) {
                $commitSha = $commitObj.sha.ToLowerInvariant()
                $targetRef = $commitSha
            }
        } catch { $errors += "GitHub commits API: $_" }

        foreach ($src in @(
            @{ Label = "raw.githubusercontent.com"; Url = "https://raw.githubusercontent.com/$($spec.Owner)/$($spec.Repo)/$targetRef/$($spec.Path)" },
            @{ Label = "github.com/raw";            Url = "https://github.com/$($spec.Owner)/$($spec.Repo)/raw/$targetRef/$($spec.Path)" }
        )) {
            try {
                $null = Invoke-SafeWebRequest -Uri $src.Url -OutFile $staged -TimeoutSec 15
                return (Install-StagedManagerScript -StagedPath $staged -CommitSha $commitSha -SourceLabel $src.Label)
            } catch {
                $errors += "$($src.Label): $_"
                Remove-Item $staged -Force -ErrorAction SilentlyContinue
            }
        }

        try {
            $encRef     = [Uri]::EscapeDataString($spec.Ref)
            $contentObj = Invoke-SafeRestMethod -Uri "https://api.github.com/repos/$($spec.Owner)/$($spec.Repo)/contents/$($spec.Path)?ref=$encRef" -TimeoutSec 15
            if ($contentObj -and $contentObj.content -and ($contentObj.encoding -eq "base64")) {
                [System.IO.File]::WriteAllBytes($staged, [Convert]::FromBase64String(($contentObj.content -replace '\s+', '')))
                return (Install-StagedManagerScript -StagedPath $staged -CommitSha $commitSha -SourceLabel "api.github.com/contents")
            }
            throw "Unexpected payload from GitHub Contents API."
        } catch {
            $msg = "$_"
            if ($msg -match "403|429|rate limit") { $msg += " (GitHub API rate limit reached; retry in a few minutes)" }
            $errors += "api.github.com/contents: $msg"
            Remove-Item $staged -Force -ErrorAction SilentlyContinue
        }

        throw "All GitHub script update sources failed:`n  - $($errors -join "`n  - ")"
    } else {
        $null = Invoke-SafeWebRequest -Uri $cleanUrl -OutFile $staged -Headers @{ "User-Agent" = "sing-box-installer"; "Cache-Control" = "no-cache" } -TimeoutSec 15
        return (Install-StagedManagerScript -StagedPath $staged -SourceLabel $cleanUrl)
    }
}

function Get-ReloadArguments {
    $reloadArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$LocalScript`"")
    if ($DirectDns -ne "local")                      { $reloadArgs += @("-DirectDns", "`"$DirectDns`"") }
    if ($EnableIpv6)                            { $reloadArgs += "-EnableIpv6" }
    if ($EnableMux)                             { $reloadArgs += "-EnableMux" }
    if ($AllowInsecureTls)                      { $reloadArgs += "-AllowInsecureTls" }
    if ($InstallDir -ne $DefaultInstallDir)     { $reloadArgs += @("-InstallDir", "`"$InstallDir`"") }
    if ($ServiceName -ne $DefaultServiceName)   { $reloadArgs += @("-ServiceName", "`"$ServiceName`"") }
    if ($ScriptUrl -ne $DefaultScriptUrl)       { $reloadArgs += @("-ScriptUrl", "`"$ScriptUrl`"") }
    return $reloadArgs
}

function Restart-ManagerScript {
    param([switch]$TriggerConfigUpgradePrompt)
    if (-not (Test-Path $LocalScript)) { return }
    Write-Info "Reloading updated manager script ($LocalScript)..."
    $reloadArgs = @(Get-ReloadArguments)
    if ($TriggerConfigUpgradePrompt) { $reloadArgs += "-PromptConfigUpgrade" }
    & powershell.exe @reloadArgs
}

function Get-SingBoxReleaseFromWebPage {
    # Fallback for when api.github.com refuses us (60 req/h per IP, easily exhausted on a shared proxy exit IP).
    # github.com pages are not subject to that limit. /releases/latest lists the newest stable tag, and
    # /releases/expanded_assets/<tag> lists the assets together with their SHA-256 digests.
    $ua = @{ "User-Agent" = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) sing-box-installer" }
    $page = Invoke-SafeWebRequest -Uri "https://github.com/SagerNet/sing-box/releases/latest" -Headers $ua -TimeoutSec 20
    $html = if ($page -is [string]) { $page } else { "$($page.Content)" }

    $tag = $null
    if ($html -match 'expanded_assets/(v[0-9][0-9A-Za-z.\-]*)') { $tag = $Matches[1] }
    elseif ($html -match 'releases/tag/(v[0-9][0-9A-Za-z.\-]*)') { $tag = $Matches[1] }
    if (-not $tag) { throw "Could not determine the latest release tag from github.com." }

    $assetPage = Invoke-SafeWebRequest -Uri "https://github.com/SagerNet/sing-box/releases/expanded_assets/$tag" -Headers $ua -TimeoutSec 20
    $assetHtml = if ($assetPage -is [string]) { $assetPage } else { "$($assetPage.Content)" }

    $assets = @()
    foreach ($chunk in ($assetHtml -split '<li ')) {
        if ($chunk -match 'href="(/SagerNet/sing-box/releases/download/[^"]+/([^"/]+))"') {
            $href = $Matches[1]; $name = $Matches[2]
            $digest = ""
            if ($chunk -match '(?i)sha256:([0-9a-f]{64})') { $digest = "sha256:" + $Matches[1] }
            $assets += [pscustomobject]@{ name = $name; browser_download_url = "https://github.com$href"; digest = $digest }
        }
    }
    if ($assets.Count -eq 0) { throw "No release assets found on the github.com release page for $tag." }
    return [pscustomobject]@{ tag_name = $tag; assets = $assets }
}

function Get-SingBoxRelease([string]$Channel = "stable", [string]$Arch = (Get-CpuArch)) {
    $apiError = ""
    try {
        $rel = Invoke-SafeRestMethod -Uri "https://api.github.com/repos/SagerNet/sing-box/releases/latest"
        if ($rel -and $rel.tag_name) { return $rel }
        $apiError = "unexpected API payload"
    } catch {
        $apiError = "$_"
    }
    Write-Warn "GitHub API unavailable ($apiError); falling back to the github.com release page..."
    try {
        return (Get-SingBoxReleaseFromWebPage)
    } catch {
        throw "Failed to fetch latest stable sing-box release (API: $apiError | web fallback: $_)"
    }
}

# Compares two sing-box version strings. Returns -1, 0 or 1, or $null when either side is not parseable.
# A pre-release (1.15.0-beta.1) sorts below its final release (1.15.0).
function Compare-SingBoxVersion([string]$A, [string]$B) {
    $parse = {
        param([string]$v)
        if ($v.Trim() -match '^v?(\d+)\.(\d+)\.(\d+)(?:-(.+))?$') {
            return [pscustomobject]@{ Core = [version]("{0}.{1}.{2}" -f $Matches[1], $Matches[2], $Matches[3]); Pre = "$($Matches[4])" }
        }
        return $null
    }
    $pa = & $parse $A
    $pb = & $parse $B
    if (($null -eq $pa) -or ($null -eq $pb)) { return $null }
    $c = $pa.Core.CompareTo($pb.Core)
    if ($c -ne 0) { return [Math]::Sign($c) }
    if ($pa.Pre -eq $pb.Pre) { return 0 }
    if (-not $pa.Pre) { return 1 }
    if (-not $pb.Pre) { return -1 }
    return [Math]::Sign([string]::CompareOrdinal($pa.Pre, $pb.Pre))
}

# Extracts only sing-box.exe and libcronet.dll (flat) instead of the whole archive.
# Faster than Expand-Archive on Windows PowerShell 5.1, and only the leaf name is used (no path traversal).
function Expand-SingBoxArchive([string]$ZipPath, [string]$DestDir) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $DestDir -Force | Out-Null
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        foreach ($entry in $zip.Entries) {
            if ($entry.Name -in @("sing-box.exe", "libcronet.dll")) {
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, (Join-Path $DestDir $entry.Name), $true)
            }
        }
    } finally {
        $zip.Dispose()
    }
}

# Verifies the downloaded archive. Current sing-box releases ship NO .sha256sum file; GitHub publishes a
# per-asset "digest" ("sha256:<hex>") through the API and the release page instead, so that is checked first.
function Verify-ReleaseSha256([object]$Release, [object]$Asset, [string]$LocalZipPath) {
    $assetName    = "$($Asset.name)"
    $actualHash   = (Get-FileHash -Path $LocalZipPath -Algorithm SHA256).Hash.ToUpperInvariant()
    $expectedHash = $null
    $hashSource   = ""

    $digest = if ($Asset.PSObject.Properties.Name -contains "digest") { "$($Asset.digest)" } else { "" }
    if ($digest -match '(?i)^sha256:([0-9a-f]{64})$') {
        $expectedHash = $Matches[1].ToUpperInvariant()
        $hashSource   = "GitHub asset digest"
    } else {
        $shaAsset = $Release.assets | Where-Object { $_.name -match "\.sha256sum$" } | Select-Object -First 1
        if ($shaAsset) {
            $shaFile = Join-Path $TempDir $shaAsset.name
            $null = Invoke-SafeWebRequest -Uri $shaAsset.browser_download_url -OutFile $shaFile -TimeoutSec 20
            $matchLine = Get-Content $shaFile | Where-Object { $_ -match "\b$([regex]::Escape($assetName))\s*$" } | Select-Object -First 1
            if (-not $matchLine) { throw "Could not find SHA256 entry for $assetName in $($shaAsset.name)." }
            $expectedHash = ($matchLine.Trim() -split "\s+")[0].ToUpperInvariant()
            $hashSource   = $shaAsset.name
        }
    }

    if (-not $expectedHash) {
        Write-Warn "Release $($Release.tag_name) publishes no SHA256 digest for $assetName; integrity could not be verified."
        return
    }
    if ($actualHash -ne $expectedHash) { throw "SHA256 mismatch for $assetName! Expected $expectedHash, got $actualHash." }
    Write-Ok "Verified SHA256 checksum for $assetName ($hashSource)."
}

function Install-SingBoxBinary {
    param(
        [switch]$SkipIfLatest,
        [string]$Channel = "stable",
        [object]$PrefetchedRelease = $null
    )

    $arch = Get-CpuArch
    Write-Info "Checking latest sing-box stable release metadata ($arch)..."

    $release = if ($PrefetchedRelease -and $PrefetchedRelease.tag_name) {
        $PrefetchedRelease
    } else {
        Get-SingBoxRelease -Channel $Channel -Arch $arch
    }
    $latestVer  = $release.tag_name.TrimStart("v")
    $currentVer = Get-InstalledSingBoxVersion

    if ($SkipIfLatest -and $currentVer -and (Test-Path $ExePath)) {
        $cmp = Compare-SingBoxVersion $currentVer $latestVer
        if (($null -ne $cmp) -and ($cmp -ge 0)) {
            if ($cmp -eq 0) {
                Write-Ok "sing-box is already at the latest stable version (v$currentVer); keeping active connection untouched."
            } else {
                Write-Ok "Installed sing-box v$currentVer is newer than the latest stable release (v$latestVer); keeping it."
            }
            return $false
        }
    }

    $asset = $release.assets | Where-Object { $_.name -match "windows-$arch\.zip$" } | Select-Object -First 1
    if (-not $asset) { throw "Could not find windows-$arch asset in release $($release.tag_name)." }

    New-Item -ItemType Directory -Path $InstallDir, $TempDir -Force | Out-Null
    $stageDir = Join-Path $TempDir ("core-stage-" + [Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $stageDir -Force | Out-Null

    $zipFile      = Join-Path $stageDir $asset.name
    $extractDir   = Join-Path $stageDir "extracted"
    $wasRunning   = ((Get-RunnerState) -eq "Running")
    $hasBackup    = $false
    $hasDllBackup = $false

    try {
        Write-Info "Downloading $($asset.name) ($($release.tag_name)) while active connection stays online..."
        $null = Invoke-SafeWebRequest -Uri $asset.browser_download_url -OutFile $zipFile -TimeoutSec 120
        Verify-ReleaseSha256 -Release $release -Asset $asset -LocalZipPath $zipFile

        Expand-SingBoxArchive -ZipPath $zipFile -DestDir $extractDir
        $extractedExe = Get-ChildItem -Path $extractDir -Filter "sing-box.exe" -Recurse | Select-Object -First 1
        if (-not $extractedExe) { throw "sing-box.exe not found inside archive." }
        # NaiveProxy outbounds need libcronet.dll next to sing-box.exe (shipped in every Windows release since 1.13).
        $extractedDll = Get-ChildItem -Path $extractDir -Filter "libcronet.dll" -Recurse | Select-Object -First 1

        if (Test-Path $TargetConfig) {
            Write-Info "Validating config.json against staged sing-box v$latestVer before cutover..."
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            try {
                $chkOut = & $extractedExe.FullName check -c $TargetConfig -D $InstallDir 2>&1
                $chkCode = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $prevEap
            }
            if ($chkCode -ne 0) {
                throw "Staged sing-box v$latestVer failed config validation (current core left running):`n$($chkOut -join "`n")"
            }
        }

        if (Test-Path $ExePath) {
            if (Test-Path $BackupExe) { Remove-Item -Path $BackupExe -Force -ErrorAction SilentlyContinue }
            Move-Item -Path $ExePath -Destination $BackupExe -Force
            $hasBackup = $true
        }
        Copy-Item -Path $extractedExe.FullName -Destination $ExePath -Force
        Protect-SensitiveFile $ExePath -AllowUsersRead

        if ($extractedDll) {
            # Renaming is allowed while the DLL is loaded by the running core; overwriting it in place is not.
            if (Test-Path $CronetDll) {
                if (Test-Path $BackupCronetDll) { Remove-Item -Path $BackupCronetDll -Force -ErrorAction SilentlyContinue }
                Move-Item -Path $CronetDll -Destination $BackupCronetDll -Force
                $hasDllBackup = $true
            }
            Copy-Item -Path $extractedDll.FullName -Destination $CronetDll -Force
            Protect-SensitiveFile $CronetDll -AllowUsersRead
        }

        if ($wasRunning) {
            Write-Info "Swapping active core to v$latestVer (sub-second handover)..."
            Stop-RunnerCleanly
            Start-And-VerifyRunner
        }

        Write-Ok "Installed sing-box $($release.tag_name) to $ExePath"
        return $true
    }
    catch {
        Write-Warn "Core update to v$latestVer failed: $_"
        if (($hasBackup -and (Test-Path $BackupExe)) -or ($hasDllBackup -and (Test-Path $BackupCronetDll))) {
            Write-Warn "Rolling back to previous sing-box.exe.bak..."
            Stop-RunnerCleanly
            if ($hasBackup -and (Test-Path $BackupExe)) { Move-Item -Path $BackupExe -Destination $ExePath -Force }
            if ($hasDllBackup -and (Test-Path $BackupCronetDll)) { Move-Item -Path $BackupCronetDll -Destination $CronetDll -Force }
            if ($wasRunning) { Start-And-VerifyRunner }
        }
        throw
    }
    finally {
        Remove-Item -Path $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Test-SingBoxConfigFile([string]$PathToCheck) {
    if (-not (Test-Path $PathToCheck)) { throw "Config file not found at $PathToCheck." }
    Write-Info "Validating $PathToCheck..."
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $output = & $ExePath check -c $PathToCheck -D $InstallDir 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    if ($exitCode -ne 0) { throw "Configuration validation failed:`n$($output -join "`n")" }

    try {
        $cfgObj = Get-Content $PathToCheck -Raw | ConvertFrom-Json -ErrorAction Stop
        if ($cfgObj.experimental -and $cfgObj.experimental.clash_api) {
            $ctrl = "$($cfgObj.experimental.clash_api.external_controller)"
            if (($ctrl -match "^(0\.0\.0\.0|\[::\]|::):") -and [string]::IsNullOrWhiteSpace("$($cfgObj.experimental.clash_api.secret)")) {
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
                if ($srv.type -eq "udp") { Write-Warn "Security notice: DNS server '$($srv.tag)' uses plaintext UDP ($($srv.server))." }
            }
        }
    } catch {}

    Write-Ok "Configuration syntax and schema check passed."
}

function Stage-And-InstallConfig([string]$SourceInput) {
    if ([string]::IsNullOrWhiteSpace($SourceInput)) { return }

    New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
    $stagedConfig = Join-Path $TempDir "config.staged.json"
    $isRemote     = $false
    $trimmedInput = $SourceInput.Trim()
    $utf8NoBom    = New-Object System.Text.UTF8Encoding($false)

    if ($trimmedInput -match "(?i)^http://") {
        throw "Security error: Plaintext HTTP URLs are blocked. Use HTTPS, a local file path, or vless:// link(s)."
    } elseif ($trimmedInput -match "(?i)^vless://") {
        $vlessLinks = Extract-VlessLinksFromText $trimmedInput
        Write-Info "Compiling $($vlessLinks.Count) vless:// link(s) into hardened TUN + pure IP-DoH config.json..."
        [System.IO.File]::WriteAllText($stagedConfig, (Build-SingBoxConfigFromVless -VlessLinks $vlessLinks), $utf8NoBom)
    } elseif (Test-ValidHttpsUri $trimmedInput) {
        Write-Info "Downloading config or subscription over HTTPS..."
        $rawDownload = Join-Path $TempDir "download.staged.raw"
        $null = Invoke-SafeWebRequest -Uri $trimmedInput -OutFile $rawDownload -Headers @{ "User-Agent" = "sing-box" } -TimeoutSec 20
        $rawBody = (Get-Content -Path $rawDownload -Raw -Encoding UTF8 -ErrorAction SilentlyContinue).TrimStart([char]0xFEFF)
        if ($rawBody -match "(?i)^\s*(<!DOCTYPE|<html)") { throw "Remote URL returned an HTML webpage instead of a JSON config or vless:// subscription." }
        if ($rawBody -match "^\s*\{") {
            [System.IO.File]::WriteAllText($stagedConfig, $rawBody, $utf8NoBom)
            Apply-BypassRulesToConfigFile -ConfigFilePath $stagedConfig
        } else {
            $vlessLinks = Extract-VlessLinksFromText $rawBody
            if ($vlessLinks.Count -eq 0) { throw "Remote URL did not return valid sing-box JSON or any vless:// links." }
            Write-Info "Decoded $($vlessLinks.Count) vless:// node(s) from subscription URL; compiling hardened config.json..."
            [System.IO.File]::WriteAllText($stagedConfig, (Build-SingBoxConfigFromVless -VlessLinks $vlessLinks), $utf8NoBom)
        }
        $isRemote = $true
    } elseif (Test-Path $trimmedInput) {
        $fileBody = (Get-Content -Path $trimmedInput -Raw -Encoding UTF8 -ErrorAction SilentlyContinue).TrimStart([char]0xFEFF)
        if ($fileBody -match "^\s*\{") {
            Copy-Item -Path $trimmedInput -Destination $stagedConfig -Force
            Apply-BypassRulesToConfigFile -ConfigFilePath $stagedConfig
        } else {
            $vlessLinks = Extract-VlessLinksFromText $fileBody
            if ($vlessLinks.Count -eq 0) { throw "File '$trimmedInput' is neither valid JSON nor a vless:// link list." }
            Write-Info "Compiled $($vlessLinks.Count) vless:// link(s) from $trimmedInput into hardened config.json..."
            [System.IO.File]::WriteAllText($stagedConfig, (Build-SingBoxConfigFromVless -VlessLinks $vlessLinks), $utf8NoBom)
        }
    } else {
        throw "Config source not found (expected existing file path, valid https:// URL, or vless:// link)."
    }

    Test-SingBoxConfigFile $stagedConfig

    $optionsJson = [ordered]@{ directDns = $DirectDns; enableIpv6 = [bool]$EnableIpv6; enableMux = [bool]$EnableMux } | ConvertTo-Json
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    [System.IO.File]::WriteAllText($OptionsFile, $optionsJson, $utf8NoBom)

    if (Test-Path $TargetConfig) {
        if ((Get-FileHash $stagedConfig).Hash -eq (Get-FileHash $TargetConfig).Hash) {
            if ($isRemote) { Set-SavedConfigSourceUrl $trimmedInput }
            Write-Ok "config.json is unchanged."
            return $false
        }
        Write-Info "Backing up previous config to $BackupConfig"
    }
    Invoke-AtomicFileReplace -StagedPath $stagedConfig -DestinationPath $TargetConfig -BackupPath $BackupConfig -RestrictAcl
    Clear-WindowsDnsCacheQuietly

    if ($isRemote) { Set-SavedConfigSourceUrl $trimmedInput }
    elseif ($trimmedInput -ne $TargetConfig) { Set-SavedConfigSourceUrl "" }

    Write-Ok "Installed validated config.json to $TargetConfig (ACLs restricted to SYSTEM/Admins)."
    return $true
}

function Remove-LegacyNssmIfPresent {
    $ErrorActionPreference = "Continue"   # nssm writes to stderr, which aborts under "Stop" in PS 5.1
    if (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue) {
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
    Remove-Item -Path $LegacyNssmExe -Force -ErrorAction SilentlyContinue
}

function Register-SingBoxResumeTask {
    $exe  = $ExePath.Replace("'", "''")
    $name = $ServiceName.Replace("'", "''")
    $log  = $LogFile.Replace("'", "''")
    $worker = @"
`$p = @(Get-Process sing-box -ErrorAction SilentlyContinue | Where-Object { `$_.Path -eq '$exe' })
if (-not `$p) { exit }   # not running (stopped by the user): leave it stopped
if (((Get-Date) - `$p[0].StartTime).TotalSeconds -lt 60) { exit }   # ignore repeat wake events
Stop-ScheduledTask -TaskName '$name'
`$p | Stop-Process -Force -ErrorAction SilentlyContinue
`$p | Wait-Process -Timeout 5 -ErrorAction SilentlyContinue
if ((Test-Path '$log') -and (Get-Item '$log').Length -gt 10MB) { Move-Item '$log' '$log.old' -Force -ErrorAction SilentlyContinue }
Start-ScheduledTask -TaskName '$name'
"@
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($worker))

    $cls = Get-CimClass -ClassName MSFT_TaskEventTrigger -Namespace Root/Microsoft/Windows/TaskScheduler
    $trigger = New-CimInstance -CimClass $cls -ClientOnly
    $trigger.Enabled = $true
    $trigger.Delay = "PT5S"
    $trigger.Subscription = @"
<QueryList><Query Id="0" Path="System"><Select Path="System">
*[System[Provider[@Name='Microsoft-Windows-Power-Troubleshooter'] and EventID=1]] or
*[System[Provider[@Name='Microsoft-Windows-Kernel-Power'] and (EventID=107 or EventID=507)]]
</Select></Query></QueryList>
"@

    $action    = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -NonInteractive -EncodedCommand $enc"
    $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName "$ServiceName-resume" -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
}

function Register-SingBoxTask {
    Remove-LegacyNssmIfPresent

    if (Get-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue) {
        Stop-RunnerCleanly
        Unregister-ScheduledTask -TaskName $ServiceName -Confirm:$false
    }

    Write-Info "Registering native Windows Scheduled Task '$ServiceName' (SYSTEM @ Boot)..."

    $cmdArgs     = "/c `"`"$ExePath`" run -c `"$TargetConfig`" -D `"$InstallDir`" >> `"$LogFile`" 2>&1`""
    $taskAction  = New-ScheduledTaskAction -Execute "cmd.exe" -Argument $cmdArgs -WorkingDirectory $InstallDir
    $taskTrigger = New-ScheduledTaskTrigger -AtStartup
    $principal   = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    $settings    = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
        -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
    $settings.Priority = 4

    Register-ScheduledTask -TaskName $ServiceName -Action $taskAction -Trigger $taskTrigger -Principal $principal -Settings $settings | Out-Null

    if (Get-NetFirewallRule -DisplayName "sing-box Core" -ErrorAction SilentlyContinue) {
        Set-NetFirewallRule -DisplayName "sing-box Core" -Program $ExePath -Profile Private,Domain -Action Allow | Out-Null
    } else {
        New-NetFirewallRule -DisplayName "sing-box Core" -Direction Inbound -Program $ExePath -Action Allow -Profile Private,Domain | Out-Null
    }
    Write-Ok "Scheduled Task '$ServiceName' registered."

    try {
        Register-SingBoxResumeTask
        Write-Ok "Restart-on-wake task '$ServiceName-resume' registered."
    } catch {
        Write-Warn "Could not register the restart-on-wake task: $_"
    }
}

function Rotate-LogIfNeeded {
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
    Protect-SensitiveFile $LogDir
    if ((Test-Path $LogFile) -and ((Get-Item $LogFile).Length -gt 10485760)) {
        $oldLog = "$LogFile.old"
        Move-Item -Path $LogFile -Destination $oldLog -Force -ErrorAction SilentlyContinue
        Protect-SensitiveFile $oldLog
    }
}

function Get-ConfiguredTunInterfaceNames {
    $names = @("singbox_tun")
    try {
        if (Test-Path $TargetConfig) {
            $cfgObj = Get-Content -Path $TargetConfig -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            if ($cfgObj.inbounds) {
                foreach ($inb in $cfgObj.inbounds) {
                    if ($inb.type -eq "tun" -and $inb.interface_name -and ($names -notcontains $inb.interface_name)) {
                        $names += "$($inb.interface_name)"
                    }
                }
            }
        }
    } catch {}
    return $names
}

function Clear-OrphanedTunAdapters {
    if ((Get-SingBoxProcesses).Count -gt 0) { return }
    $tunNames = @(Get-ConfiguredTunInterfaceNames)
    if ($tunNames.Count -eq 0) { return }

    $lingering = $false
    foreach ($ifName in $tunNames) {
        if (Get-NetAdapter -IncludeHidden -Name "*$ifName*" -ErrorAction SilentlyContinue) {
            $lingering = $true; break
        }
    }
    if (-not $lingering) { return }

    # Match by adapter name only: other VPNs (WireGuard, Tailscale...) also use Wintun devices.
    $ghostIds = @($tunNames | ForEach-Object { Get-NetAdapter -IncludeHidden -Name "*$_*" -ErrorAction SilentlyContinue } |
        ForEach-Object { $_.PnPDeviceID } | Where-Object { $_ } | Select-Object -Unique)

    foreach ($id in $ghostIds) {
        Write-Info "Removing orphaned TUN device ($id)..."
        & pnputil.exe /remove-device "$id" 2>$null | Out-Null
    }

    $netRegRoot = "HKLM:\SYSTEM\CurrentControlSet\Control\Network\{4D36E972-E325-11CE-BFC1-08002BE10318}"
    Get-ChildItem -Path $netRegRoot -ErrorAction SilentlyContinue | ForEach-Object {
        $connKey = Join-Path $_.PSPath "Connection"
        $ifName  = (Get-ItemProperty -Path $connKey -Name "Name" -ErrorAction SilentlyContinue).Name
        if ($ifName -and ($tunNames -contains $ifName)) {
            Remove-Item -Path $_.PSPath -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    $tunDeadline = (Get-Date).AddSeconds(2)
    while ((Get-Date) -lt $tunDeadline) {
        $stillExists = $false
        foreach ($ifName in $tunNames) {
            if (Get-NetAdapter -IncludeHidden -Name "*$ifName*" -ErrorAction SilentlyContinue) {
                $stillExists = $true; break
            }
        }
        if (-not $stillExists) { break }
        Start-Sleep -Milliseconds 50
    }
}

function Stop-RunnerCleanly {
    $task = Get-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue
    $hadTaskRunning = ($task -and $task.State -eq "Running")
    $procs = @(Get-SingBoxProcesses)
    if ($hadTaskRunning) { Stop-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue }

    if ($hadTaskRunning -or $procs.Count -gt 0) {
        $procs | ForEach-Object { if ($_.Id) { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } }
        $deadline = (Get-Date).AddSeconds(3)
        while ((Get-Date) -lt $deadline) {
            if (@(Get-SingBoxProcesses).Count -eq 0) { break }
            Start-Sleep -Milliseconds 50
        }
        Get-CimInstance Win32_Process -Filter "Name = 'cmd.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and ($_.CommandLine.IndexOf($ExePath, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Milliseconds 50
    }
    Clear-OrphanedTunAdapters
}

function Invoke-RuntimeStartupProbe {
    Write-Info "Running direct 3-second foreground probe to capture startup error..."
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName               = $ExePath
        $psi.Arguments              = "run -c `"$TargetConfig`" -D `"$InstallDir`""
        $psi.WorkingDirectory       = $InstallDir
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError  = $true
        $psi.UseShellExecute        = $false
        $psi.CreateNoWindow         = $true

        $proc = [System.Diagnostics.Process]::Start($psi)
        # Drain both pipes while waiting; a full pipe buffer would block sing-box and look "alive".
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $exited = $proc.WaitForExit(3000)
        if (-not $exited) {
            try { $proc.Kill() } catch {}
            Start-Sleep -Milliseconds 300
            Clear-OrphanedTunAdapters
            Write-Warn "Foreground probe stayed alive for 3s. Re-register the task via [1] Install / Reconfigure Background Task."
            return
        }
        $stdout = $outTask.Result
        $stderr = $errTask.Result
        Write-Host "  Exit Code : $($proc.ExitCode)" -ForegroundColor Yellow
        $combined = @($stdout, $stderr) -join "`n"
        if (-not [string]::IsNullOrWhiteSpace($combined)) {
            Write-Host (Remove-SensitiveTokensFromText $combined.Trim()) -ForegroundColor Red
        } else {
            Write-Host "  (No stdout/stderr emitted by sing-box.exe)" -ForegroundColor DarkGray
        }
    } catch {
        Write-Warn "Probe failed: $(Remove-SensitiveTokensFromText "$_")"
    }
}

function Start-And-VerifyRunner {
    $task = Get-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue
    if (-not $task) { throw "Scheduled Task '$ServiceName' is not registered. Run Install first." }

    Clear-OrphanedTunAdapters
    Rotate-LogIfNeeded
    $logSizeBefore = if (Test-Path $LogFile) { (Get-Item $LogFile).Length } else { 0 }

    if ($task.State -eq "Disabled") { Enable-ScheduledTask -TaskName $ServiceName | Out-Null }
    Start-ScheduledTask -TaskName $ServiceName

    $state = "Stopped"
    for ($i = 0; $i -lt 15; $i++) {
        Start-Sleep -Milliseconds 200
        if (@(Get-SingBoxProcesses).Count -gt 0) { $state = "Running"; break }
    }
    if ($state -eq "Running") {
        # Catch a core that starts and then exits right away
        Start-Sleep -Seconds 2
        $state = Get-RunnerState
    }
    if (Test-Path $LogFile) { Protect-SensitiveFile $LogFile }

    if ($state -ne "Running") {
        $info = Get-ScheduledTaskInfo -TaskName $ServiceName -ErrorAction SilentlyContinue
        $lastCode = if ($info) { "0x{0:X} ({0})" -f $info.LastTaskResult } else { "unknown" }
        Write-Host "[ERROR] Task '$ServiceName' failed to stay running (Current state: $state | LastTaskResult: $lastCode)." -ForegroundColor Red

        $allLines = if (Test-Path $LogFile) { @(Get-Content $LogFile -Tail 15 -ErrorAction SilentlyContinue) } else { @() }
        $logGrew = (Test-Path $LogFile) -and ((Get-Item $LogFile).Length -gt $logSizeBefore)
        if ($logGrew) {
            Write-Host "--- Recent Log Output ---" -ForegroundColor Yellow
            $allLines | Select-Object -Last 15 | ForEach-Object { Write-Host (Remove-SensitiveTokensFromText $_) }
        } elseif ($allLines.Count -gt 0) {
            Write-Host "--- Existing Log Tail (no new lines written) ---" -ForegroundColor Yellow
            $allLines | Select-Object -Last 10 | ForEach-Object { Write-Host (Remove-SensitiveTokensFromText $_) }
            Invoke-RuntimeStartupProbe
        } else {
            Invoke-RuntimeStartupProbe
        }
        throw "Runner startup check failed."
    }
    try {
        foreach ($p in (Get-SingBoxProcesses)) { $p.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::AboveNormal }
    } catch {}
    Write-Ok "Background task '$ServiceName' is verified Running (Priority: AboveNormal). Open a new terminal and type 'sing-box' anytime to manage."
}

# Use right after config.json was replaced: if the new one will not start, go back to the previous one.
function Start-RunnerOrRestoreConfig {
    try { Start-And-VerifyRunner }
    catch {
        if (-not (Test-Path $BackupConfig)) { throw }
        Write-Warn "New config.json failed to start; restoring the previous one..."
        Stop-RunnerCleanly
        Copy-Item -Path $BackupConfig -Destination $TargetConfig -Force
        Protect-SensitiveFile $TargetConfig
        Start-And-VerifyRunner
        throw "The new configuration failed to start. The previous config.json was restored and is running."
    }
}

function Test-ProxyConnectivity {
    $state = Get-RunnerState
    if ($state -ne "Running") { Write-Warn "Task '$ServiceName' is currently '$state' (checking outbound connectivity anyway)..." }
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
    if ($localProxy) { $targets += @{ Label = "Proxy Inbound ($localProxy)"; Proxy = $localProxy } }
    $targets += @{ Label = "System / TUN Route"; Proxy = $null }

    foreach ($t in $targets) {
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $reqParams = @{ Uri = "https://www.cloudflare.com/cdn-cgi/trace"; TimeoutSec = 6; UseBasicParsing = $true }
            if ($t.Proxy) { $reqParams["Proxy"] = $t.Proxy }
            $resp = Invoke-WebRequest @reqParams
            $sw.Stop()

            $traceMap = @{}
            foreach ($line in ($resp.Content -split "`n")) {
                if ($line -match "^([^=]+)=(.+)$") { $traceMap[$Matches[1].Trim()] = $Matches[2].Trim() }
            }
            $ip   = if ($traceMap["ip"])   { $traceMap["ip"] }   else { "unknown" }
            $loc  = if ($traceMap["loc"])  { $traceMap["loc"] }  else { "unknown" }
            $colo = if ($traceMap["colo"]) { $traceMap["colo"] } else { "unknown" }
            Write-Ok "$($t.Label) -> Exit IP: $ip | Country: $loc | Edge: $colo | Latency: $([math]::Round($sw.Elapsed.TotalMilliseconds))ms"
        } catch {
            Write-Warn "$($t.Label) -> Check failed: $(Remove-SensitiveTokensFromText "$_")"
        }
    }

    try {
        $dnsSw = [System.Diagnostics.Stopwatch]::StartNew()
        $resolvedIps = @([System.Net.Dns]::GetHostAddresses("www.cloudflare.com") | ForEach-Object { $_.IPAddressToString })
        $dnsSw.Stop()
        $cachePath = Join-Path $InstallDir "cache.db"
        $cacheNote = if (Test-Path $cachePath) { "cache.db: $([math]::Round((Get-Item $cachePath).Length / 1KB, 1)) KB" } else { "cache.db: pending" }
        $prioList = @(Get-SingBoxProcesses | ForEach-Object { $_.PriorityClass } | Select-Object -Unique)
        $prioNote = if ($prioList.Count -gt 0) { " | Priority: $($prioList -join ',')" } else { "" }
        $v4Count  = @($resolvedIps | Where-Object { $_ -notmatch ':' }).Count
        $v6Count  = @($resolvedIps | Where-Object { $_ -match ':' }).Count
        $addrNote = "A:$v4Count, AAAA:$v6Count"
        Write-Ok "TUN DNS Lookup  -> www.cloudflare.com ($($resolvedIps[0]) | $addrNote) in $([math]::Round($dnsSw.Elapsed.TotalMilliseconds))ms ($cacheNote$prioNote)"
    } catch {
        Write-Warn "TUN DNS Lookup  -> Failed: $(Remove-SensitiveTokensFromText "$_")"
    }
}

function Invoke-ConfigRefresh {
    $savedUrl = Get-SavedConfigSourceUrl
    if (-not $savedUrl) { throw "No remote HTTPS config or subscription URL saved. Install or import from an HTTPS URL first." }
    Write-Info "Refreshing config.json from saved HTTPS URL..."
    $changed = Stage-And-InstallConfig $savedUrl
    if (-not $changed -and (Get-RunnerState) -eq "Running") {
        Write-Info "Keeping the active connection untouched."
        return
    }
    Stop-RunnerCleanly
    if ($changed) { Start-RunnerOrRestoreConfig } else { Start-And-VerifyRunner }
}

function Invoke-VlessImportInteractive {
    Write-Host "`nPaste one or more vless:// links (or an https:// Base64 subscription URL)." -ForegroundColor Cyan
    Write-Host "Press Enter on an empty line when finished:" -ForegroundColor DarkGray

    $lines = @()
    while ($true) {
        $line = Read-Host
        if ([string]::IsNullOrWhiteSpace($line)) {
            if ($lines.Count -gt 0) { break }
            Write-Info "Import cancelled."; return
        }
        $lines += $line.Trim().Trim('"')
    }

    $joinedInput = $lines -join "`n"
    if (-not (Test-Path $ExePath)) {
        Write-Info "sing-box core is not installed yet; installing core and registering task..."
        $null = Invoke-Action -SelectedAction "install" -SelectedConfig $joinedInput -SelectedChannel "stable"
    } else {
        $changed = Stage-And-InstallConfig $joinedInput
        if (Get-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue) { Stop-RunnerCleanly }
        else { Register-SingBoxTask; $null = Sync-LocalScriptToInstallDir }
        if ($changed) { Start-RunnerOrRestoreConfig } else { Start-And-VerifyRunner }
    }
}

function Invoke-RollbackInteractive([string]$TargetMode = "") {
    $hasCfgBak = Test-Path $BackupConfig; $hasExeBak = Test-Path $BackupExe; $hasScrBak = Test-Path $BackupScript
    if (-not $hasCfgBak -and -not $hasExeBak -and -not $hasScrBak) {
        throw "No backup files found ($BackupConfig, $BackupExe, or $BackupScript)."
    }

    if ($TargetMode -eq "auto") {
        $TargetMode = if ($hasCfgBak -and $hasExeBak) { "both" } elseif ($hasCfgBak) { "config" } elseif ($hasExeBak) { "core" } else { "script" }
    }

    if (-not $TargetMode) {
        $curVer = Get-InstalledSingBoxVersion
        $bakVer = if ($hasExeBak) { Get-SingBoxBinaryVersion $BackupExe } else { $null }
        $curScr = if (Test-Path $LocalScript) { Get-ScriptVersionFromFile $LocalScript } else { $ScriptVersion }
        $bakScr = if ($hasScrBak) { Get-ScriptVersionFromFile $BackupScript } else { $null }

        Write-Host "`nAvailable Backups for Rollback:" -ForegroundColor Cyan
        if ($hasCfgBak) { Write-Host "  [1] Restore previous config.json (saved $((Get-Item $BackupConfig).LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')))" }
        if ($hasExeBak) { Write-Host "  [2] Restore previous sing-box.exe ($(if ($bakVer) { "v$bakVer" } else { 'unknown' }), current: $(if ($curVer) { "v$curVer" } else { 'unknown' }))" }
        if ($hasScrBak) { Write-Host "  [3] Restore previous install.ps1 ($(if ($bakScr) { "v$bakScr" } else { 'unknown' }), current: v$curScr)" }
        if ($hasCfgBak -and $hasExeBak) { Write-Host "  [4] Restore BOTH config.json and sing-box.exe" }
        Write-Host "  [0] Cancel"

        switch (Read-Host "Choose rollback target") {
            "1" { $TargetMode = "config" }
            "2" { $TargetMode = "core" }
            "3" { $TargetMode = "script" }
            "4" { $TargetMode = "both" }
            default { Write-Info "Rollback cancelled."; return }
        }
    }

    New-Item -ItemType Directory -Path $TempDir -Force | Out-Null

    if ($TargetMode -eq "script") {
        if (-not $hasScrBak) { throw "No manager script backup found at $BackupScript." }
        Test-PowerShellSyntax $BackupScript
        $swap = Join-Path $TempDir "install.swap.ps1"
        if (Test-Path $LocalScript) { Copy-Item $LocalScript $swap -Force }
        Copy-Item -Path $BackupScript -Destination $LocalScript -Force
        if (Test-Path $swap) { Move-Item $swap $BackupScript -Force }
        Protect-SensitiveFile $BackupScript
        $restoredVer = Get-ScriptVersionFromFile $LocalScript
        Save-ScriptMetadata -Version $restoredVer -Sha256 (Get-FileHash -Path $LocalScript -Algorithm SHA256).Hash -Source "rollback"
        Write-Ok "Swapped install.ps1 with backup (now v$restoredVer)."
        return "script-reloaded"
    }

    if ($TargetMode -in @("config", "both")) {
        if (-not $hasCfgBak) { throw "No config backup found at $BackupConfig." }
        Test-SingBoxConfigFile $BackupConfig
        $swap = Join-Path $TempDir "config.swap.json"
        if (Test-Path $TargetConfig) { Copy-Item $TargetConfig $swap -Force }
        Copy-Item -Path $BackupConfig -Destination $TargetConfig -Force
        if (Test-Path $swap) { Move-Item $swap $BackupConfig -Force }
        Protect-SensitiveFile $TargetConfig; Protect-SensitiveFile $BackupConfig
        Write-Ok "Swapped config.json with config.json.bak."
    }

    if ($TargetMode -in @("core", "both")) {
        if (-not $hasExeBak) { throw "No core binary backup found at $BackupExe." }
        Stop-RunnerCleanly
        $swap = Join-Path $TempDir "sing-box.swap.exe"
        if (Test-Path $ExePath) { Copy-Item $ExePath $swap -Force }
        Copy-Item -Path $BackupExe -Destination $ExePath -Force
        if (Test-Path $swap) { Move-Item $swap $BackupExe -Force }
        if (Test-Path $BackupCronetDll) {
            $dllSwap = Join-Path $TempDir "libcronet.swap.dll"
            if (Test-Path $CronetDll) { Copy-Item $CronetDll $dllSwap -Force }
            Copy-Item -Path $BackupCronetDll -Destination $CronetDll -Force
            if (Test-Path $dllSwap) { Move-Item $dllSwap $BackupCronetDll -Force }
        }
        Write-Ok "Swapped sing-box.exe with backup (now v$(Get-InstalledSingBoxVersion))."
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
        if ((Get-RunnerState) -eq "Stopped") { Invoke-RuntimeStartupProbe }
        return
    }
    if (-not $Mode) { $Mode = Read-Host "Press Enter for last 30 lines, 'errors' for ERROR/FATAL only, or 'live' to stream" }
    switch ($Mode.Trim().ToLower()) {
        "live"   { Write-Info "Streaming $LogFile (Press Ctrl+C to exit)..."; Get-Content $LogFile -Tail 30 -Wait }
        "errors" {
            Write-Info "Showing recent ERROR / FATAL entries from $LogFile..."
            $hits = Select-String -Path $LogFile -Pattern "\b(ERROR|FATAL)\b" | Select-Object -Last 30
            if (-not $hits) { Write-Ok "No ERROR or FATAL entries found in $LogFile." }
            else { foreach ($m in $hits) { Write-Host $m.Line -ForegroundColor Red } }
        }
        default  { Get-Content $LogFile -Tail 30 }
    }
}

function Resolve-ConfigInteractive([string]$ProvidedPath) {
    if ($ProvidedPath) { return $ProvidedPath }
    $savedUrl = Get-SavedConfigSourceUrl
    $detected = if ($savedUrl) { $savedUrl } else {
        @((Join-Path (Get-Location) "config.json"), (Join-Path $env:USERPROFILE "Downloads\config.json"), $TargetConfig) |
            Where-Object { Test-Path $_ } | Select-Object -First 1
    }
    Write-Host ""
    if ($detected) {
        $inputPath = Read-Host "Enter config.json path, HTTPS URL, or vless:// link [Press Enter for: $detected]"
        if ([string]::IsNullOrWhiteSpace($inputPath)) { return $detected }
        return $inputPath.Trim('"')
    }
    return (Read-Host "Enter config.json path, HTTPS URL, or vless:// link (blank for binaries only)").Trim('"')
}

function Invoke-Action([string]$SelectedAction, [string]$SelectedConfig, [string]$SelectedChannel = (Get-ReleaseChannel)) {
    switch ($SelectedAction) {
        "install" {
            New-Item -ItemType Directory -Path $InstallDir, $LogDir -Force | Out-Null
            Protect-SensitiveFile $LogDir
            if (($BypassDomains -and $BypassDomains.Count -gt 0) -or ($BypassApps -and $BypassApps.Count -gt 0)) {
                $null = Add-BypassEntries -DomainsToAdd $BypassDomains -AppsToAdd $BypassApps
            }
            # Skip the download when already current; this also keeps the older .bak usable for rollback.
            try { Install-SingBoxBinary -SkipIfLatest -Channel $SelectedChannel | Out-Null }
            catch {
                if (-not (Get-InstalledSingBoxVersion)) { throw }
                Write-Warn "Core update check failed; continuing with the installed core: $_"
            }
            if ($SelectedConfig) { $null = Stage-And-InstallConfig $SelectedConfig }
            Register-SingBoxTask
            $null = Sync-LocalScriptToInstallDir
            Invoke-PendingConfigUpgradePrompt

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
            if ([string]::IsNullOrWhiteSpace($importSource)) { throw "Provide -VlessUrl or -ConfigPath with a vless:// link or Base64 subscription URL." }
            if (($BypassDomains -and $BypassDomains.Count -gt 0) -or ($BypassApps -and $BypassApps.Count -gt 0)) {
                $null = Add-BypassEntries -DomainsToAdd $BypassDomains -AppsToAdd $BypassApps
            }
            if (-not (Test-Path $ExePath)) {
                Invoke-Action -SelectedAction "install" -SelectedConfig $importSource -SelectedChannel $SelectedChannel | Out-Null
                return
            }
            $changed = Stage-And-InstallConfig $importSource
            if (-not (Get-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue)) {
                Register-SingBoxTask; $null = Sync-LocalScriptToInstallDir
            } else {
                Stop-RunnerCleanly
            }
            if ($changed) { Start-RunnerOrRestoreConfig } else { Start-And-VerifyRunner }
        }

        "add-bypass" {
            if ((-not $BypassDomains -or $BypassDomains.Count -eq 0) -and (-not $BypassApps -or $BypassApps.Count -eq 0)) {
                throw "Specify -BypassDomains and/or -BypassApps to add."
            }
            $res = Add-BypassEntries -DomainsToAdd $BypassDomains -AppsToAdd $BypassApps
            Write-Ok "Saved bypass rules ($($res.Current.Domains.Count) domain(s), $($res.Current.Apps.Count) app(s))."
            Sync-BypassChange $res
            Show-BypassSummary
        }

        "remove-bypass" {
            if ((-not $BypassDomains -or $BypassDomains.Count -eq 0) -and (-not $BypassApps -or $BypassApps.Count -eq 0)) {
                throw "Specify -BypassDomains and/or -BypassApps to remove."
            }
            $res = Remove-BypassEntries -DomainsToRemove $BypassDomains -AppsToRemove $BypassApps
            Write-Ok "Updated bypass rules ($($res.Current.Domains.Count) domain(s), $($res.Current.Apps.Count) app(s) remaining)."
            Sync-BypassChange $res
            Show-BypassSummary
        }

        "list-bypass" { Show-BypassSummary }
        "test-bypass" { Test-BypassDomainDiagnostic -CandidateDomains $BypassDomains }
        "update-script" { return (Update-ManagerScript) }

        "update-core" {
            if (-not (Test-Path $ExePath)) { throw "sing-box is not installed in $InstallDir." }
            $null = Install-SingBoxBinary -SkipIfLatest -Channel "stable"
            return $false
        }

        "update" {
            $scriptRefreshed = $false

            try { $scriptRefreshed = Update-ManagerScript } catch { Write-Warn "Manager script update check failed: $_" }

            if (Test-Path $ExePath) {
                $null = Install-SingBoxBinary -SkipIfLatest -Channel "stable"
            } else {
                Write-Warn "sing-box core is not installed in $InstallDir yet; skipped core update."
            }
            return $scriptRefreshed
        }

        "restart" { Test-SingBoxConfigFile $TargetConfig; Write-Info "Restarting '$ServiceName'..."; Stop-RunnerCleanly; Start-And-VerifyRunner }
        "start"   { Test-SingBoxConfigFile $TargetConfig; Write-Info "Starting '$ServiceName'..."; Start-And-VerifyRunner }
        "stop"    { Write-Info "Stopping '$ServiceName'..."; Stop-RunnerCleanly; Write-Ok "Background task '$ServiceName' stopped." }

        "edit" {
            if (-not (Test-Path $TargetConfig)) { throw "No config.json found at $TargetConfig. Run Install first." }
            Copy-Item -Path $TargetConfig -Destination $BackupConfig -Force
            Protect-SensitiveFile $BackupConfig
            Write-Info "Opening $TargetConfig in Notepad (close Notepad when finished)..."
            Start-Process notepad.exe -ArgumentList "`"$TargetConfig`"" -Wait
            try {
                Test-SingBoxConfigFile $TargetConfig
                Protect-SensitiveFile $TargetConfig
                if ((Read-Host "Config is valid. Restart '$ServiceName' now? [Y/n]") -notmatch "^[Nn]$") {
                    Stop-RunnerCleanly
                    Start-And-VerifyRunner
                }
            } catch {
                Write-Host "[ERROR] $(Remove-SensitiveTokensFromText "$_")" -ForegroundColor Red
                if ((Read-Host "Restore previous working backup (config.json.bak)? [Y/n]") -notmatch "^[Nn]$") {
                    Copy-Item -Path $BackupConfig -Destination $TargetConfig -Force
                    Protect-SensitiveFile $TargetConfig
                    Write-Ok "Restored previous config.json from backup."
                    if ((Get-RunnerState) -ne "Running" -and (Get-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue)) {
                        Start-And-VerifyRunner
                    }
                }
            }
        }

        "refresh-config" { Invoke-ConfigRefresh }
        "upgrade-config" { Invoke-ConfigSyntaxUpgrade }
        "rollback"       { Invoke-RollbackInteractive -TargetMode "auto" }
        "check-ip"       { Test-ProxyConnectivity }
        "logs"           { Show-LogView -Mode "live" }
        "errors"         { Show-LogView -Mode "errors" }

        "status" {
            $state = Get-RunnerState
            $savedUrl = Get-SavedConfigSourceUrl
            $bypass = Get-BypassConfig
            Write-Host ""
            if ($state -eq "Not Installed") {
                Write-Warn "Scheduled Task '$ServiceName' is not installed."
            } else {
                $ver = Get-InstalledSingBoxVersion
                $sMeta = Get-ScriptMetadata
                $tInfo = Get-ScheduledTaskInfo -TaskName $ServiceName -ErrorAction SilentlyContinue
                $sCommitNote = if ($sMeta.commitSha) { " | commit $($sMeta.commitSha.Substring(0, [Math]::Min(7, $sMeta.commitSha.Length)))" } else { "" }
                Write-Host "  Task         : $ServiceName [$state] (Native Scheduled Task)" -ForegroundColor $(if ($state -eq "Running") { "Green" } else { "Yellow" })
                if ($tInfo) {
                    Write-Host "  Last Result  : 0x$("{0:X}" -f $tInfo.LastTaskResult) ($($tInfo.LastTaskResult)) | Last Run: $($tInfo.LastRunTime)"
                }
                Write-Host "  Core         : $(if ($ver) { "v$ver" } else { 'unknown' }) ($(Get-ReleaseChannel))"
                Write-Host "  Script       : v$($sMeta.version)$sCommitNote ($($sMeta.source))"
                Write-Host "  Proxy Bypass : $($bypass.Domains.Count) domain(s), $($bypass.Apps.Count) application(s)"
                Write-Host "  Config       : $TargetConfig"
                if ($savedUrl) { Write-Host "  Source URL   : $savedUrl" }
                Write-Host "  Logs         : $LogFile"
            }
            Write-Host ""
        }

        "uninstall" {
            Write-Info "Stopping and removing '$ServiceName'..."
            Stop-RunnerCleanly
            Remove-LegacyNssmIfPresent

            foreach ($taskName in @($ServiceName, "$ServiceName-auto-update", "$ServiceName-auto-restart", "$ServiceName-resume")) {
                Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
            }
            Remove-NetFirewallRule -DisplayName "sing-box Core" -ErrorAction SilentlyContinue

            $binDir = Join-Path $InstallDir "bin"
            $machinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
            $cleanedPath = ($machinePath -split ";" | Where-Object {
                $_ -and ($_.TrimEnd("\") -ine $InstallDir.TrimEnd("\")) -and ($_.TrimEnd("\") -ine $binDir.TrimEnd("\"))
            }) -join ";"
            [Environment]::SetEnvironmentVariable("Path", $cleanedPath, "Machine")

            if (Test-Path $InstallDir) { Remove-Item -Path $InstallDir -Recurse -Force }
            Write-Ok "Uninstalled '$ServiceName' and removed $InstallDir."
        }
    }
}

try {
    if ($Action) {
        $chan = "stable"
        $null = Invoke-Action -SelectedAction $Action -SelectedConfig $(if ($VlessUrl) { $VlessUrl } else { $ConfigPath }) -SelectedChannel $chan
        if (($Action -in @("update", "update-script")) -and $script:PendingConfigSchemaUpgrade -and (Test-Path $TargetConfig)) {
            # This process still holds the old code, so upgrade with the newly installed script.
            $upgradeArgs = @(Get-ReloadArguments) + @("-Action", "upgrade-config")
            & powershell.exe @upgradeArgs
            if ($LASTEXITCODE -ne 0) { throw "Config upgrade with the updated script failed." }
        }
    } else {
        $null = Sync-LocalScriptToInstallDir
        try { Invoke-PendingConfigUpgradePrompt }
        catch { Write-Warn "Config upgrade failed: $(Remove-SensitiveTokensFromText "$_")" }

        while ($true) {
            try {
                Clear-Host
                $statusLabel  = Get-RunnerState
                $ver          = Get-InstalledSingBoxVersion
                $chan         = Get-ReleaseChannel
                $sMeta        = Get-ScriptMetadata
                $bypass       = Get-BypassConfig
                $verSuffix    = if ($ver) { " | Core: v$ver ($chan) | Script: v$($sMeta.version)" } else { " | Channel: $chan | Script: v$($sMeta.version)" }
                $hasRemoteUrl = $null -ne (Get-SavedConfigSourceUrl)

                Write-Host "==========================================================" -ForegroundColor Cyan
                Write-Host "   sing-box Windows Manager (Native Scheduled Task)       " -ForegroundColor Cyan
                Write-Host "   Status: $statusLabel$verSuffix" -ForegroundColor White
                Write-Host "==========================================================" -ForegroundColor Cyan
                Write-Host "  [1] Install / Reconfigure Background Task"
                Write-Host "  [2] Import vless:// Link(s) or Subscription URL"
                Write-Host "  [3] Update Manager Script & sing-box Core ($chan)"
                Write-Host "  [5] Validate Config & Restart Task"
                Write-Host "  [6] Start / Stop Task"
                Write-Host "  [7] Edit config.json (with Auto-Validation)"
                if ($hasRemoteUrl) {
                    Write-Host "  [8] Refresh Config / Subscription from Saved HTTPS URL"
                } else {
                    Write-Host "  [8] Refresh Config / Subscription from Saved URL (none)" -ForegroundColor DarkGray
                }
                Write-Host "  [9] Upgrade config.json Syntax to Latest Schema (v$ConfigSchemaVersion)"
                Write-Host " [10] Manage Proxy Bypass ($($bypass.Domains.Count) domains, $($bypass.Apps.Count) apps)"
                Write-Host " [11] Rollback Previous Config / Core / Script Backup"
                Write-Host " [12] Test Proxy Connectivity & Exit IP"
                Write-Host " [13] Show Status & Details"
                Write-Host " [14] View Logs (Recent / Errors / Live Tail)"
                Write-Host " [15] Uninstall & Clean Up"
                Write-Host "  [0] Exit"
                Write-Host "==========================================================" -ForegroundColor Cyan

                switch (Read-Host "Select an option") {
                    "1" {
                        $selectedChan = "stable"
                        $cfg = Resolve-ConfigInteractive -ProvidedPath $(if ($VlessUrl) { $VlessUrl } else { $ConfigPath })
                        $null = Invoke-Action -SelectedAction "install" -SelectedConfig $cfg -SelectedChannel $selectedChan
                    }
                    "2" { Invoke-VlessImportInteractive }
                    "3" {
                        Write-Host "`nUpdate Target:" -ForegroundColor Cyan
                        Write-Host "  [1] Both Manager Script & sing-box Core [Default]"
                        Write-Host "  [2] Manager Script Only (from GitHub)"
                        Write-Host "  [3] sing-box Core Only ($chan)"
                        $reloaded = switch ((Read-Host "Choose target [Press Enter for: 1]").Trim()) {
                            "2" { Invoke-Action -SelectedAction "update-script" -SelectedConfig "" }
                            "3" { Invoke-Action -SelectedAction "update-core"   -SelectedConfig "" }
                            default { Invoke-Action -SelectedAction "update"    -SelectedConfig "" }
                        }
                        if ($reloaded) { Restart-ManagerScript -TriggerConfigUpgradePrompt:$script:PendingConfigSchemaUpgrade; return }
                    }
                    "5" { $null = Invoke-Action -SelectedAction "restart" -SelectedConfig "" }
                    "6" {
                        $state = Get-RunnerState
                        if ($state -eq "Not Installed") { Write-Warn "Task is not installed." }
                        elseif ($state -eq "Running") { $null = Invoke-Action -SelectedAction "stop"  -SelectedConfig "" }
                        else                          { $null = Invoke-Action -SelectedAction "start" -SelectedConfig "" }
                    }
                    "7"  { $null = Invoke-Action -SelectedAction "edit" -SelectedConfig "" }
                    "8"  { Invoke-ConfigRefresh }
                    "9"  { Invoke-ConfigSyntaxUpgrade }
                    "10" { Manage-BypassInteractive }
                    "11" { if ((Invoke-RollbackInteractive) -eq "script-reloaded") { Restart-ManagerScript; return } }
                    "12" { Test-ProxyConnectivity }
                    "13" { $null = Invoke-Action -SelectedAction "status" -SelectedConfig "" }
                    "14" { Show-LogView }
                    "15" { if ((Read-Host "Type YES to completely remove sing-box") -eq "YES") { $null = Invoke-Action -SelectedAction "uninstall" -SelectedConfig "" } }
                    "0"  { return }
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
    if (-not $Action) { Read-Host "Press Enter to close" }
    # Only when run from a file: 'exit' under irm | iex would close the person's shell.
    elseif ($PSCommandPath) { $exitCode = 1 }
}
finally {
    Remove-Item -Path $TempDir -Recurse -Force -ErrorAction SilentlyContinue
}
if ($exitCode) { exit $exitCode }
