#!/usr/bin/env sh
# ---------------------------------------------------------------------------
# XCPad 项目构建脚本（随便改）
# 产物: build/Payload/<NAME>.app 和 build/<NAME>.ipa
# 参数全部按实机报告对齐：-fblocks / -target 拼 ARCH / PkgInfo / python3 打包
# ---------------------------------------------------------------------------
set -e
cd "$(dirname "$0")"

NAME="__APPNAME__"
BUNDLE_ID="__BUNDLEID__"
MIN_IOS="__MINIOS__"          # 报告实测 16.0 可用（SDK 桩到 16.1）
ARCH="${ARCH:-arm64}"         # 注入系统进程用 arm64e（必须改 -target，不是 -arch）

# ---- 找 SDK ---------------------------------------------------------------
# 优先级：显式 SDK > 界面/CLI 存下的选择 > 设备自带桩 > Theos > 本工具链目录
CHOICE=/var/jb/opt/xcpad/sdk.choice
if [ -z "${SDK:-}" ] && [ -f "$CHOICE" ]; then
  C="$(cat "$CHOICE" 2>/dev/null)"
  [ -n "$C" ] && [ -d "$C" ] && SDK="$C"
fi
if [ -z "${SDK:-}" ] && [ -d /usr/share/SDKs/iPhoneOS.sdk ]; then
  SDK=/usr/share/SDKs/iPhoneOS.sdk
fi
# 守护进程由 launchd 拉起时，这个 sh 不一定带 vroot；用 JBROOT 拼物理路径兜底。
# 实机 SDK 就在 jbroot 里：<jbroot>/usr/share/SDKs/iPhoneOS.sdk
if [ -z "${SDK:-}" ] && [ -n "${JBROOT:-}" ] && [ -d "$JBROOT/usr/share/SDKs/iPhoneOS.sdk" ]; then
  SDK="$JBROOT/usr/share/SDKs/iPhoneOS.sdk"
fi
THEOS="${THEOS:-/var/jb/opt/theos}"
if [ -z "${SDK:-}" ]; then
  for base in "$THEOS/sdks" /var/jb/opt/xcpad/sdks; do
    [ -d "$base/iPhoneOS$MIN_IOS.sdk" ] && SDK="$base/iPhoneOS$MIN_IOS.sdk"
  done
fi
if [ -z "${SDK:-}" ]; then
  SDK="$(ls -d "$THEOS"/sdks/iPhoneOS*.sdk 2>/dev/null | head -1)"
fi
if [ -z "${SDK:-}" ]; then
  SDK="$(ls -d /var/jb/opt/xcpad/sdks/iPhoneOS*.sdk 2>/dev/null | head -1)"
fi
[ -n "${SDK:-}" ] && [ -d "$SDK" ] || { echo "错误: 找不到 iPhoneOS sdk（先跑 install/02-sdk.sh）"; exit 1; }
echo "== SDK  : $SDK"
echo "== ARCH : $ARCH   MIN_IOS: $MIN_IOS"

# ---- 工具 -----------------------------------------------------------------
CLANG="${CLANG:-/var/jb/usr/bin/clang}"
LDID="${LDID:-/var/jb/usr/bin/ldid}"
[ -x "$CLANG" ] || CLANG=clang
[ -x "$LDID" ] || LDID=ldid

# 有些 bootstrap 只装了 ld64 没装 ld 这个名字，clang 会找不到链接器
if [ -x /var/jb/usr/bin/ld64 ] && [ ! -e /var/jb/usr/bin/ld ]; then
  ln -sf ld64 /var/jb/usr/bin/ld 2>/dev/null || true
fi

# 路线 B（App 内 iSH）：链接器是 lld 的 ld64.lld，得显式告诉 clang 两件事：
#   1) --ld-path 指定真正的链接器（PATH 里没有名叫 ld 的东西）；
#   2) -mlinker-version 让 clang 发 -platform_version，否则 lld 17 报 must specify -platform_version
LINKFLAGS=""
if [ -x /usr/bin/ld64.lld ]; then
  [ -e /usr/bin/ld ] || ln -sf /usr/bin/ld64.lld /usr/bin/ld 2>/dev/null || true
  LINKFLAGS="-mlinker-version=820 --ld-path=/usr/bin/ld64.lld"
fi

# ---- 收集源文件（文件名不要带空格）---------------------------------------
SRC="$(ls *.m *.mm *.c *.cpp Sources/*.m Sources/*.mm Sources/*.c Sources/*.cpp 2>/dev/null || true)"
[ -n "$SRC" ] || { echo "错误: 目录里没有 .m/.c 源文件"; exit 1; }

APP="build/Payload/$NAME.app"
rm -rf build
mkdir -p "$APP"

# ---- 编译 -----------------------------------------------------------------
echo "== 编译 $NAME ($ARCH / iOS $MIN_IOS)"
"$CLANG" $LINKFLAGS -target "$ARCH-apple-ios$MIN_IOS" \
  -isysroot "$SDK" \
  -fobjc-arc -fblocks -O2 -g -Wall -Wno-unused-parameter \
  -I. -ISources \
  $SRC \
  -framework Foundation -framework UIKit -framework CoreGraphics \
  -o "$APP/$NAME"

# ---- 组装 bundle ----------------------------------------------------------
cp Info.plist "$APP/Info.plist"
printf 'APPL????' > "$APP/PkgInfo"          # ★ 8 字节，缺了部分安装器不认
[ -f InfoPlist.strings ] && cp InfoPlist.strings "$APP/InfoPlist.strings"
[ -d Resources ] && cp -R Resources/. "$APP/"
[ -d Assets ] && cp -R Assets "$APP/"

# -g 会让 clang 把 dSYM 生成在可执行文件旁边，也就是 .app 里面 —— 污染 bundle、
# 还会让安装器把 dSYM 当资源塞进去。移出去，别留在 Payload 里。
if [ -d "$APP/$NAME.dSYM" ]; then
  mv "$APP/$NAME.dSYM" "build/$NAME.app.dSYM"
  echo "== dSYM 已移出 bundle → build/$NAME.app.dSYM"
fi

chmod 755 "$APP/$NAME"
chmod 644 "$APP/Info.plist" "$APP/PkgInfo"

# ---- 签名 -----------------------------------------------------------------
echo "== 签名"
ENT="${ENT:-entitlements.plist}"
if [ -f "$ENT" ]; then
  "$LDID" -S"$ENT" "$APP/$NAME"
else
  "$LDID" -S "$APP/$NAME"
fi
chmod 755 "$APP/$NAME"

# ---- 打 IPA（设备没有 zip，优先 python3）---------------------------------
echo "== 打包 IPA"
TOOLS="${XCPAD_TOOLS:-/var/jb/opt/xcpad/tools}"
if command -v python3 >/dev/null 2>&1 && [ -f "$TOOLS/ipa.py" ]; then
  python3 "$TOOLS/ipa.py" build/Payload "build/$NAME.ipa" "$BUNDLE_ID"
elif command -v zip >/dev/null 2>&1; then
  ( cd build && zip -qry "$NAME.ipa" Payload )
else
  echo "错误: 既没有 python3 也没有 zip，打不了 IPA"; exit 1
fi
echo "OK: $PWD/build/$NAME.ipa"
