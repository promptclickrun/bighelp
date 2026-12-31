#!/bin/bash
set -euo pipefail
export PATH="$HOME/.cargo/bin:$PATH"
export CARGO_TARGET_DIR="$PROJECT_TEMP_DIR/tinyasr"
cd "$SRCROOT/Vendor/TinyASR"
libs=()
for arch in $ARCHS; do
    case "$PLATFORM_NAME-$arch" in
        iphoneos-arm64) target=aarch64-apple-ios ;;
        iphonesimulator-arm64) target=aarch64-apple-ios-sim ;;
        macosx-arm64) target=aarch64-apple-ios-macabi ;;
        macosx-x86_64) target=x86_64-apple-ios-macabi ;;
        xros-arm64) target=aarch64-apple-visionos ;;
        xrsimulator-arm64) target=aarch64-apple-visionos-sim ;;
        *) echo "error: Unsupported TinyASR platform $PLATFORM_NAME-$arch"; exit 1 ;;
    esac
    cargo build --frozen --release --features c-api --target "$target"
    libs+=("$CARGO_TARGET_DIR/$target/release/libtinyasr.a")
done
mkdir -p "$BUILT_PRODUCTS_DIR"
xcrun lipo -create "${libs[@]}" -output "$BUILT_PRODUCTS_DIR/libtinyasr.a"
