<#
Primary Windows interface for installing and running isolated macOS VMs with
WSL 2, Ubuntu, QEMU, KVM, and OpenCore.
#>

param(
    [string]$Distro = "Ubuntu",
    [switch]$StatusOnly
)

#region WSL and VM orchestration
<#
WSL2, Ubuntu, artifact-status, and QEMU launch functions used by the GUI below.
Linux implementation details are kept under engine/ and synced into WSL automatically.
#>

$Script:MacOSVersions = @(
    @{n = "High Sierra (10.13)"; v = "high-sierra"; DiskSize = "256 GB"; RamGB = 10; CpuCores = 6; Note = "New installs need Apple's HTTP catalog workaround (applied automatically). Already-Ready systems just boot." },
    @{n = "Mojave (10.14)"; v = "mojave"; DiskSize = "256 GB"; RamGB = 10; CpuCores = 6 },
    @{n = "Catalina (10.15)"; v = "catalina"; DiskSize = "256 GB"; RamGB = 14; CpuCores = 8 },
    @{n = "Big Sur (11.7)"; v = "big-sur"; DiskSize = "256 GB"; RamGB = 14; CpuCores = 8 },
    @{n = "Monterey (12.6)"; v = "monterey"; DiskSize = "256 GB"; RamGB = 16; CpuCores = 8 },
    @{n = "Ventura (13)"; v = "ventura"; DiskSize = "512 GB"; RamGB = 16; CpuCores = 4 },
    @{n = "Sonoma (14)"; v = "sonoma"; DiskSize = "512 GB"; RamGB = 16; CpuCores = 4 },
    @{n = "Sequoia (15)"; v = "sequoia"; DiskSize = "512 GB"; RamGB = 16; CpuCores = 8 },
    @{n = "Tahoe (26)"; v = "tahoe"; DiskSize = "512 GB"; RamGB = 16; CpuCores = 8 }
)

# Empty qcow2 disks from failed attempts are ~200KB; a real macOS install is gigabytes.
$Script:MinInstalledBytes = 1GB

# Scales each version's RAM/CPU down from its validated default only when this
# specific host can't spare the validated amount - never scales up beyond what was
# validated through real install testing (see the version table in README.md). Disk
# size is left alone: qcow2 is sparse, so the nominal cap doesn't change how many real
# bytes an install writes - a smaller nominal size wouldn't help a host that's
# genuinely low on free space, since the OS itself would still fill whatever is there.
# Adds EffRamGB/EffCpuCores and a ScaleWarning string (null when nothing was reduced)
# to every entry in $Script:MacOSVersions, in place, once at startup.
function Set-HostAwareVersionSpecs {
    $hostRamGB = [int][Math]::Floor((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)
    $hostCores = (Get-CimInstance Win32_Processor | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum
    # Half of host RAM/cores to the VM side, capped at 32GB/nothing above validated,
    # floored at a sane minimum - matches the .wslconfig memory formula below exactly,
    # so "what WSL is allowed to use" and "what a version is allowed to use" agree.
    $usableRamGB = [Math]::Max(4, [Math]::Min(32, [int]($hostRamGB / 2)))
    $usableCores = [Math]::Max(2, [int]($hostCores / 2))

    foreach ($ver in $Script:MacOSVersions) {
        $warnings = @()

        if ($usableRamGB -ge $ver.RamGB) {
            $ver.EffRamGB = $ver.RamGB
        } else {
            $ver.EffRamGB = $usableRamGB
            $warnings += "Testing was done with the VM set to $($ver.RamGB) GB RAM, but that would use most of this machine's memory, so it's been cut to $($ver.EffRamGB) GB here - installs may be slower or less reliable."
        }

        if ($usableCores -ge $ver.CpuCores) {
            $ver.EffCpuCores = $ver.CpuCores
        } else {
            $ver.EffCpuCores = $usableCores
            $warnings += "Testing was done with $($ver.CpuCores) CPU cores, cut to $($ver.EffCpuCores) here for the same reason."
        }

        $ver.ScaleWarning = if ($warnings.Count -gt 0) { $warnings -join " " } else { $null }
    }
}
Set-HostAwareVersionSpecs

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Makes the next reboot automatically relaunch this script at login instead of relying on
# the user remembering to - Windows deletes this key itself once it fires, no cleanup needed.
function Register-RunOnceResume {
    param([string]$CallerScriptPath)
    $runOnceKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce"
    $cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$CallerScriptPath`""
    New-ItemProperty -Path $runOnceKey -Name "MacOSVMResume" -Value $cmd -PropertyType String -Force | Out-Null
}

function Set-WslConfigValue {
    param([string]$Content, [string]$Key, [string]$Value)
    if ($Content -match "(?m)^\s*$Key\s*=.*$") {
        return [regex]::Replace($Content, "(?m)^\s*$Key\s*=.*$", "$Key=$Value")
    } elseif ($Content -match "(?m)^\[wsl2\]\s*$") {
        return [regex]::Replace($Content, "(?m)^\[wsl2\]\s*$", "[wsl2]`n$Key=$Value", 1)
    } else {
        return $Content.TrimEnd() + "`n`n[wsl2]`n$Key=$Value`n"
    }
}

# Ensures WSL + the distro exist and .wslconfig has nested virtualization on. Relaunches
# itself elevated (via $CallerScriptPath) the first time WSL itself needs enabling, and
# registers a RunOnce entry so a Windows restart resumes automatically at next login -
# the user only ever has to reboot when told to and otherwise just keep rerunning/waiting.
# Returns $false only if a Windows restart is still needed, or Ubuntu's own first-run
# setup (interactive username/password) didn't finish within the wait window.
function Initialize-WslHost {
    param([string]$Distro, [string]$CallerScriptPath)

    $wslCoreOk = $false
    try { $null = & wsl --status 2>&1; $wslCoreOk = $LASTEXITCODE -eq 0 } catch {}
    if (-not $wslCoreOk) {
        if (-not (Test-Admin)) {
            Write-Host "WSL needs setup - relaunching elevated..." -ForegroundColor Yellow
            Start-Process powershell -Verb RunAs -ArgumentList @(
                "-NoExit", "-ExecutionPolicy", "Bypass", "-File", $CallerScriptPath
            )
            return $false
        }
        Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Windows-Subsystem-Linux -NoRestart | Out-Null
        Enable-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform -NoRestart | Out-Null
        Register-RunOnceResume -CallerScriptPath $CallerScriptPath
        Write-Host "Restart Windows when convenient - this will continue automatically at your next login." -ForegroundColor Yellow
        return $false
    }

    $installedDistros = (& wsl -l -q 2>&1) -replace "`0", ""
    if ($LASTEXITCODE -ne 0 -or -not ($installedDistros -split "`n" | Where-Object { $_.Trim() -eq $Distro })) {
        Start-Process wsl -ArgumentList "--install -d $Distro"
        Write-Host "Ubuntu is installing in the window that just opened - create your Unix username/password there." -ForegroundColor Yellow
        Write-Host "Waiting for that to finish..." -ForegroundColor Yellow
        # wsl -l -q lists the distro as soon as it's registered, before first-run user
        # setup actually completes - `wsl -d ... whoami` returning a real (non-root)
        # user is a much stronger signal that setup is genuinely done.
        $deadline = (Get-Date).AddMinutes(20)
        $ready = $false
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 5
            $who = (& wsl -d $Distro -- whoami 2>$null)
            if ($LASTEXITCODE -eq 0 -and $who) {
                $who = $who.Trim()
                if ($who -and $who -ne "root") { $ready = $true; break }
            }
        }
        if (-not $ready) {
            Write-Host "Still waiting on Ubuntu setup - rerun this once it's done." -ForegroundColor Yellow
            return $false
        }
        Write-Host "Ubuntu ready - continuing." -ForegroundColor Green
    }

    $hostRamGB = [int][Math]::Floor((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)
    # Half of host RAM, capped at 32GB, floored at 4GB - a 16GB host now gets an 8GB WSL
    # ceiling instead of the old formula's flat 16GB-minimum, which could hand WSL nearly
    # all of a low-RAM host's memory and starve Windows itself. Kept in sync with the
    # same formula in Set-HostAwareVersionSpecs above.
    $wslMemoryGB = [Math]::Max(4, [Math]::Min(32, [int]($hostRamGB / 2)))
    $wslConfigPath = Join-Path $env:USERPROFILE ".wslconfig"
    $original = if (Test-Path $wslConfigPath) { Get-Content -Path $wslConfigPath -Raw } else { "" }
    $updated = if ([string]::IsNullOrWhiteSpace($original)) { "[wsl2]`n" } else { $original }
    $updated = Set-WslConfigValue -Content $updated -Key "nestedVirtualization" -Value "true"
    $updated = Set-WslConfigValue -Content $updated -Key "memory" -Value "${wslMemoryGB}GB"
    # Per-vendor nested-KVM tuning for the Linux kernel running inside WSL2.
    # AMD line left byte-for-byte as originally validated (don't touch a working path) -
    # note kvm-amd.ept/emulate_invalid_guest_state/enable_shadow_vmcs/enable_apicv aren't
    # real kvm_amd params (confirmed via `modinfo kvm_amd` on this kernel: only nested/npt/
    # avic exist) so the kernel just ignores them as unknown - harmless, and this exact
    # line is what's been running through the whole debugging history, so it stays as-is.
    # Intel branch is new/additive - real kvm_intel param names (confirmed via `modinfo
    # kvm_intel`), mirroring the AMD line's intent. Untested on real Intel hardware.
    if ((Get-CimInstance Win32_Processor).Manufacturer -match "AMD") {
        $cmdline = "amd_iommu=on iommu=pt kvm.ignore_msrs=1 kvm-amd.nested=1 kvm-amd.ept=1 kvm-amd.emulate_invalid_guest_state=0 kvm-amd.enable_shadow_vmcs=1 kvm-amd.enable_apicv=1"
        $updated = Set-WslConfigValue -Content $updated -Key "kernelCommandLine" -Value $cmdline
    } else {
        $cmdline = "intel_iommu=on iommu=pt kvm.ignore_msrs=1 kvm-intel.nested=1 kvm-intel.ept=1 kvm-intel.emulate_invalid_guest_state=0 kvm-intel.enable_shadow_vmcs=1 kvm-intel.enable_apicv=1"
        $updated = Set-WslConfigValue -Content $updated -Key "kernelCommandLine" -Value $cmdline
    }
    if ($updated -ne $original) {
        [System.IO.File]::WriteAllText($wslConfigPath, $updated)
        & wsl --shutdown
    }
    return $true
}

function Get-WslUser {
    param([string]$Distro)
    return (& wsl -d $Distro -- whoami).Trim()
}

function Get-WslInstallDiskPath {
    param([string]$DistroName, [string]$WslUser, [string]$Version)
    $base = "\\wsl$\$DistroName\home\$WslUser\qemu-macos-kvm"
    $diskNew = Join-Path $base "${Version}-hd.qcow2"
    $diskLegacy = Join-Path $base "mac_${Version}.img"
    if (Test-Path $diskNew) { return $diskNew }
    if (Test-Path $diskLegacy) { return $diskLegacy }
    return $null
}

function Test-WslInstallDisk {
    param([string]$DistroName, [string]$Version)
    $wslUser = Get-WslUser -Distro $DistroName
    $path = Get-WslInstallDiskPath -DistroName $DistroName -WslUser $wslUser -Version $Version
    if (-not $path) { return $false }
    return ((Get-Item -LiteralPath $path).Length -ge $Script:MinInstalledBytes)
}

function Confirm-WslReadyMarker {
    param(
        [string]$DistroName,
        [string]$WslUser,
        [string]$Version
    )

    $base = "/home/$WslUser/qemu-macos-kvm"
    $scriptPath = "/home/$WslUser/macos-vm-scripts/apfs-check.sh"
    $check = @"
if [ ! -f '$base/${Version}.state' ] && [ -f '$base/${Version}-hd.qcow2' ]; then
  export WORKDIR='$base'
  source '$scriptPath'
  if check_install_complete '$base/${Version}-hd.qcow2' '$Version' >/dev/null 2>&1; then
    printf ready > '$base/${Version}.state'
  fi
fi
if [ -f '$base/${Version}.state' ] && [ "`$(cat '$base/${Version}.state' 2>/dev/null)" = 'ready' ]; then
  echo ready
fi
"@
    $result = ((& wsl -d $DistroName -- bash -lc $check 2>$null) -join "").Trim()
    return ($result -eq "ready")
}

function Get-WslInstallDiskLabel {
    param([string]$DistroName, [string]$WslUser, [string]$Version)
    $path = Get-WslInstallDiskPath -DistroName $DistroName -WslUser $WslUser -Version $Version
    if (-not $path) { return "" }
    if ((Get-Item -LiteralPath $path).Length -ge $Script:MinInstalledBytes) { return " [installed]" }
    return ""
}

# Three-state status used by the GUI: NotStarted / Installing / Ready.
# "Ready" is only ever true once the Linux-side apfs-fuse check has confirmed it and
# written {version}.state - this function never re-derives that itself.
function Get-WslVersionStatus {
    param([string]$DistroName, [string]$WslUser, [string]$Version)
    $base = "\\wsl$\$DistroName\home\$WslUser\qemu-macos-kvm"
    $statePath = Join-Path $base "${Version}.state"
    $hasReadyMarker = (Test-Path $statePath) -and
        ((Get-Content -LiteralPath $statePath -Raw).Trim() -eq "ready")
    # Never run apfs-check from the status poller (see Get-WslVersionDetails).
    # A stale .state file after a deleted disk must not report Ready.
    if ($hasReadyMarker -and (Test-WslInstallDisk -DistroName $DistroName -Version $Version)) {
        return "Ready"
    }
    if (Test-WslInstallDisk -DistroName $DistroName -Version $Version) {
        return "Installing"
    }
    return "Not started"
}

function Format-FileSize {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return ("{0:N1} GB" -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ("{0:N0} MB" -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ("{0:N0} KB" -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

# Detailed artifact state for the GUI. Installer, virtual disk, and installed/ready
# state are intentionally separate so users can see exactly what already exists.
function Get-WslVersionDetails {
    param(
        [string]$DistroName,
        [string]$WslUser,
        [hashtable]$VersionInfo
    )

    $version = $VersionInfo.v
    $base = "\\wsl$\$DistroName\home\$WslUser\qemu-macos-kvm"
    $installerPath = Join-Path $base "${version}-installer.img"
    $diskPath = Get-WslInstallDiskPath -DistroName $DistroName -WslUser $WslUser -Version $version
    $statePath = Join-Path $base "${version}.state"

    $installerExists = Test-Path -LiteralPath $installerPath
    $installerBytes = if ($installerExists) { (Get-Item -LiteralPath $installerPath).Length } else { 0 }
    $diskExists = -not [string]::IsNullOrEmpty($diskPath)
    $diskBytes = if ($diskExists) { (Get-Item -LiteralPath $diskPath).Length } else { 0 }
    $hasReadyMarker = (Test-Path -LiteralPath $statePath) -and
        ((Get-Content -LiteralPath $statePath -Raw).Trim() -eq "ready")
    # Do NOT call Confirm-WslReadyMarker here. It runs qemu-nbd/apfs-fuse via WSL and
    # was invoked on every 8s GUI refresh for mid-install disks — that cleared the
    # version list (BeginUpdate/Clear), hung WSL on sudo/nbd, and left qemu-nbd
    # holding the qcow2 write lock so Continue Install failed. Ready markers are
    # written by macos-vm.sh after QEMU exits (check_install_complete).
    # Ready requires both the marker and a real disk; orphan markers are ignored.
    $ready = $hasReadyMarker -and $diskExists -and ($diskBytes -ge $Script:MinInstalledBytes)

    $installerLabel = if ($installerExists -and $installerBytes -ge 300MB) {
        "Downloaded ($(Format-FileSize $installerBytes))"
    } elseif ($installerExists) {
        "Incomplete"
    } else {
        "Not downloaded"
    }

    $diskLabel = if ($diskExists) {
        "Created ($($VersionInfo.DiskSize))"
    } else {
        "Not created"
    }

    if ($ready) {
        $status = "Ready"
        $action = "Start macOS"
    } elseif ($diskExists -and $diskBytes -ge $Script:MinInstalledBytes) {
        $status = "Installing"
        $action = "Continue Install"
    } elseif ($diskExists) {
        $status = "Disk prepared"
        $action = "Install"
    } else {
        $status = "Not installed"
        $action = "Install"
    }

    return @{
        Installer       = $installerLabel
        InstallerExists = $installerExists
        Disk            = $diskLabel
        DiskExists      = $diskExists
        DiskBytes       = $diskBytes
        Status          = $status
        Action          = $action
        Ready           = $ready
    }
}

function Get-WslEnvironmentSummary {
    param([string]$Distro)

    $kvm = ((& wsl -d $Distro -- bash -lc "test -r /dev/kvm && echo ready || echo missing" 2>$null) -join "").Trim()
    $qemu = ((& wsl -d $Distro -- bash -lc "command -v qemu-system-x86_64 >/dev/null 2>&1 && command -v mcopy >/dev/null 2>&1 && echo ready || echo missing" 2>$null) -join "").Trim()

    # Fully ready = every `sudo` call in the whole pipeline is skippable (see
    # ensure_host_ready/opencore-common.sh) - safe to always launch with no console.
    # Not ready = a genuine first-time setup step remains, which needs one real prompt.
    return @{
        KvmReady  = ($kvm -eq "ready")
        QemuReady = ($qemu -eq "ready")
        Text      = if ($kvm -eq "ready" -and $qemu -eq "ready") {
            "WSL 2: Ready    Ubuntu: Ready    KVM/QEMU: Ready"
        } elseif ($kvm -eq "ready") {
            "WSL 2: Ready    Ubuntu: Ready    QEMU: Installs on first start"
        } else {
            "WSL 2: Ready    Ubuntu: Ready    KVM: Setup required"
        }
    }
}

function Sync-WslLauncher {
    param([string]$Distro, [string]$ScriptRoot)
    # Linux/QEMU implementation details live under engine/ so the project root has
    # one obvious user-facing launcher. They are copied into WSL home (no spaces).
    $wslUser = Get-WslUser -Distro $Distro
    $dest = "\\wsl$\$Distro\home\$wslUser\macos-vm-scripts"
    if (-not (Test-Path $dest)) {
        New-Item -ItemType Directory -Path $dest -Force | Out-Null
    }
    # The PowerShell launcher and Linux helpers now live together under engine/.
    # Keep the parent/engine fallback for older layouts during upgrades.
    $engineRoot = $ScriptRoot
    $nestedEngine = Join-Path $ScriptRoot "engine"
    if (Test-Path $nestedEngine) { $engineRoot = $nestedEngine }
    foreach ($file in @("macos-vm.sh", "opencore-common.sh", "opencore-configure.py", "apfs-check.sh", "patch-oc-boot.py", "gpt-partitions.py", "screenshot.py")) {
        $src = Join-Path $engineRoot $file
        if (Test-Path -LiteralPath $src) {
            $to = Join-Path $dest $file
            if ($file -like "*.sh") {
                # WSL rejects CRLF shebangs (`/bin/bash^M`). Always ship LF.
                $text = [System.IO.File]::ReadAllText($src) -replace "`r`n", "`n" -replace "`r", "`n"
                $utf8 = New-Object System.Text.UTF8Encoding $false
                [System.IO.File]::WriteAllText($to, $text, $utf8)
            } else {
                Copy-Item -Path $src -Destination $to -Force
            }
        }
    }

    # Ship pre-formatted blank disks into WSL so fresh Install skips Disk Utility.
    $kvmDir = "\\wsl$\$Distro\home\$wslUser\qemu-macos-kvm"
    if (-not (Test-Path $kvmDir)) {
        New-Item -ItemType Directory -Path $kvmDir -Force | Out-Null
    }
    $templateSrc = Join-Path $engineRoot "templates"
    if (Test-Path -LiteralPath $templateSrc) {
        foreach ($tpl in @(
            "256gb_disk_template.qcow2",
            "512gb_disk_template.qcow2"
        )) {
            $from = Join-Path $templateSrc $tpl
            $to = Join-Path $kvmDir $tpl
            # Only ship erase-only blanks (~1-2MB). Placeholders (~200KB) and fat
            # post-install captures (GBs; qcow2 does not shrink on Erase) are skipped.
            if ((Test-Path -LiteralPath $from)) {
                $len = (Get-Item -LiteralPath $from).Length
                if ($len -ge 500KB -and $len -le 32MB) {
                    $toLen = if (Test-Path -LiteralPath $to) { (Get-Item -LiteralPath $to).Length } else { 0 }
                    $toBad = (-not (Test-Path -LiteralPath $to)) -or ($toLen -lt 500KB) -or ($toLen -gt 32MB) -or ($toLen -ne $len)
                    if ($toBad) {
                        Copy-Item -LiteralPath $from -Destination $to -Force
                    }
                }
            }
        }
        # One-time rename of older template filenames shipped previously.
        $legacy256 = @(
            (Join-Path $kvmDir "shared-256g-apfs-blank-template.qcow2"),
            (Join-Path $kvmDir "high-sierra-blank-template.qcow2")
        )
        $dest256 = Join-Path $kvmDir "256gb_disk_template.qcow2"
        if (-not (Test-Path -LiteralPath $dest256)) {
            foreach ($legacy in $legacy256) {
                if (Test-Path -LiteralPath $legacy) {
                    Move-Item -LiteralPath $legacy -Destination $dest256 -Force
                    break
                }
            }
        }
        $legacy512 = Join-Path $kvmDir "shared-512g-apfs-blank-template.qcow2"
        $dest512 = Join-Path $kvmDir "512gb_disk_template.qcow2"
        if (-not (Test-Path -LiteralPath $dest512) -and (Test-Path -LiteralPath $legacy512)) {
            Move-Item -LiteralPath $legacy512 -Destination $dest512 -Force
        }
        if (Test-Path -LiteralPath $dest256) {
            Remove-Item -LiteralPath (Join-Path $kvmDir "high-sierra-blank-template.qcow2") -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath (Join-Path $kvmDir "shared-256g-apfs-blank-template.qcow2") -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $dest512) {
            Remove-Item -LiteralPath (Join-Path $kvmDir "shared-512g-apfs-blank-template.qcow2") -Force -ErrorAction SilentlyContinue
        }
        # Quarantine fat "blanks" left from save-template after an install (qcow2 never shrinks).
        foreach ($tpl in @("256gb_disk_template.qcow2", "512gb_disk_template.qcow2")) {
            $path = Join-Path $kvmDir $tpl
            if ((Test-Path -LiteralPath $path) -and ((Get-Item -LiteralPath $path).Length -gt 32MB)) {
                Move-Item -LiteralPath $path -Destination ($path + ".REJECTED-not-empty") -Force
            }
        }
    }
    # Stale markers from older installs cause instruction popups even when templates exist.
    Get-ChildItem -LiteralPath $kvmDir -Filter "*.needs-disk-format" -ErrorAction SilentlyContinue |
        Remove-Item -Force -ErrorAction SilentlyContinue

    # Keeps the WSL console open after macos-vm.sh exits (install reboots close QEMU).
    $pauseWrapper = @'
#!/bin/bash
set +e
"$@"
ec=$?
echo
echo "---"
echo "Exit code: $ec"
echo "Logs: ~/qemu-macos-kvm/*.log"
echo
read -r -p "Press Enter to close this window..."
exit "$ec"
'@
    $wrapperPath = Join-Path $dest "run-with-pause.sh"
    # LF line endings - CRLF breaks the shebang under bash.
    [System.IO.File]::WriteAllText($wrapperPath, ($pauseWrapper -replace "`r`n", "`n"))
    & wsl -d $Distro -- chmod +x ~/macos-vm-scripts/macos-vm.sh ~/macos-vm-scripts/apfs-check.sh ~/macos-vm-scripts/run-with-pause.sh 2>$null
    return "/home/$wslUser/macos-vm-scripts/macos-vm.sh"
}

function Invoke-WslMacVm {
    param([string]$Distro, [string[]]$BashArgs)

    if (-not $Distro) {
        Write-Error "Invoke-WslMacVm: Distro parameter is null or empty"
        return
    }
    if (-not $BashArgs -or $BashArgs.Count -eq 0) {
        Write-Error "Invoke-WslMacVm: BashArgs is null or empty"
        return
    }

    $wslArgs = @("-d", $Distro, "--", "bash") + $BashArgs
    & wsl.exe @wslArgs
}

function Start-WslMacVmWindow {
    param([string]$Distro, [string[]]$BashArgs)

    if (-not $Distro) {
        Write-Error "Start-WslMacVmWindow: Distro parameter is null or empty"
        return
    }
    if (-not $BashArgs -or $BashArgs.Count -eq 0) {
        Write-Error "Start-WslMacVmWindow: BashArgs is null or empty"
        return
    }

    $innerArgs = @()
    foreach ($arg in $BashArgs) {
        if ($null -eq $arg -or $arg -eq "") { continue }
        $innerArgs += $arg.ToString()
    }
    if ($innerArgs.Count -eq 0) {
        Write-Error "Start-WslMacVmWindow: No BashArgs after filtering empty values"
        return
    }

    # Derive pause-wrapper path from macos-vm.sh path (.../macos-vm-scripts/macos-vm.sh).
    $linuxScript = $innerArgs[0]
    $scriptsDir = ($linuxScript -replace '/[^/]+$', '')
    $wrapper = "$scriptsDir/run-with-pause.sh"

    # Plain argv list - no bash -lc - so Start-Process cannot drop the command.
    $cmdArgs = @("-d", $Distro, "--", "bash", $wrapper) + $innerArgs
    Start-Process -FilePath "wsl.exe" -ArgumentList $cmdArgs -WindowStyle Normal
}

# True no-window launch. `Start-Process -WindowStyle Hidden` is NOT reliable for this on
# Windows 11: when Windows Terminal is the default terminal handler, it opens its own
# window for a console-subsystem child regardless of the requested show state (observed
# directly - a "hidden" wsl.exe still opened a visible Windows Terminal window). Driving
# System.Diagnostics.Process directly with CreateNoWindow + all three streams redirected
# is the reliable way to suppress it.
#
# Only call this once the caller has confirmed the environment is fully provisioned
# (qemu/mtools/kvm group all present) - see Get-WslEnvironmentSummary. On a genuinely
# fresh machine, ensure_host_ready still needs one real interactive sudo prompt for
# first-time package installs, which requires a real console (Start-WslMacVmWindow).
function Start-WslMacVmHidden {
    param([string]$Distro, [string[]]$BashArgs, [string]$LogPath)

    if (-not $Distro) {
        Write-Error "Start-WslMacVmHidden: Distro parameter is null or empty"
        return
    }
    if (-not $BashArgs -or $BashArgs.Count -eq 0) {
        Write-Error "Start-WslMacVmHidden: BashArgs is null or empty"
        return
    }

    $innerArgs = @()
    foreach ($arg in $BashArgs) {
        if ($null -eq $arg -or $arg -eq "") { continue }
        $innerArgs += $arg.ToString()
    }
    if ($innerArgs.Count -eq 0) {
        Write-Error "Start-WslMacVmHidden: No BashArgs after filtering empty values"
        return
    }

    $cmdArgs = @("-d", $Distro, "--", "bash") + $innerArgs
    $quoted = ($cmdArgs | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
    }) -join ' '

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "wsl.exe"
    $psi.Arguments = $quoted
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true

    $proc = [System.Diagnostics.Process]::Start($psi)
    $proc.StandardInput.Close()

    $writer = [System.IO.StreamWriter]::new($LogPath, $false)
    $writer.AutoFlush = $true
    Register-ObjectEvent -InputObject $proc -EventName OutputDataReceived -Action {
        if ($null -ne $Event.SourceEventArgs.Data) { $Event.MessageData.WriteLine($Event.SourceEventArgs.Data) }
    } -MessageData $writer | Out-Null
    Register-ObjectEvent -InputObject $proc -EventName ErrorDataReceived -Action {
        if ($null -ne $Event.SourceEventArgs.Data) { $Event.MessageData.WriteLine($Event.SourceEventArgs.Data) }
    } -MessageData $writer | Out-Null
    $proc.BeginOutputReadLine()
    $proc.BeginErrorReadLine()
}

#endregion

if ($StatusOnly) {
    if (-not (Initialize-WslHost -Distro $Distro -CallerScriptPath $PSCommandPath)) { exit 1 }
    Sync-WslLauncher -Distro $Distro -ScriptRoot $PSScriptRoot | Out-Null
    $environment = Get-WslEnvironmentSummary -Distro $Distro
    Write-Output $environment.Text
    $wslUser = Get-WslUser -Distro $Distro
    foreach ($version in $Script:MacOSVersions) {
        $details = Get-WslVersionDetails -DistroName $Distro -WslUser $wslUser -VersionInfo $version
        Write-Output ("{0}: installer={1}; disk={2}; memory={3} GB; cpus={4}; status={5}" -f
            $version.n, $details.Installer, $details.Disk, $version.RamGB, $version.CpuCores, $details.Status)
    }
    exit 0
}


Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# Install-macOS.cmd launches this script detached (no waiting console window), so this
# is the only safety net for a fatal error before/while the form is built - without it,
# a startup failure here would be completely silent (-WindowStyle Hidden, no console).
try {


[System.Windows.Forms.Application]::EnableVisualStyles()

$fontRegular = New-Object System.Drawing.Font("Segoe UI", 9)
$fontSmall = New-Object System.Drawing.Font("Segoe UI", 8.5)
$fontTitle = New-Object System.Drawing.Font("Segoe UI Semibold", 18)
$fontSection = New-Object System.Drawing.Font("Segoe UI Semibold", 10)
$fontButton = New-Object System.Drawing.Font("Segoe UI Semibold", 9)
$colorAccent = [System.Drawing.Color]::FromArgb(0, 102, 204)
$colorPanel = [System.Drawing.Color]::FromArgb(245, 247, 250)
$colorBorder = [System.Drawing.Color]::FromArgb(218, 223, 230)

$form = New-Object System.Windows.Forms.Form
$form.Text = "Install macOS"
$form.ClientSize = New-Object System.Drawing.Size(940, 610)
$form.StartPosition = "CenterScreen"
$form.FormBorderStyle = "FixedDialog"
$form.MaximizeBox = $false
$form.BackColor = [System.Drawing.Color]::White
$form.Font = $fontRegular

$titleLabel = New-Object System.Windows.Forms.Label
$titleLabel.Location = New-Object System.Drawing.Point(18, 14)
$titleLabel.Size = New-Object System.Drawing.Size(900, 34)
$titleLabel.Font = $fontTitle
$titleLabel.Text = "Run macOS on Windows"
$form.Controls.Add($titleLabel)

$introLabel = New-Object System.Windows.Forms.Label
$introLabel.Location = New-Object System.Drawing.Point(20, 51)
$introLabel.Size = New-Object System.Drawing.Size(895, 92)
$introLabel.Font = $fontRegular
$introLabel.ForeColor = [System.Drawing.Color]::FromArgb(70, 70, 70)
$introLabel.Text = "Downloads, builds, and boots a working macOS install in a couple of clicks.`r`n  -  Downloads and builds Apple's install media for you`r`n  -  Creates a correctly pre-formatted macOS disk automatically`r`n  -  Applies per-version hardware and OpenCore settings already known to boot each release`r`n  -  Runs under WSL2 + KVM for hardware-accelerated virtualization, not slow software emulation"
$form.Controls.Add($introLabel)

$environmentPanel = New-Object System.Windows.Forms.Panel
$environmentPanel.Location = New-Object System.Drawing.Point(20, 152)
$environmentPanel.Size = New-Object System.Drawing.Size(900, 38)
$environmentPanel.BackColor = $colorPanel
$environmentPanel.BorderStyle = "FixedSingle"
$form.Controls.Add($environmentPanel)

$environmentLabel = New-Object System.Windows.Forms.Label
$environmentLabel.Location = New-Object System.Drawing.Point(12, 9)
$environmentLabel.Size = New-Object System.Drawing.Size(870, 20)
$environmentLabel.Font = $fontSmall
$environmentLabel.ForeColor = [System.Drawing.Color]::DimGray
$environmentLabel.Text = "Checking WSL 2, Ubuntu, and QEMU/KVM..."
$environmentPanel.Controls.Add($environmentLabel)

$versionsLabel = New-Object System.Windows.Forms.Label
$versionsLabel.Location = New-Object System.Drawing.Point(20, 204)
$versionsLabel.Size = New-Object System.Drawing.Size(400, 22)
$versionsLabel.Font = $fontSection
$versionsLabel.Text = "Choose a macOS version"
$form.Controls.Add($versionsLabel)

$list = New-Object System.Windows.Forms.ListView
$list.View = "Details"
$list.FullRowSelect = $true
$list.MultiSelect = $false
$list.HideSelection = $false
$list.Location = New-Object System.Drawing.Point(20, 229)
$list.Size = New-Object System.Drawing.Size(900, 210)
$list.BorderStyle = "FixedSingle"
$list.Font = $fontRegular
$list.Columns.Add("macOS version", 200) | Out-Null
$list.Columns.Add("Installer", 165) | Out-Null
$list.Columns.Add("Virtual disk", 145) | Out-Null
$list.Columns.Add("Memory", 75) | Out-Null
$list.Columns.Add("CPUs", 55) | Out-Null
$list.Columns.Add("Status", 230) | Out-Null
$form.Controls.Add($list)

$detailsPanel = New-Object System.Windows.Forms.Panel
$detailsPanel.Location = New-Object System.Drawing.Point(20, 449)
$detailsPanel.Size = New-Object System.Drawing.Size(900, 76)
$detailsPanel.BackColor = $colorPanel
$detailsPanel.BorderStyle = "FixedSingle"
$form.Controls.Add($detailsPanel)

$detailsLabel = New-Object System.Windows.Forms.Label
$detailsLabel.Location = New-Object System.Drawing.Point(12, 9)
$detailsLabel.Size = New-Object System.Drawing.Size(872, 58)
$detailsLabel.Font = $fontSmall
$detailsLabel.ForeColor = [System.Drawing.Color]::DimGray
$detailsLabel.Text = "Select a version to see what Start will do."
$detailsPanel.Controls.Add($detailsLabel)

$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Text = "Select a version"
$btnStart.Location = New-Object System.Drawing.Point(20, 539)
$btnStart.Size = New-Object System.Drawing.Size(200, 38)
$btnStart.Font = $fontButton
$btnStart.BackColor = $colorAccent
$btnStart.ForeColor = [System.Drawing.Color]::White
$btnStart.FlatStyle = "Flat"
$btnStart.FlatAppearance.BorderSize = 0
$btnStart.Enabled = $false
$form.Controls.Add($btnStart)

$btnDelete = New-Object System.Windows.Forms.Button
$btnDelete.Text = "Delete VM"
$btnDelete.Location = New-Object System.Drawing.Point(240, 539)
$btnDelete.Size = New-Object System.Drawing.Size(140, 38)
$btnDelete.Enabled = $false
$btnDelete.Visible = $false
$form.Controls.Add($btnDelete)

$statusLabel = New-Object System.Windows.Forms.Label
$statusLabel.Location = New-Object System.Drawing.Point(20, 585)
$statusLabel.Size = New-Object System.Drawing.Size(900, 18)
$statusLabel.Font = $fontSmall
$statusLabel.Text = "Starting..."
$statusLabel.ForeColor = [System.Drawing.Color]::DimGray
$form.Controls.Add($statusLabel)

function Test-BlankTemplateExists {
    param([string]$DistroName, [string]$WslUser, [string]$Version)
    $base = "\\wsl$\$DistroName\home\$WslUser\qemu-macos-kvm"
    $name = switch ($Version) {
        { $_ -in @("high-sierra", "mojave", "catalina", "big-sur", "monterey") } { "256gb_disk_template.qcow2" }
        default { "512gb_disk_template.qcow2" }
    }
    $path = Join-Path $base $name
    # Ready = erase-only blank (~1-2MB), not a qemu-img stub or post-install fat image.
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    $len = (Get-Item -LiteralPath $path).Length
    return ($len -ge 500KB -and $len -le 32MB)
}

function Get-SelectedItemData {
    if ($list.SelectedItems.Count -eq 0) { return $null }
    return $list.SelectedItems[0].Tag
}

function Update-SelectionDetails {
    $selected = Get-SelectedItemData
    $hasSelection = $null -ne $selected
    $btnStart.Enabled = $hasSelection

    if (-not $hasSelection) {
        $btnStart.Text = "Select a version"
        $btnDelete.Enabled = $false
        $btnDelete.Visible = $false
        $detailsLabel.ForeColor = [System.Drawing.Color]::DimGray
        $detailsLabel.Text = "Select a version. Ready boots macOS; otherwise Install clones a pre-formatted disk when available and starts the installer."
        return
    }

    $versionInfo = $selected.VersionInfo
    $details = $selected.Details
    $btnStart.Text = $details.Action
    # Only for an existing VM disk (Ready or mid-install) - not installer-only / never installed.
    $canDelete = $details.Ready -or ($details.DiskExists -and $details.Status -eq "Installing")
    $btnDelete.Visible = $canDelete
    $btnDelete.Enabled = $canDelete

    if ($details.Ready) {
        $detailsLabel.ForeColor = [System.Drawing.Color]::DarkGreen
        $detailsLabel.Text = "$($versionInfo.n) is installed and Ready. Start boots the installed disk automatically (no OpenCore menu)."
    } elseif ($details.DiskExists -and $details.Status -eq "Installing") {
        $detailsLabel.ForeColor = [System.Drawing.Color]::FromArgb(145, 82, 0)
        $detailsLabel.Text = "Installation in progress. Continue Install resumes recovery; choose Reinstall macOS and the macOS volume when prompted."
    } elseif ($versionInfo.Note) {
        $detailsLabel.ForeColor = [System.Drawing.Color]::FromArgb(145, 82, 0)
        $detailsLabel.Text = "$($versionInfo.n): $($versionInfo.Note)"
    } else {
        $detailsLabel.ForeColor = [System.Drawing.Color]::DimGray
        $wslUser = Get-WslUser -Distro $Distro
        if (Test-BlankTemplateExists -DistroName $Distro -WslUser $wslUser -Version $versionInfo.v) {
            $detailsLabel.Text = "Install downloads recovery if needed, clones a pre-formatted $($versionInfo.DiskSize) APFS disk (volume macOS), and boots recovery. Choose Reinstall macOS, agree to the license, and confirm the macOS volume - no Disk Utility."
        } else {
            $detailsLabel.Text = "Install downloads recovery if needed, creates a $($versionInfo.DiskSize) disk, then boots recovery. First install on this size tier still needs a one-time Disk Utility erase to create the shared blank template."
        }
    }

    if ($versionInfo.ScaleWarning) {
        $detailsLabel.Text += "  $($versionInfo.ScaleWarning)"
        $detailsLabel.ForeColor = [System.Drawing.Color]::FromArgb(178, 34, 34)
    }
}

function Update-VersionList {
    param([switch]$Quiet)
    if ($Script:VersionListBusy) { return }
    $Script:VersionListBusy = $true
    try {
        if (-not $Quiet) {
            $statusLabel.Text = "Checking installers, virtual disks, and installed systems..."
            [System.Windows.Forms.Application]::DoEvents()
        }

        $previousVersion = $null
        $selected = Get-SelectedItemData
        if ($selected) { $previousVersion = $selected.VersionInfo.v }

        $wslUser = Get-WslUser -Distro $Distro
        # Gather all rows first, then swap into the ListView — never Clear() before we
        # have replacements, or a slow/hung WSL call leaves the GUI empty.
        $rows = New-Object System.Collections.Generic.List[object]
        $firstReadyIndex = -1
        $index = 0
        foreach ($ver in $Script:MacOSVersions) {
            try {
                $details = Get-WslVersionDetails -DistroName $Distro -WslUser $wslUser -VersionInfo $ver
            } catch {
                $details = @{
                    Installer       = "?"
                    InstallerExists = $false
                    Disk            = "?"
                    DiskExists      = $false
                    DiskBytes       = [long]0
                    Status          = "Not installed"
                    Action          = "Install"
                    Ready           = $false
                }
            }
            $rows.Add([pscustomobject]@{ Ver = $ver; Details = $details; Index = $index }) | Out-Null
            if ($details.Status -eq "Ready" -and $firstReadyIndex -lt 0) { $firstReadyIndex = $index }
            $index++
        }

        if ($rows.Count -eq 0) {
            if (-not $Quiet) { $statusLabel.Text = "No macOS versions configured." }
            return
        }

        $list.BeginUpdate()
        $list.Items.Clear()
        foreach ($row in $rows) {
            $ver = $row.Ver
            $details = $row.Details
            $item = New-Object System.Windows.Forms.ListViewItem([string]$ver.n)
            $item.SubItems.Add([string]$details.Installer) | Out-Null
            $item.SubItems.Add([string]$details.Disk) | Out-Null
            $item.SubItems.Add("$($ver.EffRamGB) GB") | Out-Null
            $item.SubItems.Add("$($ver.EffCpuCores)") | Out-Null
            $item.SubItems.Add([string]$details.Status) | Out-Null
            $item.Tag = @{ VersionInfo = $ver; Details = $details }

            switch ($details.Status) {
                "Ready" { $item.ForeColor = [System.Drawing.Color]::DarkGreen }
                "Installing" { $item.ForeColor = [System.Drawing.Color]::DarkOrange }
                "Disk prepared" { $item.ForeColor = [System.Drawing.Color]::FromArgb(145, 82, 0) }
                default { $item.ForeColor = [System.Drawing.Color]::DimGray }
            }
            $list.Items.Add($item) | Out-Null
            if ($previousVersion -and $ver.v -eq $previousVersion) { $item.Selected = $true }
        }
        if ($list.SelectedItems.Count -eq 0 -and $firstReadyIndex -ge 0) {
            $list.Items[$firstReadyIndex].Selected = $true
            $list.EnsureVisible($firstReadyIndex)
        } elseif ($list.SelectedItems.Count -eq 0 -and $list.Items.Count -gt 0) {
            $list.Items[0].Selected = $true
        }
        $list.EndUpdate()
        if (-not $Quiet) {
            $statusLabel.Text = "Select a version. The primary button always performs the next required step."
        }
        Update-SelectionDetails
    } finally {
        $Script:VersionListBusy = $false
    }
}

function Get-RunningMacVmInfo {
    param([string]$Distro)
    # Returns the version slug of a running macOS QEMU, or $null if none.
    $out = (& wsl -d $Distro -- bash -lc "pgrep -af 'qemu-system-x86_64.*qemu-macos-kvm/.*-hd\.qcow2' 2>/dev/null | head -1" 2>$null)
    if (-not $out) { return $null }
    $line = ($out | Out-String).Trim()
    if (-not $line) { return $null }
    if ($line -match 'qemu-macos-kvm/([a-z0-9-]+)-hd\.qcow2') {
        return $Matches[1]
    }
    return "unknown"
}

function Start-SelectedVersion {
    param([string]$Action)
    $selected = Get-SelectedItemData
    if (-not $selected) { return }

    $version = $selected.VersionInfo.v
    # Only pass a non-empty override when this host's RAM/CPU actually differ from the
    # validated default (see Set-HostAwareVersionSpecs) - on a well-resourced machine
    # this stays "", "" and macos-vm.sh's own tier table is authoritative, unchanged.
    $ramArg = if ($selected.VersionInfo.EffRamGB -ne $selected.VersionInfo.RamGB) { "$($selected.VersionInfo.EffRamGB)" } else { "" }
    $cpuArg = if ($selected.VersionInfo.EffCpuCores -ne $selected.VersionInfo.CpuCores) { "$($selected.VersionInfo.EffCpuCores)" } else { "" }
    $running = Get-RunningMacVmInfo -Distro $Distro
    if ($running) {
        $runningName = ($Script:MacOSVersions | Where-Object { $_.v -eq $running } | Select-Object -First 1).n
        if (-not $runningName) { $runningName = $running }
        if ($running -eq $version) {
            [System.Windows.Forms.MessageBox]::Show(
                "$runningName is already running.`r`n`r`nClose that QEMU window before launching it again.",
                "VM already running", "OK", "Information") | Out-Null
        } else {
            [System.Windows.Forms.MessageBox]::Show(
                "$runningName is already running.`r`n`r`nOnly one macOS VM can run at a time (shared network port and WSL display). Close that QEMU window first, then start $($selected.VersionInfo.n).",
                "VM already running", "OK", "Information") | Out-Null
        }
        $statusLabel.Text = "Blocked: $runningName is already running."
        return
    }

    $linuxScript = Sync-WslLauncher -Distro $Distro -ScriptRoot $PSScriptRoot

    # Fully-provisioned environment => nothing in the whole pipeline ever calls sudo
    # (see ensure_host_ready/opencore-common.sh), so every action is safe to run with
    # no console, not just a Ready boot. Only a genuinely fresh machine (first-ever
    # package install / kvm group grant) still needs one real interactive prompt.
    $environment = Get-WslEnvironmentSummary -Distro $Distro
    if ($environment.KvmReady -and $environment.QemuReady) {
        $statusLabel.Text = "Starting $($selected.Details.Action) for $($selected.VersionInfo.n)..."
        $wslUser = Get-WslUser -Distro $Distro
        $logPath = "\\wsl$\$Distro\home\$wslUser\qemu-macos-kvm\${version}.ps-launch.log"
        # Install / Continue Install need a visible QEMU window (recovery UI + Reinstall).
        # Ready boots can stay fully hidden aside from the guest display.
        if ($selected.Details.Ready) {
            Start-WslMacVmHidden -Distro $Distro -BashArgs @($linuxScript, $Action, $version, "", $ramArg, $cpuArg) -LogPath $logPath
        } else {
            Start-WslMacVmWindow -Distro $Distro -BashArgs @($linuxScript, $Action, $version, "", $ramArg, $cpuArg)
        }
    } else {
        $statusLabel.Text = "One-time setup needed for $($selected.VersionInfo.n) - follow the console window."
        Start-WslMacVmWindow -Distro $Distro -BashArgs @($linuxScript, $Action, $version, "", $ramArg, $cpuArg)
    }
    # Disk/installer state changes as soon as create/copy begins - refresh shortly after.
    Start-Sleep -Milliseconds 1500
    Update-VersionList
}

$form.Add_Shown({
    $form.Activate()
    $statusLabel.Text = "Verifying WSL 2 and Ubuntu..."
    [System.Windows.Forms.Application]::DoEvents()

    if (-not (Initialize-WslHost -Distro $Distro -CallerScriptPath $PSCommandPath)) {
        [System.Windows.Forms.MessageBox]::Show(
            "WSL or Ubuntu needs a one-time setup step. Complete the setup window, then open Install macOS again.",
            "Setup required", "OK", "Information") | Out-Null
        $form.Close()
        return
    }

    # One quiet WSL restart at first GUI open this Windows session clears the WSLg
    # blank-window glitch without a permanent Repair Display button. Skip if any QEMU
    # is already running so we don't kill VMs the user left open.
    $bootId = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString("yyyyMMddHHmmss")
    $refreshMarker = Join-Path $env:TEMP "macos-vm-wsl-refreshed-$bootId"
    $qemuRunning = ((& wsl -d $Distro -- bash -lc "pgrep -c qemu-system-x86_64 2>/dev/null || echo 0" 2>$null) -join "").Trim()
    if (-not (Test-Path -LiteralPath $refreshMarker) -and ($qemuRunning -eq "0" -or $qemuRunning -eq "")) {
        $statusLabel.Text = "Refreshing WSL display state..."
        [System.Windows.Forms.Application]::DoEvents()
        & wsl --shutdown
        Start-Sleep -Seconds 2
        Set-Content -LiteralPath $refreshMarker -Value "ok" -Encoding ascii
    }

    $statusLabel.Text = "Preparing the VM engine..."
    [System.Windows.Forms.Application]::DoEvents()
    Sync-WslLauncher -Distro $Distro -ScriptRoot $PSScriptRoot | Out-Null

    $environment = Get-WslEnvironmentSummary -Distro $Distro
    $environmentLabel.Text = $environment.Text
    $environmentLabel.ForeColor = if ($environment.KvmReady) {
        [System.Drawing.Color]::DarkGreen
    } else {
        [System.Drawing.Color]::DarkOrange
    }

    Update-VersionList
    $refreshTimer.Start()
})

# Quiet auto-refresh so Installer/Disk/Status stay current after installers download,
# disks are cloned, installs finish, or VMs exit - no manual Refresh button.
$refreshTimer = New-Object System.Windows.Forms.Timer
$refreshTimer.Interval = 8000
$refreshTimer.Add_Tick({
    if (-not $form.Visible) { return }
    Update-VersionList -Quiet
})
$form.Add_FormClosing({ $refreshTimer.Stop() })

$list.Add_SelectedIndexChanged({ Update-SelectionDetails })
$list.Add_DoubleClick({ if ($btnStart.Enabled) { Start-SelectedVersion -Action "run" } })
$btnStart.Add_Click({ Start-SelectedVersion -Action "run" })

$btnDelete.Add_Click({
    $selected = Get-SelectedItemData
    if (-not $selected) { return }
    $version = $selected.VersionInfo.v
    $confirm = [System.Windows.Forms.MessageBox]::Show(
        "Delete VM permanently removes the $($selected.VersionInfo.n) virtual disk, OpenCore, and install progress.`r`n`r`nThe downloaded installer and shared blank templates are kept so a later Install is faster. Continue?",
        "Delete VM", "YesNo", "Warning")
    if ($confirm -ne "Yes") { return }
    $linuxScript = Sync-WslLauncher -Distro $Distro -ScriptRoot $PSScriptRoot
    $statusLabel.Text = "Deleting $($selected.VersionInfo.n)..."
    [System.Windows.Forms.Application]::DoEvents()
    Invoke-WslMacVm -Distro $Distro -BashArgs @($linuxScript, "delete", $version) 2>&1 | Out-Null
    Update-VersionList
    $statusLabel.Text = "Deleted $($selected.VersionInfo.n)."
})

[void]$form.ShowDialog()
} catch {
    [System.Windows.Forms.MessageBox]::Show(
        "Install macOS failed to start:`r`n`r`n$($_.Exception.Message)",
        "Startup error", "OK", "Error") | Out-Null
    exit 1
}
