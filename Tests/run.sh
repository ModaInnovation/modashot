#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
qa=$(git config --local --get modashot.testDir 2>/dev/null || true)
qa="${MODASHOT_TEST_DIR:-${qa:-$PWD/.build/tests}}"
mkdir -p "$qa"

infra_ref="${MODA_INFRA_REF:-ba15abdaaaf92920cf18a5378ed4285e8c4420cc}"
infra_repo="${MODA_INFRA_REPO:-https://github.com/ModaInnovation/.github.git}"
cache_key=$(printf '%s' "$infra_ref" | tr -c 'A-Za-z0-9._-' '_')
cache_dir="$PWD/.build/moda-infra-${cache_key}"

find_infra() {
    local candidate
    for candidate in "${MODA_INFRA_DIR:-}" "$PWD/_moda-infra"; do
        if [[ -n "$candidate" && -f "$candidate/scripts/macos/sparkle.sh" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    if [[ -f "$PWD/../.github/scripts/macos/sparkle.sh" ]] && \
        [[ "$(git -C "$PWD/../.github" rev-parse HEAD 2>/dev/null || true)" == "$infra_ref" ]]; then
        printf '%s\n' "$PWD/../.github"
        return 0
    fi
    if [[ -f "$cache_dir/scripts/macos/sparkle.sh" ]]; then
        printf '%s\n' "$cache_dir"
        return 0
    fi
    return 1
}

if ! infra=$(find_infra); then
    mkdir -p .build
    temp=$(mktemp -d .build/moda-infra.XXXXXX)
    trap 'rm -rf "$temp"' EXIT
    git init -q "$temp"
    git -C "$temp" remote add origin "$infra_repo"
    git -C "$temp" sparse-checkout set scripts/macos
    git -C "$temp" fetch --depth 1 --filter=blob:none origin "$infra_ref"
    git -C "$temp" checkout -q FETCH_HEAD
    if [[ ! -d "$cache_dir" ]]; then
        mv "$temp" "$cache_dir"
    else
        rm -rf "$temp"
    fi
    trap - EXIT
    infra="$cache_dir"
fi

sparkle=$(bash "$infra/scripts/macos/sparkle.sh")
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
