#!/bin/bash
set -euo pipefail
app=$1
work=$2
sparkle=$3
resources="$app/Contents/Resources"
values="$PWD/$work/modaShot.swiftconstvalues"
# 标签构建可复用主分支的可执行文件，单独提取同一提交的快捷指令声明。
swiftc -typecheck -whole-module-optimization -target arm64-apple-macos15.0 -swift-version 5 \
    -module-name modaShot -F "$sparkle" -Xfrontend -const-gather-protocols-file \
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
