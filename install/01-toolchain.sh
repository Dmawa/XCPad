#!/usr/bin/env sh
# ---------------------------------------------------------------------------
# 01-toolchain.sh —— 越狱设备装编译链（按实机报告的路径与版本对齐）
#
# 本机实测（iPad13,4 / iOS 16.4.1 / Dopamine roothide）：
#   clang  /var/jb/usr/bin/clang      Procursus 14.0.0  Target: arm64-apple-ios16.0
#   ld64   /var/jb/usr/bin/ld64
#   ldid   /var/jb/usr/bin/ldid
#   plutil /var/jb/usr/bin/plutil
#   python3/var/jb/usr/bin/python3    3.9
#   jbctl  /var/jb/basebin/jbctl      ← roothide 特有
#   uiopen / opainject / uicache      /var/jb/usr/bin
# ---------------------------------------------------------------------------
set -e

# iOS 16 没有 /bin/sh，脚本都靠 PATH 里的 sh。装完工具链确保至少有一个 sh
ensure_sh() {
    [ -x /var/jb/bin/sh ] && return 0
    [ -x /var/jb/usr/bin/sh ] && return 0
    for c in /var/jb/usr/bin/dash /var/jb/usr/bin/bash; do
        if [ -x "$c" ]; then
            ln -sf "$c" /var/jb/bin/sh 2>/dev/null || ln -sf "$c" /var/jb/usr/bin/sh 2>/dev/null || true
            echo "  ↳ 补了 sh 软链: $c"
            return 0
        fi
    done
    echo "  ! 没找到 dash/bash，构建脚本会起不来，先 apt install dash"
}
ensure_sh
export PATH=/var/jb/usr/bin:/var/jb/basebin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin
export DEBIAN_FRONTEND=noninteractive

if [ ! -d /var/jb ]; then
  echo "✗ 没有 /var/jb —— 不是 rootless/roothide 类越狱，先确认越狱类型"
  exit 1
fi

# 越狱类型判定（只影响后续路径策略，不影响编译）
if [ -x /var/jb/basebin/jbctl ]; then
  JB_KIND="roothide (Dopamine roothide / jbctl 存在)"
elif [ -L /var/jb ] || [ -d /var/jb/usr ]; then
  JB_KIND="rootless (标准 /var/jb)"
else
  JB_KIND="未知"
fi
echo "== 越狱: $JB_KIND"
echo "== /var/jb -> $(readlink -f /var/jb 2>/dev/null || echo '(真实目录)')"

command -v apt-get >/dev/null 2>&1 || { echo "✗ 没有 apt-get（bootstrap 不完整）"; exit 1; }

echo "== apt update"
apt-get update || true

echo "== 安装工具链（约 1.2~1.8GB）"
apt-get install -y --no-install-recommends \
  theos-dependencies \
  clang lld ld64 odcctools ldid \
  make perl dpkg dpkg-dev \
  git curl unzip zip xz-utils tar file plutil \
  coreutils uikittools zstd python3

# ---- 关键修补：只装了 ld64、没有 ld 这个名字，clang 会找不到链接器 ----
if [ -x /var/jb/usr/bin/ld64 ] && [ ! -e /var/jb/usr/bin/ld ]; then
  ln -sf ld64 /var/jb/usr/bin/ld && echo "== 已补软链 /var/jb/usr/bin/ld -> ld64"
fi

echo
echo "== 版本确认"
for t in clang ld ld64 ldid make perl git python3 zip dpkg dpkg-deb plutil uiopen uicache opainject jbctl; do
  p="$(command -v "$t" 2>/dev/null || true)"
  if [ -n "$p" ]; then
    v="$("$t" --version 2>/dev/null | head -1)" || v=""
    [ -z "$v" ] && v="(ok)"
    printf '  %-10s %-34s %s\n' "$t" "$p" "$v"
  else
    printf '  %-10s \033[33m(缺)\033[0m\n' "$t"
  fi
done

echo
echo "== SDK 探测"
if [ -d /usr/share/SDKs/iPhoneOS.sdk ]; then
  echo "  设备自带: /usr/share/SDKs/iPhoneOS.sdk  ✓（不用再下 234MB）"
else
  echo "  没有 /usr/share/SDKs/iPhoneOS.sdk，下一步 02-sdk.sh 会下载"
fi

echo
echo "✓ 工具链就绪。下一步: sh install/02-sdk.sh"

# 装完再确认一次（dash 是上面 apt 装进来的）
ensure_sh
