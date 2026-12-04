#!/bin/bash
# 构建 VoltLite.app
#   ./build.sh          正式构建(不输出诊断日志)
#   ./build.sh --debug  诊断构建(日志输出到 stderr,可用 `2> /tmp/voltlite.log` 查看)
# 产物: build/VoltLite.app
set -euo pipefail
cd "$(dirname "$0")"

MODE=release
[[ "${1:-}" == "--debug" ]] && MODE=debug

APP=build/VoltLite.app
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# 部署目标:不指定时编译器默认用当前系统版本,产物只能在最新系统上运行。
# 下限 15.0 由 SwiftUI 的 onScrollGeometryChange 决定(14.x 编译不过);按本机架构编译
FLAGS=(-O -target "$(uname -m)-apple-macos15.0" -framework AppKit -framework ServiceManagement -framework SwiftUI
       -framework IOKit -framework CoreFoundation)
[[ "$MODE" == debug ]] && FLAGS+=(-D DEBUG)

# 入口文件必须叫 main.swift(含顶层代码)
swiftc "${FLAGS[@]}" Sources/main.swift Sources/Providers.swift -o "$APP/Contents/MacOS/VoltLite"

cp Info.plist "$APP/Contents/Info.plist"
cp Resources/fonts/*.ttf "$APP/Contents/Resources/"

# 签名:本机建过自签身份(tools/make-signing-identity.sh)就用它——签名稳定,重新构建后"输入监控"等系统授权
# 仍然有效;否则退回临时签名(ad-hoc 每次构建签名都变,授权要重新授予)
SIGN_KC="$HOME/Library/Keychains/VoltLite-signing.keychain-db"
SIGN_PASS_FILE="$HOME/Library/Keychains/VoltLite-signing.password"
if [[ -f "$SIGN_KC" && -f "$SIGN_PASS_FILE" ]]; then
    security unlock-keychain -p "$(cat "$SIGN_PASS_FILE")" "$SIGN_KC"
    codesign --force --keychain "$SIGN_KC" --sign "VoltLite Dev" "$APP"
    codesign -d -r- "$APP" 2>&1 | grep designated || true
else
    codesign --force --sign - "$APP" >/dev/null 2>&1 || true
    echo "提示:未创建自签身份,本次为临时签名,重新构建后系统授权会失效;运行 tools/make-signing-identity.sh 可一次性解决"
fi

echo "已生成 $APP($MODE)"
