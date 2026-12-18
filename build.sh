#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
output_dir=$(git config --local --get modashot.outputDir 2>/dev/null || true)
output_dir="${MODASHOT_OUTPUT_DIR:-${output_dir:-$PWD/.build/release}}"
signing_dir=$(git config --local --get modashot.signingDir 2>/dev/null || true)
signing_dir="${MODASHOT_SIGNING_DIR:-${signing_dir:-$HOME/Library/Application Support/modaShot/Signing}}"
identity_file="$signing_dir/identity.sha1"
keychain="$signing_dir/modaShot.keychain-db"
if [[ -z "${MODASHOT_SIGN_IDENTITY:-}" ]]; then
    if [[ ! -s "$identity_file" || ! -s "$keychain" || ! -s "$signing_dir/unlock" ]]; then
        echo "首次本机构建请运行 ./setup-signing.sh 创建签名身份。" >&2
        exit 1
    fi
    identity=$(<"$identity_file")
    if [[ ! "$identity" =~ ^[A-Fa-f0-9]{40}$ ]]; then
        echo "modaShot 签名指纹格式错误。" >&2
        exit 1
    fi
    printf -v requirement 'identifier "com.modashot.capture" and certificate leaf = H"%s"' "$identity"
fi
mkdir -p "$output_dir" .build
work=$(mktemp -d .build/package.XXXXXX)
sparkle=$(bash Scripts/sparkle.sh)
stage="$work/disk"
app="$stage/modaShot.app"
icons="$work/modaShot.iconset"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$icons"
trap 'rm -rf "$work" "$sparkle"' EXIT

executable="$app/Contents/MacOS/modaShot"
if [[ -n "${MODASHOT_PREBUILT:-}" ]]; then
    [[ $(lipo -archs "$MODASHOT_PREBUILT") == arm64 ]]
    install -m 755 "$MODASHOT_PREBUILT" "$executable"
else
    bash Scripts/compile.sh "$sparkle" "$executable"
fi
for size in 16 32 128 256 512; do
    sips -s format png -z "$size" "$size" Resources/modaShot.png --out "$icons/icon_${size}x${size}.png" >/dev/null
    sips -s format png -z "$((size * 2))" "$((size * 2))" Resources/modaShot.png --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$app/Contents/Resources/modaShot.icns"
cp -X Resources/Info.plist "$app/Contents/Info.plist"
cp -X Resources/Lago.jpg "$app/Contents/Resources/"
cp -X Resources/Outfit.ttf Resources/Outfit-OFL.txt "$app/Contents/Resources/"
for locale in en zh-Hans; do
    ditto --noextattr --norsrc "Resources/$locale.lproj" "$app/Contents/Resources/$locale.lproj"
done
if xcrun --find appintentsmetadataprocessor >/dev/null 2>&1; then
    bash Scripts/intents.sh "$app" "$work" "$sparkle"
elif [[ -n "${GITHUB_ACTIONS:-}" ]]; then
    echo "缺少快捷指令元数据工具。" >&2
    exit 1
else
    echo "本机构建需完整 Xcode 才能注册系统快捷指令。" >&2
fi
ditto --noextattr --norsrc Resources/Sounds "$app/Contents/Resources/Sounds"
# 在输出目录暂存签名，避免云盘的 Finder 元数据进入应用包。
assembled=$(mktemp -d "$output_dir/.package.XXXXXX")
trap 'rm -rf "$work" "$assembled" "$sparkle"' EXIT
ditto --noextattr --norsrc "$app" "$assembled/modaShot.app"
app="$assembled/modaShot.app"
mkdir -p "$app/Contents/Frameworks"
ditto --noextattr --norsrc --arch arm64 "$sparkle/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
cp -X "$sparkle/LICENSE" "$app/Contents/Resources/Sparkle-LICENSE.txt"
codesign --verify --strict --deep "$app/Contents/Frameworks/Sparkle.framework"
if [[ -n "${MODASHOT_SIGN_IDENTITY:-}" ]]; then
    codesign --force --options runtime --timestamp --sign "$MODASHOT_SIGN_IDENTITY" "$app"
else
    (
        /usr/bin/security unlock-keychain -p "$(<"$signing_dir/unlock")" "$keychain"
        trap '/usr/bin/security lock-keychain "$keychain"' EXIT
        /usr/bin/codesign --force --timestamp=none --keychain "$keychain" --sign "$identity" -r="designated => $requirement" "$app"
    )
    codesign --verify --strict -R="$requirement" "$app"
fi
codesign --verify --strict --deep "$app"
ln -s /Applications "$assembled/Applications"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
name="modaShot-$version-arm64.dmg"
hdiutil create -quiet -volname modaShot -srcfolder "$assembled" -format UDZO -fs HFS+ "$work/$name"
hdiutil verify -quiet "$work/$name"
ditto --norsrc --noextattr "$app" "$output_dir/modaShot.app"
codesign --verify --strict "$output_dir/modaShot.app"
mv "$work/$name" "$output_dir/$name"
echo "$output_dir/$name"
