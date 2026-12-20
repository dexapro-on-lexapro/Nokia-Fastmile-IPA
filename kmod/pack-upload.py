#!/usr/bin/env python3
"""Refresh the runtime digest and selected built uplink modules, leaving pumps intact."""
import argparse
import base64
import hashlib
from pathlib import Path

versions = {"r1": "5.4.265", "r3": "5.4.268", "r4": "5.4.281", "r7": "5.4.289"}
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("revisions", nargs="*", help="r1 r3 r4 r7 (omit for runtime only)")
args = parser.parse_args()
root = Path(__file__).resolve().parent
installer = root.parent / "install.sh"
data = installer.read_bytes()
payloads = {}
for rev in args.revisions:
    if rev not in versions:
        parser.error(f"unknown revision {rev}")
    module = (root / rev / "aod_ipaseq.ko").read_bytes()
    magic = f"vermagic={versions[rev]} preempt mod_unload ARMv7 p2v8 ".encode()
    if magic + b"\0" not in module or b"parmtype=mux_id:uint\0" not in module:
        raise SystemExit(f"build the {rev} uplink module first")
    start = data.index(b"\n", data.index(f"payload_upload_{rev}()".encode())) + 1
    end = data.index(b"AOD_PAYLOAD_EOF\n", start)
    data = data[:start] + base64.encodebytes(module) + data[end:]
    payloads[f"SUM_UPLOAD_{rev.upper()}=".encode()] = module
start = data.index(b"\n", data.index(b"payload_offload()")) + 1
payloads[b"SUM_OFFLOAD="] = data[start:data.index(b"AOD_PAYLOAD_EOF\n", start)]
for key, payload in payloads.items():
    pos = data.index(b"\n" + key) + 1 + len(key)
    digest = hashlib.sha256(payload).hexdigest().encode()
    data = data[:pos] + digest + data[data.index(b"\n", pos):]
installer.write_bytes(data)
