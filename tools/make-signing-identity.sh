#!/bin/bash
# 一次性创建本机专用的自签代码签名身份 "VoltLite Dev",供 build.sh 使用。
#
# 背景:临时签名(ad-hoc)按构建哈希(cdhash)识别 App,每次构建都不一样,macOS 会把新构建当成
# 另一个 App,"输入监控"等授权随之失效,要重新到系统设置里授权。改用固定的自签证书后,系统按
# "证书 + bundle ID"识别 App,重新构建不再丢授权(切换后的第一个构建仍需重新授权一次)。
#
# 产物(都在 ~/Library/Keychains/ 下,不加入钥匙串搜索列表):
#   VoltLite-signing.keychain-db   专用钥匙串,含私钥与证书
#   VoltLite-signing.password      该钥匙串的口令(仅本人可读),build.sh 用它解锁后签名
# 它只是本机的开发签名身份,不用于分发。
set -euo pipefail

NAME="VoltLite Dev"
KC="$HOME/Library/Keychains/VoltLite-signing.keychain-db"
PASS_FILE="$HOME/Library/Keychains/VoltLite-signing.password"

# 自签证书不在系统信任列表里(签名不需要信任),find-identity 的 -v 只列受信任身份,这里不能用
if security find-identity -p codesigning "$KC" 2>/dev/null | grep -q "\"$NAME\""; then
    echo "自签身份 \"$NAME\" 已存在,无需重复创建"
    exit 0
fi
[[ -e "$KC" ]] && { echo "钥匙串已存在但其中没有 \"$NAME\": $KC"; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
# 代码签名证书:数字签名用途 + codeSigning 扩展用途
cat > "$TMP/ext.cnf" <<EOF
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/ext.cnf" \
        -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
KC_PASS=$(openssl rand -hex 24)
P12_PASS=$(openssl rand -hex 24)
openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -out "$TMP/id.p12" -passout "pass:$P12_PASS"

security create-keychain -p "$KC_PASS" "$KC"
security unlock-keychain -p "$KC_PASS" "$KC"
security import "$TMP/id.p12" -k "$KC" -P "$P12_PASS" -T /usr/bin/codesign
# 允许 codesign 无提示地使用这把私钥
security set-key-partition-list -S apple-tool:,apple: -s -k "$KC_PASS" "$KC" >/dev/null
(umask 077; printf '%s' "$KC_PASS" > "$PASS_FILE")

echo "已创建自签身份 \"$NAME\":"
security find-identity -p codesigning "$KC" 2>&1 | sed -n '/Matching identities/,/identities found/p'
