#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""打 XCPad 编译引擎的 deb（纯 Python，不需要 dpkg-deb）。

用法：
    python3 install/engine/build.py [输出路径]

产物默认 build/XCPad-engine-<version>.deb。

包里装什么（目标是"装完这条命令，App 点构建就能编"）：
  /var/jb/opt/xcpad/tools/{xcpd.py,ipa.py,xcp}      守护进程 + 打包器 + CLI
  /var/jb/opt/xcpad/templates/{app,tweak,plugin}/   新建项目用的模板
  /var/jb/opt/xcpad/{xcpd-boot.sh,fetch-sdk.sh,plist} postinst 拿去铺到真实根
App 本体不在这里（TrollStore 那份继续当编辑器）。
"""
import io
import os
import sys
import tarfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
VERSION = "0.18.1"
PKG = "com.fujiang.xcpd"

# 单个文件：(源, 包内路径, 权限)
FILES = [
    (os.path.join(HERE, "xcpd-boot.sh"), "./opt/xcpad/xcpd-boot.sh", 0o755),
    (os.path.join(HERE, "fetch-sdk.sh"), "./opt/xcpad/fetch-sdk.sh", 0o755),
    (os.path.join(HERE, "com.fujiang.xcpd.plist"), "./opt/xcpad/com.fujiang.xcpd.plist", 0o644),
    (os.path.join(REPO, "tools", "xcpd.py"), "./opt/xcpad/tools/xcpd.py", 0o644),
    (os.path.join(REPO, "tools", "ipa.py"), "./opt/xcpad/tools/ipa.py", 0o644),
    (os.path.join(REPO, "tools", "xcp"), "./opt/xcpad/tools/xcp", 0o755),
]

# 整目录搬：(源目录, 包内前缀)
DIRS = [
    (os.path.join(REPO, "templates", "app"), "./opt/xcpad/templates/app"),
    (os.path.join(REPO, "templates", "tweak"), "./opt/xcpad/templates/tweak"),
    (os.path.join(REPO, "templates", "plugin"), "./opt/xcpad/templates/plugin"),
]


def collect():
    entries = []
    for src, dest, mode in FILES:
        with open(src, "rb") as f:
            entries.append((dest, f.read(), mode))
    for src_dir, prefix in DIRS:
        if not os.path.isdir(src_dir):
            sys.exit("缺目录：%s" % src_dir)
        for root, _dirs, names in os.walk(src_dir):
            names.sort()
            for n in names:
                full = os.path.join(root, n)
                rel = os.path.relpath(full, src_dir).replace(os.sep, "/")
                with open(full, "rb") as f:
                    data = f.read()
                mode = 0o755 if n.endswith(".sh") else 0o644
                entries.append(("%s/%s" % (prefix, rel), data, mode))
    entries.sort(key=lambda e: e[0])
    return entries


def tar_gz(entries):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w") as tf:
        for name, data, mode in entries:
            ti = tarfile.TarInfo(name)
            ti.size = len(data)
            ti.mode = mode
            ti.mtime = 0
            ti.uid = 0
            ti.gid = 0
            ti.uname = "root"
            ti.gname = "wheel"
            tf.addfile(ti, io.BytesIO(data))
    import gzip
    return gzip.compress(buf.getvalue(), 9)


def ar_bytes(members):
    out = io.BytesIO()
    out.write(b"!<arch>\n")
    for name, data in members:
        hdr = "{:<16}{:<12}{:<6}{:<6}{:<8}{:<10}`\n".format(
            name, int(time.time()), 0, 0, "100644", len(data)
        ).encode("ascii")
        assert len(hdr) == 60, len(hdr)
        out.write(hdr)
        out.write(data)
        if len(data) % 2:
            out.write(b"\n")
    return out.getvalue()


def main():
    out_path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
        REPO, "build", "XCPad-engine-%s.deb" % VERSION)

    data_entries = collect()
    installed_kb = sum((len(d) + 1023) // 1024 for _n, d, _m in data_entries)

    control = "\n".join([
        "Package: %s" % PKG,
        "Name: XCPad 编译引擎",
        "Version: %s" % VERSION,
        "Architecture: iphoneos-arm64",
        "Description: 常驻编译守护进程 xcpd + 模板/打包器（沙盒版 App 靠它编译；开机自启、挂了自动重拉）",
        "Maintainer: Fujiang",
        "Author: Fujiang",
        "Section: Development",
        "Depends: firmware (>= 15.0), python3, clang, ld64, ldid, curl, unzip",
        "Installed-Size: %d" % installed_kb,
        "",
    ]).encode("utf-8")

    scripts = []
    for name in ("postinst", "prerm"):
        with open(os.path.join(HERE, name), "rb") as f:
            scripts.append(("./%s" % name, f.read(), 0o755))

    control_tar = tar_gz([("./control", control, 0o644)] + scripts)
    data_tar = tar_gz(data_entries)
    deb = ar_bytes([
        ("debian-binary", b"2.0\n"),
        ("control.tar.gz", control_tar),
        ("data.tar.gz", data_tar),
    ])

    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    with open(out_path, "wb") as f:
        f.write(deb)
    print("OK %s  %d bytes  (%d files, ~%d KiB installed)"
          % (out_path, len(deb), len(data_entries), installed_kb))
    for name, data in (("control.tar.gz", control_tar), ("data.tar.gz", data_tar)):
        print("   %-14s %d bytes" % (name, len(data)))


if __name__ == "__main__":
    main()
