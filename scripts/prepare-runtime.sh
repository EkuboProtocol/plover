#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .cache/runtime/bin .build dist
scripts/prepare-monero.sh
scripts/prepare-tor.sh
xcrun clang -mmacosx-version-min=14.0 -Wall -Wextra -Werror -Os scripts/guardian.c -o .cache/runtime/bin/guardian
