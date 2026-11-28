#!/bin/sh
# ---------------------------------------------------------------------------
# fetch-sdk.sh —— 设备端补一份 iPhoneOS SDK（编译硬依赖）
#
# 为什么必须下：实机诊断显示「SDK 设备没自带」，clang 没有 SDK 连 <UIKit/UIKit.h>
# 都找不到。这里用 xybp888/iOS-SDKs 的打包合集（含 14.0 与 16.4），下完落在
# /var/mobile/XCPad/sdk/iPhoneOS.sdk，守护进程重启后自动认这个路径。
# ---------------------------------------------------------------------------
set +e

REAL=/var/mobile/XCPad
DEST="$REAL/sdk"
TMP="$REAL/.sdk-tmp"
URL="https://github.com/xybp888/iOS-SDKs/releases/download/iOS14.0-iOS16.4SDKs/iPhoneOS14.0-iOS16.4SDKs.zip"

echo "== $(date '+%F %T') fetch-sdk 开始"
mkdir -p "$DEST" "$TMP" || exit 1

if [ -d "$DEST/iPhoneOS.sdk" ] && [ -f "$DEST/iPhoneOS.sdk/usr/include/UIKit/UIKit.h" ]; then
    echo "SDK 已就位：$DEST/iPhoneOS.sdk"
    exit 0
fi

echo "下载 $URL"
if ! curl -L --fail --retry 3 --connect-timeout 20 -o "$TMP/sdk.zip" "$URL"; then
    echo "✗ 下载失败（网络或 GitHub 被墙）。可以手动把 SDK 放到 $DEST/iPhoneOS.sdk"
    exit 1
fi

echo "解压"
rm -rf "$TMP/x"
mkdir -p "$TMP/x"
if ! unzip -q -o "$TMP/sdk.zip" -d "$TMP/x"; then
    echo "✗ 解压失败（缺 unzip？apt install unzip）"
    exit 1
fi

SDK=$(ls -d "$TMP"/x/*.sdk "$TMP"/x/*/*.sdk 2>/dev/null | grep -E 'iPhoneOS16\.4\.sdk' | head -1)
[ -z "$SDK" ] && SDK=$(ls -d "$TMP"/x/*.sdk "$TMP"/x/*/*.sdk 2>/dev/null | head -1)
[ -z "$SDK" ] && SDK=$(find "$TMP/x" -maxdepth 3 -name '*.sdk' -type d 2>/dev/null | head -1)
if [ -z "$SDK" ]; then
    echo "✗ 解压后没找到 *.sdk"
    exit 1
fi
echo "取到 $(basename "$SDK")"

rm -rf "$DEST/iPhoneOS.sdk"
mv "$SDK" "$DEST/iPhoneOS.sdk" || { echo "✗ 移动失败"; exit 1; }
rm -f "$TMP/sdk.zip"
rm -rf "$TMP/x"

if [ -f "$DEST/iPhoneOS.sdk/usr/include/UIKit/UIKit.h" ]; then
    echo "✓ SDK 就位：$DEST/iPhoneOS.sdk"
else
    echo "⚠ 结构看起来不对（缺 usr/include/UIKit/UIKit.h），自己核对一下：$DEST/iPhoneOS.sdk"
fi

# 让 Theos 也能用（有就顺手链一份）
for t in /var/jb/opt/theos/sdks /opt/theos/sdks; do
    [ -d "$t" ] && ln -sfn "$DEST/iPhoneOS.sdk" "$t/iPhoneOS16.4.sdk" 2>/dev/null
done

# 守护进程启动时读 SDK 路径，重启一次让它认到
launchctl kickstart -k system/com.fujiang.xcpd 2>/dev/null \
    || echo "  提示：重启一次守护（launchctl kickstart -k system/com.fujiang.xcpd）才会用上新 SDK"
echo "== $(date '+%F %T') fetch-sdk 结束"
