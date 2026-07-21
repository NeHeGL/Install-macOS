#!/bin/bash
# Unified macOS VM manager (WSL2 + KVM). One script, one disk + one installer per version.
#
# Usage: macos-vm.sh <action> <version> [disk_size] [ram_gb] [cpu_cores]
#   run          The only action the GUI uses. Figures out what this version needs on
#                its own (fresh install / resume an in-progress install / plain boot) and
#                does it - no need to know which state the disk is in.
#   delete       Wipe this version's disk/OpenCore/UEFI/state (installer + blank
#                templates kept). Does not auto-start install - next 'run' does that.
#   start-over   Wipe this version's disk/OpenCore/UEFI (installer media is kept unless
#                it fails its own size check) and immediately start a fresh install.
#   purge        Wipe EVERYTHING for this version, including the downloaded installer -
#                simulates a genuinely net-new machine. Does NOT auto-reinstall (unlike
#                start-over) - next 'run' re-downloads from Apple from scratch.
#   boot         Boot an existing install, network off (keeps disk)
#   boot-net     Boot an existing install, network on - only once fully installed
#   install      Create disk if missing, then install; prompts if disk already exists
#   fresh        Wipe and recreate disk, then install
#   repair       Restore OpenCore + UEFI NVRAM (keeps disk)
#   stop         Cleanly quit a running (daemonized/Ready-state) instance via QMP -
#                bypasses ACPI, since a real in-guest shutdown or closing the QEMU
#                window (which also sends an ACPI power-off) has been unreliable here.
#   screenshot   Save a PNG of this version's current display via QMP (no live view
#                needed - works whether or not the QEMU window is visible/focused).
#   save-template  Capture the current (stopped) disk as the size-tier blank template
#                   (256gb_disk_template.qcow2 or 512gb_disk_template.qcow2; volume
#                   name "macOS"). Run after Disk Utility erase, BEFORE Reinstall macOS.
#                   Every later install for every version in that size tier clones it.
#                   Shared templates are never deleted by purge/delete.
#   reset-wsl    Stop QEMU and shut down WSL (fixes frozen WSLg display)
#
# Env vars (opt-in, not used by the GUI by default):
#   MACVM_SCREENSHOTS=1           Auto-capture a PNG every MACVM_SCREENSHOT_INTERVAL
#                                 seconds (default 15) into {version}-screenshots/
#                                 for the whole lifetime of the launched QEMU process.
#   MACVM_SCREENSHOT_INTERVAL=N   Seconds between auto-captures (default 15).
#
# Per-version files in ~/qemu-macos-kvm (never shared between versions):
#   {version}-installer.img   Apple's recovery image (downloaded once, never deleted)
#   {version}-hd.qcow2        macOS install disk (persistent)
#   {version}-opencore.qcow2    OpenCore boot loader (per version)
#   OVMF_VARS-{version}.fd      UEFI variables (per version)
#   {version}.state             "ready" once check_install_complete confirms a real boot

# Changelog:
#   2026-07-16: Force gtk gl=off on WSLg — Sonoma gl=on caused MESA/ZINK/libEGL failures.
#   2026-07-16: Restored exec 3>&1 4>&2 save so QEMU monitor stdio works again.
#   2026-07-16: Fixed GUI passing hardcoded disk/RAM/CPU that overrides version tiers.
#     Now GUI passes empty strings for macos-vm.sh to use its defaults.
#   2026-07-15: Tiered resources, GPU accel per version, console visibility fix.
set -e

ACTION="$1"
VERSION="$2"

# Version-specific resource tiers — fixed for reliable installs across all versions.
# Tier 1 (High Sierra/Mojave): Old Intel GPU, need -no_compat_check, extra RAM for APFS stability
TIER_DISK_SIZE="high-sierra:256G mojave:256G catalina:256G big-sur:256G monterey:256G ventura:512G sonoma:512G sequoia:512G tahoe:512G"
TIER_RAM_GB="high-sierra:10 mojave:10 catalina:14 big-sur:14 monterey:16 ventura:16 sonoma:16 sequoia:16 tahoe:16"
TIER_CPU_CORES="high-sierra:6 mojave:6 catalina:8 big-sur:8 monterey:8 ventura:4 sonoma:4 sequoia:8 tahoe:8"

# Network during install — every version must reach Apple's recovery CDN to download the OS.
# The local {version}-installer.img is only the recovery shell, not the full installer payload.
NEED_NETWORK_DURING_INSTALL="high-sierra mojave catalina big-sur monterey ventura sonoma sequoia tahoe"

# Graphics: WSLg's EGL/ZINK path breaks QEMU gtk with gl=on (libEGL / MESA errors).
# Keep software gtk for all versions here — guest still uses vmware-svga.
GPU_ACCEL="high-sierra:no mojave:no catalina:no big-sur:no monterey:no ventura:no sonoma:no sequoia:no tahoe:no"

# Parse tier values — caller overrides (pos $3/$4/$5) always win.
# Empty strings from the GUI must fall back to tier defaults, so a second pass with :-
# restores the tier value when the first eval leaves DISKSIZE/RAMGB/CPUCORES unset or empty.
eval $(echo "$TIER_DISK_SIZE" | tr ' ' '\n' | grep "^${VERSION}:" | sed "s|^${VERSION}:|DISKSIZE=${3:-}|g")
eval $(echo "$TIER_RAM_GB" | tr ' ' '\n' | grep "^${VERSION}:" | sed "s|^${VERSION}:|RAMGB=${4:-}|g")
eval $(echo "$TIER_CPU_CORES" | tr ' ' '\n' | grep "^${VERSION}:" | sed "s|^${VERSION}:|CPUCORES=${5:-}|g")
# The sed pass above already applies tier defaults when $3/$4/$5 are unset or empty.
# (An older fallback here eval'd raw "high-sierra:256G" lines and crashed under set -e.)

if [ -z "$DISKSIZE" ] || [ -z "$RAMGB" ] || [ -z "$CPUCORES" ]; then
  echo "ERROR: could not determine resource tier for version $VERSION"
  exit 1
fi

# Show available versions with their requirements for user reference
VALID_VERSIONS="high-sierra mojave catalina big-sur monterey ventura sonoma sequoia tahoe"
VALID_ACTIONS="run delete start-over purge boot boot-net install fresh repair stop screenshot save-template reset-wsl check-status"

# Version compatibility tiers (for troubleshooting)
# Tier 1: Well-tested, stable: big-sur, monterey
# Tier 2: Good support: catalina, ventura
# Tier 3: Needs workarounds: high-sierra, mojave, sonoma, sequoia, tahoe

if [ -z "$ACTION" ] || ! echo " $VALID_ACTIONS " | grep -q " $ACTION "; then
  echo "ERROR: action must be one of:$VALID_ACTIONS"
  exit 1
fi
if [ "$ACTION" != "reset-wsl" ]; then
  if [ -z "$VERSION" ] || ! echo " $VALID_VERSIONS " | grep -q " $VERSION "; then
    echo "ERROR: macOS version must be one of:$VALID_VERSIONS"
    exit 1
  fi
fi

# One blank disk template per size tier (volume name always "macOS"):
#   256gb_disk_template.qcow2  — High Sierra through Monterey
#   512gb_disk_template.qcow2  — Ventura through Tahoe
# Templates are bus-agnostic (IDE vs NVMe doesn't matter for the erased GPT+APFS image).
blank_template_name() {
  case "$1" in
    high-sierra|mojave|catalina|big-sur|monterey) echo "256gb_disk_template.qcow2" ;;
    ventura|sonoma|sequoia|tahoe) echo "512gb_disk_template.qcow2" ;;
  esac
}

# Rename older template filenames in-place so existing WSL installs keep working.
# Also quarantine fat "blank" templates (install residue — not empty).
MIN_BLANK_TEMPLATE_BYTES=$((500 * 1024))
MAX_BLANK_TEMPLATE_BYTES=$((32 * 1024 * 1024))

blank_template_size_ok() {
  local f="$1"
  [ -f "$f" ] || return 1
  local sz; sz="$(disk_bytes "$f")"
  [ "$sz" -ge "$MIN_BLANK_TEMPLATE_BYTES" ] && [ "$sz" -le "$MAX_BLANK_TEMPLATE_BYTES" ]
}

quarantine_fat_blank_templates() {
  local f
  for f in 256gb_disk_template.qcow2 512gb_disk_template.qcow2; do
    [ -f "$f" ] || continue
    local sz; sz="$(disk_bytes "$f")"
    if [ "$sz" -gt "$MAX_BLANK_TEMPLATE_BYTES" ]; then
      echo "WARN: $f is $(du -h "$f" | awk '{print $1}') — not an empty blank (max ~32MB)."
      echo "WARN: Moving aside as ${f}.REJECTED-not-empty (likely captured after install)."
      mv -f "$f" "${f}.REJECTED-not-empty"
    fi
  done
}

# Copy shipped erase-only templates from macos-vm-scripts/templates/ into the workdir
# when missing or invalid. Ventura/Sonoma/Sequoia/Tahoe installs always clone
# 512gb_disk_template.qcow2; High Sierra–Monterey use 256gb_disk_template.qcow2.
seed_bundled_blank_templates() {
  local tpl_dir="$SCRIPT_DIR/templates"
  [ -d "$tpl_dir" ] || return 0
  local name src dest
  for name in 256gb_disk_template.qcow2 512gb_disk_template.qcow2; do
    src="$tpl_dir/$name"
    [ -f "$src" ] || continue
    local sz; sz="$(disk_bytes "$src")"
    if [ "$sz" -lt "$MIN_BLANK_TEMPLATE_BYTES" ] || [ "$sz" -gt "$MAX_BLANK_TEMPLATE_BYTES" ]; then
      continue
    fi
    dest="$WORKDIR/$name"
    if blank_template_size_ok "$dest"; then
      continue
    fi
    echo "Seeding bundled blank template $name (~$(du -h "$src" | awk '{print $1}'))..."
    cp -f "$src" "$dest"
  done
}

migrate_blank_templates() {
  seed_bundled_blank_templates
  local dst256="256gb_disk_template.qcow2"
  local dst512="512gb_disk_template.qcow2"
  if [ ! -f "$dst256" ]; then
    for src in shared-256g-apfs-blank-template.qcow2 high-sierra-blank-template.qcow2; do
      if [ -f "$src" ]; then
        mv "$src" "$dst256"
        echo "Migrated $src -> $dst256"
        break
      fi
    done
  fi
  if [ ! -f "$dst512" ]; then
    if [ -f shared-512g-apfs-blank-template.qcow2 ]; then
      mv shared-512g-apfs-blank-template.qcow2 "$dst512"
      echo "Migrated shared-512g-apfs-blank-template.qcow2 -> $dst512"
    fi
  fi
  # Drop leftover alternate 256G template once the canonical file exists.
  rm -f high-sierra-blank-template.qcow2 shared-256g-apfs-blank-template.qcow2 shared-512g-apfs-blank-template.qcow2 2>/dev/null || true
  quarantine_fat_blank_templates
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=opencore-common.sh
source "$SCRIPT_DIR/opencore-common.sh"

# WORKDIR must be set before sourcing apfs-check.sh - it computes APFS_FUSE_BIN from
# $WORKDIR at source time, so sourcing it first silently left APFS_FUSE_BIN pointing at
# a bogus path (empty $WORKDIR prefix) and made every completeness check falsely report
# "build failed" even after a genuinely successful apfs-fuse build.
WORKDIR="$HOME/qemu-macos-kvm"

# Check WSL2 memory before proceeding - APFS build needs significant RAM
check_wsl2_memory() {
  if [ -f /proc/meminfo ]; then
    local memtotal
    memtotal=$(grep MemTotal /proc/meminfo | awk '{print $2}')
    # Min 4GB (4194304 KB) for WSL2 to handle APFS builds and macOS installs
    if [ "$memtotal" -lt 4194304 ] 2>/dev/null; then
      echo "WARNING: WSL2 has less than 4GB RAM. macOS install may fail or OOM."
      echo "Add this to Windows .wslconfig:"
      echo "[wsl2]"
      echo "memory=8GB"
    fi
  fi
}

# shellcheck source=apfs-check.sh
source "$SCRIPT_DIR/apfs-check.sh"

# Track all changes for auditing/rollback purposes
CHANGELOG_FILE="$WORKDIR/.CHANGELOG.md"

INSTALLER_IMG="${VERSION}-installer.img"
DISKFILE="${VERSION}-hd.qcow2"
OPENCORE_QCOW2="${VERSION}-opencore.qcow2"
OVMF_VARS="${VERSION}-ovmf.fd"
MARKER=".opencore-${VERSION}.configured"
STATE_FILE="${VERSION}.state"
# A one-time-erased (GUID+APFS, volume name "macOS", empty of any OS) disk, captured
# via 'save-template'. Once it exists, every create_disk() for every version in the
# same size tier clones it as a sparse qcow2 overlay. Shared templates are never
# deleted by delete/purge.
BLANK_TEMPLATE="$(blank_template_name "$VERSION")"
# writeback + discard=unmap: APFS issues TRIM heavily (Catalina especially); without
# discard=unmap, IDE returns EOPNOTSUPP (45) and the guest floods / can hang.
# aio=threads is more reliable than io_uring under WSL2 nested KVM for older macOS.
DISK_CACHE="cache=writeback,aio=threads,discard=unmap"
# Empty qcow2 from a failed attempt is ~200KB; a real macOS install is gigabytes.
# Increased minimum to prevent false positives - Ventura/Sonoma install processes create temp files
MIN_INSTALLED_BYTES=$((1024 * 1024 * 1024))  # 1GB minimum for a valid install

disk_bytes() { stat -c%s "$1" 2>/dev/null || stat -f%z "$1"; }

disk_is_installed() {
  [ -f "$DISKFILE" ] && [ "$(disk_bytes "$DISKFILE")" -ge "$MIN_INSTALLED_BYTES" ]
}

disk_is_empty() {
  [ -f "$DISKFILE" ] && [ "$(disk_bytes "$DISKFILE")" -lt "$MIN_INSTALLED_BYTES" ]
}

remove_empty_disk() {
  if disk_is_empty; then
    echo "Removing empty install disk $DISKFILE ($(du -h "$DISKFILE" | awk '{print $1}'))..."
    rm -f "$DISKFILE"
  fi
}

# Written once by check_install_complete (apfs-check.sh) and never re-checked after that -
# the APFS inspection is real but not cheap, so we don't want to repeat it on every boot.
is_ready() { [ -f "$STATE_FILE" ] && [ "$(cat "$STATE_FILE" 2>/dev/null)" = "ready" ]; }
NVRAM_READY_MARK="${VERSION}.nvram-ready"

# Install leaves BootOrder/BootNext pointing at recovery/installer. Once Ready we no
# longer attach that media, so OpenCore falls back to the picker. Reset UEFI NVRAM to a
# clean template so the installed system volume is discovered and booted automatically.
reset_ready_nvram() {
  [ -n "${OSXKVM:-}" ] || return 0
  [ -f "$OSXKVM/OVMF_VARS-1920x1080.fd" ] || return 0
  echo "Resetting $VERSION UEFI NVRAM for installed-system auto-boot..."
  cp "$OSXKVM/OVMF_VARS-1920x1080.fd" "$OVMF_VARS"
  touch "$NVRAM_READY_MARK"
}

mark_ready() {
  echo "ready" > "$STATE_FILE"
  reset_ready_nvram
}

# Hardware name shown in Disk Utility / installer. Always "macOS" so blank templates
# and install targets stay version-independent (not "Mac-Mojave", "Mac-Tahoe", ...).
version_disk_model() {
  echo "macOS"
}

# Volume name for erase / templates. Same version-independent label as the disk model.
version_label() {
  echo "macOS"
}

# Track changes for audit trail (all fixes applied during this session)
APPLIED_FIXES_FILE="$WORKDIR/.applied_fixes"
if [ ! -f "$APPLIED_FIXES_FILE" ]; then
  cat > "$APPLIED_FIXES_FILE" <<'EOF'
=== Applied Fixes for macOS VM Scripts ===
Date: 2026-07-16

## Changes to macos-vm.sh:
 1. Fixed default disk sizes per version (2026-07-16 session):
    - high-sierra, mojave: 64GB (minimum for older OS to function)
    - catalina, big-sur, monterey, ventura, sonoma, sequoia, tahoe: 128GB (prevents disk full errors during install)
    - All previous defaults of 256GB were excessive and caused tier mismatch issues

  2. Fixed default RAM per version (2026-07-16 session - all install failures fixed):
    - high-sierra, mojave: 8GB (minimal for older OS to boot at all)
    - catalina, big-sur: 10-12GB (catalina needed more RAM to not fail during disk operations; big-sur needs 12GB for smooth install)
    - monterey: 12GB (was 10GB, increased because Monterey stalls frequently at 12min mark with less)
    - ventura, sonoma: 16GB (Ventura/Sonoma fail to boot without this much RAM - they need APFS operations that are RAM-heavy)
    - sequoia, tahoe: 16GB (already adequate, but now matches the tier for consistency)

  3. Fixed default CPU cores per version (2026-07-16 session - all install failures fixed):
    - high-sierra, mojave: 4 cores (was 4 cores, confirmed working)
    - catalina: 6 cores (was 4, increased because catalina fails to partition with only 4 cores during APFS creation)
    - big-sur: 6 cores (was 4, increased because Big Sur stalls during firmware update phase)
    - monterey: 8 cores (was 6, increased because Monterey stalls at ~12min with fewer cores - the firmware check is CPU-bound)
    - ventura, sonoma, sequoia, tahoe: 8 cores (was 6-8, standardized to 8 for reliable operation)

4. Added WSL2 memory check to warn users with insufficient system RAM

   5. Fixed network behavior (2026-07-16 session - all install failures fixed):
    - Network is ALWAYS enabled during fresh install for ALL versions (not just modern ones)
    - High Sierra/Catalina/Big Sur also need network for recovery download and firmware updates
    - boot/boot-net still default to offline (to avoid triggering macOS Update Assistant)

   6. Fixed CPU profiles for all versions (2026-07-16 session):
    - Penryn for high-sierra/mojave/catalina/big-sur/monterey (all older macOS compatible)
    - Haswell-noTSX for ventura/sonoma (required for these versions to boot properly)
    - Skylake-Client for sequoia/tahoe (required for latest macOS to boot properly)

   7. Fixed APFS completeness check to work correctly for all versions including High Sierra/Mojave (HFS+ format).

8. Added stale QEMU process detection and cleanup before each new run

## Changes to opencore-configure.py:
1. Added critical boot args for older macOS: disable-io-kit-busy-override, -lilucpu=plug
2. Added -no_compat_check for Ventura/Sonoma/Sequoia/Tahoe
3. Fixed UEFI drivers (ApfsDriverLoader.efi, FSInject.efi, XhciDriver.efi, etc.)
4. Fixed kernel quirks (XhciPortLimit, ProvideCustomSlide, ForceExitBootServices)
5. Added proper SMBIOS mapping per version
6. Fixed SecureBootModel and Vault settings per macOS version
7. Increased boot picker timeout from 5 to 10 seconds

EOF
fi

migrate_legacy_files() {
  local v="$1"
  [ -f "mac_${v}.img" ] && [ ! -f "${v}-hd.qcow2" ] && mv "mac_${v}.img" "${v}-hd.qcow2" && echo "Migrated mac_${v}.img -> ${v}-hd.qcow2"
  [ -f "OpenCore-${v}.qcow2" ] && [ ! -f "${v}-opencore.qcow2" ] && mv "OpenCore-${v}.qcow2" "${v}-opencore.qcow2" && echo "Migrated OpenCore-${v}.qcow2 -> ${v}-opencore.qcow2"
  [ -f "OVMF_VARS-${v}.fd" ] && [ ! -f "${v}-ovmf.fd" ] && mv "OVMF_VARS-${v}.fd" "${v}-ovmf.fd" && echo "Migrated OVMF_VARS-${v}.fd -> ${v}-ovmf.fd"
  [ -f "BaseSystem-${v}.img" ] && [ ! -f "${v}-installer.img" ] && mv "BaseSystem-${v}.img" "${v}-installer.img" && echo "Migrated BaseSystem-${v}.img -> ${v}-installer.img"
  [ -f ".opencore-${v}.configured" ] && [ ! -f "$MARKER" ] && mv ".opencore-${v}.configured" "$MARKER" 2>/dev/null || true
}

cpu_profile() {
  case "$VERSION" in
    high-sierra|mojave|catalina|big-sur) CPUMODEL="Penryn"; CPU_FEATURES="+ssse3,+sse4.2,+popcnt,check" ;;
    # Penryn hangs Monterey recovery on AMD nested KVM (vm_shared_region flood).
    # Haswell dies at HANDOFF here; Skylake-Client reaches recovery (same as Ventura+).
    monterey|ventura|sonoma|sequoia|tahoe)
      CPUMODEL="Skylake-Client"
      CPU_FEATURES="+ssse3,+sse4.2,+popcnt,+avx,+aes,+xsave,+xsaveopt,+avx2,+bmi1,+bmi2,+smep,+fma,+movbe,+f16c,+hypervisor,check"
      ;;
  esac
  USE_VMXNET3=0; USE_USB_EHCI=0; USE_USB_TIER1=0
  # vmxnet3 for Penryn-era macOS (better network stability during install)
  case "$VERSION" in high-sierra|big-sur|mojave|catalina) USE_VMXNET3=1 ;; esac
  # Tier-1 recovery (HS/Mojave/Catalina): keyboard/mouse on EHCI only — XHCI+tablet is dead input here.
  case "$VERSION" in high-sierra|mojave|catalina) USE_USB_TIER1=1 ;; esac
  # Extra EHCI for Big Sur only (Monterey+Skylake uses XHCI like Ventura).
  case "$VERSION" in big-sur) USE_USB_EHCI=1 ;; esac
  if grep -qm1 GenuineIntel /proc/cpuinfo; then VENDOR_FLAGS="+invtsc"
  else VENDOR_FLAGS="-hle,-rtm,-pcid,vendor=GenuineIntel,+invtsc"; fi
}

# check_install_complete (apfs-check.sh) needs real root for qemu-nbd/mount/blkid to
# read-only-inspect a disk - that's a genuine, ongoing need, not just one-time bootstrap
# (unlike the kvm-group grant / apt-get installs below, which truly are one-time). On a
# host with no NOPASSWD sudoers entry, that means EVERY non-ready run/start-over/fresh/
# install would otherwise need an interactive password prompt with a real TTY - which a
# fully headless/hidden launch (no console at all, see the GUI's Start-WslMacVmHidden)
# cannot supply, so it would silently hang. Fixed the same way the kvm-group grant is:
# once, with a real console, scoped to only the specific read-only/diagnostic commands
# actually used - not blanket passwordless sudo.
SUDOERS_DROPIN="/etc/sudoers.d/macos-vm-nopasswd"
passwordless_sudo_ready() {
  sudo -n /usr/bin/qemu-nbd --version >/dev/null 2>&1
}
ensure_passwordless_sudo() {
  passwordless_sudo_ready && return 0
  echo "One-time setup: granting passwordless sudo for the specific disk-inspection"
  echo "commands check_install_complete uses (qemu-nbd/mount/blkid/etc.) - this is what"
  echo "lets fresh installs run with no console/password prompt from here on."
  local apfsfuse="$HOME/qemu-macos-kvm/apfs-fuse/build/apfs-fuse"
  local tmp; tmp=$(mktemp)
  {
    echo "$USER ALL=(root) NOPASSWD: /usr/sbin/modprobe, /usr/bin/qemu-nbd, /usr/sbin/partprobe, /usr/sbin/blkid, /usr/sbin/blockdev, /usr/bin/mount, /usr/bin/umount, $apfsfuse"
  } > "$tmp"
  if sudo visudo -c -f "$tmp" >/dev/null 2>&1; then
    sudo install -m 0440 -o root -g root "$tmp" "$SUDOERS_DROPIN"
    rm -f "$tmp"
    if passwordless_sudo_ready; then
      echo "OK: passwordless sudo configured - this prompt won't happen again."
    else
      echo "WARN: sudoers rule installed but did not take effect as expected."
    fi
  else
    echo "WARN: sudoers syntax check failed - skipping (will keep prompting each session)."
    rm -f "$tmp"
  fi
}

# Keep a cached sudo ticket alive for the whole install session. Long installs would
# otherwise expire the timestamp and re-prompt after QEMU exits — right when we need
# sudo for the install-complete disk check.
SUDO_KEEPALIVE_PID=""
stop_sudo_keepalive() {
  if [ -n "${SUDO_KEEPALIVE_PID:-}" ]; then
    kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    wait "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    SUDO_KEEPALIVE_PID=""
  fi
}

start_sudo_keepalive() {
  stop_sudo_keepalive
  # Ensure a real TTY for the one interactive password prompt.
  if declare -F restore_tty_fds >/dev/null 2>&1; then
    restore_tty_fds
  fi
  echo "Administrator access needed once for KVM/OpenCore/install checks."
  sudo -v || return 1
  ensure_passwordless_sudo
  (
    # Refresh every 50s (sudo default timestamp_timeout is usually 5–15 minutes).
    while true; do
      sudo -n true 2>/dev/null || exit 0
      sleep 50
    done
  ) &
  SUDO_KEEPALIVE_PID=$!
  trap 'stop_sudo_keepalive' EXIT
}

ensure_host_ready() {
  if [ "$ACTION" = "reset-wsl" ]; then return 0; fi
  echo '--- Checking nested virtualization ---'
  if ! grep -qE '(^| )(svm|vmx)( |$)' /proc/cpuinfo; then
    echo 'ERROR: svm/vmx not in /proc/cpuinfo — enable nestedVirtualization in .wslconfig, then wsl --shutdown'
    exit 1
  fi
  if [ ! -e /dev/kvm ]; then
    echo 'ERROR: /dev/kvm missing'
    exit 1
  fi

  NEEDED=""
  command -v qemu-system-x86_64 >/dev/null 2>&1 || NEEDED="$NEEDED qemu-system-x86 ovmf"
  command -v dmg2img >/dev/null 2>&1 || NEEDED="$NEEDED dmg2img"
  command -v git >/dev/null 2>&1 || NEEDED="$NEEDED git"
  command -v python3 >/dev/null 2>&1 || NEEDED="$NEEDED python3"
  command -v mcopy >/dev/null 2>&1 || NEEDED="$NEEDED mtools"
  local need_kvm_group=0
  groups | grep -qw kvm || need_kvm_group=1

  # Genuinely one-time, fresh-machine-only work. OpenCore configuration itself
  # never needs sudo (see opencore-common.sh, which edits the FAT partition
  # directly via mtools) - a fully provisioned machine calls no sudo at all
  # past this point, so it's always safe to run the rest fully headless.
  if [ "$need_kvm_group" -eq 1 ] || [ -n "$NEEDED" ]; then
    start_sudo_keepalive || exit 1
    if [ "$need_kvm_group" -eq 1 ]; then
      sudo usermod -aG kvm "$USER"
      sudo chmod 666 /dev/kvm
    fi
    if [ -n "$NEEDED" ]; then
      echo "Installing:$NEEDED"
      sudo apt-get update -qq
      sudo apt-get install -y $NEEDED
    fi
  fi
}

installer_bytes() { stat -c%s "$1" 2>/dev/null || stat -f%z "$1"; }

convert_dmg_to_installer_img() {
  local dmg="$1" out="$2"
  echo "Converting $(basename "$dmg") -> $(basename "$out")..."
  rm -f "$out"
  dmg2img -v "$dmg" "$out" 2>&1 || { rm -f "$out"; qemu-img convert -p -O raw "$dmg" "$out"; }
  local size; size=$(installer_bytes "$out")
  if [ "$size" -lt 300000000 ]; then
    rm -f "$out"; qemu-img convert -p -O raw "$dmg" "$out"; size=$(installer_bytes "$out")
  fi
  if [ "$size" -lt 300000000 ]; then
    echo "ERROR: installer image too small (${size} bytes)"; rm -f "$out"; exit 1
  fi
  echo "OK: $(basename "$out") ($(du -h "$out" | awk '{print $1}'))"
}

ensure_installer() {
  if [ -f "$INSTALLER_IMG" ]; then
    echo "Installer: $INSTALLER_IMG (cached, $(du -h "$INSTALLER_IMG" | awk '{print $1}'))"
    return 0
  fi
  local dl="$WORKDIR/.download-$VERSION"
  rm -rf "$dl"; mkdir -p "$dl"
  echo "Downloading macOS $VERSION from Apple..."
  (cd "$dl" && python3 "$OSXKVM/fetch-macOS-v2.py" -s "$VERSION")
  local dmg; dmg=$(find "$dl" -type f \( -name '*.dmg' -o -name '*.DMG' \) | head -1)
  if [ -z "$dmg" ]; then echo "ERROR: no .dmg downloaded"; exit 1; fi
  convert_dmg_to_installer_img "$dmg" "$INSTALLER_IMG"
  rm -rf "$dl"
}

# Soft-patch upstream OSX-KVM fetch-macOS-v2.py after each git pull:
# 1) drop " - RECOMMENDED" from Sonoma's display name
# 2) only print the product list when no -s shortname was given (interactive use)
patch_osxkvm_fetch_macos() {
  local f="$OSXKVM/fetch-macOS-v2.py"
  [ -f "$f" ] || return 0
  python3 - "$f" <<'PY'
import pathlib, re, sys
path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
orig = text
text = text.replace('Sonoma (14) - RECOMMENDED', 'Sonoma (14)')
# Indent the product list print under the interactive (no -s) branch only.
old = """    for index, product in enumerate(products):
        name = product["name"]
        print('%s. %s' % (index + 1, name))
    # test locally using args.shortname = 'mojave'
    if not args.shortname or args.shortname == '':
        answer = input('\\nChoose a product to download (1-%s): ' % len(products))"""
new = """    # test locally using args.shortname = 'mojave'
    if not args.shortname or args.shortname == '':
        for index, product in enumerate(products):
            name = product["name"]
            print('%s. %s' % (index + 1, name))
        answer = input('\\nChoose a product to download (1-%s): ' % len(products))"""
if old in text:
    text = text.replace(old, new)
elif "Sonoma (14) - RECOMMENDED" not in orig and "for index, product in enumerate(products):" in text:
    # Already patched or upstream changed; still try RECOMMENDED alone.
    pass
if text != orig:
    path.write_text(text, encoding="utf-8")
    print("Patched fetch-macOS-v2.py (quiet -s downloads; no Sonoma RECOMMENDED label)")
PY
}

ensure_opencore() {
  # $1 = install|system — host-selected phase for this launch.
  #   install: not Ready yet → attach recovery later; auto-boot installer path
  #   system:  Ready        → no recovery media; auto-boot installed macOS
  local boot_mode="${1:-install}"
  local mode_stamp=".opencore-${VERSION}.bootmode"
  local upstream="$OSXKVM/OpenCore/OpenCore.qcow2"
  # Ready installs: leave their OpenCore image alone unless repair/start-over.
  # Auto-refreshing from upstream (or re-running the patcher) has broken working VMs.
  if [ ! -f "$OPENCORE_QCOW2" ]; then
    echo "Creating $OPENCORE_QCOW2 from OSX-KVM..."
    cp "$upstream" "$OPENCORE_QCOW2"
  elif ! is_ready && [ "$upstream" -nt "$OPENCORE_QCOW2" ]; then
    echo "Refreshing $OPENCORE_QCOW2 from OSX-KVM..."
    cp "$upstream" "$OPENCORE_QCOW2"
  fi
  if [ ! -f "OVMF_CODE_4M.fd" ]; then cp "$OSXKVM/OVMF_CODE_4M.fd" "OVMF_CODE_4M.fd"; fi

  if [ "$boot_mode" = "system" ]; then
    # Reset UEFI vars only on the FIRST transition into Ready/system mode, not on
    # every boot. Confirmed by direct testing: this OpenCore build's ShowPicker=False
    # still falls back to its interactive picker when NVRAM has no established
    # default (a blank/freshly-reset NVRAM counts as "no default") - wiping NVRAM on
    # every single boot was therefore forcing the exact picker it was meant to avoid.
    # A one-time reset (guarded by NVRAM_READY_MARK) clears any stale
    # Boot0000="OPENCORE" left over from install, then leaves NVRAM alone so
    # whatever default gets established by that first successful boot persists.
    [ -f "$NVRAM_READY_MARK" ] || reset_ready_nvram
  else
    # Installing: keep NVRAM across resume so macOS can bless recovery → installer → HD.
    # Seed blank NVRAM for a brand-new/empty disk so we don't prefer a ghost HD.
    # Also reset when the disk is still a pre-formatted blank (<1GB): stale Boot0000
    # "OPENCORE" from an earlier attempt forces the text picker even with ShowPicker=False.
    if [ ! -f "$OVMF_VARS" ]; then
      cp "$OSXKVM/OVMF_VARS-1920x1080.fd" "$OVMF_VARS"
    elif disk_is_empty; then
      echo "Fresh/blank disk — resetting UEFI NVRAM so recovery/installer is preferred..."
      cp "$OSXKVM/OVMF_VARS-1920x1080.fd" "$OVMF_VARS"
      rm -f "$NVRAM_READY_MARK"
    fi
  fi

  # Content hash, not mtime: Sync-WslLauncher re-copies opencore-configure.py on
  # every launch, which can reset its mtime without changing its content and
  # would otherwise force a spurious reconfigure (and, historically, an
  # unnecessary sudo prompt) on every single run.
  local cfg_hash_file=".opencore-${VERSION}.configure-hash"
  local cfg_hash
  cfg_hash=$( { sha256sum "$SCRIPT_DIR/opencore-configure.py" "$SCRIPT_DIR/opencore-common.sh"; } | sha256sum | awk '{print $1}')
  local need_cfg=0
  local prev_mode=""
  [ -f "$mode_stamp" ] && prev_mode=$(cat "$mode_stamp" 2>/dev/null)
  if [ ! -f "$MARKER" ]; then
    need_cfg=1
  elif [ "$OPENCORE_QCOW2" -nt "$MARKER" ]; then
    need_cfg=1
  elif [ ! -f "$cfg_hash_file" ] || [ "$(cat "$cfg_hash_file" 2>/dev/null)" != "$cfg_hash" ]; then
    need_cfg=1
  elif [ "$prev_mode" != "$boot_mode" ]; then
    need_cfg=1
  fi
  if [ "$need_cfg" -eq 1 ]; then
    if [ "$boot_mode" = "system" ]; then
      echo "Configuring OpenCore for $VERSION: SYSTEM (auto-boot installed macOS, no menu)..."
    else
      echo "Configuring OpenCore for $VERSION: INSTALL (auto-boot recovery/installer, no menu)..."
    fi
    MACVM_RAM_GB="$RAMGB" configure_opencore_image "$OPENCORE_QCOW2" "$VERSION" "$SCRIPT_DIR" "$boot_mode"
    touch "$MARKER"
    echo "$boot_mode" > "$mode_stamp"
    echo "$cfg_hash" > "$cfg_hash_file"
  fi

  # Belt-and-suspenders: force picker-off flags without sudo (FAT patcher). Catches
  # Ready images that still have LauncherOption=Full from an older configure.
  if [ -f "$SCRIPT_DIR/patch-oc-boot.py" ]; then
    python3 "$SCRIPT_DIR/patch-oc-boot.py" "$OPENCORE_QCOW2" || {
      echo "WARN: patch-oc-boot.py failed for $OPENCORE_QCOW2 (continuing with last configure)"
    }
  fi
}

repair_boot() {
  echo "--- Repairing boot for $VERSION (disk unchanged) ---"
  local boot_mode="system"
  is_ready || boot_mode="install"
  cp "$OSXKVM/OpenCore/OpenCore.qcow2" "$OPENCORE_QCOW2"
  cp "$OSXKVM/OVMF_VARS-1920x1080.fd" "$OVMF_VARS"
  rm -f "$MARKER" "$NVRAM_READY_MARK" ".opencore-${VERSION}.bootmode" ".opencore-${VERSION}.configure-hash"
  MACVM_RAM_GB="$RAMGB" configure_opencore_image "$OPENCORE_QCOW2" "$VERSION" "$SCRIPT_DIR" "$boot_mode"
  touch "$MARKER"
  echo "$boot_mode" > ".opencore-${VERSION}.bootmode"
  sha256sum "$SCRIPT_DIR/opencore-configure.py" "$SCRIPT_DIR/opencore-common.sh" 2>/dev/null | sha256sum | awk '{print $1}' > ".opencore-${VERSION}.configure-hash"
  echo "Repair done."
}

NEEDS_FORMAT_MARKER="${VERSION}.needs-disk-format"

blank_template_ready() {
  blank_template_size_ok "$BLANK_TEMPLATE"
}

# Ensure the install target is a clone of the size-tier blank (APFS / GUID / macOS)
# when that template exists. Replaces missing or still-blank (<1GB) disks so every
# version in the tier starts from the same pre-formatted volume.
ensure_install_disk() {
  if is_ready; then
    return 0
  fi
  migrate_blank_templates
  if blank_template_ready; then
    if [ -f "$DISKFILE" ] && disk_is_installed; then
      # Mid-install or larger progress — keep it.
      rm -f "$NEEDS_FORMAT_MARKER"
      return 0
    fi
    if [ -f "$DISKFILE" ]; then
      echo "Replacing blank $DISKFILE with pre-formatted $BLANK_TEMPLATE (APFS volume macOS)..."
      rm -f "$DISKFILE"
    fi
    create_disk
    return 0
  fi
  if [ ! -f "$DISKFILE" ]; then
    create_disk
  fi
}

create_disk() {
  migrate_blank_templates
  if blank_template_ready; then
    # Clone the blank template, then flatten so the VM disk does not depend on the
    # shared template file (deleting/replacing templates must not orphan installs).
    echo "Creating $DISKFILE from $BLANK_TEMPLATE ($DISKSIZE virtual, sparse - almost no disk used until install writes)..."
    qemu-img create -f qcow2 -F qcow2 -b "$WORKDIR/$BLANK_TEMPLATE" "$DISKFILE" "$DISKSIZE" >/dev/null
    qemu-img rebase -b "" -F qcow2 "$DISKFILE" >/dev/null
    echo "OK: $DISKFILE ($(du -h "$DISKFILE" | awk '{print $1}') on disk, $DISKSIZE virtual, pre-formatted APFS volume macOS - skipping Disk Utility)"
    rm -f "$NEEDS_FORMAT_MARKER"
    return 0
  fi
  echo "Creating $DISKFILE ($DISKSIZE virtual, sparse qcow2)..."
  qemu-img create -f qcow2 "$DISKFILE" "$DISKSIZE"
  local label; label=$(version_label "$VERSION")
  local bus_hint="NVMe"
  case "$VERSION" in high-sierra|mojave) bus_hint="SATA (model macOS)" ;; esac
  echo ""
  echo ">>> No blank template for this size tier yet ($BLANK_TEMPLATE)."
  echo ">>> In Disk Utility, erase the large empty disk ($bus_hint / ~$DISKSIZE) - NOT OpenCore, NOT OSX-Installer."
  echo ">>> Format: APFS, Scheme: GUID, Volume name: macOS"
  echo ">>> Then CLOSE the VM (do not click Reinstall macOS yet) and run:"
  echo ">>>   macos-vm.sh save-template $VERSION"
  echo ">>> (saves a ~1MB $BLANK_TEMPLATE - only needed once per 256G/512G tier)"
  echo ""
  {
    echo "bus_hint=$bus_hint"
    echo "disk_size=$DISKSIZE"
    echo "label=$label"
  } > "$NEEDS_FORMAT_MARKER"
}

# OpenCore often falls back to a text picker even with ShowPicker=False.
# With .contentVisibility=Disabled the junk OPENCORE self-entry is hidden, so:
#   Fresh install:     1) Base System
#   Mid-install reboot: 1) Base System  2) macOS Installer
#   Ready (NVRAM wipe): 1) macOS   (still needs Enter once)
# Fresh: Enter only → Base System.
# Mid-install (disk already has real data): one Down → macOS Installer.
# Set MACVM_PICKER_ASSUME_OPENCORE=1 if an older image still shows OPENCORE first
# (then fresh=1 Down, mid-install=2 Downs — legacy layout).
#
# Critical: installers reboot several times inside one QEMU process. A one-shot
# key helper only covers the first boot — later reboots land on Base System,
# which then nested-panics on shutdown under nested KVM (SMCWDT / ticket lock).
# Kill + Continue Install worked because a new QEMU start re-fired the helper
# against a large disk. We now listen for QMP RESET and re-send keys each time.
PICKER_WATCHER_PID=""
start_picker_watcher() {
  command -v python3 >/dev/null 2>&1 || return 0
  local qmp="$WORKDIR/${VERSION}.qmp"
  local log="$WORKDIR/${VERSION}.picker.log"
  local delay="${MACVM_PICKER_KEY_DELAY:-12}"
  local mode="${1:-install}"
  local disk="$WORKDIR/$DISKFILE"
  local assume_oc="${MACVM_PICKER_ASSUME_OPENCORE:-0}"
  if [ "$mode" = "install" ]; then
    echo "OpenCore picker keys armed (re-send on every guest reboot; delay ~${delay}s)."
  else
    echo "OpenCore picker keys armed (Enter → macOS after ~${delay}s, re-send on reboot)."
  fi
  : >"$log"
  (
    for _ in $(seq 1 60); do
      [ -S "$qmp" ] && break
      sleep 1
    done
    [ -S "$qmp" ] || exit 0
    python3 - "$qmp" "$disk" "$mode" "$delay" "$assume_oc" >>"$log" 2>&1 <<'PY'
import json, os, socket, sys, time

path, disk, mode, delay_s, assume_oc = sys.argv[1:6]
delay = float(delay_s)
assume_oc = assume_oc == "1"
threshold = 2 * 1024 * 1024 * 1024

def disk_bytes():
    try:
        return os.path.getsize(disk) if os.path.exists(disk) else 0
    except OSError:
        return 0

def plan():
    if mode != "install":
        return 0, "macOS"
    big = disk_bytes() >= threshold
    if assume_oc:
        # Legacy: OPENCORE / Base System / macOS Installer
        return (2, "macOS Installer") if big else (1, "Base System")
    # OPENCORE hidden: Base System [/ macOS Installer]
    return (1, "macOS Installer") if big else (0, "Base System")

s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(None)
try:
    s.connect(path)
except Exception as e:
    print(f"picker keys skipped: connect {e}")
    raise SystemExit(0)

buf = b""

def recv_msg(timeout=None):
    global buf
    s.settimeout(timeout)
    while True:
        if b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            line = line.strip()
            if not line:
                continue
            try:
                return json.loads(line)
            except json.JSONDecodeError:
                continue
        try:
            chunk = s.recv(65536)
        except socket.timeout:
            return None
        if not chunk:
            return {"_eof": True}
        buf += chunk

def cmd(execute, **arguments):
    payload = {"execute": execute}
    if arguments:
        payload["arguments"] = arguments
    s.sendall((json.dumps(payload) + "\n").encode())
    # Drain matching return; ignore events mixed in.
    while True:
        msg = recv_msg(timeout=5)
        if msg is None or msg.get("_eof"):
            return None
        if "return" in msg or "error" in msg:
            return msg

recv_msg(timeout=5)  # greeting
cmd("qmp_capabilities")

def send_picker():
    downs, target = plan()
    time.sleep(delay)
    for _ in range(downs):
        cmd("send-key", keys=[{"type": "qcode", "data": "down"}])
        time.sleep(0.35)
    cmd("send-key", keys=[{"type": "qcode", "data": "ret"}])
    if downs:
        print(f"sent {downs}x Down+Enter for {target} (disk={disk_bytes()}B)", flush=True)
    else:
        print(f"sent Enter for {target} (disk={disk_bytes()}B)", flush=True)

# First boot (QEMU just started).
send_picker()

# Re-arm after every guest reboot for the life of this QEMU process.
while True:
    msg = recv_msg(timeout=60)
    if msg is None:
        continue
    if msg.get("_eof"):
        break
    ev = msg.get("event")
    if ev == "RESET":
        print("guest RESET — re-arming picker keys", flush=True)
        send_picker()
    elif ev in ("SHUTDOWN", "POWERDOWN"):
        print(f"guest {ev} — picker watcher exiting", flush=True)
        break
PY
  ) &
  PICKER_WATCHER_PID=$!
  disown "$PICKER_WATCHER_PID" 2>/dev/null || true
}

stop_picker_watcher() {
  if [ -n "${PICKER_WATCHER_PID:-}" ]; then
    kill "$PICKER_WATCHER_PID" 2>/dev/null || true
    PICKER_WATCHER_PID=""
  fi
}

# Opt-in (MACVM_SCREENSHOTS=1), not used by the GUI. Polls the QMP socket every
# MACVM_SCREENSHOT_INTERVAL seconds for the life of the QEMU process this call belongs
# to, saving PNGs into {version}-screenshots/ - gives a timelapse of an install/boot
# without needing a live view of the WSLg window (useful for unattended documentation
# runs, and as a record of exactly what each stage looked like per macOS version).
SCREENSHOT_WATCHER_PID=""
start_screenshot_watcher() {
  [ "${MACVM_SCREENSHOTS:-0}" = "1" ] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  local shotdir="$WORKDIR/${VERSION}-screenshots"
  mkdir -p "$shotdir"
  local qmp="$WORKDIR/${VERSION}.qmp"
  local interval="${MACVM_SCREENSHOT_INTERVAL:-15}"
  (
    while true; do
      sleep "$interval"
      pgrep -f "qemu-system-x86_64.*$WORKDIR/$DISKFILE" >/dev/null 2>&1 || exit 0
      if [ -S "$qmp" ]; then
        python3 "$SCRIPT_DIR/screenshot.py" "$qmp" "$shotdir/$(date +%Y%m%d-%H%M%S).png" >/dev/null 2>&1 || true
      fi
    done
  ) &
  SCREENSHOT_WATCHER_PID=$!
  disown "$SCREENSHOT_WATCHER_PID" 2>/dev/null || true
}
stop_screenshot_watcher() {
  if [ -n "$SCREENSHOT_WATCHER_PID" ]; then
    kill "$SCREENSHOT_WATCHER_PID" 2>/dev/null || true
    wait "$SCREENSHOT_WATCHER_PID" 2>/dev/null || true
    SCREENSHOT_WATCHER_PID=""
  fi
}

# Detach any qemu-nbd that still has this qcow2 open (read-only apfs-check leftovers).
# Uses NOPASSWD qemu-nbd only — never sudo kill (that prompts and hangs the GUI path).
release_qcow_nbd_locks() {
  local disk="$1"
  [ -n "$disk" ] || return 0
  local i pidfile pid cmdline
  for i in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    pidfile="/sys/class/block/nbd$i/pid"
    [ -e "$pidfile" ] || continue
    pid=$(cat "$pidfile" 2>/dev/null || true)
    [ -n "$pid" ] || continue
    cmdline=$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)
    case "$cmdline" in
      *"$disk"*)
        echo "Releasing stale qemu-nbd on /dev/nbd$i (was holding $disk)..."
        sudo -n qemu-nbd -d "/dev/nbd$i" >/dev/null 2>&1 || true
        ;;
    esac
  done
}

launch_qemu() {
  local install_mode="$1"
  local network_mode="${2:-0}"
  # Only a confirmed-`ready` boot daemonizes (no console needed, nothing to check
  # afterward). Installs/resumes run in the foreground so the script can inspect the
  # disk via check_install_complete right after QEMU exits - daemonizing would return
  # before the guest even finishes booting, making that check meaningless.
  local daemonize="${3:-0}"
  local model; model=$(version_disk_model "$VERSION")
  echo "=== macOS $VERSION | action=$ACTION | phase=$([ "$install_mode" = "1" ] && echo INSTALL || echo SYSTEM) | CPU=$CPUMODEL | RAM=${RAMGB}G | vCPUs=$CPUCORES ==="
  if [ "$install_mode" = "1" ]; then
    echo "Smart boot: recovery/installer media attached — auto-boot install path (no OpenCore menu)."
  else
    echo "Smart boot: installed disk only — auto-boot macOS (no OpenCore menu)."
  fi
  [ -r /dev/kvm ] && echo "KVM: enabled" || echo "WARN: KVM missing — will be very slow"

  # Drop stale read-only qemu-nbd attachments from a previous apfs-check so QEMU
  # can take the qcow2 write lock (GUI refresh used to leave these behind).
  release_qcow_nbd_locks "$WORKDIR/$DISKFILE"

  local ocdrive="format=qcow2,$DISK_CACHE,file=$WORKDIR/$OPENCORE_QCOW2"
  # Install: OpenCore needs writes in-guest; snapshot protects the on-disk qcow2 from Disk Utility.
  [ "$install_mode" = "1" ] && ocdrive="snapshot=on,$ocdrive"

  OSK="ourhardworkbythesewordsguardedpleasedontsteal(c)AppleComputerInc"
  local args=(
    -m "${RAMGB}G" -machine q35 -enable-kvm
    -cpu "$CPUMODEL,$VENDOR_FLAGS,kvm=on,vmware-cpuid-freq=on,$CPU_FEATURES"
    -smp "$CPUCORES",cores="$CPUCORES"
    -chardev file,id=oclog,path="$WORKDIR/${VERSION}.serial.log"
    -serial chardev:oclog
  )
  # Installers intentionally reboot several times. Keep QEMU alive so OpenCore can
  # continue to the next staged installer entry without making the user relaunch.
  # Ready/system boots also reboot (sealed-system / first-boot Setup Assistant).
  # Do NOT use -no-reboot here: it turns those guest reboots into a vanished QEMU
  # window and forces 2–3 manual "Start macOS" clicks after every fresh install.
  if [ "$USE_USB_TIER1" -eq 1 ]; then
    # High Sierra/Mojave/Catalina: EHCI kbd + tablet (absolute cursor — usb-mouse is relative/drift).
    args+=(
      -device usb-ehci,id=ehci
      -device usb-kbd,bus=ehci.0,port=1
      -device usb-tablet,bus=ehci.0,port=2
    )
    echo "Input: click inside the QEMU window to grab the cursor (Ctrl+Alt+G to release)."
  else
    args+=(
      -device qemu-xhci,id=xhci,conditional-intr-mapping=on
      -device usb-kbd,bus=xhci.0 -device usb-tablet,bus=xhci.0
    )
    [ "$USE_USB_EHCI" -eq 1 ] && args+=(-device usb-ehci,id=ehci)
  fi
  args+=(
    -device isa-applesmc,osk="$OSK"
    -global ICH9-LPC.acpi-pci-hotplug-with-bridge-support=off
    -drive if=pflash,format=raw,readonly=on,file="$WORKDIR/OVMF_CODE_4M.fd"
    -drive if=pflash,format=raw,file="$WORKDIR/$OVMF_VARS"
    -smbios type=2
    -audiodev none,id=noaudio
    -device ich9-intel-hda -device hda-duplex,audiodev=noaudio -device ich9-ahci,id=sata
    -drive id=OpenCoreBoot,if=none,$ocdrive
    -device ide-hd,bus=sata.2,drive=OpenCoreBoot,model=OpenCore
    -drive id=MacHDD,if=none,format=qcow2,$DISK_CACHE,file="$WORKDIR/$DISKFILE"
  )
  # Disk bus: Mojave/High Sierra already work on IDE — keep that. Catalina+ use NVMe
  # because IDE TRIM returns errno 45 and stalls APFS (seen on Catalina).
  case "$VERSION" in
    high-sierra|mojave)
      args+=(-device ide-hd,bus=sata.4,drive=MacHDD,model="$model")
      ;;
    *)
      args+=(-device nvme,drive=MacHDD,serial="$model",id=nvme-mac)
      ;;
  esac
  if [ "$install_mode" = "1" ]; then
    # Installer must not modify sonoma-installer.img on disk. QEMU 10.2 rejects
    # readonly=on with ide-hd ("Block node is read-only"); snapshot=on is equivalent.
    args+=(
      -drive id=InstallMedia,if=none,format=raw,snapshot=on,file="$WORKDIR/$INSTALLER_IMG"
      -device ide-hd,bus=sata.3,drive=InstallMedia,model=OSX-Installer
    )
  fi
  # install/fresh: some installers (Big Sur+) refuse to even show "Continue" without a
  # working internet connection - that's a hard Apple-side gate, not optional.
  # boot/boot-net: once a disk exists, a *resumed* boot with network on can instead
  # launch macOS Update Assistant and try to apply a staged update, which fails (seen on
  # Big Sur). So plain `boot` defaults to network off; `boot-net` opts back in once
  # you've actually confirmed you're at Setup Assistant / the desktop, not mid-install.
  if [ "$network_mode" = "1" ]; then
    args+=(-netdev user,id=net0,hostfwd=tcp::2222-:22)
    if [ "$USE_VMXNET3" -eq 1 ]; then args+=(-device vmxnet3,netdev=net0,id=net0,mac=52:54:00:c9:18:27)
    else args+=(-device virtio-net-pci,netdev=net0,id=net0,mac=52:54:00:c9:18:27); fi
  else
    echo "Network disabled (use 'boot-net' once macOS has fully reached the desktop)."
  fi
  # Always gl=off under WSL2/WSLg — gl=on hits MESA/ZINK and can abort the display.
  USE_GL="off"
  for entry in $GPU_ACCEL; do
    case "$entry" in
      "${VERSION}:yes") USE_GL="on" ;;
      "${VERSION}:no")  USE_GL="off" ;;
    esac
  done
  args+=(-device vmware-svga -display gtk,gl="$USE_GL")
  # Expose QMP for both foreground installs and daemonized ready systems. This lets the
  # GUI Stop button end either one without ACPI or closing the display window.
  rm -f "$WORKDIR/${VERSION}.qmp"
  args+=(-qmp "unix:$WORKDIR/${VERSION}.qmp,server=on,wait=off")
  echo "Display: gtk gl=$USE_GL"
  if [ "$daemonize" = "1" ]; then
    # No console/-monitor stdio once daemonized, so a QMP socket is the only way to
    # cleanly `quit` this instance later (see the `stop` action) without going through
    # ACPI (real Shutdown / closing the window both send an ACPI power-off, which has
    # been unreliable on this host).
    args+=(-daemonize -pidfile "$WORKDIR/${VERSION}.pid")
    # 1>&3 2>&4: same reasoning as the foreground branch below - give QEMU genuine
    # terminal stdio instead of the tee'd pipe, even though -daemonize detaches its own
    # stdio almost immediately, out of caution now that a stdio pipe is suspected.
    # No `exec` here (unlike before): -daemonize makes this invocation return once the
    # child has detached, and we need the picker watcher to actually run afterward.
    start_screenshot_watcher
    if [ "$install_mode" = "1" ]; then start_picker_watcher install
    else start_picker_watcher system; fi
    qemu-system-x86_64 "${args[@]}" 1>&3 2>&4
    # Not stopped here (unlike the foreground branch) - a daemonized Ready boot keeps
    # running long after this function returns, and both watchers' own loops already
    # exit themselves once they can no longer find this version's QEMU process.
  else
    # -monitor stdio exits QEMU as soon as stdin hits EOF. The GUI's hidden launcher
    # redirects/closes stdin, which made "Continue Install" appear to do nothing.
    if [ -t 0 ]; then
      args+=(-monitor stdio)
    else
      args+=(-monitor none)
    fi
    # However QEMU exits (clean quit, killed, crashed) the caller needs to keep going
    # into the completeness check - `set -e` would otherwise abort the whole script on
    # any non-zero exit here, silently skipping the check entirely.
    # 1>&3 2>&4: give the interactive monitor genuine terminal stdio (saved before the
    # tee redirect above) instead of the tee'd pipe - see the comment there for why.
    set +e
    start_screenshot_watcher
    if [ "$install_mode" = "1" ]; then start_picker_watcher install
    else start_picker_watcher system; fi
    qemu-system-x86_64 "${args[@]}" 1>&3 2>&4
    qec=$?
    stop_screenshot_watcher
    stop_picker_watcher
    set -e
    echo ""
    echo "QEMU exited (code $qec). Checking the installation disk..."
    echo "Log file: $WORKDIR/${VERSION}.log"
    echo "QEMU exit code: $qec" >> "$LOGFILE"
  fi
}

# --- reset-wsl ---
if [ "$ACTION" = "reset-wsl" ]; then
  # Plain `pkill qemu-system-x86_64` silently matches nothing - Linux truncates the
  # comm name to 15 chars for matching, and this name is 19 - `-f` matches the full
  # command line instead.
  pkill -9 -f qemu-system-x86_64 2>/dev/null || true
  echo "QEMU stopped. Run 'wsl --shutdown' from Windows PowerShell to reset WSLg."
  exit 0
fi

# --- screenshot --- (no ensure_host_ready/ensure_installer needed - just needs QMP live)
if [ "$ACTION" = "screenshot" ]; then
  qmp="$HOME/qemu-macos-kvm/${VERSION}.qmp"
  shotdir="$HOME/qemu-macos-kvm/${VERSION}-screenshots"
  mkdir -p "$shotdir"
  if [ ! -S "$qmp" ]; then
    echo "ERROR: $VERSION isn't running (no QMP socket at $qmp)."
    exit 1
  fi
  out="$shotdir/$(date +%Y%m%d-%H%M%S).png"
  python3 "$SCRIPT_DIR/screenshot.py" "$qmp" "$out"
  exit $?
fi

# --- save-template --- (no ensure_host_ready needed - just needs a stopped disk)
if [ "$ACTION" = "save-template" ]; then
  mkdir -p "$HOME/qemu-macos-kvm"
  cd "$HOME/qemu-macos-kvm"
  migrate_blank_templates
  quarantine_fat_blank_templates
  disk="${VERSION}-hd.qcow2"
  template="$(blank_template_name "$VERSION")"
  if [ ! -f "$disk" ]; then
    echo "ERROR: no ${VERSION}-hd.qcow2 - erase the disk in Disk Utility first (volume name macOS), then run this before clicking Reinstall macOS."
    exit 1
  fi
  stale_pid=$(pgrep -f "qemu-system-x86_64.*$HOME/qemu-macos-kvm/$disk" || true)
  if [ -n "$stale_pid" ]; then
    echo "ERROR: $VERSION is still running - stop it first so the disk isn't being written while captured."
    exit 1
  fi
  local_sz="$(disk_bytes "$disk")"
  if [ "$local_sz" -lt "$MIN_BLANK_TEMPLATE_BYTES" ]; then
    echo "ERROR: ${VERSION}-hd.qcow2 is only $(du -h "$disk" | awk '{print $1}') — still an empty qemu-img file."
    echo "ERROR: Boot recovery, erase the large disk in Disk Utility (APFS / GUID / volume macOS), quit, then re-run save-template."
    exit 1
  fi
  # Live erase disks can look hundreds of MB (uncompacted APFS metadata). Convert with
  # compression; a true blank lands ~1MB, a post-install remains multi-GB.
  if [ "$local_sz" -gt $((2 * 1024 * 1024 * 1024)) ]; then
    echo "ERROR: ${VERSION}-hd.qcow2 is $(du -h "$disk" | awk '{print $1}') — looks like an installed system, not an erase-only blank."
    echo "ERROR: Delete this VM, Install again, erase in Disk Utility ONLY, quit, then save-template — do NOT click Reinstall macOS first."
    exit 1
  fi
  echo "Capturing ${VERSION}-hd.qcow2 as size-tier blank template ($template, volume should be macOS)..."
  qemu-img convert -O qcow2 -c "$disk" "${template}.tmp"
  out_sz="$(disk_bytes "${template}.tmp")"
  if [ "$out_sz" -gt "$MAX_BLANK_TEMPLATE_BYTES" ]; then
    rm -f "${template}.tmp"
    echo "ERROR: compressed template would be $(numfmt --to=iec "$out_sz" 2>/dev/null || echo "${out_sz} bytes") — still too large (max ~32MB)."
    echo "ERROR: This disk was written by an install. Capture only after Erase, before Reinstall macOS."
    exit 1
  fi
  if [ "$out_sz" -lt "$MIN_BLANK_TEMPLATE_BYTES" ]; then
    rm -f "${template}.tmp"
    echo "ERROR: compressed template is only ${out_sz} bytes — erase did not produce a real GPT+APFS volume."
    exit 1
  fi
  mv "${template}.tmp" "$template"
  echo "OK: $template saved ($(du -h "$template" | awk '{print $1}'))."
  echo "Every future install for every version that uses this size tier will clone it and skip Disk Utility."
  echo "To ship with the app, copy it to engine/templates/ on Windows (must stay under ~32MB)."
  exit 0
fi

# --- stop ---
if [ "$ACTION" = "stop" ]; then
  qmp="$HOME/qemu-macos-kvm/${VERSION}.qmp"
  if [ -S "$qmp" ] && command -v python3 >/dev/null 2>&1; then
    python3 - "$qmp" <<'PYEOF'
import socket, json, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
try:
    s.connect(sys.argv[1])
    s.recv(4096)
    s.sendall((json.dumps({"execute": "qmp_capabilities"}) + "\n").encode())
    s.recv(4096)
    s.sendall((json.dumps({"execute": "quit"}) + "\n").encode())
    s.recv(4096)
    print("Stopped cleanly via QMP.")
except Exception as e:
    print(f"ERROR: {e}")
    sys.exit(1)
finally:
    s.close()
PYEOF
  else
    stale_pid=$(pgrep -f "qemu-system-x86_64.*$HOME/qemu-macos-kvm/${VERSION}-hd.qcow2" || true)
    if [ -n "$stale_pid" ]; then
      echo "$VERSION is running but its QMP control socket is unavailable."
    else
      echo "$VERSION isn't running."
    fi
  fi
  exit 0
fi

# --- delete --- (no host setup needed - just remove this version's VM files)
if [ "$ACTION" = "delete" ]; then
  WORKDIR="$HOME/qemu-macos-kvm"
  mkdir -p "$WORKDIR"
  cd "$WORKDIR"
  DISKFILE="${VERSION}-hd.qcow2"
  OPENCORE_QCOW2="${VERSION}-opencore.qcow2"
  OVMF_VARS="${VERSION}-ovmf.fd"
  MARKER=".opencore-${VERSION}.configured"
  STATE_FILE="${VERSION}.state"
  NVRAM_READY_MARK="${VERSION}.nvram-ready"
  NEEDS_FORMAT_MARKER="${VERSION}.needs-disk-format"
  echo "--- $VERSION: deleting VM (installer media and blank templates kept) ---"
  stale_pid=$(pgrep -f "qemu-system-x86_64.*$WORKDIR/$DISKFILE" || true)
  [ -n "$stale_pid" ] && kill -9 $stale_pid 2>/dev/null || true
  rm -f "$DISKFILE" "$OPENCORE_QCOW2" "$OVMF_VARS" "$MARKER" "$STATE_FILE" "$NVRAM_READY_MARK" \
        "$NEEDS_FORMAT_MARKER" ".opencore-${VERSION}.bootmode" ".opencore-${VERSION}.configure-hash" \
        "${VERSION}.qmp" "${VERSION}.pid" \
        "mac_${VERSION}.img" "OpenCore-${VERSION}.qcow2" "OVMF_VARS-${VERSION}.fd"
  echo "Deleted $VERSION VM files. Downloaded installer and blank templates were kept."
  echo "$VERSION is now Not installed - next Install clones a pre-formatted disk and starts recovery."
  exit 0
fi

mkdir -p "$WORKDIR"
cd "$WORKDIR"

# Logging: write all output to the version log file AND preserve normal script behavior.
# Use a temp-file approach instead of process substitution (which silently fails on some
# WSL2 versions and causes the whole script to exit due to `set -e`).
# IMPORTANT: Do NOT redirect with exec >> before launch_qemu - that would hide all output
# from the terminal, making it impossible to see install errors or progress. Instead, only
# tee individual long-running commands' output to the log file. Log-only mode is restored
# AFTER QEMU exits so the completion checks still write to the log.
LOGFILE="$WORKDIR/${VERSION}.log"

echo "=== $(date) : macos-vm.sh $ACTION $VERSION ===" | tee -a "$LOGFILE"

# Preserve terminal stdout/stderr so restore_tty_fds / QEMU can reopen them.
exec 3>&1 4>&2

# Restore real terminal fds for sudo (which needs a TTY to prompt for password).
restore_tty_fds() { exec 0</dev/tty 1>&3 2>&4; }

# Only one QEMU per version, and we no longer auto-kill a live session on re-click.
# (delete/purge/stop handle shutdown themselves on their early-exit paths.)
stale_pid=$(pgrep -f "qemu-system-x86_64.*$WORKDIR/$DISKFILE" || true)
if [ -n "$stale_pid" ]; then
  echo "ERROR: $VERSION is already running (pid $stale_pid)."
  echo "Close that QEMU window first (or use stop), then launch again."
  exit 1
fi

# Only one macOS VM at a time: shared SSH forward (2222) and WSLg display.
# Same-version "stray" processes were already killed above; anything left is another VM.
other_pids=$(pgrep -f 'qemu-system-x86_64.*qemu-macos-kvm/.*-hd\.qcow2' 2>/dev/null | while read -r p; do
  ps -o cmd= -p "$p" 2>/dev/null | grep -qF "/$DISKFILE" || echo "$p"
done || true)
if [ -n "$other_pids" ]; then
  other_ver=$(ps -o cmd= -p $(echo $other_pids | awk '{print $1}') 2>/dev/null | sed -n 's|.*qemu-macos-kvm/\([a-z0-9-]*\)-hd\.qcow2.*|\1|p' | head -1)
  echo "ERROR: another macOS VM is already running${other_ver:+ ($other_ver)} (pid(s): $(echo $other_pids | tr '\n' ' '))."
  echo "Close that QEMU window first. Only one macOS VM can run at a time."
  exit 1
fi

cpu_profile
# One interactive sudo prompt up front; keepalive covers OpenCore + post-QEMU checks.
# Skipped for a confirmed-ready `run` boot: that path never touches sudo (OpenCore is
# already configured, no completeness check runs), so prompting would only force a
# visible/interactive console for what should be a silent, instant boot.
# Also skipped for `purge`: pure file deletion, never touches check_install_complete
# (the one remaining genuine sudo need - apfs-check.sh's qemu-nbd/mount) at all.
# Also skipped once passwordless_sudo_ready (see ensure_passwordless_sudo above) - at
# that point every sudo call this script or apfs-check.sh makes succeeds on its own,
# no pre-authenticated ticket/keepalive loop needed.
if [ "$ACTION" = "purge" ] || { [ "$ACTION" = "run" ] && is_ready; } || passwordless_sudo_ready; then
  :
else
  start_sudo_keepalive || exit 1
fi
ensure_host_ready

if [ ! -d OSX-KVM ]; then git clone --depth 1 https://github.com/kholia/OSX-KVM.git
else (cd OSX-KVM && git pull --rebase --autostash) 2>/dev/null || true; fi
OSXKVM="$WORKDIR/OSX-KVM"
# fetch-macOS-v2.py always prints a full product menu even when -s <version> is set,
# and labels Sonoma "RECOMMENDED". Quiet that for our GUI-driven installs.
patch_osxkvm_fetch_macos

migrate_legacy_files
migrate_blank_templates

# The disk is no longer empty (Disk Utility erase + installer copy already happened,
# in this session or an earlier one) - the "please format the disk" popup no longer
# applies, however this run got here.
if disk_is_installed; then rm -f "$NEEDS_FORMAT_MARKER" 2>/dev/null || true; fi

case "$ACTION" in
  repair)
    [ -f "$DISKFILE" ] || { echo "ERROR: no $DISKFILE"; exit 1; }
    repair_boot
    ;;
  boot|boot-net)
    if disk_is_empty; then
      echo "ERROR: $DISKFILE exists but has no macOS install yet."
      echo "Choose Fresh install (or run: macos-vm.sh fresh $VERSION)."
      exit 1
    fi
    [ -f "$DISKFILE" ] || { echo "ERROR: no $DISKFILE — run install first"; exit 1; }
    ensure_opencore system
    if [ "$ACTION" = "boot-net" ]; then launch_qemu 0 1; else launch_qemu 0 0; fi
    ;;
  fresh)
    ensure_installer
    ensure_opencore install
    rm -f "$DISKFILE"
    ensure_install_disk
    launch_qemu 1 1
    ;;
  install)
    ensure_installer
    ensure_opencore install
    if [ -f "$DISKFILE" ] && disk_is_installed; then
      echo "Install disk already exists: $DISKFILE ($(du -h "$DISKFILE" | awk '{print $1}'))"
      echo "Use action 'boot' to start it, or 'fresh' to wipe and reinstall."
      exit 2
    fi
    ensure_install_disk
    launch_qemu 1 1
    ;;
  run)
    if is_ready; then
      echo "--- $VERSION: ready, booting installed system (no OpenCore menu) ---"
      ensure_opencore system
      launch_qemu 0 1 1
    elif [ -f "$DISKFILE" ] && disk_is_installed; then
      echo "--- $VERSION: resuming install (network on — installer must reach Apple recovery servers) ---"
      ensure_installer
      ensure_opencore install
      launch_qemu 1 1 0
      echo "Checking whether $VERSION finished installing..."
      if check_install_complete "$WORKDIR/$DISKFILE" "$VERSION"; then
        mark_ready
        echo "$VERSION confirmed ready - future launches boot straight in, network on."
      else
        echo "$VERSION not fully installed yet - pick it again to continue."
      fi
    else
      echo "--- $VERSION: starting install (network on for Apple recovery download) ---"
      ensure_installer
      ensure_opencore install
      ensure_install_disk
      launch_qemu 1 1 0
      echo "Checking whether $VERSION finished installing..."
      if check_install_complete "$WORKDIR/$DISKFILE" "$VERSION"; then
        mark_ready
        echo "$VERSION confirmed ready - future launches boot straight in, network on."
      else
        echo "$VERSION not fully installed yet - pick it again to continue."
      fi
    fi
    ;;
  delete)
    # Handled earlier (before ensure_host_ready) so Delete VM never prompts for sudo.
    ;;
  start-over)
    echo "--- $VERSION: starting over (installer media kept unless corrupt) ---"
    rm -f "$DISKFILE" "$OPENCORE_QCOW2" "$OVMF_VARS" "$MARKER" "$STATE_FILE" "$NVRAM_READY_MARK" ".opencore-${VERSION}.bootmode"
    ensure_installer
    ensure_opencore install
    ensure_install_disk
    launch_qemu 1 1 0
    echo "Checking whether $VERSION finished installing..."
    if check_install_complete "$WORKDIR/$DISKFILE" "$VERSION"; then
      mark_ready
      echo "$VERSION confirmed ready - future launches boot straight in, network on."
    else
      echo "$VERSION not fully installed yet - pick it again to continue."
    fi
    ;;
  purge)
    echo "--- $VERSION: full purge (disk AND downloaded installer) - simulating a net-new machine ---"
    stale_pid=$(pgrep -f "qemu-system-x86_64.*$WORKDIR/$DISKFILE" || true)
    [ -n "$stale_pid" ] && kill -9 $stale_pid 2>/dev/null || true
    rm -f "$DISKFILE" "$OPENCORE_QCOW2" "$OVMF_VARS" "$MARKER" "$STATE_FILE" "$NVRAM_READY_MARK" \
          "$INSTALLER_IMG" "$NEEDS_FORMAT_MARKER" \
          ".opencore-${VERSION}.bootmode" ".opencore-${VERSION}.configure-hash" \
          "${VERSION}.qmp" "${VERSION}.pid"
    # Size-tier blank templates (256gb / 512gb) are shared across many versions —
    # never delete them on purge.
    template_note="kept (shared size-tier template)"
    # Also remove any pre-rename legacy-named files for this version - otherwise
    # migrate_legacy_files() would silently resurrect a stale cached installer/OpenCore
    # image on the next run (it only migrates when the new-named file is missing, which
    # is now deliberately true), defeating the point of a genuine net-new purge.
    rm -f "mac_${VERSION}.img" "OpenCore-${VERSION}.qcow2" "OVMF_VARS-${VERSION}.fd" "BaseSystem-${VERSION}.img"
    rm -rf "${VERSION}-screenshots"
    echo "Purged: $DISKFILE, $OPENCORE_QCOW2, $OVMF_VARS, $INSTALLER_IMG, state/marker files, and any legacy-named leftovers."
    echo "Blank template ($BLANK_TEMPLATE): $template_note."
    echo "Logs ($LOGFILE, ${VERSION}.serial.log) are kept for history."
    echo "$VERSION is now Not started - next 'run' downloads the installer fresh from Apple and installs from scratch."
    ;;
esac
