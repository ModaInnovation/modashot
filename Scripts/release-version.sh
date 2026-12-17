#!/bin/bash
set -euo pipefail

tag=${1:?请提供发布标签}
previous=${2:?请提供上次发布的 appcast.xml}
version=${tag#v}
pattern='^(0|[1-9][0-9]{0,3})\.(0|[1-9][0-9]{0,3})\.(0|[1-9][0-9]{0,3})$'
if [[ "$tag" != v* || ! "$version" =~ $pattern ]]; then
    echo "发布标签应为 v主版本.次版本.修订号。" >&2
    exit 1
fi
last=$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/*[local-name()="shortVersionString"])' "$previous")
build=$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/*[local-name()="version"])' "$previous")
if [[ ! "$last" =~ $pattern || ! "$build" =~ ^[1-9][0-9]{0,8}$ ]]; then
    echo "上次发布的版本信息无效。" >&2
    exit 1
fi
if [[ "$last" == "$version" || $(printf '%s\n' "$last" "$version" | sort -V | tail -1) != "$version" ]]; then
    echo "发布版本 $version 必须高于 ${last}。" >&2
    exit 1
fi
plist=Resources/Info.plist
plutil -replace CFBundleShortVersionString -string "$version" "$plist"
plutil -replace CFBundleVersion -string "$((build + 1))" "$plist"
echo "modaShot ${version}，构建号 $((build + 1))。"
