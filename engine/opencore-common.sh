#!/bin/bash
# Shared OpenCore image patching (sourced by setup/repair scripts).
#
# Edits config.plist directly inside the FAT partition via mtools (mcopy/
# mlabel) instead of loop-mounting the image - no root/sudo required for any
# of this. mtools operates on the raw image file with an "@@byte-offset"
# selector, found via gpt-partitions.py, and correctly grows the FAT cluster
# chain when the rewritten plist is larger than the original (validated by
# hand against a real OpenCore image: byte-identical round trips through
# growth, mlabel, and raw<->qcow2 conversion).

configure_opencore_image() {
  local qcow2="$1"
  local version="$2"
  local script_dir="$3"
  local boot_mode="${4:-install}"
  local workdir raw part1 part2 config
  workdir=$(mktemp -d)
  raw="$workdir/oc.raw"
  qemu-img convert -f qcow2 -O raw "$qcow2" "$raw"

  local parts
  parts=$(python3 "$script_dir/gpt-partitions.py" "$raw")
  part1=$(echo "$parts" | sed -n '1p')
  part2=$(echo "$parts" | sed -n '2p')
  if [ -z "$part1" ]; then
    echo "ERROR: no GPT partitions found in $qcow2"
    rm -rf "$workdir"
    exit 1
  fi

  config="$workdir/config.plist"
  if ! mcopy -n -i "${raw}@@${part1}" "::EFI/OC/config.plist" "$config" 2>/dev/null; then
    echo "ERROR: EFI/OC/config.plist not found on $qcow2 - unexpected OpenCore ESP layout."
    rm -rf "$workdir"
    exit 1
  fi

  python3 "$script_dir/opencore-configure.py" "$version" "$config" "$boot_mode"
  mcopy -n -o -i "${raw}@@${part1}" "$config" "::EFI/OC/config.plist"
  mlabel -i "${raw}@@${part1}" ::OPENCORE
  if [ -n "$part2" ]; then
    mlabel -i "${raw}@@${part2}" ::OC-DATA 2>/dev/null || true
  fi

  # Lilu 1.7+ is required for RestrictEvents on Sequoia/Tahoe. OSX-KVM ships Lilu
  # 1.6.x which refuses newer Darwin and silently skips plugins — memory alert stays.
  # IMPORTANT: do NOT mcopy -s a whole .kext onto an existing dest — mtools nests
  # Lilu.kext/Lilu.kext and OpenCore keeps loading the old outer binary. Overwrite
  # Info.plist + executable in place instead.
  # RestrictEvents blocks MemorySlotNotification only when SMBIOS is MacPro7,1.
  # Credit / guide: Dortania OpenCore Post-Install — Fixing MacPro7,1 Memory Errors
  # https://dortania.github.io/OpenCore-Post-Install/universal/memory.html
  # (preferred fix: RestrictEvents from https://github.com/acidanthera/RestrictEvents)
  if [ "$version" = "sequoia" ] || [ "$version" = "tahoe" ]; then
    local lilu_kext="$HOME/qemu-macos-kvm/Lilu.kext"
    local rev_kext="$HOME/qemu-macos-kvm/RestrictEvents.kext"
    if [ -f "$lilu_kext/Contents/MacOS/Lilu" ]; then
      if mcopy -n -o -i "${raw}@@${part1}" "$lilu_kext/Contents/Info.plist" "::EFI/OC/Kexts/Lilu.kext/Contents/Info.plist" 2>/dev/null \
        && mcopy -n -o -i "${raw}@@${part1}" "$lilu_kext/Contents/MacOS/Lilu" "::EFI/OC/Kexts/Lilu.kext/Contents/MacOS/Lilu" 2>/dev/null; then
        echo "  Updated Lilu.kext on OpenCore ESP (in-place)"
      else
        echo "  WARN: failed to update Lilu.kext in-place"
      fi
      # Clean up accidental nested copy from older injectors
      if command -v mdeltree >/dev/null 2>&1; then
        mdeltree -i "${raw}@@${part1}" ::EFI/OC/Kexts/Lilu.kext/Lilu.kext 2>/dev/null || true
      fi
    else
      echo "  WARN: $lilu_kext missing — RestrictEvents may not load on Sequoia"
    fi
    if [ -f "$rev_kext/Contents/MacOS/RestrictEvents" ]; then
      if mdir -i "${raw}@@${part1}" ::EFI/OC/Kexts/RestrictEvents.kext >/dev/null 2>&1; then
        mcopy -n -o -i "${raw}@@${part1}" "$rev_kext/Contents/Info.plist" "::EFI/OC/Kexts/RestrictEvents.kext/Contents/Info.plist" 2>/dev/null || true
        mcopy -n -o -i "${raw}@@${part1}" "$rev_kext/Contents/MacOS/RestrictEvents" "::EFI/OC/Kexts/RestrictEvents.kext/Contents/MacOS/RestrictEvents" 2>/dev/null || true
        echo "  Updated RestrictEvents.kext on OpenCore ESP (in-place)"
      else
        mcopy -s -n -o -i "${raw}@@${part1}" "$rev_kext" "::EFI/OC/Kexts/RestrictEvents.kext" 2>/dev/null \
          && echo "  Injected RestrictEvents.kext into OpenCore ESP" \
          || echo "  WARN: failed to inject RestrictEvents.kext"
      fi
    else
      echo "  WARN: $rev_kext missing — memory warning may persist (run download once)"
    fi
  fi

  # Hide the OPENCORE self boot entry from the picker (OpenCore 0.8.8+).
  # Without this, the menu is "1. OPENCORE / 2. Base System / 3. Installer" and
  # a single Down+Enter wrongly picks recovery mid-install. "Disabled" makes
  # OpenCore omit entries that have this file next to the bootloader.
  printf 'Disabled' > "$workdir/contentVisibility"
  mcopy -n -o -i "${raw}@@${part1}" "$workdir/contentVisibility" "::EFI/BOOT/.contentVisibility" 2>/dev/null || true
  mcopy -n -o -i "${raw}@@${part1}" "$workdir/contentVisibility" "::EFI/OC/.contentVisibility" 2>/dev/null || true
  echo "  .contentVisibility=Disabled (hide OPENCORE self-entry from picker)"

  qemu-img convert -f raw -O qcow2 "$raw" "$qcow2.new"
  mv "$qcow2.new" "$qcow2"
  rm -rf "$workdir"
}
