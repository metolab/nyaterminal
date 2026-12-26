#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

X86_ONLY=0
if [ "${1:-}" = "--x86_64-only" ]; then
  X86_ONLY=1
fi

# Configure musl cross-linkers explicitly here (rather than hardcoding macOS Homebrew names
# in `.cargo/config.toml`) so both macOS cross-compiles and native Linux musl builds work cleanly.
if [ -z "${CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER:-}" ]; then
  if command -v x86_64-linux-musl-gcc >/dev/null 2>&1; then
    export CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER="x86_64-linux-musl-gcc"
    export CC_x86_64_unknown_linux_musl="${CC_x86_64_unknown_linux_musl:-x86_64-linux-musl-gcc}"
  elif command -v musl-gcc >/dev/null 2>&1 && [ "$(uname -m)" = "x86_64" ]; then
    export CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER="musl-gcc"
    export CC_x86_64_unknown_linux_musl="${CC_x86_64_unknown_linux_musl:-musl-gcc}"
  fi
fi

if [ -z "${CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER:-}" ]; then
  if command -v aarch64-linux-musl-gcc >/dev/null 2>&1; then
    export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER="aarch64-linux-musl-gcc"
    export CC_aarch64_unknown_linux_musl="${CC_aarch64_unknown_linux_musl:-aarch64-linux-musl-gcc}"
  elif command -v musl-gcc >/dev/null 2>&1 && [ "$(uname -m)" = "aarch64" ]; then
    export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER="musl-gcc"
    export CC_aarch64_unknown_linux_musl="${CC_aarch64_unknown_linux_musl:-musl-gcc}"
  fi
fi

echo "==> Building React admin UI..."
(cd web && { [ -d node_modules ] || npm ci; } && npm run build)

echo "==> Cross-compiling static Linux x86_64 binaries..."
cargo build --release --target x86_64-unknown-linux-musl -p nyaterminald -p nyaterminal-relay -p nyaterminal-cli

if [ "$X86_ONLY" -eq 0 ]; then
  echo "==> Cross-compiling static Linux aarch64 binaries..."
  cargo build --release --target aarch64-unknown-linux-musl -p nyaterminald -p nyaterminal-relay -p nyaterminal-cli
  ls -lh \
    target/x86_64-unknown-linux-musl/release/nyaterminald \
    target/x86_64-unknown-linux-musl/release/nyaterminal-relay \
    target/x86_64-unknown-linux-musl/release/nyaterminal-cli \
    target/aarch64-unknown-linux-musl/release/nyaterminald \
    target/aarch64-unknown-linux-musl/release/nyaterminal-relay \
    target/aarch64-unknown-linux-musl/release/nyaterminal-cli
else
  ls -lh \
    target/x86_64-unknown-linux-musl/release/nyaterminald \
    target/x86_64-unknown-linux-musl/release/nyaterminal-relay \
    target/x86_64-unknown-linux-musl/release/nyaterminal-cli
fi
