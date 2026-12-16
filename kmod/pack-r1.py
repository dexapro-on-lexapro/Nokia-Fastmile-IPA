#!/usr/bin/env python3
"""Update the R1 uplink payload and runtime digest in the standalone installer."""
import base64
import hashlib
from pathlib import Path

root = Path(__file__).resolve().parent
module = (root / "r1/aod_ipaseq.ko").read_bytes()
if b"vermagic=5.4.265 " not in module or b"parmtype=mux_id:uint\0" not in module:
    raise SystemExit("build the R1 uplink module first")
installer = root.parent / "install.sh"
data = installer.read_bytes()
start = data.index(b"\n", data.index(b"payload_upload_r1()")) + 1
end = data.index(b"AOD_PAYLOAD_EOF\n", start)
data = data[:start] + base64.encodebytes(module) + data[end:]
start = data.index(b"\n", data.index(b"payload_offload()")) + 1
runtime = data[start:data.index(b"AOD_PAYLOAD_EOF\n", start)]
for key, payload in [(b"SUM_UPLOAD_R1=", module), (b"SUM_OFFLOAD=", runtime)]:
    pos = data.index(b"\n" + key) + 1 + len(key)
    digest = hashlib.sha256(payload).hexdigest().encode()
    data = data[:pos] + digest + data[data.index(b"\n", pos):]
installer.write_bytes(data)
