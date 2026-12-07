#!/usr/bin/env python3
"""Build pinned LGPL libsbc locally. No system installation."""
import hashlib
import platform
import os
from pathlib import Path
import subprocess
import tarfile
import urllib.request

root = Path(__file__).resolve().parents[3]
out = root / "build/bluetooth/sbc"
out.mkdir(parents=True, exist_ok=True)
archive = out / "sbc-2.1.tar.xz"
if not archive.exists():
    with urllib.request.urlopen("https://www.kernel.org/pub/linux/bluetooth/sbc-2.1.tar.xz", timeout=45) as response:
        archive.write_bytes(response.read())
if hashlib.sha256(archive.read_bytes()).hexdigest() != "426633cabd7c798236443516dfa8335b47e004b0ef37ff107e0c7ead3299fcc2":
    raise ValueError("Pinned libsbc checksum mismatch")
source = out / "sbc-2.1"
if not source.exists():
    with tarfile.open(archive) as tar:
        for member in tar.getmembers():
            if Path(member.name).is_absolute() or ".." in Path(member.name).parts:
                raise ValueError("Unexpected source path")
        tar.extractall(out, members=[m for m in tar.getmembers() if m.isfile() or m.isdir()])
arch = os.environ.get("GLASSLINK_BLUETOOTH_ARCH", platform.machine())
sources = ["sbc.c", "sbc_primitives.c"]
flags = ["-Wno-ignored-attributes"] # Upstream's GNU structure-alignment spelling.
if arch == "x86_64":
    sources += ["sbc_primitives_mmx.c", "sbc_primitives_sse.c"]
elif arch == "arm64":
    # Upstream NEON assembly uses ARM32 registers. Use its portable C path on M1.
    flags += ["-U__ARM_NEON__"]
else:
    raise ValueError("This diagnostic supports Intel Macs and Apple Silicon")
objects = []
for name in sources:
    obj = out / (name + ".o")
    subprocess.run(["clang", "-arch", arch, "-O2", "-mmacosx-version-min=13.0", "-D__BYTE_ORDER=__BYTE_ORDER__",
                    "-D__LITTLE_ENDIAN=__ORDER_LITTLE_ENDIAN__", "-D__BIG_ENDIAN=__ORDER_BIG_ENDIAN__",
                    *flags, "-I" + str(source / "sbc"), "-c", str(source / "sbc" / name), "-o", str(obj)], check=True)
    objects.append(str(obj))
(out / "libsbc.a").unlink(missing_ok=True)
subprocess.run(["ar", "rcs", str(out / "libsbc.a"), *objects], check=True)
print("Built libsbc 2.1 with upstream source and license retained in", source)
