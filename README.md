# Run macOS on Windows

Double-click **`Install-macOS.cmd`**. This is the only user-facing launcher.

<p align="center">
  <img src="app_image.jpg" alt="Install macOS launcher screenshot" width="100%">
</p>

*The launcher showing every supported macOS version, all downloaded, installed, and Ready to boot.*

Most guides for running macOS on non-Apple hardware assume you already have
recovery media, point you at a paid or pre-built image, or leave you to walk
through the install yourself. Native Windows QEMU and Hyper-V also can't
reliably give a macOS guest hardware acceleration - the actual reason those
setups feel broken or unusably slow. This project does the whole thing for
you instead:

- **Downloads and builds Apple's install media itself**, straight from
  Apple's own servers - no third-party image, nothing to buy.
- **Creates a correctly pre-formatted, macOS-labeled virtual disk** per
  version automatically - most releases need zero manual Disk Utility steps.
- **Applies per-version hardware, CPU, and OpenCore settings already known to
  boot that specific macOS release** (see the table below) instead of leaving
  you to guess at SMBIOS/CPU-model/boot-arg combinations yourself.
- **Runs macOS under WSL 2 + KVM**, giving the guest hardware-accelerated
  virtualization - something native Windows QEMU, VMware, VirtualBox, and
  Hyper-V/WHPX do not reliably provide for a macOS guest.

Select a macOS release in the launcher and the primary button performs the
next required step automatically - download, disk creation, install, or boot.

## What's New

### v2.0.0

- Release notes can now be added when a release is made. No changes to the launcher itself.

## What the launcher handles

- Verifies that WSL 2 and Ubuntu are available.
- Enables nested virtualization in `.wslconfig`.
- Verifies KVM and installs QEMU dependencies when first needed.
- Shows every supported macOS version and its current state.
- Downloads Apple recovery media once per version.
- Creates a separate virtual disk, OpenCore image, and UEFI state per version.
- Starts a new installation, resumes an unfinished one, or boots a ready system.
- Detects completed installations and marks them **Ready** in green.

The list separates three useful facts:

- **Installer** — whether Apple recovery media has been downloaded.
- **Virtual disk** — whether the persistent macOS disk exists.
- **Status** — Not installed, Disk prepared, Installing, or Ready.

## First-time setup

Windows may request administrator approval to enable WSL. A restart is required
after Windows enables the necessary features.

Ubuntu's first launch asks you to create a Linux username and password. This is
the only Ubuntu step that cannot be automated. The very first VM start on a
machine may also show one `sudo` password prompt in a console window. That one
prompt covers two one-time, fresh-machine-only steps: installing QEMU/mtools
and adding you to the `kvm` group, and installing a narrowly-scoped NOPASSWD
sudoers rule (`qemu-nbd`, `mount`, `umount`, `blkid`, `blockdev`, `modprobe`,
and `apfs-fuse` only) so the Ready-detection disk check described under
Automatic workarounds can keep running without prompting again. Once WSL
reports `KVM/QEMU: Ready`, no further interactive prompt appears — OpenCore's
config is edited directly inside its FAT partition via `mtools`, not by
loop-mounting it, and needs no root at all; the disk check's own `sudo` calls
still run on every launch, but succeed silently against that NOPASSWD rule.
`Install-macOS.cmd` itself never leaves a console window open either way — it
launches the GUI and exits immediately, rather than sitting open for the whole
session.

## Installing macOS

1. Select a version.
2. Click **Install** (or **Start macOS** / **Continue Install** when shown).
3. Progress is written to `~/qemu-macos-kvm/{version}.log` inside Ubuntu. A
   console window appears during first-time host setup and during every
   Install/Continue Install run (recovery UI and Reinstall are more
   failure-prone than a Ready boot, so it's shown deliberately). A Ready
   system boots fully hidden, aside from the GUI and the VM's own display
   window.
4. The launcher chooses the boot phase from the selected version's state:
   - **Not installed** — downloads recovery media if needed, clones a
     pre-formatted blank disk from `engine/templates/` (`256gb_disk_template.qcow2`
     or `512gb_disk_template.qcow2` by version tier; volume name **macOS**;
     qcow2 sparse — a few MB on disk until the installer writes),
     attaches recovery, and auto-boots the install path. No Disk Utility erase.
   - **Installing** — keeps recovery attached and preserves installer NVRAM so
     Apple's blessed recovery, installer, and disk stages can continue.
   - **Ready** — detaches recovery, resets stale install-era UEFI boot entries,
     and auto-boots only the installed macOS disk.
   OpenCore's picker is disabled in every phase; users should not have to choose
   `OPENCORE`, recovery, or the macOS disk.
5. Leave the VM open. Required installer reboots continue automatically through
   OpenCore. Use **Continue Install** only if QEMU itself was stopped or closed.
6. When macOS reaches Setup Assistant, finish the usual Apple first-run steps.

The only interactive host prompt is the one-time, fresh-machine `sudo`
password described above. In-guest Setup Assistant remains manual.

**Delete VM** removes that version's disk, OpenCore, and progress. The
downloaded installer and shared blank templates are kept so a later Install is
faster. Prefer shutting down from inside macOS rather than force-stopping the VM.

Never erase **OpenCore Media** or the small installer/recovery disk if you ever
land in Disk Utility for troubleshooting. Modern versions use NVMe and may
initially display the large disk as **QEMU NVMe Ctrl Media**; this is expected.

## Version-specific startup profiles

The primary button behaves the same for every release, but the engine uses
different virtual hardware and workarounds for each macOS generation:

| Releases            | Startup profile and automatic workarounds                                            |
| ------------------- | ------------------------------------------------------------------------------------ |
| High Sierra, Mojave | Penryn CPU, SATA system disk, EHCI keyboard/tablet, VMXNET3 network                  |
|                     | Expected to land on APFS (same as every other version)                               |
| Catalina            | Penryn CPU, EHCI input, VMXNET3 network                                              |
|                     | NVMe system disk to avoid IDE/APFS TRIM stalls                                       |
| Big Sur             | Penryn CPU, NVMe system disk, VMXNET3 network                                        |
|                     | XHCI input plus an extra EHCI controller; ready detection needs the modern kernel KC |
| Monterey            | Skylake CPU with AVX2, NVMe system disk, XHCI input, VirtIO network                  |
|                     | Penryn hangs Monterey recovery under AMD nested KVM; shares AMD/KVM fixes below      |
| Ventura, Sonoma     | Skylake CPU with AVX2, NVMe system disk, XHCI input, VirtIO network                  |
|                     | Blocks AppleIntelMCEReporter and disables CryptexFixup (guest exposes AVX2)          |
| Sequoia, Tahoe      | Skylake CPU with AVX2, NVMe system disk, XHCI input, VirtIO network                  |
|                     | Same AMD/KVM fixes, plus MacPro7,1 memory-alert fix (Lilu 1.7+, RestrictEvents)      |

Resource defaults are also version-specific:

| Releases             | Disk   | RAM   | vCPUs |
| -------------------- | -----: | ----: | ----: |
| High Sierra, Mojave  | 256 GB | 10 GB |     6 |
| Catalina, Big Sur    | 256 GB | 14 GB |     8 |
| Monterey             | 256 GB | 16 GB |     8 |
| Ventura, Sonoma      | 512 GB | 16 GB |     4 |
| Sequoia, Tahoe       | 512 GB | 16 GB |     8 |

These numbers are what testing was actually done against (AMD Ryzen 9 7950X,
64 GB RAM) - real install failures at lower values are why each one is what
it is. The launcher never hands out more than that automatically, and on a
well-resourced machine it uses these exact numbers unchanged. On a smaller
machine, it detects that up front and halves both RAM and CPU cores for the
VM instead of using the full validated numbers - you'll see a warning in the
launcher naming the exact version and by how much, since a reduced-spec
install may be slower or less reliable than what was actually tested. Disk
size is never reduced (qcow2 is sparse, so a smaller nominal cap wouldn't
free up any real space anyway).

All releases use software GTK display output (`gl=off`) under WSLg. Enabling
QEMU GTK OpenGL has caused MESA/ZINK/libEGL failures on this host.

## Automatic workarounds

- **OpenCore picker:** `ShowPicker=False`, `Timeout=0`, `HideAuxiliary=True`, and
  `LauncherOption=Disabled`. Disabling `LauncherOption` prevents OpenCore from
  registering a stale UEFI entry named `OPENCORE`, which otherwise becomes the
  default and forces the picker. Ready boots start with clean UEFI variables.
- **No interactive `sudo` past first-time setup:** `config.plist` is read and
  rewritten directly inside OpenCore's FAT partition with `mtools`
  (`mcopy`/`mlabel`), addressed by GPT byte offset — never by loop-mounting
  the image, and never needs root at all. Confirming a Ready install
  (`check_install_complete` in `apfs-check.sh`) does still call `sudo` on every
  launch, to mount the disk read-only via `qemu-nbd` — but only against the
  narrowly-scoped NOPASSWD rule installed during first-time setup (see
  First-time setup above), so it never prompts. A Ready boot runs fully hidden
  with nothing to type or watch; Install/Continue Install still shows a
  console window on purpose (see Installing macOS above), not because `sudo`
  needs a password.
- **Installer reboots:** install-mode QEMU stays running across guest reboots so
  Apple's staged installer can continue. A Ready VM uses installed-disk-only
  mode and does not attach recovery media. Mid-install OpenCore may still show
  a text picker; a QMP key helper re-sends the right choice after **every**
  guest reboot (Base System when the disk is still blank; **macOS Installer**
  once the disk has real data). A one-shot helper used to miss later reboots,
  which booted recovery and then nested-panicked on shutdown (Sequoia/Tahoe).
  If you still land on a panic screen, Stop and **Continue Install** — that
  starts a fresh QEMU with the helper aimed at Installer.
- **Network:** recovery media contains the recovery environment, not the full
  macOS payload, so every installation needs network access to Apple's servers.
  The GUI's Ready launch enables network after installation is confirmed.
- **Disk safety:** recovery and OpenCore media are attached separately from the
  persistent system disk. Installer media uses a QEMU snapshot overlay so the
  cached image is not modified by the guest.
- **Ready detection:** the system disk is inspected read-only via `apfs-fuse`.
  Every disk, including High Sierra/Mojave, is expected to land on APFS -
  blank templates are always APFS, and the one-time manual Disk Utility erase
  step (before a template exists) explicitly instructs APFS too. A kernel
  `hfsplus`-mount fallback exists in `apfs-check.sh` for a disk that ends up
  HFS+ anyway, but it isn't reliable on this project's own WSL2 kernel (ships
  no `hfsplus` module) - always format as APFS if you ever see a manual erase
  step. Big Sur and newer must contain both `SystemVersion.plist` and
  `BootKernelExtensions.kc`.
- **Modern AMD/KVM guests:** Monterey through Tahoe block
  `AppleIntelMCEReporter`, correct the `MCEReporterDisabler.kext` path, expose
  Skylake/AVX2 CPU features, and avoid the Cryptex force-patch panic.
- **USB:** High Sierra through Catalina use EHCI because XHCI input can be dead
  in recovery. Newer releases use XHCI; Big Sur alone also receives an extra
  EHCI controller for installer compatibility.
- **APFS/TRIM:** Catalina and newer use NVMe with discard enabled to avoid the
  IDE TRIM error/stall seen during APFS operations.
- **Sequoia/Tahoe “Memory Modules Misconfigured”:** those guests use SMBIOS
  `MacPro7,1` so RestrictEvents can block Apple’s `MemorySlotNotification`
  (the block is hard-coded to that model). OpenCore is also given a full
  12-slot CustomMemory map, and Lilu is refreshed in-place to **1.7+** on the
  ESP — OSX-KVM’s older Lilu (1.6.x) does not load plugins on Sequoia/Tahoe, so
  RestrictEvents never ran and the alert kept returning. Do not `mcopy -s` a
  whole `.kext` over an existing one (mtools nests `Lilu.kext/Lilu.kext` and
  OpenCore keeps the old binary). Guide and recommended approach:
  [Fixing MacPro7,1 Memory Errors](https://dortania.github.io/OpenCore-Post-Install/universal/memory.html)
  (Dortania OpenCore Post-Install), which credits
  [RestrictEvents](https://github.com/acidanthera/RestrictEvents) from Acidanthera.

### High Sierra recovery limitation

High Sierra recovery often shows **"The recovery server could not be contacted"**
because Apple's HTTPS software-update catalog certificate expired. The launcher
injects Apple's HTTP catalog URL into High Sierra's OpenCore NVRAM automatically.

If the installer still fails after that workaround, Apple may have blocked or
removed the High Sierra payload for that session. Prefer Mojave or newer when
possible.

## Start, Stop, Start Over, and Full Purge

- **Install / Continue Install / Start macOS** changes automatically based on
  the selected version's state.
- **Stop** ends a running ready VM through QEMU's control socket.
- **Start Over** permanently erases that version's virtual disk and installation
  progress. Downloaded recovery media is retained (fast — no re-download).
- **Full Purge** permanently erases everything for that version, including the
  downloaded recovery media itself. Use this to simulate a genuinely net-new
  machine (e.g. to re-verify a version's install process from an untouched
  state). The next Install re-downloads from Apple from scratch.
- **Repair Display** fixes the known WSLg glitch where a VM window shows a
  blank/"Copy" placeholder instead of live video (see Troubleshooting below).
  It stops any running VMs cleanly, then restarts the WSL 2 VM.
- **Refresh** reloads installer, disk, and readiness information.

Each macOS version is isolated. Installing or resetting one version does not
modify another.

## Project layout

The root is intentionally small:

- `Install-macOS.cmd` — double-click entry point.
- `engine/` — internal PowerShell/Linux/QEMU implementation synced into WSL automatically.

Normal users only need `Install-macOS.cmd`. The files under `engine/` are separate
because Windows PowerShell, Linux shell, and OpenCore plist editing require
different runtimes; they are implementation details, not separate launchers.

VM files live in `~/qemu-macos-kvm/` inside Ubuntu (from Windows:
`\\wsl$\Ubuntu\home\<user>\qemu-macos-kvm\`). Nothing macOS-related is stored
under `/mnt/c/...` or anywhere on the Windows filesystem directly — this
sidesteps 9p/path-with-spaces performance and reliability issues.

- `{version}-installer.img` — cached Apple recovery image (2–3 GB; deleted only
  by Full Purge).
- `{version}-hd.qcow2` — persistent macOS disk (deleted by Start Over or Full
  Purge). Size is version-tiered (256 GB for High Sierra–Monterey, 512 GB for
  Ventura–Tahoe) but qcow2 is sparse — actual host disk usage tracks real data
  written, not the nominal size.
- `{version}-opencore.qcow2` — version-specific OpenCore boot image.
- `{version}-ovmf.fd` — version-specific UEFI (NVRAM) variables.
- `{version}.state` — contains `ready` after installation is confirmed via a
  real read-only APFS inspection (not a disk-size guess).
- `{version}.log` — full run history for that version (every launch, ever).
  Always the first place to look if something goes wrong — the GUI itself
  shows almost nothing on screen by design.
- `{version}.serial.log` — the guest's own serial/boot console output.
- `{version}-screenshots/` — only present if a run was launched with
  `MACVM_SCREENSHOTS=1` (see Advanced/diagnostic use below); periodic PNG
  captures of the VM's display, useful for reviewing an install after the fact
  without having to watch it live.
- `OSX-KVM/` — a shared clone of [kholia/OSX-KVM](https://github.com/kholia/OSX-KVM)
  (OpenCore + OVMF firmware source), updated automatically, not version-specific.
- `apfs-fuse/` — built once from [sgan81/apfs-fuse](https://github.com/sgan81/apfs-fuse),
  used read-only to confirm an install actually completed.

### Advanced/diagnostic use

`macos-vm.sh` has more actions than the GUI exposes, useful when debugging
from a WSL shell directly (`wsl -d Ubuntu`, then
`~/macos-vm-scripts/macos-vm.sh <action> <version>`):

- `screenshot <version>` — save one PNG of the current display via QMP, whether
  or not the VM window is visible/focused.
- `save-template <version>` — after erasing the disk in Disk Utility (Format:
  APFS, Scheme: GUID Partition Map, volume name **macOS**), but *before*
  clicking Reinstall macOS, run this to capture that erased disk as the
  size-tier template (`256gb_disk_template.qcow2` for High Sierra through
  Monterey, `512gb_disk_template.qcow2` for Ventura through Tahoe, both under
  `engine/templates/`). Every later install for every version in that size
  tier clones the template (a near-instant sparse qcow2 overlay) instead of
  creating a raw empty disk. A real blank capture is ~1–2 MB; the command
  rejects an empty `qemu-img create` stub (~200 KB, not a real erase) and
  rejects a post-install capture (often many GB — Disk Utility's Erase does
  not shrink an already-written qcow2). Shared templates are kept across
  delete/purge.
- `MACVM_SCREENSHOTS=1 ~/macos-vm-scripts/macos-vm.sh run <version>` — auto-save
  a PNG every 15 seconds (`MACVM_SCREENSHOT_INTERVAL` to change) for the life of
  that run — a timelapse of an install without watching it live.
- `boot` / `boot-net` / `fresh` / `install` / `repair` — the individual steps
  `run` sequences automatically; only needed for manual troubleshooting.

## Troubleshooting

- **VM window shows "Copy"/a blank placeholder instead of live video.** This is
  a known WSLg display-transport glitch (its RDP-based compositor loses the
  connection to a GTK window, most often after the host has been asleep or a
  window has been open a long time) — not something this project's guest
  configuration controls. Click **Repair Display** in the launcher: it stops
  any running VMs cleanly, restarts the WSL 2 VM, and clears the glitch. A
  plain `wsl --shutdown` from PowerShell does the same thing manually. Running
  several macOS VMs at once is supported (they're independent QEMU processes)
  but multiplies how many windows share that one compositor, so it's the first
  thing worth reducing if this happens often.
- Installation requires several reboots, which normally continue automatically.
  If QEMU was stopped or closed, reopen the launcher and click **Continue Install**;
  it does not erase progress.
- If an OpenCore menu appears on a Ready system and lists `OPENCORE`, stop that
  VM and start it again through the launcher. The launcher reapplies the
  picker-off policy and clears stale UEFI boot order without changing the macOS
  disk. Do not select or erase `OPENCORE`.
- The first boot can take 10–20 minutes.
- If a VM window closes, inspect `~/qemu-macos-kvm/{version}.log`.
- Use **Stop** rather than closing a ready VM's window when possible.
- If automatic completion detection is unavailable, the VM remains labeled
  Installing but can still be started normally.
- **“Memory Modules Misconfigured” on Sequoia/Tahoe:** expected with
  `MacPro7,1` unless RestrictEvents is actually loaded. Repair that version
  from the launcher (or `macos-vm.sh repair sequoia|tahoe`) so Lilu 1.7+ and
  RestrictEvents are on the OpenCore ESP. Background and legacy CustomMemory
  mapping:
  [Dortania — Fixing MacPro7,1 Memory Errors](https://dortania.github.io/OpenCore-Post-Install/universal/memory.html).
- **Kernel panic mid-install (Base System / SMCWDT / “Nested panic”):** usually
  the installer rebooted into **macOS Base System** (recovery) instead of
  **macOS Installer**. Close QEMU and click **Continue Install** — do not
  Start Over. Prefer Installer at any OpenCore menu. The launcher now re-sends
  picker keys after every guest reboot and sets `watchdog=0` on Monterey
  through Tahoe to reduce SMC watchdog panics during recovery shutdown.

## Credits

This project builds on work from the broader Hackintosh/OpenCore-on-QEMU
community. In particular:

- [kholia/OSX-KVM](https://github.com/kholia/OSX-KVM) — the OpenCore + OVMF
  firmware base and Apple-recovery-fetch tooling this project clones and
  automates around.
- [sgan81/apfs-fuse](https://github.com/sgan81/apfs-fuse) — built once and
  used read-only to confirm an install actually completed (Ready detection).
- [Dortania's OpenCore Post-Install guide](https://dortania.github.io/OpenCore-Post-Install/universal/memory.html)
  — the reference for the Sequoia/Tahoe "Memory Modules Misconfigured" fix
  (MacPro7,1 CustomMemory + RestrictEvents).
- [Acidanthera/RestrictEvents](https://github.com/acidanthera/RestrictEvents)
  and [Acidanthera/Lilu](https://github.com/acidanthera/Lilu) — the kext and
  plugin-loader used to block the false memory-alert on modern SMBIOS models.
- [Nicholas Sherlock (thenickdude)](https://github.com/thenickdude) — guidance
  on the spinlock/TLB timeout boot-args (`tlbto_us`, `vti`) needed for stable
  macOS guests under nested KVM.

## Contributing

Tweaks and code improvements are welcome — the validated defaults above came
from testing on one machine, and the host-aware scaling that adapts them for
smaller machines is a first pass, not the last word. There's plenty of room
to make this more robust across different host configurations. Open an issue
or a PR.

## Legal note

Running macOS on non-Apple hardware may violate Apple's license agreement. Use
this project only where you are authorized to do so.

## Support

If you find this project useful, you can support my work on [Ko-fi](https://ko-fi.com/nehegl).

[![Support me on Ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/nehegl)
