#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR/preview-web"

if [[ ! -d node_modules ]]; then
  npm ci --no-audit --no-fund
fi

npm run build
