#!/usr/bin/env python3
"""Capture a PNG screenshot of a running QEMU VM via its QMP control socket.

Uses QMP's native `screendump` with format=png (supported since QEMU 7.1;
this project requires QEMU 10.x) - no image-conversion dependency needed.

Usage: screenshot.py <qmp-socket-path> <output-png-path>
Exit 0 on success, 1 if the VM/socket isn't available or QMP returned an error.
"""
import json
import socket
import sys


def main():
    if len(sys.argv) != 3:
        print("Usage: screenshot.py <qmp-socket-path> <output-png-path>", file=sys.stderr)
        return 1
    qmp_path, out_path = sys.argv[1], sys.argv[2]

    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(10)
    try:
        s.connect(qmp_path)
    except OSError as e:
        print(f"ERROR: cannot connect to {qmp_path}: {e}", file=sys.stderr)
        return 1

    try:
        s.recv(65536)  # greeting
        s.sendall((json.dumps({"execute": "qmp_capabilities"}) + "\n").encode())
        s.recv(65536)
        s.sendall((json.dumps({
            "execute": "screendump",
            "arguments": {"filename": out_path, "format": "png"},
        }) + "\n").encode())
        resp = s.recv(65536)
    finally:
        s.close()

    if b'"error"' in resp:
        print(f"ERROR: {resp.decode(errors='replace')}", file=sys.stderr)
        return 1
    print(f"OK: {out_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
