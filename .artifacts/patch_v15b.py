# -*- coding: utf-8 -*-
"""v0.15b: 脚本里的 PATH / clang / THEOS 也按世界 J 来（不要写死 /var/jb）。"""
import io, os, sys

BASE = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
MAIN = os.path.join(BASE, "ide", "main.m")

def rd(p):
    with io.open(p, "r", encoding="utf-8", newline="") as f:
        return f.read()

def wr(p, s):
    with io.open(p, "w", encoding="utf-8", newline="") as f:
        f.write(s)

s = rd(MAIN)
n0 = len(s)
done = []

def rep(old, new, tag, cnt=1):
    global s
    if old not in s:
        print("!! MISS:", tag); sys.exit(2)
    if s.count(old) != cnt:
        print("!! COUNT(%d):" % s.count(old), tag); sys.exit(3)
    s = s.replace(old, new)
    done.append(tag)

# 1) 构建环境：PATH 先给 jbroot 语义的目录，再退回 /var/jb；THEOS 也翻成工具路径
rep('''    return [NSString stringWithFormat:
        @"export PATH=/var/jb/usr/bin:/var/jb/bin:/var/jb/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin\\n"
        @"export THEOS=%@\\n"''',
    '''    return [NSString stringWithFormat:
        // 世界 J：工具在 /usr/bin、/bin、/basebin；后面几段是给 rootless/兼容路径兜底的
        @"export PATH=/usr/bin:/bin:/usr/local/bin:/basebin:/usr/sbin:/sbin"
         ":/var/jb/usr/bin:/var/jb/bin:/rootfs/usr/bin:/rootfs/bin\\n"
        @"export THEOS=%@\\n"''', "pathenv")

rep('''        @"export XCPAD=1\\n", XCTheosDir, self.buildArch ?: @"arm64", self.routeChoice ?: @"auto",''',
    '''        @"export XCPAD=1\\n",
        XCJBToolPath(XCJBP(XCTheosDir)), self.buildArch ?: @"arm64", self.routeChoice ?: @"auto",''', "theos")

# 2) 脚本里两条 CLANG/LDID 兜底：改成 command -v 先找
rep('''"CLANG=${CLANG:-/var/jb/usr/bin/clang}\\nLDID=${LDID:-/var/jb/usr/bin/ldid}\\n"''',
    '''"CLANG=${CLANG:-$(command -v clang || echo /var/jb/usr/bin/clang)}\\n"
      "LDID=${LDID:-$(command -v ldid || echo /var/jb/usr/bin/ldid)}\\n"''', "clang", cnt=2)

wr(MAIN, s)
print("main.m %d -> %d bytes; %s" % (n0, len(s), ", ".join(done)))
