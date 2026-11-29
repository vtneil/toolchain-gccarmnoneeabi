#!/usr/bin/env bash
#
# Build an arm-none-eabi GCC toolchain (binutils + GDB + GCC + newlib + newlib-nano
# + libstdc++/libstdc++-nano) from source for ONE host, in the same layout
# Arm/xPack ship, then pack it as a PlatformIO package.
#
#   Native host (Linux or macOS):
#       scripts/build-from-source.sh
#
#   Host tools only, reusing the target libraries (newlib, libgcc, libstdc++,
#   libgfortran, ...) of a finished build of the SAME versions, e.g. the
#   extracted linux_x86_64 package. The target libraries don't depend on the
#   host, so CI builds them once:
#       scripts/build-from-source.sh --libs-from DIR
#
#   Windows (canadian cross on Linux with mingw-w64; DIR must be a Linux x64
#   build, whose arm-none-eabi tools are also used during the build):
#       scripts/build-from-source.sh --host x86_64-w64-mingw32 --libs-from DIR
#
# Options:
#   --host TRIPLET    cross-compile the toolchain to run on TRIPLET
#   --libs-from DIR   build host tools only; copy target libraries from DIR
#   --until STEP      stop after STEP (deps, binutils, gdb, gcc-stage1, newlib,
#                     newlib-nano, gcc-final, libstdcxx-nano); for CI stages
#   --fetch-only      download and verify the sources, then stop
#   --jobs N          parallel make jobs (default: CPU count)
#   --no-pack         stop after installing; don't create the tarball
#   --clean           ignore finished steps and rebuild everything
#
# Output: work/src/<tag>/install  and  dist/toolchain-gccarmnoneeabi-<system>-<ver>.tar.gz

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=versions.env
source "$ROOT/scripts/versions.env"

TARGET=arm-none-eabi
HOST=""
LIBS_FROM=""
PACK=1
CLEAN=0
UNTIL=""
FETCH_ONLY=0
JOBS=$( (nproc || sysctl -n hw.ncpu) 2>/dev/null || echo 4)

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) HOST=$2; shift 2 ;;
    --libs-from) LIBS_FROM=$(cd "$2" && pwd); shift 2 ;;
    --jobs) JOBS=$2; shift 2 ;;
    --until) UNTIL=$2; shift 2 ;;
    --fetch-only) FETCH_ONLY=1; shift ;;
    --no-pack) PACK=0; shift ;;
    --clean) CLEAN=1; shift ;;
    -h|--help) sed -n '2,35p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

# ---------------------------------------------------------------- host setup
OS=$(uname -s)
ARCH=$(uname -m)
if [[ -n $HOST ]]; then
  case "$HOST" in
    x86_64-w64-mingw32) TAG=windows; SYSTEMS="windows_amd64 windows_arm64"; EXE=.exe ;;
    *) echo "unsupported --host $HOST" >&2; exit 2 ;;
  esac
  [[ -n $LIBS_FROM ]] || { echo "--host needs --libs-from" >&2; exit 2; }
  HOST_ARG="--host=$HOST"
  STRIP="$HOST-strip"
  export LDFLAGS="-static -static-libgcc -static-libstdc++"
else
  EXE=""
  HOST_ARG=""
  STRIP=strip
  case "$OS-$ARCH" in
    Linux-x86_64)  TAG=linux-x64;    SYSTEMS=linux_x86_64 ;;
    Linux-aarch64) TAG=linux-arm64;  SYSTEMS=linux_aarch64 ;;
    Darwin-arm64)  TAG=darwin-arm64; SYSTEMS=darwin_arm64;  export MACOSX_DEPLOYMENT_TARGET=11.0 ;;
    Darwin-x86_64) TAG=darwin-x64;   SYSTEMS=darwin_x86_64; export MACOSX_DEPLOYMENT_TARGET=10.15 ;;
    *) echo "unsupported host $OS-$ARCH" >&2; exit 2 ;;
  esac
  if [[ $OS == Linux ]]; then
    # Only glibc remains a dynamic dependency (--as-needed drops the unused
    # -latomic that GDB's configure adds).
    export LDFLAGS="-static-libstdc++ -static-libgcc -Wl,--as-needed"
  fi
  # keep a host-tools-only build apart from a full native build
  if [[ -n $LIBS_FROM ]]; then TAG="$TAG-hostonly"; fi
fi

export CFLAGS="-O2" CXXFLAGS="-O2"
export MAKEINFO=true          # don't rebuild docs; also passed on each make command line,
                              # because GCC's top-level configure discards a versionless makeinfo

SRC_CACHE="$ROOT/downloads/src"
WORK="$ROOT/work/src/$TAG"
BUILD="$WORK/build"
DEPS="$WORK/deps"
PREFIX="$WORK/install"
NANO="$WORK/nano"
SYSROOT="$PREFIX/$TARGET"
LOGS="$WORK/logs"
# Keep this machine's paths out of the target libraries: __FILE__ (newlib's
# assert messages, libstdc++'s) would otherwise embed e.g. /__w/... in user
# firmware, and debug info would name the build folders. Paths under $WORK
# become relative: src/newlib/newlib/libc/stdlib/dtoa.c, build/..., install/...
TARGET_PATHS="-ffile-prefix-map=$WORK/="

maj=${GCC_VERSION%%.*}; rest=${GCC_VERSION#*.}; min=${rest%%.*}; pat=${rest#*.}
PKG_VERSION=$(printf '1.%02d%02d%02d.%s' "$maj" "$min" "$pat" "$PKG_REVISION")

fresh() { rm -rf "${BUILD:?}/$1"; mkdir -p "$BUILD/$1"; cd "$BUILD/$1"; }

# step <name> <function>: run once; a stamp file marks it done (use --clean to redo all)
step() {
  if [[ -f $WORK/stamps/$1 ]]; then log "skip $1 (already done)"; return 0; fi
  "$2"
  mkdir -p "$WORK/stamps"; touch "$WORK/stamps/$1"
  if [[ $1 == "$UNTIL" ]]; then log "stopping after $1 (--until)"; exit 0; fi
}

log()  { printf '\n\033[1m==> [%s] %s\033[0m\n' "$(date +%H:%M:%S)" "$*"; }

# run <logname> <cmd...>: log to file, show the tail on failure
run() {
  local name=$1; shift
  mkdir -p "$LOGS"
  if ! "$@" >"$LOGS/$name.log" 2>&1; then
    echo "FAILED: $* (see $LOGS/$name.log)" >&2
    tail -60 "$LOGS/$name.log" >&2
    exit 1
  fi
}

# ---------------------------------------------------------------- sources
url_for() {
  case "$1" in
    gcc)      echo "https://ftp.gnu.org/gnu/gcc/gcc-$GCC_VERSION/gcc-$GCC_VERSION.tar.xz" ;;
    binutils) echo "https://ftp.gnu.org/gnu/binutils/binutils-$BINUTILS_VERSION.tar.xz" ;;
    newlib)   echo "https://sourceware.org/pub/newlib/newlib-$NEWLIB_VERSION.tar.gz" ;;
    gmp)      echo "https://ftp.gnu.org/gnu/gmp/gmp-$GMP_VERSION.tar.xz" ;;
    mpfr)     echo "https://ftp.gnu.org/gnu/mpfr/mpfr-$MPFR_VERSION.tar.xz" ;;
    mpc)      echo "https://ftp.gnu.org/gnu/mpc/mpc-$MPC_VERSION.tar.gz" ;;
    isl)      echo "https://gcc.gnu.org/pub/gcc/infrastructure/isl-$ISL_VERSION.tar.bz2" ;;
    gdb)      echo "https://ftp.gnu.org/gnu/gdb/gdb-$GDB_VERSION.tar.xz" ;;
    expat)    echo "https://github.com/libexpat/libexpat/releases/download/R_${EXPAT_VERSION//./_}/expat-$EXPAT_VERSION.tar.xz" ;;
  esac
}
CHECKSUMS="$ROOT/scripts/sources.sha256"

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

# fetch <name>: download (cached), verify against scripts/sources.sha256
# (pinning new files on first download), extract into $WORK/src/<name>
fetch() {
  local name=$1 url file
  url=$(url_for "$1")
  file=$(basename "$url")
  mkdir -p "$SRC_CACHE" "$WORK/src"
  if [[ ! -f $SRC_CACHE/$file ]]; then
    log "download $file"
    curl -fL --retry 5 --retry-delay 5 -o "$SRC_CACHE/$file.part" "$url"
    mv "$SRC_CACHE/$file.part" "$SRC_CACHE/$file"
  fi
  local actual expected
  actual=$(sha256 "$SRC_CACHE/$file")
  expected=$(awk -v f="$file" '$2 == f {print $1}' "$CHECKSUMS" 2>/dev/null || true)
  if [[ -z $expected ]]; then
    if [[ -n ${CI:-} ]]; then echo "no pinned checksum for $file in $CHECKSUMS" >&2; exit 1; fi
    echo "$actual  $file" >> "$CHECKSUMS"
    echo "pinned new checksum for $file"
  elif [[ $actual != "$expected" ]]; then
    echo "checksum mismatch for $file: $actual != $expected" >&2; exit 1
  fi
  [[ $FETCH_ONLY == 0 ]] || return 0
  if [[ ! -d $WORK/src/$name ]]; then
    mkdir -p "$WORK/src/$name.tmp"
    tar xf "$SRC_CACHE/$file" -C "$WORK/src/$name.tmp" --strip-components=1
    mv "$WORK/src/$name.tmp" "$WORK/src/$name"
  fi
}

# --------------------------------------------------------------- host deps
build_deps() {
  log "host libraries: gmp $GMP_VERSION, mpfr $MPFR_VERSION, mpc $MPC_VERSION, isl $ISL_VERSION, expat $EXPAT_VERSION"
  local common=(--prefix="$DEPS" $HOST_ARG --disable-shared --enable-static)
  # --disable-assembly: generic C code, so the binaries don't depend on the build CPU
  fresh gmp
  run gmp-configure "$WORK/src/gmp/configure" "${common[@]}" --disable-assembly
  run gmp-make make MAKEINFO=true -j"$JOBS"; run gmp-install make MAKEINFO=true install

  fresh mpfr
  run mpfr-configure "$WORK/src/mpfr/configure" "${common[@]}" --with-gmp="$DEPS"
  run mpfr-make make MAKEINFO=true -j"$JOBS"; run mpfr-install make MAKEINFO=true install

  fresh mpc
  run mpc-configure "$WORK/src/mpc/configure" "${common[@]}" --with-gmp="$DEPS" --with-mpfr="$DEPS"
  run mpc-make make MAKEINFO=true -j"$JOBS"; run mpc-install make MAKEINFO=true install

  fresh isl
  run isl-configure "$WORK/src/isl/configure" "${common[@]}" --with-gmp-prefix="$DEPS"
  run isl-make make MAKEINFO=true -j"$JOBS"; run isl-install make MAKEINFO=true install

  fresh expat
  run expat-configure "$WORK/src/expat/configure" "${common[@]}" \
    --without-docbook --without-xmlwf --without-examples --without-tests
  run expat-make make MAKEINFO=true -j"$JOBS"; run expat-install make MAKEINFO=true install

  # GDB's --with-lib*-type=static turns the "-lm" in libexpat.la into
  # "-l:libm.a", which needs glibc's static libraries (missing in manylinux).
  # The .la files are only libtool bookkeeping; drop them.
  find "$DEPS/lib" -maxdepth 1 -name '*.la' -delete
}

# ---------------------------------------------------------------- binutils
build_binutils() {
  log "binutils $BINUTILS_VERSION"
  fresh binutils
  run binutils-configure "$WORK/src/binutils/configure" \
    --target=$TARGET --prefix="$PREFIX" $HOST_ARG \
    --with-sysroot="$SYSROOT" \
    --enable-initfini-array --disable-nls --without-x --disable-gdbtk \
    --without-tcl --without-tk --enable-plugins --disable-gdb --without-gdb \
    --without-debuginfod \
    --disable-werror --disable-sim --without-zstd --without-msgpack \
    --with-pkgversion="vtneil/toolchain-gccarmnoneeabi" \
    --with-bugurl="https://github.com/vtneil/toolchain-gccarmnoneeabi/issues"
  run binutils-make make MAKEINFO=true -j"$JOBS"
  run binutils-install make MAKEINFO=true install
}

# --------------------------------------------------------------------- gdb
build_gdb() {
  log "gdb $GDB_VERSION"
  fresh gdb
  run gdb-configure "$WORK/src/gdb/configure" \
    --target=$TARGET --prefix="$PREFIX" $HOST_ARG \
    --enable-initfini-array --disable-nls --without-x --disable-gdbtk \
    --without-tcl --without-tk --disable-binutils --disable-sim --disable-as \
    --disable-ld --enable-plugins --without-debuginfod \
    --with-libgmp-prefix="$DEPS" --with-libgmp-type=static --with-gmp="$DEPS" \
    --with-libmpfr-prefix="$DEPS" --with-libmpfr-type=static --with-mpfr="$DEPS" \
    --with-expat --with-libexpat-prefix="$DEPS" --with-libexpat-type=static \
    --with-python=no \
    --disable-werror --disable-gprofng --without-zstd --without-lzma \
    --without-babeltrace --without-intel-pt --without-guile --without-xxhash \
    --disable-source-highlight \
    --with-pkgversion="vtneil/toolchain-gccarmnoneeabi" \
    --with-bugurl="https://github.com/vtneil/toolchain-gccarmnoneeabi/issues"
  run gdb-make make MAKEINFO=true -j"$JOBS"
  run gdb-install make MAKEINFO=true install
}

# --------------------------------------------------------------------- gcc
gcc_configure() {   # gcc_configure <prefix> <sysroot> extra-args...
  local prefix=$1 sysroot=$2; shift 2
  # Called by a relative path (we are in $BUILD/<name>), so GCC's srcdir and
  # the target libraries' source folders are relative too. gfortran writes
  # the source file name as given on its command line into runtime error
  # messages ("At line 59 of file .../random_init.f90"), and no prefix-map
  # option changes that; an absolute srcdir would put this machine's path
  # into libgfortran.a (see check_target_paths).
  [[ $PWD == "$BUILD"/* && $PWD != "$BUILD"/*/* ]] || { echo "gcc_configure must run in \$BUILD/<name>" >&2; exit 1; }
  ../../src/gcc/configure \
    --target=$TARGET --prefix="$prefix" $HOST_ARG \
    --with-sysroot="$sysroot" --with-native-system-header-dir=/include \
    --with-gmp="$DEPS" --with-mpfr="$DEPS" --with-mpc="$DEPS" --with-isl="$DEPS" \
    --enable-multilib --with-multilib-list="$MULTILIB_LIST" \
    --enable-checking=release \
    --with-newlib --with-gnu-as --with-gnu-ld \
    --disable-shared --disable-nls --disable-threads \
    --disable-libssp \
    --without-zstd \
    --with-pkgversion="vtneil/toolchain-gccarmnoneeabi" \
    --with-bugurl="https://github.com/vtneil/toolchain-gccarmnoneeabi/issues" \
    "$@"
}

build_gcc_stage1() {
  log "gcc $GCC_VERSION stage 1 (C only, no libc)"
  fresh gcc-stage1
  run gcc1-configure gcc_configure "$PREFIX" "$SYSROOT" \
    --enable-languages=c --without-headers
  run gcc1-make make MAKEINFO=true -j"$JOBS" all-gcc
  run gcc1-install make MAKEINFO=true install-gcc
}

NEWLIB_COMMON=(--target=$TARGET --disable-newlib-supplied-syscalls
               --enable-newlib-retargetable-locking --disable-nls)

build_newlib() {
  log "newlib $NEWLIB_VERSION"
  fresh newlib
  run newlib-configure "$WORK/src/newlib/configure" --prefix="$PREFIX" "${NEWLIB_COMMON[@]}" \
    --enable-newlib-io-long-long --enable-newlib-io-c99-formats \
    --enable-newlib-register-fini --enable-newlib-reent-check-verify --enable-newlib-mb
  run newlib-make make MAKEINFO=true -j"$JOBS" CFLAGS_FOR_TARGET="$TARGET_PATHS -O2 -ffunction-sections -fdata-sections"
  run newlib-install make MAKEINFO=true install
}

build_newlib_nano() {
  log "newlib-nano $NEWLIB_VERSION"
  fresh newlib-nano
  run nano-configure "$WORK/src/newlib/configure" --prefix="$NANO" "${NEWLIB_COMMON[@]}" \
    --enable-newlib-reent-check-verify \
    --enable-newlib-reent-small --disable-newlib-fvwrite-in-streamio \
    --disable-newlib-fseek-optimization --disable-newlib-wide-orient \
    --enable-newlib-nano-malloc --disable-newlib-unbuf-stream-opt \
    --enable-lite-exit --enable-newlib-global-atexit --enable-newlib-nano-formatted-io
  run nano-make make MAKEINFO=true -j"$JOBS" CFLAGS_FOR_TARGET="$TARGET_PATHS -Os -ffunction-sections -fdata-sections"
  run nano-install make MAKEINFO=true install
}

# Target libraries (libbacktrace, libgfortran, ...) run real link tests at
# configure time; bare-metal newlib needs the nosys stubs for those, as in
# xPack's gcc-cross.sh. The flag only affects configure-time probes.
build_gcc_final() {
  log "gcc $GCC_VERSION final (C, C++, Fortran + runtime libraries)"
  fresh gcc-final
  run gcc2-configure gcc_configure "$PREFIX" "$SYSROOT" \
    --enable-languages=c,c++,fortran --with-headers=yes
  run gcc2-make make MAKEINFO=true -j"$JOBS" \
    INHIBIT_LIBC_CFLAGS="-DUSE_TM_CLONE_REGISTRY=0" \
    LDFLAGS_FOR_TARGET="--specs=nosys.specs" \
    CFLAGS_FOR_TARGET="$TARGET_PATHS -O2 -ffunction-sections -fdata-sections" \
    CXXFLAGS_FOR_TARGET="$TARGET_PATHS -O2 -ffunction-sections -fdata-sections"
  run gcc2-install make MAKEINFO=true install
}

build_libstdcxx_nano() {
  log "libstdc++ against newlib-nano"
  fresh gcc-nano
  run gccnano-configure gcc_configure "$NANO" "$NANO/$TARGET" \
    --enable-languages=c,c++ --with-headers=yes
  run gccnano-make make MAKEINFO=true -j"$JOBS" all-target-libstdc++-v3 \
    INHIBIT_LIBC_CFLAGS="-DUSE_TM_CLONE_REGISTRY=0" \
    LDFLAGS_FOR_TARGET="--specs=nosys.specs" \
    CFLAGS_FOR_TARGET="$TARGET_PATHS -Os -ffunction-sections -fdata-sections" \
    CXXFLAGS_FOR_TARGET="$TARGET_PATHS -Os -ffunction-sections -fdata-sections -fno-exceptions"
  run gccnano-install make MAKEINFO=true install-target-libstdc++-v3
}

merge_nano() {
  log "merge newlib-nano / libstdc++-nano into the toolchain"
  local line dir src dst
  while IFS= read -r line; do
    dir=${line%%;*}
    src="$NANO/$TARGET/lib/$dir"; dst="$SYSROOT/lib/$dir"
    for pair in libc:libc_nano libg:libg_nano librdimon:librdimon_nano \
                libstdc++:libstdc++_nano libsupc++:libsupc++_nano; do
      if [[ -f $src/${pair%%:*}.a ]]; then
        cp "$src/${pair%%:*}.a" "$dst/${pair##*:}.a"
      elif [[ ${pair%%:*} == libc || ${pair%%:*} == libstdc++ ]]; then
        echo "missing $src/${pair%%:*}.a" >&2; exit 1
      fi
    done
  done < <("$PREFIX/bin/$TARGET-gcc" -print-multi-lib)
  mkdir -p "$SYSROOT/include/newlib-nano"
  cp "$NANO/$TARGET/include/newlib.h" "$SYSROOT/include/newlib-nano/newlib.h"
}

# ------------------------------------- host tools only (macOS, Linux arm64,
# Windows): target libraries come from --libs-from
build_host_tools() {
  log "copy target libraries from $LIBS_FROM"
  rm -rf "$PREFIX"; mkdir -p "$PREFIX"
  cp -a "$LIBS_FROM/." "$PREFIX/"
  # drop the other host's executables/plugins; keep headers, specs, target libs
  rm -rf "$PREFIX/bin" "$PREFIX/libexec" "$PREFIX/$TARGET/bin" "$PREFIX/lib/bfd-plugins" \
         "$PREFIX/package.json" "$PREFIX/README.md" "$PREFIX/BUILD-VERSIONS.txt" \
         "$PREFIX/share/man" "$PREFIX/share/info" "$PREFIX/share/licenses"
  rm -rf "$PREFIX/lib/gcc/$TARGET/$GCC_VERSION/plugin"
  rm -f "$PREFIX"/lib/libcc1.*

  build_binutils
  build_gdb

  log "gcc $GCC_VERSION host tools for ${HOST:-$TAG}"
  fresh gcc-host
  run gcch-configure gcc_configure "$PREFIX" "$SYSROOT" \
    --enable-languages=c,c++,fortran --with-headers=yes
  # libcc1 (GDB's `compile` command) as in a full build; not on Windows
  local extra_all="" extra_install=""
  if [[ -z $HOST ]]; then extra_all=all-libcc1; extra_install=install-libcc1; fi
  run gcch-make make MAKEINFO=true -j"$JOBS" all-gcc all-lto-plugin $extra_all
  run gcch-install make MAKEINFO=true install-gcc install-lto-plugin $extra_install
}

# --------------------------------------------------------------- finishing
cleanup_and_strip() {
  log "cleanup and strip"
  rm -rf "$PREFIX/share/info" "$PREFIX/share/man"
  find "$PREFIX" -name '*.la' -delete
  local f
  while IFS= read -r -d '' f; do
    case "$(file -b "$f")" in
      *executable*) "$STRIP" "$f" 2>/dev/null || true ;;
    esac
  done < <(find "$PREFIX/bin" "$PREFIX/$TARGET/bin" "$PREFIX/libexec" -type f -print0)
  cp "$ROOT/scripts/versions.env" "$PREFIX/BUILD-VERSIONS.txt"
  local n lic
  for n in gcc binutils gdb newlib gmp mpfr mpc isl expat; do
    mkdir -p "$PREFIX/share/licenses/$n"
    for lic in "$WORK/src/$n"/COPYING* "$WORK/src/$n"/LICENSE*; do
      if [[ -f $lic ]]; then cp "$lic" "$PREFIX/share/licenses/$n/"; fi
    done
  done
}

# Nothing that can be linked into firmware may contain this machine's build
# paths (see TARGET_PATHS). Debug info is only counted: libgfortran compiles
# its Fortran sources with a fixed FCFLAGS (-g -O2), outside TARGET_PATHS.
# Only meaningful where the target libraries were built, not with --libs-from.
check_target_paths() {
  [[ -z $LIBS_FROM ]] || return 0
  log "check target libraries for build paths"
  local t="$WORK/pathcheck" f bad=() dbg=0
  mkdir -p "$t"
  while IFS= read -r -d '' f; do
    LC_ALL=C grep -qaF "$WORK/" "$f" || continue
    "$PREFIX/bin/$TARGET-objcopy" --strip-debug "$f" "$t/stripped"
    if LC_ALL=C grep -qaF "$WORK/" "$t/stripped"; then bad+=("${f#"$PREFIX"/}"); else dbg=$((dbg + 1)); fi
  done < <(find "$PREFIX/lib/gcc/$TARGET" "$PREFIX/$TARGET/lib" -type f \( -name '*.a' -o -name '*.o' \) -print0)
  echo "files with build paths in debug info only: $dbg"
  if [[ ${#bad[@]} -gt 0 ]]; then
    echo "build paths ($WORK/) outside debug info in:" >&2
    printf '  %s\n' "${bad[@]:0:20}" >&2
    exit 1
  fi
}

verify_native() {
  [[ -z $HOST ]] || return 0
  log "verify"
  local gcc="$PREFIX/bin/$TARGET-gcc" t="$WORK/verify"
  mkdir -p "$t"
  "$gcc" --version | head -1
  printf '#include <stdio.h>\nint main(void){printf("%%d\\n",1);return 0;}\n' > "$t/a.c"
  printf '#include <vector>\nint main(){std::vector<int> v{1,2};return v[1];}\n' > "$t/b.cpp"
  for specs in "" "--specs=nano.specs"; do
    "$gcc" -mcpu=cortex-m4 -mthumb -mfloat-abi=hard -mfpu=fpv4-sp-d16 $specs --specs=nosys.specs \
      "$t/a.c" -o "$t/a.elf" 2>/dev/null
    "$PREFIX/bin/$TARGET-g++" -mcpu=cortex-m0plus -mthumb $specs --specs=nosys.specs \
      "$t/b.cpp" -o "$t/b.elf" 2>/dev/null
  done
  printf 'program t\n  print *, 1\nend program t\n' > "$t/c.f90"
  "$PREFIX/bin/$TARGET-gfortran" -mcpu=cortex-m4 -mthumb --specs=nosys.specs "$t/c.f90" -o "$t/c.elf" 2>/dev/null
  "$PREFIX/bin/$TARGET-gdb" --batch -ex 'show version' "$t/a.elf" | head -1
  echo "multilibs: $("$gcc" -print-multi-lib | wc -l | tr -d ' ')"
}

pack() {
  [[ $PACK == 1 ]] || return 0
  log "pack"
  local sys_args=() s
  for s in $SYSTEMS; do sys_args+=(--system "$s"); done
  python3 "$ROOT/scripts/pack_dir.py" "$PREFIX" "${sys_args[@]}" \
    --pkg-version "$PKG_VERSION" --gcc-version "$GCC_VERSION" \
    --description "GNU toolchain for Arm Cortex-M, -R and -A processors (GCC $GCC_VERSION, binutils $BINUTILS_VERSION, newlib $NEWLIB_VERSION, GDB $GDB_VERSION; built from source)"
}

# --------------------------------------------------------------------- main
log "arm-none-eabi GCC $GCC_VERSION for $TAG (${HOST:-native}), $JOBS jobs -> $PKG_VERSION"
START=$SECONDS
for n in gcc binutils gdb newlib gmp mpfr mpc isl expat; do fetch "$n"; done
if [[ $FETCH_ONLY == 1 ]]; then log "sources ready in $SRC_CACHE"; exit 0; fi
if [[ $CLEAN == 1 || ! -d $WORK/stamps ]]; then
  rm -rf "$BUILD" "$DEPS" "$NANO" "$PREFIX" "$WORK/stamps"
fi

step deps build_deps
if [[ -n $LIBS_FROM ]]; then
  if [[ -n $HOST ]]; then
    export PATH="$LIBS_FROM/bin:$PATH"   # build-machine arm-none-eabi tools, same version
  else
    export PATH="$PREFIX/bin:$PATH"
  fi
  step host-tools build_host_tools
else
  export PATH="$PREFIX/bin:$PATH"
  step binutils build_binutils
  step gdb build_gdb
  step gcc-stage1 build_gcc_stage1
  step newlib build_newlib
  step newlib-nano build_newlib_nano
  step gcc-final build_gcc_final
  step libstdcxx-nano build_libstdcxx_nano
  step merge-nano merge_nano
fi
cleanup_and_strip
check_target_paths
verify_native
pack
log "done in $(( (SECONDS - START) / 60 )) min"
