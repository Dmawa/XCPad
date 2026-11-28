#!/usr/bin/env sh
# ---------------------------------------------------------------------------
# 05-daemon.sh —— 把 xcpd 装成开机常驻守护进程（报告里的"形态 C"）
#
# 为什么需要它：TrollStore 装的 App 带 app-sandbox，exec 一律被拒（报告 §4.4），
# 所以编译只能由守护进程做。手动 `xcp-serve start` 每次重启就没了，
# 这个脚本把它交给 launchd，开机自起、挂了自动重启。
#
# 用法：sh install/05-daemon.sh          装/更新并立刻启动
#       sh install/05-daemon.sh --off    卸掉守护
# ---------------------------------------------------------------------------
set -e
export PATH=/var/jb/usr/bin:/var/jb/basebin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin

LABEL=com.fujiang.xcpd
PLIST=/var/jb/Library/LaunchDaemons/$LABEL.plist
DAEMON=/var/jb/opt/xcpad/tools/xcpd.py
ROOTDIR=/var/mobile/XCPad
LOG=$ROOTDIR/xcpd.log
ERR=$ROOTDIR/xcpd.err

if [ "$1" = "--check" ]; then
    echo "== 守护状态自检"
    echo "plist   : $PLIST $([ -f "$PLIST" ] && echo 在 || echo 不在)"
    echo "python  : $PY"
    echo "xcpd.py : $DAEMON $([ -f "$DAEMON" ] && echo 在 || echo 不在)"
    echo "jb      : $(readlink -f /var/jb 2>/dev/null || echo /var/jb)"
    launchctl print system/$LABEL 2>/dev/null | head -12 || echo "launchctl 没有 $LABEL"
    ps -A 2>/dev/null | grep -c xcpd.py | sed 's/^/xcpd 进程数: /'
    "$PY" - <<'PY_EOF' || true
import json, urllib.request
for path in ("/api/status", "/api/diag"):
    try:
        d = json.load(urllib.request.urlopen("http://127.0.0.1:8231" + path, timeout=3))
        print(path, "->", json.dumps(d, ensure_ascii=False)[:600])
    except Exception as e:
        print(path, "-> 连不上:", e)
PY_EOF
    exit 0
fi

if [ "$1" = "--off" ]; then
    launchctl bootout system/$LABEL 2>/dev/null || true
    launchctl unload -w "$PLIST" 2>/dev/null || true
    rm -f "$PLIST"
    echo "✓ 已卸掉 $LABEL"
    exit 0
fi

PY=/var/jb/usr/bin/python3
[ -x "$PY" ] || PY=/var/jb/usr/bin/python
if [ ! -x "$PY" ]; then
    echo "✗ 没 python3。先装：apt install python3"
    exit 1
fi
if [ ! -f "$DAEMON" ]; then
    echo "✗ 缺 $DAEMON —— 先跑 sh install/04-runtime.sh"
    exit 1
fi

mkdir -p /var/jb/Library/LaunchDaemons "$ROOTDIR"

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
		<string>8231</string>
	</array>
	<key>UserName</key>
	<string>mobile</string>
	<key>GroupName</key>
	<string>mobile</string>
	<key>EnvironmentVariables</key>
	<dict>
		<key>PATH</key>
		<string>/var/jb/usr/bin:/var/jb/basebin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
		<key>HOME</key>
		<string>/var/mobile</string>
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

chmod 0644 "$PLIST"
chown 0:0 "$PLIST" 2>/dev/null || true

echo "== 写入 $PLIST"
# 先停旧的，再加载（两种 launchctl 语法都试，iOS 版本差异大）
launchctl bootout system/$LABEL 2>/dev/null || true
launchctl unload -w "$PLIST" 2>/dev/null || true

if launchctl bootstrap system "$PLIST" 2>/dev/null; then
    echo "✓ launchctl bootstrap system 成功"
else
    echo "   bootstrap 不通，退回 load -w"
    launchctl load -w "$PLIST" 2>/dev/null || launchctl bootstrap system "$PLIST" 2>/dev/null || {
        echo "✗ launchctl 两种写法都没成"; echo "  手动试：launchctl load -w $PLIST"; exit 1; }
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
