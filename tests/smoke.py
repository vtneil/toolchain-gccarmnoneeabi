#!/usr/bin/env python3
"""
Smoke-test a toolchain-gccarmnoneeabi package tarball on the current host.

    python3 tests/smoke.py dist/toolchain-gccarmnoneeabi-<system>-<ver>.tar.gz [--no-pio]

1. Extract it and compile/link C and C++ programs for several Cortex-M cores,
   with newlib and newlib-nano; link a Fortran program if gfortran is
   included; check that GDB starts.
2. Unless --no-pio: build an STM32 CMSIS project with PlatformIO, using the
   tarball through `platform_packages`.
"""

from __future__ import annotations

import argparse
import json
import os
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

EXE = ".exe" if os.name == "nt" else ""

C_SRC = r"""
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
int main(void) {
    bool ok = true;
    char buf[32];
    snprintf(buf, sizeof buf, "%d %s", 42, ok ? "ok" : "no");
    return (int)strlen(buf);
}
"""

CXX_SRC = r"""
#include <vector>
#include <algorithm>
#include <cstdio>
int main() {
    std::vector<int> v{3, 1, 2};
    std::sort(v.begin(), v.end());
    std::printf("%d\n", v.front());
    return v.back();
}
"""

F90_SRC = """\
program t
  integer :: i, s
  s = 0
  do i = 1, 10
    s = s + i
  end do
  print *, s
end program t
"""

CONFIGS = [
    ["-mcpu=cortex-m0plus", "-mthumb"],
    ["-mcpu=cortex-m4", "-mthumb", "-mfloat-abi=hard", "-mfpu=fpv4-sp-d16"],
    ["-mcpu=cortex-m7", "-mthumb", "-mfloat-abi=hard", "-mfpu=fpv5-d16"],
    ["-mcpu=cortex-m33", "-mthumb", "-mfloat-abi=hard"],
]
SPECS = [
    ["--specs=nosys.specs"],
    ["--specs=nano.specs", "--specs=nosys.specs"],
]


def run(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    print("+ " + " ".join(str(c) for c in cmd), flush=True)
    return subprocess.run(cmd, check=True, **kw)


def toolchain_tests(pkg: Path, work: Path) -> None:
    bindir = pkg / "bin"
    gcc = bindir / f"arm-none-eabi-gcc{EXE}"
    gxx = bindir / f"arm-none-eabi-g++{EXE}"
    size = bindir / f"arm-none-eabi-size{EXE}"

    run([gcc, "--version"])
    (work / "t.c").write_text(C_SRC)
    (work / "t.cpp").write_text(CXX_SRC)

    for i, cfg in enumerate(CONFIGS):
        for j, specs in enumerate(SPECS):
            for lang, cc, src in (("c", gcc, "t.c"), ("cpp", gxx, "t.cpp")):
                out = work / f"{lang}-{i}-{j}.elf"
                run([cc, *cfg, *specs, "-Os", "-ffunction-sections", "-fdata-sections",
                     "-Wl,--gc-sections", "-Wl,--no-warn-rwx-segments",
                     str(work / src), "-o", str(out)],
                    stderr=subprocess.DEVNULL)  # silence nosys "not implemented" warnings
                run([size, str(out)])

    gfortran = bindir / f"arm-none-eabi-gfortran{EXE}"
    if gfortran.exists():
        (work / "t.f90").write_text(F90_SRC)
        for i in (0, 1):
            out = work / f"f90-{i}.elf"
            run([gfortran, *CONFIGS[i], "--specs=nosys.specs", "-Os",
                 "-Wl,--no-warn-rwx-segments", str(work / "t.f90"), "-o", str(out)],
                stderr=subprocess.DEVNULL)
            run([size, str(out)])

    gdb = bindir / f"arm-none-eabi-gdb{EXE}"
    res = run([gdb, "--batch", "-nx", "-ex", "show version",
               str(work / "c-1-0.elf")], capture_output=True, text=True)
    print(res.stdout.splitlines()[0] if res.stdout else "")
    if "GNU gdb" not in res.stdout:
        raise SystemExit("arm-none-eabi-gdb did not start properly")


PIO_INI = """\
[env:nucleo_f401re]
platform = ststm32
board = nucleo_f401re
framework = cmsis
platform_packages = toolchain-gccarmnoneeabi @ {url}
"""

PIO_MAIN = r"""
#include <stdbool.h>
#include "stm32f4xx.h"
int main(void) {
    RCC->AHB1ENR |= RCC_AHB1ENR_GPIOAEN;
    GPIOA->MODER |= GPIO_MODER_MODER5_0;
    bool on = true;
    while (on) {
        GPIOA->ODR ^= GPIO_ODR_OD5;
        for (volatile int i = 0; i < 100000; i++) {}
    }
}
"""


def pio_test(tarball: Path, work: Path, expected_version: str) -> None:
    proj = work / "pio-proj"
    (proj / "src").mkdir(parents=True)
    url = "file://" + tarball.resolve().as_posix()
    (proj / "platformio.ini").write_text(PIO_INI.format(url=url))
    (proj / "src" / "main.c").write_text(PIO_MAIN)

    env = dict(os.environ, PLATFORMIO_CORE_DIR=str(work / "pio-core"))
    pio = [sys.executable, "-m", "platformio"]
    run([*pio, "system", "info"], env=env)
    res = subprocess.run([*pio, "run", "-d", str(proj)], env=env,
                         capture_output=True, text=True)
    print(res.stdout[-6000:])
    print(res.stderr[-3000:], file=sys.stderr)
    if res.returncode != 0:
        raise SystemExit("PlatformIO build failed")
    if f"toolchain-gccarmnoneeabi @ {expected_version}" not in res.stdout:
        raise SystemExit("PlatformIO did not use the package under test")
    if not (proj / ".pio" / "build" / "nucleo_f401re" / "firmware.bin").exists():
        raise SystemExit("firmware.bin not produced")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("tarball", type=Path)
    ap.add_argument("--no-pio", action="store_true")
    args = ap.parse_args()

    print(f"host: {platform.system()} {platform.machine()} python {platform.python_version()}")
    work = Path(tempfile.mkdtemp(prefix="pio-pkg-smoke-"))
    try:
        pkg = work / "pkg"
        pkg.mkdir()
        with tarfile.open(args.tarball) as tf:
            tf.extractall(pkg, filter="tar")
        manifest = json.loads((pkg / "package.json").read_text())
        print(f"package: {manifest['name']}@{manifest['version']} system={manifest['system']}")

        toolchain_tests(pkg, work)
        if not args.no_pio:
            pio_test(args.tarball, work, manifest["version"])
    finally:
        shutil.rmtree(work, ignore_errors=True)
    print("SMOKE TEST PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
