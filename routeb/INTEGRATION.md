# 路线 B 接进现有构建（INTEGRATION）

结论先说三条：

1. **这个目录可以先进构建，不影响现状**。`XCIRouteB.m` 在编译期找不到 `ishembed.h` 时会自动降级为空实现（所有接口返回 `XCIStatusNotSupported`），所以在没拉内核的情况下接进去，CI 照样绿。
2. **build-ipa.yml 只加三样东西**：多编一个 `routeb/XCIRouteB.m`、加一个 `-I` 指到头文件、链接 `ios-arm64` 切片的 `libIshKernel.a` 加 `-lsqlite3`。不是 `-framework`——xcframework 里放的是静态库 + Headers，Xcode 之外必须自己指路径。
3. **rootfs 不进 IPA**。基座 `fs.tar.gz` 是 6.28 MiB，带完整工具链后是几百 MB 量级（项目 README 已写过这个量级）。首启按需下载，解到 `<XCRootDir>/routeb/rootfs/fs`。

---

## 1. build-ipa.yml 要改的地方

### 1.1 新增一步：拉内核（沿用 ish-smoke.yml 已经跑通的写法）

```yaml
      - name: 拉 iSH 内核（只留 device 切片）
        env:
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
        run: |
          set -euxo pipefail
          mkdir -p vendor/ish
          gh release download v0.3.3 -R Lolendor/ish-arm64-pkg \
            -p 'libIshKernel.xcframework.zip' -D vendor/ish
          unzip -q vendor/ish/libIshKernel.xcframework.zip -d vendor/ish
          XC=vendor/ish/libIshKernel.xcframework
          test -f "$XC/ios-arm64/libIshKernel.a"
          test -d "$XC/ios-arm64/Headers"
          echo "ISH_XC=$XC" >> "$GITHUB_ENV"
```

要点：

- 仓库版本 `v0.3.3` 与 `tools/ishsmoke/ishembed.h` 那份头文件是同一版（`ISH_EMBED_ABI_VERSION` 都是 1）；`XCIRouteB.m` 里有编译期断言，头文件和库对不上会直接编译报错。
- 只留 `ios-arm64`。同一份 xcframework 里还有 `ios-arm64-simulator`（另一个 `libIshKernel.a`，2,864,208 字节），链错了 `otool` 一眼能看出来（`platform` 不是 2），但最好一开始就别指错。

### 1.2 改「编译（真机 arm64，iOS 16.0 起）」那一步

```diff
           clang -target arm64-apple-ios16.0 \
                 -isysroot "$SDK" \
                 -fobjc-arc -fblocks -O2 -g \
                 -Wall -Wno-unused-parameter -Wno-deprecated-declarations \
+                -I "$ISH_XC/ios-arm64/Headers" \
                 ide/main.m \
+                routeb/XCIRouteB.m \
                 -framework UIKit -framework Foundation -framework QuartzCore \
                 -framework Security \
-                -lz \
+                "$ISH_XC/ios-arm64/libIshKernel.a" \
+                -lsqlite3 \
+                -lz \
                 -o build/XCPad.app/XCPad
```

逐条解释为什么：

| 加的东西 | 为什么 | 依据 |
|---|---|---|
| `-I .../ios-arm64/Headers` | `XCIRouteB.m` 里是 `#import "ishembed.h"`。也可以改成 `-I tools/ishsmoke`（那边 vendor 了一份一模一样的头，7907 字节） | 两个文件逐字节同版 |
| `routeb/XCIRouteB.m` | 唯一要编的新源文件 | — |
| `libIshKernel.a` 放在 `.m` 之后 | 静态库按命令行顺序解析符号，放前面会把符号丢掉 | 链接器常识 |
| `-lsqlite3` | device 切片里命中 153 处 `sqlite3_*`（`bind_blob`/`column_*`/`exec`/`create_function` 等 34 个不同符号）——fakefs 的 inode 树就在 sqlite 里 | 对 `ios-arm64/libIshKernel.a` 做过字节级符号扫描 |
| `-lz` 保留 | 实测 device 切片里 `inflate`/`deflate`/`zlibVersion` 都是 **0 命中**，理论上不必要；但现有命令行本来就有，模拟器 smoke 也是这么链的，留着无害。App 内解 rootfs 的 gzip 反正要它 | 同上 |
| 不加 `-framework` / `-libswiftCore` | 静态库是 84 个 `.o` 拼成的纯 C 切片：`swift_`、`__cxa`、`objc_msgSend`、`CFRelease` 全部 0 命中 | 同上 |

### 1.3 建议加一条断言：内核真的链进去了

```yaml
      - name: 断言内核真进了二进制（防止空壳）
        run: |
          set -euxo pipefail
          BIN=build/XCPad.app/XCPad
          nm "$BIN" | grep -q '_ish_embed_boot$'      || { echo '✗ 缺 ish_embed_boot'; exit 1; }
          nm "$BIN" | grep -q '_ish_embed_run_oneshot$' || { echo '✗ 缺 run_oneshot'; exit 1; }
          nm "$BIN" | grep -q '_uname_hostname_override$' || { echo '✗ 缺 hostname override 全局'; exit 1; }
```

为什么这三条：`XCIRouteB.m` 一旦引用了这些符号，链接器就必须从 `.a` 里把对应 `.o` 拉进来；如果哪天 `-I` 指错导致 `XCIRouteB.m` 走了「无内核」分支，这里会直接红，而不是等到用户点构建才发现路线 B 是空的。

`_uname_hostname_override` 能链上是有先例的：`tools/ishsmoke/ishsmoke.c` 对它赋值、链同一份 `.a`、在 ish-smoke.yml 里跑得通。

---

## 2. 首次启动：fs.tar.gz 解到哪

### 2.1 路径（跟 ide/main.m 里 `XCInitRoots()` 的约定对齐）

`ide/main.m:547-565` 的约定是：`/var/mobile/XCPad` 可写就用它（越狱装），否则退到 App 自己的 `Documents/XCPad`（沙盒装），再不行标记只读。

对应到 route B：

| 装法 | `gRootNote` | `XCRootDir` | rootfs 建议路径 |
|---|---|---|---|
| 越狱 root 装 | `shared` | `/var/mobile/XCPad` | `/var/mobile/XCPad/routeb/rootfs/fs` |
| TrollStore 沙盒装（路线 B 的实际用武之地） | `sandbox` | `<Documents>/XCPad` | `<Documents>/XCPad/routeb/rootfs/fs` |
| 只读兜底 | `readonly` | 写不进去 | 没有可写位置 → 直接报「路线 B 不可用」 |

**boot 传的是那条 `fs` 目录本身**（里面有 `data/` + `meta.db`），不是它的父目录。传错一层，`validateRootfsAtPath:reason:` 会直接告诉你缺 `data/`。

最终形态：

```
<Documents>/XCPad/
└── routeb/
    ├── rootfs/
    │   ├── fs/                 ← boot 用这个路径
    │   │   ├── data/           ← 真实文件树
    │   │   ├── meta.db         ← fakefs 的目录树（SQLite）
    │   │   ├── meta.db-wal
    │   │   └── meta.db-shm
    │   └── fs.tar.gz           ← 下载缓存，解压后可删
    └── kernel.log              ← kernelLogPath 指这里，printk 落盘
```

### 2.2 为什么是 Documents，不是 Caches

- fakefs 是**长期可写的运行时状态**。放 `Library/Caches` 会被系统按空间压力清掉，清了下次就 boot 不起来，用户看到的是「突然坏了」。
- 放 `Documents` 有个副作用：会被 iCloud 备份。基座 15.9 MB 还好，装了完整工具链就是几百 MB 全进备份。**必须排除**：

```objc
NSURL *u = [NSURL fileURLWithPath:rootfsDir isDirectory:YES];
[u setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:NULL];
```

### 2.3 解压必须三个文件一起

tar 里 `fs/meta.db`、`fs/meta.db-wal`、`fs/meta.db-shm` 都在。只挑 `meta.db` 会丢掉 WAL 里最近的目录项，boot 之后 guest 里可能少文件，而且现象是「有些路径不存在」，很误导。

另外 tar 里带了一堆 macOS 打包残留（`._fs`、`fs/._data`、`fs/._meta.db` 之类），解完删掉：

```sh
find "<rootfs>" -name '._*' -delete
```

（`.github/workflows/ish-smoke.yml` 里已经这么干了。）

### 2.4 已实测的 tar 结构 —— 决定解压器要支持到什么程度

我把 `.artifacts/ref/fs.tar.gz` 按 512 字节块直接扫过一遍（不是用现成的 tar 库——库会把 pax 头吃掉，看不出真实结构）：

| 事实 | 值 |
|---|---|
| header 总数 | 3192 |
| 其中普通文件 `0` | 1920 |
| 其中目录 `5` | 208 |
| 其中 pax 扩展头 `x` | **1064** |
| pax 头里出现的键 | `SCHILY.xattr.com.apple.provenance`（1064）、`LIBARCHIVE.xattr.com.apple.provenance`（1064）、`mtime`（115） |
| pax 头里有没有 `path=` / `linkpath=` | **没有**（所以路径以紧跟其后的常规 header 为准，pax 只需跳过） |
| 符号链接 / 硬链接 | 0 / 0 |
| magic | `ustar\0` |
| 用了 `prefix` 字段的条目 | 35 个 |
| name 字段最长 | 恰好 100 字节（撑满）；加上 prefix 后最长路径 106 字节 |
| 结尾 | 两个 512 全零块（1024 字节），标准结束标记 |
| 解压后普通文件总量 | 15,902,278 字节（15.2 MiB） |
| 压缩后 | 6,581,376 字节（6.28 MiB） |

于是 App 内解压器要做到三条：

1. `zlib inflate` 解 gzip（一段完整的 gzip，结尾标记齐全；iOS 自带 libz 一条 `inflateInit2(&s, 15+32)` 就能吃，CI 里本来就有 `-lz`）；
2. 按 typeflag 分派：`x` **跳过**（要把它的 size 算进去跳过数据块，别把它当文件写出来）、`0` 写文件、`5` 建目录；
3. 路径拼 `prefix + "/" + name`（35 个条目必须靠它，不处理就会解出一堆被硬截断的长名字）。

不需要实现的：软链/硬链、`g` 全局头、`path=` 覆盖。整个解压器大概 150 行。

**这一段代码不在本次交付里**（本次只有 ObjC 封装 + 这两份文档），所以首次启动的解压还是空的 —— 见 `README.md` 的「未验证」。

---

## 3. main.m 最小接入（三处，**没改**，只是片段）

### 3.1 加 import 和启动时 boot

```diff
  // ide/main.m 顶部 import 区
+ #import "XCIRouteB.h"

  // ide/main.m:5550 application:didFinishLaunchingWithOptions: 末尾
      self.root = [[XCRootController alloc] initWithNibName:nil bundle:nil];
      self.window.rootViewController = self.root;
      [self.window makeKeyAndVisible];
+     XCInitRoots();   // 幂等；不依赖 makeKeyAndVisible 去触发 viewDidLoad
+     // 路线 B：宿主没有 sh（沙盒装法）才 boot 内核；越狱机走原生那条，不用背这个内存
+     if (!XCShellPath()) {
+         NSString *rbRoot = [[XCIRootDir stringByAppendingPathComponent:@"routeb"]
+                                stringByAppendingPathComponent:@"rootfs/fs"];
+         XCIRouteB *rb = [XCIRouteB shared];
+         rb.kernelLogPath = [[XCIRootDir stringByAppendingPathComponent:@"routeb"]
+                                stringByAppendingPathComponent:@"kernel.log"];
+         [rb bootInBackgroundWithRootfs:rbRoot completion:^(BOOL ok, NSString *msg) {
+             NSLog(@"[routeB] boot %@ %@", ok ? @"OK" : @"FAIL", msg ?: @"");
+         }];
+     }
      return YES;
```

`XCInitRoots()` 是懒初始化（`XCInitRoots` 开头就是 `if (XCRootDir) return;`），在 `ide/main.m` 里有 2 处调用：`XCRootController` 的 `viewDidLoad`（3122）和 `createProject:`（4519）。**别依赖「`initWithNibName:` 之后就有值」** —— viewDidLoad 不是 init 触发的，所以 diff 里显式补了一次调用。

### 3.2 构建入口：宿主没 sh 时先试路线 B

```diff
  // ide/main.m:4834 buildThenInstall: 里
-     if (!XCShellPath()) { [self buildWithoutShell:installAfter]; return; }
+     if (!XCShellPath()) {
+         if ([self buildViaRouteB:installAfter]) return;   // guest 里有 sh，就用内嵌内核
+         [self buildWithoutShell:installAfter];            // 否则退回原来的守护进程/直编
+         return;
+     }
```

配套的新方法（同样只是片段）：

```objc
- (BOOL)buildViaRouteB:(BOOL)installAfter {
    XCIRouteB *rb = [XCIRouteB shared];
    if (!rb.isBooted) {
        [self logLine:@"[路线B] 内核没起来，跳过" color:XCDim()];
        return NO;
    }
    // 判定标准和 jailed/README.md 第 7 节的契约对齐：fs 合格 + 一个「就绪标记」。
    // 沙盒里没有宿主可执行文件可言，所以标记是 guest 里的 /opt/.theoslab-ready。
    int32_t ec = -1;
    [rb runCommand:@"busybox test -f /opt/.theoslab-ready" timeout:10 exitCode:&ec output:NULL];
    if (ec != 0) {
        [self logLine:@"[路线B] 只是基座 rootfs（没有 /opt/.theoslab-ready），跑不了 clang" color:XCDim()];
        return NO;
    }

    self.building = YES;
    self.pendingInstall = installAfter;
    [self setBuildStatus:@"构建中（内嵌 Linux）…" color:[UIColor systemYellowColor]];
    [self clearConsole];
    [self setConsoleVisible:YES];

    // 注意：项目文件要先同步进 guest，见 INTEGRATION 第 5 节（这段还没实现）
    NSString *cmd = [NSString stringWithFormat:@"cd /root/proj && XCP_ROUTE=b sh ./xc_build.sh"];

    __weak typeof(self) weakSelf = self;
    __block BOOL canceledByWatchdog = NO;
    XCICommandHandle *handle = [rb streamCommand:cmd
        onLine:^(NSString *line) {
            [weakSelf handleOutputLine:line];
        }
        completion:^(NSInteger status, int32_t code) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            if (canceledByWatchdog) {
                [s logLine:@"[路线B] 超时，已取消" color:XCDim()];
            }
            [s finishBuild:(status == XCIStatusOK ? code : -1)];
        }];
    if (!handle) {
        self.building = NO;
        return NO;
    }
    // streamCommand 没有内建超时，宿主自己看门狗（构建卡死是常态，必须自己兜）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(900 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!handle.finished) {
            canceledByWatchdog = YES;
            [handle cancel];
        }
    });
    return YES;
}
```

### 3.3 退出时收尾

```diff
  // ide/main.m:5548 XCAppDelegate 里新加一个方法
+ - (void)applicationWillTerminate:(UIApplication *)application {
+     [[XCIRouteB shared] shutdownWithGraceMilliseconds:1500 force:YES];
+ }
```

**千万不要放在 `applicationDidEnterBackground:` 里**。`ishembed.h` 写得很清楚：shutdown 之后 instance 作废，同进程不能再 boot。放进后台 = 用户切一次 App 回来，路线 B 就永久死了，且只能靠重启 App 救；而 iOS 上「重启 App」对用户来说就是删了重开。

---

## 4. IPA 体积影响

全部是实测字节数（本机量的）：

| 组件 | 大小 | 进不进 IPA |
|---|---|---|
| 现在的 XCPad IPA（v0.25） | 201,411 字节（0.2 MB） | — |
| `libIshKernel.xcframework.zip` | 2,121,180（2.02 MiB） | 不进（只是下载物） |
| ↳ device 切片 `libIshKernel.a` | 2,870,656（2.74 MiB） | **链接进主二进制** |
| ↳ 模拟器切片 `libIshKernel.a` | 2,864,208 | 不进 |
| `fs.tar.gz`（基座：busybox + musl + apk + ishsv，没有 clang） | 6,581,376（6.28 MiB） | 默认不进 |
| ↳ 解开后 | 15,902,278（15.2 MiB） | 运行时落到沙盒 |
| 带完整 Theos/clang 工具链的 rootfs | 几百 MB 量级 | **绝对不能进 IPA** |

推论：

- 只链内核、rootfs 按需下载：IPA 从 0.2 MB 涨到 **2~3 MB 量级**（静态库链接后实际拉进来的 `.o` 会少于 2.74 MiB；这个数**没实测**）。
- rootfs 也打进 bundle（TheosLab 那种做法，把 `fs/` 当 folder 资源）：再 +6.3 MB 量级，好处是离线可用、首启不用等下载。
- 完整工具链走按需下载是唯一现实解。

按需下载的做法：

```objc
// 1) Release 里放 fs.tar.gz（和 libIshKernel 分开两个资产）
//    https://github.com/<你的仓库>/releases/download/<tag>/fs.tar.gz
// 2) 首启 NSURLSession 下载到 routeb/fs.tar.gz
// 3) 校验 sha256（CI 里算好写进包内的一个 plist / 常量）
// 4) zlib 解压到 routeb/rootfs/fs，删 ._*，删 tar.gz
// 5) validateRootfsAtPath: 通过后再 boot
```

顺带一句许可：iSH 与 TheosLab 那套都是 GPL-3.0（`jailed/README.md` 第 1 行就写了）。把内核静态链进 XCPad 就意味着整个包的分发要按 GPL-3.0 处理，这跟当前「IDE/脚本随便用」的许可声明是冲突的，分发前得自己定。

---

## 5. 宿主 ↔ guest 文件同步（路线 B 真正的关键路径）

这一节不是可选项，是路线 B 能不能干活的分界线。

**为什么必须做**：未越狱 App 里 guest 只能看到 `rootfs_path` 那个 fakefs。`ishembed.h` 的 boot 选项只有 `rootfs_path / workdir / supervisor_guest_path / kernel_log_fd` 四个字段，**没有任何挂载点 / 宿主目录映射**。所以 App 沙盒里的项目目录，guest 天然看不到。

**为什么连"直接往 data/ 里 cp"也不行**：fakefs 的文件树是真的存在 `meta.db`（`paths`/`stats` 表）里的，`data/` 只放内容。宿主侧塞进 `data/` 的文件没有对应的行，guest 里就是不存在的。这一点有反向证据：`jailed/README.md` 第 3 节里那个导出脚本，排除路径的做法是「删掉被排除路径对应的 paths/stats 行再 VACUUM」—— 删的是 meta.db 的行。所以文件只能让 guest 自己写。

**怎么做（有先例，不是我想的）**：同一条 C ABI 的另一个实现（TheosLab，`jailed/README.md` 引用的那个）就是靠 busybox 搬文件 —— 它把宿主侧打好的 tar 流从 stdin 灌进 guest：

```
/bin/busybox tar -xf - -C <guest 目录>     ← 项目进 guest
/bin/busybox tar -cf - -C <guest 目录> .   ← 产物取出 guest
```

而基座 rootfs 里的 busybox 确实带 `tar`/`base64`/`unzip`/`wget` 这几个 applet（在那份 919,232 字节的 `/bin/busybox` 里查到 applet 名字符串）。`make` 和 `cc` 没有 —— 工具链得另外 provision（`jailed/README.md` 第 3 节有完整步骤）。顺带一个容易误判的点：`/sbin/apk` **在**（134,720 字节），但 guest 里没网、也没有 apk 的签名链，所以指望 `apk add clang17` 是走不通的；包要在宿主侧下好再解进 rootfs（`ish-smoke.yml` 用 `tools/ishsmoke/alpine_pkgs.py` 干的这件事）。

对应到本封装：

```objc
XCICommandHandle *h = [[XCIRouteB shared] streamCommand:@"busybox tar -xf - -C /root/proj"
                                                onLine:^(NSString *line) { /* 日志 */ }
                                            completion:^(NSInteger st, int32_t code) { /* 收尾 */ }];
[h sendInput:tarBytes];   // 分块写，注意背压（写阻塞会拖住调用线程）
[h closeInput];           // 必须 EOF，否则 tar 一直等
```

**未实现**：宿主侧打 ustar（iOS 没有 tar 命令，得自己写或引库）、产物 tar 回解、以及同步期间的进度/取消联动。这部分工作量比 ObjC 封装大，README 的「未验证」里列着。

---

## 6. 上机自检顺序（照这个查，别跳步）

1. `validateRootfsAtPath:reason:` 通过（它只说目录结构，不代表能 boot）。
2. boot 成功，`routeb/kernel.log` 里有内核 printk。
3. `runCommand:@"busybox echo hi" timeout:10 exitCode:&ec output:&out` → `XCIStatusOK`、`ec==0`、`out==@"hi\n"`。
4. `runCommand:@"busybox uname -a"` → guest 的 hostname 必须是 `xcpad`。**这条是在验 `uname_hostname_override` 那个坑真的挡住了**，如果这里 SIGTRAP 崩了，就是这个全局没在 boot 前设上。
5. `streamCommand:` 跑一个多行输出（`busybox ls -l /`），确认按行回调、最后一行没换行也吐出来。
6. `cancel` 掉一个 `busybox sleep 30`，completion 应该回 `XCIStatusCanceled`，不是 `XCIStatusKernelError`。
7. 以上全部在 **sandbox 版 IPA** 上验（模拟器不等于真机，路线 B 的意义就在真机沙盒）。
