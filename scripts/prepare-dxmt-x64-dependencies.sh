#!/usr/bin/env bash
# BoxedVN - fetch pinned inputs needed to build DXMT x86-64 PE DLLs.
#
# Source repositories are checked out by commit. Binary SDKs are verified by
# SHA-256 before extraction and are used only as build inputs.
#
# Usage:
#   scripts/prepare-dxmt-x64-dependencies.sh [--third-party-dir DIR] [--force]

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
source "${BOXEDVN_SCRIPT_DIR}/dependencies.fex64.lock.sh"

FORCE=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --third-party-dir) [[ $# -ge 2 ]] || die "--third-party-dir needs a value"; BOXEDVN_THIRD_PARTY="$2"; shift 2 ;;
        --force) FORCE=1; shift ;;
        -h|--help) sed -n '2,9p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "Unknown argument '$1'. Run with --help." ;;
    esac
done
require_command git
require_command curl
require_command tar

if command -v sha256sum >/dev/null 2>&1; then
    checksum() { sha256sum "$1" | awk '{print $1}'; }
elif command -v shasum >/dev/null 2>&1; then
    checksum() { shasum -a 256 "$1" | awk '{print $1}'; }
else
    die "Neither sha256sum nor shasum is available."
fi

case "$(uname -s)" in
    Darwin)
        MINGW_PLATFORM="macos-universal"
        MINGW_URL="${BOXEDVN_LLVM_MINGW_URL}"
        MINGW_SHA256="${BOXEDVN_LLVM_MINGW_SHA256}"
        ;;
    Linux)
        MINGW_PLATFORM="ubuntu-22.04-x86_64"
        MINGW_URL="${BOXEDVN_LLVM_MINGW_UBUNTU_URL}"
        MINGW_SHA256="${BOXEDVN_LLVM_MINGW_UBUNTU_SHA256}"
        ;;
    *)
        die "Unsupported host OS: $(uname -s)"
        ;;
esac

FEX64_DIR="${BOXEDVN_THIRD_PARTY}/fex64"
TOOLCHAINS="${FEX64_DIR}/toolchains"
mkdir -p "${TOOLCHAINS}"

fetch_args=(--third-party-dir "${BOXEDVN_THIRD_PARTY}" --component dxmt)
[[ ${FORCE} -eq 1 ]] && fetch_args+=(--force)
bash "${BOXEDVN_SCRIPT_DIR}/fetch-fex64-dependencies.sh" "${fetch_args[@]}"

fetch_archive() {
    local url="$1" path="$2" expected="$3" actual
    if [[ -f "${path}" ]]; then
        actual="$(checksum "${path}" | awk '{print $1}')"
        [[ "${actual}" == "${expected}" ]] && { ok "cached: $(basename "${path}")"; return 0; }
        warn "Checksum mismatch for ${path}; downloading again."
        rm -f "${path}"
    fi
    curl --fail --location --show-error --silent --retry 3 --retry-delay 2 \
        --output "${path}.partial" "${url}" || die "Download failed: ${url}"
    actual="$(checksum "${path}.partial" | awk '{print $1}')"
    [[ "${actual}" == "${expected}" ]] \
        || die "Checksum mismatch for ${url}: expected ${expected}, got ${actual}."
    mv "${path}.partial" "${path}"
    ok "verified: $(basename "${path}")"
}

MINGW_NAME="llvm-mingw-${BOXEDVN_LLVM_MINGW_VERSION}-ucrt-${MINGW_PLATFORM}"
MINGW_ROOT="${TOOLCHAINS}/${MINGW_NAME}"
MINGW_ARCHIVE="${TOOLCHAINS}/${MINGW_NAME}.tar.xz"
if [[ ${FORCE} -eq 1 || ! -x "${MINGW_ROOT}/bin/x86_64-w64-mingw32-clang" ]]; then
    fetch_archive "${MINGW_URL}" "${MINGW_ARCHIVE}" \
        "${MINGW_SHA256}"
    rm -rf "${MINGW_ROOT}"; tar -xJf "${MINGW_ARCHIVE}" -C "${TOOLCHAINS}"
fi
[[ -x "${MINGW_ROOT}/bin/x86_64-w64-mingw32-clang" ]] \
    || die "llvm-mingw archive did not contain the x86-64 compiler."

WINE_ARCHIVE="${TOOLCHAINS}/wine-${BOXEDVN_DXMT_WINE_SDK_VERSION}.tar.gz"
WINE_ROOT="${TOOLCHAINS}/wine-sdk"
if [[ ${FORCE} -eq 1 || ! -x "${WINE_ROOT}/bin/winebuild" ]]; then
    fetch_archive "${BOXEDVN_DXMT_WINE_SDK_URL}" "${WINE_ARCHIVE}" \
        "${BOXEDVN_DXMT_WINE_SDK_SHA256}"
    rm -rf "${WINE_ROOT}"; mkdir -p "${WINE_ROOT}"
    tar -xzf "${WINE_ARCHIVE}" -C "${WINE_ROOT}"
fi
[[ -x "${WINE_ROOT}/bin/winebuild" ]] \
    || die "Wine SDK archive did not contain bin/winebuild."

# The pinned Wine SDK archive contains macOS tools. Build a native Linux
# winebuild from the matching Wine source before using the SDK on Linux.
if [[ "$(uname -s)" == "Linux" ]]; then
    WINE_SOURCE_ROOT="${TOOLCHAINS}/wine-source"
    WINE_SOURCE_CURRENT=""

    if [[ -d "${WINE_SOURCE_ROOT}/.git" ]]; then
        WINE_SOURCE_CURRENT="$(git -C "${WINE_SOURCE_ROOT}" rev-parse HEAD 2>/dev/null || true)"
    fi

    if [[ ${FORCE} -eq 1 || "${WINE_SOURCE_CURRENT}" != "${BOXEDVN_DXMT_WINE_SOURCE_COMMIT}" ]]; then
        rm -rf "${WINE_SOURCE_ROOT}"
        mkdir -p "${WINE_SOURCE_ROOT}"
        git -C "${WINE_SOURCE_ROOT}" init
        git -C "${WINE_SOURCE_ROOT}" remote add origin https://github.com/3Shain/wine.git
        git -C "${WINE_SOURCE_ROOT}" fetch --depth 1 origin "${BOXEDVN_DXMT_WINE_SOURCE_COMMIT}" \
            || die "Could not fetch the pinned Wine source."
        git -C "${WINE_SOURCE_ROOT}" checkout --detach FETCH_HEAD \
            || die "Could not check out the pinned Wine source."
    fi

    [[ "$(git -C "${WINE_SOURCE_ROOT}" rev-parse HEAD)" == "${BOXEDVN_DXMT_WINE_SOURCE_COMMIT}" ]] \
        || die "Wine source commit does not match the pinned version."

    if [[ ${FORCE} -eq 1 ]] || ! readelf -h "${WINE_SOURCE_ROOT}/tools/winebuild/winebuild" >/dev/null 2>&1; then
        (
            cd "${WINE_SOURCE_ROOT}"
            ./configure --enable-win64 --without-x --without-freetype --disable-tests
            make -C tools/winebuild -j2
        ) || die "Could not build Linux winebuild."

    fi

    readelf -h "${WINE_SOURCE_ROOT}/tools/winebuild/winebuild" >/dev/null 2>&1 \
        || die "Built winebuild is not a valid Linux ELF executable."

    install -m 0755 "${WINE_SOURCE_ROOT}/tools/winebuild/winebuild" \
        "${WINE_ROOT}/bin/winebuild"
    ok "installed native Linux winebuild"
fi

LLVM_ROOT="${FEX64_DIR}/llvm-project"
if [[ ${FORCE} -eq 1 ]]; then rm -rf "${LLVM_ROOT}"; fi
if [[ ! -d "${LLVM_ROOT}/llvm/include/llvm" ]]; then
    git clone --depth 1 --branch "${BOXEDVN_LLVM_TAG}" \
        "${BOXEDVN_LLVM_REPOSITORY}" "${LLVM_ROOT}" \
        || die "Could not fetch LLVM ${BOXEDVN_LLVM_TAG}."
fi
[[ -f "${LLVM_ROOT}/llvm/include/llvm/IR/Module.h" ]] \
    || die "LLVM checkout is incomplete."

ok "DXMT x86-64 build inputs are ready"
