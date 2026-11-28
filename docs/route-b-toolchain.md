# 路线 B 工具链：在 iSH(Alpine 3.19 / aarch64 / musl) 里产出 arm64-apple-ios 的 Mach-O

> 结论先行。每条结论后面标 **[查证]**（我打开过原始来源，或在本仓库里跑过/读过实测证据）或 **[推断]**（从查证到的事实推出来，还没实测）。
> 体积数字都来自 Alpine 官方包索引页或 GitHub Release 资产列表，不是估的。

---

## 0. 一页结论

| # | 结论 | 依据 |
|---|---|---|
| 1 | guest 里要的「编译器 + 链接器」全部由 **Alpine 官方 musl 包**提供：`clang17` + `clang17-libs` + `clang17-headers` + `lld` + `lld-libs` + `llvm17-libs` + `libstdc++`。链接器就是 `/usr/bin/ld64.lld`（lld 的 Mach-O 前端）。 | [查证] Alpine 包内容索引 |
| 2 | **不需要** cctools、不需要 Apple 的 ld64、不需要 zld。`ld64.lld` 就是 Apple ld64 的 drop-in 替代。 | [查证] lld 官方文档 |
| 3 | `clang -target arm64-apple-ios16.0 -isysroot <SDK> -fuse-ld=lld --ld-path=/usr/bin/ld64.lld` 是**官方推荐写法**，不是野路子。 | [查证] lld 文档原文 |
| 4 | Alpine 不带 Darwin 的 compiler-rt（`libclang_rt.ios.a`），但 **clang 会静默跳过缺失的运行时库**，照样能链。 | [查证] clang 源码 |
| 5 | Procursus 体系里唯一「直接扔进 Alpine 就能跑」的产物是 **`ldid_linux_aarch64`**（静态 musl，2.9 MB 单文件）。Theos 官方 Linux 工具链（L1ghtmann）是 **glibc** 的，不能直接塞。 | [查证] ldid CI 配置 / Theos 安装脚本 |
| 6 | SDK 用 **theos/sdks 的 `iPhoneOS16.5.sdk.tar.xz`（16.6 MB）**：Theos 官方就是「头文件 + `.tbd` 存根」这一种形态，没有二进制 dylib。 | [查证] 发布资产 + 生成脚本 |
| 7 | **最大的坑不是工具链，是 fakefs。** 光把文件解进 `fs/data/` guest 看不见 —— 必须在 `meta.db` 里同时写 `paths`/`stats` 行。现在的 `ish-smoke.yml` 正好踩了这个（还少写了一层 `data/`）。 | [查证] iSH 源码 + 本仓库 smoke 日志 |

---

## 1. Q1：Alpine 里装哪些包，才能「编译 + 链接出 Mach-O」

### 1.1 清单（Alpine v3.19 / main / aarch64）

| 要什么 | 从哪拿（apk 包名） | 装好后 guest 里的路径 | 下载体积 | 安装后 |
|---|---|---|---|---|
| C/C++/ObjC 编译器驱动 | `clang17` 17.0.5-r0 | `/usr/bin/clang`、`/usr/lib/llvm17/bin/clang` | 414.8 KiB | 1.3 MiB |
| clang 前端共享库（clang 本体在它里面） | `clang17-libs` | `/usr/lib/libclang-cpp.so.17` | 29.2 MiB | 73.7 MiB |
| clang 内建头（`stddef.h` 之类） | `clang17-headers` | `/usr/lib/llvm17/lib/clang/17/include/` | 884.8 KiB | 12.3 MiB |
| **Mach-O 链接器** | `lld` + `lld-libs` | `/usr/bin/ld64.lld`（软链到 `lld`） | 36.1 KiB + 2.1 MiB | 424 KiB + 6.0 MiB |
| lld 依赖的 LLVM 运行库 | `llvm17-libs` | `/usr/lib/libLLVM-17.so` | 46.9 MiB | 135.9 MiB |
| C++ 运行时（lld/clang 都是 C++ 程序） | `libstdc++`（会带 `libgcc`） | `/usr/lib/libstdc++.so.6` | 未取到 | — |
| （可选）Mach-O 检查工具 | `llvm17` | `/usr/bin/llvm-lipo`、`/usr/bin/llvm-otool`、`/usr/bin/llvm-strip` | 45.4 MiB | **136.1 MiB（太重，别装）** |
| （可选，推荐替代上面） | `file`（BSD file 5.45 + libmagic） | `/usr/bin/file` | 很小 | 很小 |
| （可选）binutils 系 | `binutils` | `ar` / `objdump` / `strip` | 3.2 MiB | 13.1 MiB |

**必需集合 ≈ 79 MiB 的 `.apk`，解出来 ≈ 229 MiB**（0.4 + 29.2 + 0.9 + 0.04 + 2.1 + 46.9 ≈ 79.5 MiB）。

来源（每行都能自己点开核）：
- `lld` 提供 `/usr/bin/ld64.lld`：<https://pkgs.alpinelinux.org/contents?file=ld64.lld&branch=v3.19&repo=main&arch=aarch64>
- `clang17` 提供 `/usr/bin/clang`：<https://pkgs.alpinelinux.org/contents?file=clang&branch=v3.19&repo=main&arch=aarch64>
- `clang17-libs` 提供 `libclang-cpp.so.17`：<https://pkgs.alpinelinux.org/contents?file=libclang-cpp*&branch=v3.19&repo=main&arch=aarch64>
- `llvm17-libs` 提供 `libLLVM-17.so`：<https://pkgs.alpinelinux.org/contents?file=libLLVM*&branch=v3.19&repo=main&arch=aarch64>
- `llvm17` 提供 `llvm-lipo` / `llvm-otool`：<https://pkgs.alpinelinux.org/contents?file=llvm-lipo&branch=v3.19&repo=main&arch=aarch64>
- 版本/体积/依赖：<https://pkgs.alpinelinux.org/package/v3.19/main/aarch64/lld>（把文件名换成 `clang17`、`clang17-libs`、`llvm17-libs` 同理）
- **Alpine 没有任何 darwin 版 `clang_rt`**（`*clang_rt*` 全是 `.../lib/linux/`）：<https://pkgs.alpinelinux.org/contents?file=*clang_rt*&branch=v3.19&arch=aarch64>
- **Alpine 没有 `ldid` 包**：<https://pkgs.alpinelinux.org/contents?file=ldid&branch=v3.19&arch=aarch64>

### 1.2 三个子问题的直接回答

**(a) clang 能不能直接 `-target arm64-apple-ios16.0 -fuse-ld=lld` 出 iOS 可执行？**

能。命令形态来自 lld 官方文档原文：*"LLD can be used by adding these linker options `-fuse-ld=lld --ld-path=/path/to/ld64.lld`"* —— [查证] <https://lld.llvm.org/MachO/index.html>。
只需要 AArch64 后端 + Mach-O 目标文件格式，这两样 Alpine 的 clang 都有（后端是编译期选择，与宿主 OS 无关）。

链一个 iOS 可执行时 clang 会自己做这几件事（用 `clang -### ...` 自己就能看到）：
- 加 `-lSystem` → 由 SDK 的 `usr/lib/libSystem.tbd` 满足（该文件在，370 KB）[查证]；
- 加 `-platform_version` 之类 → SDK 里 `SDKSettings.plist` 在（2.8 KB），版本有地方读 [查证：文件在；拼装逻辑是 [推断]]；
- 加 compiler-rt 的 `builtins`：Alpine 没有 darwin 版，但 clang 写得很明白 —— **文件不存在就不加，不报错**：
  `// For now, allow missing resource libraries to support developers who may`
  `// not have compiler-rt checked out or integrated into their build`
  `if ((Opts & RLO_AlwaysLink) || getVFS().exists(P))`
  [查证] <https://github.com/llvm/llvm-project/blob/main/clang/lib/Driver/ToolChains/Darwin.cpp>（约 L1570-1576）

**(b) Linux 上的 lld 能不能链 Mach-O？**

能。`ld64.lld` 是 lld 里的独立 Mach-O 端口，官方定位是 *"a drop-in replacement for Apple's Mach-O linker, ld64"* —— [查证] <https://lld.llvm.org/MachO/index.html>。
已知差异（提前知道，不是 bug）：thunk/ICF/`-order_file` 支持有限、ObjC 重复符号比 ld64 严格、默认开 `ZERO_AR_DATE` —— [查证] <https://lld.llvm.org/MachO/ld64-vs-lld.html>。

**(c) 需要 cctools / ld64 / zld 哪一个？**

都不要。
- cctools / ld64：Apple 那套 `ld`/`ar`/`otool`/`strip`。链接功能已被 `ld64.lld` 覆盖；工具功能由 `llvm-*`（llvm-ar/llvm-otool/llvm-strip）或 `binutils` 覆盖。
- **tpoechtrager/cctools-port 没有可用的预编译 Release**：GitHub 上只有 3 个 2015/2016 的 tag，**资产列表是空的** —— [查证] <https://github.com/tpoechtrager/cctools-port/releases>。要用只能自己编，而且编出来是 glibc 目标。
- `zld` 是 macOS 侧的 ld64 提速 fork，没有面向 Linux/musl 的发行版 —— [推断] <https://github.com/alexey-lysiuk/zld>。

### 1.3 现实里的先例（别人已经这么干了）

仓库里钉的参考实现 **Theos Lab（ain666nb）** 就在同样这套 guest 里跑 Theos：
- 它的 guest 包清单正好是 `clang17 / clang17-libs / lld / lld-libs / llvm17 / llvm17-libs / llvm17-linker-tools`，外加 Procursus `ldid v2.1.5-procursus7` —— [查证] [ALPINE-PACKAGES.tsv](../.artifacts/ref/ain666nb__ALPINE-PACKAGES.tsv)、[THIRD_PARTY.md](../.artifacts/ref/ain666nb__THIRD_PARTY.md)
- 它给 Theos 写的 clang 包装器最后一行就是
  `exec "$driver" -Qunused-arguments -fuse-ld=lld --ld-path="$linker" "$@"`，其中 `linker=/usr/bin/ld64.lld` —— [查证] [bootstrap.sh](../.artifacts/ref/ain666nb__Resources_bootstrap.sh) 第 99、113 行
- 它的启动自检要求 guest 里 `command -v make clang ld64.lld perl zip dpkg-deb ldid` 全在 —— 同上第 18-23 行

**这条路径不是我们猜的，是有人已经发过产品的路径。**

---

## 2. Q2：Procursus / Theos 体系的现成产物，aarch64-musl 能吃哪个

| 组件 | 仓库 / tag | 资产文件名 | 依赖 glibc 还是 musl | 能否直接塞进 Alpine |
|---|---|---|---|---|
| **ldid** | `ProcursusTeam/ldid`，tag `v2.1.5-procursus8`（最新；Theos Lab 用 `-procursus7`） | `ldid_linux_aarch64`（2.9 MB，**裸二进制，不是 deb**） | **静态 musl** | ✅ 能，`chmod +x` 就能跑 |
| Theos 官方 Linux 工具链 | `L1ghtmann/llvm-project`，如 `main-update_3-eabca92` | `iOSToolchain-aarch64.tar.xz`（112.2 MB） | **glibc**（动态链接） | ❌ 不能直接跑 |
| cctools-port | `tpoechtrager/cctools-port` | **无 Release 资产** | — | ❌ 自己编 |
| zld | `alexey-lysiuk/zld` | 源码 / macOS | — | ❌ |

### 2.1 ldid：唯一现成可用的

- 资产：<https://github.com/ProcursusTeam/ldid/releases/tag/v2.1.5-procursus8> → `ldid_linux_aarch64`
  直链：`https://github.com/ProcursusTeam/ldid/releases/download/v2.1.5-procursus8/ldid_linux_aarch64`
- **为什么确定是静态 musl**：CI 矩阵就是 `aarch64-linux-musl / x86_64-linux-musl / x86_64-w64-mingw32`，编译参数 `-static`、`LDFLAGS=-static -static-libstdc++`，资产名由 CI 按 `ldid_<OS>_<ARCH>` 拼 —— [查证] <https://github.com/ProcursusTeam/ldid/blob/master/.github/workflows/build.yml>
- 落点：`/usr/bin/ldid`，权限 0755。不需要 `.deb`，也不需要 glibc loader。

### 2.2 Theos 官方 Linux 工具链 = glibc，不能用

Theos 在 Linux 上（非 Swift 版）就是下载这个包：
`curl -sL https://github.com/L1ghtmann/llvm-project/releases/latest/download/iOSToolchain-$ARCH.tar.xz | tar -xJvf - -C $THEOS/toolchain/`
—— [查证] <https://github.com/theos/theos/blob/master/bin/install-theos>（第 461 行）

**它是 glibc 的，证据在它自己的构建脚本里**：`runs-on: ubuntu-24.04`，用 `aarch64-linux-gnu-gcc/g++` 交叉编译，`-DLLVM_DEFAULT_TARGET_TRIPLE=aarch64-linux-gnu`，还从 `ports.ubuntu.com` 装 `libssl-dev:arm64` —— [查证] <https://github.com/L1ghtmann/llvm-project/blob/main/cc-toolchain.sh>、<https://github.com/L1ghtmann/llvm-project/blob/main/.github/workflows/build.yml>
→ 进 Alpine 就得配 glibc loader（gcompat / 自带 loader），不值得。**这条不要走。**

顺带：这个 tarball 解出来是 `linux/iphone/bin/{clang,clang++,ld,otool,ldid,plistutil,...}`（脚本里 `CMAKE_INSTALL_PREFIX=$WDIR/linux/iphone/`、`cctools-port --prefix=$WDIR/linux/iphone/`、最后 `tar -c ... linux/iphone/`），所以 Theos 解到 `$THEOS/toolchain/` 之后正好是 `$THEOS/toolchain/linux/iphone/bin/clang` —— [查证] 同上。
**注意它里面没有 `lld`**：链接用的是 cctools-port 的 `ld`（ld64 956.6）。我们要的不是它。

### 2.3 结论

Procursus/Theos 体系在 aarch64-musl 上只贡献两样东西：**`ldid`**（拿它）+ **`.tbd` 形态的 SDK**（§3）。
编译器和链接器走 **Alpine 自己的 musl 包**（§1）。Theos Lab 也是这么选的，等于已经有人替你验证过。

---

## 3. Q3：iOS SDK 用哪种形态最省事最省体积

| 形态 | 体积 | 里面是什么 | 适不适合我们 |
|---|---|---|---|
| 完整 `iPhoneOS.sdk`（从 Xcode / IPSW 抠） | 几百 MB ~ 1 GB+；要先有 Xcode | 现代 Xcode 的 SDK 本身就是 **头文件 + `.tbd` 存根**（库是文本存根，不是 dylib） | 太重，CI 里拿 Xcode 麻烦 |
| **theos/sdks 的 `iPhoneOS16.5.sdk.tar.xz`** | **16.6 MB**（压缩） | 基础 SDK + 用 tbd 2.2 重生成的**带私有符号**的 `.tbd`（v3 格式，archs 补齐 armv7/armv7s/arm64/arm64e） | ✅ **推荐** |
| 自己裁的 C-only 最小集 | 几 MB [推断] | `SDKSettings.plist` + `usr/include/**` + `usr/lib/libSystem.tbd` | 想压 IPA 再考虑，要先实测 |

**Theos 官方怎么做（可核）**
- 安装器 `bin/install-sdk`：从 `https://api.github.com/repos/theos/sdks/releases/latest` 取 `download_url` 列表，然后 `curl -L "$url" | tar -xJv -C "$THEOS/sdks"` —— [查证] <https://github.com/theos/theos/blob/master/bin/install-sdk>
- 发布资产（每版本一个 `.sdk.tar.xz`，`iPhoneOS16.5.sdk.tar.xz` = 16.6 MB）：<https://github.com/theos/sdks/releases/tag/master-146e41f>
- 这些 SDK 是「打补丁版」：README 说 *"patched iOS SDKs containing private symbols"*，由 `tools/create_patched_sdk.sh` + inoahdev 的 `tbd 2.2` 生成 —— [查证] <https://github.com/theos/sdks>、<https://github.com/theos/sdks/blob/master/tools/create_patched_sdk.sh>
  脚本核心三步：`cp -a $BASE_SDK/ $OUT/`，然后 `tbd ... --replace-archs armv7 armv7s arm64 arm64e --ignore-clients --ignore-undefineds --allow-private-objc-symbols --ignore-missing-exports -v v3 -r all -o --preserve-subdirs --replace-path-extension $OUT`。

**实测「它确实是纯存根」**（我直接查了仓库里这些文件的大小）：
- `iPhoneOS16.5.sdk/System/Library/Frameworks/Foundation.framework/Foundation.tbd` = **6,448,568 字节**（真 dylib 不会是 6 MB 的文本）
- `iPhoneOS16.5.sdk/usr/lib/libSystem.tbd` = **370,266 字节**
- `iPhoneOS16.5.sdk/SDKSettings.plist` = 2,804 字节
- `iPhoneOS16.5.sdk/usr/lib/crt1.o` = **不存在**（404）

**建议落点**：`/opt/sdk/iPhoneOS16.5.sdk`（guest 内），`-isysroot` 指过去；`-target arm64-apple-ios16.0` 配 16.5 的 SDK 完全正常（SDK 版本 ≥ 部署目标即可）。

> 第一次链接如果报缺 `crt1.o` / `-lclang_rt` 之类：[推断] 大概率不会（clang 静默跳过缺失运行时，见 §1.2a）；真报了就用 `clang -### ...` 看它到底在找哪个绝对路径，缺什么补什么 —— **不要瞎猜**。

---

## 4. fakefs 落盘规则（比工具链更容易翻车，必须先看）

### 4.1 布局是实测的

`fs.tar.gz` 解出来是这样的（我用 tarfile 逐条看的）：

```
fs/meta.db            ← 元数据（SQLite），事实来源
fs/meta.db-wal
fs/data/              ← guest 的 "/" 就是这里
fs/data/bin, /usr, /etc, /lib, /proc, /sbin, /var ...
```

iSH 源码里也是硬编码的：`fakefs_mount()` 断言挂载源最后一段必须是 `data`，然后把最后一段换成 `meta.db` 当数据库路径 —— [查证] `fs/fake.c`（本项目钉的 iSH fork：<https://github.com/Lolendor/ish-arm64/tree/2f075626049d989dc9ac350a35c09f0b18930ffc>，看 `assert(strcmp(basename, "data") == 0)`）。

### 4.2 为什么「直接把文件扔进 data/」会在 guest 里消失

- `fakefs_stat()` 查不到 `meta.db` 的行就 `return _ENOENT`；只有 **bind mount 路径**才会自动补行 —— [查证] `fs/fake.c`
- `fakefs_rebuild()` 只把**已有行**重新映射到宿主 inode（tar 解包后 inode 会变），**不会**把 disk 上多出来的文件导入数据库 —— [查证] `fs/fake-rebuild.c`
- 本项目自己踩过：`ish-smoke.yml` 那步 `alpine_pkgs.py /tmp/rootfs/fs musl-dev tcc make`（少了 `/data`），于是 smoke 日志里是
  `--- tcc --- /bin/sh: tcc: not found`、`--- cc --- /bin/sh: cc: not found` —— [查证] [.artifacts/smoke-46168765571/ish-smoke-log/smoke.log](../.artifacts/smoke-46168765571/ish-smoke-log/smoke.log) 第 73、135 行

> 兄弟文档 `routeb/README.md` 第 78-80 行独立写了同一件事（「meta.db 才是事实来源，data/ 只是内容」），可以互相印证。

### 4.3 两条可行路线

**路线 A（推荐，不改 App 代码）：host 侧解包 + 同时写 meta.db**

解包目标改成 `<fakefs>/data/...`，并在 `<fakefs>/meta.db` 里给每个新路径写行。表结构是**实测**的：

```
CREATE TABLE meta  (id integer unique default 0, db_inode integer);
CREATE TABLE stats (inode integer primary key, stat blob);   -- stat = 16 字节
CREATE TABLE paths (path blob primary key, inode integer references stats(inode));
```

`stat` blob 是 16 字节 = 4 个 **little-endian uint32**：`mode, uid, gid, rdev`。实测样例（基座 rootfs 有 1060 条 paths / 1060 条 stats）：

| 路径 | `stat` 十六进制 | 解读 |
|---|---|---|
| `/usr` | `ed410000 f5010000 14000000 00000000` | 0x41ed = 0o40755 目录 0755，uid=501，gid=20，rdev=0 |
| `/proc` | `6d410000 f5010000 14000000 00000000` | 0x416d = 0o40555 目录 0555 |

`path` 是 **blob**（UTF-8 字节，不带 NUL），根是空字节串 `b''`。

骨架（塞进 `alpine_pkgs.py` 的 `install()` 里）：

```python
import sqlite3, struct, os

def put(con, guest_path, st_ino, mode, uid=501, gid=20):
    con.execute("insert or replace into stats(inode, stat) values (?, ?)",
                (st_ino, struct.pack("<IIII", mode, uid, gid, 0)))
    con.execute("insert or replace into paths(path, inode) values (?, ?)",
                (guest_path.encode(), st_ino))

def import_member(con, member, fakefs):
    rel = member.name.lstrip("/")
    if not rel or rel.split("/")[-1].startswith("."):
        return
    dest = os.path.join(fakefs, "data", rel)      # ← 关键：data/
    # ... 落盘（目录 / 普通文件 / 软链 / 硬链）...
    mode = member.mode
    if member.isdir():   mode |= 0o040000
    elif member.issym(): mode |= 0o120000
    else:                mode |= 0o100000
    put(con, "/" + rel, os.lstat(dest).st_ino, mode)
```

注意三点：
1. **软链要按软链存**：基座里 `/bin/sh` 是「12 字节的普通文件 + meta.db 里记 `S_IFLNK`」，别把 tar 里的软链落到 host 就完事 —— mode 必须带 `0o120000`。
2. **父目录也要有行**：apk 一般带目录条目；万一没有，自己补 `paths('/usr/lib', ...)`。
3. 写完 `commit`；`meta.db-wal` 要么一起删，要么让 sqlite 自己 checkpoint（不然新行可能被旧 wal 盖掉）。

**路线 B（不改解包逻辑，但要接一个内部符号）：`fakefs_bind_mount` + guest 内 `apk add`**

同一个 fork 的 `fs/fake.h` 里有：
`int fakefs_bind_mount(const char *linux_path, const char *host_path, bool read_only);`
注释写着 *"Creates a symlink in data/ and auto-creates meta.db entries on access. Can be called from Swift/ObjC after the kernel has booted."* —— 我是在**仓库当前 HEAD** 上看到的（[查证] 同名仓库 `fs/fake.h`）。**用之前先在你钉的提交上 grep 一遍确认它存在**；`ishembed.h` 的公开 ABI 里**没有**它，要自己 `extern`。
挂上之后 guest 就能直接读宿主目录，于是 `apk add --allow-untrusted /mnt/pkgs/*.apk`（包由 §5 的脚本下好），行由内核自己写，绝对正确。`--allow-untrusted` / `--no-network` 的确切行为没实测过 [推断]。

> 一句话：**A 路线只改脚本，B 路线要多碰内核符号。先做 A。**

---

## 5. Q4：最小可行清单

### 5.1 host 侧要下什么（macOS CI）

| # | 东西 | URL / 怎么拿 | 体积 |
|---|---|---|---|
| 1 | Alpine 包（含依赖由脚本解析） | 索引 `https://dl-cdn.alpinelinux.org/alpine/v3.19/{main,community}/aarch64/APKINDEX.tar.gz`；包 URL 模板 `https://dl-cdn.alpinelinux.org/alpine/v3.19/<repo>/aarch64/<P>-<V>.apk` | ≈ 79 MiB |
| 2 | ldid | `https://github.com/ProcursusTeam/ldid/releases/download/v2.1.5-procursus8/ldid_linux_aarch64` | 2.9 MB |
| 3 | iOS SDK | `https://github.com/theos/sdks/releases/download/master-146e41f/iPhoneOS16.5.sdk.tar.xz` | 16.6 MB |

要装的包名（直接喂给现有 `alpine_pkgs.py`）：
```
clang17 clang17-libs clang17-headers lld lld-libs llvm17-libs libstdc++ libgcc file
```
（`libgcc`/`libstdc++` 是 lld 的依赖，脚本能自己解析，显式写更稳；`file` 用来在 guest 里判 Mach-O，比装 136 MiB 的 `llvm17` 划算。）

### 5.2 落到 fakefs 哪里

前提：`<fakefs>` = `ishembed.h` 里 `rootfs_path` 指的那个目录（里面有 `meta.db` + `data/`）。

| 东西 | guest 路径 | host 落点 | 额外动作 |
|---|---|---|---|
| clang 全家 | `/usr/bin/clang`、`/usr/lib/llvm17/**`、`/usr/lib/libclang-cpp.so.17` | `<fakefs>/data/usr/...` | 写 meta.db 行 |
| ld64.lld | `/usr/bin/ld64.lld`（软链到 `lld`） | `<fakefs>/data/usr/bin/ld64.lld` | mode 带 `0o120000` |
| libLLVM | `/usr/lib/libLLVM-17.so` | `<fakefs>/data/usr/lib/libLLVM-17.so` | 写 meta.db |
| ldid | `/usr/bin/ldid` | `<fakefs>/data/usr/bin/ldid` | `chmod 0755` + 写 meta.db |
| SDK | `/opt/sdk/iPhoneOS16.5.sdk/**` | `<fakefs>/data/opt/sdk/iPhoneOS16.5.sdk/**` | `tar -xJ` 后逐条写 meta.db |
| （可选）工作目录 | `/tmp` | `<fakefs>/data/tmp` | 基座里有 `/tmp` 就不管 |

### 5.3 guest 里的验证序列（按顺序，一关一关过）

```sh
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
SDK=/opt/sdk/iPhoneOS16.5.sdk

# 门 0：工具在不在（这步过不了，后面全白费）
clang --version
/usr/bin/ld64.lld --version
ldid -h 2>&1 | head -3
file --version | head -1

# 门 1：只编译不链接（最便宜的一关，能出 Mach-O object 就说明后端没问题）
mkdir -p /tmp/h && cat > /tmp/h/hello.c <<'EOF'
#include <stdio.h>
int main(void) { puts("HELLO-FROM-GUEST"); return 0; }
EOF
clang -target arm64-apple-ios16.0 -isysroot "$SDK" -O2 -c /tmp/h/hello.c -o /tmp/h/hello.o
file /tmp/h/hello.o        # 期望：Mach-O 64-bit arm64 object ...

# 门 2：链接成 iOS 可执行
clang -target arm64-apple-ios16.0 -isysroot "$SDK" \
      -fuse-ld=lld --ld-path=/usr/bin/ld64.lld \
      -O2 /tmp/h/hello.c -o /tmp/h/hello
file /tmp/h/hello          # 期望：Mach-O 64-bit arm64 executable ...
# 失败先看它到底在找什么：
#   clang -target arm64-apple-ios16.0 -isysroot "$SDK" -fuse-ld=lld \
#         --ld-path=/usr/bin/ld64.lld -### /tmp/h/hello.c -o /tmp/h/hello

# 门 3：ldid 签名
ldid -S/tmp/h/ent.plist /tmp/h/hello     # 有 entitlements 文件时
# 或：ldid -S /tmp/h/hello                # 纯 ad-hoc
ldid -e /tmp/h/hello | head -20          # 回读；能打出来说明写进去了

# 门 4：guest 侧弱复核（强复核放 host）
file /tmp/h/hello
```

host（macOS）侧强复核（把产物从 fakefs 的 `data/tmp/h/` 拷出来）：
```sh
otool -l hello | grep -A4 LC_BUILD_VERSION   # platform IOS / minos 16.0
lipo -info hello                             # Non-fat file ... is architecture: arm64
codesign -dv --verbose=2 hello 2>&1 | head    # 能看到签名信息就对了
```

**期望的分层结果**：门 0/1 只要包装对就必过；门 2 才是真正检验 lld + `.tbd` + `SDKSettings` 的地方；门 3 检验 ldid 能不能跑。

---

## 6. 体积账与边界

| 项 | 量 | 备注 |
|---|---|---|
| 工具链 apk 总和 | ≈ 79 MiB | §1.1 |
| 工具链装完 | ≈ 229 MiB | 不含 SDK |
| SDK（压缩） | 16.6 MB | 解开量级 ~80-100 MB [推断，未实测] |
| ldid | 2.9 MB | 单文件 |
| **guest 里合计** | **≈ 320 MB 量级** | 现在 XCPad IPA 才 201 KB（v0.25），差 3 个数量级 → **工具链不要进 IPA，运行时按需下载** |

边界（都标 [推断]，实现时会撞上）：
1. **没有 darwin compiler-rt** → 用到 128 位除法/软浮点内建函数时会 `undefined symbol`，只能补 `libclang_rt.ios.a` 或换算法。
2. **lld MachO 已知差异**（thunk 溢出、ObjC 重复符号报错、ICF/order_file 不支持）见 <https://lld.llvm.org/MachO/ld64-vs-lld.html>，复杂工程可能撞。
3. **ad-hoc 签名 ≠ 能跑**：ldid 只是把 CodeDirectory/entitlements 写进 Mach-O，不做 Apple 公证；非越狱进程里 `dlopen` 自己编的 dylib，仍要求跟宿主 App 同签。所以路线 B 的产物要么回 macOS 重签进 IPA，要么就是给越狱/TrollStore 场景用。
4. **一个进程只能 boot 一次 iSH**（项目已实测，见 `routeb/README.md`），provision 必须做成幂等的一次性操作。

---

## 7. 查证 vs 推断一览

| 结论 | 等级 | 来源 |
|---|---|---|
| Alpine v3.19 的 `lld` 提供 `/usr/bin/ld64.lld` | 查证 | pkgs.alpinelinux.org contents |
| Alpine 没有 darwin 版 `libclang_rt.*` | 查证 | pkgs.alpinelinux.org contents |
| `-fuse-ld=lld --ld-path=...ld64.lld` 是官方用法 | 查证 | lld.llvm.org/MachO |
| ld64.lld 是 ld64 的 drop-in，且有已知差异 | 查证 | lld.llvm.org/MachO + ld64-vs-lld |
| 缺 compiler-rt 时 clang 不报错、直接不加 | 查证 | clang `Darwin.cpp` 源码 |
| `ldid_linux_aarch64` 是静态 musl 单文件 | 查证 | ldid 的 `build.yml` |
| Theos Linux 工具链是 glibc，且不含 lld | 查证 | `cc-toolchain.sh` / `install-theos` |
| cctools-port 无可用 Release 资产 | 查证 | GitHub releases 列表 |
| theos/sdks 的 16.5 包 16.6 MB、纯 `.tbd` | 查证 | 资产列表 + 仓库文件大小 |
| fakefs 只认 meta.db，裸文件看不见 | 查证 | iSH `fs/fake.c` / `fake-rebuild.c` + 本项目 smoke 日志 |
| meta.db 表结构与 16 字节 stat blob | 查证（本机实测 1060 条） | `fs.tar.gz` 里的 meta.db |
| `fakefs_bind_mount` 存在 | 查证（HEAD） | `fs/fake.h` |
| 这套工具链能真链出 iOS 可执行 | **推断** | 命令行层面全部就位；未在设备/模拟器跑完整链路 |
| 裁成 C-only 最小 SDK 可行 | **推断** | 需要实测 |
| `apk` 在本 fakefs 里安装无副作用 | **推断** | 需要实测 |
| zld 没有 Linux 发行版 | **推断** | 只看了仓库定位 |
