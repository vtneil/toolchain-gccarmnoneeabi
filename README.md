# toolchain-gccarmnoneeabi

PlatformIO packages of the GNU Arm toolchain (`arm-none-eabi`) for six host
systems, in two release lines:

| Release | GCC | Source | How |
|---|---|---|---|
| `1.150201.x` | 15.2.1 | [xPack GNU Arm Embedded GCC](https://github.com/xpack-dev-tools/arm-none-eabi-gcc-xpack) 15.2.1-1.1 | repackaged (`build.py`, workflow `xpack.yml`) |
| `1.160200.x` | 16.2.0 | upstream GNU sources | built from source (`scripts/`, workflow `source.yml`) |

Both follow the Arm GNU Toolchain's configure options and multilib set, and
ship GCC (C, C++, Fortran), binutils, newlib, newlib-nano and GDB.

| Target         | xPack asset            | PlatformIO `system`              |
|----------------|------------------------|----------------------------------|
| `darwin-arm64` | `darwin-arm64.tar.gz`  | `darwin_arm64`                   |
| `darwin-x64`   | `darwin-x64.tar.gz`    | `darwin_x86_64`                  |
| `linux-arm64`  | `linux-arm64.tar.gz`   | `linux_aarch64`                  |
| `linux-x64`    | `linux-x64.tar.gz`     | `linux_x86_64`                   |
| `windows`      | `win32-x64.zip`        | `windows_amd64`, `windows_arm64` |

Neither release has native Windows-on-Arm binaries. The Windows package
uses the x64 binaries for both systems, so on Windows arm64 they run under
Windows' built-in x64 emulation.

Package versions follow PlatformIO's `1.MMmmpp.R` scheme for this package
(GCC `MM.mm.pp`, packaging revision `R`).

## Build: xPack repackage (GCC 15.2.1)

Needs Python 3.12 or newer and nothing else.

```sh
python3 build.py --list               # show targets
python3 build.py                      # build everything (~1.5 GB download)
python3 build.py darwin-arm64 linux-x64
python3 build.py --pkg-version 1.150201.1   # bump packaging revision
```

For each target the script:

1. downloads the xPack archive into `downloads/` (cached) and checks it against xPack's `.sha` file
2. extracts it and removes the top-level `xpack-…` folder
3. writes `package.json` at the package root
4. packs `dist/toolchain-gccarmnoneeabi-<system>-<version>.tar.gz` with a `.sha256` file next to it. Symlinks are kept and owner/group are set to root.

## Build from source (GCC 16.2.0)

`scripts/versions.env` pins the component versions; `scripts/sources.sha256`
pins the source archives (CI refuses anything unpinned).

```sh
scripts/build-from-source.sh                       # full native build (Linux, macOS)
scripts/build-from-source.sh --libs-from DIR       # host tools only, target libs from DIR
scripts/build-from-source.sh --host x86_64-w64-mingw32 --libs-from DIR   # Windows, on Linux
scripts/build-from-source.sh --help
```

Steps are resumable: finished steps leave a stamp in `work/src/<host>/stamps/`
and are skipped on the next run (`--clean` starts over). Logs are in
`work/src/<host>/logs/`. The packages carry the license texts in
`share/licenses/` and a README generated from `scripts/package-README.md`.
The target libraries are compiled with `-ffile-prefix-map`, so paths such as
newlib's `assert` file names are relative (`src/newlib/...`) instead of the
build machine's folders; the build fails if one is left outside debug info.

### Source-build CI

`gh workflow run source.yml`. GitHub-hosted jobs are limited to 6 hours, so:

- the target libraries (newlib, libgcc, libstdc++, libgfortran for all
  multilibs) are host-independent and built once, on Linux x64 in a
  `manylinux_2_28` container (glibc 2.28), split into three chained jobs
  that hand over the install tree;
- Linux arm64, macOS arm64/x64 and Windows build only binutils, GDB and the
  GCC executables and reuse those target libraries (`--libs-from`);
- every job has `timeout-minutes: 340`.

Each package is then checked for non-system shared-library dependencies and
smoke-tested on its native runner. If everything passes, the release job
waits for your approval (see [Releasing](#releasing)) and publishes
`v<package version>` with the packages and the unchanged upstream source
archives. Approve within 7 days, while the run's artifacts are kept.

To release an earlier green run without rebuilding (for example when its
release job was rejected or failed):
`gh workflow run source-release.yml -f run_id=<run id>`. It also waits for
approval, then publishes that run's packages and source archives
(`scripts/release.sh`), with the tag on the commit the run built.

## CI and releases

`.github/workflows/xpack.yml` runs on GitHub Actions:

1. **pack**: builds each package on `ubuntu-24.04`. Repackaging works the same on any OS.
2. **test**: runs `tests/smoke.py` for each package on its own host runner:
   `macos-15`, `macos-15-intel`, `ubuntu-24.04`, `ubuntu-24.04-arm`,
   `windows-2025` and `windows-11-arm`. It compiles C and C++ for several
   Cortex-M cores with newlib and newlib-nano, then builds a PlatformIO
   `ststm32` CMSIS project with the package.
3. **release**: on `main` only, after every test passed, and only if
   `v<package version>` has no published release yet. It waits for your
   approval, then publishes the release with every tarball and its `.sha256`.

### Releasing

Both build workflows (`xpack.yml`, `source.yml`) end with a release job in
the `github-release` environment, which requires a reviewer's approval and
allows only `main`. When the tests pass, the run shows *Review deployments*:
approve to publish the GitHub release, reject to skip it. The release is
tagged on the commit that was built and tested (`scripts/gh-release.sh`). It
stays a draft until every file is uploaded. A published release is never
replaced: bump the package revision to release again.

GitHub's workflow token cannot create a tag on a commit whose workflow files
differ from `main`'s. If `main` moved on that way during the run, the job
fails and prints the `git tag` / `git push` commands; push the tag yourself
and re-run the job.

Publishing to the PlatformIO Registry stays a separate, manual step (below).

To smoke-test locally: `python3 tests/smoke.py dist/<package>.tar.gz` (needs `pip install platformio`, or pass `--no-pio`).

## Use

From a GitHub release:

```ini
platform_packages =
    toolchain-gccarmnoneeabi @ https://github.com/vtneil/toolchain-gccarmnoneeabi/releases/download/v1.150201.0/toolchain-gccarmnoneeabi-linux_x86_64-1.150201.0.tar.gz
```

Local file:

```ini
[env:myboard]
platform = ststm32
board = nucleo_f401re
platform_packages =
    toolchain-gccarmnoneeabi @ file:///abs/path/dist/toolchain-gccarmnoneeabi-darwin_arm64-1.150201.0.tar.gz
```

From the PlatformIO Registry (once published, see below):

```ini
platform_packages = vtneil/toolchain-gccarmnoneeabi @ 1.150201.0
```

PlatformIO picks the archive for the host system it runs on.

## PlatformIO Registry

The packages are published as `vtneil/toolchain-gccarmnoneeabi`. All
archives of one release share a version and each covers different host
systems, so the registry serves the right one to each host. The name doesn't
clash with `platformio/toolchain-gccarmnoneeabi`, because registry names
are scoped by owner.

`registry.py` validates the archives the way `pio pkg publish` and
PlatformIO's installer will, and queries the registry read-only:

- package type is detected as `tool`
- the manifest is valid
- the `.sha256` files match
- file names are plain ASCII, and no paths or links point outside the package
- the key executables are present
- every host system is covered exactly once
- this version and system isn't already published

```sh
pip install platformio
python3 registry.py check --tag v1.150201.0     # dry run on the GitHub release assets
python3 registry.py publish --tag v1.150201.0 --yes   # needs `pio account login`
```

Or from CI: run the **PlatformIO Registry** workflow with the release tag.
It only checks unless *publish* is ticked. Publishing needs the repository
secret `PLATFORMIO_AUTH_TOKEN` (from `pio account token`) and runs in the
`platformio-registry` environment, which can require your approval.

`pio pkg publish` refuses a version and system that's already published.
To ship a fixed archive, bump the packaging revision
(`1.150201.0` -> `1.150201.1`) rather than unpublishing and reusing a version.

## GCC 15 notes

- **C23 is the default C standard.** `bool`, `true`, `false`, `nullptr` and
  `static_assert` are now keywords, so old HAL or vendor code that does
  `typedef int bool;` or `#define bool …` won't compile. Fix it with
  `build_flags = -std=gnu17` (or patch the code).
- The `nosys.specs` stubs now print warnings such as `_write is not implemented and will always fail`.
  They are harmless if you never call those functions, or you can provide your own syscalls.
- Recent binutils warns `has a LOAD segment with RWX permissions` on many
  vendor linker scripts. To silence it, add `-Wl,--no-warn-rwx-segments`.

## Upgrading to a new xPack release

Edit `XPACK_VERSION` in `build.py`. If xPack changes its asset list,
adjust `TARGETS` too.
