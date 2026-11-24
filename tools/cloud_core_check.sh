#!/bin/bash
# Builds and runs tools/cloud_core_check.m on this Mac. Arguments pass through; see that file.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
xcrun clang -fobjc-arc -fmodules -Wall -Werror -o build/cloud_core_check tools/cloud_core_check.m shims/AppKit/HadesCloudCore.m -lz
build/cloud_core_check "$@"
