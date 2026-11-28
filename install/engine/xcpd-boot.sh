#!/bin/sh
# ---------------------------------------------------------------------------
# xcpd-boot.sh —— 守护进程的稳定入口
#
# 位置：/var/mobile/XCPad/xcpd-boot.sh（真实根 rootfs 里，不在 jbroot 内）
# 为什么放这：roothide 的 jbroot 名字每次重新越狱都会变，写死物理路径的 plist
# 一换越狱就废。这个脚本每次启动自己重新解析 jbroot，然后 exec 真正的 python。
#
# launchd 活在 rootfs（世界 R），没有 vroot 重定向，所以这里所有工具路径
# 都必须用物理路径（$PHYS/usr/bin/...），不能写 /var/jb/usr/bin。
# ---------------------------------------------------------------------------
LOG=/var/mobile/XCPad/xcpd-boot.log
SHARED=/var/mobile/XCPad
mkdir -p "$SHARED" 2>/dev/null

log() { echo "[$(date '+%F %T')] $*" >>"$LOG" 2>/dev/null; }

log "== boot start"

# ---- 1. 找 jbroot ---------------------------------------------------------
PHYS=""
if command -v jbroot >/dev/null 2>&1; then
    PHYS=$(jbroot /var/jb 2>/dev/null)
fi
if [ -z "$PHYS" ] || [ ! -d "$PHYS/usr/bin" ]; then
    for d in /var/containers/Bundle/Application/.jbroot-* \
             /private/var/containers/Bundle/Application/.jbroot-*; do
        if [ -d "$d/basebin" ]; then PHYS=$d; break; fi
    done
fi
if [ -z "$PHYS" ] && [ -d /var/jb/basebin ]; then PHYS=/var/jb; fi
if [ -z "$PHYS" ]; then log "no jbroot, abort"; exit 1; fi
log "jbroot=$PHYS"

# ---- 2. 找 python3 --------------------------------------------------------
PY="$PHYS/usr/bin/python3"
[ -x "$PY" ] || PY="$PHYS/usr/bin/python"
if [ ! -x "$PY" ]; then log "no python3 under $PHYS"; exit 1; fi

# ---- 3. 找 xcpd.py（jbroot 里没有就用共享目录那份）-------------------------
D="$PHYS/opt/xcpad/tools"
[ -f "$D/xcpd.py" ] || D="$SHARED/tools"
if [ ! -f "$D/xcpd.py" ]; then log "no xcpd.py (looked $PHYS/opt/xcpad/tools and $SHARED/tools)"; exit 1; fi

# ---- 4. 找 SDK（找到就传给 xcpd；找不到 xcpd 自己也会再试）-----------------
SDK=""
for c in "$PHYS/usr/share/SDKs/iPhoneOS.sdk" \
         "$PHYS/opt/xcpad/sdks/iPhoneOS.sdk" \
         "$SHARED/sdk/iPhoneOS.sdk" \
         "$PHYS/opt/theos/sdks/iPhoneOS16.5.sdk" \
         "$PHYS/opt/theos/sdks/iPhoneOS16.4.sdk"; do
    if [ -d "$c" ]; then SDK=$c; break; fi
done
[ -n "$SDK" ] && log "sdk=$SDK" || log "sdk=缺（编译会报找不到 SDK）"

export JBROOT="$PHYS"
export SDK
export THEOS="$PHYS/opt/theos"
export HOME=/var/mobile
export PATH="$PHYS/usr/bin:$PHYS/usr/sbin:$PHYS/basebin:$PHYS/bin:/usr/bin:/bin:/usr/sbin:/sbin"

log "python=$PY daemon=$D/xcpd.py"
cd /var/mobile 2>/dev/null

# ---- 5. exec（不要 nohup，launchd 要能看住这个进程）------------------------
exec "$PY" "$D/xcpd.py" --root "$SHARED" --port 8231
