# XCPad —— iPad 上的「Xcode」

[![Build XCPad](https://github.com/Dmawa/XCPad/actions/workflows/build-ipa.yml/badge.svg)](https://github.com/Dmawa/XCPad/actions/workflows/build-ipa.yml)

> 仓库：<https://github.com/Dmawa/XCPad> ｜ 现成 IPA：**Actions → Build XCPad → Artifacts → `XCPad-ipa`**（每次推送自动编，见 A3.2）
> 参考项目：[ain666nb/Open-ios-compiler](https://github.com/ain666nb/Open-ios-compiler)（Theos Lab）
> 本仓库两套实现，**按你的机器选一条**：

| 你的机器 | 走哪条 | 从哪看 |
|---|---|---|
| **已越狱**（rootless，有 `/var/jb`） | 原生工具链 + 守护进程编译 + 网页/App 编辑器 | 本文件 → [`docs/越狱实测-技术要点.md`](docs/越狱实测-技术要点.md) |
| **未越狱 / 不想越狱** | 复刻 TheosLab：内嵌 ARM64 Linux + Theos | [`jailed/README.md`](jailed/README.md) |
| 装不上想按报错查 | 按字母查 | [`docs/排错.md`](docs/排错.md) |

---

# 路线 A：已越狱（你的情况）

一句话：**把 clang、ld64、ldid、Make、Perl 装进 `/var/jb`，编译发生在 CLI 进程里，IDE 只是个前端。**
不联网、不背虚拟机、产物直接上桌面。

## A0. 先认清一件事（这条错了后面全白干）

**沙盒 App 里编译不了。** 实测三组结论：

1. 想让 App 能 `spawn` 子进程 → 必须加 `no-sandbox` / `no-container` → **App 装了起不来**（launchd 直接拒）。
2. 不加 → 沙盒内 `exec` 被拦、`jbclient init=-1`，调不动 jailbreakd。
3. 唯一同时「能编译」又「能跑」的形态是**特权 CLI 进程**（`/var/jb/Applications` 里带特权 entitlement 的那种，Filza 同款）。

所以本项目的架构是：

```
Safari / XCPad.app            ← 只做编辑、看日志、点按钮
        │  HTTP + SSE :8231
        ▼
xcpd（python3 守护进程，root CLI 起）  ← 真正的编译/签名/安装在这里
        │  posix_spawn
        ▼
clang 14 ─ ld64 ─ ldid ─ python3(zip)
```

## A1. 环境核对

NewTerm 3（Sileo 装 `newterm`）里：

```sh
id                      # mobile / uid 501
ls -d /var/jb           # 必须存在
ls /var/jb/basebin/jbctl        # 有 → roothide 型越狱
ls /usr/share/SDKs/iPhoneOS.sdk # 有 → 系统自带 SDK，别下 234MB 了
clang --version         # 没有就先跑安装
```

## A2. 安装

把整个 `xcpad/` 传进 iPad（隔空投送 / 文件 App / `scp`），然后：

```sh
cd /var/mobile/Documents/xcpad
sh install.sh
```

| 步 | 脚本 | 干什么 |
|---|---|---|
| 1 | `install/01-toolchain.sh` | `apt install theos-dependencies clang lld ld64 odcctools ldid make perl dpkg git curl unzip zip xz tar file plutil coreutils uikittools zstd python3`，并**补 `ld` 软链** |
| 2 | `install/02-sdk.sh` | SDK 优先级：`/usr/share/SDKs/iPhoneOS.sdk` → 已装 → 才去下 234MB；`--download-sdk` 强制下载多版本 |
| 3 | `install/03-theos.sh` | clone Theos（shallow）+ 软链 SDK + 写 `profile.d` |
| 4 | `install/04-runtime.sh` | 模板、`xcp`、`xcp-serve`、`xcpd.py`、`ipa.py`、Web IDE、`DemoApp` |
| 5 | `ide/build-ide.sh` | 用设备自己的 clang 编 IDE（可选，见 A3 形态） |

体检（会**真的编译并链接一个 ObjC 程序**）：

```sh
xcp doctor
sh tools/xc-smoke.sh     # 工具链层：C 编译+执行、ObjC App 编译+签名、可选装桌面
sh tools/xc-apptest.sh   # 应用层：xcp doctor → xcp new/build → IPA 结构签名 → /api/build+SSE → 负向用例
```

## A3. 三种形态，按你想要的程度挑

| 形态 | 怎么装 | 能编译吗 | 适用 |
|---|---|---|---|
| **A. 守护进程 + Safari**（推荐） | `xcp-serve start` → Safari 开 `http://127.0.0.1:8231` | ✅ 能 | 想要完整体验，不折腾签名 |
| **B. 桌面 App（TrollStore）** | `sh ide/build-ide.sh --trollstore` | ❌ 只编辑 | 想在桌面点开、Files 里管工程 |
| **C. 桌面 App（特权安装）** | `sh ide/build-ide.sh` | ⚠️ 起得来才有 | 敢试特权签名的（有回退提示） |

Web IDE 是 Xcode Dark 风格（本机跑通截图，构建日志走 SSE 实时推）：文件树 / 问题两段式导航、标签条 + 面包屑、独立行号槽、底部调试区、状态栏里直接切「路线 / SDK」。

![Xcode 风格：导航 + 编辑器 + 状态栏](.preview/10-xcode-editor.png)
![行号槽与滚动同步](.preview/11-xcode-gutter.png)
![构建与日志](.preview/03-build.png)

## A3.2 桌面 App 的 IPA 已经由 CI 编好了（不用你有 Mac）

这台 Windows 上编不了 Mach-O，所以 `.github/workflows/build-ipa.yml` 把 `ide/main.m` 丢给 GitHub 的 macOS runner 编：

| 步骤 | 做了什么 |
|---|---|
| 编译 | `clang -target arm64-apple-ios16.0 -isysroot <iPhoneOS.sdk> -fobjc-arc -fblocks -O2` |
| 硬断言 | `LC_BUILD_VERSION.platform == 2`（iOS）、链到 `UIKit.framework`、引用 `UIApplicationMain` —— 少一条直接红 |
| 签名 | `codesign -f -s - --entitlements ide/entitlements-jb.plist`（ad-hoc） |
| 打包 | `Payload/XCPad.app` → `XCPad.ipa`，`unzip -l` 断言里面有 `Payload/XCPad.app/XCPad` |
| 自带 | `templates/`（新建项目用）和 `tools/`（`ipa.py` 打包用）一起塞进 `.app`，所以 **只装 IPA 也能新建 + 构建**，不用先跑 `install.sh` |

拿包：**Actions → 最新一次 `Build XCPad` → Artifacts → `XCPad-ipa`**。
装法见 A5；这个包是按 **C 形态（Filza 同款特权）** 签的，目标位置就是 `/var/jb/Applications`。
TrollStore 装它大概率起不来（实机报告 §4.4 已经踩过），那种情况直接走 Safari 那套，功能一样全。

```sh
# 包里的 .app 直接落到特权目录（解压后）
cp -R Payload/XCPad.app /var/jb/Applications/
uicache -p /var/jb/Applications/XCPad.app
```

## A3.3 装上去先看三眼（认包 / 认权限 / 认工具链）

左边栏以前是「一片黑什么都不说」，现在每个状态都写字，照着看就行：

| 左栏显示 | 意思 | 下一步 |
|---|---|---|
| `还没有项目` / `点右上「新建」建一个` | 目录能读，只是空的 | 点「新建」，或下拉刷新 |
| `⚠ 这个目录读不出来` + 原因 | 拿不到 `/var/mobile/XCPad`，签名没给到越狱权限 | 按 A5 装到 `/var/jb/Applications`，或改用 Safari 那套 |
| 有项目名 | 正常 | 点进去开文件 |

右上角一串按钮：`新建 保存 ▶构建 安装 命令 日志 错误 路线`。

**新建**是照 Xcode 那套两页向导（照视频 `BV1SvRxBdEEA` 还原）：第一页 `Choose a template` —— `Application` 分组放 App，`Framework & Library` 分组放 插件 dylib / Tweak deb，方块卡片、选中描蓝边、没选模板「下一步」是灰的 → 第二页 `Choose options` —— Product Name（占位 `ProductName`）、Team（只读 个人团队）、Organization Identifier（默认 `com.fujiang`）、**Bundle Identifier（只读，实时 = Organization + 名字；dylib / deb 不靠包名分发，注入哪个 App 在 `Filter.plist` 里改）**、Language（写死 Objective-C）、Minimum Deployment，底下路径实时显示 `~/XCPad/名字` → 「创建」。名字不合规时「创建」也是灰的，不会让你点下去才弹错。

**打开 App 就还原上次的界面**：项目目录、当前分段（文件/问题/产物）、打开的文件、光标位置、滚动位置、调试区开合、架构（arm64/arm64e）。存盘时机不止切后台——切后台 / 失活 / 退出 / 打字停顿 1 秒 / 滚动停住 / 开合调试区都会存，杀进程重开照样回到那一页（调试区写一行 `↺ 还原上次打开的…` 自证）。

- **命令**：弹个输入框，跟 SSH 里一样跑一条，输出进调试区（顺手做自检：`clang --version`、`ls /var/mobile/XCPad`）。
- **日志**：调试区现在有标题条（`调试区 · 构建输出`）+「清空 / 收起」，空的时候写一行提示，不再是一块黑。
- 标题栏右侧有一颗状态字：`就绪` → `构建中…` → `✓ 构建成功 · 20:31` / `✗ 构建失败 · 3 错误`（Xcode 的 `Build Succeeded | Today at 8:24 PM` 那一挂）。
- **⚙ 设置**（标签条最右边）＝ Xcode 的 `General / Build Settings`：`通用` 页显示 Product Name / 产物类型 / Bundle Identifier / 最低系统版本 / 路径（全从 Info.plist、Makefile 读出来）；`编译` 页能改 **架构（arm64 / arm64e）**、**路线（原生 / 内嵌 Linux / 自动）**、**SDK**（点一下从 `/var/jb/opt/xcpad/sdks` + 设备内置里挑），改完下一次「构建」生效，命令行的 `xcp` 也认。
- **编辑器补全（Xcode 那个下拉）**：打两个字母以上，光标下面弹一颗列表，UIKit 常用符号 + 当前文件里出现过的词都在里面；点它就补，回车直接选第一条，不想要继续打字它自己让开。
- **编译不了先点「诊断」**：App 工具栏最右那个按钮，一点把版本/根目录/sh/App 视角/守护进程视角打包进剪贴板；终端版是 `sh /var/jb/opt/xcpad/tools/xc-diag.sh`。
- **装哪个 IPA 是两条不同的路**（别装错）：
  - `XCPad-root.ipa`（entitlements 带 `platform-application` + `no-sandbox` + `no-container`）→ **只给形态 A**：解压后 `cp -R Payload/XCPad.app /var/jb/Applications/` + `ldid -S`。**丢给 TrollStore 会起不来**（变成 platform binary，amfid 直接拒，报告 4.4）。
  - `XCPad-sandbox.ipa`（`app-sandbox`）→ 给 TrollStore / AltStore，一定能起，但沙盒里不能 exec，编译靠守护进程。
- **TrollStore 形态也能一键编译**：`sh /var/jb/opt/xcpad/install/05-daemon.sh` 把 `xcpd` 装成 launchd 常驻（开机自启、挂了自动重启），App 里点「构建」就走 `127.0.0.1:8231`。
- **构建三条路，按能用来**（`ide/main.m` 里 `buildThenInstall:` 分派）：
  1. **有 sh** → 跑项目里的 `xc_build.sh`，跟以前一样；
  2. **没 sh 但守护进程开着**（`xcp-serve start`，127.0.0.1:8231）→ App 只发 HTTP，编译在守护进程里做；这条专治 TrollStore 沙盒装法（报告 4.4：沙盒 App 一律 `exec` 被拒）；
  3. **两者都没有但机器上有 clang** → **免 shell 直编**：`clang` / `ldid` / `python3 ipa.py` 直接 `posix_spawn`（`XCRunner runExec:`），不经过任何 shell；App 和插件都能出。
  三条都不通才弹窗，弹窗第一行是 `App 视角：/var/jb 可读=? clang=? ldid=? python3=?`，一眼分清是沙盒拦着还是工具没装。
- 状态栏右下角有版本号（`v0.18-probe2`），**装了新包先认这个**，对不上就是没装上。
- **TrollStore 装的 App 编不了，这是设计如此**：沙盒里看不到越狱根、也起不了进程。
  开一次守护进程就能编，项目留在 App 沙盒里也行（守护进程读得到）：
  `xcp-serve start`，或 `sh /var/jb/opt/xcpad/tools/xcp-serve start`。
- **roothide 用户必看**：`/var/jb` 是虚拟路径，真实根叫 jbroot（随机名，在
  `/var/containers/Bundle/Application/.jbroot-*`）。App 里写死 `/var/jb/usr/bin/clang`
  会一直 `No such file`，v0.15 起自己扫真实根，启动就把探测结果打在调试区第一屏。
  细节见 `docs/越狱实测-技术要点.md` 附录 B。

### A4.5 一条命令装完编译引擎（推荐：沙盒版 App 也能编译）

实测已经把结论定死了（诊断 v0.18-probe2）：沙盒 App 能 `dlopen` 包内 dylib，但 `posix_spawn` 包内二进制直接 `errno=1 (Operation not permitted)`。**所以“把 clang 全塞进 IPA”这条路彻底走不通**，编译必须落在沙盒外。

`XCPad-engine-0.18.1.deb` 就是把“沙盒外”做成一个包（里面连 `tools/` 和 `templates/` 一起装到 `/var/jb/opt/xcpad`，真空机装完就能直接建项目、编译）：

```sh
dpkg -i /var/mobile/Documents/XCPad-engine-0.18.1.deb
```

它做四件事：

1. `Depends: python3, clang, ld64, ldid, curl, unzip` —— Sileo/dpkg 会自己把工具链拉齐，不用手动 apt install；
2. 把稳定入口 `/var/mobile/XCPad/xcpd-boot.sh` 写到**真实根**（不在 jbroot 里），每次启动自己重新解析 jbroot，所以 jbroot 名字变了也不会傻掉；
3. 装 LaunchDaemon（`com.fujiang.xcpd`，`RunAtLoad` + `KeepAlive`），开机自起、崩了自拉；
4. SDK 优先用设备自带的 `<jbroot>/usr/share/SDKs/iPhoneOS.sdk`；真没有才后台下一份（解到 `/var/mobile/XCPad/sdk/iPhoneOS.sdk`，日志 `sdk-fetch.log`）。

装完回到 TrollStore 版 XCPad 点「构建」，它自己会走 `127.0.0.1:8231`。自检：

```sh
launchctl print system/com.fujiang.xcpd | head -20   # 服务在不在
tail -30 /var/mobile/XCPad/xcpd-boot.log              # 入口解析到哪个 jbroot
tail -30 /var/mobile/XCPad/sdk-fetch.log              # SDK 下到了没
```

重新越狱后：plist 落在 jbroot 里会跟着没，再跑一次上面那条 `dpkg -i` 就行（入口脚本和 SDK 在真实根，不用重下）。

### A3.7 别被“SDK ✗ 设备没自带”骗了

App 里「诊断」那行 `SDK ✗ 设备没自带` 是**沙盒视角**：它看的是 rootfs 的 `/usr/share/SDKs`。

真实情况是 SDK 就在 jbroot 里（实测）：

```
<jbroot>/usr/share/SDKs/iPhoneOS.sdk     # 守护进程 / vroot 程序里就是 /usr/share/SDKs/iPhoneOS.sdk
```

所以当 `xcpd` 起来后，`/api/status` 里的 `sdk` 字段才是准的；App 自己那行永远是 ✗。两边对不上时以守护进程为准。

模板 `xc_build.sh` 的 SDK 优先级也因此加了一层兜底：显式 `SDK` > `sdk.choice` > `/usr/share/SDKs`（vroot）> `$JBROOT/usr/share/SDKs`（物理路径）> Theos > `opt/xcpad/sdks`。

另：`xc_build.sh` 现在会把 `clang -g` 产生的 `.dSYM` 从 `.app` 里挖出去（之前它被打进 `Payload/<name>.app/` 里，既胖又脏）。

### A3.6 沙盒为什么拦三层，以及 v0.18 在测什么

同一句「读不到工具链」其实是三层，权限各不相同（实测报告见 `docs/越狱实测-技术要点.md` 附录 C）：

| 层 | 现象 | 根因 | 能不能绕 |
|---|---|---|---|
| L1 路径 | `stat` 返回 ENOENT | roothide 的 `/var/jb` 是虚拟路径，每个进程视图不同 | 能，自己扫 jbroot |
| L2 读 | `open` 返回 EPERM | 沙盒白名单只放自己容器和系统目录 | 能，文件放 bundle 或容器 |
| L3 可执行映射 | `dlopen` 报 `sandbox blocked mmap()` | 沙盒还有一条 `file-map-executable`，没签名/不在 bundle 的文件不放行 | 只能放进 bundle（TrollStore 装包会把 bundle 内文件一起重签） |

L1/L2 好办，XCPad v0.15 起自己扫真实越狱根。真正决定「能不能把 clang 全内置进 IPA」的是另外两问，v0.17/v0.18 各测一问：

- `xcprobe`（v0.17）：沙盒 App 能不能 `posix_spawn` 自己包里的 Mach-O → 决定**能不能跑编译器**。
- `xcload.dylib`（v0.18）：沙盒 App 能不能 `dlopen` 自己包里的 dylib → 决定**编译器那堆依赖库能不能一起内置**（clang 不是单文件，它要 libLLVM/libclang-cpp）。

两条都 ✓ 才谈得上「全内置 IPA」：clang/ld64/ldid + dylib 闭包（`install_name_tool -change` 改成 `@executable_path/`）+ iPhoneOS SDK 全塞进 `.app`，App 不碰 `/var/jb`、不要守护进程。任一条 ✗，编译就只能留在沙盒外（形态 A 的 deb，或形态 C 的 `xcpd`）。

App 里点「诊断」会一次打全：`包内二进制 …` / `包内 dylib …` / `包已重签 …`（`_CodeSignature` 在不在，就是 TrollStore 有没有重签的铁证）。

三条自检命令（哪条挂了一眼就知道挂在哪）：

```sh
clang --version                       # 工具链在不在
ls /var/mobile/XCPad                  # App 能不能看到项目目录
xcp doctor                            # 整套（clang/ld64/ldid/SDK/路线）一次过
```

## A3.5 两条路线 + SDK：界面里自己选（不写死）

网页 IDE 顶栏右边两个下拉，选完记在浏览器里：

| 控件 | 选项 | 说明 |
|---|---|---|
| **路线** | `A 原生` / `B TheosLab` / `自动` | 不可用的那条会标「（不可用）」并提示缺什么；`自动` = A 能用就用 A |
| **SDK** | `SDK 自动` / `iPhoneOS16.4 · 设备自带` / `iPhoneOS16.5 · Theos` … | 手选哪个版本就用哪个（`SDK=` 环境变量传给 `xc_build.sh`） |

命令行等价物（写进 `/var/jb/opt/xcpad/*.choice`，守护进程重启后读到）：

```sh
xcp sdk list                 # 列全部 SDK（设备自带 + 已下载 + Theos）
xcp sdk set 1                # 按序号选
xcp sdk set /usr/share/SDKs/iPhoneOS.sdk
xcp sdk set auto             # 回到自动（设备自带优先）
xcp route a | b | auto       # 选编译路线
sh install/02-sdk.sh --download   # 想多装几个版本就强制下载
```

桌面 App 里也有「路线」按钮（A/B/自动）。**注意**：App 内只能跑 A；选 B 只是记下偏好给守护进程用，App 会提示你走 Safari。

选到不可用的路线会直接变红，构建时给出缺什么（下面是本机实测：B 缺运行时，日志里写明要装什么）：

![路线与 SDK 选择](.preview/04-route-sdk.png)

## A4. 日常用法

```sh
xcp-serve start           # 起守护进程（后台）
xcp-serve status          # 看状态
xcp-serve stop

xcp doctor                # 体检
xcp new MyApp app         # 建 App 工程（→ IPA）
xcp new MyPlugin plugin   # 建 插件工程（→ dylib，注入用）
xcp new MyTweak tweak     # 建 Tweak 工程（→ deb）
xcp build MyApp           # 编译
xcp run MyApp             # 编译 + 安装
xcp install build/MyApp.ipa
xcp list                  # 列工程
xcp sdk                   # 看可用 SDK
```

产物：

- App：`build/MyApp.ipa`（`Payload/MyApp.app` + `PkgInfo` = `APPL????`，`python3 ipa.py` 打包，不依赖 `zip`）
- 插件：`build/MyPlugin.dylib`（`clang -dynamiclib` + `ldid -S` 签好）
- Tweak：`packages/*.deb`（`make package`，rootless 布局）

## A4.5 插件（dylib）：视频里那条「打包插件」的路

参考视频 [BV1SvRxBdEEA](https://www.bilibili.com/video/BV1SvRxBdEEA/)（Xcode 打包插件）：建 dylib target → 写 `+load`/constructor 弹窗 → Build 出 `libTestDYLIB.dylib` → AirDrop 到手机注入。XCPad 现在把这一套搬到 iPad 上，一步不少：

1. **新建 → 「插件（dylib → 注入/打包）」** → 起名，比如 `HelloPlugin`
2. 打开 `main.m`：默认就是 `__attribute__((constructor))` + 2 秒后弹「插件已加载」，跟视频同一个验证点
3. **▶ 构建** → `build/HelloPlugin.dylib`（已签名；`-install_name @executable_path/HelloPlugin.dylib`）
4. **产物页**（左栏「文件 / 问题 / 产物」切到第三个）→ 点那一行就出分享面板 → **AirDrop 到手机** 或 存到「文件」
5. 让它真生效，三选一：
   - **越狱机**：App 里点「安装」→ `HelloPlugin.dylib` + `Filter.plist` 落到 `/var/jb/Library/MobileSubstrate/DynamicLibraries/`，重启目标 App
   - **TrollFools**：把 dylib 直接喂给它，选目标 App
   - **deb**：`XCP_PACKAGE_DEB=1 sh xc_build.sh` → `build/HelloPlugin.deb`，`dpkg -i`

`Filter.plist` 里的 `Bundles` 改成要注入的 App 的 bundle id（默认 `com.apple.mobilesafari` 只是举例）。

命令行等价：

```sh
xcp new HelloPlugin plugin
cd /var/mobile/XCPad/HelloPlugin && sh xc_build.sh   # → build/HelloPlugin.dylib
```

装不上的排查顺序和 App 一样：`ldid -e build/HelloPlugin.dylib`（签名/权限）、`file build/HelloPlugin.dylib`（必须是 Mach-O arm64 而不是 mac 的）、`Filter.plist` 的 bundle id 对不对。

## A5. 装到桌面的三条路（实测有效顺序）

1. **TrollStore**：`uiopen --url "apple-magnifier://install?url=file:///path/App.ipa"`
   注意 `trollstorehelper` 那条路实测失败（err 166），别浪费时间。
2. **特权目录**：`cp -R App.app /var/jb/Applications/` → `uicache -p` → 回桌面。
3. **deb**：`dpkg -i xxx.deb` → `sbreload`。

## A6. IPA / 签名两个坑（踩过）

- 设备上**没有 `zip`** 命令就出不来 IPA → 用 `tools/ipa.py`（`zipfile`，补 `Payload/` 前缀、`external_attr` 存权限位）。
- `platform-application` 单条**无效**，真正放行的是 `no-sandbox` / `no-container`；
  但 App 带 `no-sandbox` 又起不来 → 这就是为什么编译必须放在 CLI 守护进程里。

## A7. 能做到 / 做不到

**能**：C / C++ / ObjC / ObjC++ 应用与插件、Logos Tweak、纯代码 UI、私有 API、`arm64` 与 `arm64e`（注入系统进程用 `-target arm64e-apple-ios16.0`）、离线全流程。

**不能**：`storyboard`/`xib`/`xcassets`（没有 `ibtool`/`actool`）、`xcodebuild` 跑 `.xcodeproj`、上架 App Store。
**Swift**：要 `apt install swift-5.7.1`（644MB）且把 `libswiftCore.dylib` 等复制进 `Frameworks/`，模板默认 ObjC。

---

# 路线 B：未越狱（TheosLab 复刻）

内嵌 ARM64 Linux（IshEmbed 0.3.3）= iSH arm64 分支 + Alpine 3.19 aarch64 fakefs，
里面跑 `clang17 + ld64.lld + Theos + ldid linux`，交叉产出 Mach-O，再签名装 IPA。

完整复刻步骤、`bootstrap.sh` 里 clang shim 注入的四个参数、SDK tbd 的 `arm64e.x1-ios` 怎么抹、
`artifacts.sh` 怎么按 `control`/`.app`/`.dylib` 自动判产物 —— 全在 **[`jailed/README.md`](jailed/README.md)**。

代价先说清楚：慢（翻译层）、占地（rootfs 几百 MB）、arm64e 要额外链接器。

---

## 目录

```
xcpad/
├── install.sh                越狱路线一键装
├── install/01..04           工具链 / SDK / Theos / 运行时
├── ide/                     单文件 ObjC IDE + 两套 entitlements + build-ide.sh
├── .github/workflows/       macOS runner 编 IDE → 断言 → IPA（拿包就来这儿）
├── tools/
│   ├── xcp                  命令行（build/run/install/doctor…）
│   ├── xcp-serve            xcpd 启停
│   ├── xcpd.py              HTTP+SSE 守护进程（编译/签名/安装）
│   ├── ipa.py               纯 python 打包 IPA
│   └── web/index.html       单页 IDE（Xcode Dark 风格）
├── templates/{app,tweak}    工程模板（含 xc_build.sh）
├── jailed/README.md         非越狱 TheosLab 复刻
└── docs/{越狱实测-技术要点,排错}.md
```

设备上的位置：

```
/var/jb/opt/theos               Theos
/var/jb/opt/xcpad/sdks          SDK（软链到设备自带那个也行）
/var/jb/opt/xcpad/templates     模板
/var/jb/opt/xcpad/tools         xcpd.py / ipa.py / web
/var/jb/usr/bin/xcp             命令行
/var/jb/usr/bin/xcp-serve       守护进程启停
/var/mobile/XCPad/              你的工程
```

## 许可

- Theos GPL-3.0（[theos/theos](https://github.com/theos/theos)）
- SDK 来自 [xybp888/iOS-SDKs](https://github.com/xybp888/iOS-SDKs) / [theos/sdks](https://github.com/theos/sdks)
- ldid：Procursus 维护版（GPL-3.0）
- 本项目的 IDE / 脚本：随便用，编译链全部来自 Procursus 源，无魔改二进制
