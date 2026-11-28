# -*- coding: utf-8 -*-
"""v0.17: 实验性 —— 包里自带的二进制能不能被 posix_spawn。
通 → 工具链/SDK 可以整体内置进 IPA（沙盒里也能编）；不通 → 只能无沙盒形态。"""
import io, os, sys

BASE = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
MAIN = os.path.join(BASE, "ide", "main.m")
WF = os.path.join(BASE, ".github", "workflows", "build-ipa.yml")

def rd(p):
    with io.open(p, "r", encoding="utf-8", newline="") as f:
        return f.read()

def wr(p, s):
    with io.open(p, "w", encoding="utf-8", newline="") as f:
        f.write(s)

s = rd(MAIN)
done = []

def rep(old, new, tag):
    global s
    if old not in s:
        print("!! MISS:", tag); sys.exit(2)
    if s.count(old) != 1:
        print("!! COUNT(%d):" % s.count(old), tag); sys.exit(3)
    s = s.replace(old, new, 1)
    done.append(tag)

rep('static NSString *const XCVer      = @"v0.16-daemonshare";           // 认包用，别删',
    'static NSString *const XCVer      = @"v0.17-probe";                 // 认包用，别删', "ver")

# 在 XCEnvReport 末尾追加"包内二进制能不能起"
rep('''    if (sh)         [m appendFormat:@"\\n起进程 %@", XCSpawnTest(sh, @[@"-c", @"true"])];
    else if (c)     [m appendFormat:@"\\n起进程 %@", XCSpawnTest(c, @[@"--version"])];
    return m;''',
    '''    if (sh)         [m appendFormat:@"\\n起进程 %@", XCSpawnTest(sh, @[@"-c", @"true"])];
    else if (c)     [m appendFormat:@"\\n起进程 %@", XCSpawnTest(c, @[@"--version"])];
    // 包里自带的 xcprobe：这一条决定"工具链能不能整体内置进 IPA"
    NSString *probe = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"xcprobe"];
    if (XCExists(probe)) {
        [m appendFormat:@"\\n包内二进制 %@", XCSpawnTest(probe, @[])];
    } else {
        [m appendString:@"\\n包内二进制 ⚠ 没有 xcprobe（这个包不是 v0.17）"];
    }
    return m;''', "probe")

wr(MAIN, s)
print("main.m: " + ", ".join(done))

w = rd(WF)
if "xcprobe" in w:
    print("workflow: already")
else:
    anchor = """      - name: 把模板和工具塞进 App 包（这样 IPA 直接装也能新建 / 构建）"""
    add = """      - name: 编一个包内探针（xcprobe：验证沙盒 App 能不能执行包里的二进制）
        run: |
          set -euxo pipefail
          clang -target arm64-apple-ios16.0 -isysroot "$SDK" -O2 ide/xcprobe.c \\
                -o build/XCPad.app/xcprobe
          file build/XCPad.app/xcprobe
          otool -l build/XCPad.app/xcprobe | grep -A3 LC_BUILD_VERSION | head -6

"""
    if anchor not in w:
        print("!! workflow anchor miss"); sys.exit(2)
    w = w.replace(anchor, add + anchor, 1)
    wr(WF, w)
    print("workflow: ok")
