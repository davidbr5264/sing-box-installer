<#
.SYNOPSIS
    Interactive & unattended Windows Service installer for sing-box (via NSSM).
.USAGE
    Interactive (one-liner):
        irm https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1 | iex

    Unattended with flags:
        & ([scriptblock]::Create((irm https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1))) -Action install -ConfigPath "C:\path\to\config.json"
#>

param(
    [Parameter(Mandatory = $false)]
    [ValidateSet("", "install", "update", "restart", "status", "uninstall")]
    [string]$Action = "",

    [Parameter(Mandatory = $false)]
    [string]$ConfigPath = "",

    [Parameter(Mandatory = $false)]
    [string]$InstallDir = "$env:ProgramFiles\sing-box",

    [Parameter(Mandatory = $false)]
    [string]$ServiceName = "sing-box",

    [Parameter(Mandatory = $false)]
    [string]$ScriptUrl = "https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1"
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# --- Auto-Elevate to Administrator ---
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin) {
    Write-Host "[INFO] Requesting Administrator privileges..." -ForegroundColor Yellow
    if ($PSCommandPath) {
        $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
        if ($Action)     { $argList += " -Action `"$Action`"" }
        if ($ConfigPath) { $argList += " -ConfigPath `"$ConfigPath`"" }
        Start-Process powershell.exe -Verb RunAs -ArgumentList $argList
    } else {
        $cmd = if ($Action) {
            "& ([scriptblock]::Create((irm '$ScriptUrl'))) -Action '$Action' -ConfigPath '$ConfigPath'"
        } else {
            "irm '$ScriptUrl' | iex"
        }
        Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -Command `"$cmd`""
    }
    return
}

$TempDir      = Join-Path $env:TEMP "singbox-setup-$(Get-Random)"
$LogDir       = Join-Path $InstallDir "logs"
$ExePath      = Join-Path $InstallDir "sing-box.exe"
$NssmExe      = Join-Path $InstallDir "nssm.exe"
$TargetConfig = Join-Path $InstallDir "config.json"
$LocalScript  = Join-Path $InstallDir "install.ps1"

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

function Save-SelfForCli {
    try {
        if ($PSCommandPath -and (Test-Path $PSCommandPath)) {
            if ($PSCommandPath -ne $LocalScript) {
                Copy-Item -Path $PSCommandPath -Destination $LocalScript -Force
            }
        } else {
            Invoke-WebRequest -Uri $ScriptUrl -OutFile $LocalScript -UseBasicParsing
        }

        if (Test-Path $LocalScript) {
            $binDir = Join-Path $InstallDir "bin"
            New-Item -ItemType Directory -Path $binDir -Force | Out-Null

            # Clean up legacy shim if present
            $legacyShim = Join-Path $InstallDir "singbox.cmd"
            if (Test-Path $legacyShim) { Remove-Item $legacyShim -Force }

            # Smart wrapper: no args -> service menu; with args -> native sing-box.exe
            $cmdShim = Join-Path $binDir "sing-box.cmd"
            $shimContent = @"
@echo off
if "%~1"=="" (
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0..\install.ps1"
) else (
    "%~dp0..\sing-box.exe" %*
)
"@
            Set-Content -Path $cmdShim -Value $shimContent -Encoding ASCII

            # Ensure binDir is on Machine PATH (and remove root InstallDir if added previously)
            $machinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
            $pathEntries = $machinePath -split ";" | Where-Object {
                $_ -and ($_ -ne $InstallDir) -and ($_ -ne $binDir)
            }
            $newPath = ($pathEntries + $binDir) -join ";"
            [Environment]::SetEnvironmentVariable("Path", $newPath, "Machine")
            if ($env:Path -notlike "*$binDir*") {
                $env:Path = "$env:Path;$binDir"
            }
        }
    } catch {
        Write-Warn "Could not configure 'sing-box' CLI wrapper: $_"
    }
}

function Install-SingBoxBinary {
    $arch = Get-CpuArch
    Write-Info "Fetching latest sing-box release metadata ($arch)..."
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/SagerNet/sing-box/releases/latest" -Headers @{ "User-Agent" = "sing-box-installer" }
    $asset = $release.assets | Where-Object { $_.name -match "windows-$arch\.zip$" } | Select-Object -First 1
    if (-not $asset) { throw "Could not find windows-$arch asset in release $($release.tag_name)." }

    New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
    $zipFile = Join-Path $TempDir $asset.name
    Write-Info "Downloading $($asset.name) ($($release.tag_name))..."
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $zipFile

    Expand-Archive -Path $zipFile -DestinationPath $TempDir -Force
    $extractedExe = Get-ChildItem -Path $TempDir -Filter "sing-box.exe" -Recurse | Select-Object -First 1
    if (-not $extractedExe) { throw "sing-box.exe not found inside archive." }

    Copy-Item -Path $extractedExe.FullName -Destination $ExePath -Force
    Write-Ok "Installed sing-box $($release.tag_name) to $ExePath"
}

function Install-NssmBinary {
    if (Test-Path $NssmExe) { return }

    $nssmZip = Join-Path $TempDir "nssm.zip"
    New-Item -ItemType Directory -Path $TempDir -Force | Out-Null

    Write-Info "Downloading NSSM service wrapper..."
    Invoke-WebRequest -Uri "https://nssm.cc/ci/nssm-2.24-101-g897c7ad.zip" -OutFile $nssmZip
    Expand-Archive -Path $nssmZip -DestinationPath (Join-Path $TempDir "nssm") -Force

    $extractedNssm = Get-ChildItem -Path (Join-Path $TempDir "nssm") -Filter "nssm.exe" -Recurse |
        Where-Object { $_.FullName -match "win64" } | Select-Object -First 1
    if (-not $extractedNssm) { throw "nssm.exe not found in archive." }

    Copy-Item -Path $extractedNssm.FullName -Destination $NssmExe -Force
    Write-Ok "Installed nssm.exe"
}

function Test-SingBoxConfig {
    if (-not (Test-Path $TargetConfig)) {
        throw "Config file not found at $TargetConfig."
    }
    Write-Info "Validating $TargetConfig..."
    $output = & $ExePath check -c $TargetConfig 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Configuration validation failed:`n$output"
    }
    Write-Ok "Configuration syntax and schema check passed."
}

function Register-NssmService {
    $existing = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($existing) {
        & $NssmExe stop $ServiceName 2>$null | Out-Null
        & $NssmExe remove $ServiceName confirm 2>$null | Out-Null
    }

    Write-Info "Registering Windows service '$ServiceName' via NSSM..."
    & $NssmExe install $ServiceName $ExePath | Out-Null
    & $NssmExe set $ServiceName AppParameters "run -c \`"$TargetConfig\`"" | Out-Null
    & $NssmExe set $ServiceName AppDirectory $InstallDir | Out-Null
    & $NssmExe set $ServiceName DisplayName "sing-box Proxy Service" | Out-Null
    & $NssmExe set $ServiceName Description "sing-box universal proxy platform managed by NSSM" | Out-Null
    & $NssmExe set $ServiceName Start SERVICE_AUTO_START | Out-Null

    # Logging & automatic rotation (10 MB cap)
    & $NssmExe set $ServiceName AppStdout (Join-Path $LogDir "sing-box.log") | Out-Null
    & $NssmExe set $ServiceName AppStderr (Join-Path $LogDir "sing-box.log") | Out-Null
    & $NssmExe set $ServiceName AppRotateFiles 1 | Out-Null
    & $NssmExe set $ServiceName AppRotateOnline 1 | Out-Null
    & $NssmExe set $ServiceName AppRotateBytes 10485760 | Out-Null

    # Crash recovery
    & $NssmExe set $ServiceName AppThrottle 5000 | Out-Null
    & $NssmExe set $ServiceName AppExit Default Restart | Out-Null

    if (-not (Get-NetFirewallRule -DisplayName "sing-box Core" -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName "sing-box Core" -Direction Inbound -Program $ExePath -Action Allow -Profile Any | Out-Null
    }
    Write-Ok "Service '$ServiceName' registered."
}

function Resolve-ConfigInteractive([string]$ProvidedPath) {
    if ($ProvidedPath) { return $ProvidedPath }

    $candidates = @(
        (Join-Path (Get-Location) "config.json"),
        (Join-Path $env:USERPROFILE "Downloads\config.json"),
        $TargetConfig
    )
    $detected = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1

    Write-Host ""
    if ($detected) {
        $inputPath = Read-Host "Enter path or URL to config.json [Press Enter for: $detected]"
        if ([string]::IsNullOrWhiteSpace($inputPath)) { return $detected }
        return $inputPath.Trim('"')
    } else {
        $inputPath = Read-Host "Enter path or URL to config.json (leave blank to install binaries only)"
        return $inputPath.Trim('"')
    }
}

function Invoke-Action([string]$SelectedAction, [string]$SelectedConfig) {
    switch ($SelectedAction) {
        "install" {
            New-Item -ItemType Directory -Path $InstallDir, $LogDir -Force | Out-Null

            if ($SelectedConfig) {
                if ($SelectedConfig -match "^https?://") {
                    Write-Info "Downloading config.json from URL..."
                    Invoke-WebRequest -Uri $SelectedConfig -OutFile $TargetConfig -UseBasicParsing
                    Write-Ok "Saved config.json to $TargetConfig"
                } elseif (Test-Path $SelectedConfig) {
                    if ((Resolve-Path $SelectedConfig).Path -ne $TargetConfig) {
                        Copy-Item -Path $SelectedConfig -Destination $TargetConfig -Force
                    }
                    Write-Ok "Loaded config.json into $TargetConfig"
                } else {
                    throw "Config file not found: $SelectedConfig"
                }
            }

            Install-SingBoxBinary
            Install-NssmBinary
            Register-NssmService
            Save-SelfForCli

            if (Test-Path $TargetConfig) {
                Test-SingBoxConfig
                & $NssmExe start $ServiceName | Out-Null
                Write-Ok "Service '$ServiceName' is running. Type 'sing-box' anytime to manage."
            } else {
                Write-Warn "No config.json supplied. Place it at $TargetConfig and run option [3] Restart."
            }
        }

        "update" {
            if (-not (Test-Path $NssmExe)) { throw "sing-box is not installed in $InstallDir." }
            Write-Info "Stopping '$ServiceName' for binary upgrade..."
            & $NssmExe stop $ServiceName | Out-Null
            Install-SingBoxBinary
            Save-SelfForCli
            if (Test-Path $TargetConfig) { Test-SingBoxConfig }
            & $NssmExe start $ServiceName | Out-Null
            Write-Ok "Upgrade complete and service restarted."
        }

        "restart" {
            Test-SingBoxConfig
            Write-Info "Restarting '$ServiceName'..."
            & $NssmExe restart $ServiceName | Out-Null
            Write-Ok "Service '$ServiceName' restarted."
        }

        "status" {
            $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
            Write-Host ""
            if (-not $svc) {
                Write-Warn "Service '$ServiceName' is not installed."
            } else {
                $ver = if (Test-Path $ExePath) { (& $ExePath version | Select-Object -First 1) } else { "unknown" }
                Write-Host "  Service : $($svc.Name) [$($svc.Status)]" -ForegroundColor Green
                Write-Host "  Version : $ver"
                Write-Host "  Config  : $TargetConfig"
                Write-Host "  Logs    : $(Join-Path $LogDir 'sing-box.log')"
            }
            Write-Host ""
        }

        "uninstall" {
            Write-Info "Stopping and removing service '$ServiceName'..."
            if (Test-Path $NssmExe) {
                & $NssmExe stop $ServiceName 2>$null | Out-Null
                & $NssmExe remove $ServiceName confirm 2>$null | Out-Null
            } else {
                sc.exe delete $ServiceName 2>$null | Out-Null
            }
            Remove-NetFirewallRule -DisplayName "sing-box Core" -ErrorAction SilentlyContinue

            # Remove bin folder from Machine PATH
            $binDir = Join-Path $InstallDir "bin"
            $machinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
            $cleanedPath = ($machinePath -split ";" | Where-Object {
                $_ -and ($_ -ne $InstallDir) -and ($_ -ne $binDir)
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
        Invoke-Action -SelectedAction $Action -SelectedConfig $ConfigPath
    } else {
        while ($true) {
            Clear-Host
            $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
            $statusLabel = if ($svc) { "$($svc.Status)" } else { "Not Installed" }
            Write-Host "==============================================" -ForegroundColor Cyan
            Write-Host "   sing-box Windows Service Manager (NSSM)    " -ForegroundColor Cyan
            Write-Host "   Status: $statusLabel" -ForegroundColor White
            Write-Host "==============================================" -ForegroundColor Cyan
            Write-Host "  [1] Install / Reconfigure Service"
            Write-Host "  [2] Update sing-box Core to Latest"
            Write-Host "  [3] Validate Config & Restart Service"
            Write-Host "  [4] Show Service Status & Version"
            Write-Host "  [5] View Recent Logs (Last 30 lines)"
            Write-Host "  [6] Uninstall Service & Clean Up"
            Write-Host "  [0] Exit"
            Write-Host "==============================================" -ForegroundColor Cyan

            $choice = Read-Host "Select an option"
            try {
                switch ($choice) {
                    "1" {
                        $cfg = Resolve-ConfigInteractive -ProvidedPath $ConfigPath
                        Invoke-Action -SelectedAction "install" -SelectedConfig $cfg
                    }
                    "2" { Invoke-Action -SelectedAction "update" -SelectedConfig "" }
                    "3" { Invoke-Action -SelectedAction "restart" -SelectedConfig "" }
                    "4" { Invoke-Action -SelectedAction "status" -SelectedConfig "" }
                    "5" {
                        $logFile = Join-Path $LogDir "sing-box.log"
                        if (Test-Path $logFile) { Get-Content $logFile -Tail 30 }
                        else { Write-Warn "No log file found at $logFile" }
                    }
                    "6" {
                        $confirm = Read-Host "Type YES to completely remove sing-box"
                        if ($confirm -eq "YES") { Invoke-Action -SelectedAction "uninstall" -SelectedConfig "" }
                    }
                    "0" { return }
                    default { Write-Warn "Invalid selection." }
                }
            } catch {
                Write-Host "[ERROR] $_" -ForegroundColor Red
            }
            Write-Host ""
            Read-Host "Press Enter to continue"
        }
    }
}
finally {
    if (Test-Path $TempDir) {
        Remove-Item -Path $TempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
