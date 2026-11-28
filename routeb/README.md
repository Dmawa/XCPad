# routeb —— 路线 B 的进程内 iSH 封装（现状与风险）

## 一页结论

- **这里只有一层壳，没有能用的编译链。** `XCIRouteB` 把 `ishembed.h` 的 C ABI 收成 ObjC：boot/shutdown、同步跑一条命令、流式跑一条命令（逐行回调、可取消）。它不认识 XCPad 的工程结构、不认识 Theos、也不知道 rootfs 里有没有 clang。
- **一行都没编译验证过。** 这台机器是 Windows，没有 iOS SDK、没有 clang，连 `-fsyntax-only` 都跑不了。做过的检查只有结构性的（见文末「已做的检查」）。
- **路线 B 真正的工作量不在这个文件里。** 卡在两件事上：① 宿主 ↔ guest 的文件同步（`ishembed.h` 没有任何挂载点，App 沙盒里的工程 guest 看不见）；② 把 Linux 版 clang/ld64.lld/Theos/ldid 塞进 rootfs。这两件都在 `INTEGRATION.md` 第 5 节和 `jailed/README.md` 里，**都还没做**。
- **本文所有数字都是本机实测的**，没测到的地方我标「未测」，不拿别人的数字冒充自己的。

---

## 文件

| 文件 | 是什么 |
|---|---|
| `XCIRouteB.h` | 对外接口 + 14 个失败码 + boot 状态机 + 线程模型的说明 |
| `XCIRouteB.m` | 实现（约 1000 行，含注释） |
| `INTEGRATION.md` | 接进 build-ipa.yml / rootfs 落盘位置 / main.m 三处改动 / IPA 体积 / 文件同步 |
| `README.md` | 就是这一页 |

用法最小示例（不涉及工程文件同步，只是证明内核活着）：

```objc
#import "XCIRouteB.h"

XCIRouteB *rb = [XCIRouteB shared];
rb.kernelLogPath = [rootDir stringByAppendingPathComponent:@"routeb/kernel.log"];

NSString *err = nil;
if ([rb bootWithRootfs:[rootDir stringByAppendingPathComponent:@"routeb/rootfs/fs"] error:&err]) {
    int32_t ec = -1;
    NSString *out = nil;
    NSInteger st = [rb runCommand:@"busybox uname -a" timeout:15 exitCode:&ec output:&out];
    NSLog(@"%@ %@ (st=%ld ec=%d)", out, err ?: @"", (long)st, ec);
}
```

---

## 三个已踩实的坑，在代码里落在哪

| 坑 | 代码位置 | 怎么防的 |
|---|---|---|
| boot 前不设 `uname_hostname_override` → `do_uname` 里 `strcpy` 溢出 → SIGTRAP | `XCIRouteB.m` 的 `xci_kernelThreadMain`，注释在文件头 | 在 `ish_embed_boot()` **前一行**赋 `"xcpad"`；这个符号不在公开头里，所以文件里单独 `extern` 声明并注明来源。自检第 4 条就是验它 |
| `allocate_tty = 1` 会让 `run_oneshot` 挂死 | `xci_fillSpawnOpts:` | 写死 `0`，不开放给调用方。整个封装里没有任何地方能把它改成 1 |
| 一个进程只能 boot 一次，重复 boot 没救 | `_bootAttempted` + `canBootAgain` | 单向门：**失败也算试过**，第二次直接返回 `XCIStatusAlreadyBooted`。shutdown 之后 `canBootAgain` 仍是 `NO` |

另外两个不是坑但同样致命的约束，也在代码里硬性处理了：

- `merge_stderr_into_stdout = 1` 写死：只要一条管道，stdout/stderr 的相对顺序才不会乱。代价是 `runCommand` 的 `output` 是合并输出，分不出哪句是 stderr。
- shutdown 会等活跃会话：还有 `streamCommand` 在跑时返回 `XCIStatusBusy`，只有 `force:YES` 才替你掐会话。因为 C ABI 没说 session 句柄在 shutdown 之后还能用，反过来做就是 use-after-free。

---

## 实测到的数字（都不是估的）

| 项 | 值 | 怎么来的 |
|---|---|---|
| xcframework zip | 2,121,180 字节（2.02 MiB） | 文件大小 |
| ↳ device 切片 `libIshKernel.a` | 2,870,656 字节（2.74 MiB），84 个 `.o` | 解 zip 后量的 |
| ↳ 模拟器切片 | 2,864,208 字节 | 同上 |
| 静态库的外部依赖 | 只有 `sqlite3_*`（34 个不同符号，153 处命中）；`swift_`/`__cxa`/`objc_msgSend`/`CFRelease`/`inflate`/`deflate` 全部 0 命中 | 对 `.a` 做字节级符号扫描 |
| 基座 `fs.tar.gz` | 6,581,376 字节（6.28 MiB） | 文件大小 |
| ↳ 解开后普通文件 | 15,902,278 字节（15.2 MiB） | 遍历 tar |
| ↳ 条目 | 2128 个真实条目（1920 文件 + 208 目录）+ 1064 个 pax 头 | 按 512 块裸扫 |
| ↳ 基座里有没有编译器 | **没有** `tcc` / `cc` / `clang` / `make` | 遍历 tar 全路径 |
| ↳ 基座里有没有包管理器 | **有** `/sbin/apk`（134,720 字节），而且 **guest 里能联网**：`apk update` 7 秒拉通两仓库（22905 个包），`apk add gcc musl-dev make binutils` 44 秒装完 15 个包共 149 MiB，下一个进程启动仍看得见（fakefs 落进 meta.db）。包直接在 guest 里 apk 装；宿主侧往 `data/` 拷文件 guest 看不见（fakefs_stat 查不到 meta.db 行就返回 ENOENT） | 实测 run 46168765571 / 46169234667 |
| ↳ 基座里的 busybox | 919,232 字节，带 `tar`/`base64`/`unzip`/`gzip`/`sha256sum`/`wget` applet | 在二进制里查 applet 名字符串 |
| ↳ 基座里的 supervisor | `fs/data/sbin/ishsv` **在**（46,192 字节，所以 `supervisor_guest_path` 传 NULL 用默认值就行） | 查路径 |
| ↳ 软链是怎么存的 | `/bin/sh`、`/bin/tar` 这些是 **12 字节的普通文件**，内容就是 `/bin/busybox`；「这是软链」这件事存在 `meta.db` 里 | 逐条目 dump 出来看的 |
| 现在的 XCPad IPA | 201,411 字节（v0.25） | 文件大小 |
| 带完整 Theos/clang 的 rootfs | **未测**，项目 README 写的量级是「几百 MB」 | — |

---

## fakefs 的两个反直觉事实（不知道会走错路）

**1. `meta.db` 才是事实来源，`data/` 只是内容。**

宿主侧直接往 `<rootfs>/data/` 里 `cp` 一个文件，guest 里**看不见** —— 因为文件树来自 `meta.db` 的 `paths`/`stats` 表，光有内容没有行等于没有 inode。反过来也成立：`jailed/README.md` 第 3 节里那个导出脚本要「删掉被排除路径对应的 paths/stats 行再 VACUUM」，删的是 meta.db 的行，不是 data 里的文件。

所以工程文件**只能通过 guest 自己写进去**（往 `busybox tar -xf -` 的 stdin 灌数据），没有「宿主侧放进去就行」这条捷径。这是 `INTEGRATION.md` 第 5 节那个设计的根本原因，不是风格选择。

**2. 12 字节的「文件」是软链。**

`/bin/sh`、`/bin/tar` 这些在 data/ 里是 12 字节、内容为 `/bin/busybox` 的普通文件，mode 0644。「这是软链」这个事实存在 meta.db 里。解压 / 比较 / 去重的时候别把它们当普通文件「修」掉，也别拿「大小只有 12 字节」判断文件坏了。

---

## 慢在哪（以及为什么这里不给倍率）

iSH 是**解释执行** + 软件 MMU 做地址翻译，不是虚拟化也不是 JIT。编译这种 CPU 密集活儿，每一次访存都要过一遍翻译层，慢是结构性的，不是配置问题。

**但我没有真机/模拟器上的编译耗时数据，所以这一页不写「慢 N 倍」。** 要拿到可信数字，办法是现成的（`.github/workflows/ish-smoke.yml` 里已有 `tcc-hello` 模式：guest 里编一个 hello world 并跑起来；注意基座 rootfs 里本来没有 tcc，那个 workflow 是先跑 `alpine_pkgs.py` 把 tcc/musl-dev 注进去的），再加一步：

1. 先量 `tcc-hello` 的单文件编译耗时 = 翻译层的基线；
2. 再在 guest 里跑一次真实的 `make -j1`（参考实现一律 `-j1`，多线程在翻译层上收益很小、还可能把 CI 卡死）；
3. 用「基线 × 编译单元数 + 链接时间」估，别拿别人的截图当结论。

**什么场景别硬试**：Theos tweak 几十个编译单元的规模、每次都冷启一个 kernel 的话，用户会以为 App 卡死。所以界面上必须有逐行日志 + 取消按钮 —— `streamCommand` 的 `onLine`/`-cancel` 就是为这个准备的，`runCommand` 那种「跑完才返回」的形态只适合短命令。

---

## 没验证过的（按风险从高到低）

1. **一行都没编译过。** Windows 上没有 Xcode SDK，连语法检查都做不了。第一次真正的编译会暴露什么问题，我不预测。
2. **`uname_hostname_override` 能不能链上。** `tools/ishsmoke/ishsmoke.c` 就是靠对它赋值来绕过 SIGTRAP 的，链的是同一份库 —— 但那是**模拟器切片**。device 切片是另一个 `.a`（同一份源码编的），没有单独验过这个符号会不会被链接器拉进来。
3. **boot 耗时。** `ish_embed_boot()` 在真实 iOS 沙盒里要多久（fakefs 挂载 + sqlite 打开 15.2 MiB）完全没数据。我给 boot 设了 180 s 兜底超时，那个数字是拍的，用来防止界面永远卡住，不代表正常耗时。
4. **内存占用。** kernel + 15.2 MiB fakefs + sqlite 页缓存，RSS 多少没测。iPad 上应该没事，老 iPhone 可能被 jetsam 掉 —— 没数据。
5. **rootfs 解压器不存在。** 首启按需下载 + zlib/ustar 解压这段代码没写（`INTEGRATION.md` 2.4 给了它必须处理的三种情况：pax 头要跳过、35 个条目要靠 `prefix` 拼路径、没有软硬链）。
6. **宿主 ↔ guest 文件同步不存在。** 这是路线 B 的死结：`ishembed.h` 只有 `rootfs_path`，没有挂载点，guest 看不见 App 沙盒里的工程目录。唯一的办法是往 stdin 灌 tar（busybox 有 tar applet，已核实）。宿主侧打 tar / 解析产物包都没写。
7. **静态库和宿主 App 的符号冲突没验过。** 84 个 `.o` 一起进链接，万一有和 UIKit/libc 撞的符号，会以 duplicate symbol 的形式炸出来。真撞了再看，现在不用预先设计。
8. **后台/前台切换。** 代码注释里写了「回调在主队列，后台时推迟」，但没在真机上验过 App 进后台再回来时 kernel 和 session 是什么状态。
9. **GPL-3.0。** iSH 与 TheosLab 那套都是 GPL-3.0。静态链进 XCPad，分发就要按 GPL-3.0 处理。这不是技术问题，但会决定这条路能不能发布。

---

## 和现有「路线 B 契约」的关系

`jailed/README.md` 第 7 节已经给路线 B 定过契约（守护进程版）：一个参数传项目绝对路径、日志逐行走、产物落回 `<项目>/build|packages`、环境变量 `THEOSLAB_ROOTFS` / `XCP_ROUTE=b`、判定条件「`fs/` 是目录 + adapter 可执行」。

**未越狱的 App 里没有守护进程，所以那份契约的入口形态在这里不成立**（沙盒里不存在「可执行 adapter」这种东西）。本封装提供的是同一契约的进程内实现：

| 契约项 | 守护进程版 | 这里 |
|---|---|---|
| 入口参数 | `theoslab-build <项目绝对路径>` | `streamCommand:` 收一条命令行，项目路径由调用方拼进去 |
| 日志 | stdout 逐行 | `onLine` 逐行回调（主队列） |
| 产物 | 写回 `<项目>/build` | 还没做（见风险 6） |
| `THEOSLAB_ROOTFS` | 宿主环境变量 | rootfs 路径由调用方传入；也可以用同名的宿主环境变量兜底 |
| `XCP_ROUTE=b` | 传给 guest | `INTEGRATION.md` 3.2 的命令行里有 |
| 就绪判定 | `fs/` 是目录 + adapter 可执行 | `validateRootfsAtPath:` 通过 + guest 里 `/opt/.theoslab-ready` 存在 |

也就是说：路线 B 装好了，界面不用改（`routeChoice=@"b"` 那个槽位已经在 `ide/main.m` 里用着了：约 3133 行读、5449 行显示标签）；没装好，「路线 B 不可用 —— 缺运行时」这条提示的语义也一致，不会假装修好了。

---

## 已做的检查（没有编译，所以只能到这个程度）

- 所有 `ish_embed_*` 调用都在 `tools/ishsmoke/ishembed.h` 里存在（17 个符号，逐个比对）。
- 三个结构体的字段名逐个比对：`boot_opts` 用 5 个、`spawn_opts` 用 12 个、`oneshot_result` 用 7 个，全部在头文件里真实存在。
- 枚举常量 `ISH_OK` / `ISH_ERR_TIMEOUT` 等都在头里。
- 花括号 / `#if` 与 `#endif` 配对（21 对）。
- 头文件声明的 8 个公开方法在 `.m` 里都有实现；`[self xxx]` 的 6 个私有调用都有对应方法。
- 14 个失败码常量：`.h` 声明与 `.m` 定义一一对应。

没做、也做不了的：编译、链接、上机。

---

## 下一步（按这个顺序，别跳）

1. 把 `routeb/XCIRouteB.m` 加进 build-ipa.yml（`INTEGRATION.md` 第 1 节），**先不接 main.m** —— 这一步只验证「能编、能链、符号进二进制」。
2. 拉 rootfs 到一台真机沙盒里，手写一段临时 UI 调 `bootWithRootfs:` + `runCommand:@"busybox uname -a"`，确认 hostname 是 `xcpad`（这条过了，三个坑就都过了）。
3. 写 rootfs 解压器（`INTEGRATION.md` 2.4 的三种情况）。
4. 做宿主 ↔ guest 的 tar 双向同步（先单向：项目进 guest）。
5. 最后才是 `buildViaRouteB:` 接进 `buildThenInstall:`，以及 `jailed/README.md` 第 3 节那套工具链 provision。
