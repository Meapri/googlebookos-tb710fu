#!/usr/bin/env bash
# Build static RRO APK (/product/overlay/Tb710fuRotationOverlay.apk) against R2 framework-res.apk.
# Requires aapt2 + zipalign + apksigner from Android SDK build-tools, plus a signing key.
set -euo pipefail

if [[ $# -lt 2 ]]; then
    echo "Usage: $0 <path/to/r2-framework-res.apk> <out-unsigned-or-signed.apk> [pkcs8-key.pk8 cert.x509.pem]" >&2
    exit 2
fi

FRAMEWORK_RES="$1"
OUT_APK="$2"
KEY_PK8="${3:-}"
CERT_PEM="${4:-}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

find_tool() {
    local name="$1"
    if command -v "$name" >/dev/null 2>&1; then
        command -v "$name"
        return 0
    fi
    local candidate
    for candidate in \
        "${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}/build-tools"/*/"$name"; do
        if [[ -x "$candidate" ]]; then
            echo "$candidate"
            return 0
        fi
    done
    echo "Missing required Android build-tool: $name" >&2
    exit 1
}

AAPT2="$(find_tool aapt2)"
ZIPALIGN="$(find_tool zipalign)"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

"$AAPT2" compile --dir "$SCRIPT_DIR/res" -o "$TMP/res.zip"
"$AAPT2" link \
    -I "$FRAMEWORK_RES" \
    --manifest "$SCRIPT_DIR/AndroidManifest.xml" \
    -o "$TMP/unaligned.apk" \
    --min-sdk-version 37 \
    --target-sdk-version 37 \
    "$TMP/res.zip"

"$ZIPALIGN" -f 4 "$TMP/unaligned.apk" "$TMP/aligned.apk"

if [[ -n "$KEY_PK8" && -n "$CERT_PEM" ]]; then
    APKSIGNER="$(find_tool apksigner)"
    "$APKSIGNER" sign \
        --key "$KEY_PK8" \
        --cert "$CERT_PEM" \
        --out "$OUT_APK" \
        "$TMP/aligned.apk"
    "$APKSIGNER" verify --verbose "$OUT_APK" >/dev/null
else
    cp "$TMP/aligned.apk" "$OUT_APK"
    echo "Note: generated unsigned aligned APK (sign with platform/product key before repacking)." >&2
fi

echo "Built RRO APK: $OUT_APK"
