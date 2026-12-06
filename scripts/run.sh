#!/bin/sh
# Build the package, wrap the binary in a minimal .app bundle and launch it.
set -e
cd "$(dirname "$0")/.."
CONFIG="${CONFIG:-release}"
# UNIVERSAL=1: Apple silicon and Intel (the Rust library must hold both).
BUILD="-c $CONFIG"
[ -z "$UNIVERSAL" ] || BUILD="$BUILD --arch arm64 --arch x86_64"
swift build $BUILD
APP="build/Radio.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/* "$APP/Contents/Resources/"
cp "$(swift build $BUILD --show-bin-path)/Radio" "$APP/Contents/MacOS/Radio"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Radio</string>
    <key>CFBundleDisplayName</key><string>Radio</string>
    <key>CFBundleIdentifier</key><string>local.radio.app</string>
    <key>CFBundleExecutable</key><string>Radio</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>I/Q recording</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>CFBundleTypeExtensions</key>
            <array><string>raw</string><string>iq</string><string>cu8</string><string>cs16</string><string>cf32</string><string>zst</string><string>wav</string></array>
        </dict>
    </array>
</dict>
</plist>
PLIST
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1)
codesign --force --sign "${IDENTITY:--}" "$APP" >/dev/null 2>&1 || codesign --force --sign - "$APP" >/dev/null 2>&1 || true
# Extra arguments are recordings to open at launch (absolute paths).
[ -n "$NO_OPEN" ] || open "$APP" --args "$@"
