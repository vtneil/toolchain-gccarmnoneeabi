#!/usr/bin/env python3
"""
Repackage xPack GNU Arm Embedded GCC releases as PlatformIO
`toolchain-gccarmnoneeabi` packages (one tarball per host system).

Stdlib only. Usage:
    python3 build.py                     # all targets
    python3 build.py darwin-arm64 linux-x64
    python3 build.py --list
"""

from __future__ import annotations

import argparse
import hashlib
import json
import shutil
import sys
import tarfile
import urllib.request
import zipfile
from pathlib import Path

# --------------------------------------------------------------------------
# Configuration
# --------------------------------------------------------------------------

XPACK_VERSION = "15.2.1-1.1"  # xPack release tag without the leading "v"
GCC_VERSION = XPACK_VERSION.split("-")[0]  # 15.2.1

# PlatformIO convention for this package: 1.MMmmpp.R
#   15.2.1 -> 1.150201.0   (R = our own packaging revision)
_maj, _min, _pat = (int(x) for x in GCC_VERSION.split("."))
DEFAULT_PKG_VERSION = f"1.{_maj:02d}{_min:02d}{_pat:02d}.0"

PKG_NAME = "toolchain-gccarmnoneeabi"
XPACK_BASE_URL = (
    "https://github.com/xpack-dev-tools/arm-none-eabi-gcc-xpack/releases/download/"
    f"v{XPACK_VERSION}"
)

# target -> (xPack asset suffix, PlatformIO "system" values)
#
# PlatformIO system ids come from platformio.util.get_systype():
#   macOS:   darwin_x86_64, darwin_arm64
#   Linux:   linux_x86_64,  linux_aarch64
#   Windows: windows_amd64, windows_arm64
#
# xPack does not ship native Windows-on-Arm binaries, so the win32-x64 build
# is also advertised for windows_arm64 (it runs under Windows' x64 emulation).
TARGETS: dict[str, tuple[str, list[str]]] = {
    "darwin-arm64": ("darwin-arm64.tar.gz", ["darwin_arm64"]),
    "darwin-x64": ("darwin-x64.tar.gz", ["darwin_x86_64"]),
    "linux-arm64": ("linux-arm64.tar.gz", ["linux_aarch64"]),
    "linux-x64": ("linux-x64.tar.gz", ["linux_x86_64"]),
    "windows": ("win32-x64.zip", ["windows_amd64", "windows_arm64"]),
}

ROOT = Path(__file__).resolve().parent
DOWNLOADS = ROOT / "downloads"
WORK = ROOT / "work"
DIST = ROOT / "dist"


# --------------------------------------------------------------------------
# Helpers
# --------------------------------------------------------------------------


def log(msg: str) -> None:
    print(msg, flush=True)


def sha256_of(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def download(url: str, dest: Path) -> None:
    tmp = dest.with_suffix(dest.suffix + ".part")
    req = urllib.request.Request(url, headers={"User-Agent": "pio-pkg-builder"})
    with urllib.request.urlopen(req) as resp, tmp.open("wb") as out:
        total = int(resp.headers.get("Content-Length") or 0)
        done = 0
        last_pct = -1
        while chunk := resp.read(1 << 20):
            out.write(chunk)
            done += len(chunk)
            if total:
                pct = done * 100 // total
                if pct != last_pct and pct % 10 == 0:
                    log(f"    {pct:3d}%  ({done >> 20} / {total >> 20} MiB)")
                    last_pct = pct
    tmp.replace(dest)


def fetch_verified(asset: str) -> Path:
    """Download an xPack asset (cached) and verify it against its .sha file."""
    DOWNLOADS.mkdir(exist_ok=True)
    archive = DOWNLOADS / asset
    sha_file = DOWNLOADS / (asset + ".sha")

    if not sha_file.exists():
        download(f"{XPACK_BASE_URL}/{asset}.sha", sha_file)
    expected = sha_file.read_text().split()[0].lower()

    if archive.exists() and sha256_of(archive) == expected:
        log(f"  cached  {archive.name}")
        return archive

    log(f"  fetch   {asset}")
    download(f"{XPACK_BASE_URL}/{asset}", archive)
    actual = sha256_of(archive)
    if actual != expected:
        archive.unlink()
        raise SystemExit(f"SHA-256 mismatch for {asset}: {actual} != {expected}")
    log("  sha256  OK")
    return archive


def extract(archive: Path, dest: Path) -> Path:
    """Extract archive into dest and return the single top-level directory."""
    if dest.exists():
        shutil.rmtree(dest)
    dest.mkdir(parents=True)

    log(f"  extract {archive.name}")
    if archive.name.endswith(".zip"):
        with zipfile.ZipFile(archive) as zf:
            zf.extractall(dest)
    else:
        with tarfile.open(archive) as tf:
            tf.extractall(dest, filter="tar")

    entries = [p for p in dest.iterdir() if p.name != ".DS_Store"]
    if len(entries) != 1 or not entries[0].is_dir():
        raise SystemExit(f"Unexpected archive layout in {archive.name}: {entries}")
    return entries[0]


def write_manifest(pkg_dir: Path, systems: list[str], pkg_version: str) -> None:
    manifest = {
        "name": PKG_NAME,
        "version": pkg_version,
        "description": (
            f"GNU toolchain for Arm Cortex-M and Cortex-R processors "
            f"(GCC {GCC_VERSION}, xPack {XPACK_VERSION})"
        ),
        "keywords": ["toolchain", "build tools", "compiler", "assembler",
                     "linker", "preprocessor", "arm", "cortex-m", "xpack"],
        "homepage": "https://xpack-dev-tools.github.io/arm-none-eabi-gcc-xpack/",
        "license": "GPL-2.0-or-later",
        "system": systems,
        "repository": {
            "type": "git",
            "url": "https://github.com/xpack-dev-tools/arm-none-eabi-gcc-xpack",
        },
    }
    (pkg_dir / "package.json").write_text(json.dumps(manifest, indent=2) + "\n")


def _normalize(ti: tarfile.TarInfo) -> tarfile.TarInfo | None:
    if Path(ti.name).name == ".DS_Store":
        return None
    ti.uid = ti.gid = 0
    ti.uname = ti.gname = ""
    return ti


def pack(pkg_dir: Path, out: Path) -> None:
    """Create a PlatformIO package tarball with package.json at its root.

    Symlinks and hard links are preserved (tarfile does not dereference).
    """
    DIST.mkdir(exist_ok=True)
    tmp = out.with_suffix(out.suffix + ".part")
    log(f"  pack    {out.name}")
    with tarfile.open(tmp, "w:gz", compresslevel=6, format=tarfile.PAX_FORMAT) as tf:
        # package.json first, then everything else in sorted order (reproducible-ish)
        tf.add(pkg_dir / "package.json", arcname="package.json", filter=_normalize)
        for child in sorted(pkg_dir.iterdir()):
            if child.name == "package.json":
                continue
            tf.add(child, arcname=child.name, recursive=True, filter=_normalize)
    tmp.replace(out)


def build(target: str, pkg_version: str, keep_work: bool) -> Path:
    suffix, systems = TARGETS[target]
    asset = f"xpack-arm-none-eabi-gcc-{XPACK_VERSION}-{suffix}"
    log(f"[{target}] -> {', '.join(systems)}")

    archive = fetch_verified(asset)
    pkg_dir = extract(archive, WORK / target)
    write_manifest(pkg_dir, systems, pkg_version)

    out = DIST / f"{PKG_NAME}-{'-'.join(systems)}-{pkg_version}.tar.gz"
    pack(pkg_dir, out)

    if not keep_work:
        shutil.rmtree(WORK / target)

    digest = sha256_of(out)
    (out.parent / (out.name + ".sha256")).write_text(f"{digest}  {out.name}\n")
    log(f"  done    {out.stat().st_size >> 20} MiB  sha256={digest}\n")
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("targets", nargs="*", help="targets to build (default: all)")
    ap.add_argument("--list", action="store_true", help="list targets and exit")
    ap.add_argument("--pkg-version", default=DEFAULT_PKG_VERSION,
                    help=f"PlatformIO package version (default: {DEFAULT_PKG_VERSION})")
    ap.add_argument("--keep-work", action="store_true",
                    help="keep the extracted package directories in work/")
    args = ap.parse_args()

    if args.list:
        for t, (suffix, systems) in TARGETS.items():
            print(f"{t:14s} {suffix:22s} -> {', '.join(systems)}")
        return 0

    targets = args.targets or list(TARGETS)
    unknown = [t for t in targets if t not in TARGETS]
    if unknown:
        ap.error(f"unknown target(s): {', '.join(unknown)} (see --list)")

    log(f"xPack {XPACK_VERSION}  ->  {PKG_NAME}@{args.pkg_version}\n")
    for t in targets:
        build(t, args.pkg_version, args.keep_work)
    return 0


if __name__ == "__main__":
    sys.exit(main())
