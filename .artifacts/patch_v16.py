# -*- coding: utf-8 -*-
"""v0.16-daemonshare: 沙盒 App 只能靠守护进程；项目在 App 容器里也要能编。"""
import io, os, sys

BASE = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
MAIN = os.path.join(BASE, "ide", "main.m")
XCPD = os.path.join(BASE, "tools", "xcpd.py")

def rd(p):
    with io.open(p, "r", encoding="utf-8", newline="") as f:
        return f.read()

def wr(p, s):
    with io.open(p, "w", encoding="utf-8", newline="") as f:
        f.write(s)

# ---------------- main.m ----------------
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

rep('static NSString *const XCVer      = @"v0.15-jbroot";                // 认包用，别删',
    'static NSString *const XCVer      = @"v0.16-daemonshare";           // 认包用，别删',
    "version")

# 守护进程能读 App 容器，所以直接传绝对路径
rep('''    NSString *rel = [self relToRoot:self.projectRoot];
    [self logLine:[NSString stringWithFormat:@"$ POST /api/build {dir: %@, route: %@}",
                     rel, self.routeChoice ?: @"auto"]
            color:[UIColor systemGrayColor]];

    __weak typeof(self) weakSelf = self;
    [XCXcpd buildDir:rel''',
    '''    // 项目可能在 App 自己的沙盒容器里；守护进程是特权进程，绝对路径能直接读，
    // 只要落在白名单（共享目录 / App 容器）里就放行。
    NSString *dir = self.projectRoot;
    [self logLine:[NSString stringWithFormat:@"$ POST /api/build {dir: %@, route: %@}",
                     dir, self.routeChoice ?: @"auto"]
            color:[UIColor systemGrayColor]];

    __weak typeof(self) weakSelf = self;
    [XCXcpd buildDir:dir''', "absdir")

# 弹窗改成"结论 + 一条命令"
rep('''    [self alertTitle:@"这个装法编不了"
             message:[NSString stringWithFormat:
        @"本地起不了 sh、没有可用 clang、守护进程也没开。\\n\\n%@\\n\\n"
        @"能编的两条路，挑一条：\\n\\n"
        @"一、装常驻守护进程（推荐：一次装好，开机自启）\\n"
        @"  在 NewTerm 里跑一次：\\n"
        @"    sh /var/jb/opt/xcpad/install/05-daemon.sh\\n"
        @"  临时起一次也行：xcp-serve start（重启就没了）\\n"
        @"  回来再点「构建」，App 会自动走 127.0.0.1:8231。\\n\\n"
        @"二、装成越狱形态（App 自己就能编）\\n"
        @"  cp -R XCPad.app /var/jb/Applications/\\n"
        @"  ldid -S/var/jb/opt/xcpad/entitlements-jb.plist /var/jb/Applications/XCPad.app/XCPad\\n"
        @"  uicache -p /var/jb/Applications/XCPad.app; sbreload\\n\\n"
        @"（这是报告 4.4 的结论：TrollStore 装的 App 带沙盒，exec 一律被拒；"
        @"特权只能待在守护进程或 /var/jb/Applications 里的 App。）", XCEnvReport()]];''',
    '''    [self alertTitle:@"这个装法要开守护进程"
             message:[NSString stringWithFormat:
        @"%@\\n\\n"
        @"结论：TrollStore 装的 App 带沙盒，看不到越狱根、也起不了进程，"
        @"所以编译必须交给守护进程。\\n\\n"
        @"一步就好（NewTerm 里跑）：\\n"
        @"    xcp-serve start\\n"
        @"没有这个命令就跑：\\n"
        @"    sh /var/jb/opt/xcpad/tools/xcp-serve start\\n\\n"
        @"想开机自启（可选）：\\n"
        @"    sh /var/jb/opt/xcpad/install/05-daemon.sh\\n\\n"
        @"回来点「▶ 构建」，会自动走 127.0.0.1:8231。"
        @"项目就留在 App 自己的沙盒里也能编——守护进程读得到它。", XCEnvReport()]];''',
    "alert")

wr(MAIN, s)
print("main.m %d -> %d chars; %s" % (n0, len(s), ", ".join(done)))

# ---------------- xcpd.py ----------------
x = rd(XCPD)
n1 = len(x)
done2 = []

def rep2(old, new, tag):
    global x
    if old not in x:
        print("!! MISS:", tag); sys.exit(2)
    if x.count(old) != 1:
        print("!! COUNT(%d):" % x.count(old), tag); sys.exit(3)
    x = x.replace(old, new, 1)
    done2.append(tag)

rep2('''def safe_path(rel, must_exist=False):
    """把相对路径限制在 ROOT 内，防 ../ 逃逸。"""
    rel = (rel or "").strip().lstrip("/")
    p = os.path.realpath(os.path.join(ROOT, rel))
    root = os.path.realpath(ROOT)
    if p != root and not p.startswith(root + os.sep):
        raise ValueError("路径越界: %s" % rel)
    if must_exist and not os.path.exists(p):
        raise ValueError("不存在: %s" % rel)
    return p


def rel_of(p):
    return os.path.relpath(p, os.path.realpath(ROOT)).replace(os.sep, "/")''',
    '''# 守护进程可以动手的地方：共享目录 + App 自己的沙箱容器。
# TrollStore 装的 App 项目就在它自己的容器里（App 看不见越狱，守护进程两边都看得见）。
ALLOWED_ROOTS = [ROOT, "/var/mobile/Containers/Data/Application"]


def safe_path(rel, must_exist=False):
    """相对路径按 ROOT 拼；绝对路径只放行白名单，防乱跑。"""
    raw = (rel or "").strip()
    if raw.startswith("/rootfs/"):
        raw = raw[len("/rootfs"):]
    if raw.startswith("/"):
        p = os.path.realpath(raw)
        hit = False
        for a in ALLOWED_ROOTS:
            ra = os.path.realpath(a)
            if p == ra or p.startswith(ra + os.sep):
                hit = True
                break
        if not hit:
            raise ValueError("路径不在白名单: %s" % rel)
    else:
        p = os.path.realpath(os.path.join(ROOT, raw))
        root = os.path.realpath(ROOT)
        if p != root and not p.startswith(root + os.sep):
            raise ValueError("路径越界: %s" % rel)
    if must_exist and not os.path.exists(p):
        raise ValueError("不存在: %s" % rel)
    return p


def rel_of(p):
    """ROOT 里的给相对路径；App 容器里的原样返回绝对路径。"""
    rp = os.path.realpath(p)
    root = os.path.realpath(ROOT)
    if rp == root:
        return ""
    if rp.startswith(root + os.sep):
        return os.path.relpath(rp, root).replace(os.sep, "/")
    return rp''', "safepath")

wr(XCPD, x)
print("xcpd.py %d -> %d chars; %s" % (n1, len(x), ", ".join(done2)))
