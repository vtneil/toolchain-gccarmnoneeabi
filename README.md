# toolchain-gccarmnoneeabi (xPack GCC 15.2.1)

PlatformIO packages of the [xPack GNU Arm Embedded GCC](https://github.com/xpack-dev-tools/arm-none-eabi-gcc-xpack)
release **15.2.1-1.1**, repackaged for each host system.

| Target         | xPack asset            | PlatformIO `system`              |
|----------------|------------------------|----------------------------------|
| `darwin-arm64` | `darwin-arm64.tar.gz`  | `darwin_arm64`                   |
| `darwin-x64`   | `darwin-x64.tar.gz`    | `darwin_x86_64`                  |
| `linux-arm64`  | `linux-arm64.tar.gz`   | `linux_aarch64`                  |
| `linux-x64`    | `linux-x64.tar.gz`     | `linux_x86_64`                   |
| `windows`      | `win32-x64.zip`        | `windows_amd64`, `windows_arm64` |

xPack does not publish native Windows-on-Arm binaries. The Windows package
uses the x64 binaries for both systems, so on Windows arm64 they run under
Windows' built-in x64 emulation.

Package version: `1.150201.0`. This follows PlatformIO's `1.MMmmpp.R`
scheme for this package, where `R` is the packaging revision.

## Build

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

## CI and releases

`.github/workflows/xpack.yml` runs on GitHub Actions:

1. **pack**: builds each package on `ubuntu-24.04`. Repackaging works the same on any OS.
2. **test**: runs `tests/smoke.py` for each package on its own host runner:
   `macos-15`, `macos-15-intel`, `ubuntu-24.04`, `ubuntu-24.04-arm`,
   `windows-2025` and `windows-11-arm`. It compiles C and C++ for several
   Cortex-M cores with newlib and newlib-nano, then builds a PlatformIO
   `ststm32` CMSIS project with the package.
3. **release**: only when the workflow is started by hand with *release*
   ticked. It publishes `v<package version>` with every tarball and its `.sha256`.

```sh
gh workflow run xpack.yml -f release=true
```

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
