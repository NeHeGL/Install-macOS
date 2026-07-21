#!/usr/bin/env python3
"""Patch OpenCore Misc.Boot inside an OpenCore.qcow2 ESP without sudo."""
import plistlib
import struct
import subprocess
import sys
import tempfile
import uuid
from pathlib import Path

QCOW2 = Path(sys.argv[1])
ESP_TYPE = uuid.UUID("C12A7328-F81F-11D2-BA4B-00A0C93EC93B")


def gpt_esp_range(disk: bytes):
    if disk[512:520] != b"EFI PART":
        raise RuntimeError("No GPT")
    entries_lba = struct.unpack_from("<Q", disk, 512 + 72)[0]
    num = struct.unpack_from("<I", disk, 512 + 80)[0]
    esize = struct.unpack_from("<I", disk, 512 + 84)[0]
    for i in range(num):
        off = entries_lba * 512 + i * esize
        ent = disk[off : off + esize]
        if len(ent) < 48:
            break
        type_guid = uuid.UUID(bytes_le=bytes(ent[0:16]))
        first = struct.unpack_from("<Q", ent, 32)[0]
        last = struct.unpack_from("<Q", ent, 40)[0]
        if type_guid == ESP_TYPE and first:
            return first * 512, (last + 1) * 512
    raise RuntimeError("ESP not found")


def fat_geometry(fat: memoryview):
    bps = struct.unpack_from("<H", fat, 11)[0]
    spc = fat[13]
    reserved = struct.unpack_from("<H", fat, 14)[0]
    nfats = fat[16]
    root_ents = struct.unpack_from("<H", fat, 17)[0]
    spf16 = struct.unpack_from("<H", fat, 22)[0]
    if spf16 == 0:
        spf = struct.unpack_from("<I", fat, 36)[0]
        root_cluster = struct.unpack_from("<I", fat, 44)[0]
        fat_start = reserved * bps
        data_start = fat_start + nfats * spf * bps
        return {
            "kind": 32,
            "bps": bps,
            "spc": spc,
            "fat_start": fat_start,
            "data_start": data_start,
            "root_cluster": root_cluster,
        }
    root_secs = (root_ents * 32 + bps - 1) // bps
    fat_start = reserved * bps
    root_start = fat_start + nfats * spf16 * bps
    data_start = root_start + root_secs * bps
    return {
        "kind": 16,
        "bps": bps,
        "spc": spc,
        "fat_start": fat_start,
        "data_start": data_start,
        "root_start": root_start,
        "root_secs": root_secs,
    }


def cluster_off(geo, cluster):
    return geo["data_start"] + (cluster - 2) * geo["spc"] * geo["bps"]


def next_cluster(img, geo, cluster):
    if geo["kind"] == 16:
        return struct.unpack_from("<H", img, geo["fat_start"] + cluster * 2)[0]
    return struct.unpack_from("<I", img, geo["fat_start"] + cluster * 4)[0] & 0x0FFFFFFF


def eof(geo, c):
    return c >= (0xFFF8 if geo["kind"] == 16 else 0x0FFFFFF8)


def read_chain(img, geo, start, size):
    out = bytearray()
    c = start
    clusz = geo["spc"] * geo["bps"]
    n = 0
    while c >= 2 and not eof(geo, c) and len(out) < size:
        off = cluster_off(geo, c)
        out.extend(img[off : off + clusz])
        c = next_cluster(img, geo, c)
        n += 1
        if n > 100000:
            raise RuntimeError("FAT loop")
    return bytes(out[:size])


def write_chain(img, geo, start, data):
    c = start
    i = 0
    clusz = geo["spc"] * geo["bps"]
    while c >= 2 and not eof(geo, c) and i < len(data):
        off = cluster_off(geo, c)
        piece = data[i : i + clusz]
        img[off : off + len(piece)] = piece
        if len(piece) < clusz:
            img[off + len(piece) : off + clusz] = b"\x00" * (clusz - len(piece))
        i += len(piece)
        c = next_cluster(img, geo, c)
    if i < len(data):
        raise RuntimeError(f"plist too large for allocated clusters ({len(data)} bytes)")


def parse_dir(buf: bytes):
    entries = []
    lfn = []
    for pos in range(0, len(buf), 32):
        ent = buf[pos : pos + 32]
        if len(ent) < 32 or ent[0] == 0x00:
            break
        if ent[0] == 0xE5:
            lfn = []
            continue
        attr = ent[11]
        if attr == 0x0F:
            order = ent[0]
            chunk = (ent[1:11] + ent[14:26] + ent[28:32]).decode("utf-16-le", "ignore")
            lfn.append((order, chunk))
            continue
        if lfn:
            name = "".join(c for _, c in sorted(lfn, key=lambda x: x[0] & 0x3F)).split("\x00")[0]
        else:
            n = bytes(ent[0:8]).decode("ascii", "ignore").rstrip(" ")
            e = bytes(ent[8:11]).decode("ascii", "ignore").rstrip(" ")
            name = f"{n}.{e}" if e else n
        lfn = []
        cluster = struct.unpack_from("<H", ent, 26)[0] | (struct.unpack_from("<H", ent, 20)[0] << 16)
        size = struct.unpack_from("<I", ent, 28)[0]
        entries.append(
            {
                "name": name,
                "attr": attr,
                "cluster": cluster & 0x0FFFFFFF,
                "size": size,
                "dir_index": pos,
            }
        )
    return entries


def list_dir(img, geo, cluster=None):
    clusz = geo["spc"] * geo["bps"]
    if cluster is None:
        if geo["kind"] == 16:
            return parse_dir(bytes(img[geo["root_start"] : geo["root_start"] + geo["root_secs"] * geo["bps"]])), None
        cluster = geo["root_cluster"]
    data = read_chain(img, geo, cluster, clusz * 64)
    return parse_dir(data), cluster


def find_named(entries, name):
    for e in entries:
        if e["name"].lower() == name.lower():
            return e
    return None


def find_config(img, geo):
    root, _ = list_dir(img, geo, None)
    efi = find_named(root, "EFI")
    if not efi:
        raise RuntimeError(f"EFI missing {[e['name'] for e in root[:20]]}")
    efi_ents, _ = list_dir(img, geo, efi["cluster"])
    oc = find_named(efi_ents, "OC")
    if not oc:
        raise RuntimeError(f"OC missing {[e['name'] for e in efi_ents[:20]]}")
    oc_ents, oc_cluster = list_dir(img, geo, oc["cluster"])
    cfg = find_named(oc_ents, "config.plist") or find_named(oc_ents, "CONFIG.PLI")
    if not cfg:
        raise RuntimeError(f"config missing {[e['name'] for e in oc_ents[:40]]}")
    cfg["parent_cluster"] = oc_cluster
    return cfg


def patch_boot(data: bytes) -> bytes:
    end = data.find(b"</plist>")
    if end > 0:
        data = data[: end + 8]
    plist = plistlib.loads(data)
    boot = plist.setdefault("Misc", {}).setdefault("Boot", {})
    boot["ShowPicker"] = False
    boot["Timeout"] = 0
    boot["HideAuxiliary"] = True
    # "HideSelf" is NOT a real OpenCore schema key for this build (confirmed via
    # its own serial log: "OCS: No schema for HideSelf at 4 index, context
    # <Boot>!") - setting it is silently ignored. Actively removed (not just
    # left unset) so a stale value from before this fix doesn't linger.
    boot.pop("HideSelf", None)
    boot["PollAppleHotKeys"] = False
    # Prevent OpenCore from registering itself as UEFI Boot0000 ("OPENCORE"),
    # which fails as an OS target and forces the picker even with ShowPicker=False.
    boot["LauncherOption"] = "Disabled"
    if "LauncherPath" in boot:
        boot["LauncherPath"] = "Default"
    if boot.get("PickerMode") == "External":
        boot["PickerMode"] = "Builtin"
    debug = plist.setdefault("Misc", {}).setdefault("Debug", {})
    debug["DisableWatchDog"] = True
    sec = plist.setdefault("Misc", {}).setdefault("Security", {})
    sec["AllowSetDefault"] = True
    sec["Vault"] = "Optional"
    return plistlib.dumps(plist, fmt=plistlib.FMT_XML)


def apply(qcow2: Path):
    with tempfile.TemporaryDirectory() as td:
        raw = Path(td) / "disk.raw"
        subprocess.check_call(["qemu-img", "convert", "-f", "qcow2", "-O", "raw", str(qcow2), str(raw)])
        disk = bytearray(raw.read_bytes())
        start, end = gpt_esp_range(disk)
        esp = bytearray(disk[start:end])
        geo = fat_geometry(memoryview(esp))
        cfg = find_config(esp, geo)
        old = read_chain(esp, geo, cfg["cluster"], max(cfg["size"], 64))
        new = patch_boot(old)
        write_chain(esp, geo, cfg["cluster"], new)
        # Update directory size for config.plist
        parent = cfg["parent_cluster"]
        clusz = geo["spc"] * geo["bps"]
        dir_blob = bytearray(read_chain(esp, geo, parent, clusz * 64))
        struct.pack_into("<I", dir_blob, cfg["dir_index"] + 28, len(new))
        write_chain(esp, geo, parent, bytes(dir_blob))
        disk[start:end] = esp
        raw.write_bytes(disk)
        out = Path(td) / "out.qcow2"
        subprocess.check_call(["qemu-img", "convert", "-f", "raw", "-O", "qcow2", str(raw), str(out)])
        import shutil

        shutil.copy2(out, qcow2)

    # verify
    with tempfile.TemporaryDirectory() as td:
        raw = Path(td) / "disk.raw"
        subprocess.check_call(["qemu-img", "convert", "-f", "qcow2", "-O", "raw", str(qcow2), str(raw)])
        disk = raw.read_bytes()
        start, end = gpt_esp_range(disk)
        esp = bytearray(disk[start:end])
        geo = fat_geometry(memoryview(esp))
        cfg = find_config(esp, geo)
        data = read_chain(esp, geo, cfg["cluster"], cfg["size"])
        endp = data.find(b"</plist>")
        if endp > 0:
            data = data[: endp + 8]
        boot = plistlib.loads(data)["Misc"]["Boot"]
        ok = (
            boot.get("ShowPicker") is False
            and boot.get("Timeout") == 0
            and boot.get("LauncherOption") == "Disabled"
        )
        print(
            f"{'OK' if ok else 'FAIL'} {qcow2.name}: ShowPicker={boot.get('ShowPicker')} "
            f"Timeout={boot.get('Timeout')} "
            f"HideAuxiliary={boot.get('HideAuxiliary')} "
            f"LauncherOption={boot.get('LauncherOption')}"
        )
        if not ok:
            sys.exit(1)


if __name__ == "__main__":
    apply(QCOW2)
