#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
xcpd —— XCPad 构建守护进程（越狱形态 C）

为什么要有它（实机报告 §4.4 的硬结论）:
  App 一旦带上 no-sandbox 就起不来，拿不到 no-sandbox 就没法 exec 子进程。
  所以「点一下编译」必须发生在**非 App 的特权进程**里：
  登录 shell / launchd 起的守护进程 / NewTerm，然后把界面丢给 Safari。

启动:
    xcpd --root /var/mobile/XCPad --port 8231
    # 后台常驻:
    nohup /var/jb/usr/bin/python3 /var/jb/opt/xcpad/tools/xcpd.py >/tmp/xcpd.log 2>&1 &

然后 Safari 打开 http://127.0.0.1:8231

接口（全部只在 127.0.0.1 上监听，不鉴权，别改成 0.0.0.0）:
    GET  /                       单页 IDE
    GET  /api/status             环境探测（含两条路线可用性）
    GET  /api/list?dir=<rel>     列目录
    GET  /api/read?file=<rel>    读文件
    POST /api/write              {file, content}
    POST /api/new                {name, kind: app|plugin|tweak}
    POST /api/build              {dir, install?, route: a|b|auto} -> {id}
    GET  /api/log?id=<id>        SSE: line / done 事件
    POST /api/install            {dir}

两条编译路线（由前端选择，不写死）:
    a = 原生：设备上的 clang/ld64/ldid（越狱才有）
    b = TheosLab：内嵌 ARM64 Linux 里跑 clang17/ld64.lld/Theos（未越狱用）
    auto = 哪条可用走哪条，优先 a
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import traceback
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# ---------------------------------------------------------------------------
ROOT = "/var/mobile/XCPad"
PORT = 8231
HOST = "127.0.0.1"
TOOLS = "/var/jb/opt/xcpad/tools"
TEMPLATES = "/var/jb/opt/xcpad/templates"
THEOS = "/var/jb/opt/theos"
JB = "/var/jb"
# 路线 B 的运行时（TheosLab 复刻）：fs = Alpine 根，theoslab-build = 进 fs 跑构建的适配器
THEOSLAB = os.environ.get("XCPAD_THEOSLAB", "/var/jb/opt/theoslab")
ROUTE_DEFAULT = os.environ.get("XCPAD_ROUTE", "auto")
SDK_CHOICE = os.environ.get("XCPAD_SDK", "")   # 空 = 自动（设备自带优先）
WEB_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "web")

# 世界 J（越狱侧）：roothide 的 python3 是 vroot 程序，它眼里的 "/" 就是 jbroot，
# 所以工具在 /usr/bin、/bin、/basebin；/rootfs/... 才是真实系统根。
# 下面这些目录按顺序试，哪个能执行就用哪个。
TOOL_DIRS = ["/usr/bin", "/bin", "/usr/local/bin", "/basebin",
             "/usr/sbin", "/sbin",
             "/var/jb/usr/bin", "/var/jb/bin",
             "/rootfs/usr/bin", "/rootfs/bin"]
PATH_ENV = ":".join(TOOL_DIRS)


def find_tool(name):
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


def log(msg):
    sys.stderr.write("[xcpd] %s\n" % msg)
    sys.stderr.flush()


# 守护进程可以动手的地方：共享目录 + App 自己的沙箱容器。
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
    return rp


def sh(cmd):
    """跑一条 shell 命令取第一行输出，失败返回空（仅用于取版本号）。"""
    try:
        out = subprocess.run(cmd, shell=True, capture_output=True, text=True,
                             timeout=15, env=dict(os.environ, PATH=PATH_ENV))
        return (out.stdout or out.stderr or "").strip().splitlines()[0]
    except Exception:
        return ""


def ver(path):
    """取某个可执行文件的第一行 --version。"""
    if not path:
        return ""
    try:
        out = subprocess.run([path, "--version"], capture_output=True, text=True, timeout=10)
        txt = (out.stdout or "") + (out.stderr or "")
        return txt.strip().splitlines()[0] if txt.strip() else ""
    except Exception:
        return ""


def find_sdk():
    for c in find_sdk_list():
        return c["path"]
    return ""


def sdk_ver(path):
    m = re.search(r"iPhoneOS(\d+(?:\.\d+)?)", os.path.basename(path.rstrip("/")))
    return m.group(1) if m else "?"


def find_sdk_list():
    """设备自带 + Theos + 已下载，去重后按版本倒序列出（供界面选择）。"""
    out, seen = [], set()

    def add(path, src):
        if not path or not os.path.isdir(path):
            return
        rp = os.path.realpath(path)
        if rp in seen:
            return
        seen.add(rp)
        out.append({"path": path, "src": src, "version": sdk_ver(path)})

    add("/usr/share/SDKs/iPhoneOS.sdk", "设备自带")
    for base, src in ((os.path.join(THEOS, "sdks"), "Theos"),
                      ("/var/jb/opt/xcpad/sdks", "已下载")):
        if os.path.isdir(base):
            for n in os.listdir(base):
                if n.endswith(".sdk"):
                    add(os.path.join(base, n), src)
    out.sort(key=lambda x: (x["version"], x["path"]), reverse=True)
    return out


def current_sdk():
    if SDK_CHOICE and os.path.isdir(SDK_CHOICE):
        return SDK_CHOICE
    for c in find_sdk_list():
        return c["path"]
    return ""


PREF_DIR = "/var/jb/opt/xcpad"


def read_choice(name):
    """界面/CLI 存下来的偏好：/var/jb/opt/xcpad/<name>.choice"""
    p = os.path.join(PREF_DIR, name + ".choice")
    try:
        with open(p, "r", encoding="utf-8") as f:
            return (f.read() or "").strip()
    except Exception:
        return ""


def env_for_build():
    env = dict(os.environ)
    env["PATH"] = PATH_ENV
    env["THEOS"] = THEOS
    env["THEOS_PACKAGE_SCHEME"] = "rootless"
    env["XCPAD"] = "1"
    env["XCPAD_TOOLS"] = TOOLS
    return env


# ---------------------------------------------------------------------------
# 两条路线（前端可切，不写死）
def route_a_why():
    if not find_tool("clang"):
        return "缺 clang（跑 install/01-toolchain.sh）"
    if not find_sdk():
        return "缺 iPhoneOS SDK（跑 install/02-sdk.sh）"
    return ""


def theos_native_ready():
    if not os.path.isdir(os.path.join(THEOS, "makefiles")):
        return "缺 Theos（%s 里没有 makefiles）" % THEOS
    if not find_tool("make"):
        return "缺 make（apt install make）"
    if not find_tool("clang"):
        return "缺 clang"
    return ""


def route_b_backend():
    """B 的后端：theoslab = 内嵌 Linux；native = 用设备自己的 clang 跑 Theos make package。"""
    if os.path.isdir(os.path.join(THEOSLAB, "fs")) and \
       os.access(os.path.join(THEOSLAB, "theoslab-build"), os.X_OK):
        return "theoslab", ""
    why = theos_native_ready()
    if why:
        return "", "缺运行时 %s/fs；原生 Theos 也起不来：%s" % (THEOSLAB, why)
    return "native", ""


def route_b_why():
    _backend, why = route_b_backend()
    return why


def routes_status():
    aw, bw = route_a_why(), route_b_why()
    return {
        "default": ROUTE_DEFAULT,
        "theoslab": THEOSLAB,
        "routes": {
            "a": {"id": "a", "name": "原生（越狱）", "ready": not aw, "why": aw},
            "b": {"id": "b", "name": "TheosLab（内嵌 Linux）", "ready": not bw, "why": bw,
                  "backend": route_b_backend()[0]},
        },
    }


def resolve_route(want):
    w = (want or ROUTE_DEFAULT or "auto").lower()
    if w in ("a", "native", "jb"):
        return "a"
    if w in ("b", "theoslab", "jailed", "linux"):
        return "b"
    if not route_a_why():
        return "a"
    if not route_b_why():
        return "b"
    return "a"


# ---------------------------------------------------------------------------
class Job(object):
    def __init__(self, jid, title):
        self.id = jid
        self.title = title
        self.lines = []
        self.done = False
        self.code = None
        self.artifacts = []
        self.lock = threading.Lock()

    def add(self, line):
        with self.lock:
            self.lines.append(line)

    def finish(self, code, artifacts=None):
        with self.lock:
            self.code = code
            self.artifacts = artifacts or []
            self.done = True

    def snapshot(self, start):
        with self.lock:
            return self.lines[start:], self.done, self.code, self.artifacts


JOBS = {}
JOBS_LOCK = threading.Lock()
SEQ = [0]


def new_job(title):
    with JOBS_LOCK:
        SEQ[0] += 1
        jid = "%d-%d" % (int(time.time()), SEQ[0])
        job = Job(jid, title)
        JOBS[jid] = job
        # 只留最近 20 个
        if len(JOBS) > 20:
            for k in sorted(JOBS.keys())[:-20]:
                JOBS.pop(k, None)
        return job


def collect_artifacts(project):
    out = []
    for sub in ("build", "packages"):
        d = os.path.join(project, sub)
        if not os.path.isdir(d):
            continue
        for n in sorted(os.listdir(d)):
            if n.endswith((".ipa", ".deb", ".app", ".dylib")):
                p = os.path.join(d, n)
                out.append({"name": n, "path": rel_of(p),
                            "size": os.path.getsize(p) if os.path.isfile(p) else 0})
    return out


def run_build(job, project, then_install, route="auto", sdk=""):
    try:
        route = resolve_route(route)
        b_backend = ""
        if route == "b":
            b_backend, _why_b = route_b_backend()
            if not b_backend:
                job.add("! 路线 B 用不了: " + _why_b)
                job.add("  已自动降级到路线 A（设备自带 clang，产物一样能出）")
                route = "a"
        job.add("== 路线 %s" % ("A 原生（越狱工具链）" if route == "a" else "B TheosLab（内嵌 Linux）"))
        use_sdk = sdk if (sdk and os.path.isdir(sdk)) else current_sdk()
        if use_sdk:
            job.add("== SDK  %s" % use_sdk)

        if route == "b" and b_backend == "theoslab":
            cmd = [os.path.join(THEOSLAB, "theoslab-build"), project]
            env = env_for_build()
            env["XCP_ROUTE"] = "b"
            env["THEOSLAB_ROOTFS"] = os.path.join(THEOSLAB, "fs")
        elif route == "b":
            if not os.path.isfile(os.path.join(project, "Makefile")):
                job.add("! 这个目录没有 Makefile（Theos 项目才有），B 改用 A 的构建脚本")
                module = os.path.join(project, "xc_build.sh")
                if not os.path.isfile(module):
                    job.add("✗ 目录里没有 xc_build.sh 或 Makefile")
                    job.finish(2)
                    return
                cmd = [sh_path(), "./xc_build.sh"]
            else:
                job.add("== Theos 原生：make package（用设备自带 clang，不需要内嵌 Linux）")
                cmd = ["make", "package", "FINALPACKAGE=1"]
            env = env_for_build()
            env["XCP_ROUTE"] = "b"
        else:
            module = os.path.join(project, "xc_build.sh")
            if os.path.isfile(module):
                cmd = [sh_path(), "./xc_build.sh"]
            elif os.path.isfile(os.path.join(project, "Makefile")):
                cmd = ["make", "package", "FINALPACKAGE=1"]
            else:
                job.add("✗ 目录里没有 xc_build.sh 或 Makefile")
                job.finish(2)
                return
            env = env_for_build()
            env["XCP_ROUTE"] = "a"
        if use_sdk:
            env["SDK"] = use_sdk

        job.add("$ cd " + rel_of(project))
        job.add("$ " + " ".join(cmd))
        try:
            proc = subprocess.Popen(cmd, cwd=project, env=env,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                    text=True, bufsize=1)
        except Exception as e:
            job.add("✗ 无法启动: %s" % e)
            job.finish(127)
            return

        for line in proc.stdout:
            job.add(line.rstrip("\n"))
        code = proc.wait()
        arts = collect_artifacts(project)
        if code == 0:
            job.add("✓ 构建成功（%d 个产物）" % len(arts))
        else:
            job.add("✗ 构建失败 exit=%d" % code)
        job.finish(code, arts)

        if code == 0 and then_install and arts:
            do_install(job, project, arts)
    except Exception:
        job.add(traceback.format_exc())
        job.finish(1)


def newest_artifact(project):
    best = None
    for sub in ("build", "packages"):
        d = os.path.join(project, sub)
        if not os.path.isdir(d):
            continue
        for n in os.listdir(d):
            if not n.endswith((".ipa", ".deb", ".app")):
                continue
            p = os.path.join(d, n)
            t = os.path.getmtime(p)
            if best is None or t > best[0]:
                best = (t, p)
    return best[1] if best else None


def to_system_path(p):
    """vroot 进程的路径 → 系统进程（TrollStore / uiopen）看得懂的路径。

    roothide 的 python3 是 vroot 程序：它眼中的 / 是 jbroot，真实系统挂在 /rootfs。
    交给系统服务前必须去掉 rootfs 前缀，并把 /var 换成 /private/var。
    """
    if not p:
        return p
    q = p
    if q.startswith("/rootfs/"):
        q = q[len("/rootfs"):]
    if q.startswith("/var/"):
        q = "/private" + q
    elif q.startswith("/mobile/"):
        q = "/private/var/" + q[len("/mobile/"):]
    return q


def find_trollstore_docs():
    """TrollStore 的沙盒 Documents —— 它只读得到自己容器里的 IPA。"""
    base = "/var/mobile/Containers/Data/Application"
    try:
        names = os.listdir(base)
    except OSError:
        return None
    for cdir in names:
        meta = os.path.join(base, cdir,
                            ".com.apple.mobile_container_manager.metadata.plist")
        if not os.path.exists(meta):
            continue
        try:
            import plistlib
            with open(meta, "rb") as f:
                md = plistlib.load(f)
        except Exception:
            continue
        if md.get("MCMMetadataIdentifier") == "com.opa334.TrollStore":
            docs = os.path.join(base, cdir, "Documents")
            if os.path.isdir(docs):
                return docs
    return None


def stage_for_trollstore(job, target):
    """把 IPA 暂存进 TrollStore 容器，返回系统视角路径。失败就退回原路径的系统视角。"""
    docs = find_trollstore_docs()
    if not docs:
        job.add("   ! 没找到 TrollStore 容器，直接尝试原路径")
        return to_system_path(target)
    staged = os.path.join(docs, os.path.basename(target))
    try:
        shutil.copy2(target, staged)
        os.chmod(staged, 0o644)
        subprocess.run(["chown", "mobile:mobile", staged], capture_output=True)
    except Exception as e:
        job.add("   ! 暂存失败（继续尝试原路径）: %s" % e)
        return to_system_path(target)
    job.add("   已暂存到 TrollStore 容器: " + staged)
    return to_system_path(staged)


def do_install(job, project, arts=None):
    target = None
    if arts:
        for a in arts:
            if a["name"].endswith((".ipa", ".deb")):
                target = os.path.join(ROOT, a["path"])
                break
    if not target:
        target = newest_artifact(project)
    if not target or not os.path.exists(target):
        job.add("✗ 没找到可安装的产物")
        return

    job.add("==> 安装 " + os.path.basename(target))
    if target.endswith(".deb"):
        p = subprocess.run(["dpkg", "-i", target], capture_output=True, text=True,
                           env=env_for_build())
        job.add((p.stdout or "") + (p.stderr or ""))
        subprocess.Popen([sh_path(), "-c",
                          (find_tool("sbreload") or "/usr/bin/sbreload") +
                          " >/dev/null 2>&1 || killall -9 SpringBoard"])
        job.add("✓ 已装 deb，桌面正在重载")
        return

    if target.endswith(".ipa") and shutil.which("uiopen"):
        # 两个坑一起修：① rootfs 前缀 TrollStore 不认 ② 它读不到别的容器的文件
        sys_target = stage_for_trollstore(job, target)
        r = subprocess.run(["uiopen", "--url",
                            "apple-magnifier://install?url=file://" + sys_target],
                           capture_output=True, text=True, env=env_for_build())
        if r.returncode == 0:
            job.add("✓ 已交给 TrollStore 安装")
            return
        job.add("! uiopen 失败，回退到 /var/jb/Applications")

    # 回退：解包 → cp → uicache
    tmp = os.path.join("/tmp", "xcpd-install")
    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp, exist_ok=True)
    if target.endswith(".ipa"):
        import zipfile
        with zipfile.ZipFile(target) as z:
            z.extractall(tmp)
        apps = [os.path.join(dp, d) for dp, dn, fn in os.walk(os.path.join(tmp, "Payload"))
                for d in dn if d.endswith(".app")]
        if not apps:
            job.add("✗ IPA 里没有 Payload/*.app")
            return
        src = apps[0]
    else:
        src = target

    name = os.path.basename(src)
    dest_dir = os.path.join(JB, "Applications")
    os.makedirs(dest_dir, exist_ok=True)
    dest = os.path.join(dest_dir, name)
    shutil.rmtree(dest, ignore_errors=True)
    shutil.copytree(src, dest)
    for dp, dn, fn in os.walk(dest):
        os.chmod(dp, 0o755)
        for f in fn:
            try:
                os.chmod(os.path.join(dp, f), 0o755)
            except OSError:
                pass
    ent = os.path.join(project, "entitlements.plist")
    exe = os.path.join(dest, name[:-4])
    ldid = find_tool("ldid") or "ldid"
    if os.path.exists(exe):
        subprocess.run([ldid, "-S" + ent, exe] if os.path.exists(ent) else [ldid, "-S", exe],
                       capture_output=True)
    uicache = find_tool("uicache") or "/var/jb/usr/bin/uicache"
    if os.path.exists(uicache):
        subprocess.run([uicache, "-p", dest], capture_output=True)
    job.add("✓ 已安装 " + dest + "（回桌面看图标）")


# ---------------------------------------------------------------------------
class Handler(BaseHTTPRequestHandler):
    server_version = "xcpd/0.2"

    def log_message(self, fmt, *args):
        log("%s %s" % (self.address_string(), fmt % args))

    # ---- 基础 ----
    def _send(self, code, body, ctype="application/json; charset=utf-8"):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _json(self, obj, code=200):
        self._send(code, json.dumps(obj, ensure_ascii=False))

    def _err(self, msg, code=400):
        self._json({"ok": False, "error": msg}, code)

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        if not raw:
            return {}
        try:
            return json.loads(raw.decode("utf-8"))
        except Exception:
            return {}

    # ---- 路由 ----
    def do_GET(self):
        try:
            u = urllib.parse.urlparse(self.path)
            q = urllib.parse.parse_qs(u.query)
            p = u.path

            if p in ("/", "/index.html"):
                idx = os.path.join(WEB_DIR, "index.html")
                if not os.path.isfile(idx):
                    return self._send(500, "web/index.html 不存在", "text/plain; charset=utf-8")
                with open(idx, "r", encoding="utf-8") as f:
                    return self._send(200, f.read(), "text/html; charset=utf-8")

            if p == "/api/status":
                clang = find_tool("clang")
                ldid = find_tool("ldid")
                py = find_tool("python3") or find_tool("python")
                return self._json({
                    "ok": True,
                    "root": ROOT,
                    "sdk": current_sdk(),
                    "sdk_list": find_sdk_list(),
                    "clang": clang,
                    "clang_version": ver(clang),
                    "ldid": ldid,
                    "python": (ver(py) or sys.version.split()[0]),
                    "theos": THEOS if os.path.isdir(os.path.join(THEOS, "makefiles")) else "",
                    "jailbreak": "roothide" if os.path.exists(os.path.join(JB, "basebin", "jbctl")) else "rootless",
                    "uiopen": bool(shutil.which("uiopen")),
                    "routes": routes_status(),
                })

            if p == "/api/diag":
                # 守护进程视角的自检：App 那边看不到 /var/jb 时，靠这个判断是
                # "工具没装" 还是 "守护进程自己也没权限/没 PATH"
                import platform
                def which(x):
                    return find_tool(x)
                sdk_hit = [s for s in ("/usr/share/SDKs/iPhoneOS.sdk",
                                       os.path.join(JB, "opt/theos/sdks/iPhoneOS16.5.sdk"),
                                       os.path.join(JB, "opt/theos/sdks/iPhoneOS16.4.sdk"))
                           if os.path.isdir(s)]
                return self._json({
                    "ok": True,
                    "pid": os.getpid(),
                    "user": __import__("getpass").getuser(),
                    "uname": platform.machine() + " / Darwin " + platform.release(),
                    "cwd": os.getcwd(),
                    "jb": JB,
                    "jb_scan": jb_candidates(),
                    "sh": sh_path(),
                    "root_real": os.path.realpath(ROOT),
                    "jb_real": os.path.realpath(JB),
                    "jb_readable": os.access(JB, os.R_OK),
                    "path": os.environ.get("PATH", ""),
                    "which": {"clang": which("clang"), "ldid": which("ldid"),
                              "python3": which("python3") or which("python"),
                              "make": which("make"), "dpkg": which("dpkg")},
                    "sdk_hit": sdk_hit,
                    "root": ROOT,
                    "root_writable": os.access(ROOT, os.W_OK),
                })

            if p == "/api/list":
                d = q.get("dir", [""])[0]
                path = safe_path(d, must_exist=True)
                if not os.path.isdir(path):
                    return self._err("不是目录")
                items = []
                for n in sorted(os.listdir(path)):
                    if n.startswith("."):
                        continue
                    full = os.path.join(path, n)
                    items.append({
                        "name": n,
                        "dir": os.path.isdir(full),
                        "size": os.path.getsize(full) if os.path.isfile(full) else 0,
                        "mtime": int(os.path.getmtime(full)),
                    })
                items.sort(key=lambda x: (not x["dir"], x["name"].lower()))
                return self._json({"ok": True, "path": rel_of(path) if path != os.path.realpath(ROOT) else "",
                                   "entries": items})

            if p == "/api/read":
                f = q.get("file", [""])[0]
                path = safe_path(f, must_exist=True)
                if os.path.isdir(path):
                    return self._err("是目录")
                if os.path.getsize(path) > 2 * 1024 * 1024:
                    return self._err("文件太大")
                try:
                    with open(path, "r", encoding="utf-8", errors="replace") as fh:
                        return self._json({"ok": True, "path": rel_of(path), "content": fh.read()})
                except Exception as e:
                    return self._err("读不了: %s" % e)

            if p == "/api/log":
                return self._sse(q.get("id", [""])[0])

            return self._err("404", 404)
        except ValueError as e:
            return self._err(str(e))
        except Exception:
            return self._err(traceback.format_exc(), 500)

    def do_POST(self):
        try:
            u = urllib.parse.urlparse(self.path)
            data = self._body()

            if u.path == "/api/write":
                path = safe_path(data.get("file", ""))
                if os.path.isdir(path):
                    return self._err("是目录")
                os.makedirs(os.path.dirname(path), exist_ok=True)
                with open(path, "w", encoding="utf-8") as fh:
                    fh.write(data.get("content", ""))
                return self._json({"ok": True, "path": rel_of(path)})

            if u.path == "/api/new":
                return self._new_project(data)

            if u.path == "/api/build":
                d = data.get("dir", "")
                project = safe_path(d, must_exist=True)
                if not os.path.isdir(project):
                    return self._err("不是目录")
                route = (data.get("route") or ROUTE_DEFAULT or "auto")
                sdk = data.get("sdk") or ""
                job = new_job("build " + rel_of(project))
                t = threading.Thread(target=run_build,
                                     args=(job, project, bool(data.get("install")), route, sdk))
                t.daemon = True
                t.start()
                return self._json({"ok": True, "id": job.id, "route": resolve_route(route),
                                   "sdk": sdk or current_sdk()})

            if u.path == "/api/install":
                d = data.get("dir", "")
                project = safe_path(d, must_exist=True)
                job = new_job("install " + rel_of(project))
                t = threading.Thread(target=lambda: (do_install(job, project),
                                                     job.finish(0)))
                t.daemon = True
                t.start()
                return self._json({"ok": True, "id": job.id})

            return self._err("404", 404)
        except ValueError as e:
            return self._err(str(e))
        except Exception:
            return self._err(traceback.format_exc(), 500)

    # ---- 建项目 ----
    def _new_project(self, data):
        name = (data.get("name") or "").strip()
        kind = data.get("kind") or "app"
        if not name or not name[0].isalpha() or not all(c.isalnum() or c == "_" for c in name):
            return self._err("名字只能用字母数字下划线，字母开头")
        tpl = os.path.join(TEMPLATES, kind)
        if not os.path.isdir(tpl):
            return self._err("模板不存在: %s（先跑 install/04-runtime.sh）" % tpl)
        dst = safe_path(name)
        if os.path.exists(dst):
            return self._err("已存在: " + name)
        shutil.copytree(tpl, dst)
        bundle = "com.fujiang." + name.lower()
        for dp, dn, fn in os.walk(dst):
            for f in fn:
                p = os.path.join(dp, f)
                try:
                    with open(p, "r", encoding="utf-8") as fh:
                        s = fh.read()
                except Exception:
                    continue
                s = s.replace("__APPNAME__", name).replace("__BUNDLEID__", bundle)
                s = s.replace("__MINIOS__", "16.0")
                with open(p, "w", encoding="utf-8") as fh:
                    fh.write(s)
        bs = os.path.join(dst, "xc_build.sh")
        if os.path.isfile(bs):
            os.chmod(bs, 0o755)
        return self._json({"ok": True, "path": rel_of(dst)})

    # ---- SSE 日志 ----
    def _sse(self, jid):
        job = JOBS.get(jid)
        if not job:
            return self._err("没有这个 job", 404)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("X-Accel-Buffering", "no")
        self.end_headers()
        idx = 0
        while True:
            lines, done, code, arts = job.snapshot(idx)
            for ln in lines:
                payload = json.dumps({"type": "line", "line": ln}, ensure_ascii=False)
                self.wfile.write(("data: %s\n\n" % payload).encode("utf-8"))
                idx += 1
            if lines:
                self.wfile.flush()
            if done and idx >= len(job.lines):
                payload = json.dumps({"type": "done", "code": code, "artifacts": arts},
                                     ensure_ascii=False)
                self.wfile.write(("data: %s\n\n" % payload).encode("utf-8"))
                self.wfile.flush()
                return
            time.sleep(0.15)


def main():
    global ROOT, PORT, HOST, TOOLS, TEMPLATES, THEOS, ROUTE_DEFAULT, SDK_CHOICE

    ap = argparse.ArgumentParser(description="XCPad 构建守护进程")
    ap.add_argument("--root", default=ROOT)
    ap.add_argument("--port", type=int, default=PORT)
    ap.add_argument("--host", default=HOST)
    ap.add_argument("--tools", default=TOOLS)
    ap.add_argument("--theos", default=THEOS)
    ap.add_argument("--route", default=None, choices=["auto", "a", "b"],
                    help="默认编译路线（界面上还能再切；空则读 route.choice）")
    ap.add_argument("--sdk", default=None, help="强制使用的 iPhoneOS.sdk 路径（空则读 sdk.choice）")
    args = ap.parse_args()

    ROOT = os.path.abspath(args.root)
    PORT = args.port
    HOST = args.host
    TOOLS = args.tools
    THEOS = args.theos
    ROUTE_DEFAULT = args.route or read_choice("route") or os.environ.get("XCPAD_ROUTE", "auto")
    SDK_CHOICE = args.sdk or read_choice("sdk") or os.environ.get("XCPAD_SDK", "")
    TEMPLATES = os.path.join(os.path.dirname(os.path.abspath(args.tools)), "templates")
    if not os.path.isdir(TEMPLATES):
        TEMPLATES = "/var/jb/opt/xcpad/templates"

    os.makedirs(ROOT, exist_ok=True)
    srv = ThreadingHTTPServer((HOST, PORT), Handler)
    log("root   : %s" % ROOT)
    log("templates: %s" % TEMPLATES)
    log("sdk    : %s" % (current_sdk() or "(未找到)"))
    for c in find_sdk_list():
        log("  sdk  %-8s %s" % (c["version"], c["path"]))
    rs = routes_status()
    for k in ("a", "b"):
        r = rs["routes"][k]
        log("route %s : %s%s" % (k.upper(), "可用" if r["ready"] else "不可用 — ", "" if r["ready"] else r["why"]))
    log("listen : http://%s:%d" % (HOST, PORT))
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        log("bye")


if __name__ == "__main__":
    main()
