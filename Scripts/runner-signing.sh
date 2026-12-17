#!/bin/bash
set -euo pipefail
[[ "${RUNNER_ENVIRONMENT:-}" == github-hosted && "${RUNNER_OS:-}" == macOS ]] || exit 1

keychain="$MODASHOT_SIGNING_DIR/modaShot.keychain-db"
certificate="$RUNNER_TEMP/modaShot.cer"
identity=$(<"$MODASHOT_SIGNING_DIR/identity.sha1")
[[ "$identity" =~ ^[A-Fa-f0-9]{40}$ ]] || exit 1

# 仅在一次性跑机中配置自签证书的代码签名信任。
security list-keychains -d user -s "$keychain" "$HOME/Library/Keychains/login.keychain-db"
security unlock-keychain -p "$(<"$MODASHOT_SIGNING_DIR/unlock")" "$keychain"
security find-certificate -c 'modaShot Build Signing' -p "$keychain" > "$certificate"
sudo -n security add-trusted-cert -d -r trustRoot -p codeSign -k /Library/Keychains/System.keychain "$certificate"
security find-identity -v -p codesigning "$keychain" | grep -F "$identity" >/dev/null
