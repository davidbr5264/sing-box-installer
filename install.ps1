<#
.SYNOPSIS
    Interactive & unattended Windows background runner for sing-box (Native Scheduled Task + built-in multi-protocol url2singbox importer + Proxy Bypass manager).
.USAGE
    Interactive (one-liner):
        irm https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1 | iex

    Unattended with config.json, share link(s), or proxy bypass rules:
        & ([scriptblock]::Create((irm https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1))) -Action install -ConfigPath "C:\path\to\config.json"
        & ([scriptblock]::Create((irm https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1))) -Action install -ShareUrl "vless://..." -BypassDomains "example.com" -BypassApps "steam.exe"
        & ([scriptblock]::Create((irm https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1))) -Action add-bypass -BypassDomains "example.com","*.corp.local" -BypassApps "discord.exe"
#>

param(
    [Parameter(Mandatory = $false)]
    [ValidateSet("", "install", "init-template", "import-url", "import-vless", "add-bypass", "remove-bypass", "list-bypass", "update", "restart", "start", "stop", "status", "edit", "logs", "errors", "check-ip", "refresh-config", "rollback", "uninstall")]
    [string]$Action = "",

    [Parameter(Mandatory = $false)]
    [string]$ConfigPath = "",

    [Parameter(Mandatory = $false)]
    [Alias("VlessUrl")]
    [string]$ShareUrl = "",

    [Parameter(Mandatory = $false)]
    [string[]]$BypassDomains = @(),

    [Parameter(Mandatory = $false)]
    [string[]]$BypassApps = @(),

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
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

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
    if ($PSCommandPath -and (Test-Path $PSCommandPath)) {
        $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
        if ($Action)        { $argList += " -Action `"$Action`"" }
        if ($ConfigPath)    { $argList += " -ConfigPath `"$ConfigPath`"" }
        if ($ShareUrl)      { $argList += " -ShareUrl `"$($ShareUrl.Replace('"', '\"'))`"" }
        if ($BypassDomains -and $BypassDomains.Count -gt 0) {
            $joinedD = ($BypassDomains | ForEach-Object { "`"$($_.Replace('"', '\"'))`"" }) -join ","
            $argList += " -BypassDomains $joinedD"
        }
        if ($BypassApps -and $BypassApps.Count -gt 0) {
            $joinedA = ($BypassApps | ForEach-Object { "`"$($_.Replace('"', '\"'))`"" }) -join ","
            $argList += " -BypassApps $joinedA"
        }
        if ($PreRelease)    { $argList += " -PreRelease" }
        Start-Process powershell.exe -Verb RunAs -ArgumentList $argList
    } else {
        $escapedUrl = $ScriptUrl.Replace("'", "''")
        $cmd = if ($Action -or $PreRelease -or $ShareUrl -or $ConfigPath -or ($BypassDomains.Count -gt 0) -or ($BypassApps.Count -gt 0)) {
            $parts = @("& ([scriptblock]::Create((irm '$escapedUrl')))")
            if ($Action)        { $parts += "-Action '$($Action.Replace("'", "''"))'" }
            if ($ConfigPath)    { $parts += "-ConfigPath '$($ConfigPath.Replace("'", "''"))'" }
            if ($ShareUrl)      { $parts += "-ShareUrl '$($ShareUrl.Replace("'", "''"))'" }
            if ($BypassDomains -and $BypassDomains.Count -gt 0) {
                $joinedD = ($BypassDomains | ForEach-Object { "'$($_.Replace("'", "''"))'" }) -join ","
                $parts += "-BypassDomains @($joinedD)"
            }
            if ($BypassApps -and $BypassApps.Count -gt 0) {
                $joinedA = ($BypassApps | ForEach-Object { "'$($_.Replace("'", "''"))'" }) -join ","
                $parts += "-BypassApps @($joinedA)"
            }
            if ($PreRelease)    { $parts += "-PreRelease" }
            $parts -join " "
        } else {
            "irm '$escapedUrl' | iex"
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
$BypassStoreFile  = Join-Path $InstallDir "bypass.json"
$ConfigSourceFile = Join-Path $InstallDir "config-source.txt"
$LocalScript      = Join-Path $InstallDir "install.ps1"
$ChannelFile      = Join-Path $InstallDir "channel.txt"
$UpdateTaskName   = "$ServiceName-auto-update"
$RestartTaskName  = "$ServiceName-auto-restart"

function Write-Info([string]$msg) { Write-Host "[INFO]  $msg" -ForegroundColor Cyan }
function Write-Ok([string]$msg)   { Write-Host "[OK]    $msg" -ForegroundColor Green }
function Write-Warn([string]$msg) { Write-Host "[WARN]  $msg" -ForegroundColor Yellow }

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

function Get-SavedConfigSourceUrl {
    if (-not (Test-Path $ConfigSourceFile)) { return $null }
    $url = (Get-Content $ConfigSourceFile -Raw -ErrorAction SilentlyContinue).Trim()
    if ($url -match "^https://") { return $url }
    return $null
}

function Set-SavedConfigSourceUrl([string]$Url) {
    if ($Url -match "^https://") {
        New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
        Set-Content -Path $ConfigSourceFile -Value $Url -Encoding UTF8 -NoNewline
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
        powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "irm '$ScriptUrl' | iex"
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

    # Always create bin\sing-box.cmd and register Machine PATH regardless of network status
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
            $parsedUri = $null
            if (-not [Uri]::TryCreate($cleanUrl, [UriKind]::Absolute, [ref]$parsedUri) -or $parsedUri.Scheme -ne "https" -or [string]::IsNullOrWhiteSpace($parsedUri.Host)) {
                throw "Invalid -ScriptUrl '$cleanUrl'. Set `$ScriptUrl to a valid https://raw.githubusercontent.com/.../install.ps1 URL."
            }
            $fetchUrl = if ($cleanUrl -match "\?") {
                "$cleanUrl&t=$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())"
            } else {
                "$cleanUrl?t=$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())"
            }
            Invoke-WebRequest -Uri $fetchUrl -OutFile $stagedScript -UseBasicParsing
        }

        if ((Test-Path $stagedScript) -and ((Get-Item $stagedScript).Length -gt 1024)) {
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

# ============================================================
# PROXY BYPASS ENGINE (DOMAINS & WINDOWS APPLICATIONS)
# ============================================================

function Normalize-BypassDomainEntry([string]$RawEntry) {
    $s = $RawEntry.Trim()
    if ([string]::IsNullOrWhiteSpace($s)) { return $null }

    $mode = "suffix"
    if ($s -match "(?i)^full:(.+)$") {
        $mode = "exact"
        $s = $Matches[1].Trim()
    } elseif ($s -match "(?i)^domain:(.+)$") {
        $mode = "suffix"
        $s = $Matches[1].Trim()
    }

    # Strip scheme, path, query, or port if user pasted a full URL
    if ($s -match "^[a-zA-Z][a-zA-Z0-9+.-]*://(.+)$") {
        $s = $Matches[1]
    }
    $slashIdx = $s.IndexOf("/")
    if ($slashIdx -ge 0) { $s = $s.Substring(0, $slashIdx) }
    $colonIdx = $s.IndexOf(":")
    if ($colonIdx -ge 0) { $s = $s.Substring(0, $colonIdx) }

    $s = $s.Trim().TrimStart("*").TrimStart(".").TrimEnd(".").ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($s)) { return $null }

    $asciiHost = ConvertTo-PunycodeHost $s
    # Validate safe hostname characters (prevent rule injection or malformed entries)
    if ($asciiHost -notmatch "^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$") {
        throw "Invalid bypass domain format: '$RawEntry'"
    }

    return $(if ($mode -eq "exact") { "full:$asciiHost" } else { $asciiHost })
}

function Normalize-BypassAppEntry([string]$RawEntry) {
    $s = $RawEntry.Trim().Trim('"').Trim("'")
    if ([string]::IsNullOrWhiteSpace($s)) { return $null }
    if ($s -match "[\r\n\0]") {
        throw "Invalid characters in application name: '$RawEntry'"
    }

    # Full path (contains \ or /) -> process_path; bare executable name -> process_name
    if ($s -match "[\\/]") {
        if (-not $s.EndsWith(".exe", [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Application path must point to a .exe executable: '$RawEntry'"
        }
        return $s
    }

    if (-not $s.EndsWith(".exe", [System.StringComparison]::OrdinalIgnoreCase)) {
        $s = "$s.exe"
    }
    return $s
}

function Get-BypassStore {
    $store = [ordered]@{
        domains = @()
        apps    = @()
    }
    if (Test-Path $BypassStoreFile) {
        try {
            $parsed = Get-Content -Path $BypassStoreFile -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            if ($parsed.domains) { $store.domains = @($parsed.domains | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) }
            if ($parsed.apps)    { $store.apps    = @($parsed.apps    | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) }
        } catch {
            Write-Warn "Could not parse ${BypassStoreFile}; starting with empty custom bypass list."
        }
    }
    return $store
}

function Save-BypassStore([hashtable]$Store) {
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    $cleanStore = [ordered]@{
        domains = @($Store.domains | Select-Object -Unique)
        apps    = @($Store.apps    | Select-Object -Unique)
    }
    $json = $cleanStore | ConvertTo-Json -Depth 5
    Set-Content -Path $BypassStoreFile -Value $json -Encoding UTF8
    Protect-SensitiveFile $BypassStoreFile
}

function ConvertTo-CustomBypassRuleSet([hashtable]$Store) {
    $exactDomains  = @()
    $suffixDomains = @()
    foreach ($d in $Store.domains) {
        if ($d -match "(?i)^full:(.+)$") {
            $exactDomains += $Matches[1].ToLowerInvariant()
        } else {
            $suffixDomains += $d.ToLowerInvariant()
        }
    }

    $procNames = @()
    $procPaths = @()
    foreach ($a in $Store.apps) {
        if ($a -match "[\\/]") {
            $procPaths += $a
        } else {
            $procNames += $a
        }
    }

    return [pscustomobject]@{
        ExactDomains  = @($exactDomains  | Select-Object -Unique)
        SuffixDomains = @($suffixDomains | Select-Object -Unique)
        ProcessNames  = @($procNames     | Select-Object -Unique)
        ProcessPaths  = @($procPaths     | Select-Object -Unique)
    }
}

function Append-CustomBypassRulesToLists {
    param(
        [System.Collections.IList]$DnsRulesList,
        [System.Collections.IList]$RouteRulesList,
        [hashtable]$Store = (Get-BypassStore)
    )
    $rs = ConvertTo-CustomBypassRuleSet -Store $Store

    if ($rs.ExactDomains.Count -gt 0 -or $rs.SuffixDomains.Count -gt 0) {
        $dnsDomRule = [ordered]@{ server = "direct_dns" }
        $rteDomRule = [ordered]@{ outbound = "direct" }
        if ($rs.ExactDomains.Count -gt 0) {
            $dnsDomRule["domain"] = $rs.ExactDomains
            $rteDomRule["domain"] = $rs.ExactDomains
        }
        if ($rs.SuffixDomains.Count -gt 0) {
            $dnsDomRule["domain_suffix"] = $rs.SuffixDomains
            $rteDomRule["domain_suffix"] = $rs.SuffixDomains
        }
        $null = $DnsRulesList.Add($dnsDomRule)
        $null = $RouteRulesList.Add($rteDomRule)
    }

    if ($rs.ProcessNames.Count -gt 0) {
        $null = $DnsRulesList.Add([ordered]@{
            server       = "direct_dns"
            process_name = $rs.ProcessNames
        })
        $null = $RouteRulesList.Add([ordered]@{
            outbound     = "direct"
            process_name = $rs.ProcessNames
        })
    }

    if ($rs.ProcessPaths.Count -gt 0) {
        $null = $DnsRulesList.Add([ordered]@{
            server       = "direct_dns"
            process_path = $rs.ProcessPaths
        })
        $null = $RouteRulesList.Add([ordered]@{
            outbound     = "direct"
            process_path = $rs.ProcessPaths
        })
    }
}

function Sync-BypassRulesToActiveConfig([hashtable]$Store = (Get-BypassStore)) {
    if (-not (Test-Path $TargetConfig)) { return $false }

    $cfg = Get-Content -Path $TargetConfig -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    $rs = ConvertTo-CustomBypassRuleSet -Store $Store

    # Determine direct DNS server tag and direct outbound tag dynamically so custom configs also work
    $directDnsTag = "direct_dns"
    if ($cfg.dns -and $cfg.dns.servers) {
        $foundDns = $cfg.dns.servers | Where-Object { $_.tag -in @("direct_dns", "local_dns", "dns-direct") -or $_.type -eq "local" } | Select-Object -Last 1
        if ($foundDns -and $foundDns.tag) { $directDnsTag = $foundDns.tag }
    }

    $directOutTag = "direct"
    if ($cfg.outbounds) {
        $foundOut = $cfg.outbounds | Where-Object { $_.type -eq "direct" } | Select-Object -First 1
        if ($foundOut -and $foundOut.tag) { $directOutTag = $foundOut.tag }
    }

    # --- Patch DNS rules (preserve built-in rules, replace any prior _custom_bypass_managed rules) ---
    if ($cfg.dns) {
        $existingDnsRules = @()
        if ($cfg.dns.rules) {
            $existingDnsRules = @($cfg.dns.rules | Where-Object { -not $_.PSObject.Properties["_custom_bypass_managed"] })
        }
        $newDnsRules = New-Object System.Collections.ArrayList
        foreach ($r in $existingDnsRules) { $null = $newDnsRules.Add($r) }

        if ($rs.ExactDomains.Count -gt 0 -or $rs.SuffixDomains.Count -gt 0) {
            $dRule = [ordered]@{
                _custom_bypass_managed = $true
                server                 = $directDnsTag
            }
            if ($rs.ExactDomains.Count -gt 0)  { $dRule["domain"]        = $rs.ExactDomains }
            if ($rs.SuffixDomains.Count -gt 0) { $dRule["domain_suffix"] = $rs.SuffixDomains }
            $null = $newDnsRules.Add([pscustomobject]$dRule)
        }
        if ($rs.ProcessNames.Count -gt 0) {
            $null = $newDnsRules.Add([pscustomobject][ordered]@{
                _custom_bypass_managed = $true
                server                 = $directDnsTag
                process_name           = $rs.ProcessNames
            })
        }
        if ($rs.ProcessPaths.Count -gt 0) {
            $null = $newDnsRules.Add([pscustomobject][ordered]@{
                _custom_bypass_managed = $true
                server                 = $directDnsTag
                process_path           = $rs.ProcessPaths
            })
        }

        if ($cfg.dns.PSObject.Properties["rules"]) {
            $cfg.dns.rules = @($newDnsRules)
        } else {
            $cfg.dns | Add-Member -MemberType NoteProperty -Name "rules" -Value @($newDnsRules)
        }
    }

    # --- Patch Route rules (insert before catch-all port_range 0:65535 -> proxy rule) ---
    if ($cfg.route) {
        $existingRouteRules = @()
        if ($cfg.route.rules) {
            $existingRouteRules = @($cfg.route.rules | Where-Object { -not $_.PSObject.Properties["_custom_bypass_managed"] })
        }

        $customRouteRules = New-Object System.Collections.ArrayList
        if ($rs.ExactDomains.Count -gt 0 -or $rs.SuffixDomains.Count -gt 0) {
            $rRule = [ordered]@{
                _custom_bypass_managed = $true
                outbound               = $directOutTag
            }
            if ($rs.ExactDomains.Count -gt 0)  { $rRule["domain"]        = $rs.ExactDomains }
            if ($rs.SuffixDomains.Count -gt 0) { $rRule["domain_suffix"] = $rs.SuffixDomains }
            $null = $customRouteRules.Add([pscustomobject]$rRule)
        }
        if ($rs.ProcessNames.Count -gt 0) {
            $null = $customRouteRules.Add([pscustomobject][ordered]@{
                _custom_bypass_managed = $true
                outbound               = $directOutTag
                process_name           = $rs.ProcessNames
            })
        }
        if ($rs.ProcessPaths.Count -gt 0) {
            $null = $customRouteRules.Add([pscustomobject][ordered]@{
                _custom_bypass_managed = $true
                outbound               = $directOutTag
                process_path           = $rs.ProcessPaths
            })
        }

        $mergedRouteRules = New-Object System.Collections.ArrayList
        $inserted = $false
        foreach ($r in $existingRouteRules) {
            $isCatchAll = ($r.port_range -and (@($r.port_range) -contains "0:65535"))
            if ($isCatchAll -and (-not $inserted)) {
                foreach ($cr in $customRouteRules) { $null = $mergedRouteRules.Add($cr) }
                $inserted = $true
            }
            $null = $mergedRouteRules.Add($r)
        }
        if (-not $inserted) {
            foreach ($cr in $customRouteRules) { $null = $mergedRouteRules.Add($cr) }
        }

        if ($cfg.route.PSObject.Properties["rules"]) {
            $cfg.route.rules = @($mergedRouteRules)
        } else {
            $cfg.route | Add-Member -MemberType NoteProperty -Name "rules" -Value @($mergedRouteRules)
        }
    }

    # Strip internal marker property before serializing clean JSON for sing-box strict parser
    $jsonOut = $cfg | ConvertTo-Json -Depth 15
    # Replace marker object property cleanly by re-building clean JSON without _custom_bypass_managed
    $cleanJson = [regex]::Replace($jsonOut, '(?m)^\s*"_custom_bypass_managed"\s*:\s*true\s*,\r?\n', '')

    New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
    $staged = Join-Path $TempDir "config.bypass.json"
    Set-Content -Path $staged -Value $cleanJson -Encoding UTF8

    if (Test-Path $ExePath) {
        Test-SingBoxConfigFile $staged
    }

    Copy-Item -Path $TargetConfig -Destination $BackupConfig -Force
    Protect-SensitiveFile $BackupConfig
    Move-Item -Path $staged -Destination $TargetConfig -Force
    Protect-SensitiveFile $TargetConfig
    Write-Ok "Applied custom bypass rules to $TargetConfig."
    return $true
}

# When re-patching an existing config.json, strip previous custom bypass entries that are no longer in bypass.json
function Update-BypassEntries {
    param(
        [string[]]$AddDomains = @(),
        [string[]]$AddApps = @(),
        [string[]]$RemoveDomains = @(),
        [string[]]$RemoveApps = @(),
        [switch]$RestartIfRunning
    )

    $store = Get-BypassStore
    $prevDomains = @($store.domains)
    $prevApps    = @($store.apps)

    $domainSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($d in $store.domains) { $null = $domainSet.Add($d) }

    $appSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($a in $store.apps) { $null = $appSet.Add($a) }

    # Expand comma/semicolon-separated items if passed as a single string
    $expAddD = @($AddDomains    | ForEach-Object { $_ -split "[,;]" } | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
    $expAddA = @($AddApps       | ForEach-Object { $_ -split "[,;]" } | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
    $expRemD = @($RemoveDomains | ForEach-Object { $_ -split "[,;]" } | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
    $expRemA = @($RemoveApps    | ForEach-Object { $_ -split "[,;]" } | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })

    foreach ($raw in $expAddD) {
        $norm = Normalize-BypassDomainEntry $raw
        if ($norm) {
            $null = $domainSet.Add($norm)
            Write-Ok "Added bypass domain: $norm"
        }
    }
    foreach ($raw in $expAddA) {
        $norm = Normalize-BypassAppEntry $raw
        if ($norm) {
            $null = $appSet.Add($norm)
            Write-Ok "Added bypass application: $norm"
        }
    }

    $removedDomainsList = @()
    foreach ($raw in $expRemD) {
        $norm = Normalize-BypassDomainEntry $raw
        if ($norm -and $domainSet.Remove($norm)) {
            $removedDomainsList += $norm
            Write-Ok "Removed bypass domain: $norm"
        } else {
            Write-Warn "Domain not found in custom bypass list: $raw"
        }
    }

    $removedAppsList = @()
    foreach ($raw in $expRemA) {
        $norm = Normalize-BypassAppEntry $raw
        if ($norm -and $appSet.Remove($norm)) {
            $removedAppsList += $norm
            Write-Ok "Removed bypass application: $norm"
        } else {
            Write-Warn "Application not found in custom bypass list: $raw"
        }
    }

    $store.domains = @($domainSet | Sort-Object)
    $store.apps    = @($appSet    | Sort-Object)
    Save-BypassStore $store

    if (Test-Path $TargetConfig) {
        # Remove any deleted entries from existing config.json direct rules before syncing current store
        if ($removedDomainsList.Count -gt 0 -or $removedAppsList.Count -gt 0) {
            Remove-EntriesFromExistingConfig -DomainsToRemove $removedDomainsList -AppsToRemove $removedAppsList
        }
        $synced = Sync-BypassRulesToActiveConfig -Store $store
        if ($synced -and $RestartIfRunning -and ((Get-RunnerState) -eq "Running")) {
            Stop-RunnerCleanly
            Start-And-VerifyRunner
        }
    }
}

function Remove-EntriesFromExistingConfig {
    param(
        [string[]]$DomainsToRemove = @(),
        [string[]]$AppsToRemove = @()
    )
    if (-not (Test-Path $TargetConfig)) { return }
    $cfg = Get-Content -Path $TargetConfig -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop

    $exactRem  = @($DomainsToRemove | Where-Object { $_ -match "(?i)^full:(.+)$" } | ForEach-Object { ($_ -replace "(?i)^full:", "").ToLowerInvariant() })
    $suffixRem = @($DomainsToRemove | Where-Object { $_ -notmatch "(?i)^full:" }  | ForEach-Object { $_.ToLowerInvariant() })
    $nameRem   = @($AppsToRemove    | Where-Object { $_ -notmatch "[\\/]" }       | ForEach-Object { $_.ToLowerInvariant() })
    $pathRem   = @($AppsToRemove    | Where-Object { $_ -match "[\\/]" }          | ForEach-Object { $_.ToLowerInvariant() })

    foreach ($sectionName in @("dns", "route")) {
        $sec = $cfg.$sectionName
        if (-not $sec -or -not $sec.rules) { continue }
        $keptRules = New-Object System.Collections.ArrayList
        foreach ($r in $sec.rules) {
            $isDirectRule = ($sectionName -eq "dns" -and $r.server -eq "direct_dns") -or ($sectionName -eq "route" -and $r.outbound -eq "direct")
            if ($isDirectRule) {
                if ($r.domain -and $exactRem.Count -gt 0) {
                    $r.domain = @($r.domain | Where-Object { $exactRem -notcontains $_.ToLowerInvariant() })
                    if ($r.domain.Count -eq 0) { $r.PSObject.Properties.Remove("domain") }
                }
                if ($r.domain_suffix -and $suffixRem.Count -gt 0) {
                    $r.domain_suffix = @($r.domain_suffix | Where-Object { $suffixRem -notcontains $_.ToLowerInvariant() })
                    if ($r.domain_suffix.Count -eq 0) { $r.PSObject.Properties.Remove("domain_suffix") }
                }
                if ($r.process_name -and $nameRem.Count -gt 0) {
                    $r.process_name = @($r.process_name | Where-Object { $nameRem -notcontains $_.ToLowerInvariant() })
                    if ($r.process_name.Count -eq 0) { $r.PSObject.Properties.Remove("process_name") }
                }
                if ($r.process_path -and $pathRem.Count -gt 0) {
                    $r.process_path = @($r.process_path | Where-Object { $pathRem -notcontains $_.ToLowerInvariant() })
                    if ($r.process_path.Count -eq 0) { $r.PSObject.Properties.Remove("process_path") }
                }
                # Drop rule if all match keys were emptied
                $hasMatchers = $r.domain -or $r.domain_suffix -or $r.process_name -or $r.process_path -or $r.ip_is_private -or $r.clash_mode
                if (-not $hasMatchers) { continue }
            }
            $null = $keptRules.Add($r)
        }
        $sec.rules = @($keptRules)
    }

    $jsonOut = $cfg | ConvertTo-Json -Depth 15
    Set-Content -Path $TargetConfig -Value $jsonOut -Encoding UTF8
    Protect-SensitiveFile $TargetConfig
}

function Show-BypassSummary {
    $store = Get-BypassStore
    Write-Host ""
    Write-Host "=== Proxy Bypass Rules (Direct Route + Direct DNS) ===" -ForegroundColor Cyan
    Write-Host "  Built-in Template Rules:" -ForegroundColor White
    Write-Host "    Domains : ac.lk (suffix), private/LAN IPs"
    Write-Host "    Apps    : FL64.exe, FL64 (scaled).exe, Kontakt.exe"
    Write-Host ""
    Write-Host "  Custom Saved Rules ($BypassStoreFile):" -ForegroundColor White
    if ($store.domains.Count -eq 0) {
        Write-Host "    Domains : (none)" -ForegroundColor DarkGray
    } else {
        Write-Host "    Domains : $($store.domains -join ', ')" -ForegroundColor Green
    }
    if ($store.apps.Count -eq 0) {
        Write-Host "    Apps    : (none)" -ForegroundColor DarkGray
    } else {
        Write-Host "    Apps    : $($store.apps -join ', ')" -ForegroundColor Green
    }
    Write-Host ""
}

function Invoke-BypassManagerInteractive {
    while ($true) {
        Show-BypassSummary
        Write-Host "  [1] Add Bypass Domain(s) (e.g. example.com, *.local, full:exact.host)"
        Write-Host "  [2] Add Bypass Application(s) (enter .exe name/path or pick running app)"
        Write-Host "  [3] Remove Bypass Domain(s) or Application(s)"
        Write-Host "  [0] Back to Main Menu"
        Write-Host ""
        $sub = Read-Host "Choose an option"
        switch ($sub) {
            "1" {
                $rawDom = Read-Host "Enter domain(s) separated by commas (e.g. steamcommunity.com, *.lan, full:login.live.com)"
                if (-not [string]::IsNullOrWhiteSpace($rawDom)) {
                    Update-BypassEntries -AddDomains @($rawDom) -RestartIfRunning
                }
            }
            "2" {
                Write-Host ""
                Write-Host "  [A] Type executable name(s) or full path(s) (e.g. steam.exe, discord.exe)"
                Write-Host "  [B] Pick from currently running Windows applications"
                $mode = Read-Host "Choose [A/B] (default: A)"
                if ($mode -match "^[Bb]$") {
                    $procs = @(
                        Get-Process -ErrorAction SilentlyContinue |
                            Where-Object { $_.MainWindowTitle -or $_.ProcessName -in @("steam", "discord", "qbittorrent", "obs64", "Spotify", "Code", "chrome", "msedge", "firefox") } |
                            ForEach-Object { "$($_.ProcessName).exe" } |
                            Select-Object -Unique |
                            Sort-Object
                    )
                    if ($procs.Count -eq 0) {
                        Write-Warn "No foreground desktop processes detected."
                    } else {
                        Write-Host ""
                        for ($i = 0; $i -lt $procs.Count; $i++) {
                            Write-Host ("  [{0,2}] {1}" -f ($i + 1), $procs[$i])
                        }
                        $picks = Read-Host "Enter number(s) separated by commas (e.g. 1,3)"
                        $chosen = @()
                        foreach ($tok in ($picks -split ",")) {
                            $idx = 0
                            if ([int]::TryParse($tok.Trim(), [ref]$idx) -and $idx -ge 1 -and $idx -le $procs.Count) {
                                $chosen += $procs[$idx - 1]
                            }
                        }
                        if ($chosen.Count -gt 0) {
                            Update-BypassEntries -AddApps $chosen -RestartIfRunning
                        }
                    }
                } else {
                    $rawApp = Read-Host "Enter application .exe name(s) or path(s) separated by commas"
                    if (-not [string]::IsNullOrWhiteSpace($rawApp)) {
                        Update-BypassEntries -AddApps @($rawApp) -RestartIfRunning
                    }
                }
            }
            "3" {
                $store = Get-BypassStore
                if ($store.domains.Count -eq 0 -and $store.apps.Count -eq 0) {
                    Write-Warn "No custom bypass domains or applications to remove."
                } else {
                    $remDom = Read-Host "Enter domain(s) to remove (comma-separated, or Enter to skip)"
                    $remApp = Read-Host "Enter application(s) to remove (comma-separated, or Enter to skip)"
                    $dArr = if ([string]::IsNullOrWhiteSpace($remDom)) { @() } else { @($remDom) }
                    $aArr = if ([string]::IsNullOrWhiteSpace($remApp)) { @() } else { @($remApp) }
                    if ($dArr.Count -gt 0 -or $aArr.Count -gt 0) {
                        Update-BypassEntries -RemoveDomains $dArr -RemoveApps $aArr -RestartIfRunning
                    }
                }
            }
            "0" { return }
            default { Write-Warn "Invalid selection." }
        }
    }
}

# ============================================================
# MULTI-PROTOCOL URL2SINGBOX (CONFIG FORGE) ENGINE
# Supports: vless://, vmess://, trojan://, ss://, hysteria2://, hy2://,
#           tuic://, anytls://, naive+https://, naive+quic://,
#           wireguard://, wg://, socks5://, socks://, http://, https://
# ============================================================

$script:SupportedSchemesRegex = '(?i)^(vless|vmess|trojan|ss|hysteria2|hy2|tuic|anytls|naive\+https|naive\+quic|wireguard|wg|socks5?|https?)://'

function Decode-Base64Flexible([string]$InputStr) {
    $clean = ($InputStr -replace "\s+", "").Replace("-", "+").Replace("_", "/")
    $mod = $clean.Length % 4
    if ($mod -gt 0) { $clean += ("=" * (4 - $mod)) }
    return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($clean))
}

function Parse-QueryStringSafe([string]$RawQuery) {
    $map = @{}
    if ([string]::IsNullOrWhiteSpace($RawQuery)) { return $map }
    $q = $RawQuery.TrimStart("?")
    foreach ($pair in ($q -split "&")) {
        if ([string]::IsNullOrEmpty($pair)) { continue }
        $eqIdx = $pair.IndexOf("=")
        if ($eqIdx -ge 0) {
            $k = [Uri]::UnescapeDataString($pair.Substring(0, $eqIdx).Replace("+", "%20"))
            $rawVal = $pair.Substring($eqIdx + 1)
            $map[$k] = [Uri]::UnescapeDataString($rawVal)
        } else {
            $k = [Uri]::UnescapeDataString($pair.Replace("+", "%20"))
            $map[$k] = ""
        }
    }
    return $map
}

function Split-ShareUri([string]$RawUri, [string]$SchemePrefix) {
    $rest = $RawUri.Substring($SchemePrefix.Length)
    $remark = ""
    $hashIdx = $rest.IndexOf("#")
    if ($hashIdx -ge 0) {
        $remark = [Uri]::UnescapeDataString($rest.Substring($hashIdx + 1))
        $rest = $rest.Substring(0, $hashIdx)
    }
    $queryStr = ""
    $qIdx = $rest.IndexOf("?")
    if ($qIdx -ge 0) {
        $queryStr = $rest.Substring($qIdx)
        $rest = $rest.Substring(0, $qIdx)
    }
    return [pscustomobject]@{
        AuthorityAndPath = $rest
        Query            = (Parse-QueryStringSafe $queryStr)
        RawQuery         = $queryStr
        Remark           = $remark
    }
}

function ConvertTo-PunycodeHost([string]$HostName) {
    $clean = $HostName.Trim()
    if ($clean -match "^[\x00-\x7F]+$") { return $clean }
    try {
        $idn = New-Object System.Globalization.IdnMapping
        return $idn.GetAscii($clean)
    } catch {
        return $clean
    }
}

function Parse-AuthorityHostPort([string]$AuthorityAndPath) {
    $slashIdx = $AuthorityAndPath.IndexOf("/")
    $cleanAuth = if ($slashIdx -ge 0) { $AuthorityAndPath.Substring(0, $slashIdx) } else { $AuthorityAndPath }
    $atIdx = $cleanAuth.LastIndexOf("@")
    $userInfo = if ($atIdx -ge 0) { $cleanAuth.Substring(0, $atIdx) } else { "" }
    $hostPort = if ($atIdx -ge 0) { $cleanAuth.Substring($atIdx + 1) } else { $cleanAuth }

    if ($hostPort -notmatch "^(?:\[([^\]]+)\]|([^:/?#\s]+)):(\d+)$") {
        return $null
    }
    $rawHost = if ($Matches[1]) { $Matches[1] } else { $Matches[2] }
    $port = [int]$Matches[3]
    if ($port -lt 1 -or $port -gt 65535) { return $null }

    return [pscustomobject]@{
        UserInfo   = $userInfo
        Host       = (ConvertTo-PunycodeHost $rawHost)
        IsIpv6Host = [bool]$Matches[1]
        Port       = $port
    }
}

function Get-SanitizedNodeTag([string]$RawRemark, [string]$FallbackPrefix, [int]$Index, [System.Collections.Generic.HashSet[string]]$UsedTags) {
    $reserved = @("proxy", "proxy-auto", "direct", "block", "dns-out")
    $base = if ([string]::IsNullOrWhiteSpace($RawRemark)) { "$FallbackPrefix-$($Index + 1)" } else { $RawRemark.Trim() }
    $base = ($base -replace "[\r\n\t]+", " ").Trim()
    if ($base.Length -gt 48) { $base = $base.Substring(0, 48).Trim() }
    if ($reserved -contains $base.ToLowerInvariant()) {
        $base = "$base-node"
    }
    $candidate = $base
    $n = 2
    while ($UsedTags.Contains($candidate.ToLowerInvariant()) -or ($reserved -contains $candidate.ToLowerInvariant())) {
        $candidate = "$base-$n"
        $n++
    }
    $null = $UsedTags.Add($candidate.ToLowerInvariant())
    return $candidate
}

function Build-TransportFromQuery([hashtable]$Query, [string]$RawQueryStr, [string]$DefaultNet = "tcp") {
    $network = if ($Query["type"]) { $Query["type"].ToLowerInvariant() } elseif ($Query["net"]) { $Query["net"].ToLowerInvariant() } else { $DefaultNet }
    if ($network -in @("xhttp", "splithttp", "xdrive", "kcp", "mkcp")) {
        throw "Transport '$network' is not supported by sing-box core."
    }

    $transport = $null
    $transportHost = ""

    switch ($network) {
        "ws" {
            $wsPath = if ($Query["path"]) { $Query["path"] } else { "/" }
            $earlyData = $null
            $earlyHeader = "Sec-WebSocket-Protocol"

            if ($wsPath -match "[?&]ed=(\d+)") {
                $earlyData = [int]$Matches[1]
                $wsPath = ($wsPath -replace "[?&]ed=\d+", "") -replace "\?&", "?"
                if ($wsPath.EndsWith("?")) { $wsPath = $wsPath.Substring(0, $wsPath.Length - 1) }
                if (-not $wsPath) { $wsPath = "/" }
            }
            if ($wsPath -match "[?&]eh=([^&]+)") {
                $earlyHeader = $Matches[1]
                $wsPath = ($wsPath -replace "[?&]eh=[^&]+", "") -replace "\?&", "?"
                if ($wsPath.EndsWith("?")) { $wsPath = $wsPath.Substring(0, $wsPath.Length - 1) }
                if (-not $wsPath) { $wsPath = "/" }
            }

            $transport = [ordered]@{
                type = "ws"
                path = $wsPath
            }
            if ($Query["host"]) {
                $transportHost = $Query["host"]
                $transport["headers"] = [ordered]@{ Host = $transportHost }
            }
            if ($earlyData) {
                $transport["max_early_data"] = $earlyData
            }
            if ($earlyData -or ($RawQueryStr -match "[?&]eh=")) {
                $transport["early_data_header_name"] = $earlyHeader
            }
        }
        "grpc" {
            $svcName = if ($Query["serviceName"]) { $Query["serviceName"] } elseif ($Query["path"]) { $Query["path"] } else { "" }
            $transport = [ordered]@{
                type         = "grpc"
                service_name = $svcName
            }
            if ($Query["authority"]) { $transportHost = $Query["authority"] }
        }
        { $_ -in @("http", "h2") } {
            $transportHost = if ($Query["host"]) { $Query["host"] } else { "" }
            $transport = [ordered]@{ type = "http" }
            if ($transportHost) {
                $hostsArr = @($transportHost -split "," | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
                if ($hostsArr.Count -gt 0) { $transport["host"] = $hostsArr }
            }
            $transport["path"] = if ($Query["path"]) { $Query["path"] } else { "/" }
        }
        "httpupgrade" {
            $transportHost = if ($Query["host"]) { $Query["host"] } else { "" }
            $transport = [ordered]@{ type = "httpupgrade" }
            if ($transportHost) { $transport["host"] = $transportHost }
            $transport["path"] = if ($Query["path"]) { $Query["path"] } else { "/" }
        }
        default {
            $headerType = if ($Query["headerType"]) { $Query["headerType"].ToLowerInvariant() } else { "" }
            if ($headerType -eq "http") {
                $transportHost = if ($Query["host"]) { $Query["host"] } else { "" }
                $transport = [ordered]@{ type = "http" }
                if ($transportHost) { $transport["host"] = @($transportHost) }
                $transport["path"] = if ($Query["path"]) { $Query["path"] } else { "/" }
            }
        }
    }

    return [pscustomobject]@{
        Network       = $network
        Transport     = $transport
        TransportHost = $transportHost
    }
}

function Build-TlsFromQuery([hashtable]$Query, [string]$DefaultServer, [string]$TransportHost, [string]$DefaultSecurity, [string]$Tag) {
    $security = if ($Query["security"]) { $Query["security"].ToLowerInvariant() } else { $DefaultSecurity }
    $sni = if ($Query["sni"]) {
        $Query["sni"]
    } elseif ($Query["peer"]) {
        $Query["peer"]
    } elseif ($TransportHost) {
        ($TransportHost -split ",")[0].Trim()
    } else {
        $DefaultServer
    }

    $fp = if ($Query["fp"]) { $Query["fp"] } else { "" }
    $alpnParam = $Query["alpn"]
    $echParam = $Query["ech"]
    $allowInsecure = ($Query["allowInsecure"] -eq "1") -or ($Query["allowInsecure"] -ieq "true") -or ($Query["insecure"] -eq "1") -or ($Query["insecure"] -ieq "true")

    if ($security -notin @("tls", "reality")) {
        return [pscustomobject]@{ Security = "none"; Tls = $null }
    }

    $tls = [ordered]@{
        enabled     = $true
        server_name = $sni
        insecure    = $false
    }

    if ($alpnParam) {
        $alpnList = @($alpnParam -split "," | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
        if ($alpnList.Count -gt 0) { $tls["alpn"] = $alpnList }
    }

    if ($security -eq "reality") {
        $pbk = $Query["pbk"]
        if ([string]::IsNullOrWhiteSpace($pbk)) {
            throw "Reality link '$Tag' is missing required 'pbk' (public key) parameter."
        }
        $sid = if ($Query["sid"]) { $Query["sid"] } else { "" }
        $tls["reality"] = [ordered]@{
            enabled    = $true
            public_key = $pbk
            short_id   = $sid
        }
        $effectiveFp = if ($fp) { $fp } else { "random" }
        $tls["utls"] = [ordered]@{
            enabled     = $true
            fingerprint = $effectiveFp
        }
    } else {
        if ($allowInsecure) {
            Write-Warn "Node '$Tag' sets allowInsecure=1 (TLS certificate verification disabled)."
            $tls["insecure"] = $true
        }
        if ($fp) {
            $tls["utls"] = [ordered]@{
                enabled     = $true
                fingerprint = $fp
            }
        }
    }

    if ($echParam) {
        if ($echParam -match "^[A-Za-z0-9+/=_-]{20,}$") {
            $pem = "-----BEGIN ECH CONFIGS-----`n$echParam`n-----END ECH CONFIGS-----"
            $tls["ech"] = [ordered]@{
                enabled = $true
                config  = @($pem)
            }
        } else {
            $tls["ech"] = [ordered]@{
                enabled           = $true
                query_server_name = $echParam
            }
        }
    }

    return [pscustomobject]@{ Security = $security; Tls = $tls }
}

# 1. VLESS (`vless://`)
function ConvertFrom-VlessLink([string]$RawLink, [int]$Index, [System.Collections.Generic.HashSet[string]]$UsedTags) {
    $parts = Split-ShareUri -RawUri $RawLink -SchemePrefix "vless://"
    $auth = Parse-AuthorityHostPort $parts.AuthorityAndPath
    if (-not $auth -or [string]::IsNullOrWhiteSpace($auth.UserInfo)) {
        throw "Invalid vless:// URI at item #$($Index + 1)."
    }
    $uuid = [Uri]::UnescapeDataString($auth.UserInfo)
    $tag = Get-SanitizedNodeTag -RawRemark $parts.Remark -FallbackPrefix "vless" -Index $Index -UsedTags $UsedTags

    $flow = if ($parts.Query["flow"]) { $parts.Query["flow"] } else { "" }
    if ($flow -eq "xtls-rprx-vision-udp443") { $flow = "xtls-rprx-vision" }

    $tr = Build-TransportFromQuery -Query $parts.Query -RawQueryStr $parts.RawQuery -DefaultNet "tcp"
    $tl = Build-TlsFromQuery -Query $parts.Query -DefaultServer $auth.Host -TransportHost $tr.TransportHost -DefaultSecurity "none" -Tag $tag

    $outbound = [ordered]@{
        type            = "vless"
        tag             = $tag
        server          = $auth.Host
        server_port     = $auth.Port
        uuid            = $uuid
        packet_encoding = "xudp"
    }
    if ($tr.Transport) { $outbound["transport"] = $tr.Transport }
    if ($tl.Tls)       { $outbound["tls"] = $tl.Tls }
    if ($flow -and ($tl.Security -in @("tls", "reality"))) {
        $outbound["flow"] = $flow
    }

    return [pscustomobject]@{ Kind = "outbound"; Item = $outbound; Host = $auth.Host; Tag = $tag }
}

# 2. VMess (`vmess://` - V2RayN Base64 JSON & SIP URI)
function ConvertFrom-VmessLink([string]$RawLink, [int]$Index, [System.Collections.Generic.HashSet[string]]$UsedTags) {
    $body = $RawLink.Substring(8).Trim()
    if ($body -match "^[^@]+@(?:\[[^\]]+\]|[^:/?#\s]+):\d+") {
        $parts = Split-ShareUri -RawUri $RawLink -SchemePrefix "vmess://"
        $auth = Parse-AuthorityHostPort $parts.AuthorityAndPath
        if (-not $auth -or [string]::IsNullOrWhiteSpace($auth.UserInfo)) {
            throw "Invalid vmess:// URI at item #$($Index + 1)."
        }
        $uuid = [Uri]::UnescapeDataString($auth.UserInfo)
        $tag = Get-SanitizedNodeTag -RawRemark $parts.Remark -FallbackPrefix "vmess" -Index $Index -UsedTags $UsedTags
        $security = if ($parts.Query["encryption"]) { $parts.Query["encryption"] } else { "auto" }
        $tr = Build-TransportFromQuery -Query $parts.Query -RawQueryStr $parts.RawQuery -DefaultNet "tcp"
        $tl = Build-TlsFromQuery -Query $parts.Query -DefaultServer $auth.Host -TransportHost $tr.TransportHost -DefaultSecurity "none" -Tag $tag

        $outbound = [ordered]@{
            type            = "vmess"
            tag             = $tag
            server          = $auth.Host
            server_port     = $auth.Port
            uuid            = $uuid
            security        = $security
            alter_id        = 0
            packet_encoding = "xudp"
        }
        if ($tr.Transport) { $outbound["transport"] = $tr.Transport }
        if ($tl.Tls)       { $outbound["tls"] = $tl.Tls }
        return [pscustomobject]@{ Kind = "outbound"; Item = $outbound; Host = $auth.Host; Tag = $tag }
    }

    $hashIdx = $body.IndexOf("#")
    $fragRemark = ""
    if ($hashIdx -ge 0) {
        $fragRemark = [Uri]::UnescapeDataString($body.Substring($hashIdx + 1))
        $body = $body.Substring(0, $hashIdx)
    }
    $jsonText = Decode-Base64Flexible $body
    $v = $jsonText | ConvertFrom-Json
    if (-not $v.add -or -not $v.port -or -not $v.id) {
        throw "Invalid VMess JSON payload at item #$($Index + 1)."
    }

    $serverHost = ConvertTo-PunycodeHost "$($v.add)"
    $port = [int]$v.port
    $remark = if ($v.ps) { "$($v.ps)" } else { $fragRemark }
    $tag = Get-SanitizedNodeTag -RawRemark $remark -FallbackPrefix "vmess" -Index $Index -UsedTags $UsedTags

    $q = @{}
    if ($v.net)  { $q["type"] = "$($v.net)".ToLowerInvariant() }
    if ($v.type) { $q["headerType"] = "$($v.type)".ToLowerInvariant() }
    if ($v.host) { $q["host"] = "$($v.host)" }
    if ($v.path) { $q["path"] = "$($v.path)" }
    if ($v.tls -and ("$($v.tls)".ToLowerInvariant() -in @("tls", "reality"))) {
        $q["security"] = "$($v.tls)".ToLowerInvariant()
    }
    if ($v.sni)  { $q["sni"] = "$($v.sni)" }
    if ($v.fp)   { $q["fp"] = "$($v.fp)" }
    if ($v.alpn) { $q["alpn"] = "$($v.alpn)" }

    $tr = Build-TransportFromQuery -Query $q -RawQueryStr "" -DefaultNet "tcp"
    $tl = Build-TlsFromQuery -Query $q -DefaultServer $serverHost -TransportHost $tr.TransportHost -DefaultSecurity "none" -Tag $tag

    $cipher = if ($v.scy) { "$($v.scy)" } elseif ($v.security -and "$($v.security)" -ne "tls") { "$($v.security)" } else { "auto" }
    $outbound = [ordered]@{
        type            = "vmess"
        tag             = $tag
        server          = $serverHost
        server_port     = $port
        uuid            = "$($v.id)"
        security        = $cipher
        alter_id        = if ($null -ne $v.aid) { [int]$v.aid } else { 0 }
        packet_encoding = "xudp"
    }
    if ($tr.Transport) { $outbound["transport"] = $tr.Transport }
    if ($tl.Tls)       { $outbound["tls"] = $tl.Tls }

    return [pscustomobject]@{ Kind = "outbound"; Item = $outbound; Host = $serverHost; Tag = $tag }
}

# 3. Trojan (`trojan://`)
function ConvertFrom-TrojanLink([string]$RawLink, [int]$Index, [System.Collections.Generic.HashSet[string]]$UsedTags) {
    $parts = Split-ShareUri -RawUri $RawLink -SchemePrefix "trojan://"
    $auth = Parse-AuthorityHostPort $parts.AuthorityAndPath
    if (-not $auth -or [string]::IsNullOrWhiteSpace($auth.UserInfo)) {
        throw "Invalid trojan:// URI at item #$($Index + 1)."
    }
    $password = [Uri]::UnescapeDataString($auth.UserInfo)
    $tag = Get-SanitizedNodeTag -RawRemark $parts.Remark -FallbackPrefix "trojan" -Index $Index -UsedTags $UsedTags

    $tr = Build-TransportFromQuery -Query $parts.Query -RawQueryStr $parts.RawQuery -DefaultNet "tcp"
    $tl = Build-TlsFromQuery -Query $parts.Query -DefaultServer $auth.Host -TransportHost $tr.TransportHost -DefaultSecurity "tls" -Tag $tag

    $outbound = [ordered]@{
        type        = "trojan"
        tag         = $tag
        server      = $auth.Host
        server_port = $auth.Port
        password    = $password
    }
    if ($tr.Transport) { $outbound["transport"] = $tr.Transport }
    if ($tl.Tls)       { $outbound["tls"] = $tl.Tls }

    return [pscustomobject]@{ Kind = "outbound"; Item = $outbound; Host = $auth.Host; Tag = $tag }
}

# 4. Shadowsocks (`ss://` - SIP002 & Legacy Base64)
function ConvertFrom-ShadowsocksLink([string]$RawLink, [int]$Index, [System.Collections.Generic.HashSet[string]]$UsedTags) {
    $parts = Split-ShareUri -RawUri $RawLink -SchemePrefix "ss://"
    $auth = Parse-AuthorityHostPort $parts.AuthorityAndPath
    $method = ""
    $password = ""

    if ($auth -and $auth.UserInfo) {
        $decodedUser = [Uri]::UnescapeDataString($auth.UserInfo)
        if ($decodedUser -notmatch ":") {
            try { $decodedUser = Decode-Base64Flexible $decodedUser } catch {}
        }
        $colon = $decodedUser.IndexOf(":")
        if ($colon -le 0) {
            throw "Invalid Shadowsocks userinfo in link #$($Index + 1)."
        }
        $method = $decodedUser.Substring(0, $colon)
        $password = $decodedUser.Substring($colon + 1)
    } else {
        $slashIdx = $parts.AuthorityAndPath.IndexOf("/")
        $b64Part = if ($slashIdx -ge 0) { $parts.AuthorityAndPath.Substring(0, $slashIdx) } else { $parts.AuthorityAndPath }
        $decodedFull = Decode-Base64Flexible $b64Part
        $atIdx = $decodedFull.LastIndexOf("@")
        if ($atIdx -le 0) { throw "Invalid legacy ss:// link #$($Index + 1)." }
        $cred = $decodedFull.Substring(0, $atIdx)
        $hp = $decodedFull.Substring($atIdx + 1)
        $colon = $cred.IndexOf(":")
        if ($colon -le 0) { throw "Invalid Shadowsocks credentials in link #$($Index + 1)." }
        $method = $cred.Substring(0, $colon)
        $password = $cred.Substring($colon + 1)
        $auth = Parse-AuthorityHostPort $hp
        if (-not $auth) { throw "Invalid Shadowsocks host:port in link #$($Index + 1)." }
    }

    $tag = Get-SanitizedNodeTag -RawRemark $parts.Remark -FallbackPrefix "ss" -Index $Index -UsedTags $UsedTags
    $outbound = [ordered]@{
        type        = "shadowsocks"
        tag         = $tag
        server      = $auth.Host
        server_port = $auth.Port
        method      = $method
        password    = $password
    }

    if ($parts.Query["plugin"]) {
        $pluginRaw = $parts.Query["plugin"]
        $semi = $pluginRaw.IndexOf(";")
        if ($semi -gt 0) {
            $pName = $pluginRaw.Substring(0, $semi)
            $pOpts = $pluginRaw.Substring($semi + 1)
            if ($pName -in @("obfs-local", "simple-obfs")) { $pName = "obfs-local" }
            $outbound["plugin"] = $pName
            $outbound["plugin_opts"] = $pOpts
        } else {
            $outbound["plugin"] = $pluginRaw
        }
    }

    return [pscustomobject]@{ Kind = "outbound"; Item = $outbound; Host = $auth.Host; Tag = $tag }
}

# 5. Hysteria2 (`hysteria2://` & `hy2://`)
function ConvertFrom-Hysteria2Link([string]$RawLink, [int]$Index, [System.Collections.Generic.HashSet[string]]$UsedTags) {
    $prefix = if ($RawLink -match "(?i)^hysteria2://") { "hysteria2://" } else { "hy2://" }
    $parts = Split-ShareUri -RawUri $RawLink -SchemePrefix $prefix
    $auth = Parse-AuthorityHostPort $parts.AuthorityAndPath
    if (-not $auth) {
        throw "Invalid Hysteria2 URI at item #$($Index + 1)."
    }

    $password = [Uri]::UnescapeDataString($auth.UserInfo)
    $tag = Get-SanitizedNodeTag -RawRemark $parts.Remark -FallbackPrefix "hy2" -Index $Index -UsedTags $UsedTags
    $tl = Build-TlsFromQuery -Query $parts.Query -DefaultServer $auth.Host -TransportHost "" -DefaultSecurity "tls" -Tag $tag

    $outbound = [ordered]@{
        type        = "hysteria2"
        tag         = $tag
        server      = $auth.Host
        server_port = $auth.Port
        password    = $password
        tls         = $tl.Tls
    }

    if ($parts.Query["mport"]) {
        $portRanges = @()
        foreach ($seg in ($parts.Query["mport"] -split ",")) {
            $s = $seg.Trim()
            if ($s -match "^(\d+)-(\d+)$") {
                $portRanges += "$($Matches[1]):$($Matches[2])"
            } elseif ($s -match "^\d+$") {
                $portRanges += "$s`:$s"
            }
        }
        if ($portRanges.Count -gt 0) {
            $outbound["server_ports"] = $portRanges
            $outbound["hop_interval"] = if ($parts.Query["hop-interval"]) { $parts.Query["hop-interval"] } else { "30s" }
        }
    }

    if ($parts.Query["upmbps"] -and ($parts.Query["upmbps"] -match "(\d+)")) {
        $outbound["up_mbps"] = [int]$Matches[1]
    }
    if ($parts.Query["downmbps"] -and ($parts.Query["downmbps"] -match "(\d+)")) {
        $outbound["down_mbps"] = [int]$Matches[1]
    }
    if ($parts.Query["obfs"] -and $parts.Query["obfs"] -ne "none") {
        $outbound["obfs"] = [ordered]@{
            type     = $parts.Query["obfs"]
            password = $(if ($parts.Query["obfs-password"]) { $parts.Query["obfs-password"] } else { "" })
        }
    }

    return [pscustomobject]@{ Kind = "outbound"; Item = $outbound; Host = $auth.Host; Tag = $tag }
}

# 6. TUIC v5 (`tuic://`)
function ConvertFrom-TuicLink([string]$RawLink, [int]$Index, [System.Collections.Generic.HashSet[string]]$UsedTags) {
    $parts = Split-ShareUri -RawUri $RawLink -SchemePrefix "tuic://"
    $auth = Parse-AuthorityHostPort $parts.AuthorityAndPath
    if (-not $auth -or [string]::IsNullOrWhiteSpace($auth.UserInfo)) {
        throw "Invalid tuic:// URI at item #$($Index + 1)."
    }
    $decodedUser = [Uri]::UnescapeDataString($auth.UserInfo)
    $colon = $decodedUser.IndexOf(":")
    if ($colon -le 0) {
        throw "TUIC link #$($Index + 1) must contain uuid:password."
    }
    $uuid = $decodedUser.Substring(0, $colon)
    $password = $decodedUser.Substring($colon + 1)

    $tag = Get-SanitizedNodeTag -RawRemark $parts.Remark -FallbackPrefix "tuic" -Index $Index -UsedTags $UsedTags
    $tl = Build-TlsFromQuery -Query $parts.Query -DefaultServer $auth.Host -TransportHost "" -DefaultSecurity "tls" -Tag $tag
    if ($parts.Query["disable_sni"] -eq "1") {
        $tl.Tls["disable_sni"] = $true
    }

    $outbound = [ordered]@{
        type               = "tuic"
        tag                = $tag
        server             = $auth.Host
        server_port        = $auth.Port
        uuid               = $uuid
        password           = $password
        congestion_control = $(if ($parts.Query["congestion_control"]) { $parts.Query["congestion_control"] } else { "bbr" })
        udp_relay_mode     = $(if ($parts.Query["udp_relay_mode"]) { $parts.Query["udp_relay_mode"] } else { "native" })
        tls                = $tl.Tls
    }
    if (($parts.Query["reduce_rtt"] -eq "1") -or ($parts.Query["zero_rtt_handshake"] -eq "1")) {
        $outbound["zero_rtt_handshake"] = $true
    }

    return [pscustomobject]@{ Kind = "outbound"; Item = $outbound; Host = $auth.Host; Tag = $tag }
}

# 7. AnyTLS (`anytls://`)
function ConvertFrom-AnytlsLink([string]$RawLink, [int]$Index, [System.Collections.Generic.HashSet[string]]$UsedTags) {
    $parts = Split-ShareUri -RawUri $RawLink -SchemePrefix "anytls://"
    $auth = Parse-AuthorityHostPort $parts.AuthorityAndPath
    if (-not $auth -or [string]::IsNullOrWhiteSpace($auth.UserInfo)) {
        throw "Invalid anytls:// URI at item #$($Index + 1)."
    }
    $password = [Uri]::UnescapeDataString($auth.UserInfo)
    $tag = Get-SanitizedNodeTag -RawRemark $parts.Remark -FallbackPrefix "anytls" -Index $Index -UsedTags $UsedTags
    $tl = Build-TlsFromQuery -Query $parts.Query -DefaultServer $auth.Host -TransportHost "" -DefaultSecurity "tls" -Tag $tag

    $outbound = [ordered]@{
        type        = "anytls"
        tag         = $tag
        server      = $auth.Host
        server_port = $auth.Port
        password    = $password
        tls         = $tl.Tls
    }
    if ($parts.Query["idle_session_check_interval"]) { $outbound["idle_session_check_interval"] = $parts.Query["idle_session_check_interval"] }
    if ($parts.Query["idle_session_timeout"])        { $outbound["idle_session_timeout"]        = $parts.Query["idle_session_timeout"] }
    if ($parts.Query["min_idle_session"])            { $outbound["min_idle_session"]            = [int]$parts.Query["min_idle_session"] }

    return [pscustomobject]@{ Kind = "outbound"; Item = $outbound; Host = $auth.Host; Tag = $tag }
}

# 8. NaiveProxy (`naive+https://` & `naive+quic://`)
function ConvertFrom-NaiveLink([string]$RawLink, [int]$Index, [System.Collections.Generic.HashSet[string]]$UsedTags) {
    $isQuic = $RawLink -match "(?i)^naive\+quic://"
    $prefix = if ($isQuic) { "naive+quic://" } else { "naive+https://" }
    $parts = Split-ShareUri -RawUri $RawLink -SchemePrefix $prefix
    $auth = Parse-AuthorityHostPort $parts.AuthorityAndPath
    if (-not $auth) {
        throw "Invalid NaiveProxy URI at item #$($Index + 1)."
    }
    $username = ""
    $password = ""
    if ($auth.UserInfo) {
        $decoded = [Uri]::UnescapeDataString($auth.UserInfo)
        $colon = $decoded.IndexOf(":")
        if ($colon -ge 0) {
            $username = $decoded.Substring(0, $colon)
            $password = $decoded.Substring($colon + 1)
        } else {
            $username = $decoded
        }
    }

    $tag = Get-SanitizedNodeTag -RawRemark $parts.Remark -FallbackPrefix "naive" -Index $Index -UsedTags $UsedTags
    $tl = Build-TlsFromQuery -Query $parts.Query -DefaultServer $auth.Host -TransportHost "" -DefaultSecurity "tls" -Tag $tag

    $outbound = [ordered]@{
        type        = "naive"
        tag         = $tag
        server      = $auth.Host
        server_port = $auth.Port
        tls         = $tl.Tls
    }
    if ($username) { $outbound["username"] = $username }
    if ($password) { $outbound["password"] = $password }
    if ($isQuic)   { $outbound["quic"]     = $true }

    return [pscustomobject]@{ Kind = "outbound"; Item = $outbound; Host = $auth.Host; Tag = $tag }
}

# 9. WireGuard Endpoint (`wireguard://` & `wg://` -> sing-box 1.11+ top-level endpoints)
function ConvertFrom-WireguardLink([string]$RawLink, [int]$Index, [System.Collections.Generic.HashSet[string]]$UsedTags) {
    $prefix = if ($RawLink -match "(?i)^wireguard://") { "wireguard://" } else { "wg://" }
    $parts = Split-ShareUri -RawUri $RawLink -SchemePrefix $prefix
    $auth = Parse-AuthorityHostPort $parts.AuthorityAndPath
    if (-not $auth -or [string]::IsNullOrWhiteSpace($auth.UserInfo)) {
        throw "Invalid WireGuard URI at item #$($Index + 1)."
    }
    $privateKey = [Uri]::UnescapeDataString($auth.UserInfo)
    $pubKey = $parts.Query["publickey"]
    if ([string]::IsNullOrWhiteSpace($pubKey)) {
        throw "WireGuard link #$($Index + 1) is missing required 'publickey' parameter."
    }

    $addrRaw = if ($parts.Query["address"]) { $parts.Query["address"] } else { "172.16.0.2/32" }
    $addresses = @($addrRaw -split "," | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })

    $tag = Get-SanitizedNodeTag -RawRemark $parts.Remark -FallbackPrefix "wg" -Index $Index -UsedTags $UsedTags
    $peer = [ordered]@{
        address       = $auth.Host
        port          = $auth.Port
        public_key    = $pubKey
        allowed_ips   = @("0.0.0.0/0", "::/0")
    }
    if ($parts.Query["presharedkey"]) {
        $peer["pre_shared_key"] = $parts.Query["presharedkey"]
    }
    if ($parts.Query["reserved"]) {
        $nums = @($parts.Query["reserved"] -split "," | ForEach-Object { [int]$_.Trim() })
        if ($nums.Count -eq 3) { $peer["reserved"] = $nums }
    }

    $endpoint = [ordered]@{
        type        = "wireguard"
        tag         = $tag
        system      = $false
        address     = $addresses
        private_key = $privateKey
        peers       = @($peer)
    }
    if ($parts.Query["mtu"] -and ($parts.Query["mtu"] -match "^\d+$")) {
        $endpoint["mtu"] = [int]$parts.Query["mtu"]
    }

    return [pscustomobject]@{ Kind = "endpoint"; Item = $endpoint; Host = $auth.Host; Tag = $tag }
}

# 10. Generic SOCKS5 / HTTP(S) (`socks5://`, `socks://`, `http://`, `https://`)
function ConvertFrom-GenericProxyLink([string]$RawLink, [int]$Index, [System.Collections.Generic.HashSet[string]]$UsedTags) {
    if ($RawLink -notmatch "(?i)^(socks5?|https?)://") {
        throw "Invalid generic proxy URI at item #$($Index + 1)."
    }
    $scheme = $Matches[1].ToLowerInvariant()
    $prefix = "${scheme}://"
    $parts = Split-ShareUri -RawUri $RawLink -SchemePrefix $prefix
    $auth = Parse-AuthorityHostPort $parts.AuthorityAndPath
    if (-not $auth) {
        throw "Invalid $prefix URI at item #$($Index + 1)."
    }

    $username = ""
    $password = ""
    if ($auth.UserInfo) {
        $decoded = [Uri]::UnescapeDataString($auth.UserInfo)
        if ($decoded -notmatch ":" -and $scheme.StartsWith("socks")) {
            try {
                $b64 = Decode-Base64Flexible $decoded
                if ($b64 -match ":") { $decoded = $b64 }
            } catch {}
        }
        $colon = $decoded.IndexOf(":")
        if ($colon -ge 0) {
            $username = $decoded.Substring(0, $colon)
            $password = $decoded.Substring($colon + 1)
        } else {
            $username = $decoded
        }
    }

    $isSocks = $scheme.StartsWith("socks")
    $isHttps = $scheme -eq "https"
    $tag = Get-SanitizedNodeTag -RawRemark $parts.Remark -FallbackPrefix $(if ($isSocks) { "socks" } else { $scheme }) -Index $Index -UsedTags $UsedTags

    $outbound = [ordered]@{
        type        = $(if ($isSocks) { "socks" } else { "http" })
        tag         = $tag
        server      = $auth.Host
        server_port = $auth.Port
    }
    if ($username) { $outbound["username"] = $username }
    if ($password) { $outbound["password"] = $password }
    if ($isHttps) {
        $tl = Build-TlsFromQuery -Query $parts.Query -DefaultServer $auth.Host -TransportHost "" -DefaultSecurity "tls" -Tag $tag
        $outbound["tls"] = $tl.Tls
    }

    return [pscustomobject]@{ Kind = "outbound"; Item = $outbound; Host = $auth.Host; Tag = $tag }
}

function ConvertFrom-ShareLink([string]$RawLink, [int]$Index, [System.Collections.Generic.HashSet[string]]$UsedTags) {
    $raw = $RawLink.Trim()
    if ($raw -match "(?i)^vless://")               { return ConvertFrom-VlessLink -RawLink $raw -Index $Index -UsedTags $UsedTags }
    if ($raw -match "(?i)^vmess://")               { return ConvertFrom-VmessLink -RawLink $raw -Index $Index -UsedTags $UsedTags }
    if ($raw -match "(?i)^trojan://")              { return ConvertFrom-TrojanLink -RawLink $raw -Index $Index -UsedTags $UsedTags }
    if ($raw -match "(?i)^ss://")                  { return ConvertFrom-ShadowsocksLink -RawLink $raw -Index $Index -UsedTags $UsedTags }
    if ($raw -match "(?i)^(hysteria2|hy2)://")     { return ConvertFrom-Hysteria2Link -RawLink $raw -Index $Index -UsedTags $UsedTags }
    if ($raw -match "(?i)^tuic://")                { return ConvertFrom-TuicLink -RawLink $raw -Index $Index -UsedTags $UsedTags }
    if ($raw -match "(?i)^anytls://")              { return ConvertFrom-AnytlsLink -RawLink $raw -Index $Index -UsedTags $UsedTags }
    if ($raw -match "(?i)^naive\+(https|quic)://") { return ConvertFrom-NaiveLink -RawLink $raw -Index $Index -UsedTags $UsedTags }
    if ($raw -match "(?i)^(wireguard|wg)://")      { return ConvertFrom-WireguardLink -RawLink $raw -Index $Index -UsedTags $UsedTags }
    if ($raw -match "(?i)^(socks5?|https?)://")    { return ConvertFrom-GenericProxyLink -RawLink $raw -Index $Index -UsedTags $UsedTags }
    throw "Unsupported share link scheme: $raw"
}

function Expand-ShareLinkPayload([string]$RawInput) {
    $trimmed = $RawInput.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmed)) { return @() }

    if ($trimmed -notmatch "(?i)\b(vless|vmess|trojan|ss|hysteria2|hy2|tuic|anytls|naive\+https|naive\+quic|wireguard|wg|socks5?|https?)://") {
        $compact = ($trimmed -replace "\s+", "")
        if ($compact -match "^[A-Za-z0-9+/=_-]+$" -and $compact.Length -ge 16) {
            try {
                $decoded = Decode-Base64Flexible $compact
                if ($decoded -match "(?i)\b(vless|vmess|trojan|ss|hysteria2|hy2|tuic|anytls|naive\+https|naive\+quic|wireguard|wg|socks5?)://") {
                    $trimmed = $decoded
                }
            } catch {}
        }
    }

    $lines = $trimmed -split "[\r\n,]+" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" }
    return @($lines)
}

function New-HardenedBaseConfigObject {
    param(
        [string[]]$ProtectDomains = @(),
        [switch]$EchViaDns
    )

    # --- DNS Template (from template config.json: bootstrap_dns, remote_dns, direct_dns, hosts_dns) ---
    $dnsServers = @(
        [ordered]@{
            type = "local"
            tag  = "bootstrap_dns"
        },
        [ordered]@{
            type            = "https"
            server          = "cloudflare-dns.com"
            path            = "/dns-query"
            tag             = "remote_dns"
            detour          = "proxy"
            domain_resolver = "hosts_dns"
        },
        [ordered]@{
            type = "local"
            tag  = "direct_dns"
        },
        [ordered]@{
            predefined = [ordered]@{
                "dns.google"                       = @("8.8.8.8", "8.8.4.4", "2001:4860:4860::8888", "2001:4860:4860::8844")
                "dns.alidns.com"                   = @("223.5.5.5", "223.6.6.6", "2400:3200::1", "2400:3200:baba::1")
                "one.one.one.one"                  = @("1.1.1.1", "1.0.0.1", "2606:4700:4700::1111", "2606:4700:4700::1001")
                "1dot1dot1dot1.cloudflare-dns.com" = @("1.1.1.1", "1.0.0.1", "2606:4700:4700::1111", "2606:4700:4700::1001")
                "cloudflare-dns.com"               = @("104.16.249.249", "104.16.248.249", "2606:4700::6810:f8f9", "2606:4700::6810:f9f9")
                "dns.cloudflare.com"               = @("162.159.61.8", "172.64.41.8", "2a06:98c1:52::8", "2803:f800:53::8")
                "dot.pub"                          = @("1.12.12.12", "120.53.53.53")
                "doh.pub"                          = @("1.12.12.12", "120.53.53.53")
                "dns.quad9.net"                    = @("9.9.9.9", "149.112.112.112", "2620:fe::fe", "2620:fe::9")
                "dns.yandex.net"                   = @("77.88.8.8", "77.88.8.1", "2a02:6b8::feed:0ff", "2a02:6b8:0:1::feed:0ff")
                "dns.sb"                           = @("45.11.45.11", "185.222.222.222", "2a09::", "2a11::")
                "dns.umbrella.com"                 = @("208.67.220.220", "208.67.222.222", "2620:119:35::35", "2620:119:53::53")
                "dns.sse.cisco.com"                = @("208.67.220.220", "208.67.222.222", "2620:119:35::35", "2620:119:53::53")
                "engage.cloudflareclient.com"      = @("162.159.192.1", "2606:4700:d0::a29f:c001")
            }
            type = "hosts"
            tag  = "hosts_dns"
        }
    )

    $dnsRulesList = New-Object System.Collections.ArrayList
    $null = $dnsRulesList.Add([ordered]@{
        server       = "hosts_dns"
        preferred_by = "hosts_dns"
    })
    if ($ProtectDomains -and $ProtectDomains.Count -gt 0) {
        $null = $dnsRulesList.Add([ordered]@{
            server = "direct_dns"
            domain = @($ProtectDomains)
        })
    }
    $null = $dnsRulesList.Add([ordered]@{
        server     = "remote_dns"
        clash_mode = "Global"
    })
    $null = $dnsRulesList.Add([ordered]@{
        server     = "direct_dns"
        clash_mode = "Direct"
    })
    if (-not $EchViaDns) {
        $null = $dnsRulesList.Add([ordered]@{
            action     = "predefined"
            rcode      = "NOERROR"
            query_type = @(64, 65)
        })
    }
    $null = $dnsRulesList.Add([ordered]@{
        query_type = @(28)
        action     = "predefined"
        rcode      = "NOERROR"
    })
    $null = $dnsRulesList.Add([ordered]@{
        server        = "direct_dns"
        domain_suffix = @("ac.lk")
    })
    $null = $dnsRulesList.Add([ordered]@{
        server       = "direct_dns"
        process_name = @("FL64.exe", "FL64 (scaled).exe", "Kontakt.exe")
    })

    # --- Inbounds (from template config.json: TUN-only, strict_route, mtu 9000) ---
    $inbounds = @(
        [ordered]@{
            type                     = "tun"
            tag                      = "tun"
            interface_name           = "singbox_tun"
            address                  = @("172.18.0.1/30")
            mtu                      = 9000
            auto_route               = $true
            strict_route             = $true
            endpoint_independent_nat = $true
        }
    )

    # --- Route Rules (from template config.json) ---
    $routeRulesList = New-Object System.Collections.ArrayList
    $null = $routeRulesList.Add([ordered]@{
        network = @("udp")
        port    = @(135, 137, 138, 139, 5353)
        action  = "reject"
    })
    $null = $routeRulesList.Add([ordered]@{
        ip_cidr = @("224.0.0.0/3", "ff00::/8")
        action  = "reject"
    })
    $null = $routeRulesList.Add([ordered]@{
        ip_cidr = @("172.18.0.1/32")
        action  = "reject"
        method  = "drop"
    })
    $null = $routeRulesList.Add([ordered]@{
        port         = @(53)
        action       = "hijack-dns"
        process_name = @("sing-box.exe")
    })
    $null = $routeRulesList.Add([ordered]@{
        outbound     = "direct"
        process_name = @("sing-box.exe")
    })
    $null = $routeRulesList.Add([ordered]@{
        type   = "logical"
        mode   = "or"
        rules  = @(
            [ordered]@{ port = @(53) },
            [ordered]@{ protocol = @("dns") }
        )
        action = "hijack-dns"
    })
    $null = $routeRulesList.Add([ordered]@{
        outbound   = "direct"
        clash_mode = "Direct"
    })
    $null = $routeRulesList.Add([ordered]@{
        outbound   = "proxy"
        clash_mode = "Global"
    })
    $null = $routeRulesList.Add([ordered]@{
        network = @("udp")
        port    = @(443)
        action  = "reject"
    })
    $null = $routeRulesList.Add([ordered]@{
        ip_version = 6
        action     = "reject"
    })
    $null = $routeRulesList.Add([ordered]@{
        outbound      = "direct"
        ip_is_private = $true
    })
    $null = $routeRulesList.Add([ordered]@{
        outbound      = "direct"
        domain_suffix = @("ac.lk")
    })
    $null = $routeRulesList.Add([ordered]@{
        outbound     = "direct"
        process_name = @("FL64.exe", "FL64 (scaled).exe", "Kontakt.exe")
    })

    # Inject user-saved custom bypass domains & applications before catch-all proxy rule
    Append-CustomBypassRulesToLists -DnsRulesList $dnsRulesList -RouteRulesList $routeRulesList

    $null = $routeRulesList.Add([ordered]@{
        outbound   = "proxy"
        port_range = @("0:65535")
    })

    $dns = [ordered]@{
        servers = $dnsServers
        rules   = @($dnsRulesList)
        final   = "remote_dns"
    }

    $route = [ordered]@{
        default_domain_resolver = [ordered]@{ server = "direct_dns" }
        auto_detect_interface   = $true
        rules                   = @($routeRulesList)
        final                   = "proxy"
    }

    return [ordered]@{
        log          = [ordered]@{ level = "warn"; timestamp = $true }
        dns          = $dns
        inbounds     = $inbounds
        outbounds    = @()
        endpoints    = @()
        route        = $route
        experimental = [ordered]@{}
    }
}

function New-DefaultTemplateConfigJson {
    $config = New-HardenedBaseConfigObject
    # Placeholder 'proxy' outbound (direct) so schema validation passes out of the box until share link(s) are imported
    $config["outbounds"] = @(
        [ordered]@{
            type = "direct"
            tag  = "proxy"
        },
        [ordered]@{
            type = "direct"
            tag  = "direct"
        }
    )
    return ($config | ConvertTo-Json -Depth 12)
}

function New-SingBoxConfigFromShareInput([string]$RawInput) {
    $lines = Expand-ShareLinkPayload $RawInput
    if (-not $lines -or $lines.Count -eq 0) {
        throw "No proxy share links found in input."
    }

    $usedTags = New-Object 'System.Collections.Generic.HashSet[string]'
    $parsedList = @()
    $idx = 0
    foreach ($line in $lines) {
        if ($line -match $script:SupportedSchemesRegex) {
            $parsedList += ConvertFrom-ShareLink -RawLink $line -Index $idx -UsedTags $usedTags
            $idx++
        } else {
            Write-Warn "Skipping unsupported line: $($line.Substring(0, [Math]::Min(48, $line.Length)))..."
        }
    }

    if ($parsedList.Count -eq 0) {
        throw "No valid proxy share links could be parsed."
    }

    # Protect proxy server hostnames via direct_dns so outbound connection never loops
    $protectDomains = @(
        $parsedList |
            ForEach-Object { $_.Host } |
            Where-Object { $_ -and ($_ -notmatch "^\d{1,3}(\.\d{1,3}){3}$") -and ($_ -notmatch ":") } |
            Select-Object -Unique
    )

    $echViaDns = $false
    foreach ($p in $parsedList) {
        if ($p.Item.tls -and $p.Item.tls.ech -and (-not $p.Item.tls.ech.config)) {
            $echViaDns = $true
        }
    }

    $config = New-HardenedBaseConfigObject -ProtectDomains $protectDomains -EchViaDns:$echViaDns

    # --- Outbounds & Endpoints ---
    $outbounds = @()
    $endpoints = @()

    if ($parsedList.Count -eq 1) {
        $single = $parsedList[0]
        $single.Item["tag"] = "proxy"
        if ($single.Kind -eq "endpoint") {
            $endpoints += $single.Item
        } else {
            $outbounds += $single.Item
        }
    } else {
        $nodeTags = @($parsedList | ForEach-Object { $_.Tag })
        $outbounds += [ordered]@{
            type                        = "selector"
            tag                         = "proxy"
            outbounds                   = @("proxy-auto") + $nodeTags
            default                     = "proxy-auto"
            interrupt_exist_connections = $false
        }
        $outbounds += [ordered]@{
            type                        = "urltest"
            tag                         = "proxy-auto"
            outbounds                   = $nodeTags
            url                         = "https://www.gstatic.com/generate_204"
            interval                    = "3m"
            tolerance                   = 50
            interrupt_exist_connections = $false
        }
        foreach ($p in $parsedList) {
            if ($p.Kind -eq "endpoint") {
                $endpoints += $p.Item
            } else {
                $outbounds += $p.Item
            }
        }
    }

    $outbounds += [ordered]@{
        type = "direct"
        tag  = "direct"
    }

    $config["outbounds"] = $outbounds
    $config["endpoints"] = $endpoints

    $protoSummary = ($parsedList | ForEach-Object { $_.Item.type } | Group-Object | ForEach-Object { "$($_.Count)x $($_.Name)" }) -join ", "
    Write-Ok "Built hardened sing-box configuration from $($parsedList.Count) node(s) ($protoSummary)."
    return ($config | ConvertTo-Json -Depth 12)
}

function Test-IsShareLinkOrSubscriptionText([string]$RawText) {
    if ([string]::IsNullOrWhiteSpace($RawText)) { return $false }
    $t = $RawText.Trim()
    if ($t.StartsWith("{")) { return $false }
    if ($t -match "(?i)\b(vless|vmess|trojan|ss|hysteria2|hy2|tuic|anytls|naive\+https|naive\+quic|wireguard|wg|socks5?)://") {
        return $true
    }
    $expanded = Expand-ShareLinkPayload $t
    return ($expanded.Count -gt 0) -and ($expanded[0] -match $script:SupportedSchemesRegex)
}

# ============================================================
# CORE RELEASE DOWNLOAD, VERIFICATION & CONFIG INSTALLATION
# ============================================================

function Get-SingBoxRelease([string]$Channel) {
    $headers = @{ "User-Agent" = "sing-box-installer" }
    if ($Channel -eq "prerelease") {
        $releases = Invoke-RestMethod -Uri "https://api.github.com/repos/SagerNet/sing-box/releases?per_page=20" -Headers $headers
        $target = $releases | Where-Object { -not $_.draft } | Select-Object -First 1
        if (-not $target) { throw "No non-draft releases found in SagerNet/sing-box." }
        return $target
    } else {
        return Invoke-RestMethod -Uri "https://api.github.com/repos/SagerNet/sing-box/releases/latest" -Headers $headers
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
    Invoke-WebRequest -Uri $shaAsset.browser_download_url -OutFile $shaFile -UseBasicParsing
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

    $release = Get-SingBoxRelease -Channel $Channel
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
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $zipFile -UseBasicParsing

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
        $output = & $ExePath check -c $PathToCheck 2>&1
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
        throw "Security error: Plaintext HTTP URLs are blocked. Use HTTPS, share link(s), or a local file path."
    } elseif ($trimmedInput -match "(?i)^https://") {
        Write-Info "Downloading config / subscription over HTTPS..."
        $rawDownload = Join-Path $TempDir "remote.raw"
        Invoke-WebRequest -Uri $trimmedInput -OutFile $rawDownload -UseBasicParsing
        $rawText = Get-Content -Path $rawDownload -Raw -Encoding UTF8
        if (Test-IsShareLinkOrSubscriptionText $rawText) {
            Write-Info "Detected share link / Base64 subscription payload; generating hardened sing-box config.json..."
            $generatedJson = New-SingBoxConfigFromShareInput $rawText
            Set-Content -Path $stagedConfig -Value $generatedJson -Encoding UTF8
        } else {
            Move-Item -Path $rawDownload -Destination $stagedConfig -Force
        }
        $isRemote = $true
    } elseif (Test-IsShareLinkOrSubscriptionText $trimmedInput) {
        Write-Info "Parsing share link(s) via built-in url2singbox engine..."
        $generatedJson = New-SingBoxConfigFromShareInput $trimmedInput
        Set-Content -Path $stagedConfig -Value $generatedJson -Encoding UTF8
    } elseif (Test-Path $trimmedInput) {
        $fileText = Get-Content -Path $trimmedInput -Raw -Encoding UTF8
        if (Test-IsShareLinkOrSubscriptionText $fileText) {
            Write-Info "Detected share link list in file; generating hardened sing-box config.json..."
            $generatedJson = New-SingBoxConfigFromShareInput $fileText
            Set-Content -Path $stagedConfig -Value $generatedJson -Encoding UTF8
        } else {
            Copy-Item -Path $trimmedInput -Destination $stagedConfig -Force
        }
    } else {
        throw "Input is neither an existing file path, an HTTPS URL, nor supported share link(s): $trimmedInput"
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

    # Also apply any saved custom bypass domains/apps if user imported a raw JSON file
    $store = Get-BypassStore
    if ($store.domains.Count -gt 0 -or $store.apps.Count -gt 0) {
        $null = Sync-BypassRulesToActiveConfig -Store $store
    }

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

    Start-Sleep -Milliseconds 1500
    $state = Get-RunnerState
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
        throw "No remote HTTPS config/subscription URL saved. Install or import from an HTTPS URL first."
    }
    Write-Info "Refreshing config / subscription from saved URL..."
    Stage-And-InstallConfig $savedUrl
    Stop-RunnerCleanly
    Start-And-VerifyRunner
}

function Invoke-ShareLinkImportInteractive([string]$DirectInput = "") {
    if (-not (Test-Path $ExePath)) {
        throw "sing-box.exe is not installed in $InstallDir. Run Install first."
    }
    $raw = $DirectInput
    if ([string]::IsNullOrWhiteSpace($raw)) {
        Write-Host ""
        Write-Host "Import Proxy Share Link(s) or HTTPS Subscription (url2singbox)" -ForegroundColor Cyan
        Write-Host "  Supported: vless://, vmess://, trojan://, ss://, hysteria2://, tuic://, anytls://, naive+https://, wireguard://, socks5://"
        Write-Host "  - Paste one or multiple share links (separated by commas or one per prompt)"
        Write-Host "  - Or paste an https:// subscription URL / local .txt file path"
        Write-Host ""
        $lines = @()
        $first = Read-Host "Paste share link(s) or subscription URL"
        if ([string]::IsNullOrWhiteSpace($first)) {
            Write-Info "Import cancelled."
            return
        }
        $lines += $first
        if ($first -match $script:SupportedSchemesRegex) {
            while ($true) {
                $more = Read-Host "Add another share link (or press Enter to build config)"
                if ([string]::IsNullOrWhiteSpace($more)) { break }
                $lines += $more
            }
        }
        $raw = $lines -join "`n"
    }

    Stage-And-InstallConfig $raw
    if (Get-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue) {
        Stop-RunnerCleanly
        Start-And-VerifyRunner
    } else {
        Register-SingBoxTask
        Start-And-VerifyRunner
    }
}

function Invoke-RollbackInteractive([string]$TargetMode = "") {
    $hasCfgBak = Test-Path $BackupConfig
    $hasExeBak = Test-Path $BackupExe

    if (-not $hasCfgBak -and -not $hasExeBak) {
        throw "No backup files found ($BackupConfig or $BackupExe)."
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
    if ($ShareUrl)     { return $ShareUrl }

    $savedUrl = Get-SavedConfigSourceUrl
    $candidates = @(
        (Join-Path (Get-Location) "config.json"),
        (Join-Path $env:USERPROFILE "Downloads\config.json"),
        $TargetConfig
    )
    $detected = if ($savedUrl) { $savedUrl } else { ($candidates | Where-Object { Test-Path $_ } | Select-Object -First 1) }

    Write-Host ""
    if ($detected) {
        $inputPath = Read-Host "Enter config.json path, HTTPS URL, or proxy share link [Press Enter for: $detected]"
        if ([string]::IsNullOrWhiteSpace($inputPath)) { return $detected }
        return $inputPath.Trim('"')
    } else {
        $inputPath = Read-Host "Enter config.json path, HTTPS URL, or proxy share link (leave blank for built-in template)"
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

            if (($BypassDomains -and $BypassDomains.Count -gt 0) -or ($BypassApps -and $BypassApps.Count -gt 0)) {
                Update-BypassEntries -AddDomains $BypassDomains -AddApps $BypassApps
            }

            Install-SingBoxBinary -Channel $SelectedChannel | Out-Null

            $effectiveSource = if ($ShareUrl) { $ShareUrl } else { $SelectedConfig }
            if ($effectiveSource) {
                Stage-And-InstallConfig $effectiveSource
            } elseif (-not (Test-Path $TargetConfig)) {
                Write-Info "No config or share link supplied; generating built-in hardened template config.json..."
                $tplJson = New-DefaultTemplateConfigJson
                Set-Content -Path $TargetConfig -Value $tplJson -Encoding UTF8
                Protect-SensitiveFile $TargetConfig
                Write-Ok "Installed built-in hardened template config.json to $TargetConfig (import a share link anytime via [7] or -Action import-url)."
            }

            Register-SingBoxTask
            $null = Save-SelfForCli

            if (Test-Path $TargetConfig) {
                Protect-SensitiveFile $TargetConfig
                Test-SingBoxConfigFile $TargetConfig
                Start-And-VerifyRunner
            }
        }

        "init-template" {
            New-Item -ItemType Directory -Path $InstallDir, $LogDir -Force | Out-Null
            if (($BypassDomains -and $BypassDomains.Count -gt 0) -or ($BypassApps -and $BypassApps.Count -gt 0)) {
                Update-BypassEntries -AddDomains $BypassDomains -AddApps $BypassApps
            }
            New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
            $stagedTpl = Join-Path $TempDir "config.template.json"
            Set-Content -Path $stagedTpl -Value (New-DefaultTemplateConfigJson) -Encoding UTF8
            if (Test-Path $ExePath) {
                Test-SingBoxConfigFile $stagedTpl
            }
            if (Test-Path $TargetConfig) {
                Copy-Item -Path $TargetConfig -Destination $BackupConfig -Force
                Protect-SensitiveFile $BackupConfig
                Write-Info "Backed up previous config to $BackupConfig"
            }
            Move-Item -Path $stagedTpl -Destination $TargetConfig -Force
            Protect-SensitiveFile $TargetConfig
            Set-SavedConfigSourceUrl ""
            Write-Ok "Generated built-in hardened template config.json at $TargetConfig."
            if ((Get-RunnerState) -eq "Running") {
                Stop-RunnerCleanly
                Start-And-VerifyRunner
            }
        }

        { $_ -in @("import-url", "import-vless") } {
            if (($BypassDomains -and $BypassDomains.Count -gt 0) -or ($BypassApps -and $BypassApps.Count -gt 0)) {
                Update-BypassEntries -AddDomains $BypassDomains -AddApps $BypassApps
            }
            $rawInput = if ($ShareUrl) { $ShareUrl } else { $SelectedConfig }
            Invoke-ShareLinkImportInteractive -DirectInput $rawInput
        }

        "add-bypass" {
            if ((-not $BypassDomains -or $BypassDomains.Count -eq 0) -and (-not $BypassApps -or $BypassApps.Count -eq 0)) {
                throw "Specify -BypassDomains and/or -BypassApps with -Action add-bypass."
            }
            Update-BypassEntries -AddDomains $BypassDomains -AddApps $BypassApps -RestartIfRunning
        }

        "remove-bypass" {
            if ((-not $BypassDomains -or $BypassDomains.Count -eq 0) -and (-not $BypassApps -or $BypassApps.Count -eq 0)) {
                throw "Specify -BypassDomains and/or -BypassApps with -Action remove-bypass."
            }
            Update-BypassEntries -RemoveDomains $BypassDomains -RemoveApps $BypassApps -RestartIfRunning
        }

        "list-bypass" {
            Show-BypassSummary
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
            Invoke-RollbackInteractive -TargetMode "both"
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
            $bStore = Get-BypassStore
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
                Write-Host "  Custom Bypass: $($bStore.domains.Count) domain(s), $($bStore.apps.Count) app(s)"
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
        $effCfg = if ($ShareUrl) { $ShareUrl } else { $ConfigPath }
        $null = Invoke-Action -SelectedAction $Action -SelectedConfig $effCfg -SelectedChannel $chan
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
                $bStore = Get-BypassStore
                $bypassBadge = if (($bStore.domains.Count + $bStore.apps.Count) -gt 0) { " [$($bStore.domains.Count)d/$($bStore.apps.Count)a]" } else { "" }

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
                Write-Host "  [7] Import Share Link(s) / Subscription (url2singbox)"
                Write-Host "  [8] Manage Proxy Bypass (Domains & Applications)$bypassBadge"
                if ($hasRemoteUrl) {
                    Write-Host "  [9] Refresh Config / Subscription from Saved HTTPS URL"
                } else {
                    Write-Host "  [9] Refresh Config / Subscription from Saved URL (none)" -ForegroundColor DarkGray
                }
                Write-Host " [10] Rollback Previous Config / Core Backup"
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
                    "7" { Invoke-ShareLinkImportInteractive }
                    "8" { Invoke-BypassManagerInteractive }
                    "9" { Invoke-ConfigRefresh }
                    "10" { Invoke-RollbackInteractive }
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
