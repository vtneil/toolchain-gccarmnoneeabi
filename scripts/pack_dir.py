#!/usr/bin/env python3
"""Pack an installed toolchain directory as a PlatformIO package.

Reuses build.py's packer so xPack-repackaged and source-built packages
share one format.

    python3 scripts/pack_dir.py <install-dir> --system linux_x86_64 \
        --pkg-version 1.160200.0 --gcc-version 16.2.0 --description "..."
"""

from __future__ import annotations

import argparse
import importlib.util
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_spec = importlib.util.spec_from_file_location("pio_build", ROOT / "build.py")
build = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(build)

REPO = "https://github.com/vtneil/toolchain-gccarmnoneeabi"


def versions() -> dict[str, str]:
    out = {}
    for line in (ROOT / "scripts" / "versions.env").read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            out[k] = v
    return out


def write_readme(pkg_dir: Path, pkg_version: str) -> None:
    v = versions()
    text = (ROOT / "scripts" / "package-README.md").read_text().format(
        pkg_version=pkg_version, repo=REPO, gcc=v["GCC_VERSION"],
        binutils=v["BINUTILS_VERSION"], newlib=v["NEWLIB_VERSION"], gdb=v["GDB_VERSION"],
        gmp=v["GMP_VERSION"], mpfr=v["MPFR_VERSION"], mpc=v["MPC_VERSION"],
        isl=v["ISL_VERSION"], expat=v["EXPAT_VERSION"])
    (pkg_dir / "README.md").write_text(text)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("install_dir", type=Path)
    ap.add_argument("--system", action="append", required=True)
    ap.add_argument("--pkg-version", required=True)
    ap.add_argument("--gcc-version", required=True)
    ap.add_argument("--description", required=True)
    args = ap.parse_args()

    pkg_dir = args.install_dir.resolve()
    manifest = {
        "name": build.PKG_NAME,
        "version": args.pkg_version,
        "description": args.description,
        "keywords": ["toolchain", "build tools", "compiler", "assembler",
                     "linker", "preprocessor", "arm", "cortex-m", "cortex-r",
                     "cortex-a", "newlib", "gdb"],
        "homepage": REPO,
        "license": "GPL-3.0-or-later",
        "system": args.system,
        "repository": {"type": "git", "url": REPO},
    }
    (pkg_dir / "package.json").write_text(json.dumps(manifest, indent=2) + "\n")
    write_readme(pkg_dir, args.pkg_version)

    out = build.DIST / f"{build.PKG_NAME}-{'-'.join(args.system)}-{args.pkg_version}.tar.gz"
    build.pack(pkg_dir, out)
    digest = build.sha256_of(out)
    (out.parent / (out.name + ".sha256")).write_text(f"{digest}  {out.name}\n")
    print(f"{out}  {out.stat().st_size >> 20} MiB  sha256={digest}")


if __name__ == "__main__":
    main()
