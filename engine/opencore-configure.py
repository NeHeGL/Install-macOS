#!/usr/bin/env python3
"""Apply minimal version-specific OpenCore patches.

Only touches keys that exist in the OSX-KVM OpenCore build's schema.
Heavy invented quirks / Vault=Strict / removed slide quirks previously broke Ventura.
"""
import os
import plistlib
import sys

VERSION = sys.argv[1]
CONFIG = sys.argv[2]
# Host-selected phase: "install" (recovery/installer attached) or "system" (installed HD only).
BOOT_MODE = sys.argv[3] if len(sys.argv) > 3 else "install"
if BOOT_MODE not in ("install", "system"):
    print(f"ERROR: boot mode must be install|system, got {BOOT_MODE!r}")
    sys.exit(1)

print(f"=== Patching OpenCore config for: {VERSION} (boot={BOOT_MODE}) ===")

with open(CONFIG, "rb") as f:
    data = plistlib.load(f)

# --- NVRAM boot-args (additive; keep whatever OSX-KVM already set) ---
nvram = data.setdefault("NVRAM", {}).setdefault("Add", {})
guid = "7C436110-AB2A-4BBB-A880-FE41995C9F82"
entry = nvram.setdefault(guid, {})
boot_args = [p for p in str(entry.get("boot-args", "")).split() if p]


def add_arg(token):
    if token not in boot_args:
        boot_args.append(token)


def replace_arg_prefix(prefix, token):
    """Replace any boot-arg starting with prefix= (e.g. revpatch=) with token."""
    global boot_args
    boot_args = [p for p in boot_args if not p.startswith(prefix)]
    add_arg(token)


add_arg("-v")
add_arg("keepsyms=1")

if VERSION in ("high-sierra", "mojave", "catalina"):
    add_arg("-lilucpu=plug")
elif VERSION in ("big-sur", "monterey", "ventura", "sonoma", "sequoia", "tahoe"):
    add_arg("agdpmod=pikera")
    if VERSION in ("monterey", "ventura", "sonoma", "sequoia", "tahoe"):
        add_arg("-no_compat_check")
        # Required for Skylake-guest recovery under nested KVM (host CPU vendor doesn't
        # matter here — this is XNU vs. the QEMU/KVM nested-virt stack, discovered on an
        # AMD host but not vendor-specific) — without it Base System often floods
        # vm_shared_region_start_address() and hangs at "Loading FileSet KC(s)".
        # RestrictEvents: revblock only kills MemorySlotNotification when SMBIOS is
        # MacPro7,1 (see RestrictEvents.cpp). revpatch= replaces default "auto", so keep
        # pci alongside sbvmm. Lilu must be Sequoia-capable (1.7+) or the kext never loads.
        # Dortania: https://dortania.github.io/OpenCore-Post-Install/universal/memory.html
        replace_arg_prefix("revpatch=", "revpatch=sbvmm,pci")
        replace_arg_prefix("revblock=", "revblock=pci")
        # Nested KVM: inflate spinlock/TLB timeouts (Nicholas Sherlock / thenickdude).
        # Applied for every host vendor — nested-virt timing jitter isn't AMD-specific,
        # and a longer timeout is harmless on hardware that never needed it.
        add_arg("tlbto_us=0")
        add_arg("vti=9")
        # VirtualSMC/Apple docs: disable SMC watchdog to avoid reboot panics when
        # isa-applesmc rejects writes (SMCWDT::setWatchdogTimer kSMCBadCommand) —
        # seen on Sequoia/Tahoe Base System mid-install shutdown under nested KVM.
        add_arg("watchdog=0")
        # Do NOT use -crypt_force_avx / -lilubetaall here: with Skylake+AVX2 the Intel
        # cryptex path is correct, and forcing CryptexFixup was in the panic stackshot.

entry["boot-args"] = " ".join(boot_args)

# High Sierra recovery still exists, but Apple's HTTPS software-update catalog cert is
# expired. Force the HTTP catalog so "recovery server could not be contacted" does not
# block Reinstall macOS. Mojave+ does not need this.
if VERSION == "high-sierra":
    hs_catalog = (
        "http://swscan.apple.com/content/catalogs/others/"
        "index-10.13-10.12-10.11-10.10-10.9-mountainlion-lion-snowleopard-leopard.merged-1.sucatalog"
    )
    entry["IASUCatalogURL"] = hs_catalog
    nvram_delete = data.setdefault("NVRAM", {}).setdefault("Delete", {})
    delete_entry = nvram_delete.setdefault(guid, [])
    if "IASUCatalogURL" not in delete_entry:
        delete_entry.append("IASUCatalogURL")
    print(f"  NVRAM IASUCatalogURL=http://swscan.apple.com/... (High Sierra SSL workaround)")

# --- Boot policy (host chooses install vs system; never show a menu) ---
# Both modes: ShowPicker=False, Timeout=0 so the user never has to pick an entry.
# The *smart* part is which disks the launcher attaches:
#   install → recovery/installer media attached; OpenCore auto-boots that path
#            (and later stages blessed onto the HD by macOS itself)
#   system  → installer detached; OpenCore auto-boots the installed volume only
#
# LauncherOption must be Disabled. When Full/Short, OpenCore registers itself in
# UEFI NVRAM as Boot0000 ("OPENCORE"). That entry is not a bootable OS, so the
# auto-boot fails and OpenCore falls back to the picker — exactly the stuck menu
# with "> 1. OPENCORE" / "2. mac-hd".
boot = data.setdefault("Misc", {}).setdefault("Boot", {})
boot["ShowPicker"] = False
boot["Timeout"] = 0
# NOTE: "HideSelf" is NOT a real OpenCore schema key (confirmed via this exact
# OpenCore build's own serial log: "OCS: No schema for HideSelf at 4 index,
# context <Boot>!") - silently ignored every time, never actually did anything.
# Do not re-add it without verifying against this build's real schema first.
# Actively removed (not just left unset) so a stale value from a config written
# before this fix doesn't linger and keep triggering the same schema warning.
boot.pop("HideSelf", None)
boot["HideAuxiliary"] = True
boot["PollAppleHotKeys"] = False
if "TakeoffDelay" in boot:
    boot["TakeoffDelay"] = 0
if boot.get("PickerMode") == "External":
    boot["PickerMode"] = "Builtin"
boot["LauncherOption"] = "Disabled"
if "LauncherPath" in boot:
    boot["LauncherPath"] = "Default"

debug = data.setdefault("Misc", {}).setdefault("Debug", {})
debug["DisableWatchDog"] = True

if BOOT_MODE == "system":
    print("  Boot: SYSTEM — auto-boot installed macOS (no menu, installer media not attached)")
else:
    print("  Boot: INSTALL — auto-boot recovery/installer (no menu; macOS blesses later stages)")
print(
    f"  Boot flags: ShowPicker=False Timeout=0 HideAuxiliary=True "
    f"LauncherOption=Disabled PickerMode={boot.get('PickerMode')}"
)

# --- Security: never Vault=Strict (needs vault files OSX-KVM does not ship) ---
security = data.setdefault("Misc", {}).setdefault("Security", {})
security.pop("PasswordPolicy", None)
security["AllowSetDefault"] = True
if VERSION in ("high-sierra", "mojave", "catalina"):
    security["DmgLoading"] = "Any"
else:
    security["DmgLoading"] = security.get("DmgLoading") or "Signed"
security["SecureBootModel"] = "Disabled"
security["Vault"] = "Optional"
print(f"  Security: DmgLoading={security['DmgLoading']}, Vault=Optional")

# --- Kernel.Quirks: only keys present in current OSX-KVM OpenCore schema ---
# ProvideCustomSlide / EnableSafeModeSlide were REMOVED upstream — setting them
# causes OCS errors and can stall boot.
kernel = data.setdefault("Kernel", {})
quirks = kernel.setdefault("Quirks", {})
for dead in (
    "ProvideCustomSlide", "EnableSafeModeSlide", "EnableWriteUnprotector",
    "AddAdvInfo", "AppleXcpmExtraBg", "AppleXcpmForceBg", "ConnectUSB",
    "EnableKernelChunking", "EnableVectorEncodeur", "ForceBooterSignature",
    "ForceExitBootServices", "ForceOuterPointer", "ForcePenumerate64",
    "IncreaseBBagSize", "NativeAppleImageCapable", "NativeAppleImageCapableWorkAround",
    "PutInVarsRoData", "SwapLockRox", "UEFIForwarder",
):
    quirks.pop(dead, None)

if "ThirdPartyDrives" in quirks:
    quirks["ThirdPartyDrives"] = True
if "XhciPortLimit" in quirks:
    quirks["XhciPortLimit"] = VERSION not in ("high-sierra", "mojave", "catalina")

# AppleIntelMCEReporter page-faults ~20s into Ventura/Sonoma Base System under nested
# KVM (serial: Kernel Extensions in backtrace → com.apple.driver.AppleIntelMCEReporter).
# Confirmed on an AMD host; not disabled conditionally on host vendor because QEMU/KVM
# emulates the same (absent/partial) MCE MSR set for this guest CPU model regardless of
# which physical CPU is underneath - there's no reason to expect a real Intel host to
# fare differently, and disabling this kext is harmless if it turns out not to be needed.
# Two complementary fixes:
# 1) Kernel.Block by CFBundleIdentifier (OpenCore blocks by ID, not filesystem path)
# 2) Fix OSX-KVM's wrong BundlePath AppleMCEReporterDisabler → MCEReporterDisabler
if VERSION in ("monterey", "ventura", "sonoma", "sequoia", "tahoe"):
    kblock = kernel.setdefault("Block", [])
    mce_id = "com.apple.driver.AppleIntelMCEReporter"
    mce_block = None
    for b in kblock:
        if isinstance(b, dict) and b.get("Identifier") == mce_id:
            mce_block = b
            break
    if mce_block is None:
        mce_block = {
            "Arch": "Any",
            "Comment": "AppleIntelMCEReporter panics under nested KVM",
            "Enabled": True,
            "Identifier": mce_id,
            "MaxKernel": "",
            "MinKernel": "21.0.0",
            "Strategy": "Disable",
        }
        kblock.append(mce_block)
    else:
        mce_block["Enabled"] = True
        mce_block["Strategy"] = mce_block.get("Strategy") or "Disable"
    print(f"  Kernel.Block {mce_id} — Enabled=True")

    kadd = kernel.setdefault("Add", [])
    mce_entry = None
    for k in kadd:
        if isinstance(k, dict) and k.get("BundlePath") in (
            "AppleMCEReporterDisabler.kext",
            "MCEReporterDisabler.kext",
        ):
            mce_entry = k
            break
    if mce_entry is None:
        mce_entry = {
            "Arch": "Any",
            "BundlePath": "MCEReporterDisabler.kext",
            "Comment": "Disable AppleIntelMCEReporter under nested KVM",
            "Enabled": True,
            "ExecutablePath": "",
            "MaxKernel": "",
            "MinKernel": "21.0.0",
            "PlistPath": "Contents/Info.plist",
        }
        kadd.append(mce_entry)
    else:
        mce_entry["BundlePath"] = "MCEReporterDisabler.kext"
        mce_entry["Enabled"] = True
    print("  MCEReporterDisabler.kext path fixed — Enabled=True")

# --- Do not invent UEFI Drivers; strip prior bad injections only ---
uefi = data.setdefault("UEFI", {})
drivers = uefi.setdefault("Drivers", [])
known_bad_paths = {
    "ApfsDriverLoader.efi", "apfs.hdb", "FSInject.efi", "HfsDxe.efi",
    "XhciDriver.efi", "ResetNvVarStub.efi",
}
cleaned = []
for d in drivers:
    if isinstance(d, dict):
        d.pop("Critical", None)
        if d.get("Path") in known_bad_paths:
            print(f"  Removed injected driver: {d.get('Path')}")
            continue
    cleaned.append(d)
uefi["Drivers"] = cleaned

# --- SMBIOS product name only (leave MLB/ROM/serial from OSX-KVM) ---
generic = data.setdefault("PlatformInfo", {}).setdefault("Generic", {})
generic.pop("SystemVersion", None)

smbios_map = {
    "high-sierra": "iMac17,1",
    "mojave": "iMac18,3",
    "catalina": "iMac19,1",
    "big-sur": "iMac20,1",
    "monterey": "iMacPro1,1",
    "ventura": "iMacPro1,1",
    "sonoma": "iMacPro1,1",
    # MacPro7,1 is required for RestrictEvents to block MemorySlotNotification
    # (hard-coded model check in RestrictEvents.cpp). Pair with Lilu 1.7+ and
    # a full 12-slot CustomMemory map. See Dortania Post-Install memory guide:
    # https://dortania.github.io/OpenCore-Post-Install/universal/memory.html
    "sequoia": "MacPro7,1",
    "tahoe": "MacPro7,1",
}
if VERSION in smbios_map:
    generic["SystemProductName"] = smbios_map[VERSION]
print(f"  SMBIOS: {generic.get('SystemProductName')}")
print(f"  boot-args: {entry['boot-args']}")

# MacPro7,1: fill all 12 DIMM slots (Dortania memory guide). Empty slots = Manufacturer
# "NO DIMM" with Size=1 and Speed=1. MaxCapacity is platform max (1.5TB for Mac Pro 2019).
# https://dortania.github.io/OpenCore-Post-Install/universal/memory.html
if VERSION in ("sequoia", "tahoe"):
    try:
        ram_gb = int(os.environ.get("MACVM_RAM_GB", "16"))
    except ValueError:
        ram_gb = 16
    if ram_gb < 4:
        ram_gb = 4
    populated = 4
    size_mb = (ram_gb * 1024) // populated
    platform = data.setdefault("PlatformInfo", {})
    platform["CustomMemory"] = True
    devices = []
    for i in range(12):
        loc = f"DIMM{i + 1}"
        if i < populated:
            devices.append({
                "AssetTag": "",
                "BankLocator": "",
                "DeviceLocator": loc,
                "Manufacturer": "Samsung",
                "PartNumber": "M391A1K43BB1-CRC",
                "SerialNumber": f"{0x1000 + i:08X}",
                "Size": size_mb,
                "Speed": 2666,
            })
        else:
            devices.append({
                "AssetTag": "",
                "BankLocator": "",
                "DeviceLocator": loc,
                "Manufacturer": "NO DIMM",
                "PartNumber": "NO DIMM",
                "SerialNumber": "NO DIMM",
                "Size": 1,
                "Speed": 1,
            })
    platform["Memory"] = {
        "DataWidth": 64,
        "ErrorCorrection": 3,
        "FormFactor": 9,
        # Real MacPro7,1 max is 1.5TB — avoids "more than maximum supported memory"
        # which appeared when MaxCapacity was set too low / misread.
        "MaxCapacity": 1649267441664,
        "TotalWidth": 64,
        "Type": 26,
        "TypeDetail": 128,
        "Devices": devices,
    }
    print(f"  CustomMemory: {populated}x{size_mb}MB + {12 - populated}xNO DIMM (MacPro7,1, {ram_gb}G)")

# RestrictEvents: on MacPro7,1, revblock=pci blocks MemorySlotNotification.
# Also provides sbvmm (Software Update) on all modern guests. Kext + Lilu 1.7+
# are injected onto the ESP by opencore-common.sh.
if VERSION in ("monterey", "ventura", "sonoma", "sequoia", "tahoe"):
    kadd = kernel.setdefault("Add", [])
    rev = None
    for k in kadd:
        if isinstance(k, dict) and k.get("BundlePath") == "RestrictEvents.kext":
            rev = k
            break
    if rev is None:
        rev = {
            "Arch": "x86_64",
            "BundlePath": "RestrictEvents.kext",
            "Comment": "MacPro7,1 memory alert block + VMM sbvmm",
            "Enabled": True,
            "ExecutablePath": "Contents/MacOS/RestrictEvents",
            "MaxKernel": "",
            "MinKernel": "",
            "PlistPath": "Contents/Info.plist",
        }
        kadd.append(rev)
        print("  RestrictEvents.kext added — Enabled=True")
    else:
        rev["Enabled"] = True
        print("  RestrictEvents.kext — Enabled=True")

# --- CryptexFixup: only needed when the guest CPU lacks AVX2. We run Ventura/Sonoma
# as Skylake+AVX2, and forcing the kext (via -crypt_force_avx) panics ~20s into Base
# System under AMD+WSL2. Keep the entry but disable it for those versions.
if VERSION in ("monterey", "ventura", "sonoma", "sequoia", "tahoe"):
    kadd = kernel.setdefault("Add", [])
    found = False
    for k in kadd:
        if isinstance(k, dict) and k.get("BundlePath") == "CryptexFixup.kext":
            k["Enabled"] = False
            found = True
            print("  CryptexFixup.kext present — Enabled=False (AVX2 guest; avoid force-patch panic)")
    if not found:
        print("  CryptexFixup.kext not in config (ok with AVX2 Skylake)")

# Prefer SecureBootScheme quirks off in VMs (stock OSX-KVM sets True).
if "ForceSecureBootScheme" in quirks:
    quirks["ForceSecureBootScheme"] = False
    print("  Kernel.Quirks.ForceSecureBootScheme=False")

with open(CONFIG, "wb") as f:
    plistlib.dump(data, f)

print(f"=== OpenCore patched for {VERSION} ===")
