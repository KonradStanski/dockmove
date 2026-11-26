#!/bin/zsh
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "$0")" && pwd)"
cd "$ROOT"
exec bazel build -c opt //:dockmove //:dockmove-payload.dylib
