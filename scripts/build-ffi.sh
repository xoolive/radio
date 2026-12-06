#!/bin/sh
# Builds Radio's Rust libraries (ffi/: desperado-ffi, at the release
# ffi/Cargo.toml names) into one static library and the Swift API:
#   Vendor/RadioFFI/RadioFFI.xcframework
#   Vendor/Desperado/Desperado.swift
# Apple silicon always; Intel too when its Rust target is installed.
# A desperado repository next to this one (or DESPERADO=path) is used
# instead of the release, to work on both together; DESPERADO=release
# keeps the release.
set -e
cd "$(dirname "$0")/.."
ROOT="$PWD"
export MACOSX_DEPLOYMENT_TARGET=14.0
DESPERADO="${DESPERADO:-$ROOT/../desperado}"
if [ "$DESPERADO" != release ] && [ -d "$DESPERADO/crates/desperado-ffi" ]; then
    DESPERADO="$(cd "$DESPERADO" && pwd)"
    echo "desperado from $DESPERADO"
    PATCH="patch.'https://github.com/xoolive/desperado'.desperado-ffi.path=\"$DESPERADO/crates/desperado-ffi\""
    set -- --config "$PATCH"
else
    set --
fi
cd ffi
TARGETS="aarch64-apple-darwin"
rustup target list --installed | grep -q x86_64-apple-darwin && TARGETS="$TARGETS x86_64-apple-darwin"
LIBS=""
for target in $TARGETS; do
    cargo build "$@" --release --lib --target "$target"
    LIBS="$LIBS target/$target/release/libradio_ffi.a"
done
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
lipo -create $LIBS -output "$WORK/libradio_ffi.a"
cargo run "$@" -q --release --bin uniffi-bindgen -- \
    generate --library "target/aarch64-apple-darwin/release/libradio_ffi.a" \
    --language swift --out-dir "$WORK/generated"
mkdir -p "$WORK/headers"
cp "$WORK"/generated/*FFI.h "$WORK/headers/"
cat "$WORK"/generated/*FFI.modulemap > "$WORK/headers/module.modulemap"
rm -rf "$ROOT/Vendor/RadioFFI"
mkdir -p "$ROOT/Vendor/RadioFFI" "$ROOT/Vendor/Desperado"
xcodebuild -create-xcframework -library "$WORK/libradio_ffi.a" -headers "$WORK/headers" \
    -output "$ROOT/Vendor/RadioFFI/RadioFFI.xcframework" >/dev/null
cp "$WORK/generated/desperado_ffi.swift" "$ROOT/Vendor/Desperado/Desperado.swift"
echo "$ROOT/Vendor/RadioFFI/RadioFFI.xcframework"
