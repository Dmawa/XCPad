#!/usr/bin/env sh
# ---------------------------------------------------------------------------
# xc-diag.sh —— 一条命令把"为什么编译不了"需要的信息全打出来
#
# 用法：sh /var/jb/opt/xcpad/tools/xc-diag.sh
# 把输出整段贴出来即可（里面有版本、权限、工具链、守护进程四种视角）
# ---------------------------------------------------------------------------
export PATH=/var/jb/usr/bin:/var/jb/basebin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin

say() { printf '\n== %s\n' "$1"; }
have() { [ -e "$1" ] && echo "  在   $1" || echo "  无   $1"; }

echo "===== XCPad 诊断 $(date '+%F %T') ====="
say "设备"
echo "  $(uname -m) / $(uname -r) / iOS $(sw_vers -productVersion 2>/dev/null || echo '?')"
echo "  jb  -> $(readlink -f /var/jb 2>/dev/null || echo '没有 /var/jb')"

say "工具链"
for t in clang ldid python3 make dpkg ldid2 ld64; do
    p="$(command -v $t 2>/dev/null)"
    if [ -n "$p" ]; then
        echo "  $t = $p"
    else
        echo "  $t = 缺"
    fi
done
[ -x /var/jb/usr/bin/clang ] && /var/jb/usr/bin/clang --version 2>&1 | head -2 | sed 's/^/  /'

say "SDK"
for s in /usr/share/SDKs/iPhoneOS.sdk \
         /var/jb/opt/theos/sdks/iPhoneOS16.5.sdk \
         /var/jb/opt/theos/sdks/iPhoneOS16.4.sdk \
         /var/jb/opt/xcpad/sdks/iPhoneOS.sdk; do
    have "$s"
done

say "装在哪（决定能不能自己编）"
have /var/jb/Applications/XCPad.app
for d in /var/containers/Bundle/Application/*/XCPad.app; do
    [ -d "$d" ] && echo "  在   $d   ← TrollStore 形态，App 自己不能 exec"
done
if [ -f /var/jb/Applications/XCPad.app/XCPad ]; then
    echo "  entitlements:"
    ldid -e /var/jb/Applications/XCPad.app/XCPad 2>/dev/null | grep -E 'no-sandbox|no-container|platform-application|app-sandbox|container-required' | sed 's/^/    /'
fi

say "守护进程"
echo "  plist: $( [ -f /var/jb/Library/LaunchDaemons/com.fujiang.xcpd.plist ] && echo 在 || echo 不在 )"
launchctl print system/com.fujiang.xcpd 2>/dev/null | head -8 | sed 's/^/  /' || echo "  launchctl: 没有这个 label"
echo "  进程: $(ps -A 2>/dev/null | grep -c '[x]cpd.py') 个"

say "xcpd 自检（连 127.0.0.1:8231）"
if [ -x /var/jb/usr/bin/python3 ]; then
    /var/jb/usr/bin/python3 - <<'PYEOF' 2>&1 | sed 's/^/  /'
import json, urllib.request
for path in ("/api/status", "/api/diag"):
    try:
        d = json.load(urllib.request.urlopen("http://127.0.0.1:8231" + path, timeout=4))
        print(path, "->", json.dumps(d, ensure_ascii=False)[:700])
    except Exception as e:
        print(path, "-> 连不上:", e)
PYEOF
else
    echo "  没 python3，跳过"
fi

say "日志尾巴"
tail -12 /var/mobile/XCPad/xcpd.err 2>/dev/null | sed 's/^/  err: /'
tail -12 /var/mobile/XCPad/xcpd.log 2>/dev/null | sed 's/^/  out: /'

echo
echo "===== 到这里，整段贴出来 ====="
