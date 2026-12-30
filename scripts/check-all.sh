#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> 1/7 Testing & building React admin UI (web/)..."
(cd web && npm ci && npm test && npm run build)

echo "==> 2/7 Testing & building PreviewWeb assets (preview-web/)..."
(cd preview-web && npm ci && npm run typecheck && npm test)
./scripts/build-preview-assets.sh
git diff --exit-code apple/Packages/NyaTerminalKit/Sources/NyaFilesUI/Resources/PreviewWeb

echo "==> 3/7 Checking shell syntax, Rust formatting, and clippy (-D warnings)..."
sh -n crates/nyaterminal-relay/src/install.sh
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings

echo "==> 4/7 Building binaries and running Rust workspace unit & integration tests..."
cargo build -p nyaterminald -p nyaterminal-relay -p nyaterminal-cli
cargo test --workspace

echo "==> 5/7 Building universal Apple XCFramework (macOS + iOS + iOS Simulator)..."
./scripts/build-xcframework.sh release
git diff --exit-code apple/Packages/NyaTerminalKit/Sources/NyaCore/Generated/nyaterminal_core.swift

echo "==> 6/7 Running libghostty-spm + NyaTerminalKit Swift tests & building NyaTerminalMac + NyaTerminalIOS..."
swift test --package-path apple/Packages/libghostty-spm \
  --filter "TerminalWakeupDraw|TerminalSmoothScrollSettlerVelocity|TerminalLifecycle"
swift test --package-path apple/Packages/NyaTerminalKit
(
  cd apple
  xcodegen generate
  plutil -lint Apps/NyaTerminalMac/Info.plist
  plutil -lint Apps/NyaTerminalIOS/Info.plist
  xcodebuild -project NyaTerminal.xcodeproj -scheme NyaTerminalMac \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath build/mac \
    CODE_SIGNING_ALLOWED=NO build | tail -n 5
  xcodebuild -project NyaTerminal.xcodeproj -scheme NyaTerminalIOS \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath build/ios \
    CODE_SIGNING_ALLOWED=NO build | tail -n 5
)

echo "==> 7/7 Cross-compiling static Linux binaries..."
if command -v x86_64-linux-musl-gcc >/dev/null 2>&1 || command -v musl-gcc >/dev/null 2>&1; then
  ./scripts/build-linux.sh --x86_64-only
else
  echo "SKIP: musl cross-compiler not installed on this machine."
fi

echo "==> ALL CHECKS PASSED!"
