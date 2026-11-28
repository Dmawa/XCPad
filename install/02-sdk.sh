#!/usr/bin/env sh
# ---------------------------------------------------------------------------
# 02-sdk.sh —— 准备 iPhoneOS SDK
#
# 顺序（报告实测：设备上本来就有桩，别多余下载 234MB）：
#   1. /usr/share/SDKs/iPhoneOS.sdk       ← 本机实测存在（最低 16.1 符号桩）
#   2. /var/jb/opt/xcpad/sdks/iPhoneOS*.sdk（之前装过）
#   3. 下载 xybp888 的 14.0~16.4 合集（234MB）
#   4. 备源：theos/sdks 的 sparse clone（16.5）
# ---------------------------------------------------------------------------
set -e
export PATH=/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin

DEST=/var/jb/opt/xcpad/sdks
TMP=/tmp/xcpad-sdk
URL="https://github.com/xybp888/iOS-SDKs/releases/download/iOS14.0-iOS16.4SDKs/iPhoneOS14.0-iOS16.4SDKs.zip"
THEOS=/var/jb/opt/theos

mkdir -p "$DEST"

link_into_theos() {
  [ -d "$THEOS/sdks" ] || return 0
  for s in "$@"; do
    [ -d "$s" ] && ln -sfn "$s" "$THEOS/sdks/$(basename "$s")" 2>/dev/null || true
  done
}

FORCE_DL=0
if [ "${1:-}" = "--download" ] || [ "${XCP_SDK_DOWNLOAD:-0}" = "1" ]; then
  FORCE_DL=1
  echo "== 强制下载模式：跳过设备自带与已装（下载/选择两条路都保留）"
fi

if [ "$FORCE_DL" = "0" ]; then

# ---- 1. 设备自带 ----
if [ -d /usr/share/SDKs/iPhoneOS.sdk ]; then
  echo "== 使用设备自带 SDK: /usr/share/SDKs/iPhoneOS.sdk"
  if [ -f /usr/share/SDKs/iPhoneOS.sdk/SDKSettings.plist ] && command -v plutil >/dev/null 2>&1; then
    v=$(plutil -extract Version raw /usr/share/SDKs/iPhoneOS.sdk/SDKSettings.plist 2>/dev/null || true)
    echo "   Version: ${v:-unknown}"
  fi
  mkdir -p "$THEOS/sdks"
  # 给 Theos 一个稳定名字的入口（用 16.4 当别名，Theos 的 TARGET 里会用到）
  ln -sfn /usr/share/SDKs/iPhoneOS.sdk "$DEST/iPhoneOS16.4.sdk" 2>/dev/null || true
  link_into_theos /usr/share/SDKs/iPhoneOS.sdk
  echo "✓ SDK 就绪（设备自带）。想要多版本可选: sh install/02-sdk.sh --download"
  echo "  选定版本: xcp sdk list / xcp sdk set <序号|路径|auto>"
  exit 0
fi

# ---- 2. 之前装过 ----
if ls -d "$DEST"/iPhoneOS*.sdk >/dev/null 2>&1; then
  echo "== 已存在:"
  ls -d "$DEST"/iPhoneOS*.sdk
  link_into_theos "$DEST"/iPhoneOS*.sdk
  exit 0
fi

fi   # FORCE_DL

# ---- 3. 下载 ----
echo "== 下载 SDK（约 234MB）"
rm -rf "$TMP"; mkdir -p "$TMP/x"
if curl -L --fail --retry 2 -o "$TMP/sdk.zip" "$URL"; then
  echo "== 解压"
  unzip -q -o "$TMP/sdk.zip" -d "$TMP/x"
else
  # ---- 4. 备源 ----
  echo "!! 下载失败，改用 theos/sdks 源（16.5）"
  git clone --depth 1 --filter=blob:none --sparse \
       https://github.com/theos/sdks.git "$TMP/g"
  ( cd "$TMP/g" && git sparse-checkout set iPhoneOS16.5.sdk )
  [ -d "$TMP/g/iPhoneOS16.5.sdk" ] && cp -R "$TMP/g/iPhoneOS16.5.sdk" "$DEST/"
fi

if [ -d "$TMP/x" ]; then
  for d in "$TMP/x" "$TMP/x"/*; do
    [ -d "$d" ] || continue
    for s in "$d"/*.sdk "$d"/*/*.sdk; do
      [ -d "$s" ] || continue
      echo "   提取 $(basename "$s")"
      rm -rf "$DEST/$(basename "$s")"
      mv "$s" "$DEST/"
    done
  done
fi
rm -rf "$TMP"

echo
echo "== 已安装 SDK:"
ls -d "$DEST"/iPhoneOS*.sdk 2>/dev/null || { echo "✗ 失败，检查 zip 结构"; exit 1; }
link_into_theos "$DEST"/iPhoneOS*.sdk

echo
echo "✓ SDK 就绪。下一步: sh install/03-theos.sh"
