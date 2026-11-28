#!/usr/bin/env sh
# XCPad 插件（dylib）构建脚本：clang 编 dylib → ldid 签名 → build/ 出产物
set -e
cd "$(dirname "$0")"

NAME=__APPNAME__
ARCH=${ARCH:-arm64}
MIN=__MINIOS__
SDK=${SDK:-}

for c in "$SDK" /usr/share/SDKs/iPhoneOS.sdk /var/jb/opt/theos/sdks/iPhoneOS$MIN.sdk; do
    [ -n "$c" ] && [ -d "$c" ] && SDK=$c && break
done
[ -n "$SDK" ] && [ -d "$SDK" ] || SDK=$(ls -d /var/jb/opt/theos/sdks/iPhoneOS*.sdk 2>/dev/null | head -1)
[ -n "$SDK" ] && [ -d "$SDK" ] || { echo '错误: 找不到 iPhoneOS.sdk'; exit 1; }

CLANG=${CLANG:-/var/jb/usr/bin/clang}
LDID=${LDID:-/var/jb/usr/bin/ldid}
[ -x "$CLANG" ] || CLANG=clang
[ -x "$LDID" ] || LDID=ldid

echo "== SDK  : $SDK"
echo "== 插件 $NAME ($ARCH / iOS $MIN)"

rm -rf build
mkdir -p build

"$CLANG" -target "$ARCH-apple-ios$MIN" -isysroot "$SDK" -fobjc-arc -fblocks -O2 -I. \
    $(ls *.m 2>/dev/null) -dynamiclib \
    -install_name "@executable_path/$NAME.dylib" \
    -framework Foundation -framework UIKit \
    -o "build/$NAME.dylib"

if [ -f entitlements.plist ]; then
    "$LDID" -Sentitlements.plist "build/$NAME.dylib" 2>/dev/null || "$LDID" -S "build/$NAME.dylib" || true
else
    "$LDID" -S "build/$NAME.dylib" || true
fi
chmod 755 "build/$NAME.dylib"

# 想直接装越狱机就带上：XCP_PACKAGE_DEB=1 sh xc_build.sh
if [ "${XCP_PACKAGE_DEB:-0}" = "1" ] && command -v dpkg-deb >/dev/null 2>&1; then
    rm -rf build/deb
    mkdir -p build/deb/DEBIAN build/deb/Library/MobileSubstrate/DynamicLibraries
    cp "build/$NAME.dylib" build/deb/Library/MobileSubstrate/DynamicLibraries/
    [ -f Filter.plist ] && cp Filter.plist "build/deb/Library/MobileSubstrate/DynamicLibraries/$NAME.plist"
    LOW=$(echo "$NAME" | tr 'A-Z' 'a-z')
    {
        echo "Package: com.fujiang.$LOW"
        echo "Name: $NAME"
        echo "Version: 0.0.1"
        echo "Architecture: iphoneos-arm64"
        echo "Description: XCPad built plugin"
        echo "Maintainer: xcpad"
        echo "Author: xcpad"
        echo "Section: Tweaks"
    } > build/deb/DEBIAN/control
    dpkg-deb -b build/deb "build/$NAME.deb" >/dev/null
    echo "OK: $PWD/build/$NAME.deb"
fi

echo "OK: $PWD/build/$NAME.dylib"
