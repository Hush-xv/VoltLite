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

FLAGS=(-O -framework AppKit -framework ServiceManagement -framework SwiftUI
       -framework IOKit -framework CoreFoundation)
[[ "$MODE" == debug ]] && FLAGS+=(-D DEBUG)

# 入口文件必须叫 main.swift(含顶层代码)
swiftc "${FLAGS[@]}" Sources/main.swift Sources/Providers.swift -o "$APP/Contents/MacOS/VoltLite"

cp Info.plist "$APP/Contents/Info.plist"
cp Resources/fonts/*.ttf "$APP/Contents/Resources/"

# 本机 ad-hoc 签名(不涉及开发者证书)
codesign --force --sign - "$APP" >/dev/null 2>&1 || true

echo "已生成 $APP($MODE)"
