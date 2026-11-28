# -*- coding: utf-8 -*-
"""v0.15-jbroot: roothide 的 /var/jb 是虚拟路径，真实根要扫出来。"""
import io, sys, os

MAIN = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "ide", "main.m")
MAIN = os.path.abspath(MAIN)

def rd(p):
    with io.open(p, "r", encoding="utf-8", newline="") as f:
        return f.read()

def wr(p, s):
    with io.open(p, "w", encoding="utf-8", newline="") as f:
        f.write(s)

s = rd(MAIN)
orig_len = len(s)
applied = []

def rep(old, new, tag):
    global s
    if old not in s:
        print("!! MISS:", tag)
        sys.exit(2)
    if s.count(old) > 1:
        print("!! AMBIGUOUS(%d):" % s.count(old), tag)
        sys.exit(3)
    s = s.replace(old, new, 1)
    applied.append(tag)

# --- 1. 版本 ---
rep('static NSString *const XCVer      = @"v0.14-diag";                 // 认包用，别删',
    'static NSString *const XCVer      = @"v0.15-jbroot";                // 认包用，别删',
    "version")

# --- 2. 插入越狱根探测 ---
RESOLVER = r'''// ---------------------------------------------------------------------------
// 越狱根探测
//   rootless：/var/jb 是真目录
//   roothide：/var/jb 只是"虚拟路径"，真实根叫 jbroot，名字随机，
//             在 /var/containers/Bundle/Application/.jbroot-xxxx
//             官方做法是 find_jbroot() + jbroot()；App 里没链接那个库，就直接扫目录。
//   顺序：JBROOT 环境变量 → /var/jb → 扫容器目录里带 basebin 的隐藏目录
// ---------------------------------------------------------------------------
static NSString *gJBPhys  = nil;   // 真实路径：自己读写 / exec 都用它
static BOOL      gJBTried = NO;
static NSString *gJBWhy   = nil;   // 探测过程，排错用

static BOOL XCJBValid(NSString *root) {
    if (!root.length) return NO;
    if (XCIsDir([root stringByAppendingPathComponent:@"basebin"])) return YES;
    return XCIsDir([root stringByAppendingPathComponent:@"usr/bin"]);
}

static NSString *XCJB(void) {
    if (gJBTried) return gJBPhys;
    gJBTried = YES;
    NSMutableArray *tried = [NSMutableArray array];

    const char *env = getenv("JBROOT");
    if (env && *env) {
        NSString *e = [NSString stringWithUTF8String:env];
        if (XCJBValid(e)) { gJBPhys = e; gJBWhy = e; return gJBPhys; }
        [tried addObject:[NSString stringWithFormat:@"JBROOT=%@ 无效", e]];
    }
    for (NSString *c in @[@"/var/jb", @"/private/var/jb"]) {
        if (XCJBValid(c)) { gJBPhys = c; gJBWhy = c; return gJBPhys; }
        [tried addObject:[NSString stringWithFormat:@"%@ 没有", c]];
    }
    for (NSString *base in @[@"/var/containers/Bundle/Application",
                             @"/private/var/containers/Bundle/Application"]) {
        NSArray *kids = XCList(base);
        if (!kids.count) { [tried addObject:[NSString stringWithFormat:@"%@ 读不出", base]]; continue; }
        for (NSString *k in kids) {
            if (![k hasPrefix:@"."]) continue;      // jbroot 一定是隐藏目录
            NSString *full = [base stringByAppendingPathComponent:k];
            if (XCIsDir([full stringByAppendingPathComponent:@"basebin"])) {
                gJBPhys = full;
                gJBWhy  = full;
                return gJBPhys;
            }
        }
        [tried addObject:[NSString stringWithFormat:@"%@ 下没有 .jbroot-*", base]];
    }
    gJBWhy = tried.count ? [tried componentsJoinedByString:@"；"] : @"没找到越狱根";
    return nil;
}

// 自己读写：/var/jb/xxx → 真实路径；/rootfs/xxx 就是真实根
static NSString *XCJBP(NSString *p) {
    if (!p.length) return p;
    NSString *root = XCJB();
    if (!root) return p;
    if ([p hasPrefix:@"/rootfs/"]) return [p substringFromIndex:7];
    if ([p hasPrefix:@"/var/jb/"]) return [root stringByAppendingPathComponent:[p substringFromIndex:8]];
    if ([p isEqualToString:@"/var/jb"]) return root;
    return p;
}

// 交给越狱侧工具（clang/make/ldid）的路径：它们在 vroot 里跑，只认 jbroot 路径
static NSString *XCJBToolPath(NSString *real) {
    if (!real.length) return real;
    NSString *root = XCJB();
    if (root && [real hasPrefix:root]) {
        NSString *rest = [real substringFromIndex:root.length];
        return rest.length ? rest : @"/";
    }
    if ([real hasPrefix:@"/rootfs/"]) return real;
    if ([real hasPrefix:@"/"]) return [@"/rootfs" stringByAppendingString:real];
    return real;
}

static NSString *XCJBTool(NSString *name) {
    NSString *root = XCJB();
    if (!root) return nil;
    for (NSString *d in @[@"usr/bin", @"bin", @"usr/local/bin", @"usr/libexec", @"basebin"]) {
        NSString *p = [[root stringByAppendingPathComponent:d] stringByAppendingPathComponent:name];
        if (access(p.fileSystemRepresentation, X_OK) == 0) return p;
    }
    return nil;
}

// 真起一次进程：证明沙盒到底允不允许 exec（比看路径靠谱）
static NSString *XCSpawnTest(NSString *bin, NSArray<NSString *> *args) {
    if (!bin.length) return @"✗ 没东西可试";
    const char *path = bin.fileSystemRepresentation;
    int n = (int)args.count;
    char **argv = (char **)calloc((size_t)n + 2, sizeof(char *));
    if (!argv) return @"✗ 内存不够";
    argv[0] = strdup(path);
    for (int i = 0; i < n; i++) argv[i + 1] = strdup(args[i].UTF8String);
    argv[n + 1] = NULL;
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0);
    pid_t pid = 0;
    int rc = posix_spawn(&pid, path, &fa, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    for (int i = 0; i <= n; i++) free(argv[i]);
    free(argv);
    if (rc != 0) {
        return [NSString stringWithFormat:@"✗ posix_spawn errno=%d（%@）",
                rc, [NSString stringWithUTF8String:strerror(rc)] ?: @"?"];
    }
    int st = 0;
    waitpid(pid, &st, 0);
    if (WIFEXITED(st) && WEXITSTATUS(st) == 0) return @"✓ 能起进程";
    return [NSString stringWithFormat:@"✗ 起了但退出码 %d", WIFEXITED(st) ? WEXITSTATUS(st) : -1];
}

'''
ANCHOR = "// App 包里自带的资源优先（IPA 直接装也能跑），其次才是 install.sh 装到 /var/jb 的那份\n"
rep(ANCHOR, RESOLVER + ANCHOR, "resolver")

# --- 3. 读写走真实路径 ---
rep('''static NSString *XCReadText(NSString *p) {
    NSData *d = [NSData dataWithContentsOfFile:p];''',
    '''static NSString *XCReadText(NSString *p) {
    p = XCJBP(p);
    NSData *d = [NSData dataWithContentsOfFile:p];''', "readtext")

rep('''static BOOL XCWriteText(NSString *p, NSString *s) {
    if (!p || !s) return NO;
    return [[s dataUsingEncoding:NSUTF8StringEncoding] writeToFile:p atomically:YES];''',
    '''static BOOL XCWriteText(NSString *p, NSString *s) {
    if (!p || !s) return NO;
    p = XCJBP(p);
    return [[s dataUsingEncoding:NSUTF8StringEncoding] writeToFile:p atomically:YES];''', "writetext")

# --- 4. 模板 / 工具目录 ---
rep('''    return XCIsDir(XCTplDir) ? XCTplDir : nil;''',
    '''    NSString *t = XCJBP(XCTplDir);
    return XCIsDir(t) ? t : nil;''', "tpldir")

rep('''    return XCIsDir(@"/var/jb/opt/xcpad/tools") ? @"/var/jb/opt/xcpad/tools" : nil;''',
    '''    NSString *t = XCJBP(@"/var/jb/opt/xcpad/tools");
    return XCIsDir(t) ? t : nil;''', "toolsdir")

# --- 5. shell 候选 / 工具查找 / 环境报告 ---
rep('''static NSString *XCShellCandidates(void) {
    return @"/var/jb/usr/bin/dash /var/jb/usr/bin/bash /var/jb/usr/bin/sh /var/jb/bin/sh "
           @"/var/jb/bin/dash /var/jb/usr/bin/zsh /bin/sh /usr/bin/sh /var/jb/usr/local/bin/bash";
}''',
    '''static NSString *XCShellCandidates(void) {
    NSMutableArray *a = [NSMutableArray array];
    NSString *root = XCJB();
    if (root) {
        for (NSString *d in @[@"usr/bin", @"bin", @"usr/local/bin"]) {
            for (NSString *n in @[@"dash", @"bash", @"sh", @"zsh"]) {
                [a addObject:[[root stringByAppendingPathComponent:d] stringByAppendingPathComponent:n]];
            }
        }
    }
    [a addObjectsFromArray:@[@"/bin/sh", @"/usr/bin/sh",
                             @"/var/jb/usr/bin/dash", @"/var/jb/usr/bin/bash"]];
    return [a componentsJoinedByString:@" "];
}''', "shellcand")

rep('''static NSString *XCFindTool(NSArray<NSString *> *names) {
    NSArray *dirs = @[@"/var/jb/usr/bin", @"/var/jb/bin", @"/var/jb/usr/local/bin",
                      @"/usr/bin", @"/usr/local/bin", @"/bin", @"/opt/homebrew/bin"];
    for (NSString *d in dirs) {
        for (NSString *n in names) {
            NSString *p = [d stringByAppendingPathComponent:n];
            if (access(p.fileSystemRepresentation, X_OK) == 0) return p;
        }
    }
    return nil;
}''',
    '''static NSString *XCFindTool(NSArray<NSString *> *names) {
    NSMutableArray *dirs = [NSMutableArray array];
    NSString *root = XCJB();
    if (root) {
        for (NSString *d in @[@"usr/bin", @"bin", @"usr/local/bin", @"basebin"]) {
            [dirs addObject:[root stringByAppendingPathComponent:d]];
        }
    }
    [dirs addObjectsFromArray:@[@"/var/jb/usr/bin", @"/usr/bin", @"/usr/local/bin", @"/bin"]];
    for (NSString *d in dirs) {
        for (NSString *n in names) {
            NSString *p = [d stringByAppendingPathComponent:n];
            if (access(p.fileSystemRepresentation, X_OK) == 0) return XCJBP(p);
        }
    }
    return nil;
}''', "findtool")

rep('''// App 视角能看见什么（一行说完，排错靠它区分"沙盒 vs 缺工具"）
static NSString *XCEnvReport(void) {
    NSString *sdk = @"/usr/share/SDKs/iPhoneOS.sdk";
    NSString *c   = XCFindTool(@[@"clang", @"clang-14", @"clang-16", @"clang-17"]);
    NSString *l   = XCFindTool(@[@"ldid"]);
    NSString *p   = XCFindTool(@[@"python3", @"python"]);
    return [NSString stringWithFormat:
            @"App 视角：/var/jb 可读=%@  clang=%@  ldid=%@  python3=%@  SDK=%@",
            (access("/var/jb", R_OK) == 0 ? @"是" : @"否"),
            c ?: @"无", l ?: @"无", p ?: @"无",
            (access(sdk.fileSystemRepresentation, R_OK) == 0 ? sdk : @"无")];
}''',
    '''// App 视角能看见什么（排错靠它区分"路径不对 vs 沙盒不让起进程 vs 缺工具"）
static NSString *XCEnvReport(void) {
    NSString *root  = XCJB();
    NSString *c     = XCFindTool(@[@"clang", @"clang-14", @"clang-16", @"clang-17"]);
    NSString *l     = XCFindTool(@[@"ldid"]);
    NSString *p     = XCFindTool(@[@"python3", @"python"]);
    NSString *sh    = XCShellPath();
    NSString *sdk   = @"/usr/share/SDKs/iPhoneOS.sdk";
    NSMutableString *m = [NSMutableString string];
    if (root) [m appendFormat:@"越狱根 %@", root];
    else      [m appendFormat:@"越狱根 ✗ 没找到（%@）", gJBWhy ?: @"?"];
    [m appendFormat:@"\\n/var/jb 可读 %@   roothide %@",
     (access("/var/jb", R_OK) == 0 ? @"是" : @"否"),
     ((root && ![root isEqualToString:@"/var/jb"]) ? @"是" : @"否")];
    [m appendFormat:@"\\nclang %@", c ?: @"✗ 无"];
    [m appendFormat:@"\\nldid  %@", l ?: @"✗ 无"];
    [m appendFormat:@"\\npython3 %@", p ?: @"✗ 无"];
    [m appendFormat:@"\\nsh    %@", sh ?: @"✗ 无"];
    [m appendFormat:@"\\nSDK   %@",
     (access(sdk.fileSystemRepresentation, R_OK) == 0 ? sdk : @"✗ 设备没自带")];
    if (sh)         [m appendFormat:@"\\n起进程 %@", XCSpawnTest(sh, @[@"-c", @"true"])];
    else if (c)     [m appendFormat:@"\\n起进程 %@", XCSpawnTest(c, @[@"--version"])];
    return m;
}''', "envreport")

# --- 6. 自检输出改成环境报告 ---
rep('''    NSString *clangPath = @"/var/jb/usr/bin/clang";
    NSString *ldidPath  = @"/var/jb/usr/bin/ldid";
    NSString *sdkPath   = @"/usr/share/SDKs/iPhoneOS.sdk";
    [self logLine:[NSString stringWithFormat:@"XCPad %@", XCVer] color:XCDim()];
    [self logLine:[NSString stringWithFormat:@"根目录 %@（%@）", XCRootDir, gRootNote ?: @"?"]
            color:XCDim()];
    [self logLine:[NSString stringWithFormat:@"clang  %@", XCExists(clangPath) ? clangPath
                                                                             : @"✗ 缺 /var/jb/usr/bin/clang"]
            color:XCDim()];
    [self logLine:[NSString stringWithFormat:@"ldid   %@", XCExists(ldidPath) ? ldidPath
                                                                            : @"✗ 缺 /var/jb/usr/bin/ldid"]
            color:XCDim()];
    [self logLine:[NSString stringWithFormat:@"SDK    %@", XCIsDir(sdkPath) ? sdkPath
                                                                          : @"设备没自带，用 Theos 的"]
            color:XCDim()];
    NSString *shPath = XCShellPath();
    [self logLine:[NSString stringWithFormat:@"shell  %@", shPath ?: @"✗ 找不到（改走守护进程/直编）"]
            color:shPath ? XCDim() : [UIColor systemRedColor]];
    [self logLine:XCEnvReport() color:XCDim()];''',
    '''    NSString *clangPath = XCFindTool(@[@"clang", @"clang-14", @"clang-16", @"clang-17"]);
    [self logLine:[NSString stringWithFormat:@"XCPad %@", XCVer] color:XCDim()];
    [self logLine:[NSString stringWithFormat:@"根目录 %@（%@）", XCRootDir, gRootNote ?: @"?"]
            color:XCDim()];
    [self logLine:XCEnvReport() color:(clangPath ? XCDim() : [UIColor systemRedColor])];''',
    "selfcheck")

# --- 7. 构建环境 + cd 用工具路径 ---
rep('''        @"export XCPAD_TOOLS=%@\\n"
        @"export XCPAD=1\\n", XCTheosDir, self.buildArch ?: @"arm64", self.routeChoice ?: @"auto",
        XCResolvedToolsDir() ?: @"/var/jb/opt/xcpad/tools"];''',
    '''        @"export XCPAD_TOOLS=%@\\n"
        @"export XCPAD=1\\n", XCTheosDir, self.buildArch ?: @"arm64", self.routeChoice ?: @"auto",
        XCJBToolPath(XCResolvedToolsDir()) ?: @"/var/jb/opt/xcpad/tools"];''', "baseenv")

rep('''    NSString *script = [NSString stringWithFormat:@"%@\\ncd %@ || exit 1\\n%@\\n",
                        env, XCQ(root), cmd];''',
    '''    // 路径要给 vroot 世界能认的（jbroot 路径，或 /rootfs/ 前缀）
    NSString *toolRoot = XCJBToolPath(root);
    NSString *script = [NSString stringWithFormat:@"%@\\ncd %@ || exit 1\\n%@\\n",
                        env, XCQ(toolRoot), cmd];''', "cdpath")

# --- 8. 直编时的 SDK 候选 ---
rep('''    for (NSString *c in sdkCands) {
        if (access(c.fileSystemRepresentation, R_OK) == 0) { sdk = c; break; }
    }''',
    '''    for (NSString *c in sdkCands) {
        NSString *rp = XCJBP(c);
        if (access(rp.fileSystemRepresentation, R_OK) == 0) { sdk = rp; break; }
    }''', "sdkcand")

wr(MAIN, s)
print("ok, %d -> %d bytes" % (orig_len, len(s)))
print("applied:", ", ".join(applied))
