# -*- coding: utf-8 -*-
"""v0.15-jbroot: xcpd 侧 —— 世界 J（jbroot/roothide）里工具路径、shell 全得自己找。"""
import io, os, sys

P = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tools", "xcpd.py"))

def rd(p):
    with io.open(p, "r", encoding="utf-8", newline="") as f:
        return f.read()

def wr(p, s):
    with io.open(p, "w", encoding="utf-8", newline="") as f:
        f.write(s)

s = rd(P)
n0 = len(s)
done = []

def rep(old, new, tag):
    global s
    if old not in s:
        print("!! MISS:", tag); sys.exit(2)
    if s.count(old) > 1:
        print("!! AMBIG(%d):" % s.count(old), tag); sys.exit(3)
    s = s.replace(old, new, 1)
    done.append(tag)

rep('''PATH_ENV = "/var/jb/usr/bin:/var/jb/basebin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin"''',
    '''# 世界 J（越狱侧）：roothide 的 python3 是 vroot 程序，它眼里的 "/" 就是 jbroot，
# 所以工具在 /usr/bin、/bin、/basebin；/rootfs/... 才是真实系统根。
# 下面这些目录按顺序试，哪个能执行就用哪个。
TOOL_DIRS = ["/usr/bin", "/bin", "/usr/local/bin", "/basebin",
             "/usr/sbin", "/sbin",
             "/var/jb/usr/bin", "/var/jb/bin",
             "/rootfs/usr/bin", "/rootfs/bin"]
PATH_ENV = ":".join(TOOL_DIRS)''', "pathenv")

rep('''def log(msg):''',
    '''def find_tool(name):
    """在世界 J 里找工具：先按 vroot 语义找，再退回 PATH。"""
    for d in TOOL_DIRS:
        p = os.path.join(d, name)
        if os.access(p, os.X_OK):
            return p
    return shutil.which(name) or ""


def sh_path():
    """设备上没有 /bin/sh；越狱侧的 sh 是 dash/bash 提供的。"""
    for n in ("dash", "bash", "sh", "zsh"):
        p = find_tool(n)
        if p:
            return p
    return "/bin/sh"


def jb_candidates():
    """roothide 的 jbroot 是 /var/containers/Bundle/Application/.jbroot-xxxx 这种随机名目录。"""
    out = []
    for base in ("/var/containers/Bundle/Application",
                 "/private/var/containers/Bundle/Application",
                 "/rootfs/var/containers/Bundle/Application"):
        try:
            kids = os.listdir(base)
        except OSError:
            continue
        for k in kids:
            if not k.startswith("."):
                continue
            full = os.path.join(base, k)
            if os.path.isdir(os.path.join(full, "basebin")):
                out.append(full)
    return out


def log(msg):''', "findtool")

rep('''    if not shutil.which("clang"):''',
    '''    if not find_tool("clang"):''', "routeaclang")

rep('''                cmd = ["/bin/sh", "./xc_build.sh"]''',
    '''                cmd = [sh_path(), "./xc_build.sh"]''', "buildsh")

rep('''        subprocess.Popen(["/bin/sh", "-c",
                          "/var/jb/usr/bin/sbreload >/dev/null 2>&1 || killall -9 SpringBoard"])''',
    '''        subprocess.Popen([sh_path(), "-c",
                          (find_tool("sbreload") or "/usr/bin/sbreload") +
                          " >/dev/null 2>&1 || killall -9 SpringBoard"])''', "sbreload")

rep('''    ldid = shutil.which("ldid") or "/var/jb/usr/bin/ldid"''',
    '''    ldid = find_tool("ldid") or "ldid"''', "ldid")

rep('''    uicache = "/var/jb/usr/bin/uicache"''',
    '''    uicache = find_tool("uicache") or "/var/jb/usr/bin/uicache"''', "uicache")

rep('''                clang = shutil.which("clang") or ""
                ldid = shutil.which("ldid") or ""
                py = shutil.which("python3") or shutil.which("python") or ""''',
    '''                clang = find_tool("clang")
                ldid = find_tool("ldid")
                py = find_tool("python3") or find_tool("python")''', "statuswhich")

rep('''                def which(x):
                    return shutil.which(x) or ""''',
    '''                def which(x):
                    return find_tool(x)''', "diagwhich")

rep('''                    "jb": JB,''',
    '''                    "jb": JB,
                    "jb_scan": jb_candidates(),
                    "sh": sh_path(),
                    "root_real": os.path.realpath(ROOT),''', "diagjb")

wr(P, s)
print("ok %d -> %d bytes" % (n0, len(s)))
print("applied:", ", ".join(done))
