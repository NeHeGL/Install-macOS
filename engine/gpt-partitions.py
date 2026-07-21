#!/usr/bin/env python3
"""Print each GPT partition's byte offset, one per line, in table order.

Used to target mtools (mcopy/mlabel) at a partition via its "@@offset" image
syntax, without ever loop-mounting the disk - no root required.
"""
import struct
import sys

RAW = sys.argv[1]

with open(RAW, "rb") as f:
    header = f.read(1024 * 1024)

if header[512:520] != b"EFI PART":
    print("ERROR: no GPT signature", file=sys.stderr)
    sys.exit(1)

entries_lba = struct.unpack_from("<Q", header, 512 + 72)[0]
num = struct.unpack_from("<I", header, 512 + 80)[0]
esize = struct.unpack_from("<I", header, 512 + 84)[0]

for i in range(num):
    off = entries_lba * 512 + i * esize
    ent = header[off : off + esize]
    if len(ent) < 48:
        break
    first = struct.unpack_from("<Q", ent, 32)[0]
    if first == 0:
        continue
    print(first * 512)
