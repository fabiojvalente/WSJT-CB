#!/usr/bin/env bash
# Build WSJT-CB for macOS and optionally produce a DragNDrop DMG.
#
# Default: universal binary (x86_64 + arm64) suitable for Intel and Apple Silicon.
# Universal builds compile each architecture separately (Homebrew gfortran is
# single-arch) and merge Mach-O binaries with lipo.
#
# Prerequisites (Homebrew):
#   brew install cmake ninja gcc qt@5 boost fftw hamlib webp
#
# Universal builds on Apple Silicon require a second x86_64 Homebrew at
# /usr/local (install under Rosetta). Single-arch builds need only the native
# Homebrew prefix (/opt/homebrew on Apple Silicon, /usr/local on Intel).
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

CMAKE="${CMAKE:-cmake}"
command -v "${CMAKE}" >/dev/null || die "cmake not found"
command -v ninja >/dev/null || die "ninja not found"
command -v lipo >/dev/null || die "lipo not found"
command -v codesign >/dev/null || die "codesign not found"

FORMULAS=(cmake ninja gcc qt@5 boost fftw hamlib webp)

brew_for_arch() {
  local arch="$1"
  case "${arch}" in
    arm64)
      [[ -x /opt/homebrew/bin/brew ]] || die "arm64 Homebrew not found at /opt/homebrew"
      printf '%s\n' /opt/homebrew/bin/brew
      ;;
    x86_64)
      [[ -x /usr/local/bin/brew ]] || die \
"universal build requires x86_64 Homebrew at /usr/local.

On Apple Silicon, install it under Rosetta:
  arch -x86_64 /bin/bash -c \"\$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)\"

Then install dependencies:
  arch -x86_64 /usr/local/bin/brew install ${FORMULAS[*]}

Or build for this machine only:
  ./scripts/build-macos.sh --arch native"
      printf '%s\n' /usr/local/bin/brew
      ;;
    *)
      die "internal error: unknown brew architecture '${arch}'"
      ;;
  esac
}

native_arch() {
  case "$(uname -m)" in
    x86_64) printf '%s\n' x86_64 ;;
    arm64)  printf '%s\n' arm64 ;;
    *) die "unsupported native architecture: $(uname -m)" ;;
  esac
}

resolve_arch() {
  case "${ARCH}" in
    universal)
      printf '%s\n' universal
      ;;
    native)
      native_arch
      ;;
    x86_64|arm64)
      printf '%s\n' "${ARCH}"
      ;;
    *)
      die "invalid --arch '${ARCH}'; use universal, native, x86_64, or arm64"
      ;;
  esac
}

require_formula() {
  local brew="$1"
  local formula="$2"
  if ! "${brew}" list --formula "${formula}" &>/dev/null; then
    die "missing Homebrew formula '${formula}' for ${brew}; install with: ${brew} install ${formula}"
  fi
}

require_brew_deps() {
  local brew="$1"
  for formula in "${FORMULAS[@]}"; do
    require_formula "${brew}" "${formula}"
  done
}

arch_runner() {
  local arch="$1"
  shift
  if [[ "${arch}" == "x86_64" && "$(uname -m)" == "arm64" ]]; then
    arch -x86_64 "$@"
  else
    "$@"
  fi
}

setup_brew_env() {
  local brew="$1"
  local gcc_prefix qt_prefix

  gcc_prefix="$("${brew}" --prefix gcc)"
  qt_prefix="$("${brew}" --prefix qt@5)"
  export PATH="${gcc_prefix}/bin:${qt_prefix}/bin:${brew%/*}:${PATH}"
  export FC="${FC:-gfortran}"

  command -v gfortran >/dev/null || die "gfortran not found for ${brew} (brew install gcc)"
  command -v qmake >/dev/null || die "qmake not found for ${brew} (brew install qt@5)"
}

cmake_prefix_path() {
  local brew="$1"
  printf '%s;%s;%s;%s' \
    "$("${brew}" --prefix qt@5)" \
    "$("${brew}" --prefix boost)" \
    "$("${brew}" --prefix fftw)" \
    "$("${brew}" --prefix hamlib)"
}

is_macho() {
  local file="$1"
  [[ -f "${file}" ]] || return 1
  file -b "${file}" | grep -q 'Mach-O'
}

sign_app() {
  local app="$1"
  # Bundle fixup and lipo invalidate the linker's ad-hoc signature; arm64
  # binaries with a broken signature are killed at launch by the kernel.
  log "ad-hoc signing ${app##*/}"
  codesign --force --deep --sign - --timestamp=none "${app}"
  codesign --verify --deep --strict "${app}"
}

build_one_arch() {
  local arch="$1"
  local build_subdir="$2"
  local install_prefix="$3"

  local brew cmake_prefix
  brew="$(brew_for_arch "${arch}")"
  require_brew_deps "${brew}"
  setup_brew_env "${brew}"
  cmake_prefix="$(cmake_prefix_path "${brew}")"

  log "configuring ${arch} in ${build_subdir}"
  arch_runner "${arch}" "${CMAKE}" -S "${REPO_ROOT}" -B "${build_subdir}" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES="${arch}" \
    -DCMAKE_PREFIX_PATH="${cmake_prefix}" \
    -DWSJT_SKIP_MANPAGES=ON \
    -DWSJT_GENERATE_DOCS=OFF

  log "building ${arch} with ${JOBS} jobs"
  arch_runner "${arch}" "${CMAKE}" --build "${build_subdir}" -j"${JOBS}"

  if [[ "${SKIP_INSTALL}" -eq 0 ]]; then
    log "installing ${arch} to ${install_prefix}"
    rm -rf "${install_prefix}"
    arch_runner "${arch}" "${CMAKE}" --install "${build_subdir}" --prefix "${install_prefix}"
  fi
}

merge_universal_install() {
  local arm64_install="$1"
  local x86_install="$2"
  local out_install="$3"
  local app_name="wsjtcb.app"

  [[ -d "${arm64_install}/${app_name}" ]] || die "missing ${arm64_install}/${app_name}"
  [[ -d "${x86_install}/${app_name}" ]] || die "missing ${x86_install}/${app_name}"

  log "merging universal app bundle into ${out_install}"
  rm -rf "${out_install}"
  mkdir -p "${out_install}"
  cp -a "${arm64_install}/." "${out_install}/"

  local rel merged=0
  while IFS= read -r -d '' file; do
    rel="${file#${arm64_install}/${app_name}/}"
    local arm64_file="${arm64_install}/${app_name}/${rel}"
    local x86_file="${x86_install}/${app_name}/${rel}"
    local out_file="${out_install}/${app_name}/${rel}"

    if is_macho "${arm64_file}"; then
      [[ -f "${x86_file}" ]] || die "missing x86_64 counterpart for ${rel}"
      is_macho "${x86_file}" || die "x86_64 file is not Mach-O: ${rel}"
      lipo -create "${arm64_file}" "${x86_file}" -output "${out_file}"
      merged=$((merged + 1))
    fi
  done < <(find "${arm64_install}/${app_name}" -type f -print0)

  log "lipo-merged ${merged} Mach-O files"

  sign_app "${out_install}/${app_name}"

  local exe="${out_install}/${app_name}/Contents/MacOS/wsjtcb"
  [[ -x "${exe}" ]] || die "universal install failed: ${exe} not found"
  log "universal $(file -b "${exe}")"
  lipo -info "${exe}"
  if [[ -f "${out_install}/${app_name}/Contents/MacOS/jt9" ]]; then
    lipo -info "${out_install}/${app_name}/Contents/MacOS/jt9"
  fi
}

build_universal() {
  [[ "$(uname -m)" == "arm64" ]] || die \
"universal builds require Apple Silicon with both Homebrew prefixes (/opt/homebrew and /usr/local).
On Intel Mac, use: ./scripts/build-macos.sh --arch x86_64"

  local arm64_build="${REPO_ROOT}/${BUILD_DIR}/arm64"
  local x86_build="${REPO_ROOT}/${BUILD_DIR}/x86_64"
  local arm64_install="${REPO_ROOT}/${BUILD_DIR}/install-arm64"
  local x86_install="${REPO_ROOT}/${BUILD_DIR}/install-x86_64"
  local out_install="${REPO_ROOT}/${BUILD_DIR}/install"

  brew_for_arch arm64 >/dev/null
  brew_for_arch x86_64 >/dev/null
  require_brew_deps "$(brew_for_arch arm64)"
  require_brew_deps "$(brew_for_arch x86_64)"

  build_one_arch arm64 "${arm64_build}" "${arm64_install}"
  build_one_arch x86_64 "${x86_build}" "${x86_install}"

  if [[ "${SKIP_INSTALL}" -eq 0 ]]; then
    merge_universal_install "${arm64_install}" "${x86_install}" "${out_install}"
    APP="${out_install}/wsjtcb.app"
  fi
}

build_single() {
  local arch="$1"
  local build_subdir="${REPO_ROOT}/${BUILD_DIR}"
  local install_prefix="${REPO_ROOT}/${BUILD_DIR}/install"

  brew_for_arch "${arch}" >/dev/null
  build_one_arch "${arch}" "${build_subdir}" "${install_prefix}"

  if [[ "${SKIP_INSTALL}" -eq 0 ]]; then
    APP="${install_prefix}/wsjtcb.app"
    EXE="${APP}/Contents/MacOS/wsjtcb"
    [[ -x "${EXE}" ]] || die "install failed: ${EXE} not found"
    log "installed $(file -b "${EXE}")"
    lipo -info "${EXE}"
    sign_app "${APP}"
  fi
}

RESOLVED_ARCH="$(resolve_arch)"

cd "${REPO_ROOT}"

if [[ "${CLEAN}" -eq 1 ]]; then
  log "removing ${BUILD_DIR}"
  rm -rf "${BUILD_DIR}"
fi

APP=""
if [[ "${RESOLVED_ARCH}" == "universal" ]]; then
  build_universal
else
  build_single "${RESOLVED_ARCH}"
fi

if [[ "${MAKE_DMG}" -eq 1 ]]; then
  [[ "${SKIP_INSTALL}" -eq 0 ]] || die "--dmg requires install; omit --skip-install"
  log "creating DragNDrop DMG with cpack"
  local_cpack_dir="${BUILD_DIR}"
  if [[ "${RESOLVED_ARCH}" == "universal" ]]; then
    local_cpack_dir="${BUILD_DIR}/arm64"
  fi
  # Package the fixed-up, signed install tree; letting cpack re-run the
  # install rules would rebuild a single-arch app in the staging area and
  # invalidate its signature again.
  (cd "${local_cpack_dir}" && cpack -G DragNDrop \
    -D CPACK_INSTALL_CMAKE_PROJECTS= \
    -D "CPACK_INSTALLED_DIRECTORIES=${REPO_ROOT}/${BUILD_DIR}/install;/")
  log "DMG written under ${local_cpack_dir}/"
  ls -1 "${local_cpack_dir}"/*.dmg 2>/dev/null || true
fi

log "done"
if [[ "${SKIP_INSTALL}" -eq 0 && -n "${APP}" ]]; then
  printf 'Run: open %s\n' "${APP}"
fi
