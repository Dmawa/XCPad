# -*- coding: utf-8 -*-
"""把 staged 目录打成 .deb（ar + tar.gz），设备上 dpkg -i 就能装。

用法：python3 mkdeb.py <stage_dir> <out.deb> <package> <version> <arch> [maint]
stage_dir 里的内容是装到根下的（例如 Applications/XCPad.app/...）
"""
import io
import os
import sys
import tarfile
import time


def tar_gz_bytes(root, extra_files=None, modes=None):
    """把 root 目录打成 tar.gz；extra_files = {arcname: (bytes, mode)}。"""
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz", format=tarfile.GNU_FORMAT) as tf:
        entries = []
        for dirpath, dirnames, filenames in (os.walk(root) if root else []):
            dirnames.sort()
            for name in sorted(filenames):
                full = os.path.join(dirpath, name)
                rel = os.path.relpath(full, root).replace(os.sep, "/")
                entries.append((rel, full))
        for rel, full in entries:
            ti = tf.gettarinfo(full, arcname=rel)
            ti.uid = ti.gid = 0
            ti.uname = ti.gname = "root"
            # 可执行文件与脚本保留 755，其余 644
            ti.mode = 0o755 if (os.access(full, os.X_OK) or rel.endswith(".sh")) else 0o644
            with open(full, "rb") as fh:
                tf.addfile(ti, fh)
        for arcname, item in (extra_files or {}).items():
            data, mode = item
            ti = tarfile.TarInfo(arcname)
            ti.size = len(data)
            ti.mode = mode
            ti.uid = ti.gid = 0
            ti.uname = ti.gname = "root"
            ti.mtime = int(time.time())
            tf.addfile(ti, io.BytesIO(data))
    return buf.getvalue()


def ar_bytes(members):
    """members = [(name, bytes)]，按 ar 规范写头。"""
    out = [b"!<arch>\n"]
    for name, data in members:
        hdr = (
            name.ljust(16) + b"0".ljust(12) + b"0".ljust(6) + b"0".ljust(6)
            + b"100644".ljust(8) + str(len(data)).encode().ljust(10) + b"`\n"
        )
        out.append(hdr)
        out.append(data)
        if len(data) % 2:
            out.append(b"\n")
    return b"".join(out)


def main():
    stage, out = sys.argv[1], sys.argv[2]
    package, version, arch = sys.argv[3], sys.argv[4], sys.argv[5]
    maint = sys.argv[6] if len(sys.argv) > 6 else "XCPad <noreply@localhost>"

    installed_kb = 0
    for dirpath, _, filenames in os.walk(stage):
        for n in filenames:
            try:
                installed_kb += os.path.getsize(os.path.join(dirpath, n)) // 1024
            except OSError:
                pass

    control = (
        "Package: %s\n"
        "Name: XCPad\n"
        "Version: %s\n"
        "Architecture: %s\n"
        "Description: iPad 上的 Xcode（内置编译：clang/ld64/ldid + Theos）\n"
        "Maintainer: %s\n"
        "Author: XCPad\n"
        "Section: Development\n"
        "Depends: firmware (>= 15.0), clang, ld64, ldid, make\n"
        "Installed-Size: %d\n"
    ) % (package, version, arch, maint, installed_kb)

    postinst = (
        "#!/bin/sh\n"
        "set -e\n"
        "if command -v uicache >/dev/null 2>&1; then uicache -a >/dev/null 2>&1 || true; fi\n"
        "if command -v sbreload >/dev/null 2>&1; then sbreload >/dev/null 2>&1 || true; fi\n"
        "echo '✓ XCPad 装好了：这次是无沙盒形态，App 里能自己编译'\n"
        "exit 0\n"
    ).encode()

    control_tar = tar_gz_bytes(None, extra_files={
        "./control": (control.encode(), 0o644),
        "./postinst": (postinst, 0o755),
    })
    data_tar = tar_gz_bytes(stage)

    deb = ar_bytes([
        (b"debian-binary", b"2.0\n"),
        (b"control.tar.gz", control_tar),
        (b"data.tar.gz", data_tar),
    ])
    with open(out, "wb") as fh:
        fh.write(deb)
    print("deb %s  %d B  (%s %s %s)" % (out, len(deb), package, version, arch))


if __name__ == "__main__":
    main()
