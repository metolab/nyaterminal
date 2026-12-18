#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> Building React admin UI..."
(cd web && npm run build)

echo "==> Cross-compiling static Linux x86_64 binaries..."
cargo build --release --target x86_64-unknown-linux-musl -p nyaterminald -p nyaterminal-relay -p nyaterminal-cli

echo "==> Cross-compiling static Linux aarch64 binaries..."
cargo build --release --target aarch64-unknown-linux-musl -p nyaterminald -p nyaterminal-relay -p nyaterminal-cli

ls -lh \
  target/x86_64-unknown-linux-musl/release/nyaterminald \
  target/x86_64-unknown-linux-musl/release/nyaterminal-relay \
  target/aarch64-unknown-linux-musl/release/nyaterminald \
  target/aarch64-unknown-linux-musl/release/nyaterminal-relay
