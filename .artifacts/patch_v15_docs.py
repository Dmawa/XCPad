# -*- coding: utf-8 -*-
"""v0.15 文档：把 roothide 的路径规则写清楚（这也是"老是读不到 clang"的根因）。"""
import io, os, sys

BASE = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

def rd(p):
    with io.open(p, "r", encoding="utf-8", newline="") as f:
        return f.read()

def wr(p, s):
    with io.open(p, "w", encoding="utf-8", newline="") as f:
        f.write(s)

# ---------------- docs ----------------
DOC = os.path.join(BASE, "docs", "越狱实测-技术要点.md")
s = rd(DOC)
if "附录 B：roothide 的路径怎么读" not in s:
    s = s.rstrip("\n") + "\n" + r'''
## 附录 B：roothide 的路径怎么读（v0.15 起的做法）

一句话：**roothide 上 `/var/jb` 是假的。** 真的越狱根叫 jbroot，每次越狱换一个随机名字，
位置在 `/var/containers/Bundle/Application/.jbroot-xxxx` 这种隐藏目录里。

所以 App 里写死 `/var/jb/usr/bin/clang` 永远 `No such file`——不是没装 clang，
是那个路径在这个进程里根本不存在。同一台机器上 NewTerm 里 `clang --version` 正常，
因为 NewTerm 是 bootstrap 程序，它眼里的 `/` 就是 jbroot。

### 官方读法（roothide Developer 文档）

```c
#include <roothide.h>
if (find_jbroot(true)) {                      // 先定位，成功才可用
    const char *clang = jbroot("/usr/bin/clang");   // jbroot 路径 → 真实路径
    const char *real  = rootfs("/var/mobile/x");    // 真实路径 → jbroot 路径
}
```
- `jbroot()`：jbroot 路径 → rootfs（真实）路径，给系统 API 用；
- `rootfs()`：反过来，给配置/命令行参数用；
- `jbrand()`：本次越狱的随机值，可做 xpc 服务名后缀；
- 命令行还有 `jbroot` / `rootfs` 两个工具，脚本里 `PHYS=$(jbroot /var/jb)` 就能拿到真实根。

### 不链接那个库也能读（Bootstrap 自己就这么干）

扫容器目录，挑出隐藏目录里带 `basebin` 的那个：

```
/var/containers/Bundle/Application/.jbroot-xxxx/basebin   ← 命中就是越狱根
```

Bootstrap 源码里就是 `is_jbroot_name()` + `contentsOfDirectoryAtPath:@"/var/containers/Bundle/Application/"`。
v0.15 的 `XCJB()` 照这个顺序探测：`JBROOT` 环境变量 → `/var/jb` → 扫上面那个目录。

### 两个世界，别串线（最容易踩的坑）

| 世界 | 谁在里面 | `/var/mobile/XCPad` 实际是 |
|---|---|---|
| J（jbroot / vroot） | 越狱侧 clang、make、ldid、dash、python3 | `<jbroot>/var/mobile/XCPad` |
| R（rootfs / 真实） | App（TrollStore 装的）、launchd、系统 API | 真的 `/var/mobile/XCPad` |

- 越狱侧工具**只认 J 的路径**；要它访问真实根，用 `/rootfs/...` 前缀（`/rootfs` 是 jbroot 里的软链）；
- App 要访问 J 里的文件，得拼真实根：`<jbroot>/var/mobile/XCPad`；
- 所以同一个字符串在两个世界里指的是两个不同目录——「NewTerm 里编得好好的，App 里就是找不到」全是这个原因。

### v0.15 具体改了什么

- `ide/main.m`：`XCJB()` 扫真实根；`XCJBP()` 自己读写用真实路径；`XCJBToolPath()` 给工具传 J 路径；
  `XCSpawnTest()` 真起一次进程，区分「路径不对」和「沙盒不让 exec」；
  `XCEnvReport()` 打出：越狱根 / `/var/jb` 可读性 / clang / ldid / python3 / sh / SDK / 起进程结果。
- `tools/xcpd.py`：`find_tool()` 按 J 的目录找工具；不再用硬编码 `/bin/sh`（iOS 16 没这个文件），改 `dash|bash|sh`。
- `install/05-daemon.sh`：`PHYS=$(jbroot /var/jb)`，plist 里 `ProgramArguments[0]` 用物理路径（launchd 在世界 R），
  给 python 的参数保持 J 路径，并写入 `JBROOT` 环境变量。

### 一条命令验证（NewTerm 里）

```sh
jbroot /var/jb                 # 打印真实越狱根
ls -d /rootfs/var/containers/Bundle/Application/.jbroot-*   # 同一件事
clang --version                # 世界 J 里能用
```
'''
    wr(DOC, s)
    print("docs: ok")
else:
    print("docs: already")

# ---------------- README ----------------
RM = os.path.join(BASE, "README.md")
r = rd(RM)
if "v0.15-jbroot" not in r:
    old = "- 状态栏右下角有版本号（`v0.14-diag`），**装了新包先认这个**，对不上就是没装上。"
    new = ("- 状态栏右下角有版本号（`v0.15-jbroot`），**装了新包先认这个**，对不上就是没装上。\n"
           "- **roothide 用户必看**：`/var/jb` 是虚拟路径，真实根叫 jbroot（随机名，在\n"
           "  `/var/containers/Bundle/Application/.jbroot-*`）。App 里写死 `/var/jb/usr/bin/clang`\n"
           "  会一直 `No such file`，v0.15 起自己扫真实根，启动就把探测结果打在调试区第一屏。\n"
           "  细节见 `docs/越狱实测-技术要点.md` 附录 B。")
    if old not in r:
        print("!! README anchor miss"); sys.exit(2)
    r = r.replace(old, new, 1)
    wr(RM, r)
    print("readme: ok")
else:
    print("readme: already")
