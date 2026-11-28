#!/usr/bin/env sh
# ---------------------------------------------------------------------------
# 05-daemon.sh —— 把 xcpd 装成开机常驻（报告里的"形态 C"）
#
# 为什么需要它：TrollStore 装的 App 带 app-sandbox，exec 一律被拒（报告 §4.4），
# 编译只能由守护进程做。手动 xcp-serve start 重启就没了，这个脚本交给 launchd。
#
# roothide 注意：/var/jb 是"虚拟路径"，真实根叫 jbroot（随机名，
# 在 /var/containers/Bundle/Application/.jbroot-xxxx）。launchd 活在真实根世界，
# 所以 ProgramArguments 里第一个路径必须是物理路径，而交给 python 的路径
# 保持 jbroot 语义（python3 自己带 vroot 映射）。
#
# 用法：sh install/05-daemon.sh          装/更新并立刻启动
#       sh install/05-daemon.sh --check  只看状态
#       sh install/05-daemon.sh --off    卸掉守护
# ---------------------------------------------------------------------------
set -e

LABEL=com.fujiang.xcpd
ROOTDIR=/var/mobile/XCPad          # jbroot 语义（python 眼里的路径）
DAEMON=/opt/xcpad/tools/xcpd.py    # jbroot 语义
PORT=8231

# ---- 1. 找真实越狱根 -------------------------------------------------------
PHYS=""
if command -v jbroot >/dev/null 2>&1; then
    PHYS=$(jbroot /var/jb 2>/dev/null || jbroot / 2>/dev/null || true)
fi
if [ -z "$PHYS" ] || [ ! -d "$PHYS/usr/bin" ]; then
    for d in /rootfs/var/containers/Bundle/Application/.jbroot-* \
             /rootfs/private/var/containers/Bundle/Application/.jbroot-*; do
        if [ -d "$d/basebin" ]; then PHYS=${d#/rootfs}; break; fi
    done
fi
if [ -z "$PHYS" ] || [ ! -d "$PHYS" ]; then
    if [ -d /var/jb/basebin ]; then PHYS=/var/jb; fi   # rootless 兜底
fi
if [ -z "$PHYS" ]; then
    echo "✗ 找不到越狱根（jbroot）。先确认越狱起没起：jbroot /"
    exit 1
fi
echo "== 越狱根 $PHYS"

PY="$PHYS/usr/bin/python3"
[ -x "$PY" ] || PY="$PHYS/usr/bin/python"
PLIST="$PHYS/Library/LaunchDaemons/$LABEL.plist"
LOG="$PHYS/var/mobile/XCPad/xcpd.log"
ERR="$PHYS/var/mobile/XCPad/xcpd.err"

# 用 python3 探一下 HTTP（世界 J 里 python 自己就是 vroot 程序，用它最准）
api() {
    "$PY" - "$@" <<'PY_EOF' 2>/dev/null || true
import json, sys, urllib.request
path = sys.argv[1] if len(sys.argv) > 1 else "/api/status"
try:
    d = json.load(urllib.request.urlopen("http://127.0.0.1:%d%s" % (8231, path), timeout=3))
    print(path, "->", json.dumps(d, ensure_ascii=False)[:700])
except Exception as e:
    print(path, "-> 连不上:", e)
PY_EOF
}

if [ "$1" = "--check" ]; then
    echo "== 守护状态自检"
    echo "python  : $PY $([ -x "$PY" ] && echo 在 || echo '✗ 不在')"
    echo "xcpd.py : $PHYS$DAEMON $([ -f "$PHYS$DAEMON" ] && echo 在 || echo '✗ 不在')"
    echo "plist   : $PLIST $([ -f "$PLIST" ] && echo 在 || echo '✗ 不在')"
    launchctl print system/$LABEL 2>/dev/null | head -14 || echo "launchctl 没有 $LABEL"
    echo "xcpd 进程数: $(ps -A 2>/dev/null | grep -c xcpd.py || true)"
    api /api/status
    api /api/diag
    exit 0
fi

if [ "$1" = "--off" ]; then
    launchctl bootout system/$LABEL 2>/dev/null || true
    launchctl unload -w "$PLIST" 2>/dev/null || true
    rm -f "$PLIST"
    echo "✓ 已卸掉 $LABEL"
    exit 0
fi

if [ ! -x "$PY" ]; then
    echo "✗ 没 python3（$PY）。先装：apt install python3"
    exit 1
fi
if [ ! -f "$PHYS$DAEMON" ]; then
    echo "✗ 缺 $PHYS$DAEMON —— 先跑 sh install/04-runtime.sh"
    exit 1
fi

# 日志目录要在真实根世界建（launchd 往真实路径写）
mkdir -p "/rootfs$PHYS/var/mobile/XCPad" 2>/dev/null || mkdir -p "$PHYS/var/mobile/XCPad" 2>/dev/null || true
mkdir -p "$PHYS/Library/LaunchDaemons"

cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$PY</string>
		<string>$DAEMON</string>
		<string>--root</string>
		<string>$ROOTDIR</string>
		<string>--port</string>
		<string>$PORT</string>
	</array>
	<key>UserName</key>
	<string>mobile</string>
	<key>GroupName</key>
	<string>mobile</string>
	<key>EnvironmentVariables</key>
	<dict>
		<key>JBROOT</key>
		<string>$PHYS</string>
		<key>PATH</key>
		<string>$PHYS/usr/bin:$PHYS/basebin:$PHYS/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
		<key>HOME</key>
		<string>$PHYS/var/mobile</string>
	</dict>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>ThrottleInterval</key>
	<integer>5</integer>
	<key>StandardOutPath</key>
	<string>$LOG</string>
	<key>StandardErrorPath</key>
	<string>$ERR</string>
</dict>
</plist>
PLIST_EOF

chmod 0644 "$PLIST" 2>/dev/null || true
chown 0:0 "$PLIST" 2>/dev/null || true

echo "== 写入 $PLIST"
launchctl bootout system/$LABEL 2>/dev/null || true
launchctl unload -w "$PLIST" 2>/dev/null || true

if launchctl bootstrap system "$PLIST" 2>/dev/null; then
    echo "✓ launchctl bootstrap system 成功"
else
    echo "   bootstrap 不通，退回 load -w"
    launchctl load -w "$PLIST" 2>/dev/null || launchctl bootstrap system "$PLIST" 2>/dev/null || {
        echo "✗ launchctl 两种写法都没成"
        echo "  手动试：launchctl load -w $PLIST"
        echo "  或者先跑：xcp-serve start（本次开机有效）"
        exit 1; }
fi

echo "== 等它起来"
sleep 2
if "$PY" - <<'PY_EOF'
import json, sys, urllib.request
try:
    d = json.load(urllib.request.urlopen("http://127.0.0.1:8231/api/status", timeout=4))
except Exception as e:
    print("✗ 连不上 127.0.0.1:8231：%s" % e)
    sys.exit(1)
print("✓ xcpd 在跑  clang=%s  sdk=%s  jailbreak=%s"
      % (d.get("clang") or "?", d.get("sdk") or "?", d.get("jailbreak") or "?"))
PY_EOF
then
    echo
    echo "以后 App（哪怕是 TrollStore 装的沙盒形态）点「构建」会自动走守护进程。"
else
    echo "  起不来就看日志：tail -30 $ERR"
    exit 1
fi
