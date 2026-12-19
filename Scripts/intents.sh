#!/bin/bash
set -euo pipefail

if ! xcrun --find appintentsmetadataprocessor >/dev/null 2>&1; then
    if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
        echo "缺少快捷指令元数据工具。" >&2
        exit 1
    fi
    echo "本机构建需完整 Xcode 才能注册系统快捷指令。" >&2
    exit 0
fi

resolve_path() {
    case "$1" in
        /*) printf '%s\n' "$1" ;;
        *) printf '%s\n' "$PWD/$1" ;;
    esac
}

app=$(resolve_path "$1")
work=$(resolve_path "$2")
sparkle=$(resolve_path "$3")
resources="$app/Contents/Resources"
values="$work/modaShot.swiftconstvalues"

if [[ -f "$PWD/Package.swift" ]]; then
    repo_root="$PWD"
elif [[ -L "$PWD/Sources" ]]; then
    sources_target=$(readlink "$PWD/Sources")
    case "$sources_target" in
        /*) repo_root=$(cd "$(dirname "$sources_target")" && pwd) ;;
        *) repo_root=$(cd "$(dirname "$PWD/$sources_target")" && pwd) ;;
    esac
else
    repo_root="$PWD"
fi

extra_flags=()
if [[ -f "$repo_root/Package.swift" ]]; then
    scratch="${MODA_SWIFTPM_SCRATCH_PATH:-$repo_root/.build/release-spm}"
    case "$scratch" in
        /*) ;;
        *) scratch="$repo_root/$scratch" ;;
    esac
    bin_dir=$(swift build -c release --arch arm64 --package-path "$repo_root" --scratch-path "$scratch" --show-bin-path)
    if [[ ! -e "$bin_dir/ModaDesign.swiftmodule" && ! -e "$bin_dir/Modules/ModaDesign.swiftmodule" ]]; then
        swift build -c release --arch arm64 --package-path "$repo_root" --scratch-path "$scratch"
        bin_dir=$(swift build -c release --arch arm64 --package-path "$repo_root" --scratch-path "$scratch" --show-bin-path)
    fi
    extra_flags+=(-I "$bin_dir" -F "$bin_dir")
    if [[ -d "$bin_dir/Modules" ]]; then
        extra_flags+=(-I "$bin_dir/Modules")
    fi
fi

# 标签构建可复用主分支的可执行文件，单独提取同一提交的快捷指令声明。
swiftc -typecheck -whole-module-optimization -target arm64-apple-macos15.0 -swift-version 5 \
    -module-name modaShot ${extra_flags[@]+"${extra_flags[@]}"} -F "$sparkle" \
    -Xfrontend -const-gather-protocols-file \
    -Xfrontend Scripts/intent-protocols.json -emit-const-values-path "$values" Sources/modaShot/*.swift
printf '%s\n' "$values" > "$work/values.list"
printf '%s\n' "$PWD"/Sources/modaShot/*.swift > "$work/sources.list"
version=$(xcodebuild -version | awk '/^Build version / {print $3}')
toolchain=$(dirname "$(dirname "$(dirname "$(xcrun --find swiftc)")")")
touch "$work/dependencies.list"
xcrun appintentsmetadataprocessor --toolchain-dir "$toolchain" --xcode-version "$version" \
    --module-name modaShot --sdk-root "$(xcrun --show-sdk-path)" \
    --platform-family macOS --deployment-target 15.0 --target-triple arm64-apple-macos15.0 \
    --bundle-identifier com.modashot.capture --output "$resources" --binary-file "$app/Contents/MacOS/modaShot" \
    --source-file-list "$work/sources.list" --swift-const-vals-list "$work/values.list" \
    --metadata-file-list "$work/dependencies.list" --static-metadata-file-list "$work/dependencies.list" \
    --compile-time-extraction --deployment-aware-processing
grep -aq 'StartCaptureIntent' "$resources/Metadata.appintents/extract.actionsdata"
