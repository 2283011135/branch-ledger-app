#!/bin/bash
# package.sh —— 把 dist/BranchDeck.app 打成可分发的安装包（DMG + ZIP）
#
#   ./package.sh               按 build.sh 的 VERSION_DEFAULT 打包
#   ./package.sh 0.4.0         指定版本号
#   ./package.sh --no-build    不重新编译，直接用现有 dist/
#
# 产物（都在 dist/）：
#   BranchDeck-<版本>.dmg   拖拽安装（里面带「应用程序」快捷方式 + 安装说明；卷标仍是中文名）
#   BranchDeck-<版本>.zip   解压即用（保留签名与 bundle 结构）
#   SHA256SUMS.txt            校验和，发 GitHub Release 时一起贴上

set -euo pipefail
cd "$(dirname "$0")"

VERSION=""
DO_BUILD=1
for arg in "$@"; do
  case "$arg" in
    --no-build) DO_BUILD=0 ;;
    -h|--help) sed -n '2,11p' "$0"; exit 0 ;;
    *) VERSION="$arg" ;;
  esac
done

APP_NAME="BranchDeck"
DISPLAY_NAME="分支看板"
APP="dist/$APP_NAME.app"

if [ -z "$VERSION" ]; then
  VERSION="$(grep -m1 '^VERSION_DEFAULT=' build.sh | cut -d'"' -f2)"
fi

echo "=== 打包 $DISPLAY_NAME v$VERSION ==="

if [ "$DO_BUILD" = "1" ]; then
  VERSION="$VERSION" ./build.sh      # 把版本号透给 build.sh，写进 Info.plist
fi

[ -d "$APP" ] || { echo "找不到 $APP，先跑 ./build.sh" >&2; exit 1; }

echo "--- 校验 bundle ---"
codesign --verify --deep --strict "$APP" 2>/dev/null && echo "    签名有效" || echo "    (未签名/已失效，仍可打包)"

DMG="dist/$APP_NAME-$VERSION.dmg"   # 文件名纯 ASCII：CI 上中文前缀会被丢弃，曾出过 "-0.3.3.dmg"
ZIP="dist/BranchDeck-$VERSION.zip"

# ---------- DMG：拖进「应用程序」完成安装 ----------
echo "--- 制作 DMG ---"
STAGE="$(mktemp -d)/stage"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/应用程序"

cat > "$STAGE/安装说明.txt" <<'TXT'
分支看板 · 安装说明
========================

1) 把 BranchDeck.app 拖到右边「应用程序」文件夹里，就装好了。

2) 第一次打开若提示「无法验证开发者 / 无法打开」——
   这是正常的：此 App 为本地自建，没有 Apple 开发者签名。
   任选一种方式放行：

   a. 在「应用程序」里右键点 BranchDeck.app →「打开」→ 再点一次「打开」；
   b. 或打开「终端」执行一次（只需一次）：
        xattr -dr com.apple.quarantine /Applications/BranchDeck.app

3) 卸载：把 App 拖到废纸篓即可。台账数据另存在下面这个目录，
   想彻底清干净就把它一起删掉：
        ~/Library/Application Support/BranchDeck/

4) 数据不会自动初始化：首次打开是空台账 + 引导页，
   只有点「载入示例数据」才会出现演示内容。
TXT

rm -f "$DMG"
hdiutil create -volname "$DISPLAY_NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$(dirname "$STAGE")"

# ---------- ZIP：解压即用 ----------
echo "--- 制作 ZIP ---"
rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

# ---------- 校验和 ----------
echo "--- 生成 SHA256 ---"
( cd dist && shasum -a 256 "$(basename "$DMG")" "$(basename "$ZIP")" > SHA256SUMS.txt )

echo
echo "=== 产物 ==="
ls -lh "$DMG" "$ZIP" dist/SHA256SUMS.txt | awk '{printf "  %-7s %s\n", $5, $NF}'
echo
cat dist/SHA256SUMS.txt
echo
echo "上传 GitHub Release 时：.dmg（给别人用）+ SHA256SUMS.txt（校验）一起传。"
