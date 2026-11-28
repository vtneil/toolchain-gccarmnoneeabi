# toolchain-gccarmnoneeabi {pkg_version}

GNU toolchain for bare-metal Arm (`arm-none-eabi`): Cortex-M, Cortex-R and
Cortex-A, packaged for [PlatformIO](https://platformio.org).

Built from the upstream GNU sources by
[vtneil/toolchain-gccarmnoneeabi]({repo}), with the configure options and
multilib set of the Arm GNU Toolchain.

| Component | Version |
|---|---|
| GCC (C, C++, Fortran) | {gcc} |
| binutils | {binutils} |
| newlib / newlib-nano | {newlib} |
| GDB | {gdb} |
| GMP / MPFR / MPC / ISL / Expat | {gmp} / {mpfr} / {mpc} / {isl} / {expat} |

Host systems: `darwin_arm64`, `darwin_x86_64`, `linux_aarch64`,
`linux_x86_64`, `windows_amd64`, `windows_arm64`. Windows on Arm runs the
x64 build under Windows' built-in x64 emulation.

## Use

```ini
[env:myboard]
platform = ststm32
board = nucleo_f401re
platform_packages =
    vtneil/toolchain-gccarmnoneeabi @ ~{pkg_version}
```

Version `1.MMmmpp.R` encodes GCC `MM.mm.pp` and packaging revision `R`.
`~{pkg_version}` stays on GCC {gcc}. A caret range such as `^1.150201.0`
matches every `1.x` version, so it also moves to newer GCC releases.

## Notes

- newlib-nano: `--specs=nano.specs`; libstdc++ built against newlib-nano
  (`-Os -fno-exceptions`) is selected with it.
- C defaults to C23 since GCC 15. Add `-std=gnu17` for older code.
- With `--specs=nosys.specs`, recent binutils warn about unimplemented
  syscalls and RWX segments. Neither affects the firmware;
  `-Wl,--no-warn-rwx-segments` silences the latter.

## Sources and licenses

GCC, binutils and GDB are under the GPL (version 3 or later), with the GCC
Runtime Library Exception for the libraries linked into your firmware;
newlib uses BSD-style licenses. The license texts are in `share/licenses/`.
The exact source archives, their SHA-256 checksums and the build scripts are
in [{repo}]({repo}) and attached to the
[GitHub release]({repo}/releases/tag/v{pkg_version}).
