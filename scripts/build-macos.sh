#!/usr/bin/env bash
# Build WSJT-CB for macOS and optionally produce a DragNDrop DMG.
#
# Default: universal binary (x86_64 + arm64) suitable for Intel and Apple Silicon.
#
# Prerequisites (Homebrew):
#   brew install cmake ninja gcc qt@5 boost fftw hamlib webp
#
# Universal builds require dependencies built for both architectures. On a
# single-arch Homebrew install, use --arch native or --arch x86_64|arm64 instead.
#
# Examples:
#   ./scripts/build-macos.sh
#   ./scripts/build-macos.sh --arch native
#   ./scripts/build-macos.sh --arch x86_64 --dmg
#   ./scripts/build-macos.sh --clean --jobs 8

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: build-macos.sh [OPTIONS]

Options:
  --arch ARCH     Target architecture: universal (default), native, x86_64, arm64
  --build-dir DIR CMake build directory (default: build-macos)
  --jobs N        Parallel build jobs (default: sysctl hw.ncpu)
  --dmg           Run cpack DragNDrop after install
  --clean         Remove build directory before configuring
  --skip-install  Build only; do not run cmake --install
  -h, --help      Show this help

Environment:
  FC              Fortran compiler (default: gfortran from Homebrew gcc)
  CMAKE           CMake executable (default: cmake)
EOF
}

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

ARCH="universal"
BUILD_DIR="build-macos"
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
MAKE_DMG=0
CLEAN=0
SKIP_INSTALL=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch) ARCH="${2:?}"; shift 2 ;;
    --build-dir) BUILD_DIR="${2:?}"; shift 2 ;;
    --jobs) JOBS="${2:?}"; shift 2 ;;
    --dmg) MAKE_DMG=1; shift ;;
    --clean) CLEAN=1; shift ;;
    --skip-install) SKIP_INSTALL=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (try --help)" ;;
  esac
done

[[ "$(uname -s)" == "Darwin" ]] || die "this script must be run on macOS"

find_brew() {
  if [[ -n "${BREW:-}" && -x "${BREW}" ]]; then
    return 0
  fi
  for candidate in /opt/homebrew/bin/brew /usr/local/bin/brew; do
    if [[ -x "${candidate}" ]]; then
      BREW="${candidate}"
      return 0
    fi
  done
  die "Homebrew not found; install from https://brew.sh"
}

find_brew
BREW_PREFIX="$("${BREW}" --prefix)"

require_formula() {
  local formula="$1"
  if ! "${BREW}" list --formula "${formula}" &>/dev/null; then
    die "missing Homebrew formula '${formula}'; install with: brew install ${formula}"
  fi
}

for formula in cmake ninja gcc qt@5 boost fftw hamlib webp; do
  require_formula "${formula}"
done

CMAKE="${CMAKE:-cmake}"
command -v "${CMAKE}" >/dev/null || die "cmake not found"
command -v ninja >/dev/null || die "ninja not found"

GCC_PREFIX="$("${BREW}" --prefix gcc)"
export PATH="${GCC_PREFIX}/bin:$("${BREW}" --prefix qt@5)/bin:${PATH}"
export FC="${FC:-gfortran}"

command -v gfortran >/dev/null || die "gfortran not found (brew install gcc)"
command -v qmake >/dev/null || die "qmake not found (brew install qt@5)"

case "${ARCH}" in
  universal)
    OSX_ARCHITECTURES="x86_64;arm64"
    ;;
  native)
    case "$(uname -m)" in
      x86_64) OSX_ARCHITECTURES="x86_64" ;;
      arm64)  OSX_ARCHITECTURES="arm64" ;;
      *) die "unsupported native architecture: $(uname -m)" ;;
    esac
    ;;
  x86_64|arm64)
    OSX_ARCHITECTURES="${ARCH}"
    ;;
  *)
    die "invalid --arch '${ARCH}'; use universal, native, x86_64, or arm64"
    ;;
esac

lib_is_universal() {
  local lib="$1"
  [[ -f "${lib}" ]] || return 1
  lipo -info "${lib}" 2>/dev/null | grep -q 'Architectures in the fat file'
}

check_universal_deps() {
  [[ "${ARCH}" == "universal" ]] || return 0

  local -a libs=(
    "$("${BREW}" --prefix qt@5)/lib/QtCore.framework/Versions/5/QtCore"
    "$("${BREW}" --prefix boost)/lib/libboost_log.dylib"
    "$("${BREW}" --prefix fftw)/lib/libfftw3f.dylib"
    "$("${BREW}" --prefix hamlib)/lib/libhamlib.dylib"
    "${GCC_PREFIX}/lib/gcc/current/libgfortran.5.dylib"
  )

  local missing=0
  for lib in "${libs[@]}"; do
    if ! lib_is_universal "${lib}"; then
      printf 'warning: not a universal library: %s\n' "${lib}" >&2
      missing=1
    fi
  done

  if [[ "${missing}" -ne 0 ]]; then
    cat >&2 <<EOF
warning: some Homebrew libraries are single-architecture only.
         A universal WSJT-CB build may fail at link time.
         Try: ./scripts/build-macos.sh --arch native
EOF
  fi
}

CMAKE_PREFIX_PATH="$(printf '%s;' \
  "$("${BREW}" --prefix qt@5)" \
  "$("${BREW}" --prefix boost)" \
  "$("${BREW}" --prefix fftw)" \
  "$("${BREW}" --prefix hamlib)" \
)"
CMAKE_PREFIX_PATH="${CMAKE_PREFIX_PATH%;}"

check_universal_deps

cd "${REPO_ROOT}"

if [[ "${CLEAN}" -eq 1 ]]; then
  log "removing ${BUILD_DIR}"
  rm -rf "${BUILD_DIR}"
fi

log "configuring (${OSX_ARCHITECTURES}) in ${BUILD_DIR}"
"${CMAKE}" -S . -B "${BUILD_DIR}" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES="${OSX_ARCHITECTURES}" \
  -DCMAKE_PREFIX_PATH="${CMAKE_PREFIX_PATH}" \
  -DWSJT_SKIP_MANPAGES=ON \
  -DWSJT_GENERATE_DOCS=OFF

log "building with ${JOBS} jobs"
"${CMAKE}" --build "${BUILD_DIR}" -j"${JOBS}"

if [[ "${SKIP_INSTALL}" -eq 0 ]]; then
  log "installing to ${BUILD_DIR}/install"
  rm -rf "${BUILD_DIR}/install"
  "${CMAKE}" --install "${BUILD_DIR}" --prefix "${BUILD_DIR}/install"

  APP="${BUILD_DIR}/install/wsjtcb.app"
  EXE="${APP}/Contents/MacOS/wsjtcb"
  [[ -x "${EXE}" ]] || die "install failed: ${EXE} not found"

  log "installed $(file -b "${EXE}")"
  if [[ "${ARCH}" == "universal" ]]; then
    lipo -info "${EXE}"
    lipo -info "${APP}/Contents/MacOS/jt9"
  fi
fi

if [[ "${MAKE_DMG}" -eq 1 ]]; then
  log "creating DragNDrop DMG with cpack"
  (cd "${BUILD_DIR}" && cpack -G DragNDrop)
  log "DMG written under ${BUILD_DIR}/"
  ls -1 "${BUILD_DIR}"/*.dmg 2>/dev/null || true
fi

log "done"
if [[ "${SKIP_INSTALL}" -eq 0 ]]; then
  printf 'Run: open %s\n' "${APP}"
fi
