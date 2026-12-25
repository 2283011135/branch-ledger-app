#!/bin/bash
# build.sh —— 编译「分支看板」Mac App 并组装 .app bundle
#
#   ./build.sh            编译 + 组装 dist/BranchDeck.app
#   ./build.sh --run      顺带启动
#   ./build.sh --selftest 组装后跑端到端自检（真实 SQLite + 真实 git + 真实 WebView）
#
# 依赖：Xcode 命令行工具（xcrun swiftc）、系统 libsqlite3。不需要第三方库。

set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="BranchDeck"
DISPLAY_NAME="分支看板"
BUNDLE_ID="com.hzr.branchdeck"
# 版本号：默认见 VERSION_DEFAULT（单独一行，方便 package.sh 读取），
# 可用环境变量 VERSION 覆盖 —— package.sh 与 GitHub Actions 会传，
# 保证 Info.plist 里的版本 == 安装包文件名里的版本。
VERSION_DEFAULT="0.3.3"
VERSION="${VERSION:-$VERSION_DEFAULT}"

DIST="dist"
APP="$DIST/$APP_NAME.app"
CONTENTS="$APP/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"

echo "=== 0/6 JS 语法预检 ==="
# ★ 这一步不是可有可无的：自检 harness 是 Swift 的多行字符串字面量，
#   Swift 会**先解一层转义**再把它注入 JS —— 源码里写「反斜杠 + n」会变成**真换行**，
#   进到 JS 就是字符串里的裸换行（语法错误）。而「按原文提取再 node --check」看不见这一层，
#   于是「检查通过、一跑才崩」。tools/jscheck.py 会先按 Swift 规则解一层再 check。
#   没有 node（或 python3）就跳过，不阻塞编译。详见 AGENTS.md 6.2 / 7.2。
if command -v python3 >/dev/null 2>&1; then
  if ! python3 tools/jscheck.py; then
    echo "    编译中止：先把上面报的 JS 语法问题修掉"
    exit 1
  fi
else
  echo "    (没有 python3，跳过预检)"
fi

echo "=== 1/6 编译 Swift ==="
mkdir -p "$MACOS_DIR" "$RES_DIR"
xcrun swiftc -O \
  -target "$(uname -m)-apple-macos12.0" \
  -o "$MACOS_DIR/$APP_NAME" \
  src/*.swift \
  -framework Cocoa -framework WebKit -lsqlite3
echo "    产物：$MACOS_DIR/$APP_NAME  ($(stat -f%z "$MACOS_DIR/$APP_NAME") bytes)"

echo "=== 2/6 拷贝资源 ==="
cp resources/index.html "$RES_DIR/index.html"
echo "    index.html  ($(stat -f%z "$RES_DIR/index.html") bytes)"

echo "=== 3/6 生成图标 ==="
#  源图必须是 1024×1024 —— icns 里 icon_512x512@2x.png 那一档要 1024px。
#  源图小于 1024 会被 sips **插值放大**，256@2x / 512 / 512@2x 三档全是糊的：
#  2026-10-15 实测过，源图 256 → icns 里 1024 档是 4 倍放大，整个 icns 198737 字节（糊图）。
#  缺失或过小时自动跑 tools/makeicon.swift 重新生成（改图标只改那个脚本顶部的常量）。
ICON_SRC="resources/logo.png"
ICON_W="$(sips -g pixelWidth "$ICON_SRC" 2>/dev/null | awk '/pixelWidth/{print $2}' || true)"
if [ -z "$ICON_W" ] || [ "$ICON_W" -lt 1024 ]; then
  if [ -f tools/makeicon.swift ] && command -v swift >/dev/null 2>&1; then
    echo "    源图缺失或小于 1024（当前 ${ICON_W:-无}）→ 重新生成"
    swift tools/makeicon.swift >/dev/null 2>&1 || true
    ICON_W="$(sips -g pixelWidth "$ICON_SRC" 2>/dev/null | awk '/pixelWidth/{print $2}' || true)"
  fi
  if [ -z "$ICON_W" ] || [ "$ICON_W" -lt 1024 ]; then
    echo "    ✗ $ICON_SRC 必须是 1024×1024（当前 ${ICON_W:-缺失}）"
    echo "      修复：swift tools/makeicon.swift"
    exit 1
  fi
fi
if command -v iconutil >/dev/null 2>&1; then
  ISTMP="$(mktemp -d)/AppIcon.iconset"
  mkdir -p "$ISTMP"
  #  10 个标准档位。64px 那一档的标准文件名是 icon_32x32@2x.png，
  #  以前循环里的 sz=64 产出的 icon_64x64*.png 是非标准命名，iconutil 直接忽略。
  for sz in 16 32 128 256 512; do
    sips -z $sz $sz "$ICON_SRC" --out "$ISTMP/icon_${sz}x${sz}.png" >/dev/null 2>&1
    sips -z $((sz*2)) $((sz*2)) "$ICON_SRC" --out "$ISTMP/icon_${sz}x${sz}@2x.png" >/dev/null 2>&1
  done
  if iconutil -c icns "$ISTMP" -o "$RES_DIR/AppIcon.icns" >/dev/null 2>&1; then
    echo "    AppIcon.icns（源图 ${ICON_W}×${ICON_W}）"
  else
    echo "    (图标转换失败，用系统默认图标)"
  fi
  rm -rf "$(dirname "$ISTMP")"
else
  echo "    (跳过：没有 iconutil)"
fi

echo "=== 5/6 写 Info.plist ==="
cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>                 <string>$APP_NAME</string>
  <key>CFBundleDisplayName</key>          <string>$DISPLAY_NAME</string>
  <key>CFBundleExecutable</key>           <string>$APP_NAME</string>
  <key>CFBundleIdentifier</key>           <string>$BUNDLE_ID</string>
  <key>CFBundlePackageType</key>          <string>APPL</string>
  <key>CFBundleShortVersionString</key>   <string>$VERSION</string>
  <key>CFBundleVersion</key>              <string>$VERSION</string>
  <key>CFBundleIconFile</key>             <string>AppIcon</string>
  <key>LSMinimumSystemVersion</key>       <string>12.0</string>
  <key>NSHighResolutionCapable</key>      <true/>
  <key>LSApplicationCategoryType</key>    <string>public.app-category.developer-tools</string>
  <key>NSRequiresAquaSystemAppearance</key><false/>
</dict>
</plist>
PLIST
plutil -lint "$CONTENTS/Info.plist" >/dev/null && echo "    plutil OK"

echo "=== 6/6 签名（ad-hoc，本机自用够） ==="
codesign --force --deep --sign - "$APP" 2>/dev/null && echo "    ad-hoc 签名完成" || echo "    (签名失败，仍可直接运行)"

echo
echo "完成：$(pwd)/$APP"

if [ "${1:-}" = "--selftest" ]; then
  echo
  echo "=== 端到端自检 ==="
  "$MACOS_DIR/$APP_NAME" --selftest
elif [ "${1:-}" = "--run" ]; then
  open "$APP"
fi
