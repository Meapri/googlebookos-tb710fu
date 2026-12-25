#!/usr/bin/env bash
# Cross-compile gb_tablet_mode_bridge for Android API 35 AArch64 (16KB/64KB page aligned PIE).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${SCRIPT_DIR}/gb_tablet_mode_bridge.c"
OUT="${1:-/tmp/gb_tablet_mode_bridge}"

NDK="${ANDROID_NDK_HOME:-${HOME}/Library/Android/sdk/ndk/27.1.12297006}"
if [[ ! -d "${NDK}" ]]; then
  echo "ERROR: Android NDK r27b not found at '${NDK}'. Set ANDROID_NDK_HOME." >&2
  exit 1
fi

HOST_OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
case "${HOST_OS}" in
  darwin) PREBUILT="darwin-x86_64" ;;
  linux)  PREBUILT="linux-x86_64" ;;
  *)      echo "ERROR: unsupported host OS '${HOST_OS}'" >&2; exit 1 ;;
esac

TOOLCHAIN="${NDK}/toolchains/llvm/prebuilt/${PREBUILT}/bin"
CC="${TOOLCHAIN}/aarch64-linux-android35-clang"
STRIP="${TOOLCHAIN}/llvm-strip"
READELF="${TOOLCHAIN}/llvm-readelf"

if [[ ! -x "${CC}" ]]; then
  echo "ERROR: compiler not found: ${CC}" >&2
  exit 1
fi

mkdir -p "$(dirname "${OUT}")"

"${CC}" \
  -std=c11 \
  -O2 \
  -Wall -Wextra -Werror -Wpedantic \
  -fPIE -pie \
  -fstack-protector-strong \
  -D_FORTIFY_SOURCE=2 \
  -Wl,-z,relro,-z,now,-z,noexecstack,-z,max-page-size=65536 \
  -o "${OUT}" \
  "${SRC}" \
  -llog

if [[ -x "${STRIP}" ]]; then
  "${STRIP}" --strip-unneeded "${OUT}"
fi

echo "Built: ${OUT} ($(wc -c < "${OUT}" | tr -d ' ') bytes)"
if [[ -x "${READELF}" ]]; then
  "${READELF}" -h "${OUT}" | grep -E "Class:|Machine:|Type:"
  "${READELF}" -l "${OUT}" | grep -E "Type|LOAD"
  "${READELF}" -d "${OUT}" | grep -E "NEEDED|FLAGS"
fi
