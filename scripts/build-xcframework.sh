#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PROFILE="release"
MACOS_ONLY=0
HOST_ARCH=0

for arg in "$@"; do
  case "$arg" in
    debug|release) PROFILE="$arg" ;;
    --macos-only) MACOS_ONLY=1 ;;
    --host-arch) HOST_ARCH=1 ;;
    -h|--help)
      echo "usage: $0 [debug|release] [--macos-only] [--host-arch]" >&2
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      echo "usage: $0 [debug|release] [--macos-only] [--host-arch]" >&2
      exit 2
      ;;
  esac
done

MAC_RUST_TARGET="aarch64-apple-darwin"
if [ "$HOST_ARCH" -eq 1 ] && [ "$(uname -m)" = "x86_64" ]; then
  MAC_RUST_TARGET="x86_64-apple-darwin"
fi

CARGO_FLAG=""
TARGET_SUBDIR="debug"
if [ "$PROFILE" = "release" ]; then
  CARGO_FLAG="--release"
  TARGET_SUBDIR="release"
fi

if [ "$MACOS_ONLY" -eq 1 ]; then
  echo "==> Building nyaterminal-core for macOS (14.0+, $MAC_RUST_TARGET) ($PROFILE)..."
  MACOSX_DEPLOYMENT_TARGET=14.0 cargo build $CARGO_FLAG -p nyaterminal-core --target "$MAC_RUST_TARGET"
else
  echo "==> Building nyaterminal-core for macOS (14.0+), iOS (18.0+), and iOS Simulator (18.0+) ($PROFILE)..."
  MACOSX_DEPLOYMENT_TARGET=14.0 cargo build $CARGO_FLAG -p nyaterminal-core --target aarch64-apple-darwin
  IPHONEOS_DEPLOYMENT_TARGET=18.0 cargo build $CARGO_FLAG -p nyaterminal-core --target aarch64-apple-ios
  IPHONEOS_DEPLOYMENT_TARGET=18.0 cargo build $CARGO_FLAG -p nyaterminal-core --target aarch64-apple-ios-sim
fi

MAC_LIB="target/$MAC_RUST_TARGET/$TARGET_SUBDIR/libnyaterminal_core.a"
IOS_LIB="target/aarch64-apple-ios/$TARGET_SUBDIR/libnyaterminal_core.a"
SIM_LIB="target/aarch64-apple-ios-sim/$TARGET_SUBDIR/libnyaterminal_core.a"

GEN_DIR="apple/Packages/NyaTerminalKit/Sources/NyaCore/Generated"
HDR_DIR="target/xcframework-headers"
OUT_XCF="apple/Packages/NyaTerminalKit/Frameworks/NyaTerminalCoreFFI.xcframework"

rm -rf "$GEN_DIR" "$HDR_DIR" "$OUT_XCF"
mkdir -p "$GEN_DIR" "$HDR_DIR" "$(dirname "$OUT_XCF")"

echo "==> Generating UniFFI Swift bindings..."
# Pass `--no-format` so generated Swift bindings are byte-for-byte deterministic across
# developer Macs and CI runners regardless of whether `swiftformat` is installed in PATH.
cargo run -p uniffi-bindgen -- generate \
  --no-format \
  --library "$MAC_LIB" \
  --language swift \
  --out-dir "$GEN_DIR"

# Move generated C header + fast-path C header into unified modulemap for XCFramework
mv "$GEN_DIR/nyaterminal_coreFFI.h" "$HDR_DIR/nyaterminal_coreFFI.h"
cp "crates/nyaterminal-core/include/nyaterminal_fastpath.h" "$HDR_DIR/nyaterminal_fastpath.h"
rm -f "$GEN_DIR/nyaterminal_coreFFI.modulemap"

cat > "$HDR_DIR/module.modulemap" <<'EOF'
module nyaterminal_coreFFI {
    header "nyaterminal_coreFFI.h"
    header "nyaterminal_fastpath.h"
    export *
}
EOF

echo "==> Creating NyaTerminalCoreFFI.xcframework..."
if [ "$MACOS_ONLY" -eq 1 ]; then
  xcodebuild -create-xcframework \
    -library "$MAC_LIB" -headers "$HDR_DIR" \
    -output "$OUT_XCF"
else
  xcodebuild -create-xcframework \
    -library "$MAC_LIB" -headers "$HDR_DIR" \
    -library "$IOS_LIB" -headers "$HDR_DIR" \
    -library "$SIM_LIB" -headers "$HDR_DIR" \
    -output "$OUT_XCF"
fi

echo "==> Done: $OUT_XCF"
