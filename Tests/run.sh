#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
qa=$(git config --local --get modashot.testDir 2>/dev/null || true)
qa="${MODASHOT_TEST_DIR:-${qa:-$PWD/.build/tests}}"
mkdir -p "$qa"
sparkle=$(bash Scripts/sparkle.sh)
trap 'rm -rf "$sparkle"' EXIT
ditto Resources/en.lproj "$sparkle/en.lproj"
ditto Resources/zh-Hans.lproj "$sparkle/zh-Hans.lproj"
files=()
for file in Sources/modaShot/*.swift; do
    if [[ "$file" != */main.swift ]]; then
        files+=("$file")
    fi
done
swiftc -whole-module-optimization -num-threads 3 -target arm64-apple-macos15.0 \
    -parse-as-library -F "$sparkle" -framework Sparkle \
    -Xlinker -rpath -Xlinker "$sparkle" \
    "${files[@]}" Tests/Smoke.swift Tests/Professional.swift Tests/Reliability.swift -o "$sparkle/Smoke"
"$sparkle/Smoke" "$qa/proof" "$@"
