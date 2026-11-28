#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 Alpine aarch64 的包离线解进 iSH 的 fakefs。

iSH 嵌入式 guest 里没有可用网络（也装不了 apk 的签名链），所以包在 host 侧下好、
解进 rootfs，guest 里直接就有对应命令。

用法：
    python3 alpine_pkgs.py <fakefs 根目录> musl-dev tcc make

只解析 main/community 两个仓库的 APKINDEX，依赖里只跟普通包名
（so: / pc: / cmd: 这类虚拟依赖跳过——它们由 base 系统已经满足）。
"""

import io
import os
import sys
import tarfile
import urllib.request

MIRROR = "https://dl-cdn.alpinelinux.org/alpine/v3.19"
REPOS = ("main", "community")
ARCH = "aarch64"


def fetch(url):
    req = urllib.request.Request(url, headers={"User-Agent": "xcpad-ishsmoke/1.0"})
    with urllib.request.urlopen(req, timeout=90) as resp:
        return resp.read()


def load_index(repo):
    raw = fetch("%s/%s/%s/APKINDEX.tar.gz" % (MIRROR, repo, ARCH))
    tf = tarfile.open(fileobj=io.BytesIO(raw), mode="r:gz")
    text = tf.extractfile("APKINDEX").read().decode("utf-8", "replace")
    out = {}
    for block in text.split("\n\n"):
        rec = {}
        for line in block.splitlines():
            if len(line) > 2 and line[1] == ":":
                rec[line[0]] = line[2:]
        name = rec.get("P")
        if name:
            rec["_repo"] = repo
            out[name] = rec
    return out


def dep_names(rec):
    for token in (rec.get("D") or "").split():
        if token.startswith(("so:", "pc:", "cmd:", "/")):
            continue
        for sep in (">=", "<=", "=", ">", "<", "~"):
            if sep in token:
                token = token.split(sep, 1)[0]
                break
        if token:
            yield token


def resolve(wanted, indexes):
    picked, seen, queue = [], set(), list(wanted)
    missing = []
    while queue:
        name = queue.pop(0)
        if name in seen:
            continue
        seen.add(name)
        rec = None
        for idx in indexes:
            if name in idx:
                rec = idx[name]
                break
        if rec is None or "F" not in rec:
            missing.append(name)
            continue
        picked.append(rec)
        queue.extend(dep_names(rec))
    return picked, missing


def install(rec, root):
    url = "%s/%s/%s/%s" % (MIRROR, rec["_repo"], ARCH, rec["F"])
    blob = fetch(url)
    tf = tarfile.open(fileobj=io.BytesIO(blob), mode="r:gz")
    count = 0
    for member in tf.getmembers():
        name = member.name
        # .PKGINFO / .SIGN.* / .pre-install 这些是 apk 的元数据，不进 rootfs
        if name.rstrip("/").split("/")[-1].startswith("."):
            continue
        if name.startswith("/"):
            member.name = name.lstrip("/")
        try:
            tf.extract(member, root)
            count += 1
        except Exception as exc:  # 软链/硬链个别会失败，不影响大局
            sys.stderr.write("  跳过 %s: %s\n" % (member.name, exc))
    print("  装好 %s %s（%d 个文件，%.1f KB）"
          % (rec["P"], rec["V"], count, len(blob) / 1024.0))


def main():
    if len(sys.argv) < 2:
        sys.stderr.write(__doc__)
        return 2

    # 调试用：只打印索引里匹配的名字（CI 里一眼看清某类包到底叫什么）
    if sys.argv[1] == "--grep":
        needle = sys.argv[2].lower()
        indexes = [load_index(repo) for repo in REPOS]
        names = sorted({n for idx in indexes for n in idx if needle in n.lower()})
        print("匹配 %r 的包（%d）：%s" % (needle, len(names), " ".join(names[:80])))
        return 0

    root = sys.argv[1]
    wanted = sys.argv[2:] or ["musl-dev", "gcc"]
    indexes = [load_index(repo) for repo in REPOS]
    print("索引：%d 个包 / %d 个仓库" % (sum(len(i) for i in indexes), len(indexes)))
    picked, missing = resolve(wanted, indexes)
    if missing:
        print("索引里找不到（可能会缺功能）：%s" % " ".join(missing))
    for rec in picked:
        install(rec, root)
    print("完成：%s" % " ".join("%s-%s" % (r["P"], r["V"]) for r in picked))
    print("提示：想确认某类包叫什么，跑 python3 alpine_pkgs.py --grep clang")
    return 0


if __name__ == "__main__":
    sys.exit(main())
