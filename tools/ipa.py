#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
ipa.py —— 在设备上打 IPA（不需要 zip 命令）

用法:
    python3 ipa.py <Payload目录 或 X.app目录> <输出.ipa> [bundleid]

为什么要它（实机报告 §5 的两个坑）:
  1. zip 内路径必须带 "Payload/" 前缀，否则 TrollStore/installd 报
     Parse Error 301: Unable to locate app bundle inside the .IPA archive
  2. 必须写 external_attr，否则可执行位在解压后丢失，App 起来就 SIGKILL
"""

import os
import stat
import sys
import zipfile


def die(msg):
    sys.stderr.write(msg.rstrip() + "\n")
    sys.exit(1)


def main():
    if len(sys.argv) < 3:
        die(__doc__)
    src = os.path.abspath(sys.argv[1])
    out = os.path.abspath(sys.argv[2])
    bundle = sys.argv[3] if len(sys.argv) > 3 else None

    if not os.path.isdir(src):
        die("不是目录: " + src)

    # 既接受 Payload 目录（里面有 X.app），也接受 X.app 本身
    if src.endswith(".app"):
        payload_root = os.path.dirname(src)
    else:
        payload_root = src
        apps = [d for d in os.listdir(src) if d.endswith(".app")]
        if not apps:
            die("目录里没有 .app: " + src)

    os.makedirs(os.path.dirname(out) or ".", exist_ok=True)
    if os.path.exists(out):
        os.remove(out)

    count = 0
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
        for dirpath, dirnames, filenames in os.walk(payload_root):
            dirnames.sort()
            for name in sorted(filenames):
                full = os.path.join(dirpath, name)
                rel = "Payload/" + os.path.relpath(full, payload_root).replace(os.sep, "/")
                st = os.stat(full)
                mode = stat.S_IMODE(st.st_mode)

                zi = zipfile.ZipInfo(rel, date_time=(2026, 1, 1, 0, 0, 0))
                zi.external_attr = (mode | stat.S_IFREG) << 16   # ★ 保 unix 权限
                zi.create_system = 3                            # unix
                zi.compress_type = zipfile.ZIP_DEFLATED
                with open(full, "rb") as fh:
                    z.writestr(zi, fh.read())
                count += 1

    # 打补丁：可选改 Info.plist 里的 bundle id（纯文本替换，失败静默）
    if bundle:
        try:
            import plistlib
            with zipfile.ZipFile(out, "r") as z:
                names = z.namelist()
            info_name = next((n for n in names if n.endswith(".app/Info.plist")), None)
            if info_name:
                tmp = out + ".tmp"
                with zipfile.ZipFile(out, "r") as zin, \
                     zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED) as zout:
                    for item in zin.infolist():
                        data = zin.read(item.filename)
                        if item.filename == info_name:
                            try:
                                pl = plistlib.loads(data)
                                pl["CFBundleIdentifier"] = bundle
                                data = plistlib.dumps(pl, fmt=plistlib.FMT_BINARY)
                            except Exception:
                                pass
                        zout.writestr(item, data)
                os.replace(tmp, out)
        except Exception:
            pass

    size = os.path.getsize(out)
    print("OK %s (%d files, %.2f MB)" % (out, count, size / 1024.0 / 1024.0))


if __name__ == "__main__":
    main()
