#!/usr/bin/env sh
# ---------------------------------------------------------------------------
# build-ide.sh —— 编译并安装 XCPad App（两种形态）
#
#   sh build-ide.sh               形态 A：装 /var/jb/Applications（越狱 App，带特权）
#                                 → 有沙盒豁免，App 内可直接调 clang 编译
#   sh build-ide.sh --trollstore  形态 B：产出 IPA 交给 TrollStore（app-sandbox 签名）
#                                 → 能启动/编辑，但**不能编译**（见报告 §4.4）
#   sh build-ide.sh --no-install  只编译不安装
#
# 形态 C（不依赖 App）：xcp-serve → Safari 打开 http://127.0.0.1:8231
# ---------------------------------------------------------------------------
set -e
cd "$(dirname "$0")"

THEOS="${THEOS:-/var/jb/opt/theos}"
MODE=jb
NO_INSTALL=0
for a in "$@"; do
  case "$a" in
    --trollstore) MODE=trollstore ;;
    --no-install) NO_INSTALL=1 ;;
  esac
done

# --- 找 SDK ---------------------------------------------------------------
[ -d /usr/share/SDKs/iPhoneOS.sdk ] && SDK="${SDK:-/usr/share/SDKs/iPhoneOS.sdk}"
pick_sdk() {
  for v in 16.4 16.5 16.6 17.0 17.5 18.0; do
    for base in "$THEOS/sdks" "/var/jb/opt/xcpad/sdks"; do
      [ -d "$base/iPhoneOS$v.sdk" ] && { echo "$base/iPhoneOS$v.sdk"; return 0; }
    done
  done
  ls -d "$THEOS"/sdks/iPhoneOS*.sdk 2>/dev/null | head -1
}
[ -n "${SDK:-}" ] || SDK="$(pick_sdk)"
[ -d "$SDK" ] || { echo "错误: 找不到 iPhoneOS sdk（先跑 install/02-sdk.sh）"; exit 1; }

CLANG="${CLANG:-/var/jb/usr/bin/clang}"
LDID="${LDID:-/var/jb/usr/bin/ldid}"
[ -x "$CLANG" ] || CLANG=clang
[ -x "$LDID" ] || LDID=ldid

case "$MODE" in
  trollstore) ENT=entitlements-trollstore.plist ;;
  *)          ENT=entitlements-jb.plist ;;
esac
[ -f "$ENT" ] || { echo "错误: 缺 $ENT"; exit 1; }

echo "== 形态   : $MODE   ($ENT)"
echo "== SDK    : $SDK"
echo "== clang  : $("$CLANG" --version 2>/dev/null | head -1)"

rm -rf build
mkdir -p build/XCPad.app

"$CLANG" -target arm64-apple-ios16.0 \
  -isysroot "$SDK" \
  -fobjc-arc -fblocks -O2 -Wall -Wno-unused-parameter \
  main.m \
  -framework UIKit -framework Foundation -framework CoreGraphics \
  -o build/XCPad.app/XCPad

cp Info.plist build/XCPad.app/Info.plist
printf 'APPL????' > build/XCPad.app/PkgInfo

# 模板 + 工具打进 App 包：不装 /var/jb/opt/xcpad 也能「新建」和「构建」
KIT="$(cd .. && pwd)"
if [ -d "$KIT/templates" ]; then
  rm -rf build/XCPad.app/templates
  cp -R "$KIT/templates" build/XCPad.app/templates
fi
if [ -d "$KIT/tools" ]; then
  rm -rf build/XCPad.app/tools
  mkdir -p build/XCPad.app/tools
  for f in ipa.py xcpd.py xcp xcp-serve xc-smoke.sh xc-apptest.sh; do
    [ -f "$KIT/tools/$f" ] && cp "$KIT/tools/$f" build/XCPad.app/tools/
  done
  [ -d "$KIT/tools/web" ] && cp -R "$KIT/tools/web" build/XCPad.app/tools/web
fi
chmod -R 0755 build/XCPad.app/templates build/XCPad.app/tools 2>/dev/null || true
[ -f build/XCPad.app/templates/app/xc_build.sh ] && echo "== 模板已打包 ✓" \
  || echo "== !! 模板没打进去，IPA 形态「新建」会失败"

chmod 755 build/XCPad.app/XCPad
chmod 644 build/XCPad.app/Info.plist build/XCPad.app/PkgInfo

echo "== 签名 ($ENT)"
"$LDID" -S"$PWD/$ENT" build/XCPad.app/XCPad
chmod 755 build/XCPad.app/XCPad

# 自检：签名有没有真的写进去
if command -v ldid >/dev/null 2>&1; then
  if ldid -e build/XCPad.app/XCPad 2>/dev/null | grep -q '<dict>'; then
    echo "== entitlements 已写入 ✓"
  else
    echo "== !! entitlements 读不到，可能没签上"
  fi
fi
echo "== 产物: $PWD/build/XCPad.app"

# --- 形态 B：出 IPA --------------------------------------------------------
if [ "$MODE" = "trollstore" ]; then
  PYI=""
  for cand in "$KIT/tools/ipa.py" /var/jb/opt/xcpad/tools/ipa.py; do
    [ -f "$cand" ] && { PYI="$cand"; break; }
  done
  if [ -n "$PYI" ] && command -v python3 >/dev/null 2>&1; then
    # ipa.py 自己补 Payload/ 前缀并写执行位，路径别手拼
    python3 "$PYI" build/XCPad.app build/XCPad.ipa com.fujiang.xcpad
  else
    rm -rf build/Payload build/XCPad.ipa
    mkdir -p build/Payload
    cp -R build/XCPad.app build/Payload/
    ( cd build && zip -qry XCPad.ipa Payload )
  fi
  echo
  echo "✓ IPA: $PWD/build/XCPad.ipa"
  echo "  装法: uiopen --url 'apple-magnifier://install?url=file://$PWD/build/XCPad.ipa'"
  echo "  注意: 形态 B 是 app-sandbox 签名，App 内**不能**编译，构建用 xcp-serve"
  exit 0
fi

[ "$NO_INSTALL" = "1" ] && exit 0

# --- 形态 A：装到越狱 App 目录 -------------------------------------------
DEST=/var/jb/Applications
mkdir -p "$DEST"
rm -rf "$DEST/XCPad.app"
cp -R build/XCPad.app "$DEST/XCPad.app"
chmod -R 0755 "$DEST/XCPad.app"
if [ -x /var/jb/usr/bin/uicache ]; then
  /var/jb/usr/bin/uicache -p "$DEST/XCPad.app" || true
else
  uicache -p "$DEST/XCPad.app" 2>/dev/null || true
fi
echo "✓ 已安装 $DEST/XCPad.app"

# 启动自检：起不来就提示回退形态 C
if command -v uiopen >/dev/null 2>&1; then
  if uiopen --bundleid com.fujiang.xcpad 2>/dev/null || \
     uiopen --url "xcpad://open" 2>/dev/null; then
    echo "== 已请求启动"
  fi
fi
cat <<'TIP'

如果桌面图标点了没反应（报告 §4.4 那种 AMFI 拒绝）：
  1) 换形态 B：  sh build-ide.sh --trollstore
  2) 或者放弃 App，直接用 Web IDE：
       xcp-serve start   →   Safari 打开 http://127.0.0.1:8231
     Web IDE 不受 App 签名限制，构建一定可用。
TIP
