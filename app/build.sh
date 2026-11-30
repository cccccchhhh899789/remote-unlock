#!/bin/bash
# 构建「远程解锁.app」和 DMG
#   ./build.sh              完整构建（App + DMG）
#   ./build.sh --app-only   只出 .app，不打包 DMG
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WS="$(cd "$HERE/.." && pwd)"
BUILD="$HERE/build"
DIST="$WS/release"
APPNAME="远程解锁"
APP="$BUILD/$APPNAME.app"
VERSION="1.0"

ARCHS="-arch x86_64 -arch arm64"
MINV="-mmacosx-version-min=11.0"
CFLAGS="-fobjc-arc -O2 $MINV"

say() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m错误:\033[0m %s\n' "$*" >&2; exit 1; }

[ -f "$HERE/main.m" ] || die "缺 main.m"
[ -f "$WS/老版本/remote-unlock.m" ] || die "缺 $WS/老版本/remote-unlock.m"

rm -rf "$BUILD"
mkdir -p "$BUILD"

say "1/6 编译后台解锁程序（universal）"
clang $ARCHS $CFLAGS -framework Foundation -framework ApplicationServices -framework IOKit \
    "$WS/老版本/remote-unlock.m" -o "$BUILD/remote-unlock-universal"
codesign -s - --force --timestamp=none "$BUILD/remote-unlock-universal" \
    || die "内置二进制签名失败"
# 护栏：旧版二进制不认 --check / --check-ax，对它会真的去解锁。
# 装进去的这份必须是 4.1，否则 App 的体检和授权轮询会误触发解锁。
"$BUILD/remote-unlock-universal" --version | grep -q 'remote-unlock 4\.1' \
    || die "内置二进制不是 4.1（缺 --check-ax），拒绝打包"

say "2/6 编译 App"
clang $ARCHS $CFLAGS -framework Cocoa -framework CoreGraphics \
    "$HERE/main.m" -o "$BUILD/$APPNAME"

say "3/6 生成图标"
clang $CFLAGS -framework Cocoa "$HERE/tools/mkicon.m" -o "$BUILD/mkicon"
"$BUILD/mkicon" "$BUILD/icon1024.png" >/dev/null
ICONSET="$BUILD/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 64 128 256 512 1024; do
    sips -z $s $s "$BUILD/icon1024.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null 2>&1
    if [ $s -le 512 ]; then
        d=$((s * 2))
        cp "$ICONSET/icon_${d}x${d}.png" "$ICONSET/icon_${s}x${s}@2x.png" 2>/dev/null || \
            sips -z $d $d "$BUILD/icon1024.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null 2>&1
    fi
done
iconutil -c icns "$ICONSET" -o "$BUILD/AppIcon.icns"

say "4/6 组装 .app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD/$APPNAME" "$APP/Contents/MacOS/$APPNAME"
cp "$BUILD/remote-unlock-universal" "$APP/Contents/Resources/remote-unlock-universal"
chmod 755 "$APP/Contents/MacOS/$APPNAME" "$APP/Contents/Resources/remote-unlock-universal"
cp "$BUILD/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$APPNAME</string>
    <key>CFBundleDisplayName</key><string>$APPNAME</string>
    <key>CFBundleIdentifier</key><string>com.example.remote-unlock.installer</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleExecutable</key><string>$APPNAME</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>LSMinimumSystemVersion</key><string>11.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

printf 'APPL????' > "$APP/Contents/PkgInfo"

say "5/6 ad-hoc 签名"
codesign -s - --force --deep --timestamp=none "$APP"
codesign -dv "$APP" 2>&1 | sed -n '1,4p' || true

if [ "${1:-}" = "--app-only" ]; then
    say "完成（只出 App）：$APP"
    exit 0
fi

say "6/6 打包 DMG"
mkdir -p "$DIST"
STAGE="$BUILD/dmg"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

cat > "$STAGE/首次打开说明.txt" <<'TXT'
远程解锁 · 安装器 + 控制台
================================

第一次打开（因为没买苹果的公证签名，系统会拦一下）：

  1. 把左边的「远程解锁」拖进右边的 Applications 文件夹
  2. 打开「访达 → 应用程序」，找到「远程解锁」
  3. 右键点它 → 选「打开」→ 弹窗里再点一次「打开」
     （只有第一次需要这样；以后双击就行）

然后按窗口里的六步走：
  1 体检 → 2 安装 → 3 存密码 → 4 辅助功能授权 → 5 锁屏自测 → 6 控制台

第 4 步必须你亲手勾选，macOS 不允许程序给自己授权。

这个 App 平时不用开着。解锁由后台的 launchd 触发器完成，
App 只是安装器 + 出问题时用的控制台。

想删掉：
  · 只想停掉解锁功能 → 打开 App → 控制台 → 卸载（会把后台程序和配置删干净）
  · 连 App 一起删 → 再把「应用程序」里的「远程解锁」拖进废纸篓
    （App 本身只是个控制台，删了不影响已经装好的后台解锁；
     但以后再想改密码、回滚，就得重新从这里装一次）
TXT

rm -f "$DIST/$APPNAME-$VERSION.dmg"
if ! hdiutil create -volname "$APPNAME" -srcfolder "$STAGE" -ov -format UDZO \
        "$DIST/$APPNAME-$VERSION.dmg" >/dev/null; then
    printf '\033[1;31mDMG 打包失败\033[0m\n' >&2
    printf '常见原因：当前终端没有挂载/创建磁盘映像的权限（沙箱、MDM 策略）。\n' >&2
    printf 'App 已经构建好了：%s\n' "$APP" >&2
    printf '把这条命令放到普通终端里重跑即可：\n  hdiutil create -volname "%s" -srcfolder "%s" -ov -format UDZO "%s/%s-%s.dmg"\n' \
        "$APPNAME" "$STAGE" "$DIST" "$APPNAME" "$VERSION" >&2
    exit 1
fi
say "完成：$DIST/$APPNAME-$VERSION.dmg"
ls -lh "$DIST/$APPNAME-$VERSION.dmg"
