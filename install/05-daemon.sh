#!/bin/sh
# ---------------------------------------------------------------------------
# 05-daemon.sh —— 守护进程的状态检查与（可选）手动部署
#
#   默认行为：什么都不改，只检查并打印建议（dry-run）
#   要真动手必须显式加 --yes
#
#   sh install/05-daemon.sh            # 只检查
#   sh install/05-daemon.sh --yes      # 部署/更新（tools 放 data 分区，plist 放真实 /Library）
#   sh install/05-daemon.sh --off      # 只停服务，不删文件
#   sh install/05-daemon.sh --clean    # 停服务 + 删 plist + 删 data 分区里的 tools/templates
#
# 为什么默认 dry-run：这个脚本会碰系统分区，不该"一跑就改"。手册见
# docs/守护进程-手工部署.md（那份也是纯手工命令，没有自动执行）。
# ---------------------------------------------------------------------------
set +e

LABEL=com.fujiang.xcpd
REAL=/var/mobile/XCPad
RB=""
[ -d /rootfs/Library ] && RB=/rootfs
PLIST="$RB/Library/LaunchDaemons/$LABEL.plist"

PY=/var/jb/usr/bin/python3
[ -x "$PY" ] || PY="$RB/var/jb/usr/bin/python3"
LC=/var/jb/usr/bin/launchctl
[ -x "$LC" ] || LC="$RB/var/jb/usr/bin/launchctl"
[ -x "$LC" ] || LC=$(command -v launchctl)

probe() {
    [ -x "$PY" ] || { echo "  api   : ✗ 没有 python3，跳过"; return; }
    "$PY" - <<'PY_EOF'
import json, urllib.request
try:
    d = json.load(urllib.request.urlopen("http://127.0.0.1:8231/api/status", timeout=4))
    r = d.get("routes") or {}
    print("  api   : ✓ clang=%s  sdk=%s  routeA=%s"
          % (d.get("clang"), d.get("sdk"), (r.get("a") or {}).get("ready")))
except Exception as e:
    print("  api   : ✗ 连不上（%s）" % e)
PY_EOF
}

status() {
    echo "== 当前状态（只读）"
    echo "  工具链: clang=$([ -x /var/jb/usr/bin/clang ] && echo 在 || echo 缺)" \
         "ldid=$([ -x /var/jb/usr/bin/ldid ] && echo 在 || echo 缺)" \
         "python3=$([ -x "$PY" ] && echo 在 || echo 缺)"
    echo "  plist : $PLIST $([ -f "$PLIST" ] && echo 在 || echo '不在')"
    echo "  tools : $REAL/tools $([ -d "$REAL/tools" ] && echo 在 || echo '不在')"
    echo "  state : $("$LC" print system/$LABEL 2>/dev/null | awk -F'= ' '/state =/{print $2; exit}')"
    probe
}

case "$1" in
    --off)
        echo "== 停服务（不删文件）"
        "$LC" bootout system/$LABEL 2>/dev/null && echo "✓ 已 bootout" || echo "  本来就没在跑"
        exit 0
        ;;
    --clean)
        echo "== 回滚：停服务 + 删 plist + 删 data 分区 tools/templates"
        "$LC" bootout system/$LABEL 2>/dev/null
        rm -f "$PLIST"
        rm -rf "$REAL/tools" "$REAL/templates"
        echo "✓ 已回滚（App 仍可当编辑器）"
        exit 0
        ;;
    --yes)
        ;;
    "")
        status
        echo
        echo "以上只是检查，什么都没改。要真部署：sh install/05-daemon.sh --yes"
        echo "细节与回滚：docs/守护进程-手工部署.md"
        exit 0
        ;;
    *)
        echo "用法: sh install/05-daemon.sh [--yes|--off|--clean]"
        exit 1
        ;;
esac

# ---- 从这里开始才会改东西（--yes）-----------------------------------------
echo "== 部署（--yes）"
APP=$(ls -d /var/containers/Bundle/Application/*/XCPad.app 2>/dev/null | head -1)
SRC=""
for d in "$REAL" "$APP" /var/jb/opt/xcpad; do
    [ -f "$d/tools/xcpd.py" ] && SRC=$d && break
done
if [ -z "$SRC" ]; then
    echo "✗ 找不到 tools/xcpd.py（App 要装过，或已 rsync 到 $REAL）"
    exit 1
fi
if [ "$SRC" != "$REAL" ]; then
    mkdir -p "$REAL"
    cp -R "$SRC/tools" "$SRC/templates" "$REAL/" 2>/dev/null
    echo "  已复制 tools/templates ← $SRC"
fi
chmod -R 0755 "$REAL/tools" 2>/dev/null

mkdir -p "$RB/Library/LaunchDaemons" 2>/dev/null
cat >"$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>/var/jb/usr/bin/python3</string>
		<string>$REAL/tools/xcpd.py</string>
		<string>--root</string>
		<string>$REAL</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>ThrottleInterval</key>
	<integer>5</integer>
	<key>EnvironmentVariables</key>
	<dict>
		<key>PATH</key>
		<string>/var/jb/usr/bin:/var/jb/basebin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
	</dict>
	<key>StandardOutPath</key>
	<string>$REAL/xcpd.log</string>
	<key>StandardErrorPath</key>
	<string>$REAL/xcpd.err</string>
</dict>
</plist>
PLIST_EOF
chmod 0644 "$PLIST" 2>/dev/null
echo "  已写 $PLIST"

"$LC" bootout system/$LABEL 2>/dev/null
"$LC" bootstrap system "$PLIST" 2>/dev/null || "$LC" load -w "$PLIST" 2>/dev/null
sleep 2
status
