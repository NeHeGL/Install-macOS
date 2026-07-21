#!/bin/bash
# Best-effort install-complete detector (sourced by macos-vm.sh).
#
# Reads a version's main disk read-only from the host - via qemu-nbd (avoids a full
# raw conversion of a tens-of-GB qcow2) plus:
#   - apfs-fuse for APFS installs (Catalina+ and many High Sierra/Mojave installs)
#   - kernel hfsplus mount for High Sierra/Mojave disks formatted as HFS+
# Looks for files that only exist on a genuinely completed install:
# SystemVersion.plist, and for Big Sur+ also BootKernelExtensions.kc.
#
# Never treated as a hard requirement: any failure along the way (tool missing, build
# failed, nbd/mount error) just means "not confirmed ready yet," not a script error -
# the caller stays in the safe network-off resume path and can just try again later.

# $WORKDIR must already be set by the caller before sourcing this file - computed here
# at source time, so a wrong sourcing order silently produces a bogus path instead of a
# visible error (bit us once: reported "build failed" on every run despite a genuinely
# successful build, because $WORKDIR was still empty when this line ran).
if [ -z "$WORKDIR" ]; then
  echo "apfs-check.sh: \$WORKDIR must be set before sourcing this file" >&2
  exit 1
fi
APFS_FUSE_BIN="$WORKDIR/apfs-fuse/build/apfs-fuse"

build_apfs_fuse() {
  (
    set +e
    cd "$WORKDIR" || exit 1
    if [ ! -d apfs-fuse ]; then
      git clone --depth 1 https://github.com/sgan81/apfs-fuse.git || exit 1
    fi
    (cd apfs-fuse && git submodule update --init --recursive) >/dev/null 2>&1

    local needed=""
    command -v cmake >/dev/null 2>&1 || needed="$needed cmake build-essential"
    dpkg -s libfuse3-dev >/dev/null 2>&1 || needed="$needed libfuse3-dev"
    dpkg -s libbz2-dev >/dev/null 2>&1 || needed="$needed libbz2-dev"
    dpkg -s zlib1g-dev >/dev/null 2>&1 || needed="$needed zlib1g-dev"
    command -v partprobe >/dev/null 2>&1 || needed="$needed parted"
    if [ -n "$needed" ]; then
      echo "apfs-check: installing:$needed"
      sudo apt-get update -qq || exit 1
      sudo apt-get install -y $needed || exit 1
    fi

    # Upstream's PList.h/.cpp use uint8_t/uint32_t without including <cstdint> - harmless
    # on older toolchains that pull it in transitively, but a hard error on newer GCC
    # (confirmed against GCC 15.2). Idempotent - skips already-patched files.
    for f in apfs-fuse/ApfsLib/PList.h apfs-fuse/ApfsLib/PList.cpp; do
      grep -q "#include <cstdint>" "$f" 2>/dev/null || sed -i '1i #include <cstdint>' "$f"
    done

    mkdir -p apfs-fuse/build
    local buildlog="$WORKDIR/apfs-fuse-build.log"
    # Upstream's CMakeLists.txt declares a cmake_minimum_required below what modern
    # CMake still accepts without this override (confirmed needed against CMake 4.x).
    (cd apfs-fuse/build && cmake .. -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 && make -j"$(nproc)" apfs-fuse) >"$buildlog" 2>&1
    if [ ! -x "$APFS_FUSE_BIN" ]; then
      echo "apfs-check: build failed, see $buildlog"
      exit 1
    fi
  )
}

# check_install_complete <qcow2-path> <version>
# Returns 0 (success) if the disk looks like a genuinely finished install, 1 otherwise.
check_install_complete() {
  local diskfile="$1" version="$2"
  (
    set +e

    if [ ! -x "$APFS_FUSE_BIN" ]; then
      echo "apfs-check: building apfs-fuse (one-time, needs sudo)..."
      build_apfs_fuse || { echo "apfs-check: could not build apfs-fuse, skipping check"; exit 1; }
    fi

    sudo modprobe nbd max_part=16 2>/dev/null
    if [ ! -e /sys/module/nbd ]; then
      echo "apfs-check: nbd kernel module unavailable on this WSL kernel, skipping check"
      exit 1
    fi

    local nbd=""
    for i in 0 1 2 3 4 5 6 7; do
      local pidfile="/sys/class/block/nbd$i/pid"
      if [ ! -e "$pidfile" ] || [ -z "$(cat "$pidfile" 2>/dev/null)" ]; then
        nbd="/dev/nbd$i"
        break
      fi
    done
    if [ -z "$nbd" ]; then
      echo "apfs-check: no free nbd device, skipping check"
      exit 1
    fi

    # Always detach this nbd — even on early exit — so qcow2 write locks are not left
    # held (that made Continue Install fail with "Failed to get write lock").
    cleanup_nbd() {
      sudo -n umount "$WORKDIR/.apfs-check-mnt" 2>/dev/null || sudo umount "$WORKDIR/.apfs-check-mnt" 2>/dev/null || true
      if [ -n "$nbd" ]; then
        sudo -n qemu-nbd -d "$nbd" >/dev/null 2>&1 || sudo qemu-nbd -d "$nbd" >/dev/null 2>&1 || true
      fi
    }
    trap cleanup_nbd EXIT

    sudo qemu-nbd --read-only -c "$nbd" "$diskfile" || { echo "apfs-check: qemu-nbd attach failed, skipping check"; exit 1; }
    sleep 1
    sudo partprobe "$nbd" 2>/dev/null

    local apfs_part=""
    local hfs_part=""
    local hfs_size=0
    for p in "${nbd}"p*; do
      [ -e "$p" ] || continue
      local fstype
      fstype=$(sudo blkid -o value -s TYPE "$p" 2>/dev/null | tr '[:upper:]' '[:lower:]')
      if [ "$fstype" = "apfs" ] && [ -z "$apfs_part" ]; then
        apfs_part="$p"
      elif echo "$fstype" | grep -Eq 'hfs|hfsplus'; then
        # Prefer the large data volume over the tiny Apple_Boot slice.
        local psz
        psz=$(sudo blockdev --getsize64 "$p" 2>/dev/null || echo 0)
        if [ "$psz" -gt "$hfs_size" ] 2>/dev/null; then
          hfs_part="$p"
          hfs_size="$psz"
        fi
      fi
    done

    local mnt="$WORKDIR/.apfs-check-mnt"
    mkdir -p "$mnt"
    local found=1
    # Completeness markers differ by era:
    # - Big Sur+: BootKernelExtensions.kc (KC boot path; absence caused real OC Err(0xE))
    # - Catalina and older: no KernelCollections — SystemVersion.plist + kernel/frameworks
    local need_kc=1
    case "$version" in
      high-sierra|mojave|catalina) need_kc=0 ;;
    esac

    inspect_macos_root() {
      local root="$1"
      local sv="$root/System/Library/CoreServices/SystemVersion.plist"
      local kc="$root/System/Library/KernelCollections/BootKernelExtensions.kc"
      local kern="$root/System/Library/Kernels/kernel"
      if [ -f "$sv" ]; then
        if [ "$need_kc" = "0" ]; then
          if [ -f "$kern" ] || [ -d "$root/System/Library/Frameworks" ]; then
            return 0
          fi
        elif [ -f "$kc" ]; then
          return 0
        fi
      fi
      return 1
    }

    if [ -n "$apfs_part" ]; then
      # apfs-fuse mounts inode 1 as its FUSE root, which contains exactly two children:
      # the reserved "private-dir" (inode 3) and "root" (inode 2, the actual macOS
      # filesystem root). Real content is under mnt/root/System/... .
      for v in 0 1 2 3 4 5 6; do
        sudo umount "$mnt" 2>/dev/null
        sudo "$APFS_FUSE_BIN" -o allow_other,ro -v "$v" "$apfs_part" "$mnt" 2>/dev/null || break
        sleep 1
        if inspect_macos_root "$mnt/root"; then
          found=0
        fi
        sudo umount "$mnt" 2>/dev/null
        [ "$found" = "0" ] && break
      done
    elif [ -n "$hfs_part" ]; then
      # High Sierra often lands on HFS+ when Disk Utility uses Mac OS Extended.
      sudo modprobe hfsplus 2>/dev/null
      sudo umount "$mnt" 2>/dev/null
      if sudo mount -t hfsplus -o ro,force "$hfs_part" "$mnt" 2>/dev/null; then
        if inspect_macos_root "$mnt"; then
          found=0
          echo "apfs-check: $version - mounted HFS+ volume"
        fi
        sudo umount "$mnt" 2>/dev/null
      else
        echo "apfs-check: HFS+ partition present but mount failed"
      fi
    else
      echo "apfs-check: no APFS/HFS+ partition found yet, skipping check"
      exit 1
    fi

    # nbd detach via EXIT trap
    rmdir "$mnt" 2>/dev/null

    if [ "$found" = "0" ]; then
      if [ "$need_kc" = "0" ]; then
        echo "apfs-check: $version - found SystemVersion.plist (pre-Big Sur install complete)"
      else
        echo "apfs-check: $version - found SystemVersion.plist + BootKernelExtensions.kc"
      fi
    else
      echo "apfs-check: $version - not found yet"
    fi
    exit "$found"
  )
}
