#!/usr/bin/env bash
# Build an optional static RRO APK (/product/overlay/GooglebookPortTb710fuAudioOverlay.apk)
# for TB710FU DP/HDMI audio auto-routing and unprocessed mic support.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: build-rro.sh --framework-res PATH --out APK [--key PEM --cert PEM] [--build-tools DIR]

Compiles patches/tb710fu/opt/audio-bt/rro-audio-hdmi against R2 framework-res.apk.
If --key and --cert are supplied, signs with apksigner (v2+v3); otherwise outputs an aligned unsigned APK.
EOF
}

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
FRAMEWORK_RES=""
OUT_APK=""
KEY_PEM=""
CERT_PEM=""
BUILD_TOOLS=""

while [ $# -gt 0 ]; do
  case "$1" in
    --framework-res) FRAMEWORK_RES="$2"; shift 2 ;;
    --out) OUT_APK="$2"; shift 2 ;;
    --key) KEY_PEM="$2"; shift 2 ;;
    --cert) CERT_PEM="$2"; shift 2 ;;
    --build-tools) BUILD_TOOLS="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[ -n "$FRAMEWORK_RES" ] && [ -f "$FRAMEWORK_RES" ] || { echo "Missing --framework-res" >&2; exit 2; }
[ -n "$OUT_APK" ] || { echo "Missing --out" >&2; exit 2; }

if [ -z "$BUILD_TOOLS" ]; then
  for d in "${ANDROID_HOME:-$HOME/Library/Android/sdk}"/build-tools/*; do
    [ -x "$d/aapt2" ] && BUILD_TOOLS="$d"
  done
fi
[ -n "$BUILD_TOOLS" ] && [ -x "$BUILD_TOOLS/aapt2" ] || { echo "Android SDK build-tools (aapt2) not found" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

"$BUILD_TOOLS/aapt2" compile --dir "$SCRIPT_DIR/res" -o "$WORK/res.zip"
"$BUILD_TOOLS/aapt2" link \
  -I "$FRAMEWORK_RES" \
  --manifest "$SCRIPT_DIR/AndroidManifest.xml" \
  --min-sdk-version 37 \
  --target-sdk-version 37 \
  -o "$WORK/unaligned.apk" \
  "$WORK/res.zip"

"$BUILD_TOOLS/zipalign" -f -p 4 "$WORK/unaligned.apk" "$WORK/aligned.apk"

if [ -n "$KEY_PEM" ] || [ -n "$CERT_PEM" ]; then
  [ -f "$KEY_PEM" ] && [ -f "$CERT_PEM" ] || { echo "Both --key and --cert must exist" >&2; exit 2; }
  "$BUILD_TOOLS/apksigner" sign \
    --key "$KEY_PEM" \
    --cert "$CERT_PEM" \
    --v1-signing-enabled false \
    --v2-signing-enabled true \
    --v3-signing-enabled true \
    --out "$OUT_APK" \
    "$WORK/aligned.apk"
  "$BUILD_TOOLS/apksigner" verify "$OUT_APK"
else
  cp "$WORK/aligned.apk" "$OUT_APK"
fi

echo "Built RRO APK: $OUT_APK"
