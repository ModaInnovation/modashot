#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
qa=$(git config --local --get modashot.testDir 2>/dev/null || true)
qa="${MODASHOT_TEST_DIR:-${qa:-$PWD/.build/tests}}"
mkdir -p "$qa"
export MODASHOT_TEST_PROOF_DIR="$qa/proof"
export MODASHOT_TEST_ARGS="$*"
swift test
