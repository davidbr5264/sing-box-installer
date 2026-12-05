<#
.SYNOPSIS
    Interactive & unattended Windows background runner for sing-box (Native Scheduled Task, zero external dependencies).
.USAGE
    Interactive (one-liner):
        irm https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1 | iex

    Unattended with flags:
        & ([scriptblock]::Create((irm https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1))) -Action install -ConfigPath "C:\path\to\config.json"
        & ([scriptblock]::Create((irm https://raw.githubusercontent.com/davidbr5264/sing-box-installer/main/install.ps1))) -Action install -PreRelease -ConfigPath "C:\path\to\config.json"
#>

param(
    [Parameter(Mandatory = $false)]
    [ValidateSet("", "install", "update", "restart", "start", "stop", "status", "edit", "logs", "uninstall")]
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
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

if ($ScriptUrl -notmatch "^https://") {
    throw "Security error: -ScriptUrl must use HTTPS."
}

# --- Auto-Elevate to Administrator (EncodedCommand-safe) ---
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin) {
    Write-Host "[INFO] Requesting Administrator privileges..." -ForegroundColor Yellow
    if ($PSCommandPath -and (Test-Path $PSCommandPath)) {
        $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
        if ($Action)     { $argList += " -Action `"$Action`"" }
        if ($ConfigPath) { $argList += " -ConfigPath `"$ConfigPath`"" }
        if ($PreRelease) { $argList += " -PreRelease" }
        Start-Process powershell.exe -Verb RunAs -ArgumentList $argList
    } else {
        $escapedUrl = $ScriptUrl.Replace("'", "''")
        $cmd = if ($Action -or $PreRelease) {
            $parts = @("& ([scriptblock]::Create((irm '$escapedUrl')))")
            if ($Action)     { $parts += "-Action '$($Action.Replace("'", "''"))'" }
            if ($ConfigPath) { $parts += "-ConfigPath '$($ConfigPath.Replace("'", "''"))'" }
            if ($PreRelease) { $parts += "-PreRelease" }
            $parts -join " "
        } else {
            "irm '$escapedUrl' | iex"
        }
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
        Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
    }
    return
}

$TempDir        = Join-Path $env:TEMP ("singbox-setup-" + [System.IO.Path]::GetRandomFileName())
$LogDir         = Join-Path $InstallDir "logs"
$LogFile        = Join-Path $LogDir "sing-box.log"
$ExePath        = Join-Path $InstallDir "sing-box.exe"
$LegacyNssmExe  = Join-Path $InstallDir "nssm.exe"
$TargetConfig   = Join-Path $InstallDir "config.json"
$BackupConfig   = Join-Path $InstallDir "config.json.bak"
$LocalScript    = Join-Path $InstallDir "install.ps1"
$ChannelFile    = Join-Path $InstallDir "channel.txt"
$UpdateTaskName = "$ServiceName-auto-update"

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

function Get-InstalledSingBoxVersion {
    if (-not (Test-Path $ExePath)) { return $null }
    try {
        $firstLine = (& $ExePath version 2>$null | Select-Object -First 1)
        if ($firstLine -match "version\s+([^\s]+)") {
            return $Matches[1].TrimStart("v")
        }
    } catch {}
    return $null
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

function Get-RunnerState {
    $task = Get-ScheduledTask -TaskName $ServiceName -ErrorAction SilentlyContinue
    if (-not $task) { return "Not Installed" }
    $procRunning = $null -ne (Get-CimInstance Win32_Process -Filter "Name = 'sing-box.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ExecutablePath -and $_.ExecutablePath.Equals($ExePath, [System.StringComparison]::OrdinalIgnoreCase) })
    if ($procRunning) { return "Running" }
    if ($task.State -eq "Disabled") { return "Disabled" }
    return "Stopped"
}

function Save-SelfForCli {
    param([switch]$ForceRemoteRefresh)
    try {
        $stagedScript = Join-Path $TempDir "install.ps1.new"
        New-Item -ItemType Directory -Path $TempDir -Force | Out-Null

        if ((-not $ForceRemoteRefresh) -and $PSCommandPath -and (Test-Path $PSCommandPath) -and ($PSCommandPath -ne $LocalScript)) {
            Copy-Item -Path $PSCommandPath -Destination $stagedScript -Force
        } else {
            $fetchUrl = if ($ScriptUrl -match "\?") {
                "$ScriptUrl&t=$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())"
            } else {
                "$ScriptUrl?t=$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())"
            }
            Invoke-WebRequest -Uri $fetchUrl -OutFile $stagedScript -UseBasicParsing
        }

        if ((Test-Path $stagedScript) -and ((Get-Item $stagedScript).Length -gt 1024)) {
            Test-PowerShellSyntax $stagedScript
            Move-Item -Path $stagedScript -Destination $LocalScript -Force
        }

        if (Test-Path $LocalScript) {
            $binDir = Join-Path $InstallDir "bin"
            New-Item -ItemType Directory -Path $binDir -Force | Out-Null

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
        Write-Warn "Could not update local 'sing-box' CLI wrapper: $_"
    }
}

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

    # Optional security hygiene warning if config is standard JSON
    try {
        $cfgObj = Get-Content $PathToCheck -Raw | ConvertFrom-Json -ErrorAction Stop
        if ($cfgObj.experimental -and $cfgObj.experimental.clash_api) {
            $ctrl = "$($cfgObj.experimental.clash_api.external_controller)"
            $secret = "$($cfgObj.experimental.clash_api.secret)"
            if (($ctrl -match "^(0\.0\.0\.0|\[::\]|::):") -and [string]::IsNullOrWhiteSpace($secret)) {
                Write-Warn "Security notice: clash_api.external_controller ($ctrl) is bound to all interfaces without a secret."
            }
        }
    } catch {}

    Write-Ok "Configuration syntax and schema check passed."
}

function Stage-And-InstallConfig([string]$SourceConfig) {
    if (-not $SourceConfig) { return }

    New-Item -ItemType Directory -Path $TempDir -Force | Out-Null
    $stagedConfig = Join-Path $TempDir "config.staged.json"

    if ($SourceConfig -match "^http://") {
        throw "Security error: Plaintext HTTP URLs are blocked for config.json. Use HTTPS or a local file path."
    } elseif ($SourceConfig -match "^https://") {
        Write-Info "Downloading config.json over HTTPS..."
        Invoke-WebRequest -Uri $SourceConfig -OutFile $stagedConfig -UseBasicParsing
    } elseif (Test-Path $SourceConfig) {
        Copy-Item -Path $SourceConfig -Destination $stagedConfig -Force
    } else {
        throw "Config file not found: $SourceConfig"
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
    Write-Ok "Background task '$ServiceName' is verified Running. Type 'sing-box' anytime to manage."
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

    $candidates = @(
        (Join-Path (Get-Location) "config.json"),
        (Join-Path $env:USERPROFILE "Downloads\config.json"),
        $TargetConfig
    )
    $detected = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1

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

function Switch-ChannelAndUpdate {
    if (-not (Test-Path $ExePath)) { throw "sing-box is not installed in $InstallDir. Run Install first." }
    $current = Get-ReleaseChannel
    $next = if ($current -eq "prerelease") { "stable" } else { "prerelease" }
    Write-Info "Switching release channel from '$current' to '$next'..."
    Set-ReleaseChannel $next
    $updated = Install-SingBoxBinary -SkipIfLatest -Channel $next
    if ($updated) {
        Write-Info "Stopping '$ServiceName' to apply $next core..."
        Stop-RunnerCleanly
        if (Test-Path $TargetConfig) { Test-SingBoxConfigFile $TargetConfig }
        Start-And-VerifyRunner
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
            Save-SelfForCli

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
            Save-SelfForCli -ForceRemoteRefresh
            $channel = if ($PreRelease) { "prerelease" } else { Get-ReleaseChannel }
            $updated = Install-SingBoxBinary -SkipIfLatest -Channel $channel
            if ($updated) {
                Write-Info "Stopping '$ServiceName' to apply binary update..."
                Stop-RunnerCleanly
                if (Test-Path $TargetConfig) { Test-SingBoxConfigFile $TargetConfig }
                Start-And-VerifyRunner
            }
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

        "logs" {
            if (-not (Test-Path $LogFile)) {
                Write-Warn "No log file found at $LogFile"
                return
            }
            Write-Info "Streaming $LogFile (Press Ctrl+C to exit)..."
            Get-Content $LogFile -Tail 30 -Wait
        }

        "status" {
            $state = Get-RunnerState
            $updTask = Get-ScheduledTask -TaskName $UpdateTaskName -ErrorAction SilentlyContinue
            Write-Host ""
            if ($state -eq "Not Installed") {
                Write-Warn "Scheduled Task '$ServiceName' is not installed."
            } else {
                $ver = Get-InstalledSingBoxVersion
                $verLabel = if ($ver) { "v$ver" } else { "unknown" }
                $chan = Get-ReleaseChannel
                $autoUpd = if ($updTask) { "Enabled (Sundays 04:00)" } else { "Disabled" }
                $color = if ($state -eq "Running") { "Green" } else { "Yellow" }
                Write-Host "  Task        : $ServiceName [$state] (Native Scheduled Task)" -ForegroundColor $color
                Write-Host "  Core        : $verLabel ($chan)"
                Write-Host "  Auto-Update : $autoUpd"
                Write-Host "  Config      : $TargetConfig"
                Write-Host "  Logs        : $LogFile"
            }
            Write-Host ""
        }

        "uninstall" {
            Write-Info "Stopping and removing '$ServiceName'..."
            Stop-RunnerCleanly
            Remove-LegacyNssmIfPresent

            Unregister-ScheduledTask -TaskName $ServiceName -Confirm:$false -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $UpdateTaskName -Confirm:$false -ErrorAction SilentlyContinue
            Remove-NetFirewallRule -DisplayName "sing-box Core" -ErrorAction SilentlyContinue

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
        $chan = if ($PreRelease) { "prerelease" } else { Get-ReleaseChannel }
        Invoke-Action -SelectedAction $Action -SelectedConfig $ConfigPath -SelectedChannel $chan
    } else {
        while ($true) {
            try {
                Clear-Host
                $statusLabel = Get-RunnerState
                $ver = Get-InstalledSingBoxVersion
                $chan = Get-ReleaseChannel
                $verSuffix = if ($ver) { " | Core: v$ver ($chan)" } else { " | Channel: $chan" }
                $updTask = Get-ScheduledTask -TaskName $UpdateTaskName -ErrorAction SilentlyContinue
                $autoLabel = if ($updTask) { "ON" } else { "OFF" }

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
                Write-Host "  [7] Show Status & Details"
                Write-Host "  [8] View Logs (Recent / Live Tail)"
                Write-Host "  [9] Toggle Weekly Auto-Update [Currently: $autoLabel]"
                Write-Host " [10] Uninstall & Clean Up"
                Write-Host "  [0] Exit"
                Write-Host "==========================================================" -ForegroundColor Cyan

                $choice = Read-Host "Select an option"
                switch ($choice) {
                    "1" {
                        $selectedChan = Resolve-ChannelInteractive
                        $cfg = Resolve-ConfigInteractive -ProvidedPath $ConfigPath
                        Invoke-Action -SelectedAction "install" -SelectedConfig $cfg -SelectedChannel $selectedChan
                    }
                    "2" { Invoke-Action -SelectedAction "update" -SelectedConfig "" }
                    "3" { Switch-ChannelAndUpdate }
                    "4" { Invoke-Action -SelectedAction "restart" -SelectedConfig "" }
                    "5" {
                        $state = Get-RunnerState
                        if ($state -eq "Not Installed") { Write-Warn "Task is not installed." }
                        elseif ($state -eq "Running") { Invoke-Action -SelectedAction "stop" -SelectedConfig "" }
                        else { Invoke-Action -SelectedAction "start" -SelectedConfig "" }
                    }
                    "6" { Invoke-Action -SelectedAction "edit" -SelectedConfig "" }
                    "7" { Invoke-Action -SelectedAction "status" -SelectedConfig "" }
                    "8" {
                        if (-not (Test-Path $LogFile)) {
                            Write-Warn "No log file found at $LogFile"
                        } else {
                            $mode = Read-Host "Press Enter for last 30 lines, or type 'live' to stream"
                            if ($mode -eq "live") { Invoke-Action -SelectedAction "logs" -SelectedConfig "" }
                            else { Get-Content $LogFile -Tail 30 }
                        }
                    }
                    "9" { Toggle-AutoUpdateTask }
                    "10" {
                        $confirm = Read-Host "Type YES to completely remove sing-box"
                        if ($confirm -eq "YES") { Invoke-Action -SelectedAction "uninstall" -SelectedConfig "" }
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
