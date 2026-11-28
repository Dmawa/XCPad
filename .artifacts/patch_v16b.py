# -*- coding: utf-8 -*-
"""v0.16b: xcp-serve 在 roothide 的两种世界里都能找到 python3 和 xcpd.py。"""
import io, os, sys

BASE = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
SERVE = os.path.join(BASE, "tools", "xcp-serve")
RM = os.path.join(BASE, "README.md")

def rd(p):
    with io.open(p, "r", encoding="utf-8", newline="") as f:
        return f.read()

def wr(p, s):
    with io.open(p, "w", encoding="utf-8", newline="") as f:
        f.write(s)

s = rd(SERVE)
n0 = len(s)
done = []

def rep(old, new, tag):
    global s
    if old not in s:
        print("!! MISS:", tag); sys.exit(2)
    if s.count(old) != 1:
        print("!! COUNT(%d):" % s.count(old), tag); sys.exit(3)
    s = s.replace(old, new, 1)
    done.append(tag)

rep('export PATH=/var/jb/usr/bin:/var/jb/basebin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin',
    'export PATH=/usr/bin:/bin:/usr/local/bin:/basebin:/var/jb/usr/bin:/var/jb/bin:/usr/sbin:/sbin',
    "path")

rep('''PY=/var/jb/usr/bin/python3
[ -x "$PY" ] || PY=python3
DAEMON=/var/jb/opt/xcpad/tools/xcpd.py''',
    '''PY=/var/jb/usr/bin/python3
[ -x "$PY" ] || PY=$(command -v python3 2>/dev/null || echo /var/jb/usr/bin/python3)
# roothide：/var/jb 可能是虚拟路径，退到 jbroot 语义的 /opt，再退到脚本自己旁边
DAEMON=/var/jb/opt/xcpad/tools/xcpd.py
[ -f "$DAEMON" ] || DAEMON=/opt/xcpad/tools/xcpd.py
[ -f "$DAEMON" ] || DAEMON=$(cd "$(dirname "$0")" 2>/dev/null && pwd)/xcpd.py''', "daemon")

wr(SERVE, s)
print("xcp-serve %d -> %d chars; %s" % (n0, len(s), ", ".join(done)))

# README：把"沙盒必须开守护进程"写成一句能照做的话
r = rd(RM)
if "v0.16-daemonshare" not in r:
    old = "- 状态栏右下角有版本号（`v0.15-jbroot`），**装了新包先认这个**，对不上就是没装上。"
    new = ("- 状态栏右下角有版本号（`v0.16-daemonshare`），**装了新包先认这个**，对不上就是没装上。\n"
           "- **TrollStore 装的 App 编不了，这是设计如此**：沙盒里看不到越狱根、也起不了进程。\n"
           "  开一次守护进程就能编，项目留在 App 沙盒里也行（守护进程读得到）：\n"
           "  `xcp-serve start`，或 `sh /var/jb/opt/xcpad/tools/xcp-serve start`。")
    if old not in r:
        print("!! README anchor miss"); sys.exit(2)
    r = r.replace(old, new, 1)
    wr(RM, r)
    print("readme: ok")
else:
    print("readme: already")
