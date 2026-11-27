# 非越狱路径 · 照 TheosLab（Open-ios-compiler）那套走

适用：**没有越狱**的 iPhone/iPad。核心思路是给 clang 造一个 Linux 运行时，
把 Theos 的构建过程整个搬进用户态模拟的 Alpine aarch64 里，产物仍是 Mach-O，
最后用 Linux 版 `ldid` 做 ad-hoc 签名。

参考：[ain666nb/Open-ios-compiler](https://github.com/ain666nb/Open-ios-compiler)（TheosLab v2.8，GPL-3.0）

> 这套方案的唯一驱动力：**未越狱设备没有可执行的原生 clang**（无 `no-sandbox`，
> `exec` 被拦）。所以必须自带一个能跑的 Linux 用户态。

---

## 1. 它的三层结构

```
TheosLab.app                     ← SwiftUI 前端 + 内嵌 Guest
└── Guest/
    ├── fs/                      ← Alpine 3.19 aarch64 fakefs
    │   ├── data/                ← 真实文件树
    │   ├── meta.db              ← iSH 的 inode 元数据（SQLite）
    │   └── data/opt/theos/      ← 固定 revision 的 Theos
    ├── Toolchain/ollvm.so       ← Obfuscator-LLVM pass（LLVM 17）
    └── SDKs/iPhoneOS*.sdk.tar.gz
```

运行时：`IshEmbed 0.3.3`（iSH 的 arm64 分支）在 app 进程内提供
「Linux 系统调用 → iOS 系统调用」的翻译层，`fork/exec` 在 Guest 里是合法操作。

---

## 2. 复刻步骤（开发机侧）

```sh
# ① 拿 Guest（最快：从 release IPA 里抠）
curl -L -o tl.ipa \
  https://github.com/ain666nb/Open-ios-compiler/releases/latest/download/TheosLab-2.8-unsigned.ipa
unzip -q tl.ipa 'Payload/TheosLab.app/Guest/*' -d /tmp/tl

# ② 放好（必须 ditto，fakefs 的 data/+meta.db 要成对）
mkdir -p Generated/Guest
ditto /tmp/tl/Payload/TheosLab.app/Guest/fs        Generated/Guest/fs
ditto /tmp/tl/Payload/TheosLab.app/Guest/Toolchain Generated/Guest/Toolchain

# ③ 生成工程并编译
brew install xcodegen
./Scripts/prepare.sh          # 校验 fs/meta.db、.theoslab-ready、zip、ollvm.so 后 xcodegen generate
open TheosLab.xcodeproj       # 或 xcodebuild -scheme TheosLab
```

`project.yml` 的关键一行是把 Guest 当**资源目录**整体塞进 bundle：

```yaml
sources:
  - path: Generated/Guest
    type: folder
```

---

## 3. Guest 怎么自己养（不用别人的 IPA）

在 Alpine ARM64（任何 arm64 Linux / 其 ARM64 iSH）里：

```sh
apk add --no-cache git curl ca-certificates bash make perl \
    clang17 lld llvm17 dpkg fakeroot coreutils findutils xz tar rsync file zip

# Theos 钉死 revision，含 submodule
git init /opt/theos
git -C /opt/theos fetch --depth 1 https://github.com/theos/theos.git 8167f59de02fd32cf45b16bfcb1330dfa5c9974c
git -C /opt/theos checkout --detach FETCH_HEAD
git -C /opt/theos submodule update --init --recursive --depth 1

# llvm-* → Theos 认识的 Darwin 名字
bin=/opt/theos/toolchain/linux/iphone/bin
for n in ar ranlib lipo strip nm libtool-darwin; do
  ln -sf "$(command -v llvm-$n)" "$bin/$n"
done
ln -sf "$(command -v ld64.lld)" "$bin/ld"

# ldid：Linux aarch64 原生版（它只做 Mach-O 文件改写，不需要 iOS）
curl -L -o /usr/local/bin/ldid \
  https://github.com/ProcursusTeam/ldid/releases/download/v2.1.5-procursus7/ldid_linux_aarch64
chmod +x /usr/local/bin/ldid

touch /opt/.theoslab-ready
```

然后导出成可发布的 fakefs：

```sh
python3 Scripts/export-toolchain.py /path/to/rootfs Generated/Guest/fs
```

它做三件事：
1. 拷 `data/`（跳过 `/opt/theos/sdks`、`/root`、`/tmp`、`/var/cache`）
2. 把 Theos `rules.mk` 的 vendor 校验从 `.git` 改成 `LICENSE.md`（打包后 .git 没了）
3. 用 sqlite backup 复制 `meta.db`，再删掉被排除路径对应的 `paths`/`stats` 行并 VACUUM

---

## 4. SDK 处理（这套方案最脏的一步）

```sh
curl -L https://github.com/xybp888/iOS-SDKs/releases/download/iOS26.0-SDKs/iPhoneOS26.0.sdk.zip
shasum -a 256 -c        # b5e6206f02304f5af061acfacc447d38515e90b6dfdf57c4334dc69712adac2c
plutil -extract Version raw SDKSettings.plist   # 必须 = 26.0

# LLD 17 读不懂 arm64e 的新 target 字符串，从 tbd 里抹掉
find $sdk -name '*.tbd' -exec perl -pi -e \
  's/,\h*arm64e\.x1-ios(?=\s*[,\]])//g; s/arm64e\.x1-ios\h*,\h*//g' {} +

tar --no-mac-metadata --no-xattrs -czf iPhoneOS26.0.sdk.tar.gz -C "$stage" iPhoneOS26.0.sdk
```

---

## 5. 运行时构建链路

`Resources/bootstrap.sh` 把 `/opt/theos/toolchain/linux/iphone/bin/clang` 换成 **sh shim**：

| shim 做什么 | 为什么 |
|---|---|
| 强制 `-fuse-ld=lld --ld-path=/usr/bin/ld64.lld` | Alpine 的 clang17 默认没配 Darwin 链接器 |
| 按 `-isysroot` 注入 `sdk.cfg`（`-F SubFrameworks`） | 26/27 SDK 的 sub-framework 不在默认搜索路径 |
| `-ivfsoverlay` 覆盖 `DarwinFoundation1.modulemap` | 删掉 `_c_standard_library_obsolete` module，否则模块冲突 |
| arm64e 时换 `/opt/theoslab-tools/arm64e-ld` + `llvm-lipo -verify_arch` | `ld64.lld` 出不了 arm64e |
| `THEOSLAB_OBFUSCATION=ollvm` 时换 `ollvm-clang` | `-mllvm -fla -bcf_prob=30` |

产物收集 `Resources/artifacts.sh`：

```sh
有 control        → make package → .deb
有 *.app          → Payload/X.app + zip → .ipa
有 *.dylib        → 直接 copy
都没有            → .tar
```

---

## 6. 这套方案的代价（选型用）

| | 非越狱 · TheosLab | 越狱 · 本仓库 jb 路线 |
|---|---|---|
| 编译速度 | 慢（syscall 靠翻译） | 原生，快 |
| 体积 | +几百 MB Guest | 只装工具链 |
| arm64e | 要自带 Linux 链接器 | 改 `-target` 即可 |
| 装 App | 只能给 IPA 自己签 | `uiopen`/`uicache` 直装 |
| storyboard/xcassets | 编不了（无 actool） | 编不了 |
| 需要什么 | 一台 Mac 编译 App | 只要越狱 |

**结论**：越狱机走 `docs/越狱实测-技术要点.md` 那条；只有没越狱的机器才值得背这套 Guest。

---

## 7. 作为「路线 B」接进统一界面（契约）

两条路线都留在界面里让用户自己选。前端（网页 IDE / 桌面 App）不关心底层是谁，
只按这个契约调用，所以 B 将来装好了、或者换成别的 VM 后端，界面不用改：

```
/var/jb/opt/theoslab/
├── fs/                 # Alpine 根（fakefs：data/ + meta.db 或真目录树）
└── theoslab-build      # 可执行适配器：theoslab-build <项目绝对路径>
                        #   内部负责：把项目拷进 fs → 进 fs 跑 make package/xc_build.sh
                        #   → 把产物搬回 <项目>/build|packages → 逐行打印日志 → 退出码即结果
```

约定：

- 入口只要求一个参数：项目目录的**绝对路径**
- 日志走 stdout/stderr（守护进程逐行推给界面）
- 产物落回 `<项目>/build/*.ipa` 或 `<项目>/packages/*.deb`（跟路线 A 一致，安装逻辑复用）
- 环境变量：`THEOSLAB_ROOTFS=<...>/fs`、`XCP_ROUTE=b`

守护进程侧的判定就两条：`fs/` 是目录 + `theoslab-build` 可执行。
都没到就返回「路线 B 不可用 —— 缺运行时」，不会假装修好了。

