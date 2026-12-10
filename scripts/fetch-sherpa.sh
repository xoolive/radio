#!/bin/sh
# Fetches sherpa-onnx (SenseVoice, for the transcript in Chinese, Cantonese,
# Japanese, Korean and English) as released: its static libraries for macOS
# (universal, ONNX Runtime included, no text-to-speech) joined into one, and
# its C API, as
#   Vendor/SherpaOnnx/CSherpaOnnx.xcframework
set -e
cd "$(dirname "$0")/.."
VERSION="${SHERPA_VERSION:-2.0.4}"
OUT="Vendor/SherpaOnnx/CSherpaOnnx.xcframework"
if [ -f "$OUT/.version" ] && [ "$(cat "$OUT/.version")" = "$VERSION" ]; then
    echo "sherpa-onnx $VERSION already in $OUT"
    exit 0
fi
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
NAME="sherpa-onnx-v$VERSION-osx-universal2-static-no-tts-lib"
curl -fsSL "https://github.com/k2-fsa/sherpa-onnx/releases/download/v$VERSION/$NAME.tar.bz2" | tar xj -C "$WORK"
# Everything but PortAudio (the microphone, not used).
libtool -static -o "$WORK/libsherpa-onnx.a" $(ls "$WORK/$NAME"/lib/*.a | grep -v portaudio) 2>/dev/null
# In a folder of its own: the module maps of all binary targets are copied
# side by side.
mkdir -p "$WORK/headers/CSherpaOnnx"
curl -fsSL "https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/v$VERSION/sherpa-onnx/c-api/c-api.h" -o "$WORK/headers/CSherpaOnnx/c-api.h"
cat > "$WORK/headers/CSherpaOnnx/module.modulemap" <<'EOF'
module CSherpaOnnx {
    header "c-api.h"
    link "c++"
    export *
}
EOF
rm -rf "$OUT"
mkdir -p "$(dirname "$OUT")"
xcodebuild -create-xcframework -library "$WORK/libsherpa-onnx.a" -headers "$WORK/headers" -output "$OUT" >/dev/null
echo "$VERSION" > "$OUT/.version"
echo "sherpa-onnx $VERSION in $OUT"
