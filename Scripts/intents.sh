#!/bin/bash
set -euo pipefail

resolve_path() {
    case "$1" in
        /*) printf '%s\n' "$1" ;;
        *) printf '%s\n' "$PWD/$1" ;;
    esac
}

validate_metadata_dir() {
    local dir=$1
    local links actionsdata
    if [[ -L "$dir" ]]; then
        echo "Metadata.appintents 禁止为符号链接：$dir" >&2
        return 1
    fi
    if [[ ! -d "$dir" ]]; then
        echo "Metadata.appintents 必须是目录：$dir" >&2
        return 1
    fi
    if ! links=$(find -P "$dir" -type l); then
        echo "无法检查 Metadata.appintents 符号链接：$dir" >&2
        return 1
    fi
    if [[ -n "$links" ]]; then
        echo "Metadata.appintents 包含非法符号链接：$dir" >&2
        return 1
    fi
    actionsdata="$dir/extract.actionsdata"
    if [[ -L "$actionsdata" || ! -f "$actionsdata" ]]; then
        echo "Metadata.appintents 缺少有效的 extract.actionsdata：$actionsdata" >&2
        return 1
    fi
    if ! grep -aq 'StartCaptureIntent' "$actionsdata"; then
        echo "Metadata.appintents 未包含 StartCaptureIntent：$actionsdata" >&2
        return 1
    fi
}

app=$(resolve_path "$1")
work=$(resolve_path "$2")
sparkle=$(resolve_path "$3")
resources="$app/Contents/Resources"
metadata_dir="$resources/Metadata.appintents"
values="$work/modaShot.swiftconstvalues"

if [[ -L "$metadata_dir" || -e "$metadata_dir" ]]; then
    validate_metadata_dir "$metadata_dir"
    echo "复用已预置的 Metadata.appintents：$metadata_dir"
    exit 0
fi

prebuilt_dir=""
if [[ -n "${MODA_PREBUILT:-}" ]]; then
    prebuilt_dir=$(dirname "$(resolve_path "$MODA_PREBUILT")")
elif [[ -n "${MODASHOT_PREBUILT:-}" ]]; then
    prebuilt_dir=$(dirname "$(resolve_path "$MODASHOT_PREBUILT")")
elif [[ -n "${MODA_PREBUILT_DIR:-}" ]]; then
    prebuilt_dir=$(resolve_path "$MODA_PREBUILT_DIR")
fi

if [[ -n "$prebuilt_dir" && ( -L "$prebuilt_dir/Metadata.appintents" || -e "$prebuilt_dir/Metadata.appintents" ) ]]; then
    prebuilt_intents="$prebuilt_dir/Metadata.appintents"
    validate_metadata_dir "$prebuilt_intents"
    mkdir -p "$resources"
    ditto --noextattr --norsrc "$prebuilt_intents" "$metadata_dir"
    validate_metadata_dir "$metadata_dir"
    echo "复用预编译目录中的 Metadata.appintents：$prebuilt_intents"
    exit 0
fi

if ! xcrun --find appintentsmetadataprocessor >/dev/null 2>&1; then
    if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
        echo "缺少快捷指令元数据工具。" >&2
        exit 1
    fi
    echo "本机构建需完整 Xcode 才能注册系统快捷指令。" >&2
    exit 0
fi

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
    # 独立的 swiftc 也需要 ModaDiagnostics 依赖的 C 模块映射。Swift Build 和原生 SwiftPM 的产物布局不同。
    if [[ "$bin_dir" == */Products/Release ]]; then
        diagnostics_map="${bin_dir%/Products/Release}/Intermediates.noindex/GeneratedModuleMaps/CModaDiagnostics.modulemap"
    else
        diagnostics_map="$bin_dir/CModaDiagnostics.build/module.modulemap"
    fi
    if [[ ! -f "$diagnostics_map" ||
          ( ! -e "$bin_dir/ModaDesign.swiftmodule" && ! -e "$bin_dir/Modules/ModaDesign.swiftmodule" ) ]]; then
        swift build -c release --arch arm64 --package-path "$repo_root" --scratch-path "$scratch"
    fi
    extra_flags+=(-I "$bin_dir" -F "$bin_dir" -Xcc "-fmodule-map-file=$diagnostics_map")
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
validate_metadata_dir "$metadata_dir"
