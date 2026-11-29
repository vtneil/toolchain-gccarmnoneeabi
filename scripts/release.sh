#!/usr/bin/env bash
#
# Create (or update) the GitHub release for the source-built packages.
#
#   scripts/release.sh DIST_DIR SOURCES_DIR [--target SHA]
#
# DIST_DIR holds the six packages and their .sha256 files, SOURCES_DIR the
# upstream source archives. Versions come from scripts/versions.env. Needs
# `gh` with write access (GH_TOKEN in CI).

set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DIST=$1; SOURCES=$2; shift 2
TARGET_SHA=""
if [[ ${1:-} == --target ]]; then TARGET_SHA=$2; fi

# shellcheck source=versions.env
source "$ROOT/scripts/versions.env"
IFS=. read -r maj min pat <<< "$GCC_VERSION"
PKG_VERSION=$(printf '1.%02d%02d%02d.%s' "$maj" "$min" "$pat" "$PKG_REVISION")
TAG="v${PKG_VERSION}"
REPO=${GITHUB_REPOSITORY:-vtneil/toolchain-gccarmnoneeabi}
BASE="https://github.com/${REPO}/releases/download/${TAG}"

shopt -s nullglob
pkgs=("$DIST"/toolchain-gccarmnoneeabi-*-"$PKG_VERSION".tar.gz)
[[ ${#pkgs[@]} -eq 5 ]] || { echo "expected 5 packages for $PKG_VERSION in $DIST, found ${#pkgs[@]}" >&2; exit 1; }
for f in "${pkgs[@]}"; do
  [[ -f $f.sha256 ]] || { echo "missing $f.sha256" >&2; exit 1; }
  (cd "$(dirname "$f")" && { sha256sum -c "$(basename "$f").sha256" 2>/dev/null || shasum -a 256 -c "$(basename "$f").sha256"; }) >/dev/null \
    || { echo "checksum mismatch: $f" >&2; exit 1; }
done
# every pinned source archive must be attached
while read -r _ name; do
  [[ -f $SOURCES/$name ]] || { echo "missing source archive $name in $SOURCES" >&2; exit 1; }
done < "$ROOT/scripts/sources.sha256"
cp "$ROOT/scripts/sources.sha256" "$SOURCES/SOURCES.sha256"

notes=$(mktemp)
{
  echo "GCC **${GCC_VERSION}** for bare-metal Arm (\`arm-none-eabi\`), built from the upstream GNU sources with the Arm GNU Toolchain's configure options and multilibs, as PlatformIO packages."
  echo
  echo "| Component | Version |"
  echo "|---|---|"
  echo "| GCC (C, C++, Fortran) | ${GCC_VERSION} |"
  echo "| binutils | ${BINUTILS_VERSION} |"
  echo "| newlib / newlib-nano | ${NEWLIB_VERSION} |"
  echo "| GDB | ${GDB_VERSION} |"
  echo "| GMP / MPFR / MPC / ISL / Expat | ${GMP_VERSION} / ${MPFR_VERSION} / ${MPC_VERSION} / ${ISL_VERSION} / ${EXPAT_VERSION} |"
  echo
  echo "| Host | Package |"
  echo "|---|---|"
  for f in "${pkgs[@]}"; do
    n=$(basename "$f")
    sys=${n#toolchain-gccarmnoneeabi-}; sys=${sys%-${PKG_VERSION}.tar.gz}
    hosts=$(echo "$sys" | sed 's/-/`, `/g')
    echo "| \`${hosts}\` | [${n}](${BASE}/${n}) |"
  done
  echo
  echo "Windows arm64 runs the x64 build under Windows' built-in x64 emulation. On Linux, GDB is built without its text UI (TUI)."
  echo
  echo "### Use in \`platformio.ini\`"
  echo
  echo '```ini'
  echo "platform_packages ="
  echo "    toolchain-gccarmnoneeabi @ ${BASE}/toolchain-gccarmnoneeabi-linux_x86_64-${PKG_VERSION}.tar.gz"
  echo '```'
  echo
  echo "Pick the URL for the host that runs PlatformIO. SHA-256 checksums are attached as \`.sha256\` files."
  echo
  echo "### Sources"
  echo
  echo "The upstream source archives used for this build are attached unchanged; \`SOURCES.sha256\` lists their checksums. The build scripts are in this repository at tag \`${TAG}\` (\`scripts/\`)."
  echo
  echo "Every package passed the smoke test on its native GitHub runner: C, C++ and Fortran builds for Cortex-M with newlib and newlib-nano, GDB start-up, and a PlatformIO \`ststm32\` CMSIS build."
} > "$notes"

assets=("${pkgs[@]}" "${pkgs[@]/%/.sha256}" "$SOURCES"/*)
if gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
  gh release upload "$TAG" -R "$REPO" "${assets[@]}" --clobber
  gh release edit "$TAG" -R "$REPO" --notes-file "$notes"
else
  gh release create "$TAG" -R "$REPO" "${assets[@]}" ${TARGET_SHA:+--target "$TARGET_SHA"} \
    --title "GCC ${GCC_VERSION} (built from source) — ${PKG_VERSION}" \
    --notes-file "$notes"
fi
echo "released $TAG: https://github.com/${REPO}/releases/tag/${TAG}"
