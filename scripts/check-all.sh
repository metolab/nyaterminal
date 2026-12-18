#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> 1/5 Building React admin UI..."
(cd web && npm run build)

echo "==> 2/5 Running Rust workspace unit & integration tests..."
cargo test --workspace

echo "==> 3/5 Building universal Apple XCFramework (macOS + iOS + iOS Simulator)..."
./scripts/build-xcframework.sh release

echo "==> 4/5 Generating Xcode project & building NyaTerminalMac + NyaTerminalIOS..."
(
  cd apple
  xcodegen generate
  xcodebuild -project NyaTerminal.xcodeproj -scheme NyaTerminalMac \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath build/mac \
    CODE_SIGNING_ALLOWED=NO build | tail -n 5
  xcodebuild -project NyaTerminal.xcodeproj -scheme NyaTerminalIOS \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath build/ios \
    CODE_SIGNING_ALLOWED=NO build | tail -n 5
)

echo "==> 5/5 Cross-compiling static Linux x86_64 binaries..."
cargo build --release --target x86_64-unknown-linux-musl -p nyaterminald -p nyaterminal-relay

echo "==> ALL CHECKS PASSED!"
