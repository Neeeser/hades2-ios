#!/bin/zsh
# Build and run the Mac-side unit tests for shim logic that has no iOS dependency.
set -euo pipefail
cd "${0:A:h}"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
for t in *_test.c; do
  clang -Wall -Werror -framework CoreGraphics -o "$out/${t%.c}" "$t"
  "$out/${t%.c}"
done
