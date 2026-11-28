#!/usr/bin/env python3
"""
Check, and optionally publish, toolchain-gccarmnoneeabi tarballs for the
PlatformIO Registry. Needs PlatformIO installed in this Python
(`pip install platformio`).

    python3 registry.py check   [TARBALL ...]           # default: dist/*.tar.gz
    python3 registry.py check   --tag v1.150201.0       # GitHub release assets
    python3 registry.py publish --tag v1.150201.0 --yes # really publish

`check` never changes anything. It validates each archive the way
`pio pkg publish` and PlatformIO's installer will, then asks the registry
(read-only, no login) whether this owner/name/version/system is already taken.

`publish` runs the same checks, then `pio pkg publish` for each archive.
It needs `--yes`, plus `pio account login` or PLATFORMIO_AUTH_TOKEN.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import subprocess
import sys
import tarfile
from pathlib import Path, PurePosixPath

try:
    from platformio.package.manifest.parser import ManifestParserFactory
    from platformio.package.manifest.schema import ManifestSchema
    from platformio.package.meta import PackageType
    from platformio.registry.client import RegistryClient
except ImportError:
    sys.exit("PlatformIO is not installed in this Python: pip install platformio")

ROOT = Path(__file__).resolve().parent
PKG_NAME = "toolchain-gccarmnoneeabi"
PKG_TYPE = "tool"
DEFAULT_OWNER = "vtneil"
EXPECTED_SYSTEMS = {
    "darwin_arm64", "darwin_x86_64", "linux_aarch64", "linux_x86_64",
    "windows_amd64", "windows_arm64",
}


class Problems:
    def __init__(self) -> None:
        self.errors: list[str] = []
        self.warnings: list[str] = []

    def error(self, msg: str) -> None:
        self.errors.append(msg)
        print(f"  ERROR    {msg}")

    def warn(self, msg: str) -> None:
        self.warnings.append(msg)
        print(f"  warning  {msg}")

    @staticmethod
    def ok(msg: str) -> None:
        print(f"  ok       {msg}")


def sha256_of(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def inside(base: PurePosixPath, target: PurePosixPath) -> bool:
    parts: list[str] = []
    for p in (base / target).parts:
        if p == "..":
            if not parts:
                return False
            parts.pop()
        elif p not in ("", "."):
            parts.append(p)
    return True


def check_archive(path: Path, p: Problems) -> dict | None:
    print(f"\n{path.name}  ({path.stat().st_size / 2**20:.0f} MiB)")

    # checksum file written by build.py / the release
    sha_file = path.with_name(path.name + ".sha256")
    if sha_file.exists():
        expected = sha_file.read_text().split()[0]
        if sha256_of(path) == expected:
            p.ok("sha256 matches .sha256")
        else:
            p.error("sha256 does not match .sha256")
    else:
        p.warn("no .sha256 next to the archive")

    # what `pio pkg publish` does: type detection + manifest schema
    try:
        typex = PackageType.from_archive(str(path))
    except Exception as exc:  # noqa: BLE001
        p.error(f"not a readable .tar.gz: {exc}")
        return None
    if typex != PKG_TYPE:
        p.error(f"registry would detect type {typex!r}, expected {PKG_TYPE!r}")
    else:
        p.ok(f"type detected as {typex!r} (package.json at archive root)")
    try:
        manifest = ManifestSchema().load_manifest(
            ManifestParserFactory.new_from_archive(str(path)).as_dict())
    except Exception as exc:  # noqa: BLE001
        p.error(f"manifest invalid: {exc}")
        return None
    p.ok(f"manifest valid: {manifest['name']}@{manifest['version']} system={manifest.get('system')}")
    if manifest["name"] != PKG_NAME:
        p.error(f"name is {manifest['name']!r}, expected {PKG_NAME!r}")
    if not manifest.get("system"):
        p.error("manifest has no 'system' (would be offered to every host)")

    # archive contents: names, links, and the files PlatformIO will look for
    bad_names, bad_links, members = [], [], set()
    with tarfile.open(path, "r:gz") as tf:
        for m in tf:
            members.add(m.name)
            if not m.name.isascii() or not m.name.isprintable():
                bad_names.append(m.name)
            pm = PurePosixPath(m.name)
            if pm.is_absolute() or not inside(PurePosixPath(), pm):
                bad_names.append(m.name)
            if m.issym() and not inside(pm.parent, PurePosixPath(m.linkname)):
                bad_links.append(f"{m.name} -> {m.linkname}")
            if m.islnk() and not inside(PurePosixPath(), PurePosixPath(m.linkname)):
                bad_links.append(f"{m.name} => {m.linkname}")
    if bad_names:
        p.error(f"{len(bad_names)} unsafe or non-ASCII path(s), e.g. {bad_names[0]}")
    else:
        p.ok(f"{len(members)} entries, all ASCII, no absolute or '..' paths")
    if bad_links:
        p.error(f"{len(bad_links)} link(s) leaving the package (PlatformIO blocks them): {bad_links[0]}")
    else:
        p.ok("all links stay inside the package")

    exe = ".exe" if any(s.startswith("windows") for s in manifest.get("system", [])) else ""
    for need in (f"bin/arm-none-eabi-gcc{exe}", f"bin/arm-none-eabi-g++{exe}",
                 f"bin/arm-none-eabi-gdb{exe}", f"bin/arm-none-eabi-objcopy{exe}",
                 f"bin/arm-none-eabi-size{exe}"):
        if need not in members:
            p.error(f"missing {need}")
    return manifest


def check_set(manifests: list[dict], p: Problems) -> None:
    print("\nrelease set")
    versions = {m["version"] for m in manifests}
    if len(versions) != 1:
        p.error(f"archives disagree on version: {sorted(versions)}")
    else:
        p.ok(f"one version: {versions.pop()}")
    seen: dict[str, int] = {}
    for m in manifests:
        for s in m.get("system", []):
            seen[s] = seen.get(s, 0) + 1
    dup = sorted(s for s, n in seen.items() if n > 1)
    if dup:
        p.error(f"systems claimed by more than one archive: {dup}")
    missing = sorted(EXPECTED_SYSTEMS - set(seen))
    if missing:
        p.warn(f"no archive for: {missing}")
    else:
        p.ok(f"all {len(EXPECTED_SYSTEMS)} host systems covered exactly once")


def check_registry(owner: str, manifests: list[dict], p: Problems) -> None:
    print(f"\nregistry (read-only) for {owner}/{PKG_NAME}")
    try:
        items = (RegistryClient()
                 .list_packages(qualifiers=dict(types=[PKG_TYPE], names=[PKG_NAME]))
                 .get("items") or [])
    except Exception as exc:  # noqa: BLE001
        p.warn(f"could not query the registry: {exc}")
        return
    others = sorted({i["owner"]["username"] for i in items if i["owner"]["username"] != owner})
    if others:
        p.ok(f"name also used by other owners: {', '.join(others)} "
             f"(fine; users pick yours as {owner}/{PKG_NAME})")
    mine = [i for i in items if i["owner"]["username"] == owner]
    if not mine:
        p.ok(f"{owner}/{PKG_NAME} not published yet")
        return
    latest = mine[0]["version"]
    published = {s for f in latest.get("files", []) for s in f.get("system", [])}
    p.ok(f"latest published {owner}/{PKG_NAME}@{latest['name']} systems={sorted(published)}")
    for m in manifests:
        if m["version"] == latest["name"] and set(m.get("system", [])) <= published:
            p.error(f"{m['version']} for {m['system']} is already published (registry will refuse)")


def gather(args: argparse.Namespace) -> list[Path]:
    if args.tag:
        dest = ROOT / "downloads" / f"release-{args.tag}"
        dest.mkdir(parents=True, exist_ok=True)
        print(f"downloading release {args.tag} assets into {dest.relative_to(ROOT)}/")
        subprocess.run(["gh", "release", "download", args.tag, "--dir", str(dest),
                        "--pattern", "*.tar.gz", "--pattern", "*.sha256", "--skip-existing"],
                       check=True, cwd=ROOT)
        return sorted(dest.glob("*.tar.gz"))
    if args.tarballs:
        return [Path(t) for t in args.tarballs]
    return sorted((ROOT / "dist").glob("*.tar.gz"))


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("action", choices=["check", "publish"])
    ap.add_argument("tarballs", nargs="*")
    ap.add_argument("--tag", help="use the assets of this GitHub release")
    ap.add_argument("--owner", default=DEFAULT_OWNER)
    ap.add_argument("--yes", action="store_true", help="really publish (publish only)")
    args = ap.parse_args()

    files = gather(args)
    if not files:
        sys.exit("no .tar.gz files found")

    p = Problems()
    manifests = [m for f in files if (m := check_archive(f, p))]
    check_set(manifests, p)
    check_registry(args.owner, manifests, p)

    print(f"\n{len(p.errors)} error(s), {len(p.warnings)} warning(s)")
    if p.errors:
        return 1
    if args.action == "check":
        print("ready to publish:")
        for f in files:
            print(f"  pio pkg publish {f.name} --owner {args.owner} --type {PKG_TYPE} --no-interactive")
        return 0

    if not args.yes:
        sys.exit("refusing to publish without --yes")
    if not os.environ.get("PLATFORMIO_AUTH_TOKEN"):
        who = subprocess.run([sys.executable, "-m", "platformio", "account", "show", "--json-output"],
                             capture_output=True, text=True)
        if who.returncode != 0:
            sys.exit("not logged in: run `pio account login` or set PLATFORMIO_AUTH_TOKEN")
        print(f"logged in as {json.loads(who.stdout).get('profile', {}).get('username')}")
    for f in files:
        print(f"\npublishing {f.name}")
        subprocess.run([sys.executable, "-m", "platformio", "pkg", "publish", str(f),
                        "--owner", args.owner, "--type", PKG_TYPE, "--no-interactive"],
                       check=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
