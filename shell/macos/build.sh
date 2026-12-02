#!/usr/bin/env bash
# 把 SwiftPM 产物拼成一个能双击的 .app。
# 没有 Xcode 也能用：这里只依赖 Command Line Tools 的 swift 与 codesign。
set -euo pipefail
cd "$(dirname "$0")"

echo "==> swift build -c release"
swift build -c release

APP="Resfetch.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp .build/release/ResfetchShell "$APP/Contents/MacOS/ResfetchShell"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# 后端与界面打进 bundle，用户拖走 .app 就能用，不必再装一遍 resfetch
RESFETCH_BIN="${RESFETCH_BIN:-../../target/release/resfetch}"
if [ -f "$RESFETCH_BIN" ]; then
  cp "$RESFETCH_BIN" "$APP/Contents/Resources/resfetch"
  chmod +x "$APP/Contents/Resources/resfetch"
  echo "==> 打包后端：$RESFETCH_BIN"
else
  echo "!! 没找到 $RESFETCH_BIN，先 cargo build --release，或用 RESFETCH_BIN=... 指定"
fi

if [ -d ../../ui ]; then
  cp -R ../../ui "$APP/Contents/Resources/ui"
  echo "==> 打包 ui/"
else
  echo '!! 没找到 ui/ 目录，壳启动时会报「找不到 ui/」'
fi

# 自签（ad-hoc）：没证书时也能本地跑；有开发者证书的话把 --sign 换成证书名
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || echo "!! ad-hoc 签名失败（不影响本机运行）"

echo "==> 完成：$(pwd)/$APP"
echo "    第一次打开若被拦，右键 → 打开，或执行：xattr -dr com.apple.quarantine $APP"
