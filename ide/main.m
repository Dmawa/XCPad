//
//  XCPad —— 跑在越狱 iOS 上的 Xcode
//
//  一台 iPad + 一个 clang + 一个编辑器 = 一个能生成 IPA / deb 的 IDE。
//  本文件是单文件 UIKit 应用，不依赖 storyboard、不依赖 Swift 运行时。
//
//  编译（在设备上）：
//    clang -target arm64-apple-ios14.0 -isysroot "$SDK" -fobjc-arc -O2 \
//          main.m -framework UIKit -framework Foundation -o XCPad.app/XCPad
//
//  构建产物：build/Payload/<Name>.app + build/<Name>.ipa（或 Theos 的 .deb）
//

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <zlib.h>
// 路线 B：未越狱设备上在 App 进程内起 Alpine 编译。这两个文件由 build-ipa.yml 一起编进来。
#import "XCIRouteB.h"
#import "XCIBuildRunner.h"

static NSString *gXCDaemonSdk = nil;    // 选中的 SDK（走 xcpd 编译时带过去）

// iOS 26 SDK 把 CGAffineTransform* 做成 extern 符号，这里按字段自己构造，不引 extern
static CGAffineTransform XCIdentityT(void) {
    CGAffineTransform t = {1, 0, 0, 1, 0, 0};
    return t;
}
static CGAffineTransform XCTransT(CGFloat tx, CGFloat ty) {
    CGAffineTransform t = {1, 0, 0, 1, tx, ty};
    return t;
}
static CGAffineTransform XCScaleT(CGFloat s) {
    CGAffineTransform t = {s, 0, 0, s, 0, 0};
    return t;
}

#import <Foundation/Foundation.h>
#import <spawn.h>
#import <sys/wait.h>
#import <fcntl.h>
#import <unistd.h>
#import <sys/stat.h>
#import <errno.h>
#import <stdlib.h>
#import <string.h>
#import <dlfcn.h>

extern char **environ;

// ---------------------------------------------------------------------------
// 路径常量
// ---------------------------------------------------------------------------
static NSString *XCRootDir = nil;   // 运行期决定：共享目录 → App 自己 Documents
static NSString *gRootNote = nil;   // shared / sandbox / readonly
static NSString *const XCTheosDir = @"/var/jb/opt/theos";        // Theos
static NSString *const XCTplDir   = @"/var/jb/opt/xcpad/templates"; // 模板目录
static NSString *const XCVer      = @"v0.52-linefocus";              // 认包用，别删

// ---------------------------------------------------------------------------
// Xcode 暗色主题（按 Xcode Dark 取色）
// ---------------------------------------------------------------------------
static UIColor *XCBg(void)     { return [UIColor colorWithRed:0.1216 green:0.1216 blue:0.1412 alpha:1]; } // #1F1F24
static UIColor *XCNav(void)    { return [UIColor colorWithRed:0.1451 green:0.1451 blue:0.1608 alpha:1]; } // #252529
static UIColor *XCNavHead(void){ return [UIColor colorWithRed:0.1725 green:0.1725 blue:0.1804 alpha:1]; } // #2C2C2E
static UIColor *XCBar(void)    { return [UIColor colorWithRed:0.1843 green:0.1843 blue:0.2000 alpha:1]; } // #2F2F33
static UIColor *XCBar2(void)   { return [UIColor colorWithRed:0.2196 green:0.2196 blue:0.2392 alpha:1]; } // #38383D
static UIColor *XCLine(void)   { return [UIColor colorWithRed:0.2275 green:0.2275 blue:0.2431 alpha:1]; } // #3A3A3E
static UIColor *XCText(void)   { return [UIColor colorWithRed:0.8745 green:0.8745 blue:0.8784 alpha:1]; } // #DFDFE0
static UIColor *XCDim(void)    { return [UIColor colorWithRed:0.5569 green:0.5569 blue:0.5765 alpha:1]; } // #8E8E93
static UIColor *XCDim2(void)   { return [UIColor colorWithRed:0.4235 green:0.4235 blue:0.4392 alpha:1]; } // #6C6C70
static UIColor *XCAccent(void) { return [UIColor colorWithRed:0.0392 green:0.5176 blue:1.0000 alpha:1]; } // #0A84FF
static UIColor *XCSel(void)    { return [UIColor colorWithRed:0.1725 green:0.2941 blue:0.4510 alpha:1]; } // #2C4B73
static UIColor *XCOk(void)     { return [UIColor colorWithRed:0.1882 green:0.8196 blue:0.3451 alpha:1]; } // #30D158
static UIColor *XCWarn(void)   { return [UIColor colorWithRed:1.0000 green:0.8392 blue:0.0392 alpha:1]; } // #FFD60A
static UIColor *XCErr(void)    { return [UIColor colorWithRed:1.0000 green:0.2706 blue:0.2275 alpha:1]; } // #FF453A
static UIColor *XCTabOn(void)  { return [UIColor colorWithRed:0.2314 green:0.2314 blue:0.2549 alpha:1]; } // #3B3B41

// SF Symbol → 上色的 UIImage（模板图，按 tint 渲染）
static UIImage *XCSym(NSString *name, CGFloat pt, UIColor *tint) {
    if (!name.length) return nil;
    UIImage *img = [UIImage systemImageNamed:name];
    if (!img) return nil;
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration *cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:pt
                                                            weight:UIImageSymbolWeightMedium];
        img = [img imageByApplyingSymbolConfiguration:cfg];
    }
    return tint ? [img imageWithTintColor:tint renderingMode:UIImageRenderingModeAlwaysOriginal] : img;
}

static UIButton *XCIconBtn(NSString *sym, CGFloat pt, UIColor *tint, id target, SEL sel) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    [b setImage:XCSym(sym, pt, tint) forState:UIControlStateNormal];
    b.tintColor = tint;
    [b addTarget:target action:sel forControlEvents:UIControlEventTouchUpInside];
    b.layer.cornerRadius = 6;
    b.imageView.contentMode = UIViewContentModeCenter;
    return b;
}

static UIView *XCHairline(UIColor *c) {
    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    v.backgroundColor = c ?: XCLine();
    return v;
}

// Navigator 里按后缀给图标 / 颜色（跟 Xcode 一样：源码绿、头文件紫、plist 橙、脚本黄）
static NSString *XCFileSymbol(NSString *name) {
    NSString *e = [name.pathExtension lowercaseString];
    if ([name hasSuffix:@"/"]) return @"folder.fill";
    if ([e isEqualToString:@"m"] || [e isEqualToString:@"mm"] || [e isEqualToString:@"c"] ||
        [e isEqualToString:@"cc"] || [e isEqualToString:@"cpp"]) return @"chevron.left.forwardslash.chevron.right";
    if ([e isEqualToString:@"h"] || [e isEqualToString:@"hpp"]) return @"h.square";
    if ([e isEqualToString:@"plist"]) return @"list.bullet.rectangle";
    if ([e isEqualToString:@"sh"]) return @"terminal";
    if ([e isEqualToString:@"png"] || [e isEqualToString:@"jpg"] || [e isEqualToString:@"jpeg"]) return @"photo";
    if ([e isEqualToString:@"ipa"]) return @"iphone";
    if ([e isEqualToString:@"deb"]) return @"shippingbox";
    if ([e isEqualToString:@"dylib"]) return @"puzzlepiece.extension";
    if ([e isEqualToString:@"md"]) return @"doc.plaintext";
    return @"doc.text";
}

static UIColor *XCFileTint(NSString *name) {
    NSString *e = [name.pathExtension lowercaseString];
    if ([name hasSuffix:@"/"]) return [UIColor colorWithRed:0.3686 green:0.6392 blue:0.9373 alpha:1];
    if ([e isEqualToString:@"m"] || [e isEqualToString:@"mm"] || [e isEqualToString:@"c"] ||
        [e isEqualToString:@"cpp"]) return [UIColor colorWithRed:0.3765 green:0.8039 blue:0.5373 alpha:1];
    if ([e isEqualToString:@"h"]) return [UIColor colorWithRed:0.6784 green:0.5569 blue:0.9412 alpha:1];
    if ([e isEqualToString:@"plist"]) return [UIColor colorWithRed:0.9608 green:0.6588 blue:0.3020 alpha:1];
    if ([e isEqualToString:@"sh"]) return [UIColor colorWithRed:0.9882 green:0.8745 blue:0.3608 alpha:1];
    if ([e isEqualToString:@"ipa"] || [e isEqualToString:@"deb"] || [e isEqualToString:@"dylib"])
        return [UIColor colorWithRed:0.9608 green:0.5569 blue:0.7412 alpha:1];
    return XCDim();
}


// ---------------------------------------------------------------------------
// 小工具
// ---------------------------------------------------------------------------
static NSString *XCQ(NSString *s) {   // shell 单引号安全转义
    if (!s) return @"''";
    return [NSString stringWithFormat:@"'%@'",
            [s stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
}

static BOOL XCExists(NSString *p) {
    return p.length && [[NSFileManager defaultManager] fileExistsAtPath:p];
}

static BOOL XCIsDir(NSString *p) {
    BOOL d = NO;
    if (!p.length) return NO;
    if ([[NSFileManager defaultManager] fileExistsAtPath:p isDirectory:&d]) return d;
    return NO;
}

static BOOL XCEnsureDir(NSString *p) {
    return [[NSFileManager defaultManager] createDirectoryAtPath:p
                                     withIntermediateDirectories:YES
                                                      attributes:nil
                                                           error:NULL];
}

static NSArray<NSString *> *XCListErr(NSString *dir, NSString **outWhy) {
    if (outWhy) *outWhy = nil;
    NSError *e = nil;
    NSArray *a = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:&e];
    if (!a && outWhy) {
        NSString *why = e.localizedFailureReason ?: e.localizedDescription;
        *outWhy = why.length ? why : @"打不开";
    }
    return a ?: @[];
}

static NSArray<NSString *> *XCList(NSString *dir) { return XCListErr(dir, NULL); }

// 读不出目录时给原因（没权限 / 不存在），读得出来返回 nil
static NSString *XCListWhy(NSString *dir) {
    NSString *why = nil;
    XCListErr(dir, &why);
    return why;
}

// ---------------------------------------------------------------------------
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

// 包内 dylib 能不能被加载：这是沙盒的 L3 层（file-map-executable），
// 跟 L2 的"读文件"是两条独立权限，报告里点名只有 bundle 内被重签的文件才放行。
static NSString *XCDlopenTest(NSString *lib) {
    if (!lib.length) return @"✗ 没东西可试";
    void *h = dlopen(lib.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        const char *e = dlerror();
        return [NSString stringWithFormat:@"✗ dlopen 失败：%s", e ? e : "?"];
    }
    int (*fn)(void) = (int (*)(void))dlsym(h, "xcload_probe");
    int v = fn ? fn() : -1;
    dlclose(h);
    if (!fn) return @"✓ dlopen 成功（但没有 xcload_probe 符号）";
    return [NSString stringWithFormat:@"✓ dlopen + 调用成功（probe=%d）", v];
}

// App 包里自带的资源优先（IPA 直接装也能跑），其次才是 install.sh 装到 /var/jb 的那份
static NSString *XCAppResource(NSString *sub) {
    NSString *p = [[[NSBundle mainBundle] resourcePath] stringByAppendingPathComponent:sub];
    return XCIsDir(p) ? p : nil;
}

static NSString *XCResolvedTplDir(void) {
    NSString *a = XCAppResource(@"templates");
    if (a) return a;
    NSString *t = XCJBP(XCTplDir);
    return XCIsDir(t) ? t : nil;
}

static NSString *XCResolvedToolsDir(void) {
    NSString *a = XCAppResource(@"tools");
    if (a) return a;
    NSString *t = XCJBP(@"/var/jb/opt/xcpad/tools");
    return XCIsDir(t) ? t : nil;
}

// 项目根：/var/mobile/XCPad 能写就用它（越狱 App 才有权限）；
// 写不了退到 App 自己的 Documents/XCPad（TrollStore 沙盒形态也能用）
// ---- 内置模板：模板目录没了也能建项目（只装 IPA 时的兜底）------------------
static NSString *XCBuiltinAppMain(void) {
    return @"//\n"
           "//  main.m\n"
           "//  __APPNAME__\n"
           "//\n"
           "//  Created by XCPad on __STAMP__.\n"
           "//\n"
           "\n"           "#import <UIKit/UIKit.h>\n"
           "@interface XCVC : UIViewController @end\n"
           "@implementation XCVC\n"
           "- (void)viewDidLoad {\n"
           "    [super viewDidLoad];\n"
           "    self.view.backgroundColor = [UIColor systemBackgroundColor];\n"
           "    UILabel *l = [[UILabel alloc] init];\n"
           "    l.text = @\"__APPNAME__\";\n"
           "    l.font = [UIFont boldSystemFontOfSize:30];\n"
           "    [l sizeToFit];\n"
           "    l.center = CGPointMake(self.view.bounds.size.width / 2, self.view.bounds.size.height / 2);\n"
           "    l.autoresizingMask = UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin | UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;\n"
           "    [self.view addSubview:l];\n"
           "}\n"
           "@end\n"
           "@interface XCAppDelegate : UIResponder <UIApplicationDelegate>\n"
           "@property (nonatomic, strong) UIWindow *window;\n"
           "@end\n"
           "@implementation XCAppDelegate\n"
           "- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts {\n"
           "    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];\n"
           "    self.window.rootViewController = [[XCVC alloc] init];\n"
           "    [self.window makeKeyAndVisible];\n"
           "    return YES;\n"
           "}\n"
           "@end\n"
           "int main(int argc, char *argv[]) {\n"
           "    @autoreleasepool { return UIApplicationMain(argc, argv, nil, @\"XCAppDelegate\"); }\n"
           "}\n";
}

static NSString *XCBuiltinAppInfoPlist(void) {
    return @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
           "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
           "<plist version=\"1.0\">\n<dict>\n"
           "  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>\n"
           "  <key>CFBundleExecutable</key><string>__APPNAME__</string>\n"
           "  <key>CFBundleIdentifier</key><string>__BUNDLEID__</string>\n"
           "  <key>CFBundleName</key><string>__APPNAME__</string>\n"
           "  <key>CFBundlePackageType</key><string>APPL</string>\n"
           "  <key>CFBundleShortVersionString</key><string>1.0</string>\n"
           "  <key>CFBundleVersion</key><string>1</string>\n"
           "  <key>LSRequiresIPhoneOS</key><true/>\n"
           "  <key>MinimumOSVersion</key><string>__MINIOS__</string>\n"
           "  <key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>\n"
           "  <key>UILaunchScreen</key><dict/>\n"
           "  <key>UISupportedInterfaceOrientations</key>\n"
           "  <array><string>UIInterfaceOrientationPortrait</string><string>UIInterfaceOrientationLandscapeLeft</string><string>UIInterfaceOrientationLandscapeRight</string></array>\n"
           "</dict>\n</plist>\n";
}

static NSString *XCBuiltinEntitlements(void) {
    return @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
           "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
           "<plist version=\"1.0\">\n<dict>\n"
           "  <key>platform-application</key><true/>\n"
           "  <key>get-task-allow</key><true/>\n"
           "</dict>\n</plist>\n";
}

static NSString *XCBuiltinBuildSH(void) {
    return @"#!/bin/sh\n"
           "set -e\ncd \"$(dirname \"$0\")\"\n"
           "NAME=__APPNAME__\nARCH=${ARCH:-arm64}\nMIN=__MINIOS__\nSDK=${SDK:-}\n"
           "for c in \"$SDK\" /usr/share/SDKs/iPhoneOS.sdk /var/jb/opt/theos/sdks/iPhoneOS$MIN.sdk; do [ -d \"$c\" ] && SDK=$c && break; done\n"
           "[ -n \"$SDK\" ] && [ -d \"$SDK\" ] || SDK=$(ls -d /var/jb/opt/theos/sdks/iPhoneOS*.sdk 2>/dev/null | head -1)\n"
           "[ -n \"$SDK\" ] && [ -d \"$SDK\" ] || { echo '错误: 找不到 iPhoneOS.sdk'; exit 1; }\n"
           "CLANG=${CLANG:-$(command -v clang || echo /var/jb/usr/bin/clang)}\n"
      "LDID=${LDID:-$(command -v ldid || echo /var/jb/usr/bin/ldid)}\n"
           "[ -x \"$CLANG\" ] || CLANG=clang\n[ -x \"$LDID\" ] || LDID=ldid\n"
           "echo \"== SDK  : $SDK\"\n"
           "echo \"== 编译 $NAME ($ARCH / iOS $MIN)\"\n"
           "rm -rf build\nmkdir -p build/Payload/$NAME.app\n"
           "\"$CLANG\" -target \"$ARCH-apple-ios$MIN\" -isysroot \"$SDK\" -fobjc-arc -fblocks -O2 -I. \\\n"
           "  $(ls *.m 2>/dev/null) -framework Foundation -framework UIKit \\\n"
           "  -o build/Payload/$NAME.app/$NAME\n"
           "cp Info.plist build/Payload/$NAME.app/Info.plist\n"
           "printf 'APPL\077\077\077\077' > build/Payload/$NAME.app/PkgInfo\n"
           "chmod 755 build/Payload/$NAME.app/$NAME\n"
           "if [ -f entitlements.plist ]; then \"$LDID\" -Sentitlements.plist build/Payload/$NAME.app/$NAME; else \"$LDID\" -S build/Payload/$NAME.app/$NAME; fi\n"
           "TOOLS=${XCPAD_TOOLS:-/var/jb/opt/xcpad/tools}\n"
           "if command -v python3 >/dev/null 2>&1 && [ -f \"$TOOLS/ipa.py\" ]; then\n"
           "  python3 \"$TOOLS/ipa.py\" build/Payload \"build/$NAME.ipa\" __BUNDLEID__\n"
           "else\n"
           "  echo '错误: 没有 python3 或 ipa.py，打不了包'; exit 1\n"
           "fi\n"
           "echo \"OK: $PWD/build/$NAME.ipa\"\n";
}

// 路线 B 专用内置构建脚本：不碰工程里那份来路不明的 xc_build.sh，
// 直接用 guest 里预装好的 clang17 + ld64.lld + ldid + SDK 编一遍、签一下、打个 ipa。
// 依赖的环境变量（SDK/THEOS/PATH）由调用方 export 好；cwd 必须是工程目录。
static NSString *XCRouteBBuildSH(void) {
    return @"#!/bin/sh\n"
           "set -e\n"
           "NAME=$(basename \"$PWD\")\n"
           "SDK=${SDK:-/opt/sdk/iPhoneOS16.5.sdk}\n"
           "[ -d \"$SDK\" ] || SDK=$(ls -d /opt/sdk/iPhoneOS*.sdk 2>/dev/null | head -1)\n"
           "[ -d \"$SDK\" ] || { echo '错误: 找不到 iPhoneOS SDK'; exit 1; }\n"
           "CLANG=/usr/lib/llvm17/bin/clang\n"
           "[ -x \"$CLANG\" ] || CLANG=$(command -v clang || echo clang)\n"
           "LINKFLAGS=\n"
           "if [ -x /usr/bin/ld64.lld ]; then\n"
           "  [ -e /usr/bin/ld ] || ln -sf /usr/bin/ld64.lld /usr/bin/ld 2>/dev/null || true\n"
           "  LINKFLAGS='-mlinker-version=820 --ld-path=/usr/bin/ld64.lld'\n"
           "  echo \"== LINK : ld64.lld（ld 已软链）\"\n"
           "fi\n"
           "LDID=\n"
           "for c in /opt/ldid /usr/local/bin/ldid /usr/bin/ldid ldid; do \"$c\" 2>&1 | grep -q 'Link Identity' && LDID=\"$c\" && break; done\n"
           "[ -n \"$LDID\" ] || { echo '错误: ldid 不可用（/opt/ldid,/usr/local/bin/ldid,/usr/bin/ldid,PATH 都试过）'; exit 3; }\n"
           "echo \"== SDK  : $SDK\"\n"
           "echo \"== CLANG: $CLANG\"\n"
           "echo \"== LDID : $LDID\"\n"
           "echo \"== PACK : zip=$(command -v zip || echo none) python3=$(command -v python3 || echo none)\"\n"
           "if ! grep -q '#import' main.m 2>/dev/null; then\n"
           "  echo '错误: main.m 看起来是坏的（里面没有 #import），像是文件被截断过'\n"
           "  echo '---- main.m 前 5 行 ----'; head -5 main.m\n"
           "  echo '---- 各文件大小 ----'; wc -c *.m *.plist 2>/dev/null\n"
           "  exit 4\n"
           "fi\n"
           "echo \"== 编译 $NAME（arm64 / iOS 16.0）\"\n"
           "COMPAT=/tmp/xcpad_compat_$$.c\n"
           "cat > \"$COMPAT\" <<'XCEOF'\n"
           "#include <CoreGraphics/CoreGraphics.h>\n"
           "/* stub SDK 的 .tbd 里没有这几个 extern 常量，用 weak 兜住；\n"
           "   真 SDK 有强定义时以强定义为准，不会重复符号。 */\n"
           "const CGRect CGRectZero __attribute__((weak)) = {{0, 0}, {0, 0}};\n"
           "const CGPoint CGPointZero __attribute__((weak)) = {0, 0};\n"
           "const CGSize CGSizeZero __attribute__((weak)) = {0, 0};\n"
           "const CGAffineTransform CGAffineTransformIdentity __attribute__((weak)) = {1, 0, 0, 1, 0, 0};\n"
           "XCEOF\n"
           "# ---- 增量编译：按内容哈希缓存 .o，没改的文件不再重编 ----\n"
           "HASHCMD=sha256sum; command -v sha256sum >/dev/null 2>&1 || HASHCMD=md5sum\n"
           "CACHE=.xcpad-cache\n"
           "mkdir -p \"$CACHE/obj\"\n"
           "rm -f \"$CACHE/manifest.new\"\n"
           "OBJS=; NEW=0; SKIP=0; T0=$(date +%s)\n"
           "for f in *.m *.mm *.c; do\n"
           "  [ -f \"$f\" ] || continue\n"
           "  base=$(echo \"$f\" | tr '/.' '__')\n"
           "  o=\"$CACHE/obj/$base.o\"\n"
           "  h=$($HASHCMD \"$f\" | cut -d' ' -f1)\n"
           "  old=$(grep \"^$base \" \"$CACHE/manifest.txt\" 2>/dev/null | cut -d' ' -f2)\n"
           "  if [ -f \"$o\" ] && [ \"$h\" = \"$old\" ]; then\n"
           "    SKIP=$((SKIP+1))\n"
           "  else\n"
           "    echo \"== 编译 $f\"\n"
           "    \"$CLANG\" -target arm64-apple-ios16.0 -isysroot \"$SDK\" -fobjc-arc -fblocks -O2 -I. -c \"$f\" -o \"$o\" || exit 1\n"
           "    NEW=$((NEW+1))\n"
           "  fi\n"
           "  echo \"$base $h\" >> \"$CACHE/manifest.new\"\n"
           "  OBJS=\"$OBJS $o\"\n"
           "done\n"
           "co=\"$CACHE/obj/__xcpad_compat.o\"\n"
           "ch=$($HASHCMD \"$COMPAT\" | cut -d' ' -f1)\n"
           "cold=$(grep '^__xcpad_compat ' \"$CACHE/manifest.txt\" 2>/dev/null | cut -d' ' -f2)\n"
           "if [ -f \"$co\" ] && [ \"$ch\" = \"$cold\" ]; then SKIP=$((SKIP+1)); else\n"
           "  \"$CLANG\" -target arm64-apple-ios16.0 -isysroot \"$SDK\" -O2 -c \"$COMPAT\" -o \"$co\" || exit 1\n"
           "  NEW=$((NEW+1))\n"
           "fi\n"
           "echo \"__xcpad_compat $ch\" >> \"$CACHE/manifest.new\"\n"
           "OBJS=\"$OBJS $co\"\n"
           "mv -f \"$CACHE/manifest.new\" \"$CACHE/manifest.txt\"\n"
           "echo \"== 增量：编译 $NEW 个 / 跳过 $SKIP 个（$(( $(date +%s) - T0 )) 秒）\"\n"
           "rm -rf build\n"
           "mkdir -p \"build/Payload/$NAME.app\"\n"
           "echo '== 链接'\n"
           "\"$CLANG\" $LINKFLAGS -target arm64-apple-ios16.0 -isysroot \"$SDK\" -O2 $OBJS \\\n"
           "  -framework Foundation -framework UIKit -o \"build/Payload/$NAME.app/$NAME\"\n"
           "[ -f Info.plist ] && cp Info.plist \"build/Payload/$NAME.app/Info.plist\"\n"
           "printf 'APPL????' > \"build/Payload/$NAME.app/PkgInfo\"\n"
           "chmod 755 \"build/Payload/$NAME.app/$NAME\"\n"
           "if [ -f entitlements.plist ]; then \"$LDID\" -Sentitlements.plist \"build/Payload/$NAME.app/$NAME\"; else \"$LDID\" -S \"build/Payload/$NAME.app/$NAME\"; fi\n"
           "echo '== 签名完成'\n"
           "cd build\n"
           "rm -f \"$NAME.ipa\"\n"
           "if command -v zip >/dev/null 2>&1; then\n"
           "  zip -qry \"$NAME.ipa\" Payload\n"
           "elif command -v python3 >/dev/null 2>&1; then\n"
           "  python3 - \"$NAME.ipa\" <<'PYEOF'\n"
           "import os, sys, zipfile\n"
           "z = zipfile.ZipFile(sys.argv[1], 'w', zipfile.ZIP_DEFLATED)\n"
           "for root, _, files in os.walk('Payload'):\n"
           "    for f in files:\n"
           "        p = os.path.join(root, f)\n"
           "        z.write(p, p)\n"
           "z.close()\n"
           "PYEOF\n"
           "else\n"
           "  echo '错误: guest 里既没有 zip 也没有 python3，打不了 ipa'; exit 1\n"
           "fi\n"
           "echo \"OK: $PWD/$NAME.ipa\"\n"
           "ls -l \"$NAME.ipa\"\n";
}

// 插件（dylib）内置模板：界面里新建「插件」时用，模板目录没了也照样能建
static NSString *XCBuiltinPluginMain(void) {
    return @"//\n"
           "//  main.m\n"
           "//  __APPNAME__\n"
           "//\n"
           "//  Created by XCPad on __STAMP__.\n"
           "//\n"
           "\n"           "// 插件（dylib）：注入目标 App 后 2 秒弹窗\n"
           "#import <UIKit/UIKit.h>\n"
           "\n"
           "static UIWindow *XCPluginKeyWindow(void) {\n"
           "    UIWindow *key = nil;\n"
           "    if (@available(iOS 13.0, *)) {\n"
           "        for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {\n"
           "            if (![sc isKindOfClass:[UIWindowScene class]]) continue;\n"
           "            for (UIWindow *w in ((UIWindowScene *)sc).windows) {\n"
           "                if (w.isKeyWindow) { key = w; break; }\n"
           "            }\n"
           "            if (key) break;\n"
           "        }\n"
           "    }\n"
           "    if (!key) key = [UIApplication sharedApplication].keyWindow;\n"
           "    return key;\n"
           "}\n"
           "\n"
           "__attribute__((constructor)) static void XCPluginLoad(void) {\n"
           "    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),\n"
           "                   dispatch_get_main_queue(), ^{\n"
           "        UIViewController *host = XCPluginKeyWindow().rootViewController;\n"
           "        if (!host) return;\n"
           "        NSLog(@\"[__APPNAME__] 已注入\");\n"
           "        UIAlertController *ac =\n"
           "            [UIAlertController alertControllerWithTitle:@\"__APPNAME__ 插件已加载\"\n"
           "                                                message:@\"这是内容\\nby XCPad\"\n"
           "                                         preferredStyle:UIAlertControllerStyleAlert];\n"
           "        [ac addAction:[UIAlertAction actionWithTitle:@\"确定\"\n"
           "                                               style:UIAlertActionStyleCancel\n"
           "                                             handler:nil]];\n"
           "        [host presentViewController:ac animated:YES completion:nil];\n"
           "    });\n"
           "}\n";
}

static NSString *XCBuiltinPluginBuildSH(void) {
    return @"#!/bin/sh\n"
           "set -e\ncd \"$(dirname \"$0\")\"\n"
           "NAME=__APPNAME__\nARCH=${ARCH:-arm64}\nMIN=__MINIOS__\nSDK=${SDK:-}\n"
           "for c in \"$SDK\" /usr/share/SDKs/iPhoneOS.sdk /var/jb/opt/theos/sdks/iPhoneOS$MIN.sdk; do [ -n \"$c\" ] && [ -d \"$c\" ] && SDK=$c && break; done\n"
           "[ -n \"$SDK\" ] && [ -d \"$SDK\" ] || SDK=$(ls -d /var/jb/opt/theos/sdks/iPhoneOS*.sdk 2>/dev/null | head -1)\n"
           "[ -n \"$SDK\" ] && [ -d \"$SDK\" ] || { echo '错误: 找不到 iPhoneOS.sdk'; exit 1; }\n"
           "CLANG=${CLANG:-$(command -v clang || echo /var/jb/usr/bin/clang)}\n"
      "LDID=${LDID:-$(command -v ldid || echo /var/jb/usr/bin/ldid)}\n"
           "[ -x \"$CLANG\" ] || CLANG=clang\n[ -x \"$LDID\" ] || LDID=ldid\n"
           "echo \"== SDK  : $SDK\"\n"
           "echo \"== 插件 $NAME ($ARCH / iOS $MIN)\"\n"
           "rm -rf build\nmkdir -p build\n"
           "\"$CLANG\" -target \"$ARCH-apple-ios$MIN\" -isysroot \"$SDK\" -fobjc-arc -fblocks -O2 -I. \\\n"
           "  $(ls *.m 2>/dev/null) -dynamiclib \\\n"
           "  -install_name \"@executable_path/$NAME.dylib\" \\\n"
           "  -framework Foundation -framework UIKit \\\n"
           "  -o \"build/$NAME.dylib\"\n"
           "if [ -f entitlements.plist ]; then \"$LDID\" -Sentitlements.plist \"build/$NAME.dylib\" 2>/dev/null || \"$LDID\" -S \"build/$NAME.dylib\" || true; else \"$LDID\" -S \"build/$NAME.dylib\" || true; fi\n"
           "chmod 755 \"build/$NAME.dylib\"\n"
           "echo \"OK: $PWD/build/$NAME.dylib\"\n";
}

static NSString *XCBuiltinPluginFilter(void) {
    return @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
           "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
           "<plist version=\"1.0\">\n<dict>\n"
           "  <key>Filter</key>\n"
           "  <dict>\n"
           "    <key>Bundles</key>\n"
           "    <array>\n"
           "      <string>com.apple.mobilesafari</string>\n"
           "    </array>\n"
           "  </dict>\n"
           "</dict>\n</plist>\n";
}

static NSString *XCBuiltinTweakMakefile(void) {
    return @"TARGET := iphone:clang:latest:__MINIOS__\n"
           "ARCHS = arm64 arm64e\n"
           "include $(THEOS)/makefiles/common.mk\n"
           "TWEAK_NAME = __APPNAME__\n"
           "__APPNAME___FILES = Tweak.xm\n"
           "include $(THEOS)/makefiles/tweak.mk\n";
}

static NSString *XCBuiltinTweakControl(void) {
    return @"Package: __BUNDLEID__\n"
           "Name: __APPNAME__\nVersion: 0.0.1\n"
           "Architecture: iphoneos-arm64\n"
           "Description: XCPad 新建的 tweak\n"
           "Maintainer: xcpad\nAuthor: xcpad\nSection: Tweaks\n"
           "Depends: mobilesubstrate\n";
}

static NSString *XCBuiltinTweakXm(void) {
    return @"//\n"
           "//  Tweak.xm\n"
           "//  __APPNAME__\n"
           "//\n"
           "//  Created by XCPad on __STAMP__.\n"
           "//\n"
           "\n"           "%hook SpringBoard\n"
           "- (void)applicationDidFinishLaunching:(id)app {\n"
           "    %orig;\n"
           "    NSLog(@\"[__APPNAME__] loaded\");\n"
           "}\n"
           "%end\n";
}

static void XCInitRoots(void) {

    if (XCRootDir) return;
    NSString *shared = @"/var/mobile/XCPad";
    NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    NSString *local = docs.length ? [docs stringByAppendingPathComponent:@"XCPad"] : nil;

    XCEnsureDir(shared);
    if (access(shared.fileSystemRepresentation, W_OK) == 0) {
        XCRootDir = shared; gRootNote = @"shared"; return;
    }
    if (local) {
        XCEnsureDir(local);
        if (access(local.fileSystemRepresentation, W_OK) == 0) {
            XCRootDir = local; gRootNote = @"sandbox"; return;
        }
    }
    XCRootDir = shared; gRootNote = @"readonly";
}

// 「路线选择」落盘位置：越狱走 /var/jb/opt/xcpad；未越狱的设备上 /var/jb 根本不存在，
// 写不进去就等于永远选不成路线 B —— 所以退化到 XCRootDir/cfg。
static NSString *XCRouteChoicePath(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *jb = @"/var/jb/opt/xcpad";
    if ([fm fileExistsAtPath:XCJBP(jb)]) {
        return [jb stringByAppendingPathComponent:@"route.choice"];
    }
    NSString *base = XCRootDir.length ? XCRootDir : NSTemporaryDirectory();
    NSString *cfg = [base stringByAppendingPathComponent:@"cfg"];
    [fm createDirectoryAtPath:cfg withIntermediateDirectories:YES attributes:nil error:NULL];
    return [cfg stringByAppendingPathComponent:@"route.choice"];
}

static NSString *XCReadText(NSString *p) {
    p = XCJBP(p);
    NSData *d = [NSData dataWithContentsOfFile:p];
    if (!d) return nil;
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (!s) s = [[NSString alloc] initWithData:d encoding:NSISOLatin1StringEncoding];
    return s;
}

static BOOL XCWriteText(NSString *p, NSString *s) {
    if (!p || !s) return NO;
    p = XCJBP(p);
    return [[s dataUsingEncoding:NSUTF8StringEncoding] writeToFile:p atomically:YES];
}

static void XCChmodX(NSString *p) {
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions : @(0755)}
                                      ofItemAtPath:p
                                             error:NULL];
}

// 递归列出 root 下所有相对路径（含子目录）
static NSArray<NSString *> *XCWalk(NSString *root) {
    NSMutableArray *out = [NSMutableArray array];
    NSDirectoryEnumerator *e = [[NSFileManager defaultManager] enumeratorAtPath:root];
    for (NSString *rel in e) {
        [out addObject:rel];
    }
    return out;
}

// 文本里第 line 行（1 基）的字符范围
static NSRange XCRangeForLine(NSString *text, NSInteger line) {
    if (!text) return NSMakeRange(0, 0);
    if (line < 1) line = 1;
    NSInteger cur = 1;
    NSUInteger i = 0;
    while (i < text.length && cur < line) {
        if ([text characterAtIndex:i] == '\n') cur++;
        i++;
    }
    if (i > text.length) i = text.length;
    NSRange nl = [text rangeOfString:@"\n"
                             options:0
                               range:NSMakeRange(i, text.length - i)];
    NSUInteger len = (nl.location == NSNotFound) ? text.length - i : nl.location - i;
    return NSMakeRange(i, len);
}

// ---------------------------------------------------------------------------
// 命令执行器：posix_spawn <找得到的 sh> -c，逐行回调
// ---------------------------------------------------------------------------
// 前置声明：定义在文件后面（第 600 行附近），这里先用
static NSString *XCShellCandidates(void);
static NSString *XCShellPath(void);

typedef void (^XCLineBlock)(NSString *line);
typedef void (^XCDoneBlock)(int status);

@interface XCRunner : NSObject
+ (void)run:(NSString *)script
        env:(NSDictionary<NSString *, NSString *> *)extraEnv
      title:(NSString *)title
      onLine:(XCLineBlock)onLine
      onDone:(XCDoneBlock)onDone;

// 直接起一个可执行文件（不过 shell）——沙盒/无 sh 环境下的保命路
+ (void)runExec:(NSString *)exe
           args:(NSArray<NSString *> *)args
            env:(NSDictionary<NSString *, NSString *> *)extraEnv
          title:(NSString *)title
         onLine:(XCLineBlock)onLine
         onDone:(XCDoneBlock)onDone;
@end

@implementation XCRunner

+ (void)run:(NSString *)script
        env:(NSDictionary<NSString *, NSString *> *)extraEnv
      title:(NSString *)title
      onLine:(XCLineBlock)onLine
      onDone:(XCDoneBlock)onDone {

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{

        int fds[2];
        if (pipe(fds) != 0) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (onDone) onDone(-1); });
            return;
        }

        posix_spawn_file_actions_t fa;
        posix_spawn_file_actions_init(&fa);
        posix_spawn_file_actions_adddup2(&fa, fds[1], STDOUT_FILENO);
        posix_spawn_file_actions_adddup2(&fa, fds[1], STDERR_FILENO);
        posix_spawn_file_actions_addclose(&fa, fds[0]);
        posix_spawn_file_actions_addclose(&fa, fds[1]);

        // 环境变量：继承 + 覆盖
        NSMutableDictionary<NSString *, NSString *> *envd = [NSMutableDictionary dictionary];
        for (char **p = environ; p && *p; p++) {
            NSString *kv = [NSString stringWithUTF8String:*p];
            if (!kv) continue;
            NSRange r = [kv rangeOfString:@"="];
            if (r.location == NSNotFound) continue;
            envd[[kv substringToIndex:r.location]] = [kv substringFromIndex:r.location + 1];
        }
        if (extraEnv) [envd addEntriesFromDictionary:extraEnv];

        char **envp = calloc(envd.count + 1, sizeof(char *));
        __block NSUInteger ei = 0;
        for (NSString *k in envd) {
            NSString *kv = [NSString stringWithFormat:@"%@=%@", k, envd[k]];
            envp[ei++] = strdup(kv.UTF8String);
        }
        envp[ei] = NULL;

        NSString *shPath = XCShellPath();
        if (!shPath) {
            close(fds[0]);
            close(fds[1]);
            posix_spawn_file_actions_destroy(&fa);
            for (NSUInteger i = 0; i < ei; i++) free(envp[i]);
            free(envp);
            NSString *msg = [NSString stringWithFormat:
                             @"✗ 这台机器上找不到可执行的 sh，试过：%@",
                             XCShellCandidates()];
            NSString *msg2 = @"  装一下 dash：apt install dash（新终端里跑），再回来点「构建」";
            dispatch_async(dispatch_get_main_queue(), ^{
                if (onLine) {
                    onLine(msg);
                    onLine(msg2);
                }
                if (onDone) onDone(-1);
            });
            return;
        }

        char *shC = strdup(shPath.UTF8String);
        char *argv[4];
        argv[0] = shC;
        argv[1] = (char *)"-c";
        argv[2] = (char *)script.UTF8String;
        argv[3] = NULL;

        pid_t pid = 0;
        int rc = posix_spawn(&pid, shC, &fa, NULL, argv, envp);
        free(shC);
        posix_spawn_file_actions_destroy(&fa);
        for (NSUInteger i = 0; i < ei; i++) free(envp[i]);
        free(envp);

        close(fds[1]);

        if (rc != 0) {
            close(fds[0]);
            NSString *msg = [NSString stringWithFormat:@"✗ 无法启动 %@: %s（rc=%d）",
                             shPath, strerror(rc), rc];
            if (rc == EPERM) {
                msg = [msg stringByAppendingString:
                       @"\n  沙盒不让起进程：这个包要装成越狱 App 形态（/var/jb/Applications + platform-application）"];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (onLine) onLine(msg);
                if (onDone) onDone(-1);
            });
            return;
        }

        char buf[8192];
        ssize_t n = 0;
        NSMutableString *acc = [NSMutableString string];
        while ((n = read(fds[0], buf, sizeof(buf))) > 0) {
            NSString *chunk = [[NSString alloc] initWithBytes:buf
                                                      length:(NSUInteger)n
                                                    encoding:NSUTF8StringEncoding];
            if (!chunk) {
                chunk = [[NSString alloc] initWithBytes:buf
                                                length:(NSUInteger)n
                                              encoding:NSISOLatin1StringEncoding];
            }
            if (!chunk) continue;
            [acc appendString:chunk];
            while (YES) {
                NSRange r = [acc rangeOfString:@"\n"];
                if (r.location == NSNotFound) break;
                NSString *line = [acc substringToIndex:r.location];
                [acc deleteCharactersInRange:NSMakeRange(0, r.location + 1)];
                dispatch_async(dispatch_get_main_queue(), ^{ if (onLine) onLine(line); });
            }
        }
        close(fds[0]);
        if (acc.length) {
            NSString *last = [acc copy];
            dispatch_async(dispatch_get_main_queue(), ^{ if (onLine) onLine(last); });
        }

        int st = 0;
        waitpid(pid, &st, 0);
        int code = WIFEXITED(st) ? WEXITSTATUS(st) : -1;
        dispatch_async(dispatch_get_main_queue(), ^{ if (onDone) onDone(code); });
    });
}

// 不过 shell 直接 exec：argv 自己拼，输出照样逐行回调
+ (void)runExec:(NSString *)exe
           args:(NSArray<NSString *> *)args
            env:(NSDictionary<NSString *, NSString *> *)extraEnv
          title:(NSString *)title
         onLine:(XCLineBlock)onLine
         onDone:(XCDoneBlock)onDone {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (!exe.length || access(exe.fileSystemRepresentation, X_OK) != 0) {
            NSString *msg = [NSString stringWithFormat:@"✗ 起不了 %@（不存在或不可执行）", exe ?: @"?"];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (onLine) onLine(msg);
                if (onDone) onDone(-1);
            });
            return;
        }

        int fds[2];
        if (pipe(fds) != 0) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (onDone) onDone(-1); });
            return;
        }
        posix_spawn_file_actions_t fa;
        posix_spawn_file_actions_init(&fa);
        posix_spawn_file_actions_adddup2(&fa, fds[1], STDOUT_FILENO);
        posix_spawn_file_actions_adddup2(&fa, fds[1], STDERR_FILENO);
        posix_spawn_file_actions_addclose(&fa, fds[0]);
        posix_spawn_file_actions_addclose(&fa, fds[1]);

        NSMutableDictionary<NSString *, NSString *> *envd = [NSMutableDictionary dictionary];
        for (char **p = environ; p && *p; p++) {
            NSString *kv = [NSString stringWithUTF8String:*p];
            if (!kv) continue;
            NSRange r = [kv rangeOfString:@"="];
            if (r.location == NSNotFound) continue;
            envd[[kv substringToIndex:r.location]] = [kv substringFromIndex:r.location + 1];
        }
        if (extraEnv) [envd addEntriesFromDictionary:extraEnv];

        char **envp = calloc(envd.count + 1, sizeof(char *));
        NSUInteger ei = 0;
        for (NSString *k in envd) {
            NSString *kv = [NSString stringWithFormat:@"%@=%@", k, envd[k]];
            envp[ei++] = strdup(kv.UTF8String);
        }
        envp[ei] = NULL;

        NSMutableArray<NSString *> *av = [NSMutableArray array];
        [av addObject:(exe.lastPathComponent ?: exe)];
        [av addObjectsFromArray:(args ?: @[])];
        char **argv = calloc(av.count + 1, sizeof(char *));
        for (NSUInteger i = 0; i < av.count; i++) argv[i] = strdup(av[i].UTF8String);
        argv[av.count] = NULL;

        if (onLine) {
            NSString *t = [NSString stringWithFormat:@"$ %@ %@", exe,
                           [(args ?: @[]) componentsJoinedByString:@" "]];
            dispatch_async(dispatch_get_main_queue(), ^{ if (onLine) onLine(t); });
        }

        pid_t pid = 0;
        int rc = posix_spawn(&pid, exe.fileSystemRepresentation, &fa, NULL, argv, envp);
        posix_spawn_file_actions_destroy(&fa);
        for (NSUInteger i = 0; i <= av.count; i++) free(argv[i]);
        free(argv);
        for (NSUInteger i = 0; i < ei; i++) free(envp[i]);
        free(envp);
        close(fds[1]);

        if (rc != 0) {
            close(fds[0]);
            NSString *msg = [NSString stringWithFormat:@"✗ 无法启动 %@: %s（rc=%d）",
                             exe, strerror(rc), rc];
            if (rc == EPERM) {
                msg = [msg stringByAppendingString:
                       @"\n  沙盒不让起进程：要么装成 /var/jb/Applications 形态，要么用 xcp-serve 起守护进程"];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (onLine) onLine(msg);
                if (onDone) onDone(-1);
            });
            return;
        }

        char buf[8192];
        ssize_t n = 0;
        NSMutableString *acc = [NSMutableString string];
        while ((n = read(fds[0], buf, sizeof(buf))) > 0) {
            NSString *chunk = [[NSString alloc] initWithBytes:buf length:(NSUInteger)n
                                                     encoding:NSUTF8StringEncoding];
            if (!chunk) {
                chunk = [[NSString alloc] initWithBytes:buf length:(NSUInteger)n
                                               encoding:NSISOLatin1StringEncoding];
            }
            if (!chunk) continue;
            [acc appendString:chunk];
            while (YES) {
                NSRange r = [acc rangeOfString:@"\n"];
                if (r.location == NSNotFound) break;
                NSString *line = [acc substringToIndex:r.location];
                [acc deleteCharactersInRange:NSMakeRange(0, r.location + 1)];
                dispatch_async(dispatch_get_main_queue(), ^{ if (onLine) onLine(line); });
            }
        }
        close(fds[0]);
        if (acc.length) {
            NSString *last = [acc copy];
            dispatch_async(dispatch_get_main_queue(), ^{ if (onLine) onLine(last); });
        }

        int st = 0;
        waitpid(pid, &st, 0);
        int code = WIFEXITED(st) ? WEXITSTATUS(st) : -1;
        dispatch_async(dispatch_get_main_queue(), ^{ if (onDone) onDone(code); });
    });
}

@end

// ---------------------------------------------------------------------------
// 行号栏
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// xcpd 客户端：App 起不了进程时（TrollStore 沙盒装法）走本地 HTTP，
// 真正的编译在守护进程里做（报告 4.4：特权不能待在 App 里）
// ---------------------------------------------------------------------------
@interface XCXcpdStream : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSMutableString *buf;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, copy) void (^onLine)(NSString *line);
@property (nonatomic, copy) void (^onDone)(int code);
@property (nonatomic, assign) BOOL finished;
@end

@implementation XCXcpdStream

- (instancetype)init {
    if ((self = [super init])) { _buf = [NSMutableString string]; }
    return self;
}

- (void)URLSession:(NSURLSession *)session
              dataTask:(NSURLSessionDataTask *)task
    didReceiveData:(NSData *)data {
    NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!s.length) return;
    [self.buf appendString:s];

    while (YES) {
        NSRange r = [self.buf rangeOfString:@"\n\n"];
        if (r.location == NSNotFound) break;
        NSString *ev = [self.buf substringToIndex:r.location];
        [self.buf deleteCharactersInRange:NSMakeRange(0, r.location + r.length)];
        for (NSString *raw in [ev componentsSeparatedByString:@"\n"]) {
            if (![raw hasPrefix:@"data:"]) continue;
            NSString *json = [[raw substringFromIndex:5]
                              stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            NSData *d = [json dataUsingEncoding:NSUTF8StringEncoding];
            id o = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
            if (![o isKindOfClass:[NSDictionary class]]) continue;
            NSString *t = ((NSDictionary *)o)[@"type"];
            if ([t isEqualToString:@"line"]) {
                NSString *ln = ((NSDictionary *)o)[@"line"];
                if (ln) dispatch_async(dispatch_get_main_queue(), ^{ if (self.onLine) self.onLine(ln); });
            } else if ([t isEqualToString:@"done"]) {
                int code = [((NSDictionary *)o)[@"code"] intValue];
                if (self.finished) return;
                self.finished = YES;
                dispatch_async(dispatch_get_main_queue(), ^{ if (self.onDone) self.onDone(code); });
                [session invalidateAndCancel];
                return;
            }
        }
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
        didCompleteWithError:(NSError *)error {
    if (self.finished) return;
    self.finished = YES;
    int code = error ? -1 : 0;
    dispatch_async(dispatch_get_main_queue(), ^{ if (self.onDone) self.onDone(code); });
}

@end

@interface XCXcpd : NSObject
+ (NSString *)base;
+ (NSDictionary *)probe:(NSTimeInterval)timeout;      // 连不上返回 nil
+ (NSDictionary *)getJSON:(NSString *)path timeout:(NSTimeInterval)timeout;
+ (void)buildDir:(NSString *)dir
           route:(NSString *)route
         install:(BOOL)install
          onLine:(void (^)(NSString *line))onLine
          onDone:(void (^)(int code))onDone;
@end

@implementation XCXcpd

+ (NSString *)base { return @"http://127.0.0.1:8231"; }

+ (NSDictionary *)getJSON:(NSString *)path timeout:(NSTimeInterval)timeout {
    NSURL *u = [NSURL URLWithString:[self.base stringByAppendingString:path]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u];
    req.timeoutInterval = timeout;
    req.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;

    __block NSDictionary *out = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            if (data.length && !err) {
                id o = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
                if ([o isKindOfClass:[NSDictionary class]]) out = o;
            }
            dispatch_semaphore_signal(sem);
        }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW,
                                               (int64_t)((timeout + 0.5) * NSEC_PER_SEC)));
    return out;
}

+ (NSDictionary *)probe:(NSTimeInterval)timeout {
    NSURL *u = [NSURL URLWithString:[self.base stringByAppendingString:@"/api/status"]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u];
    req.timeoutInterval = timeout;
    req.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;

    __block NSDictionary *out = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            if (data.length && !err) {
                id o = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
                if ([o isKindOfClass:[NSDictionary class]] && [((NSDictionary *)o)[@"ok"] boolValue]) {
                    out = o;
                }
            }
            dispatch_semaphore_signal(sem);
        }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW,
                                               (int64_t)((timeout + 0.5) * NSEC_PER_SEC)));
    return out;
}

+ (void)buildDir:(NSString *)dir
           route:(NSString *)route
         install:(BOOL)install
          onLine:(void (^)(NSString *line))onLine
          onDone:(void (^)(int code))onDone {
    NSDictionary *body = @{@"dir" : (dir ?: @""),
                           @"route" : (route ?: @"auto"),
                           @"sdk" : (gXCDaemonSdk ?: @""),
                           @"install" : @(install)};
    NSData *bd = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    NSURL *u = [NSURL URLWithString:[self.base stringByAppendingString:@"/api/build"]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u];
    req.HTTPMethod = @"POST";
    req.HTTPBody = bd;
    req.timeoutInterval = 15;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];

    [[[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            id o = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
            NSString *jid = [o isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)o)[@"id"] : nil;
            if (!jid.length) {
                NSString *msg = err.localizedDescription ?: @"守护进程没给 id";
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (onLine) onLine([NSString stringWithFormat:@"✗ %@", msg]);
                    if (onDone) onDone(-1);
                });
                return;
            }
            [self stream:jid onLine:onLine onDone:onDone];
        }] resume];
}

+ (void)stream:(NSString *)jid
        onLine:(void (^)(NSString *line))onLine
        onDone:(void (^)(int code))onDone {
    NSString *u = [NSString stringWithFormat:@"%@/api/log?id=%@", [self base], jid];
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
    cfg.timeoutIntervalForRequest = 900;
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    XCXcpdStream *del = [[XCXcpdStream alloc] init];
    del.onLine = onLine;
    del.onDone = onDone;
    NSURLSession *s = [NSURLSession sessionWithConfiguration:cfg delegate:del delegateQueue:nil];
    del.session = s;
    [[s dataTaskWithURL:[NSURL URLWithString:u]] resume];
}

@end

@interface XCGutterView : UIView
@property (nonatomic, weak) UITextView *textView;
@property (nonatomic) NSInteger currentLine;
@property (nonatomic) CGFloat numberWidth;
- (NSInteger)lineAtY:(CGFloat)y;
- (NSInteger)lineAtOffset:(NSUInteger)offset;
@property (nonatomic, copy) NSDictionary<NSNumber *, UIColor *> *markers;
@property (nonatomic, copy) NSArray<NSNumber *> *lineStarts;
@end

@implementation XCGutterView

// TextKit 和 selectedRange 都使用 UTF-16 偏移。仅在源码变化后重建索引。
- (NSInteger)lineAtOffset:(NSUInteger)offset {
    if (!self.lineStarts) {
        NSString *text = self.textView.textStorage.string;
        NSMutableArray *starts = [NSMutableArray arrayWithObject:@0];
        for (NSUInteger i = 0; i < text.length; ++i) {
            if ([text characterAtIndex:i] == 10) [starts addObject:@(i + 1)];
        }
        self.lineStarts = starts;
    }
    NSArray<NSNumber *> *starts = self.lineStarts;
    NSUInteger lo = 0, hi = starts.count;
    while (lo < hi) {
        NSUInteger mid = lo + (hi - lo) / 2;
        if (starts[mid].unsignedIntegerValue <= offset) lo = mid + 1;
        else hi = mid;
    }
    return (NSInteger)lo;
}

// 单一背景层：代码区由上方透明的 UITextView 接收触摸，左边保留行号点击区。
- (BOOL)pointInside:(CGPoint)p withEvent:(UIEvent *)event {
    return p.x < self.numberWidth && [super pointInside:p withEvent:event];
}

- (void)visitFragments:(void (^)(NSInteger, CGRect, BOOL, BOOL *))visit {
    UITextView *tv = self.textView;
    NSLayoutManager *lm = tv.layoutManager;
    NSTextContainer *tc = tv.textContainer;
    if (!lm || !tc || !tv.bounds.size.height) return;
    CGFloat dy = tv.textContainerInset.top - tv.contentOffset.y;
    CGRect visible = CGRectMake(0, -dy, tc.size.width, tv.bounds.size.height);
    NSRange glyphs = [lm glyphRangeForBoundingRect:visible inTextContainer:tc];
    __block BOOL done = NO;
    if (glyphs.length) [lm enumerateLineFragmentsForGlyphRange:glyphs usingBlock:^(CGRect frag, CGRect used,
            NSTextContainer *container, NSRange range, BOOL *stop) {
        if (!range.length) return;
        frag.origin.y += dy;
        if (CGRectGetMaxY(frag) <= 0 || frag.origin.y >= self.bounds.size.height) return;
        NSUInteger offset = [lm characterIndexForGlyphAtIndex:range.location];
        NSInteger line = [self lineAtOffset:offset];
        visit(line, frag, self.lineStarts[line - 1].unsignedIntegerValue == offset, &done);
        if (done) *stop = YES;
    }];
    if (done) return;
    NSString *text = tv.textStorage.string;
    if (!text.length || [text characterAtIndex:text.length - 1] == 10) {
        CGRect extra = lm.extraLineFragmentRect;
        if (!text.length && CGRectIsEmpty(extra)) extra = CGRectMake(0, 0, self.numberWidth, tv.font.lineHeight);
        extra.origin.y += dy;
        if (extra.size.height > 0) visit([self lineAtOffset:text.length], extra, YES, &done);
    }
}

- (NSInteger)lineAtY:(CGFloat)y {
    __block NSInteger found = 0;
    [self visitFragments:^(NSInteger line, CGRect frag, BOOL first, BOOL *stop) {
        if (y >= frag.origin.y && y < CGRectGetMaxY(frag)) { found = line; *stop = YES; }
    }];
    return found;
}

- (void)drawRect:(CGRect)rect {
    CGFloat width = self.numberWidth;
    UIFont *regular = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightRegular];
    UIFont *bold = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightSemibold];
    [self visitFragments:^(NSInteger line, CGRect frag, BOOL first, BOOL *stop) {
        CGFloat y = frag.origin.y, h = frag.size.height;
        BOOL current = line == self.currentLine;
        if (current) {
            [[XCAccent() colorWithAlphaComponent:0.11] setFill];
            UIRectFillUsingBlendMode(CGRectMake(0, y, self.bounds.size.width, h), kCGBlendModeNormal);
        }
        if (!first) return;
        UIColor *marker = self.markers[@(line)];
        if (marker) {
            [marker setFill];
            CGFloat mid = y + h * 0.5;
            if ([marker isEqual:XCWarn()]) {
                UIBezierPath *triangle = [UIBezierPath bezierPath];
                [triangle moveToPoint:CGPointMake(6, mid - 4)];
                [triangle addLineToPoint:CGPointMake(10, mid + 3)];
                [triangle addLineToPoint:CGPointMake(2, mid + 3)];
                [triangle closePath];
                [triangle fill];
            } else {
                [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(3, mid - 3, 6, 6)] fill];
            }
        }
        NSDictionary *attrs = @{NSFontAttributeName: current ? bold : regular,
                                NSForegroundColorAttributeName: marker ?: (current ? XCText() : XCDim())};
        NSString *s = [NSString stringWithFormat:@"%ld", (long)line];
        CGSize size = [s sizeWithAttributes:attrs];
        if (size.width > width - 16) {
            attrs = @{NSFontAttributeName: [regular fontWithSize:MAX(6, 10.5 * (width - 16) / size.width)],
                      NSForegroundColorAttributeName: attrs[NSForegroundColorAttributeName]};
            size = [s sizeWithAttributes:attrs];
        }
        [s drawAtPoint:CGPointMake(width - 5 - size.width, y + (h - size.height) / 2) withAttributes:attrs];
    }];
}

@end

// ---------------------------------------------------------------------------
static NSString *XCPickedSDK(void) {
    NSString *v = [[NSUserDefaults standardUserDefaults] stringForKey:@"XCPadSDK"];
    if (v.length) return v;
    v = [(XCReadText(@"/var/jb/opt/xcpad/sdk.choice") ?: @"")
         stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return v.length ? v : nil;
}

// ---------------------------------------------------------------------------
// 自绘弹窗（XCSheetController）
//   系统 UIAlertController 弹出来是浅色圆角 + 系统字体，跟 Xcode 暗色壳子打架，
//   所以从 v0.21 起全部自己画：暗面板 / 发丝分隔 / 蓝色主按钮 / 同款等宽字。
// ---------------------------------------------------------------------------
typedef void (^XCSheetPick)(NSInteger index);
typedef void (^XCSheetDone)(NSString *text);

@interface XCSheetController : UIViewController <UITextFieldDelegate>
@property (nonatomic, copy) NSString *headTitle;
@property (nonatomic, copy) NSString *headMsg;
@property (nonatomic, copy) NSArray<NSString *> *items;
@property (nonatomic, copy) NSString *okTitle;
@property (nonatomic, copy) NSString *placeholder;
@property (nonatomic, copy) NSString *textValue;
@property (nonatomic, copy) XCSheetPick onPick;
@property (nonatomic, copy) XCSheetDone onText;
@property (nonatomic, assign) BOOL progressMode;
@property (nonatomic, strong) UIView *panel;
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UITextField *field;
@property (nonatomic, strong) UILabel *progLbl;
@property (nonatomic, strong) UIProgressView *progBar;
@property (nonatomic, strong) NSMutableArray<UIView *> *rows;
@property (nonatomic, assign) CGFloat panelW;
@property (nonatomic, assign) CGFloat panelH;
@property (nonatomic, assign) BOOL closing;
@property (nonatomic) BOOL multilineRows;
- (void)dismissSoft;
- (void)setProgress:(double)p text:(NSString *)t;
@end

@implementation XCSheetController

- (instancetype)init {
    self = [super init];
    if (self) {
        _rows = [NSMutableArray array];
        self.modalPresentationStyle = UIModalPresentationOverFullScreen;
        self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];

    UIView *dim = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    dim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.52];
    dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    dim.tag = 9001;
    [self.view addSubview:dim];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                        action:@selector(onDimTap)];
    [dim addGestureRecognizer:tap];

    self.panel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.panel.backgroundColor = XCNavHead();
    self.panel.layer.cornerRadius = 14;
    self.panel.layer.borderWidth = 0.5;
    self.panel.layer.borderColor = XCLine().CGColor;
    self.panel.clipsToBounds = YES;
    [self.view addSubview:self.panel];

    if (self.headTitle.length) {
        UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
        t.text = self.headTitle;
        t.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        t.textColor = XCText();
        t.tag = 9002;
        [self.panel addSubview:t];
    }
    if (self.headMsg.length) {
        UILabel *m = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
        m.text = self.headMsg;
        m.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
        m.textColor = XCDim();
        m.numberOfLines = 0;
        m.tag = 9003;
        [self.panel addSubview:m];
    }

    if (self.items.count) {
        self.scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
        self.scroll.showsVerticalScrollIndicator = YES;
        self.scroll.tag = 9004;
        [self.panel addSubview:self.scroll];
        for (NSUInteger i = 0; i < self.items.count; i++) {
            UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
            b.tag = (NSInteger)i;
            b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
            b.titleEdgeInsets = UIEdgeInsetsMake(0, 14, 0, 14);
            b.titleLabel.font = [UIFont monospacedSystemFontOfSize:12.5 weight:UIFontWeightRegular];
            if (self.multilineRows) {
                b.titleLabel.numberOfLines = 0;
                b.titleLabel.lineBreakMode = NSLineBreakByCharWrapping;
                b.titleEdgeInsets = UIEdgeInsetsZero;
                b.contentEdgeInsets = UIEdgeInsetsMake(8, 14, 8, 14);
            }
            [b setTitle:self.items[i] forState:UIControlStateNormal];
            [b setTitleColor:XCText() forState:UIControlStateNormal];
            [b setTitleColor:XCAccent() forState:UIControlStateHighlighted];
            [b addTarget:self action:@selector(onRow:) forControlEvents:UIControlEventTouchUpInside];
            [self.scroll addSubview:b];
            [self.rows addObject:b];
        }
    }

    if (self.placeholder) {
        self.field = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
        self.field.placeholder = self.placeholder;
        self.field.text = self.textValue;
        self.field.font = [UIFont monospacedSystemFontOfSize:13.5 weight:UIFontWeightRegular];
        self.field.textColor = XCText();
        self.field.backgroundColor = XCBg();
        self.field.layer.cornerRadius = 7;
        self.field.layer.borderWidth = 0.5;
        self.field.layer.borderColor = XCLine().CGColor;
        self.field.autocorrectionType = UITextAutocorrectionTypeNo;
        self.field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        self.field.spellCheckingType = UITextSpellCheckingTypeNo;
        self.field.returnKeyType = UIReturnKeyDone;
        self.field.delegate = self;
        UIView *pad = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 36)];
        self.field.leftView = pad;
        self.field.leftViewMode = UITextFieldViewModeAlways;
        self.field.tag = 9005;
        [self.panel addSubview:self.field];
    }

    if (self.progressMode) {
        self.progLbl = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
        self.progLbl.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightRegular];
        self.progLbl.textColor = XCDim();
        self.progLbl.text = @"准备中…";
        self.progLbl.tag = 9006;
        [self.panel addSubview:self.progLbl];

        self.progBar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        self.progBar.progressTintColor = XCAccent();
        self.progBar.trackTintColor = XCBar();
        self.progBar.tag = 9007;
        [self.panel addSubview:self.progBar];
    } else if (self.okTitle.length || self.items.count || self.field) {
        UIButton *cancel = [UIButton buttonWithType:UIButtonTypeCustom];
        cancel.tag = 9101;
        [cancel setTitle:@"取消" forState:UIControlStateNormal];
        [cancel setTitleColor:XCText() forState:UIControlStateNormal];
        cancel.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        cancel.backgroundColor = XCBar2();
        cancel.layer.cornerRadius = 7;
        [cancel addTarget:self action:@selector(onCancel) forControlEvents:UIControlEventTouchUpInside];
        [self.panel addSubview:cancel];

        if (self.okTitle.length) {
            UIButton *ok = [UIButton buttonWithType:UIButtonTypeCustom];
            ok.tag = 9102;
            [ok setTitle:self.okTitle forState:UIControlStateNormal];
            [ok setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
            ok.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
            ok.backgroundColor = XCAccent();
            ok.layer.cornerRadius = 7;
            [ok addTarget:self action:@selector(onOK) forControlEvents:UIControlEventTouchUpInside];
            [self.panel addSubview:ok];
        }
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (self.field && !self.progressMode) [self.field becomeFirstResponder];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect vb = self.view.bounds;
    UIView *dim = [self.view viewWithTag:9001];
    dim.frame = vb;

    CGFloat pad = 18.0;
    CGFloat w = MIN(520.0, vb.size.width - 48.0);
    if (w < 240.0) w = vb.size.width - 32.0;
    CGFloat innerW = w - pad * 2;

    UILabel *title = (UILabel *)[self.panel viewWithTag:9002];
    UILabel *msg = (UILabel *)[self.panel viewWithTag:9003];
    CGFloat msgH = 0;
    if (msg.text.length) {
        CGSize sz = [msg sizeThatFits:CGSizeMake(innerW, 400)];
        msgH = ceil(sz.height);
    }
    CGFloat rowsH = 0;
    CGFloat contentH = 0;
    for (UIView *row in self.rows) {
        CGFloat height = 40;
        if (self.multilineRows) {
            UILabel *label = ((UIButton *)row).titleLabel;
            height = MAX(44, ceil([label sizeThatFits:CGSizeMake(w - 28, CGFLOAT_MAX)].height) + 16);
        }
        row.frame = CGRectMake(0, contentH, w, height);
        contentH += height;
    }
    rowsH = MIN(contentH, vb.size.height * 0.50);
    CGFloat fieldH = self.field ? 40.0 : 0;
    CGFloat progH = self.progressMode ? 52.0 : 0;
    CGFloat btnH = self.progressMode ? 0.0 : 42.0;

    CGFloat h = pad;
    if (title) h += 22;
    if (msgH > 0) h += msgH + 8;
    if (rowsH > 0) h += rowsH + 10;
    if (fieldH > 0) h += fieldH + 10;
    if (progH > 0) h += progH;
    if (btnH > 0) h += btnH;
    h += pad;

    self.panelW = w;
    self.panelH = h;
    self.panel.frame = CGRectMake(floor((vb.size.width - w) / 2.0),
                                  floor((vb.size.height - h) / 2.0), w, h);

    CGFloat y = pad;
    if (title) { title.frame = CGRectMake(pad, y, innerW, 22); y += 22; }
    if (msgH > 0) { msg.frame = CGRectMake(pad, y, innerW, msgH); y += msgH + 8; }
    if (rowsH > 0) {
        self.scroll.frame = CGRectMake(0, y, w, rowsH);
        self.scroll.contentSize = CGSizeMake(w, contentH);
        for (NSUInteger i = 0; i < self.rows.count; i++) {
            UIView *r = self.rows[i];

            if (i > 0) {
                UIView *line = [r viewWithTag:9300 + (NSInteger)i];
                if (!line) {
                    line = XCHairline(XCLine());
                    line.tag = 9300 + (NSInteger)i;
                    [r addSubview:line];
                }
                line.frame = CGRectMake(14, 0, w - 14, 0.5);
            }
        }
        y += rowsH + 10;
    }
    if (self.field) { self.field.frame = CGRectMake(pad, y, innerW, 40); y += fieldH + 10; }
    if (self.progressMode) {
        self.progLbl.frame = CGRectMake(pad, y, innerW, 18);
        self.progBar.frame = CGRectMake(pad, y + 26, innerW, 4);
    } else if (btnH > 0) {
        UIButton *cancel = (UIButton *)[self.panel viewWithTag:9101];
        UIButton *ok = (UIButton *)[self.panel viewWithTag:9102];
        if (ok) {
            CGFloat half = (innerW - 10) / 2.0;
            cancel.frame = CGRectMake(pad, y, half, btnH);
            ok.frame = CGRectMake(pad + half + 10, y, half, btnH);
        } else if (cancel) {
            cancel.frame = CGRectMake(pad, y, innerW, btnH);
        }
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.panel.alpha = 0.0;
    self.panel.transform = XCScaleT(0.94);
    [UIView animateWithDuration:0.16 animations:^{
        self.panel.alpha = 1.0;
        self.panel.transform = XCIdentityT();
    }];
}

- (void)onDimTap {
    if (self.progressMode) return;
    [self dismissSoft];
}

- (void)onCancel { [self dismissSoft]; }

- (void)onOK {
    if (self.field && self.onText) {
        NSString *t = self.field.text ?: @"";
        XCSheetDone cb = self.onText;
        [self dismissSoft];
        if (cb) cb(t);
        return;
    }
    [self dismissSoft];
}

- (void)onRow:(UIButton *)b {
    if (!self.items.count) return;
    NSInteger i = b.tag;
    if (i < 0 || (NSUInteger)i >= self.items.count) return;
    XCSheetPick cb = self.onPick;
    [self dismissSoft];
    if (cb) cb(i);
}

- (void)dismissSoft {
    if (self.closing) return;
    self.closing = YES;
    [self.view endEditing:YES];
    [UIView animateWithDuration:0.13 animations:^{
        self.panel.alpha = 0.0;
        self.panel.transform = XCScaleT(0.97);
        UIView *dim = [self.view viewWithTag:9001];
        dim.alpha = 0.0;
    } completion:^(BOOL f) {
        [self dismissViewControllerAnimated:NO completion:nil];
    }];
}

- (void)setProgress:(double)p text:(NSString *)t {
    if (!self.progressMode) return;
    if (t.length) self.progLbl.text = t;
    self.progBar.progress = (float)MAX(0.0, MIN(1.0, p));
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [self onOK];
    return YES;
}

@end

static void XCPresentSheet(UIViewController *host, XCSheetController *s, NSInteger tries) {
    if (!host || !s) return;
    if (host.presentedViewController || host.isBeingDismissed) {
        if (tries > 60) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.04 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ XCPresentSheet(host, s, tries + 1); });
        return;
    }
    [host presentViewController:s animated:NO completion:nil];
}

static XCSheetController *XCShowSheet(UIViewController *host, NSString *t, NSString *m,
                                      NSArray<NSString *> *items, NSString *ok,
                                      NSString *ph, NSString *val,
                                      XCSheetPick pick, XCSheetDone done) {
    XCSheetController *s = [[XCSheetController alloc] init];
    s.headTitle = t;
    s.headMsg = m;
    s.items = items;
    s.okTitle = ok;
    s.placeholder = ph;
    s.textValue = val;
    s.onPick = pick;
    s.onText = done;
    if (host) {
        [s loadViewIfNeeded];
        XCPresentSheet(host, s, 0);
    }
    return s;
}

// ---------------------------------------------------------------------------
// SDK 多版本：目录里没有的，直接在 App 里下（zip → zlib 解），落到 sdks/
// ---------------------------------------------------------------------------
static NSArray *XCSDKCatalog(void) {
    return @[
        @{@"ver" : @"iPhoneOS17.5", @"mb" : @39,
          @"url" : @"https://github.com/xybp888/iOS-SDKs/releases/download/iOS17.5-SDKs/iPhoneOS17.5.sdk.zip"},
        @{@"ver" : @"iPhoneOS17.0", @"mb" : @40,
          @"url" : @"https://github.com/xybp888/iOS-SDKs/releases/download/iOS17.0-SDKs/iPhoneOS17.0.sdk.zip"},
        @{@"ver" : @"iPhoneOS16.4", @"mb" : @234,
          @"url" : @"https://github.com/xybp888/iOS-SDKs/releases/download/iOS14.0-iOS16.4SDKs/iPhoneOS14.0-iOS16.4SDKs.zip"},
    ];
}

static NSString *XCSDKsDir(void) {
    NSString *r = XCRootDir.length ? XCRootDir : NSTemporaryDirectory();
    return [r stringByAppendingPathComponent:@"sdks"];
}

static NSString *XCSDKExisting(NSString *ver) {
    for (NSString *n in XCList(XCSDKsDir())) {
        if ([n hasSuffix:@".sdk"] && [n rangeOfString:ver].location != NSNotFound) {
            return [XCSDKsDir() stringByAppendingPathComponent:n];
        }
    }
    return nil;
}

static NSUInteger XCU16(const uint8_t *p) { return (NSUInteger)p[0] | ((NSUInteger)p[1] << 8); }
static uint32_t XCU32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

// 只认 stored / deflate（GitHub Release 的 zip 就是这两种），不引第三方库
static BOOL XCUnzipTo(NSString *zipPath, NSString *dest, NSError **err) {
    NSData *d = [NSData dataWithContentsOfFile:zipPath options:NSDataReadingMappedIfSafe error:err];
    if (!d) return NO;
    const uint8_t *b = d.bytes;
    NSUInteger n = d.length;
    if (n < 22) {
        if (err) *err = [NSError errorWithDomain:@"xcunzip" code:1
                                        userInfo:@{NSLocalizedDescriptionKey : @"zip 太小"}];
        return NO;
    }
    NSInteger eocd = -1;
    NSUInteger scan = MIN(n, (NSUInteger)66000);
    for (NSUInteger i = 0; i + 22 <= scan; i++) {
        NSUInteger off = n - 22 - i;
        if (XCU32(b + off) == 0x06054b50) { eocd = (NSInteger)off; break; }
    }
    if (eocd < 0) {
        if (err) *err = [NSError errorWithDomain:@"xcunzip" code:2
                                        userInfo:@{NSLocalizedDescriptionKey : @"找不到 zip 目录尾"}];
        return NO;
    }
    uint16_t cnt = (uint16_t)XCU16(b + eocd + 10);
    uint32_t cdOff = XCU32(b + eocd + 16);
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:dest withIntermediateDirectories:YES attributes:nil error:NULL];

    uint32_t p = cdOff;
    NSUInteger written = 0;
    for (uint16_t k = 0; k < cnt; k++) {
        if ((NSUInteger)p + 46 > n || XCU32(b + p) != 0x02014b50) break;
        uint16_t method = (uint16_t)XCU16(b + p + 10);
        uint32_t csize = XCU32(b + p + 20);
        uint16_t nlen = (uint16_t)XCU16(b + p + 28);
        uint16_t elen = (uint16_t)XCU16(b + p + 30);
        uint16_t clen = (uint16_t)XCU16(b + p + 32);
        uint32_t lho = XCU32(b + p + 42);
        if ((NSUInteger)p + 46 + nlen > n) break;
        NSString *name = [[NSString alloc] initWithBytes:(b + p + 46)
                                                  length:nlen
                                                encoding:NSUTF8StringEncoding];
        p += 46 + nlen + elen + clen;
        if (!name.length) continue;
        if ([name rangeOfString:@".."].location != NSNotFound || [name hasPrefix:@"/"]) continue;
        NSString *full = [dest stringByAppendingPathComponent:name];
        if ([name hasSuffix:@"/"]) {
            [fm createDirectoryAtPath:full withIntermediateDirectories:YES attributes:nil error:NULL];
            continue;
        }
        if ((NSUInteger)lho + 30 > n) continue;
        uint16_t lnlen = (uint16_t)XCU16(b + lho + 26);
        uint16_t lelen = (uint16_t)XCU16(b + lho + 28);
        NSUInteger dstart = (NSUInteger)lho + 30 + lnlen + lelen;
        if (dstart + csize > n) continue;
        [fm createDirectoryAtPath:[full stringByDeletingLastPathComponent]
      withIntermediateDirectories:YES
                       attributes:nil
                            error:NULL];
        if (method == 0) {
            [[NSData dataWithBytes:(b + dstart) length:csize] writeToFile:full atomically:YES];
            written++;
        } else if (method == 8) {
            z_stream zs;
            memset(&zs, 0, sizeof(zs));
            if (inflateInit2(&zs, -15) != Z_OK) continue;
            zs.next_in = (Bytef *)(b + dstart);
            zs.avail_in = csize;
            NSMutableData *out = [NSMutableData dataWithCapacity:(NSUInteger)csize * 3 + 4096];
            uint8_t buf[65536];
            int rc = Z_OK;
            while (rc == Z_OK) {
                zs.next_out = buf;
                zs.avail_out = (uInt)sizeof(buf);
                rc = inflate(&zs, Z_NO_FLUSH);
                if (rc != Z_OK && rc != Z_STREAM_END) break;
                NSUInteger got = sizeof(buf) - zs.avail_out;
                if (got) [out appendBytes:buf length:got];
                if (rc == Z_STREAM_END) break;
                if (zs.avail_in == 0 && got == 0) break;
            }
            inflateEnd(&zs);
            if (rc != Z_STREAM_END && rc != Z_OK) continue;
            [out writeToFile:full atomically:YES];
            written++;
        }
    }
    if (!written) {
        if (err) *err = [NSError errorWithDomain:@"xcunzip" code:3
                                        userInfo:@{NSLocalizedDescriptionKey : @"zip 里没解出文件"}];
        return NO;
    }
    return YES;
}

@interface XCZipFetcher : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic, copy) void (^onProgress)(double frac, long long got, long long total);
@property (nonatomic, copy) void (^onDone)(NSString *zipPath, NSError *err);
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, copy) NSString *donePath;
@property (nonatomic, strong) NSError *doneErr;
@end

@implementation XCZipFetcher

- (void)start:(NSURL *)url {
    if (!url) {
        if (self.onDone) self.onDone(nil, [NSError errorWithDomain:@"xcdl" code:2
                                                          userInfo:@{NSLocalizedDescriptionKey : @"地址不合法"}]);
        return;
    }
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
    cfg.timeoutIntervalForRequest = 30;
    cfg.timeoutIntervalForResource = 60 * 30;
    self.session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:nil];
    [[self.session downloadTaskWithURL:url] resume];
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)task
      didWriteData:(int64_t)bytesWritten
 totalBytesWritten:(int64_t)totalBytesWritten
totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    if (!self.onProgress) return;
    double f = totalBytesExpectedToWrite > 0
             ? (double)totalBytesWritten / (double)totalBytesExpectedToWrite : 0.0;
    self.onProgress(f, totalBytesWritten, totalBytesExpectedToWrite);
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)task
didFinishDownloadingToURL:(NSURL *)location {
    NSString *dst = [NSTemporaryDirectory() stringByAppendingPathComponent:
                     [NSString stringWithFormat:@"xcsdk_%@.zip", [[NSUUID UUID] UUIDString]]];
    NSError *e = nil;
    [[NSFileManager defaultManager] removeItemAtPath:dst error:NULL];
    if ([[NSFileManager defaultManager] moveItemAtPath:location.path toPath:dst error:&e]) {
        self.donePath = dst;
    } else {
        self.doneErr = e;
    }
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    [session finishTasksAndInvalidate];
    NSError *e = error ?: self.doneErr;
    if (!e && !self.donePath) {
        e = [NSError errorWithDomain:@"xcdl" code:1
                            userInfo:@{NSLocalizedDescriptionKey : @"下载完但没有临时文件"}];
    }
    if (self.onDone) self.onDone(self.donePath, e);
}

@end

static void XCStartSDKDownload(UIViewController *host, NSDictionary *e, void (^done)(NSString *path)) {
    NSString *ver = e[@"ver"] ?: @"SDK";
    NSString *url = e[@"url"] ?: @"";
    XCSheetController *panel = [[XCSheetController alloc] init];
    panel.headTitle = [NSString stringWithFormat:@"下载 %@", ver];
    panel.headMsg = @"下完自动解压、放进 sdks/，然后切过去";
    panel.progressMode = YES;
    [panel loadViewIfNeeded];
    XCPresentSheet(host, panel, 0);
    [panel setProgress:0 text:@"连接中…"];

    XCZipFetcher *f = [[XCZipFetcher alloc] init];
    f.onProgress = ^(double frac, long long got, long long total) {
        NSString *t = [NSString stringWithFormat:@"%.1f / %.1f MB   %d%%",
                       got / 1048576.0, total / 1048576.0, (int)(frac * 100)];
        dispatch_async(dispatch_get_main_queue(), ^{ [panel setProgress:frac text:t]; });
    };
    f.onDone = ^(NSString *zip, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!zip) {
                [panel setProgress:0 text:[NSString stringWithFormat:@"✗ %@",
                                           err.localizedDescription ?: @"下载失败"]];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.8 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ [panel dismissSoft]; });
                return;
            }
            [panel setProgress:1.0 text:@"解压中…"];
        });
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *tmp = [XCSDKsDir() stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"_unzip_%@", ver]];
            NSFileManager *fm = [NSFileManager defaultManager];
            [fm removeItemAtPath:tmp error:NULL];
            NSError *uz = nil;
            BOOL ok = XCUnzipTo(zip, tmp, &uz);
            [fm removeItemAtPath:zip error:NULL];
            NSString *picked = nil;
            if (ok) {
                NSMutableArray *found = [NSMutableArray array];
                NSMutableArray *walk = [NSMutableArray arrayWithObject:tmp];
                NSUInteger guard = 0;
                while (walk.count && guard < 400) {
                    NSString *dir = walk.firstObject;
                    [walk removeObjectAtIndex:0];
                    guard++;
                    for (NSString *n in XCList(dir)) {
                        NSString *full = [dir stringByAppendingPathComponent:n];
                        if (!XCIsDir(full)) continue;
                        if ([n hasSuffix:@".sdk"]) [found addObject:full];
                        else [walk addObject:full];
                    }
                }
                [found sortUsingSelector:@selector(localizedStandardCompare:)];
                if (found.count) {
                    NSString *srcPath = found.lastObject;
                    NSString *dst = [XCSDKsDir() stringByAppendingPathComponent:[srcPath lastPathComponent]];
                    [fm removeItemAtPath:dst error:NULL];
                    if ([fm moveItemAtPath:srcPath toPath:dst error:NULL]) picked = dst;
                }
            }
            [fm removeItemAtPath:tmp error:NULL];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (picked) {
                    [panel setProgress:1.0 text:[NSString stringWithFormat:@"✓ %@", [picked lastPathComponent]]];
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{
                        [panel dismissSoft];
                        if (done) done(picked);
                    });
                } else {
                    [panel setProgress:0 text:[NSString stringWithFormat:@"✗ 解压失败：%@",
                                               uz.localizedDescription ?: @"没找到 .sdk 目录"]];
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.2 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{ [panel dismissSoft]; });
                }
            });
        });
    };
    [f start:[NSURL URLWithString:url]];
}

static void XCShowSDKDownloads(UIViewController *host, void (^onChanged)(NSString *path)) {
    NSMutableArray *items = [NSMutableArray array];
    NSArray *cat = XCSDKCatalog();
    for (NSDictionary *e in cat) {
        NSString *ver = e[@"ver"];
        BOOL has = (XCSDKExisting(ver) != nil);
        [items addObject:[NSString stringWithFormat:@"%@   ·   %@ MB   %@",
                          ver, e[@"mb"], has ? @"已下载" : @"点一下开始下"]];
    }
    XCSheetPick pick = ^(NSInteger i) {
        if (i < 0 || (NSUInteger)i >= cat.count) return;
        XCStartSDKDownload(host, cat[(NSUInteger)i], onChanged);
    };
    XCShowSheet(host, @"下载 SDK", @"放在 XCPad/sdks/，下完直接切过去当当前 SDK",
                items, nil, nil, nil, pick, nil);
}

static void XCShowSDKPicker(UIViewController *host, void (^onChanged)(NSString *path)) {
    NSMutableArray *items = [NSMutableArray arrayWithObject:@"自动（设备内置优先）"];
    NSMutableArray *vals = [NSMutableArray arrayWithObject:@""];

    NSArray *builtin = @[@"/usr/share/SDKs/iPhoneOS.sdk",
                         @"/var/jb/usr/share/SDKs/iPhoneOS.sdk"];
    for (NSString *p in builtin) {
        if (XCIsDir(p)) {
            [items addObject:@"设备内置 iPhoneOS.sdk"];
            [vals addObject:p];
            break;
        }
    }
    for (NSString *n in XCList(XCSDKsDir())) {
        if ([n hasSuffix:@".sdk"]) {
            [items addObject:[NSString stringWithFormat:@"%@  （已下载）", n]];
            [vals addObject:[XCSDKsDir() stringByAppendingPathComponent:n]];
        }
    }
    [items addObject:@"＋ 下载其他版本…"];
    [vals addObject:@"__download__"];

    XCSheetPick pick = ^(NSInteger i) {
        if (i < 0 || (NSUInteger)i >= vals.count) return;
        NSString *v = vals[(NSUInteger)i];
        if ([v isEqualToString:@"__download__"]) {
            XCShowSDKDownloads(host, onChanged);
            return;
        }
        [[NSUserDefaults standardUserDefaults] setObject:(v ?: @"") forKey:@"XCPadSDK"];
        XCWriteText(@"/var/jb/opt/xcpad/sdk.choice", v.length ? v : @"");
        if (onChanged) onChanged(v);
    };
    XCShowSheet(host, @"换 SDK", @"选一个，下一次构建就用它", items, nil, nil, nil, pick, nil);
}


// 新建项目向导：照视频里 Xcode 的「Choose a template」→「Choose options」两页
// ---------------------------------------------------------------------------
// Xcode 文件头里的日期 / 标题栏里的时间
static NSString *XCStamp(void) {
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyy/MM/dd";
    return [df stringFromDate:[NSDate date]];
}

static NSString *XCClock(void) {
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm";
    return [df stringFromDate:[NSDate date]];
}

// iOS 16 上根本没有 /bin/sh；越狱机的 sh 全在 /var/jb 下面（dash / bash 提供的）
static NSString *XCShellCandidates(void) {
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
}

static NSString *XCShellPath(void) {
    static NSString *cached = nil;
    static BOOL probed = NO;
    if (probed) return cached;
    probed = YES;
    for (NSString *p in [XCShellCandidates() componentsSeparatedByString:@" "]) {
        if (!p.length) continue;
        if (access(p.fileSystemRepresentation, X_OK) == 0) {
            cached = p;
            break;
        }
    }
    return cached;
}


// 找工具：按目录顺序返回第一个可执行的（找不到返回 nil）
static NSString *XCFindTool(NSArray<NSString *> *names) {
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
}

// App 视角能看见什么（排错靠它区分"路径不对 vs 沙盒不让起进程 vs 缺工具"）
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
    [m appendFormat:@"\n/var/jb 可读 %@   roothide %@",
     (access("/var/jb", R_OK) == 0 ? @"是" : @"否"),
     ((root && ![root isEqualToString:@"/var/jb"]) ? @"是" : @"否")];
    [m appendFormat:@"\nclang %@", c ?: @"✗ 无"];
    [m appendFormat:@"\nldid  %@", l ?: @"✗ 无"];
    [m appendFormat:@"\npython3 %@", p ?: @"✗ 无"];
    [m appendFormat:@"\nsh    %@", sh ?: @"✗ 无"];
    [m appendFormat:@"\nSDK   %@",
     (access(sdk.fileSystemRepresentation, R_OK) == 0 ? sdk : @"✗ 设备没自带")];
    if (sh)         [m appendFormat:@"\n起进程 %@", XCSpawnTest(sh, @[@"-c", @"true"])];
    else if (c)     [m appendFormat:@"\n起进程 %@", XCSpawnTest(c, @[@"--version"])];
    // 包里自带的 xcprobe：这一条决定"工具链能不能整体内置进 IPA"
    NSString *probe = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"xcprobe"];
    if (XCExists(probe)) {
        [m appendFormat:@"\n包内二进制 %@", XCSpawnTest(probe, @[])];
    } else {
        [m appendString:@"\n包内二进制 ⚠ 没有 xcprobe（这个包不是 v0.17）"];
    }
    // L3 层：包内 dylib 能不能 mmap/加载（TrollStore 重签后应该可以）
    NSString *dl = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"xcload.dylib"];
    if (XCExists(dl)) {
        [m appendFormat:@"\n包内 dylib %@", XCDlopenTest(dl)];
    } else {
        [m appendString:@"\n包内 dylib ⚠ 没有 xcload.dylib（这个包不是 v0.18）"];
    }
    // TrollStore 装包时会把 bundle 内所有文件重签，证据就是 _CodeSignature
    NSString *sig = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"_CodeSignature"];
    [m appendFormat:@"\n包已重签 %@", (XCIsDir(sig) ? @"是（_CodeSignature 在）" : @"否（没有 _CodeSignature）")];
    return m;
}

static BOOL XCIsWordChar(unichar c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
           (c >= '0' && c <= '9') || c == '_' || c == '$';
}

static BOOL XCNameOK(NSString *s) {
    if (s.length < 1 || s.length > 32) return NO;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"^[A-Za-z][A-Za-z0-9_]*$"
                                                                      options:0 error:NULL];
    return [re numberOfMatchesInString:s options:0 range:NSMakeRange(0, s.length)] == 1;
}

@interface XCNewProjectController : UIViewController <UITextFieldDelegate>
@property (nonatomic, copy) void (^onCreate)(NSString *name, NSString *kind, NSString *bundle, NSString *minios);
@end

@interface XCNewProjectController ()
@property (nonatomic, assign) NSInteger step;         // 0 = 选模板，1 = 填选项
@property (nonatomic, copy)   NSString *kind;
@property (nonatomic, assign) BOOL bundleTouched;
@property (nonatomic, assign) NSInteger minIdx;       // 0 = 14.0，1 = 16.0
@property (nonatomic, strong) UILabel *titleLbl;
@property (nonatomic, strong) UILabel *subLbl;
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UIStackView *stack;
@property (nonatomic, strong) UIView *bottomBar;
@property (nonatomic, strong) UIButton *leftBtn;    // 取消
@property (nonatomic, strong) UIButton *prevBtn;    // 上一步
@property (nonatomic, strong) UIButton *rightBtn;   // 下一步 / 创建
@property (nonatomic, strong) UITextField *orgField;      // Organization Identifier
@property (nonatomic, strong) UILabel *bundleValueLbl;    // 派生出来的 Bundle Identifier
@property (nonatomic, strong) NSMutableArray<UIControl *> *cards;
@property (nonatomic, strong) UITextField *nameField;
@property (nonatomic, strong) UITextField *bundleField;
@property (nonatomic, strong) UISegmentedControl *minSeg;
@property (nonatomic, strong) UILabel *pathLbl;

- (UIButton *)mkButton:(NSString *)t primary:(BOOL)p;
- (UILabel *)catLabel:(NSString *)t;
- (void)clearStack;
- (void)renderStep;
- (void)addCard:(NSString *)kind icon:(NSString *)icon title:(NSString *)t desc:(NSString *)d;
- (UIControl *)tile:(NSString *)kind icon:(NSString *)icon title:(NSString *)t;
- (UIView *)tileRow:(NSArray *)pairs;
- (UIView *)formRow:(NSString *)label content:(UIView *)content;
- (UILabel *)greyLabel:(NSString *)v;
- (UIView *)boxed:(UILabel *)l;
- (void)onPrev;
- (UIView *)boxWithLabel:(NSString *)lab content:(UIView *)content;
- (UIView *)readOnlyRow:(NSString *)lab value:(NSString *)v;
- (UITextField *)fieldWithPlaceholder:(NSString *)ph;
- (void)onCardTap:(UIControl *)c;
- (void)updateNextEnabled;
- (void)onNameChanged;
- (void)onBundleTyped;
- (void)onMinChanged;
- (void)onLeft;
- (void)onRight;
@end

@implementation XCNewProjectController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = XCBg();
    self.cards = [NSMutableArray array];
    self.minIdx = 1;

    self.titleLbl = [[UILabel alloc] init];
    self.titleLbl.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    self.titleLbl.textColor = XCText();
    self.titleLbl.text = @"新建项目";
    self.titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.titleLbl];

    self.subLbl = [[UILabel alloc] init];
    self.subLbl.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    self.subLbl.textColor = XCDim();
    self.subLbl.numberOfLines = 2;
    self.subLbl.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.subLbl];

    self.scroll = [[UIScrollView alloc] init];
    self.scroll.backgroundColor = XCBg();
    self.scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.scroll];

    self.stack = [[UIStackView alloc] init];
    self.stack.axis = UILayoutConstraintAxisVertical;
    self.stack.spacing = 10;
    self.stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scroll addSubview:self.stack];

    self.bottomBar = [[UIView alloc] init];
    self.bottomBar.backgroundColor = XCBar();
    self.bottomBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.bottomBar];

    self.leftBtn = [self mkButton:@"取消" primary:NO];
    [self.leftBtn addTarget:self action:@selector(onLeft) forControlEvents:UIControlEventTouchUpInside];
    self.leftBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [self.bottomBar addSubview:self.leftBtn];

    self.rightBtn = [self mkButton:@"下一步" primary:YES];
    [self.rightBtn addTarget:self action:@selector(onRight) forControlEvents:UIControlEventTouchUpInside];
    self.rightBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [self.bottomBar addSubview:self.rightBtn];

    self.prevBtn = [self mkButton:@"上一步" primary:NO];
    [self.prevBtn addTarget:self action:@selector(onPrev) forControlEvents:UIControlEventTouchUpInside];
    self.prevBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [self.bottomBar addSubview:self.prevBtn];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.titleLbl.topAnchor constraintEqualToAnchor:safe.topAnchor constant:16],
        [self.titleLbl.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20],
        [self.subLbl.topAnchor constraintEqualToAnchor:self.titleLbl.bottomAnchor constant:2],
        [self.subLbl.leadingAnchor constraintEqualToAnchor:self.titleLbl.leadingAnchor],
        [self.subLbl.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],
        [self.scroll.topAnchor constraintEqualToAnchor:self.subLbl.bottomAnchor constant:12],
        [self.scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scroll.bottomAnchor constraintEqualToAnchor:self.bottomBar.topAnchor],
        [self.bottomBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.bottomBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.bottomBar.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [self.bottomBar.heightAnchor constraintEqualToConstant:56],
        [self.leftBtn.leadingAnchor constraintEqualToAnchor:self.bottomBar.leadingAnchor constant:20],
        [self.leftBtn.centerYAnchor constraintEqualToAnchor:self.bottomBar.centerYAnchor],
        [self.leftBtn.widthAnchor constraintEqualToConstant:88],
        [self.leftBtn.heightAnchor constraintEqualToConstant:32],
        [self.rightBtn.trailingAnchor constraintEqualToAnchor:self.bottomBar.trailingAnchor constant:-20],
        [self.rightBtn.centerYAnchor constraintEqualToAnchor:self.bottomBar.centerYAnchor],
        [self.rightBtn.widthAnchor constraintEqualToConstant:88],
        [self.rightBtn.heightAnchor constraintEqualToConstant:32],
        [self.prevBtn.trailingAnchor constraintEqualToAnchor:self.rightBtn.leadingAnchor constant:-8],
        [self.prevBtn.centerYAnchor constraintEqualToAnchor:self.bottomBar.centerYAnchor],
        [self.prevBtn.widthAnchor constraintEqualToConstant:88],
        [self.prevBtn.heightAnchor constraintEqualToConstant:32],
        [self.stack.topAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.topAnchor constant:8],
        [self.stack.bottomAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.bottomAnchor constant:-16],
        [self.stack.leadingAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.leadingAnchor constant:20],
        [self.stack.trailingAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.trailingAnchor constant:-20],
        [self.stack.widthAnchor constraintEqualToAnchor:self.scroll.frameLayoutGuide.widthAnchor constant:-40],
    ]];

    [self renderStep];
}

- (UIButton *)mkButton:(NSString *)t primary:(BOOL)p {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    [b setTitle:t forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [b setTitleColor:(p ? [UIColor whiteColor] : XCText()) forState:UIControlStateNormal];
    b.backgroundColor = p ? XCAccent() : XCBar2();
    b.layer.cornerRadius = 6;
    if (!p) {
        b.layer.borderWidth = 0.5;
        b.layer.borderColor = XCLine().CGColor;
    }
    return b;
}

- (UILabel *)catLabel:(NSString *)t {
    UILabel *l = [[UILabel alloc] init];
    l.text = t;
    l.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightSemibold];
    l.textColor = XCDim2();
    return l;
}

- (void)clearStack {
    for (UIView *v in self.stack.arrangedSubviews) {
        [self.stack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    [self.cards removeAllObjects];
}

- (void)renderStep {
    [self clearStack];

    if (self.step == 0) {
        // 视频 0:29 —— Xcode 的「Choose a template for your new project」
        self.titleLbl.text = @"为你的新项目选择一个模板：";
        self.subLbl.text = @"iOS · Objective-C。点一个模板，再点「下一步」。";
        [self.leftBtn setTitle:@"取消" forState:UIControlStateNormal];
        [self.rightBtn setTitle:@"下一步" forState:UIControlStateNormal];

        [self.stack addArrangedSubview:[self catLabel:@"Application"]];
        [self.stack addArrangedSubview:[self tileRow:@[ @[@"app", @"▣", @"App"] ]]];

        [self.stack addArrangedSubview:[self catLabel:@"Framework & Library"]];
        [self.stack addArrangedSubview:[self tileRow:@[ @[@"plugin", @"◈", @"插件 dylib"],
                                                        @[@"tweak",  @"⚙", @"Tweak deb"] ]]];

        UILabel *hint = [[UILabel alloc] init];
        hint.text = @"App = 能装的 .ipa；插件 = 注入别人的 App（dylib）；Tweak = Theos 打的 .deb";
        hint.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
        hint.textColor = XCDim2();
        hint.numberOfLines = 2;
        [self.stack addArrangedSubview:hint];

        // 之前选过的模板保持高亮
        for (UIControl *c in self.cards) {
            BOOL on = [c.accessibilityIdentifier isEqualToString:self.kind ?: @""];
            c.layer.borderColor = (on ? XCAccent() : XCLine()).CGColor;
            c.backgroundColor = on ? XCSel() : XCBg();
        }
        [self updateNextEnabled];
        return;
    }

    // 视频 0:32 —— Xcode 的「Choose options for your new project」
    NSString *kname = [self.kind isEqualToString:@"plugin"] ? @"插件（dylib）"
                     : ([self.kind isEqualToString:@"tweak"] ? @"Tweak（Theos）" : @"App");
    self.titleLbl.text = @"为你的新项目选择选项：";
    self.subLbl.text = [NSString stringWithFormat:@"模板：%@", kname];
    [self.leftBtn setTitle:@"取消" forState:UIControlStateNormal];
    [self.rightBtn setTitle:@"创建" forState:UIControlStateNormal];

    self.nameField = [self fieldWithPlaceholder:@"ProductName"];
    [self.nameField addTarget:self action:@selector(onNameChanged)
             forControlEvents:UIControlEventEditingChanged];
    [self.stack addArrangedSubview:[self formRow:@"Product Name" content:self.nameField]];

    [self.stack addArrangedSubview:[self formRow:@"Team"
                                         content:[self boxed:[self greyLabel:@"个人团队（本机，免签名）"]]]];

    self.orgField = [self fieldWithPlaceholder:@"com.fujiang"];
    if (!self.orgField.text.length) self.orgField.text = @"com.fujiang";
    [self.orgField addTarget:self action:@selector(onNameChanged)
            forControlEvents:UIControlEventEditingChanged];
    [self.stack addArrangedSubview:[self formRow:@"Organization Identifier" content:self.orgField]];

    self.bundleValueLbl = [self greyLabel:@"com.fujiang.ProductName"];
    [self.stack addArrangedSubview:[self formRow:@"Bundle Identifier"
                                         content:[self boxed:self.bundleValueLbl]]];

    [self.stack addArrangedSubview:[self formRow:@"Language"
                                         content:[self boxed:[self greyLabel:@"Objective-C"]]]];

    self.minSeg = [[UISegmentedControl alloc] initWithItems:@[@"iOS 14.0", @"iOS 16.0"]];
    self.minSeg.selectedSegmentIndex = self.minIdx;
    [self.minSeg addTarget:self action:@selector(onMinChanged) forControlEvents:UIControlEventValueChanged];
    [self.stack addArrangedSubview:[self formRow:@"Minimum Deployment" content:self.minSeg]];

    UILabel *note = [[UILabel alloc] init];
    note.text = ([self.kind isEqualToString:@"app"]
                 ? @"Bundle Identifier 由 Organization + Product Name 自动拼出来，编译时直接用这个值。"
                 : @"dylib / deb 不靠包名分发：注入哪个 App 在 Filter.plist 里改，deb 的 Package 自动生成。");
    note.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightRegular];
    note.textColor = XCDim2();
    note.numberOfLines = 2;
    [self.stack addArrangedSubview:note];

    self.pathLbl = [[UILabel alloc] init];
    self.pathLbl.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.pathLbl.textColor = XCDim2();
    self.pathLbl.numberOfLines = 2;
    [self.stack addArrangedSubview:self.pathLbl];

    [self onNameChanged];
}

- (UIControl *)tile:(NSString *)kind icon:(NSString *)icon title:(NSString *)t {
    UIControl *c = [[UIControl alloc] init];
    c.translatesAutoresizingMaskIntoConstraints = NO;
    c.backgroundColor = XCBg();
    c.layer.cornerRadius = 8;
    c.layer.borderWidth = 1;
    c.layer.borderColor = XCLine().CGColor;
    c.accessibilityIdentifier = kind;
    [c addTarget:self action:@selector(onCardTap:) forControlEvents:UIControlEventTouchUpInside];
    [c.heightAnchor constraintEqualToConstant:86].active = YES;

    UILabel *ic = [[UILabel alloc] init];
    ic.text = icon;
    ic.font = [UIFont systemFontOfSize:24 weight:UIFontWeightRegular];
    ic.textColor = XCAccent();
    ic.textAlignment = NSTextAlignmentCenter;
    ic.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:ic];

    UILabel *tl = [[UILabel alloc] init];
    tl.text = t;
    tl.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    tl.textColor = XCText();
    tl.textAlignment = NSTextAlignmentCenter;
    tl.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:tl];

    [NSLayoutConstraint activateConstraints:@[
        [ic.topAnchor constraintEqualToAnchor:c.topAnchor constant:14],
        [ic.centerXAnchor constraintEqualToAnchor:c.centerXAnchor],
        [ic.heightAnchor constraintEqualToConstant:28],
        [tl.topAnchor constraintEqualToAnchor:ic.bottomAnchor constant:6],
        [tl.leadingAnchor constraintEqualToAnchor:c.leadingAnchor constant:6],
        [tl.trailingAnchor constraintEqualToAnchor:c.trailingAnchor constant:-6],
    ]];
    return c;
}

- (UIView *)tileRow:(NSArray *)pairs {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 10;
    row.distribution = UIStackViewDistributionFillEqually;
    row.alignment = UIStackViewAlignmentFill;
    for (NSArray *p in pairs) {
        if (p.count < 3) continue;
        UIControl *c = [self tile:p[0] icon:p[1] title:p[2]];
        [row addArrangedSubview:c];
        [self.cards addObject:c];
    }
    return row;
}

- (UILabel *)greyLabel:(NSString *)v {
    UILabel *l = [[UILabel alloc] init];
    l.text = v;
    l.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    l.textColor = XCDim2();
    return l;
}

- (UIView *)boxed:(UILabel *)l {
    UIView *box = [[UIView alloc] init];
    box.backgroundColor = XCBar2();
    box.layer.cornerRadius = 6;
    l.translatesAutoresizingMaskIntoConstraints = NO;
    [box addSubview:l];
    [NSLayoutConstraint activateConstraints:@[
        [l.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:8],
        [l.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-8],
        [l.centerYAnchor constraintEqualToAnchor:box.centerYAnchor],
        [box.heightAnchor constraintEqualToConstant:34],
    ]];
    return box;
}

- (UIView *)formRow:(NSString *)label content:(UIView *)content {
    UIView *box = [[UIView alloc] init];
    UILabel *l = [[UILabel alloc] init];
    l.text = label;
    l.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
    l.textColor = XCDim();
    l.textAlignment = NSTextAlignmentRight;
    l.translatesAutoresizingMaskIntoConstraints = NO;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [box addSubview:l];
    [box addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [l.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
        [l.widthAnchor constraintEqualToConstant:150],
        [l.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
        [content.leadingAnchor constraintEqualToAnchor:l.trailingAnchor constant:10],
        [content.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],
        [content.topAnchor constraintEqualToAnchor:box.topAnchor constant:6],
        [content.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-6],
        [content.heightAnchor constraintGreaterThanOrEqualToConstant:34],
    ]];
    return box;
}

- (void)addCard:(NSString *)kind icon:(NSString *)icon title:(NSString *)t desc:(NSString *)d {
    UIControl *c = [[UIControl alloc] init];
    c.backgroundColor = XCNav();
    c.layer.cornerRadius = 8;
    c.layer.borderWidth = 1;
    c.layer.borderColor = XCLine().CGColor;
    c.accessibilityIdentifier = kind;
    [c addTarget:self action:@selector(onCardTap:) forControlEvents:UIControlEventTouchUpInside];
    [c.heightAnchor constraintEqualToConstant:64].active = YES;

    UILabel *ic = [[UILabel alloc] init];
    ic.text = icon;
    ic.font = [UIFont systemFontOfSize:20 weight:UIFontWeightRegular];
    ic.textColor = XCAccent();
    ic.textAlignment = NSTextAlignmentCenter;
    ic.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:ic];

    UILabel *tl = [[UILabel alloc] init];
    tl.text = t;
    tl.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    tl.textColor = XCText();
    tl.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:tl];

    UILabel *dl = [[UILabel alloc] init];
    dl.text = d;
    dl.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
    dl.textColor = XCDim();
    dl.translatesAutoresizingMaskIntoConstraints = NO;
    [c addSubview:dl];

    [NSLayoutConstraint activateConstraints:@[
        [ic.leadingAnchor constraintEqualToAnchor:c.leadingAnchor constant:10],
        [ic.centerYAnchor constraintEqualToAnchor:c.centerYAnchor],
        [ic.widthAnchor constraintEqualToConstant:34],
        [tl.leadingAnchor constraintEqualToAnchor:ic.trailingAnchor constant:10],
        [tl.topAnchor constraintEqualToAnchor:c.topAnchor constant:12],
        [tl.trailingAnchor constraintEqualToAnchor:c.trailingAnchor constant:-10],
        [dl.leadingAnchor constraintEqualToAnchor:tl.leadingAnchor],
        [dl.topAnchor constraintEqualToAnchor:tl.bottomAnchor constant:3],
        [dl.trailingAnchor constraintEqualToAnchor:tl.trailingAnchor],
    ]];

    [self.stack addArrangedSubview:c];
    [self.cards addObject:c];
}

- (UIView *)boxWithLabel:(NSString *)lab content:(UIView *)content {
    UIView *box = [[UIView alloc] init];
    UILabel *l = [self catLabel:lab];
    l.translatesAutoresizingMaskIntoConstraints = NO;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [box addSubview:l];
    [box addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [l.topAnchor constraintEqualToAnchor:box.topAnchor],
        [l.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
        [l.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],
        [content.topAnchor constraintEqualToAnchor:l.bottomAnchor constant:4],
        [content.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],
        [content.bottomAnchor constraintEqualToAnchor:box.bottomAnchor],
        [content.heightAnchor constraintGreaterThanOrEqualToConstant:34],
    ]];
    return box;
}

- (UIView *)readOnlyRow:(NSString *)lab value:(NSString *)v {
    UIView *box = [[UIView alloc] init];
    UILabel *l = [self catLabel:lab];
    l.translatesAutoresizingMaskIntoConstraints = NO;
    UILabel *val = [[UILabel alloc] init];
    val.text = v;
    val.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    val.textColor = XCDim();
    val.translatesAutoresizingMaskIntoConstraints = NO;
    [box addSubview:l];
    [box addSubview:val];
    [NSLayoutConstraint activateConstraints:@[
        [l.topAnchor constraintEqualToAnchor:box.topAnchor],
        [l.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
        [val.topAnchor constraintEqualToAnchor:l.bottomAnchor constant:4],
        [val.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
        [val.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],
        [val.bottomAnchor constraintEqualToAnchor:box.bottomAnchor],
        [val.heightAnchor constraintEqualToConstant:20],
    ]];
    return box;
}

- (UITextField *)fieldWithPlaceholder:(NSString *)ph {
    UITextField *tf = [[UITextField alloc] init];
    tf.placeholder = ph;
    tf.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    tf.textColor = XCText();
    tf.backgroundColor = XCBar2();
    tf.layer.cornerRadius = 6;
    tf.layer.borderWidth = 0.5;
    tf.layer.borderColor = XCLine().CGColor;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.spellCheckingType = UITextSpellCheckingTypeNo;
    tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    tf.delegate = self;
    UIView *pad = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 8, 34)];
    tf.leftView = pad;
    tf.leftViewMode = UITextFieldViewModeAlways;
    return tf;
}

- (void)onCardTap:(UIControl *)c {
    self.kind = c.accessibilityIdentifier;
    for (UIControl *x in self.cards) {
        BOOL on = (x == c);
        x.layer.borderColor = (on ? XCAccent() : XCLine()).CGColor;
        x.backgroundColor = on ? XCSel() : XCBg();
    }
    [self updateNextEnabled];
}

- (void)updateNextEnabled {
    BOOL ok = NO;
    if (self.step == 0) {
        ok = (self.kind.length > 0);
    } else {
        NSString *n = [(self.nameField.text ?: @"") stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        ok = XCNameOK(n);
    }
    self.rightBtn.enabled = ok;
    self.rightBtn.alpha = ok ? 1.0 : 0.45;
    self.prevBtn.enabled = (self.step == 1);
    self.prevBtn.alpha = self.prevBtn.enabled ? 1.0 : 0.45;
}

// Product Name / Organization 一变，Bundle Identifier 跟着变（Xcode 也是这么灰着显示的）
- (void)onNameChanged {
    NSString *name = [(self.nameField.text ?: @"") stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *org = [(self.orgField.text ?: @"") stringByTrimmingCharactersInSet:
                     [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!org.length) org = @"com.fujiang";
    self.bundleValueLbl.text = [NSString stringWithFormat:@"%@.%@", org,
                                name.length ? name : @"ProductName"];
    self.pathLbl.text = [NSString stringWithFormat:@"路径  ~/XCPad/%@",
                         name.length ? name : @"（先填 Product Name）"];
    [self updateNextEnabled];
}

- (void)onBundleTyped {
    self.bundleTouched = YES;
}

- (void)onMinChanged {
    self.minIdx = self.minSeg.selectedSegmentIndex;
}

- (void)onLeft {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)onPrev {
    if (self.step == 1) {
        self.step = 0;
        [self renderStep];
    }
}

- (void)onRight {
    if (self.step == 0) {
        if (!self.kind.length) return;
        self.step = 1;
        [self renderStep];
        [self.nameField becomeFirstResponder];
        return;
    }

    NSString *name = [(self.nameField.text ?: @"") stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!XCNameOK(name)) {
        XCShowSheet(self, @"名字不合规", @"只允许字母、数字、下划线，字母开头，1-32 位",
                    nil, @"知道了", nil, nil, nil, nil);
        return;
    }
    NSString *org = [(self.orgField.text ?: @"") stringByTrimmingCharactersInSet:
                     [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!org.length) org = @"com.fujiang";
    NSString *bundle = [NSString stringWithFormat:@"%@.%@", org, name];
    NSString *minios = (self.minIdx == 0) ? @"14.0" : @"16.0";
    NSString *kind = self.kind;
    void (^cb)(NSString *, NSString *, NSString *, NSString *) = self.onCreate;
    [self dismissViewControllerAnimated:YES completion:^{
        if (cb) cb(name, kind, bundle, minios);
    }];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    if (textField == self.nameField) {
        [self.orgField becomeFirstResponder];
    } else {
        [textField resignFirstResponder];
    }
    return YES;
}

@end

// ---------------------------------------------------------------------------
// 项目设置（对应 Xcode 的 General / Build Settings 那排标签）
// ---------------------------------------------------------------------------
@interface XCProjectSettingsController : UIViewController
@property (nonatomic, copy) NSString *root;      // 项目目录
@property (nonatomic, copy) NSString *arch;      // arm64 / arm64e
@property (nonatomic, copy) NSString *route;     // a / b / auto
@property (nonatomic, copy) void (^onArch)(NSString *arch);
@property (nonatomic, copy) void (^onRoute)(NSString *route);
@property (nonatomic, copy) void (^onSdk)(void);
@end

@interface XCProjectSettingsController ()
@property (nonatomic, strong) UISegmentedControl *tabSeg;
@property (nonatomic, strong) UISegmentedControl *archSeg;
@property (nonatomic, strong) UISegmentedControl *routeSeg;
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UIStackView *stack;

- (UILabel *)cat:(NSString *)t;
- (UILabel *)valueLbl:(NSString *)v;
- (UIView *)row:(NSString *)label control:(UIView *)c;
- (void)renderPage;
- (void)onTabChanged;
- (void)onArchChanged;
- (void)onRouteChanged;
- (void)onPickSdk;
- (void)onClose;
@end

@implementation XCProjectSettingsController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = XCBg();
    self.preferredContentSize = CGSizeMake(560, 470);

    UILabel *title = [[UILabel alloc] init];
    title.text = @"项目设置";
    title.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    title.textColor = XCText();
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:title];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeCustom];
    [close setTitle:@"完成" forState:UIControlStateNormal];
    [close setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    close.backgroundColor = XCAccent();
    close.layer.cornerRadius = 6;
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close addTarget:self action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:close];

    self.tabSeg = [[UISegmentedControl alloc] initWithItems:@[@"通用", @"编译"]];
    self.tabSeg.selectedSegmentIndex = 0;
    if (@available(iOS 13.0, *)) self.tabSeg.selectedSegmentTintColor = XCBar2();
    [self.tabSeg addTarget:self action:@selector(onTabChanged) forControlEvents:UIControlEventValueChanged];
    self.tabSeg.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.tabSeg];

    self.scroll = [[UIScrollView alloc] init];
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.scroll];

    self.stack = [[UIStackView alloc] init];
    self.stack.axis = UILayoutConstraintAxisVertical;
    self.stack.spacing = 8;
    self.stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scroll addSubview:self.stack];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [title.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:18],
        [title.topAnchor constraintEqualToAnchor:safe.topAnchor constant:14],
        [close.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-18],
        [close.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [close.widthAnchor constraintEqualToConstant:66],
        [close.heightAnchor constraintEqualToConstant:30],
        [self.tabSeg.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:18],
        [self.tabSeg.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-18],
        [self.tabSeg.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:12],
        [self.tabSeg.heightAnchor constraintEqualToConstant:30],
        [self.scroll.topAnchor constraintEqualToAnchor:self.tabSeg.bottomAnchor constant:10],
        [self.scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [self.stack.topAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.topAnchor constant:4],
        [self.stack.bottomAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.bottomAnchor constant:-16],
        [self.stack.leadingAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.leadingAnchor constant:18],
        [self.stack.trailingAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.trailingAnchor constant:-18],
        [self.stack.widthAnchor constraintEqualToAnchor:self.scroll.frameLayoutGuide.widthAnchor constant:-36],
    ]];
    [self renderPage];
}

- (UILabel *)cat:(NSString *)t {
    UILabel *l = [[UILabel alloc] init];
    l.text = t;
    l.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightSemibold];
    l.textColor = XCDim2();
    return l;
}

- (UILabel *)valueLbl:(NSString *)v {
    UILabel *l = [[UILabel alloc] init];
    l.text = v;
    l.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightRegular];
    l.textColor = XCDim();
    l.numberOfLines = 2;
    return l;
}

- (UIView *)row:(NSString *)label control:(UIView *)c {
    UIView *box = [[UIView alloc] init];
    UILabel *l = [[UILabel alloc] init];
    l.text = label;
    l.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
    l.textColor = XCDim();
    l.textAlignment = NSTextAlignmentRight;
    l.numberOfLines = 2;
    l.translatesAutoresizingMaskIntoConstraints = NO;
    c.translatesAutoresizingMaskIntoConstraints = NO;
    [box addSubview:l];
    [box addSubview:c];
    [NSLayoutConstraint activateConstraints:@[
        [l.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
        [l.widthAnchor constraintEqualToConstant:132],
        [l.centerYAnchor constraintEqualToAnchor:c.centerYAnchor],
        [c.leadingAnchor constraintEqualToAnchor:l.trailingAnchor constant:10],
        [c.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],
        [c.topAnchor constraintEqualToAnchor:box.topAnchor constant:4],
        [c.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-4],
        [c.heightAnchor constraintGreaterThanOrEqualToConstant:28],
    ]];
    return box;
}

- (void)renderPage {
    for (UIView *v in self.stack.arrangedSubviews) {
        [self.stack removeArrangedSubview:v];
        [v removeFromSuperview];
    }

    NSString *root = self.root ?: @"";
    NSString *name = [root lastPathComponent];
    NSString *kind = @"App（.ipa）";
    NSString *minv = @"—";
    NSString *bid = [NSString stringWithFormat:@"com.fujiang.%@",
                     [name lowercaseString]];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                          [root stringByAppendingPathComponent:@"Info.plist"]];
    if (info) {
        if (info[@"MinimumOSVersion"]) minv = [NSString stringWithFormat:@"iOS %@", info[@"MinimumOSVersion"]];
        if (info[@"CFBundleIdentifier"]) bid = info[@"CFBundleIdentifier"];
    }
    if (XCExists([root stringByAppendingPathComponent:@"Makefile"])) {
        kind = @"Tweak（Theos → .deb）";
        NSString *mk = XCReadText([root stringByAppendingPathComponent:@"Makefile"]) ?: @"";
        NSRegularExpression *re = [NSRegularExpression
            regularExpressionWithPattern:@"iphone:clang:latest:([0-9.]+)" options:0 error:NULL];
        NSTextCheckingResult *m = [re firstMatchInString:mk options:0 range:NSMakeRange(0, mk.length)];
        minv = m ? [NSString stringWithFormat:@"iOS %@",
                    [mk substringWithRange:[m rangeAtIndex:1]]] : @"iOS 14.0";
    } else if (XCExists([root stringByAppendingPathComponent:@"Filter.plist"])) {
        kind = @"插件（dylib，注入用）";
    }

    if (self.tabSeg.selectedSegmentIndex == 0) {
        [self.stack addArrangedSubview:[self cat:@"标识"]];
        [self.stack addArrangedSubview:[self row:@"Product Name" control:[self valueLbl:name]]];
        [self.stack addArrangedSubview:[self row:@"产物类型" control:[self valueLbl:kind]]];
        [self.stack addArrangedSubview:[self row:@"Bundle Identifier" control:[self valueLbl:bid]]];
        [self.stack addArrangedSubview:[self row:@"最低系统版本" control:[self valueLbl:minv]]];
        [self.stack addArrangedSubview:[self row:@"位置" control:[self valueLbl:root]]];

        UILabel *note = [[UILabel alloc] init];
        note.text = @"这里全是从项目文件里读出来的（Info.plist / Makefile），改文件它就变。要换架构、路线、SDK 去「编译」页。";
        note.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightRegular];
        note.textColor = XCDim2();
        note.numberOfLines = 3;
        [self.stack addArrangedSubview:note];
        return;
    }

    [self.stack addArrangedSubview:[self cat:@"架构"]];
    UISegmentedControl *archSeg = [[UISegmentedControl alloc] initWithItems:@[@"arm64", @"arm64e"]];
    archSeg.selectedSegmentIndex = [self.arch isEqualToString:@"arm64e"] ? 1 : 0;
    if (@available(iOS 13.0, *)) archSeg.selectedSegmentTintColor = XCBar2();
    [archSeg addTarget:self action:@selector(onArchChanged) forControlEvents:UIControlEventValueChanged];
    self.archSeg = archSeg;
    [self.stack addArrangedSubview:[self row:@"Architectures" control:archSeg]];

    [self.stack addArrangedSubview:[self cat:@"编译方式"]];
    UISegmentedControl *routeSeg = [[UISegmentedControl alloc] initWithItems:@[@"原生", @"内嵌 Linux", @"自动"]];
    routeSeg.selectedSegmentIndex = [self.route isEqualToString:@"a"] ? 0
                                    : ([self.route isEqualToString:@"b"] ? 1 : 2);
    if (@available(iOS 13.0, *)) routeSeg.selectedSegmentTintColor = XCBar2();
    [routeSeg addTarget:self action:@selector(onRouteChanged) forControlEvents:UIControlEventValueChanged];
    self.routeSeg = routeSeg;
    [self.stack addArrangedSubview:[self row:@"Route" control:routeSeg]];

    [self.stack addArrangedSubview:[self cat:@"SDK"]];
    NSString *sdkNow = XCReadText(@"/var/jb/opt/xcpad/sdk.choice");
    sdkNow = [(sdkNow ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    UIButton *sdkBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    [sdkBtn setTitle:(sdkNow.length ? [sdkNow lastPathComponent] : @"自动（设备内置优先）")
             forState:UIControlStateNormal];
    [sdkBtn setTitleColor:XCText() forState:UIControlStateNormal];
    sdkBtn.titleLabel.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightRegular];
    sdkBtn.backgroundColor = XCBar2();
    sdkBtn.layer.cornerRadius = 6;
    sdkBtn.layer.borderWidth = 0.5;
    sdkBtn.layer.borderColor = XCLine().CGColor;
    [sdkBtn addTarget:self action:@selector(onPickSdk) forControlEvents:UIControlEventTouchUpInside];
    [self.stack addArrangedSubview:[self row:@"当前 SDK" control:sdkBtn]];

    UILabel *note2 = [[UILabel alloc] init];
    note2.text = @"这三项只影响下一次「▶ 构建」：架构走 ARCH 环境变量，路线和 SDK 写进 /var/jb/opt/xcpad/，命令行的 xcp 也认。";
    note2.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightRegular];
    note2.textColor = XCDim2();
    note2.numberOfLines = 3;
    [self.stack addArrangedSubview:note2];
}

- (void)onTabChanged {
    [self renderPage];
}

- (void)onArchChanged {
    NSString *a = (self.archSeg.selectedSegmentIndex == 1) ? @"arm64e" : @"arm64";
    self.arch = a;
    if (self.onArch) self.onArch(a);
}

- (void)onRouteChanged {
    NSString *r = @"auto";
    if (self.routeSeg.selectedSegmentIndex == 0) r = @"a";
    if (self.routeSeg.selectedSegmentIndex == 1) r = @"b";
    self.route = r;
    XCWriteText(XCRouteChoicePath(), r);
    if (self.onRoute) self.onRoute(r);
}

- (void)onPickSdk {
    __weak typeof(self) ws = self;
    XCShowSDKPicker(self, ^(NSString *picked) {
        __strong typeof(ws) s = ws;
        if (!s) return;
        s.tabSeg.selectedSegmentIndex = 1;
        [s renderPage];
        if (s.onSdk) s.onSdk();
    });
}

- (void)onClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

// ---------------------------------------------------------------------------
// 主界面
// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------
// 启动欢迎窗（照 Xcode 的 Welcome to Xcode）
//   左边：App 图标 + Xcode / 版本号 + 新建 / 克隆 / 打开
//   右边：最近项目（蓝文件夹 + 名字 + 路径），第一条选中态高亮
// ---------------------------------------------------------------------------
static NSArray<NSString *> *XCRecents(void) {
    NSArray *a = [[NSUserDefaults standardUserDefaults] arrayForKey:@"XCRecentProjects"];
    return [a isKindOfClass:[NSArray class]] ? a : @[];
}

static void XCRemoveRecent(NSString *dir) {
    if (!dir.length) return;
    NSMutableArray *a = [NSMutableArray arrayWithArray:XCRecents()];
    [a removeObject:dir];
    [[NSUserDefaults standardUserDefaults] setObject:a forKey:@"XCRecentProjects"];
}

static void XCAddRecent(NSString *dir) {
    if (!dir.length) return;
    NSMutableArray *a = [NSMutableArray arrayWithArray:XCRecents()];
    [a removeObject:dir];
    [a insertObject:dir atIndex:0];
    while (a.count > 8) [a removeLastObject];
    [[NSUserDefaults standardUserDefaults] setObject:a forKey:@"XCRecentProjects"];
}

@interface XCWelcomeView : UIView
@property (nonatomic, copy) void (^onNew)(void);
@property (nonatomic, copy) void (^onClone)(void);
@property (nonatomic, copy) void (^onOpen)(void);
@property (nonatomic, copy) void (^onPick)(NSString *dir);
@property (nonatomic, copy) void (^onDelete)(NSString *dir);   // 长按后由控制器弹确认再删
@property (nonatomic) NSInteger selectedIndex;                 // 单击选中，双击打开（打开不吃动画延迟）
@property (nonatomic, strong) UIView *panel;
@property (nonatomic, strong) UIView *left;
@property (nonatomic, strong) UIView *right;
@property (nonatomic, strong) NSMutableArray<UIView *> *rows;
@property (nonatomic, copy) NSArray<NSString *> *recentDirs;
- (void)updateRecents:(NSArray<NSString *> *)dirs;
- (void)showAnimated;   // 淡入 + 轻微放大，别硬切
@end

@implementation XCWelcomeView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = [UIColor clearColor];
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    self.rows = [NSMutableArray array];

    self.panel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.panel.backgroundColor = [UIColor colorWithRed:0.129 green:0.129 blue:0.145 alpha:0.97];
    self.panel.layer.cornerRadius = 12;
    self.panel.layer.borderWidth = 0.5;
    self.panel.layer.borderColor = XCLine().CGColor;
    [self addSubview:self.panel];

    self.left = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    [self.panel addSubview:self.left];
    self.right = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    [self.panel addSubview:self.right];

    // ---- 左：图标 ----
    UIView *iconBox = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    iconBox.tag = 8001;
    iconBox.backgroundColor = [UIColor colorWithRed:0.184 green:0.435 blue:0.816 alpha:1.0];
    iconBox.layer.cornerRadius = 22;
    iconBox.clipsToBounds = YES;
    [self.left addSubview:iconBox];
    UIImageView *hammer = [[UIImageView alloc] initWithImage:XCSym(@"hammer.fill", 44, [UIColor whiteColor])];
    hammer.tag = 8002;
    hammer.contentMode = UIViewContentModeCenter;
    [iconBox addSubview:hammer];

    UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    t.tag = 8003;
    t.text = @"Xcode";
    t.font = [UIFont systemFontOfSize:25 weight:UIFontWeightSemibold];
    t.textColor = XCText();
    t.textAlignment = NSTextAlignmentCenter;
    [self.left addSubview:t];

    UILabel *v = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    v.tag = 8004;
    v.text = [NSString stringWithFormat:@"版本 26.2   ·   XCPad %@", XCVer];
    v.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    v.textColor = XCDim();
    v.textAlignment = NSTextAlignmentCenter;
    [self.left addSubview:v];

    NSArray *acts = @[@[@"新建项目…", @"plus.square"],
                      @[@"克隆 Git 仓库…", @"icloud.and.arrow.down"],
                      @[@"打开现有项目…", @"folder"]];
    NSArray *sels = @[@"tapNew", @"tapClone", @"tapOpen"];
    for (NSUInteger i = 0; i < acts.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.tag = 8100 + (NSInteger)i;
        b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        b.imageEdgeInsets = UIEdgeInsetsMake(0, 22, 0, 0);
        b.titleEdgeInsets = UIEdgeInsetsMake(0, 32, 0, 0);
        [b setImage:XCSym(acts[i][1], 15, XCText()) forState:UIControlStateNormal];
        [b setTitle:acts[i][0] forState:UIControlStateNormal];
        [b setTitleColor:XCText() forState:UIControlStateNormal];
        [b setTitleColor:XCAccent() forState:UIControlStateHighlighted];
        b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
        [b addTarget:self action:NSSelectorFromString(sels[i]) forControlEvents:UIControlEventTouchUpInside];
        [self.left addSubview:b];
        [self.rows addObject:b];
    }

    UILabel *hdr = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    hdr.tag = 8005;
    hdr.text = @"最近项目（双击打开 · 长按删除）";
    hdr.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    hdr.textColor = XCDim2();
    [self.right addSubview:hdr];

    return self;
}

- (void)showAnimated {
    self.hidden = NO;
    self.alpha = 0.0;
    self.panel.transform = XCScaleT(0.94);
    [UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
        self.alpha = 1.0;
        self.panel.transform = XCIdentityT();
    } completion:nil];
}

- (void)tapNew { if (self.onNew) self.onNew(); }
- (void)tapClone { if (self.onClone) self.onClone(); }
- (void)tapOpen { if (self.onOpen) self.onOpen(); }

- (void)updateRecents:(NSArray<NSString *> *)dirs {
    if (self.recentDirs && [self.recentDirs isEqualToArray:dirs]) return;
    self.recentDirs = dirs ?: @[];
    for (UIView *v in [self.right subviews]) {
        if (v.tag >= 8200 || v.tag == 8006) [v removeFromSuperview];
    }
    for (NSUInteger i = 0; i < self.recentDirs.count; i++) {
        NSString *dir = self.recentDirs[i];
        UIControl *row = [[UIControl alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
        row.tag = 8200 + (NSInteger)i;
        row.backgroundColor = ((NSInteger)i == self.selectedIndex) ? XCSel() : [UIColor clearColor];
        row.layer.cornerRadius = 6;
        row.clipsToBounds = YES;
        // 触摸上「双击」本身就要按两下，所以不能再叠动画延迟：
        // 单击=选中（立刻高亮），双击=打开（识别到就立刻开，不等动画完成），长按=删除。
        UITapGestureRecognizer *one = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                            action:@selector(onRowSingleTap:)];
        UITapGestureRecognizer *two = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                            action:@selector(onRowDoubleTap:)];
        two.numberOfTapsRequired = 2;
        // 不让 one 等 two 失败：否则每次单击都要等 0.3s 才高亮，手感更差。
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                                                        action:@selector(onRowLongPress:)];
        lp.minimumPressDuration = 0.6;
        [row addGestureRecognizer:one];
        [row addGestureRecognizer:two];
        [row addGestureRecognizer:lp];

        UIImageView *ic = [[UIImageView alloc] initWithImage:XCSym(@"folder.fill", 17, XCAccent())];
        ic.contentMode = UIViewContentModeCenter;
        ic.tag = 1;
        [row addSubview:ic];

        UILabel *name = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
        name.tag = 2;
        name.text = [dir lastPathComponent];
        name.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
        name.textColor = XCText();
        [row addSubview:name];

        UILabel *path = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
        path.tag = 3;
        path.text = dir;
        path.font = [UIFont systemFontOfSize:9.5 weight:UIFontWeightRegular];
        path.textColor = XCDim2();
        [row addSubview:path];

        // 右边一个小箭头：告诉人「这一行是能点进去的」，不用靠猜
        UIImageView *chev = [[UIImageView alloc] initWithImage:XCSym(@"chevron.right", 11, XCDim2())];
        chev.tag = 4;
        chev.contentMode = UIViewContentModeCenter;
        [row addSubview:chev];

        [self.right addSubview:row];
    }

    UILabel *hdr = (UILabel *)[self.right viewWithTag:8005];
    if (!self.recentDirs.count) {
        hdr.text = @"最近项目";
        UILabel *empty = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
        empty.tag = 8006;
        empty.text = @"还没有最近项目\n点左边「新建项目…」开一个";
        empty.numberOfLines = 2;
        empty.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
        empty.textColor = XCDim2();
        [self.right addSubview:empty];
    } else {
        hdr.text = @"最近项目（双击打开 · 长按删除）";
    }
    [self setNeedsLayout];
}

- (void)tapRow:(UIControl *)row {
    NSInteger i = row.tag - 8200;
    if (i < 0 || (NSUInteger)i >= self.recentDirs.count) return;
    if (self.onPick) self.onPick(self.recentDirs[(NSUInteger)i]);
}

// 只改选中态，不动文件
- (void)selectRowIndex:(NSInteger)i {
    [self selectRowIndex:i animated:YES];
}

- (void)selectRowIndex:(NSInteger)i animated:(BOOL)animated {
    if (i < 0 || (NSUInteger)i >= self.recentDirs.count) return;
    self.selectedIndex = i;
    void (^apply)(void) = ^{
        for (NSUInteger k = 0; k < self.recentDirs.count; k++) {
            UIControl *row = (UIControl *)[self.right viewWithTag:8200 + (NSInteger)k];
            row.backgroundColor = ((NSInteger)k == i) ? XCSel() : [UIColor clearColor];
        }
    };
    if (animated) {
        [UIView animateWithDuration:0.14 delay:0 options:UIViewAnimationOptionBeginFromCurrentState
                         animations:apply completion:nil];
    } else {
        apply();
    }
}

// 按一下先缩一点再回弹，触屏上这就是「我收到了」的反馈
- (void)pulseView:(UIView *)v {
    [UIView animateWithDuration:0.06 delay:0 options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ v.transform = XCScaleT(0.985); }
                     completion:^(BOOL ok) {
        [UIView animateWithDuration:0.12 delay:0 options:UIViewAnimationOptionBeginFromCurrentState
                         animations:^{ v.transform = XCIdentityT(); }
                         completion:nil];
    }];
}

// 单击：只选中 + 一点回弹，给「我收到了」的即时反馈
- (void)onRowSingleTap:(UITapGestureRecognizer *)g {
    NSInteger i = g.view.tag - 8200;
    if (i < 0 || (NSUInteger)i >= self.recentDirs.count) return;
    [self selectRowIndex:i animated:NO];
    [self pulseView:g.view];
}

// 双击：识别到就立刻打开。上一版把 onPick 塞进 0.12s 动画的 completion 里，
// 等于每次双击都先等 120ms 才进项目 —— 这就是「卡手」的来源。
- (void)onRowDoubleTap:(UITapGestureRecognizer *)g {
    NSInteger i = g.view.tag - 8200;
    if (i < 0 || (NSUInteger)i >= self.recentDirs.count) return;
    [self selectRowIndex:i animated:NO];
    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [fb impactOccurred];
    if (self.onPick) self.onPick(self.recentDirs[(NSUInteger)i]);   // 先开，再谈动画
}

- (void)onRowLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    NSInteger i = g.view.tag - 8200;
    if (i < 0 || (NSUInteger)i >= self.recentDirs.count) return;
    [self selectRowIndex:i];
    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [fb impactOccurred];
    if (self.onDelete) self.onDelete(self.recentDirs[(NSUInteger)i]);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = MIN(self.bounds.size.width - 60.0, 780.0);
    CGFloat H = MIN(self.bounds.size.height - 60.0, 440.0);
    if (W < 320) W = self.bounds.size.width - 24.0;
    if (H < 240) H = self.bounds.size.height - 24.0;
    self.panel.frame = CGRectMake(floor((self.bounds.size.width - W) / 2.0),
                                  floor((self.bounds.size.height - H) / 2.0), W, H);

    CGFloat lw = floor(W * 0.44);
    self.left.frame = CGRectMake(0, 0, lw, H);
    self.right.frame = CGRectMake(lw, 0, W - lw, H);

    UIView *line = [self.panel viewWithTag:8010];
    if (!line) {
        line = XCHairline(XCLine());
        line.tag = 8010;
        [self.panel addSubview:line];
    }
    line.frame = CGRectMake(lw, 0, 0.5, H);

    UIView *iconBox = [self.left viewWithTag:8001];
    iconBox.frame = CGRectMake(floor((lw - 92) / 2.0), 56, 92, 92);
    UIImageView *hammer = (UIImageView *)[iconBox viewWithTag:8002];
    hammer.frame = iconBox.bounds;

    UILabel *t = (UILabel *)[self.left viewWithTag:8003];
    t.frame = CGRectMake(0, 160, lw, 30);
    UILabel *v = (UILabel *)[self.left viewWithTag:8004];
    v.frame = CGRectMake(0, 192, lw, 18);

    for (NSUInteger i = 0; i < 3; i++) {
        UIView *b = [self.left viewWithTag:8100 + (NSInteger)i];
        b.frame = CGRectMake(0, H - 150 + i * 38.0, lw, 34);
    }

    UILabel *hdr = (UILabel *)[self.right viewWithTag:8005];
    hdr.frame = CGRectMake(18, 16, self.right.bounds.size.width - 36, 16);

    UILabel *empty = (UILabel *)[self.right viewWithTag:8006];
    if (empty) {
        empty.frame = CGRectMake(18, 46, self.right.bounds.size.width - 36, 44);
    }

    CGFloat y = 40;
    for (NSUInteger i = 0; i < self.recentDirs.count; i++) {
        UIControl *row = (UIControl *)[self.right viewWithTag:8200 + (NSInteger)i];
        row.frame = CGRectMake(8, y, self.right.bounds.size.width - 16, 46);
        UIImageView *ic = (UIImageView *)[row viewWithTag:1];
        ic.frame = CGRectMake(10, 13, 20, 20);
        UILabel *name = (UILabel *)[row viewWithTag:2];
        name.frame = CGRectMake(38, 7, row.bounds.size.width - 74, 17);
        UILabel *path = (UILabel *)[row viewWithTag:3];
        path.frame = CGRectMake(38, 24, row.bounds.size.width - 74, 13);
        UIImageView *chev = (UIImageView *)[row viewWithTag:4];
        chev.frame = CGRectMake(row.bounds.size.width - 26, 16, 14, 14);
        y += 50;
    }
}

@end

@interface XCRootController : UIViewController <UITableViewDataSource, UITableViewDelegate,
                                                UITextViewDelegate, UIScrollViewDelegate,
                                                UITextFieldDelegate>

@property (nonatomic, strong) UIView *header;
@property (nonatomic, strong) UILabel *titleLbl;
@property (nonatomic, strong) UILabel *statusPill;   // 标题栏右侧：就绪 / 构建成功 / 构建失败
@property (nonatomic, strong) UIButton *settingsBtn;    // 标签条右侧「设置」
@property (nonatomic, strong) UIView *compBox;          // 编辑器补全弹窗
@property (nonatomic, strong) NSArray<NSString *> *compItems;
@property (nonatomic, assign) NSRange compRange;
@property (nonatomic, assign) BOOL compVisible;
@property (nonatomic, strong) NSMutableArray<UIButton *> *btns;
@property (nonatomic, assign) NSInteger listMotion;  // +1 进目录 / -1 上级，决定左栏滑入方向
@property (nonatomic, strong) XCWelcomeView *welcome;   // 启动欢迎窗
@property (nonatomic, strong) UITableView *list;
@property (nonatomic, strong) UITextView *editor;
@property (nonatomic, strong) XCGutterView *gutter;
@property (nonatomic, strong) UITextView *console;
@property (nonatomic, strong) UILabel *status;
// Xcode 风格外壳
@property (nonatomic, strong) UIView *navHead;       // 导航栏头部（分段控件）
@property (nonatomic, strong) UISegmentedControl *seg;
@property (nonatomic, strong) UILabel *sectLbl;      // PROJECT / ISSUES
@property (nonatomic, strong) UIView *tabBar;        // 文件标签条
@property (nonatomic, strong) UILabel *tabLbl;       // 当前文件标签
@property (nonatomic, strong) UILabel *crumbLbl;     // 右侧面包屑
@property (nonatomic, strong) UILabel *statusRight;  // 右侧：路线 / SDK
@property (nonatomic, assign) NSInteger navTab;      // 0 文件 1 问题 2 产物
@property (nonatomic, strong) NSMutableArray<UIButton *> *segBtns;

@property (nonatomic, copy)   NSString *listDir;      // 左侧当前目录
@property (nonatomic, copy)   NSString *openFile;     // 当前文件绝对路径
@property (nonatomic, copy)   NSString *projectRoot;  // 当前项目根
@property (nonatomic, strong) NSMutableArray<NSString *> *rows;   // 列表显示项
@property (nonatomic, strong) NSMutableArray<NSString *> *rowPaths;  // 产物页：每行对应的绝对路径
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *problems;
@property (nonatomic, copy) NSString *diagnosticRoot;
@property (nonatomic, strong) NSMutableSet<NSString *> *editedSources;
@property (nonatomic, copy)   NSString *buildArch;      // 传给 xc_build.sh 的 ARCH
@property (nonatomic, copy)   NSString *routeChoice;    // a 原生 / b TheosLab / auto
@property (nonatomic, copy)   NSString *sdkLabel;       // 状态栏显示的 SDK
@property (nonatomic, strong) UIButton *routeBtn;
@property (nonatomic, strong) UIView *consoleHead;   // 调试区标题条
@property (nonatomic, strong) UILabel *consoleTitle;
@property (nonatomic, strong) UIView *vline;         // 左右分栏竖线
@property (nonatomic, assign) BOOL consoleVisible;
@property (nonatomic, assign) BOOL consoleHasOutput;
@property (nonatomic, assign) BOOL checkedOnce;
@property (nonatomic, assign) BOOL dirty;
@property (nonatomic, weak) UIView *dirtyDot;
@property (nonatomic, assign) BOOL building;
@property (nonatomic, assign) BOOL pendingInstall;
@property (nonatomic, assign) BOOL didRestore;      // 界面状态只还原一次
@property (nonatomic, assign) BOOL restoring;       // 还原中别回写状态

// ---- v0.20 Xcode 拟真外壳 ----
@property (nonatomic, strong) UIButton *sideBtn;
@property (nonatomic, strong) UIView *markBox;
@property (nonatomic, strong) UILabel *projLbl;
@property (nonatomic, strong) UIButton *buildBtn;
@property (nonatomic, strong) UIButton *runBtn;
@property (nonatomic, strong) UIButton *consoleBtn;
@property (nonatomic, strong) UIButton *moreBtn;
@property (nonatomic, strong) UIButton *jumpBtn;
@property (nonatomic, strong) UIView *statusDot;
@property (nonatomic, strong) NSMutableArray<UIButton *> *navTabs;
@property (nonatomic, strong) UITextField *filterField;
@property (nonatomic, copy)   NSString *filterText;
@property (nonatomic, strong) UIView *navFoot;
@property (nonatomic, strong) UIScrollView *tabsScroll;
@property (nonatomic, strong) UIView *jumpBar;
@property (nonatomic, strong) NSMutableArray<NSString *> *tabs;
@property (nonatomic, strong) UIView *emptyView;
@property (nonatomic, strong) UIImageView *emptyIcon;
@property (nonatomic, strong) UILabel *emptyTitle;
@property (nonatomic, strong) UILabel *emptyHint;
@property (nonatomic, strong) UIButton *emptyBtn;
@property (nonatomic, strong) UILabel *issueChip;
@property (nonatomic, assign) BOOL sideHidden;
@property (nonatomic, assign) CGFloat lastTabW;

// 动作
- (void)onNew;
- (void)onNavTab:(UIButton *)b;
- (void)refreshNavTabs;
- (void)onFilterChanged;
- (void)onToggleSidebar;
- (void)openTabForPath:(NSString *)path;
- (void)rebuildTabs;
- (void)onTabTap:(UITapGestureRecognizer *)g;
- (void)onCloseTab:(UIButton *)b;
- (void)clearEditor;
- (void)onJumpBar;
- (void)onMore;
- (void)buildEmptyState;
- (void)onSave;
- (void)onBuild;
- (void)onInstall;
- (void)onToggleConsole;
- (void)onClearConsole;
- (void)onCommand;
- (void)onPullRefresh;
- (void)onBecameActive;
- (void)onJumpError;
- (void)onDiag;
- (void)onRoute;
- (void)refreshRouteBtn;
- (NSString *)routeLabel;
- (void)setBuildStatus:(NSString *)text color:(UIColor *)c;
- (void)buildThenInstall:(BOOL)installAfter;
- (void)buildWithoutShell:(BOOL)installAfter;
- (void)buildViaDaemon:(BOOL)installAfter status:(NSDictionary *)st;
- (BOOL)buildDirect:(BOOL)installAfter;
- (void)signWith:(NSString *)ldid
    entitlements:(NSString *)ent
          binary:(NSString *)bin
            then:(void (^)(void))next;
- (void)packageAppAtDir:(NSString *)appDir name:(NSString *)name bundle:(NSString *)bundle;
- (void)finishBuild:(int)status;
- (NSString *)relToRoot:(NSString *)abs;
- (void)onSettings;
- (void)scheduleCompletions;
- (void)updateCompletions;
- (void)hideCompletions;
- (void)onCompTap:(UIButton *)b;
- (void)insertCompletion:(NSString *)s;
- (NSString *)wordBeforeCaret;
- (NSArray<NSString *> *)completionCandidatesFor:(NSString *)prefix;
- (void)buildThenInstall:(BOOL)installAfter;
- (void)doInstall;
- (void)flash:(NSString *)msg;
- (void)applySyntax;
- (void)openFile:(NSString *)path;
- (void)saveIfDirty;
- (void)reloadList;
- (void)updateStatus;
- (void)updateCaret;
- (void)refreshMarkers;
- (void)resetDiagnostics;
- (void)jumpToProblem:(NSDictionary *)problem;
- (void)onGutterTap:(UITapGestureRecognizer *)tap;
- (void)clearConsole;
- (void)setConsoleVisible:(BOOL)v;
- (void)logLine:(NSString *)line color:(UIColor *)color;
- (void)handleOutputLine:(NSString *)line;
- (NSString *)baseEnv;
- (void)runCommand:(NSString *)cmd;
- (BOOL)isHintRow:(NSString *)s;
- (void)runSelfCheck;
- (NSString *)projectRootFor:(NSString *)file;
- (UIButton *)addButton:(NSString *)title action:(SEL)sel;
- (void)promptProjectNameFor:(NSString *)kind;
- (BOOL)validName:(NSString *)s;
- (BOOL)createProject:(NSString *)name kind:(NSString *)kind error:(NSError **)error;
- (BOOL)writeBuiltinProject:(NSString *)name kind:(NSString *)kind at:(NSString *)dst error:(NSError **)error;
- (void)alertTitle:(NSString *)t message:(NSString *)m;
- (void)loadProducts;
- (void)sharePath:(NSString *)path;
- (void)saveUIState;
- (void)restoreUIState;
- (void)onEnterBackground:(NSNotification *)n;
- (void)createProjectFromWizard:(NSString *)name kind:(NSString *)kind
                         bundle:(NSString *)bundle minios:(NSString *)minios;
- (BOOL)createProject:(NSString *)name kind:(NSString *)kind bundle:(NSString *)bundle
               minios:(NSString *)minios error:(NSError **)error;

@end

@implementation XCRootController

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = XCBg();
    XCInitRoots();

    self.rows      = [NSMutableArray array];
    self.rowPaths  = [NSMutableArray array];
    self.problems  = [NSMutableArray array];
    self.btns      = [NSMutableArray array];
    self.listDir   = XCRootDir;
    self.buildArch = @"arm64";
    // 路线：读界面/CLI 存下的选择，默认自动
    NSString *rc = XCReadText(XCRouteChoicePath());
    rc = [(rc ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    self.routeChoice = ([rc isEqualToString:@"a"] || [rc isEqualToString:@"b"]) ? rc : @"auto";
    NSString *sc = XCReadText(@"/var/jb/opt/xcpad/sdk.choice");
    sc = [(sc ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    self.sdkLabel = sc.length ? [NSString stringWithFormat:@"SDK %@", [sc lastPathComponent]]
                              : @"SDK 自动";

    // ---- 顶栏（Xcode 单行工具条）----
    self.header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.header.backgroundColor = XCBar();
    [self.view addSubview:self.header];

    UIView *hline = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    hline.backgroundColor = XCLine();
    hline.tag = 9101;
    [self.header addSubview:hline];

    // 左：侧栏开关 + 应用标记 + 项目名 / 路径
    self.sideBtn = XCIconBtn(@"sidebar.left", 14, XCDim(), self, @selector(onToggleSidebar));
    [self.header addSubview:self.sideBtn];

    self.markBox = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.markBox.backgroundColor = XCAccent();
    self.markBox.layer.cornerRadius = 5;
    self.markBox.clipsToBounds = YES;
    [self.header addSubview:self.markBox];

    UILabel *mark = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    mark.text = @"X";
    mark.font = [UIFont systemFontOfSize:11 weight:UIFontWeightHeavy];
    mark.textColor = [UIColor whiteColor];
    mark.textAlignment = NSTextAlignmentCenter;
    mark.tag = 9102;
    [self.markBox addSubview:mark];

    self.projLbl = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.projLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    self.projLbl.textColor = XCText();
    self.projLbl.text = @"XCPad";
    self.projLbl.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.header addSubview:self.projLbl];

    self.titleLbl = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.titleLbl.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightRegular];
    self.titleLbl.textColor = XCDim();
    self.titleLbl.text = XCVer;
    self.titleLbl.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [self.header addSubview:self.titleLbl];

    // 中：构建 / 运行（Xcode 的 Product 组）
    self.buildBtn = XCIconBtn(@"hammer.fill", 14, XCText(), self, @selector(onBuild));
    [self.header addSubview:self.buildBtn];
    self.runBtn = XCIconBtn(@"play.fill", 14, XCOk(), self, @selector(onInstall));
    [self.header addSubview:self.runBtn];

    // 路线选择器（Xcode 那个 scheme 下拉）
    self.routeBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    self.routeBtn.backgroundColor = XCTabOn();
    self.routeBtn.layer.cornerRadius = 6;
    self.routeBtn.layer.borderWidth = 0.5;
    self.routeBtn.layer.borderColor = XCLine().CGColor;
    self.routeBtn.titleLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    [self.routeBtn setTitleColor:XCText() forState:UIControlStateNormal];
    [self.routeBtn addTarget:self action:@selector(onRoute) forControlEvents:UIControlEventTouchUpInside];
    [self.header addSubview:self.routeBtn];
    [self refreshRouteBtn];

    // 右：状态灯 + 文字 + 调试区 / 更多
    self.statusDot = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.statusDot.backgroundColor = XCDim2();
    self.statusDot.layer.cornerRadius = 3.5;
    [self.header addSubview:self.statusDot];

    self.statusPill = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.statusPill.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightMedium];
    self.statusPill.textColor = XCDim();
    self.statusPill.textAlignment = NSTextAlignmentRight;
    self.statusPill.text = @"就绪";
    [self.header addSubview:self.statusPill];

    self.consoleBtn = XCIconBtn(@"rectangle.bottomthird.inset.filled", 14, XCDim(), self, @selector(onToggleConsole));
    [self.header addSubview:self.consoleBtn];

    self.moreBtn = XCIconBtn(@"ellipsis.circle", 15, XCDim(), self, @selector(onMore));
    [self.header addSubview:self.moreBtn];

    // ---- 左栏：图标分段 + 过滤条（Xcode Navigator）----
    self.navHead = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.navHead.backgroundColor = XCNav();
    [self.view addSubview:self.navHead];

    self.navTabs = [NSMutableArray array];
    NSArray<NSString *> *navSyms = @[@"folder.fill", @"exclamationmark.triangle.fill", @"shippingbox.fill"];
    NSArray<NSString *> *navTips = @[@"项目文件", @"问题", @"产物"];
    for (NSInteger i = 0; i < (NSInteger)navSyms.count; i++) {
        UIButton *b = XCIconBtn(navSyms[(NSUInteger)i], 13, XCDim2(), self, @selector(onNavTab:));
        b.tag = 100 + i;
        b.accessibilityLabel = navTips[(NSUInteger)i];
        [self.navHead addSubview:b];
        [self.navTabs addObject:b];
    }
    [self refreshNavTabs];

    UIButton *bReload = XCIconBtn(@"arrow.clockwise", 12, XCDim2(), self, @selector(onPullRefresh));
    bReload.tag = 9201;
    [self.navHead addSubview:bReload];

    self.filterField = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.filterField.delegate = self;
    self.filterField.backgroundColor = XCBg();
    self.filterField.layer.cornerRadius = 5;
    self.filterField.layer.borderWidth = 0.5;
    self.filterField.layer.borderColor = XCLine().CGColor;
    self.filterField.textColor = XCText();
    self.filterField.font = [UIFont systemFontOfSize:11];
    self.filterField.returnKeyType = UIReturnKeyDone;
    self.filterField.clearButtonMode = UITextFieldViewModeWhileEditing;
    self.filterField.autocorrectionType = UITextAutocorrectionTypeNo;
    self.filterField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.filterField.attributedPlaceholder =
        [[NSAttributedString alloc] initWithString:@"过滤"
                                        attributes:@{NSForegroundColorAttributeName : XCDim2()}];
    UIImageView *mag = [[UIImageView alloc] initWithImage:XCSym(@"magnifyingglass", 10, XCDim2())];
    mag.contentMode = UIViewContentModeCenter;
    mag.frame = CGRectMake(0, 0, 22, 22);
    self.filterField.leftView = mag;
    self.filterField.leftViewMode = UITextFieldViewModeAlways;
    [self.filterField addTarget:self action:@selector(onFilterChanged)
               forControlEvents:UIControlEventEditingChanged];
    [self.navHead addSubview:self.filterField];

    // 左栏底部工具条（Xcode Navigator 底部的 ＋）
    self.navFoot = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.navFoot.backgroundColor = XCNav();
    [self.view addSubview:self.navFoot];
    UIView *footHair = XCHairline(XCLine());
    footHair.tag = 9202;
    [self.navFoot addSubview:footHair];
    UIButton *bAdd = XCIconBtn(@"plus", 13, XCDim(), self, @selector(onNew));
    bAdd.tag = 9203;
    [self.navFoot addSubview:bAdd];

    self.sectLbl = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.sectLbl.font = [UIFont systemFontOfSize:10 weight:UIFontWeightSemibold];
    self.sectLbl.textColor = XCDim();
    self.sectLbl.text = @"PROJECT";
    self.sectLbl.backgroundColor = XCNavHead();
    [self.view addSubview:self.sectLbl];

    // ---- 文件树 ----
    self.list = [[UITableView alloc] initWithFrame:CGRectMake(0, 0, 0, 0) style:UITableViewStylePlain];
    self.list.dataSource = self;
    self.list.delegate = self;
    self.list.backgroundColor = XCNav();
    self.list.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.list.separatorInset = UIEdgeInsetsMake(0, 14, 0, 0);
    self.list.rowHeight = 31;
    self.list.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    if (@available(iOS 11.0, *)) self.list.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.view addSubview:self.list];

    // 左栏和欢迎页同一套点法：单击只选中，双击才进入目录 / 打开文件
    UITapGestureRecognizer *listTwo =
        [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onListDoubleTap:)];
    listTwo.numberOfTapsRequired = 2;
    [self.list addGestureRecognizer:listTwo];

    // 长按：文件信息 / 删除（和欢迎页长按删除同一套肌肉记忆）
    UILongPressGestureRecognizer *listLong =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onListLongPress:)];
    listLong.minimumPressDuration = 0.6;
    [self.list addGestureRecognizer:listLong];

    UIRefreshControl *refresh = [[UIRefreshControl alloc] init];
    [refresh addTarget:self action:@selector(onPullRefresh) forControlEvents:UIControlEventValueChanged];
    self.list.refreshControl = refresh;

    // 左右分栏竖线：没有它，空编辑区跟左边糊成一整片黑
    self.vline = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.vline.backgroundColor = XCLine();
    [self.view addSubview:self.vline];

    // ---- 编辑区：文件标签条 + 跳转条 ----
    self.tabBar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.tabBar.backgroundColor = XCBar();
    [self.view addSubview:self.tabBar];

    self.tabsScroll = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.tabsScroll.showsHorizontalScrollIndicator = NO;
    self.tabsScroll.alwaysBounceHorizontal = YES;
    [self.tabBar addSubview:self.tabsScroll];

    self.jumpBar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.jumpBar.backgroundColor = XCNav();
    [self.tabBar addSubview:self.jumpBar];

    self.crumbLbl = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.crumbLbl.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
    self.crumbLbl.textColor = [UIColor colorWithWhite:0.69 alpha:1];
    self.crumbLbl.textAlignment = NSTextAlignmentLeft;
    self.crumbLbl.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.crumbLbl.text = @"没有打开的文件";
    [self.jumpBar addSubview:self.crumbLbl];

    self.jumpBtn = XCIconBtn(@"chevron.down", 9, XCDim2(), self, @selector(onJumpBar));
    [self.jumpBar addSubview:self.jumpBtn];

    self.settingsBtn = XCIconBtn(@"gearshape", 13, XCDim(), self, @selector(onSettings));
    [self.tabBar addSubview:self.settingsBtn];

    self.emptyView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.emptyView.backgroundColor = XCBg();
    [self.view addSubview:self.emptyView];
    [self buildEmptyState];

    // 补全弹窗（浮在编辑器上面，按光标定位）
    self.compBox = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 210, 100)];
    self.compBox.backgroundColor = XCBar2();
    self.compBox.layer.cornerRadius = 6;
    self.compBox.layer.borderWidth = 0.5;
    self.compBox.layer.borderColor = XCLine().CGColor;
    self.compBox.clipsToBounds = YES;
    self.compBox.hidden = YES;
    [self.view addSubview:self.compBox];

    // ---- 行号 + 编辑器 ----
    self.gutter = [[XCGutterView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.gutter.backgroundColor = XCBg();
    self.gutter.contentMode = UIViewContentModeRedraw;
    [self.gutter addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onGutterTap:)]];
    [self.view addSubview:self.gutter];

    self.editor = [[UITextView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.editor.delegate = self;
    UIFont *mono = [UIFont fontWithName:@"Menlo" size:13];
    if (!mono) mono = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    self.editor.font = mono;
    self.editor.autocorrectionType = UITextAutocorrectionTypeNo;
    self.editor.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.editor.spellCheckingType = UITextSpellCheckingTypeNo;
    self.editor.smartQuotesType = UITextSmartQuotesTypeNo;
    self.editor.smartDashesType = UITextSmartDashesTypeNo;
    self.editor.smartInsertDeleteType = UITextSmartInsertDeleteTypeNo;
    self.editor.textContainerInset = UIEdgeInsetsMake(8, 6, 8, 6);
    self.editor.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    self.editor.opaque = NO;
    self.editor.backgroundColor = UIColor.clearColor;
    self.editor.textColor = XCText();
    self.editor.tintColor = XCAccent();
    self.editor.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    [self.view addSubview:self.editor];
    self.gutter.textView = self.editor;

    // ---- 调试区（控制台）----
    self.console = [[UITextView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.console.editable = NO;
    self.console.selectable = YES;
    self.console.backgroundColor = [UIColor colorWithRed:0.0824 green:0.0824 blue:0.1020 alpha:1];
    self.console.textColor = [UIColor colorWithRed:0.8118 green:0.8471 blue:0.8902 alpha:1];
    self.console.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
    self.console.textContainerInset = UIEdgeInsetsMake(6, 8, 6, 8);
    self.console.indicatorStyle = UIScrollViewIndicatorStyleWhite;
    self.console.hidden = YES;
    if (@available(iOS 11.0, *)) self.console.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.view addSubview:self.console];

    // 调试区标题条：空面板也要看得出是「调试区」，否则就是一块黑
    self.consoleHead = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.consoleHead.backgroundColor = XCBar();
    self.consoleHead.hidden = YES;
    [self.view addSubview:self.consoleHead];

    self.consoleTitle = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.consoleTitle.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightSemibold];
    self.consoleTitle.textColor = XCDim();
    self.consoleTitle.text = @"调试区 · 构建输出";
    [self.consoleHead addSubview:self.consoleTitle];

    UIButton *bClearLog = XCIconBtn(@"trash", 11, XCDim(), self, @selector(onClearConsole));
    bClearLog.tag = 9301;
    [self.consoleHead addSubview:bClearLog];

    UIButton *bHideLog = XCIconBtn(@"chevron.down", 11, XCDim(), self, @selector(onToggleConsole));
    bHideLog.tag = 9302;
    [self.consoleHead addSubview:bHideLog];

    self.issueChip = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.issueChip.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightMedium];
    self.issueChip.adjustsFontSizeToFitWidth = YES;
    self.issueChip.minimumScaleFactor = 0.82;
    self.issueChip.textColor = XCDim2();
    self.issueChip.text = @"无问题";
    self.issueChip.accessibilityLabel = @"无问题";
    [self.consoleHead addSubview:self.issueChip];

    // ---- 状态栏 ----
    self.status = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.status.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightRegular];
    self.status.textColor = XCDim();
    self.status.text = @"就绪";
    [self.view addSubview:self.status];

    self.statusRight = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.statusRight.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightRegular];
    self.statusRight.textColor = XCDim();
    self.statusRight.textAlignment = NSTextAlignmentRight;
    [self.view addSubview:self.statusRight];

    self.emptyView.hidden = NO;

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onBecameActive)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
    // 切后台 / 失活 / 被杀之前都存一份界面状态，下次打开回到同一页
    for (NSString *n in @[UIApplicationDidEnterBackgroundNotification,
                          UIApplicationWillResignActiveNotification,
                          UIApplicationWillTerminateNotification]) {
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onEnterBackground:)
                                                     name:n
                                                   object:nil];
    }

    // 后加的视图会盖住先加的：空状态和补全弹窗必须提到最上层，
    // 否则编辑器（有自己的底色）把它们整个挡住
    [self.view bringSubviewToFront:self.emptyView];

    // 欢迎层：启动就挂上去，盖住整个编辑区；点了东西才收
    [self ensureWelcome];
    if (self.welcome && !self.welcome.hidden) {
        CGFloat top = self.header.hidden ? 0.0
                                         : (self.header.frame.origin.y + self.header.frame.size.height);
        self.welcome.frame = CGRectMake(0, top, self.view.bounds.size.width,
                                        self.view.bounds.size.height - top);
        [self.view bringSubviewToFront:self.welcome];
        [self.welcome updateRecents:XCRecents()];
    }
    [self.view bringSubviewToFront:self.compBox];

    [self reloadList];
    [self updateStatus];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // 还原上次打开的页面（项目目录 / 分段页 / 打开的文件 / 光标 / 滚动 / 调试区）
    if (!self.didRestore) {
        self.didRestore = YES;
        [self restoreUIState];
    }
    if (!self.checkedOnce) {
        self.checkedOnce = YES;
        [self runSelfCheck];
    }
    // 命令行在别处新建 / 删了项目，回到 App 能马上看到
    [self reloadList];
}

// 一进来就把自己交代清楚：版本 / 根目录 / 工具链在不在。截图就能定位问题
- (void)runSelfCheck {
    NSString *clangPath = XCFindTool(@[@"clang", @"clang-14", @"clang-16", @"clang-17"]);
    [self logLine:[NSString stringWithFormat:@"XCPad %@", XCVer] color:XCDim()];
    [self logLine:[NSString stringWithFormat:@"根目录 %@（%@）", XCRootDir, gRootNote ?: @"?"]
            color:XCDim()];
    [self logLine:XCEnvReport() color:(clangPath ? XCDim() : [UIColor systemRedColor])];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *st = [XCXcpd probe:0.8];
        NSString *msg = st ? [NSString stringWithFormat:@"xcpd   √ 127.0.0.1:8231（clang=%@）",
                                                    st[@"clang"] ?: @"?"]
                           : @"xcpd   × 没开（起不了 sh 时就靠它：xcp-serve start）";
        dispatch_async(dispatch_get_main_queue(), ^{
            [self logLine:msg color:st ? XCDim() : [UIColor systemRedColor]];
        });
    });
}

- (UIButton *)addButton:(NSString *)title action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:XCText() forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    b.backgroundColor = XCBar2();
    b.layer.cornerRadius = 6;
    b.layer.borderWidth = 0.5;
    b.layer.borderColor = XCLine().CGColor;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    [self.header addSubview:b];
    [self.btns addObject:b];
    return b;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];

    CGFloat W = self.view.bounds.size.width;
    CGFloat H = self.view.bounds.size.height;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat toolH = 46, segH = 30, filterH = 26, footH = 26, sectH = 18;
    CGFloat tabH = 32, jumpH = 26, statusH = 24, gutterW = 44;
    CGFloat pixel = 1.0 / MAX(1.0, self.traitCollection.displayScale);
    CGFloat sideW = self.sideHidden ? 0 : (W < 480 ? 154 : (W < 700 ? 190 : 250));
    CGFloat chromeH = tabH + jumpH + pixel;
    CGFloat consoleH = self.consoleVisible ? MIN(260, H * 0.28) : 0;
    CGFloat bodyTop = safe.top + toolH;
    CGFloat bodyBottom = H - safe.bottom - statusH;
    CGFloat fullH = MAX(120, bodyBottom - bodyTop);
    CGFloat bodyH = MAX(120, fullH - consoleH);
    CGFloat pad = 10;

    // ===== 顶栏 =====
    self.header.frame = CGRectMake(0, safe.top, W, toolH);
    UIView *hline = [self.header viewWithTag:9101];
    hline.frame = CGRectMake(0, toolH - pixel, W, pixel);

    // 右组从右往左排
    CGFloat x = W - pad - 28;
    self.moreBtn.frame = CGRectMake(x, (toolH - 28) * 0.5, 28, 28);
    x -= 32;
    self.consoleBtn.frame = CGRectMake(x, (toolH - 28) * 0.5, 28, 28);
    x -= 12;
    BOOL showRoute = W >= 560;
    CGFloat pillMax = W < 420 ? 72 : (W < 700 ? 116 : 168);
    CGFloat pillW = MIN(pillMax, MAX(36, ceil([self.statusPill sizeThatFits:CGSizeMake(240, toolH)].width)));
    self.statusPill.frame = CGRectMake(x - pillW, 0, pillW, toolH);
    x -= (pillW + 9);
    self.statusDot.frame = CGRectMake(x - 7, (toolH - 7) * 0.5, 7, 7);
    CGFloat rightStart = x - 10;

    // 左组
    self.sideBtn.frame = CGRectMake(pad, (toolH - 28) * 0.5, 28, 28);
    CGFloat cur = ((self.sideBtn.frame).origin.x + (self.sideBtn.frame).size.width) + 8;
    self.markBox.frame = CGRectMake(cur, (toolH - 20) * 0.5, 20, 20);
    ((UILabel *)[self.markBox viewWithTag:9102]).frame = self.markBox.bounds;
    self.markBox.hidden = (W < 520);
    cur = self.markBox.hidden ? cur : ((self.markBox.frame).origin.x + (self.markBox.frame).size.width) + 9;

    // 中组贴住右组
    CGFloat routeW = showRoute ? 96 : 0;
    CGFloat groupW = 59 + (showRoute ? 18 + routeW : 0);
    CGFloat midStart = rightStart - groupW;
    CGFloat mx = midStart;
    self.buildBtn.frame = CGRectMake(mx, (toolH - 28) * 0.5, 28, 28);
    mx += 31;
    self.runBtn.frame = CGRectMake(mx, (toolH - 28) * 0.5, 28, 28);
    mx += 28 + 9;
    UIView *sep2 = [self.header viewWithTag:9103];
    if (!sep2) {
        sep2 = XCHairline(XCLine());
        sep2.tag = 9103;
        [self.header addSubview:sep2];
    }
    sep2.hidden = !showRoute;
    sep2.frame = CGRectMake(mx, 13, pixel, toolH - 26);
    mx += 9;
    self.routeBtn.frame = CGRectMake(mx, (toolH - 26) * 0.5, routeW, 26);
    self.routeBtn.hidden = !showRoute;

    // 项目名 + 路径（挤到中组左边的空间里）
    CGFloat nameW = MAX(0, midStart - cur - 10);
    self.projLbl.hidden = nameW < 36;
    self.projLbl.frame = CGRectMake(cur, nameW < 96 ? 14 : 6, nameW, 17);
    self.titleLbl.frame = CGRectMake(cur, 23, nameW, 13);
    self.titleLbl.hidden = (nameW < 96);

    // ===== 左栏 =====
    self.navHead.frame = CGRectMake(0, bodyTop, sideW, segH + filterH);
    self.navHead.hidden = (sideW == 0);
    CGFloat ix = 6;
    for (UIButton *b in self.navTabs) {
        b.frame = CGRectMake(ix, 2, 30, segH - 4);
        ix += 30;
    }
    UIButton *rl = (UIButton *)[self.navHead viewWithTag:9201];
    rl.frame = CGRectMake(sideW - 32, 2, 28, segH - 4);
    self.filterField.frame = CGRectMake(8, segH, MAX(0, sideW - 16), filterH - 6);

    self.sectLbl.frame = CGRectMake(10, bodyTop + segH + filterH, MAX(0, sideW - 20), sectH);
    self.sectLbl.hidden = (sideW == 0);
    CGFloat footTop = bodyBottom - footH;
    self.list.frame = CGRectMake(0, bodyTop + segH + filterH + sectH, sideW,
                                 MAX(0, footTop - (bodyTop + segH + filterH + sectH)));
    self.list.hidden = (sideW == 0);
    self.navFoot.frame = CGRectMake(0, footTop, sideW, footH);
    self.navFoot.hidden = (sideW == 0);
    UIView *footHair = [self.navFoot viewWithTag:9202];
    footHair.frame = CGRectMake(0, 0, sideW, 0.5);
    UIButton *bAdd = (UIButton *)[self.navFoot viewWithTag:9203];
    bAdd.frame = CGRectMake(6, 4, 28, footH - 8);
    self.vline.frame = CGRectMake(MAX(0, sideW - pixel), bodyTop, pixel, fullH);
    self.vline.hidden = (sideW == 0);

    // ===== 编辑区 =====
    CGFloat edX = sideW;
    CGFloat edW = MAX(60, W - edX);
    self.tabBar.frame = CGRectMake(edX, bodyTop, edW, chromeH);
    self.tabsScroll.frame = CGRectMake(0, 0, MAX(40, edW - 38), tabH);
    self.settingsBtn.frame = CGRectMake(edW - 34, (tabH - 28) * 0.5, 28, 28);
    self.jumpBar.frame = CGRectMake(0, tabH + pixel, edW, jumpH);
    self.crumbLbl.frame = CGRectMake(12, 0, MAX(40, edW - 42), jumpH);
    self.jumpBtn.frame = CGRectMake(edW - 26, (jumpH - 14) * 0.5, 16, 14);

    CGFloat edTop = bodyTop + chromeH;
    CGFloat edH = MAX(40, bodyH - chromeH);
    self.gutter.numberWidth = gutterW;
    self.gutter.frame = CGRectMake(edX, edTop, edW, edH);
    self.editor.frame = CGRectMake(edX + gutterW, edTop, MAX(40, edW - gutterW), edH);

    self.emptyView.frame = CGRectMake(edX, edTop, edW, edH);
    CGFloat ecx = edW * 0.5;
    self.emptyIcon.frame = CGRectMake(ecx - 22, edH * 0.5 - 80, 44, 44);
    self.emptyTitle.frame = CGRectMake(20, edH * 0.5 - 24, edW - 40, 22);
    self.emptyHint.frame = CGRectMake(20, edH * 0.5 + 2, edW - 40, 34);
    self.emptyBtn.frame = CGRectMake(ecx - 58, edH * 0.5 + 44, 116, 30);

    // 标签条宽度变了才重建（避免每次布局都拆一遍视图）
    if (self.lastTabW - edW > 0.5 || edW - self.lastTabW > 0.5) {
        self.lastTabW = edW;
        [self rebuildTabs];
    }

    // ===== 调试区（只占右半边）=====
    CGFloat consoleTop = bodyBottom - consoleH;
    self.consoleHead.frame = CGRectMake(edX, consoleTop, edW, consoleH > 0 ? 26 : 0);
    self.consoleHead.hidden = (consoleH <= 0);
    self.consoleTitle.text = edW >= 360 ? @"调试区 · 构建输出" : @"调试区";
    CGFloat titleW = edW >= 360 ? 100 : (edW >= 245 ? 38 : 0);
    self.consoleTitle.hidden = titleW == 0;
    self.consoleTitle.frame = CGRectMake(10, 0, titleW, 26);
    CGFloat issueX = titleW ? titleW + 20 : 8;
    self.issueChip.frame = CGRectMake(issueX, 0, MAX(0, edW - issueX - 92), 26);
    UIButton *bc = (UIButton *)[self.consoleHead viewWithTag:9301];
    bc.frame = CGRectMake(edW - 88, 0, 40, 26);
    UIButton *bh = (UIButton *)[self.consoleHead viewWithTag:9302];
    bh.frame = CGRectMake(edW - 44, 0, 40, 26);
    self.console.frame = CGRectMake(edX, consoleTop + 26, edW, MAX(0, consoleH - 26));
    self.console.hidden = (consoleH <= 0);

    // ===== 状态栏 =====
    CGFloat infoW = W < 600 ? 0 : MIN(326, floor(W * 0.40));
    self.statusRight.hidden = !infoW;
    self.status.frame = CGRectMake(10, H - safe.bottom - statusH, W - 20 - infoW, statusH);
    self.statusRight.frame = CGRectMake(W - infoW, H - safe.bottom - statusH, MAX(0, infoW - 10), statusH);
}


- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

#pragma mark - 导航栏切换

- (void)onNavTab:(UIButton *)b {
    self.navTab = b.tag - 100;
    if (self.navTab < 0 || self.navTab > 2) self.navTab = 0;
    [self refreshNavTabs];
    [self reloadList];
    [self saveUIState];
}

- (void)refreshNavTabs {
    NSArray<NSString *> *syms = @[@"folder.fill", @"exclamationmark.triangle.fill", @"shippingbox.fill"];
    for (NSUInteger i = 0; i < self.navTabs.count; i++) {
        UIButton *b = self.navTabs[i];
        BOOL on = ((NSInteger)i == self.navTab);
        [b setImage:XCSym(syms[i], 13, on ? XCAccent() : XCDim2()) forState:UIControlStateNormal];
        b.backgroundColor = on ? XCTabOn() : [UIColor clearColor];
    }
}

- (void)onFilterChanged {
    self.filterText = self.filterField.text;
    [self reloadList];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

- (void)onToggleSidebar {
    self.sideHidden = !self.sideHidden;
    [self.view setNeedsLayout];
    [UIView animateWithDuration:0.18 animations:^{ [self.view layoutIfNeeded]; }];
}

// ---- 文件标签（多标签，最多 8 个）----
- (void)openTabForPath:(NSString *)path {
    if (!path.length) return;
    if (!self.tabs) self.tabs = [NSMutableArray array];
    [self.tabs removeObject:path];
    [self.tabs insertObject:path atIndex:0];
    while (self.tabs.count > 8) [self.tabs removeLastObject];
    [self rebuildTabs];
}

- (void)rebuildTabs {
    if (!self.tabsScroll) return;
    for (UIView *v in [self.tabsScroll.subviews copy]) [v removeFromSuperview];
    CGFloat h = MAX(24, self.tabsScroll.bounds.size.height);
    CGFloat pixel = 1.0 / MAX(1.0, self.traitCollection.displayScale);
    CGRect activeRect = CGRectNull;
    CGFloat x = 0;
    for (NSUInteger i = 0; i < self.tabs.count; i++) {
        NSString *p = self.tabs[i];
        BOOL active = [p isEqualToString:self.openFile ?: @""];
        UIFont *font = [UIFont systemFontOfSize:12 weight:active ? UIFontWeightSemibold : UIFontWeightRegular];
        CGFloat textW = ceil([p.lastPathComponent sizeWithAttributes:@{NSFontAttributeName:font}].width);
        CGFloat w = MIN(220, MAX(104, textW + (active ? 68 : 56)));
        UIView *tab = [[UIView alloc] initWithFrame:CGRectMake(x, 0, w, h)];
        tab.backgroundColor = active ? XCBg() : [UIColor clearColor];
        tab.tag = 500 + (NSInteger)i;
        if (active) {
            activeRect = tab.frame;
            UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(w - 36, (h - 6) / 2, 6, 6)];
            dot.layer.cornerRadius = 3;
            dot.backgroundColor = XCText();
            dot.hidden = !self.dirty;
            [tab addSubview:dot];
            self.dirtyDot = dot;
            UIView *top = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 1.5)];
            top.backgroundColor = XCAccent();
            [tab addSubview:top];
        }
        UIImageView *iv = [[UIImageView alloc] initWithImage:
                           XCSym(XCFileSymbol(p.lastPathComponent), 10, XCFileTint(p.lastPathComponent))];
        iv.contentMode = UIViewContentModeCenter;
        iv.frame = CGRectMake(9, (h - 13) * 0.5, 13, 13);
        [tab addSubview:iv];

        UILabel *lb = [[UILabel alloc] initWithFrame:CGRectMake(26, 0, w - (active ? 66 : 54), h)];
        lb.text = p.lastPathComponent;
        lb.font = font;
        lb.textColor = active ? XCText() : [UIColor colorWithWhite:0.68 alpha:1];
        lb.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [tab addSubview:lb];

        UIButton *cl = XCIconBtn(@"xmark", 8, XCDim2(), self, @selector(onCloseTab:));
        cl.tag = 500 + (NSInteger)i;
        cl.frame = CGRectMake(w - 28, 0, 28, h);
        cl.accessibilityLabel = [@"关闭 " stringByAppendingString:p.lastPathComponent];
        [tab addSubview:cl];

        UIView *hair = XCHairline(XCLine());
        hair.frame = CGRectMake(w - pixel, 0, pixel, h);
        [tab addSubview:hair];

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                             action:@selector(onTabTap:)];
        [tab addGestureRecognizer:tap];
        [self.tabsScroll addSubview:tab];
        x += w;
    }
    self.tabsScroll.contentSize = CGSizeMake(MAX(x, self.tabsScroll.bounds.size.width), h);
    if (!CGRectIsNull(activeRect)) [self.tabsScroll scrollRectToVisible:activeRect animated:NO];
}

- (void)onTabTap:(UITapGestureRecognizer *)g {
    NSInteger i = g.view.tag - 500;
    if (i < 0 || i >= (NSInteger)self.tabs.count) return;
    NSString *p = self.tabs[(NSUInteger)i];
    if (![p isEqualToString:self.openFile ?: @""]) [self openFile:p];
}

- (void)onCloseTab:(UIButton *)b {
    NSInteger i = b.tag - 500;
    if (i < 0 || i >= (NSInteger)self.tabs.count) return;
    [self saveIfDirty];
    NSString *p = self.tabs[(NSUInteger)i];
    [self.tabs removeObjectAtIndex:(NSUInteger)i];
    if ([p isEqualToString:self.openFile ?: @""]) {
        if (i < (NSInteger)self.tabs.count) {
            [self openFile:self.tabs[(NSUInteger)i]];
        } else if (self.tabs.count) {
            [self openFile:self.tabs.firstObject];
        } else {
            [self clearEditor];
        }
    }
    [self rebuildTabs];
}

- (void)clearEditor {
    self.openFile = nil;
    self.projectRoot = nil;
    self.dirty = NO; self.dirtyDot.hidden = YES;
    self.editor.text = @"";
    self.gutter.lineStarts = nil;
    self.gutter.markers = nil;
    self.crumbLbl.text = @"没有打开的文件";
    self.emptyView.hidden = NO;
    self.gutter.hidden = YES;
    if (self.navTab == 0) [self.list reloadData];
    [self applySyntax];
    [self.gutter setNeedsDisplay];
    [self updateStatus];
    [self rebuildTabs];
    [self saveUIState];
}

// ---- 跳转条：列出同目录文件，直接跳 ----
- (void)onJumpBar {
    if (!self.openFile) { [self flash:@"没打开文件"]; return; }
    NSString *dir = [self.openFile stringByDeletingLastPathComponent];
    NSMutableArray<NSString *> *files = [NSMutableArray array];
    for (NSString *n in XCList(dir)) {
        if ([n hasPrefix:@"."]) continue;
        NSString *full = [dir stringByAppendingPathComponent:n];
        if (!XCIsDir(full)) [files addObject:full];
    }
    if (!files.count) { [self flash:@"这层没有别的文件"]; return; }
    NSMutableArray *titles = [NSMutableArray array];
    for (NSString *f in files) {
        BOOL cur = [f isEqualToString:self.openFile ?: @""];
        [titles addObject:[NSString stringWithFormat:@"%@%@", cur ? @"✓ " : @"", [f lastPathComponent]]];
    }
    __weak typeof(self) ws = self;
    XCShowSheet(self, dir, nil, titles, nil, nil, nil, ^(NSInteger i) {
        __strong typeof(ws) s = ws;
        if (!s) return;
        if (i >= 0 && (NSUInteger)i < files.count) [s openFile:files[(NSUInteger)i]];
    }, nil);
}

// ---- 顶栏「⋯」：Xcode 里分散在菜单里的那些命令 ----
- (void)onMore {
    NSArray *items = @[@"保存（⌘S）", @"安装到设备", @"运行命令…", @"诊断", @"设置"];
    if (self.routeBtn.hidden) items = [items arrayByAddingObject:@"选择编译路线…"];
    __weak typeof(self) ws = self;
    XCShowSheet(self, nil, nil, items, nil, nil, nil, ^(NSInteger i) {
        __strong typeof(ws) s = ws;
        if (!s) return;
        switch (i) {
            case 0: [s onSave]; break;
            case 1: [s onInstall]; break;
            case 2: [s onCommand]; break;
            case 3: [s onDiag]; break;
            case 5: [s onRoute]; break;
            default: [s onSettings]; break;
        }
    }, nil);
}

- (void)buildEmptyState {
    self.emptyIcon = [[UIImageView alloc] initWithImage:XCSym(@"doc.text.magnifyingglass", 38, XCDim2())];
    self.emptyIcon.contentMode = UIViewContentModeCenter;
    [self.emptyView addSubview:self.emptyIcon];

    self.emptyTitle = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.emptyTitle.text = @"没有打开的编辑器";
    self.emptyTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    self.emptyTitle.textColor = XCDim();
    self.emptyTitle.textAlignment = NSTextAlignmentCenter;
    [self.emptyView addSubview:self.emptyTitle];

    self.emptyHint = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
    self.emptyHint.text = @"在左边挑一个文件，或用左下角 ＋ 新建项目";
    self.emptyHint.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
    self.emptyHint.textColor = XCDim2();
    self.emptyHint.textAlignment = NSTextAlignmentCenter;
    self.emptyHint.numberOfLines = 2;
    [self.emptyView addSubview:self.emptyHint];

    self.emptyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.emptyBtn setTitle:@"新建项目" forState:UIControlStateNormal];
    self.emptyBtn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    self.emptyBtn.tintColor = XCAccent();
    self.emptyBtn.layer.cornerRadius = 6;
    self.emptyBtn.layer.borderWidth = 0.5;
    self.emptyBtn.layer.borderColor = XCAccent().CGColor;
    [self.emptyBtn addTarget:self action:@selector(onNew) forControlEvents:UIControlEventTouchUpInside];
    [self.emptyView addSubview:self.emptyBtn];
}


- (void)ensureWelcome {
    if (self.welcome) return;
    self.welcome = [[XCWelcomeView alloc] initWithFrame:self.view.bounds];
    __weak typeof(self) ws = self;
    self.welcome.onNew = ^{
        __strong typeof(ws) s = ws;
        if (!s) return;
        [s dismissWelcome];
        [s onNew];
    };
    self.welcome.onClone = ^{
        __strong typeof(ws) s = ws;
        if (s) [s alertTitle:@"克隆 Git 仓库"
                     message:@"先在这台设备上 git clone 到 XCPad 目录，再用「打开现有项目…」；App 内直连克隆下一版再加。"];
    };
    self.welcome.onOpen = ^{
        __strong typeof(ws) s = ws;
        if (!s) return;
        [s dismissWelcome];
        s.listDir = XCRootDir;
        [s reloadList];
    };
    self.welcome.onPick = ^(NSString *dir) {
        __strong typeof(ws) s = ws;
        if (!s || !dir.length) return;
        // 双击打开要「手一落就进项目」：不走 0.16s 淡出，直接收掉
        [s dismissWelcomeInstant];
        s.listDir = dir;
        [s reloadList];
        [s flash:[NSString stringWithFormat:@"已打开 %@", [dir lastPathComponent]]];
    };
    self.welcome.onDelete = ^(NSString *dir) {
        __strong typeof(ws) s = ws;
        if (s) [s deleteProjAt:dir];
    };
    [self.view addSubview:self.welcome];
    [self.welcome showAnimated];
}

// 长按删除：先问一次，再动磁盘（项目目录整个删掉，不能撤销）
- (void)deleteProjAt:(NSString *)dir {
    if (!dir.length) return;
    NSString *name = [dir lastPathComponent];
    NSFileManager *fm = [NSFileManager defaultManager];
    __weak typeof(self) weakSelf = self;

    // 目录早就不在了：只清列表，不报错
    if (![fm fileExistsAtPath:dir]) {
        XCRemoveRecent(dir);
        [self.welcome updateRecents:XCRecents()];
        [self flash:[NSString stringWithFormat:@"%@ 已经不在了，已从列表移除", name]];
        return;
    }

    // 沙盒够不到的位置（共享目录 / 旧版 root 包装出来的路径）：先说清楚，别给假希望
    if (![fm isWritableFileAtPath:[dir stringByDeletingLastPathComponent]]) {
        XCShowSheet(self, [NSString stringWithFormat:@"「%@」删不掉：没有写权限", name],
                    [NSString stringWithFormat:@"它在 App 沙盒管不到的位置：\n%@\n\n只能从列表里移除；磁盘上的文件请用 Filza 或「文件」App 删。", dir],
                    @[ @"从列表移除", @"取消" ], nil, nil, nil, ^(NSInteger i) {
            if (i != 0) return;
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            XCRemoveRecent(dir);
            [s.welcome updateRecents:XCRecents()];
            [s flash:[NSString stringWithFormat:@"已从列表移除 %@", name]];
        }, nil);
        return;
    }

    XCShowSheet(self, [NSString stringWithFormat:@"删除项目「%@」？", name],
                [NSString stringWithFormat:@"会把整个目录删掉，不能撤销：\n%@", dir],
                @[ @"删除", @"取消" ], nil, nil, nil, ^(NSInteger i) {
        if (i != 0) return;
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        NSError *err = nil;
        if (![[NSFileManager defaultManager] removeItemAtPath:dir error:&err]) {
            // 走到这里多半是里面有 guest 写出来的 root 文件或权限位不对：再给一次「从列表移除」
            XCShowSheet(s, @"删除失败", err.localizedDescription ?: @"未知原因",
                        @[ @"从列表移除", @"取消" ], nil, nil, nil, ^(NSInteger k) {
                if (k != 0) return;
                XCRemoveRecent(dir);
                [s.welcome updateRecents:XCRecents()];
                [s flash:[NSString stringWithFormat:@"已从列表移除 %@", name]];
            }, nil);
            return;
        }
        XCRemoveRecent(dir);
        if ([s.projectRoot isEqualToString:dir]) {
            s.projectRoot = nil;
            s.listDir = XCRootDir;
            [s reloadList];
        }
        [s.welcome updateRecents:XCRecents()];
        [s flash:[NSString stringWithFormat:@"已删除 %@", name]];
    }, nil);
}

// 立即收掉欢迎窗（双击打开用这个）：不留 0.16s 淡出，避免「点了还得等」的卡手感
- (void)dismissWelcomeInstant {
    if (!self.welcome || self.welcome.hidden) return;
    XCWelcomeView *w = self.welcome;
    w.hidden = YES;
    w.alpha = 1.0;
    w.panel.transform = XCIdentityT();
    for (NSUInteger k = 0; k < w.recentDirs.count; k++) {
        UIView *row = [w.right viewWithTag:8200 + (NSInteger)k];
        row.transform = XCIdentityT();
    }
}

- (void)dismissWelcome {
    if (!self.welcome || self.welcome.hidden) return;
    XCWelcomeView *w = self.welcome;
    [UIView animateWithDuration:0.16 delay:0 options:UIViewAnimationOptionCurveEaseIn
                     animations:^{
        w.alpha = 0.0;
        w.panel.transform = XCScaleT(0.97);
    } completion:^(BOOL ok) {
        w.hidden = YES;
        w.alpha = 1.0;
        w.panel.transform = XCIdentityT();
        for (NSUInteger k = 0; k < w.recentDirs.count; k++) {
            UIView *row = [w.right viewWithTag:8200 + (NSInteger)k];
            row.transform = XCIdentityT();
        }
    }];
}

- (void)pulseList {
    CGFloat dx = (self.listMotion > 0) ? 18.0 : ((self.listMotion < 0) ? -18.0 : 0.0);
    self.listMotion = 0;
    if (dx == 0.0) {
        self.list.transform = XCIdentityT();
        self.list.alpha = 1.0;
        return;
    }
    self.list.transform = XCTransT(dx, 0);
    self.list.alpha = 0.15;
    [UIView animateWithDuration:0.19
                          delay:0
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
        self.list.transform = XCIdentityT();
        self.list.alpha = 1.0;
    } completion:nil];
}

- (void)reloadList {
    [self.rows removeAllObjects];
    [self.rowPaths removeAllObjects];

    // 问题页：直接把 diagnostics 列出来
    if (self.navTab == 1) {
        for (NSDictionary *p in self.problems) {
            [self.rows addObject:[NSString stringWithFormat:@"%@  %@:%ld  %@",
                                  [p[@"sev"] isEqualToString:@"warning"] ? @"⚠" : @"✗",
                                  [p[@"file"] lastPathComponent],
                                  (long)[p[@"line"] integerValue],
                                  p[@"msg"]]];
        }
        self.sectLbl.text = [NSString stringWithFormat:@"ISSUES  %lu",
                             (unsigned long)self.problems.count];
        [self.list reloadData];
        return;
    }

    // 产物页：build/ 和 packages/ 里的 ipa / deb / dylib / app，按时间倒序
    if (self.navTab == 2) {
        [self loadProducts];
        return;
    }

    if (self.listDir) {
        NSString *parent = [self.listDir stringByDeletingLastPathComponent];
        if ([self.listDir length] > [XCRootDir length] && [parent length] >= [XCRootDir length]) {
            [self.rows addObject:@".."];
        }
        NSArray *all = XCList(self.listDir);
        NSMutableArray *dirs = [NSMutableArray array], *files = [NSMutableArray array];
        for (NSString *name in all) {
            if ([name hasPrefix:@"."]) continue;
            NSString *full = [self.listDir stringByAppendingPathComponent:name];
            if (XCIsDir(full)) [dirs addObject:name];
            else [files addObject:name];
        }
        NSArray *sd = [dirs sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
        NSArray *sf = [files sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
        for (NSString *d in sd) [self.rows addObject:[d stringByAppendingString:@"/"]];
        [self.rows addObjectsFromArray:sf];
    }
    if (self.rows.count == 0) {
        NSString *why = XCListWhy(self.listDir);
        if (why) {
            [self.rows addObject:@"⚠ 这个目录读不出来"];
            [self.rows addObject:[NSString stringWithFormat:@"   %@", why]];
        } else if ([self.listDir isEqualToString:XCRootDir]) {
            [self.rows addObject:@"还没有项目"];
            [self.rows addObject:@"点右上「新建」建一个"];
            [self.rows addObject:@"下拉可刷新列表"];
        } else {
            [self.rows addObject:@"（空目录）"];
        }
    }
    // 过滤条只在项目页生效（问题/产物页的行和背后的数组一一对应，过滤会错位）
    if (self.filterText.length && self.navTab == 0) {
        NSMutableArray<NSString *> *fr = [NSMutableArray array];
        NSMutableArray<NSString *> *fp = [NSMutableArray array];
        NSString *q = [self.filterText lowercaseString];
        for (NSUInteger i = 0; i < self.rows.count; i++) {
            NSString *nm = self.rows[i];
            if ([self isHintRow:nm] || [nm isEqualToString:@".."]) continue;
            if ([[nm lowercaseString] rangeOfString:q].location == NSNotFound) continue;
            [fr addObject:nm];
            if (i < self.rowPaths.count) [fp addObject:self.rowPaths[i]];
        }
        [self.rows setArray:fr];
        [self.rowPaths setArray:fp];
        if (!self.rows.count) [self.rows addObject:@"（没匹配到）"];
    }

    NSString *tag = @"";
    if ([gRootNote isEqualToString:@"sandbox"]) tag = @" · 本地";
    else if ([gRootNote isEqualToString:@"readonly"]) tag = @" · 只读";
    self.sectLbl.text = [NSString stringWithFormat:@"PROJECT  %lu%@",
                         (unsigned long)self.rows.count, tag];
    [self.list reloadData];
    if (self.openFile && self.navTab == 0) {
        NSUInteger idx = NSNotFound;
        for (NSUInteger i = 0; i < self.rows.count; i++) {
            NSString *nm = self.rows[i];
            if ([nm isEqualToString:@".."] || [nm hasSuffix:@"/"] || [nm isEqualToString:@"（空目录）"]) continue;
            if ([[self.listDir stringByAppendingPathComponent:nm] isEqualToString:self.openFile]) { idx = i; break; }
        }
        if (idx != NSNotFound) {
            [self.list scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)idx inSection:0]
                             atScrollPosition:UITableViewScrollPositionNone animated:NO];
        }
    }
    NSString *rel = [self.listDir stringByReplacingOccurrencesOfString:XCRootDir withString:@"~/XCPad"];
    self.titleLbl.text = [NSString stringWithFormat:@"%@  ·  %@", XCVer, rel];
    self.projLbl.text = [rel lastPathComponent].length ? [rel lastPathComponent] : @"XCPad";
    [self updateStatus];
}

- (BOOL)isHintRow:(NSString *)s {
    if (!s.length) return YES;
    if ([s hasSuffix:@"/"] && s.length > 1) return NO;
    return [s hasPrefix:@"⚠"] || [s hasPrefix:@" "] || [s hasPrefix:@"（"] ||
           [s hasPrefix:@"还没有项目"] || [s hasPrefix:@"点右上"] || [s hasPrefix:@"下拉"];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.rows.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cid = @"cell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cid];
        cell.backgroundColor = XCNav();
        cell.textLabel.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
        cell.textLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        UIView *sel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
        sel.backgroundColor = XCBar2();
        cell.selectedBackgroundView = sel;
    }
    NSString *name = self.rows[(NSUInteger)indexPath.row];
    cell.backgroundColor = XCNav();

    // Navigator 图标（Xcode 风格：文件夹蓝、源码绿、头文件紫、plist 橙、脚本黄）
    NSString *sym = [self isHintRow:name] ? nil : XCFileSymbol(name);
    UIColor *stint = XCFileTint(name);
    if (self.navTab == 1) {
        BOOL warn = [name hasPrefix:@"⚠"];
        sym = warn ? @"exclamationmark.triangle.fill" : @"xmark.octagon.fill";
        stint = warn ? XCWarn() : XCErr();
    } else if ([name isEqualToString:@".."]) {
        sym = @"chevron.up";
        stint = XCDim();
    }
    cell.imageView.image = sym ? XCSym(sym, 12, stint) : nil;
    cell.imageView.contentMode = UIViewContentModeCenter;

    if (self.navTab == 2) {
        cell.textLabel.numberOfLines = 1;
        cell.textLabel.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightRegular];
        cell.textLabel.text = name;
        BOOL hint = [self isHintRow:name];
        cell.textLabel.textColor = hint ? XCDim2() : XCText();
        cell.backgroundColor = XCNav();
        return cell;
    }

    if (self.navTab == 1) {
        cell.textLabel.text = name;
        cell.textLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
        cell.textLabel.numberOfLines = 2;
        cell.textLabel.textColor = [name hasPrefix:@"⚠"] ? [UIColor colorWithRed:1.0 green:0.839 blue:0.039 alpha:1]
                                                          : [UIColor colorWithRed:1.0 green:0.271 blue:0.227 alpha:1];
        return cell;
    }

    cell.textLabel.numberOfLines = 1;
    cell.textLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
    cell.textLabel.text = name;
    if ([name isEqualToString:@".."]) cell.textLabel.textColor = XCDim();
    else if ([self isHintRow:name]) cell.textLabel.textColor = [name hasPrefix:@"⚠"]
                                        ? [UIColor colorWithRed:1.0 green:0.45 blue:0.42 alpha:1]
                                        : XCDim2();
    else cell.textLabel.textColor = XCText();

    // 当前文件一直高亮：原来点完就 deselect，列表里看不出正在编哪个
    BOOL isOpen = NO;
    if (self.openFile && ![name isEqualToString:@".."] && ![name isEqualToString:@"（空目录）"] && ![name hasSuffix:@"/"]) {
        isOpen = [[self.listDir stringByAppendingPathComponent:name] isEqualToString:self.openFile];
    }
    cell.backgroundColor = isOpen ? XCSel() : XCNav();
    if (isOpen) {
        cell.textLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
        cell.textLabel.textColor = UIColor.whiteColor;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    // 单击只选中，不动文件/不切目录；真正进去是双击（见 onListDoubleTap:）
    if ((NSUInteger)indexPath.row >= self.rows.count) return;
    NSString *name = self.rows[(NSUInteger)indexPath.row];
    if ([name isEqualToString:@".."]) {
        self.status.text = @"上级目录（双击进入）";
    } else if ([self isHintRow:name]) {
        self.status.text = @"提示行（双击执行）";
    } else {
        self.status.text = [NSString stringWithFormat:@"已选 %@（双击打开）", name];
    }
}

- (void)onListDoubleTap:(UITapGestureRecognizer *)g {
    CGPoint pt = [g locationInView:self.list];
    NSIndexPath *ip = [self.list indexPathForRowAtPoint:pt];
    if (!ip) return;
    [self openRowAtIndexPath:ip];
}

- (void)onListLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    CGPoint pt = [g locationInView:self.list];
    NSIndexPath *ip = [self.list indexPathForRowAtPoint:pt];
    if (!ip) return;
    if ((NSUInteger)ip.row >= self.rows.count) return;
    NSString *name = self.rows[(NSUInteger)ip.row];
    if ([self isHintRow:name] || [name isEqualToString:@".."]) return;

    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [fb impactOccurred];

    NSString *path = nil;
    if (self.navTab == 2) {
        if ((NSUInteger)ip.row < self.rowPaths.count) path = self.rowPaths[(NSUInteger)ip.row];
    } else {
        NSString *bare = [name hasSuffix:@"/"]
            ? [name substringToIndex:name.length - 1] : name;
        path = [self.listDir stringByAppendingPathComponent:bare];
    }
    if (!path.length) return;
    [self showActionsForPath:path];
}

- (void)showActionsForPath:(NSString *)path {
    BOOL isDir = XCIsDir(path);
    __weak typeof(self) weakSelf = self;
    XCShowSheet(self, [path lastPathComponent],
                isDir ? @"目录" : @"文件",
                @[ @"文件信息", @"删除", @"取消" ], nil, nil, nil, ^(NSInteger i) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        if (i == 0) {
            [s showFileInfoAtPath:path];
        } else if (i == 1) {
            [s confirmDeletePath:path];
        }
    }, nil);
}

- (void)showFileInfoAtPath:(NSString *)path {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *a = [fm attributesOfItemAtPath:path error:NULL];
    BOOL isDir = XCIsDir(path);
    unsigned long long sz = [a[NSFileSize] unsignedLongLongValue];
    NSDate *mt = a[NSFileModificationDate] ?: [NSDate dateWithTimeIntervalSince1970:0];
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSUInteger n = isDir ? XCList(path).count : 0;
    NSString *extra = isDir ? [NSString stringWithFormat:@"\n条目：%lu 个", (unsigned long)n] : @"";
    NSString *msg = [NSString stringWithFormat:
        @"类型：%@\n大小：%.1f KB（%llu 字节）%@\n修改：%@\n\n%@",
        isDir ? @"目录" : @"文件",
        (double)sz / 1024.0, sz, extra,
        [df stringFromDate:mt], path];
    [self alertTitle:[path lastPathComponent] message:msg];
}

- (void)confirmDeletePath:(NSString *)path {
    BOOL isDir = XCIsDir(path);
    NSString *name = [path lastPathComponent];
    __weak typeof(self) weakSelf = self;
    XCShowSheet(self, [NSString stringWithFormat:@"删除%@「%@」？", isDir ? @"目录" : @"文件", name],
                [NSString stringWithFormat:@"删掉就没了，不能撤销：\n%@", path],
                @[ @"删除", @"取消" ], nil, nil, nil, ^(NSInteger i) {
        if (i != 0) return;
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        NSError *err = nil;
        if (![[NSFileManager defaultManager] removeItemAtPath:path error:&err]) {
            [s alertTitle:@"删除失败" message:err.localizedDescription ?: @"未知原因"];
            return;
        }
        if ([s.projectRoot isEqualToString:path]) {
            s.projectRoot = nil;
            s.listDir = XCRootDir;
        }
        [s reloadList];
        [s flash:[NSString stringWithFormat:@"已删除 %@", name]];
    }, nil);
}

- (void)openRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *name = self.rows[(NSUInteger)indexPath.row];
    if ([self isHintRow:name]) return;

    if (self.navTab == 2) {
        if ((NSUInteger)indexPath.row < self.rowPaths.count) {
            [self sharePath:self.rowPaths[(NSUInteger)indexPath.row]];
        }
        return;
    }

    if (self.navTab == 1) {
        if ((NSUInteger)indexPath.row < self.problems.count) {
            [self jumpToProblem:self.problems[(NSUInteger)indexPath.row]];
        }
        return;
    }

    if ([name isEqualToString:@".."]) {
        [self saveIfDirty];
        self.listDir = [self.listDir stringByDeletingLastPathComponent];
        self.listMotion = -1;
        [self reloadList];
        [self pulseList];
        [self saveUIState];
        return;
    }
    NSString *full = [self.listDir stringByAppendingPathComponent:name];
    if ([name hasSuffix:@"/"]) {
        [self saveIfDirty];
        self.listDir = [full stringByStandardizingPath];
        self.listMotion = 1;
        [self reloadList];
        [self pulseList];
        [self saveUIState];
        return;
    }
    [self openFile:full];
}

#pragma mark - 文件操作

- (void)openFile:(NSString *)path {
    if (!XCExists(path)) return;
    [self saveIfDirty];

    // 大于 1MB 的文件不打开
    NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
    if ([attr[NSFileSize] unsignedLongLongValue] > 1024 * 1024) {
        [self flash:@"文件太大，不在编辑器里打开"];
        return;
    }
    NSString *txt = XCReadText(path);
    if (!txt) {
        [self flash:@"读不了（可能是二进制）"];
        return;
    }
    self.openFile = path;
    self.projectRoot = [self projectRootFor:path];
    XCAddRecent(self.projectRoot);
    // 这里不要收欢迎窗：启动时 restoreUIState 会重新 openFile 上次的文件，
    // 一收就把刚开始的欢迎窗吞掉了。只有用户从欢迎窗里选东西才收。
    self.editor.text = txt;
    self.gutter.lineStarts = nil;
    [self refreshMarkers];
    self.editor.contentOffset = CGPointMake(0, 0);
    self.dirty = NO; self.dirtyDot.hidden = YES;
    [self openTabForPath:path];
    {
        NSString *rel = [path stringByReplacingOccurrencesOfString:XCRootDir withString:@""];
        rel = [rel stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"/"]];
        self.crumbLbl.text = [rel stringByReplacingOccurrencesOfString:@"/" withString:@"  ›  "];
    }
    self.emptyView.hidden = YES;
    self.gutter.hidden = NO;
    if (self.navTab == 0) [self.list reloadData];
    [self applySyntax];
    [self.gutter setNeedsDisplay];
    [self updateStatus];
    [self saveUIState];
}

- (void)saveIfDirty {
    if (!self.dirty || !self.openFile) return;
    if (XCWriteText(self.openFile, self.editor.text)) {
        self.dirty = NO; self.dirtyDot.hidden = YES;
    }
}

- (void)onSave {
    if (!self.openFile) { [self flash:@"没打开文件"]; return; }
    if (XCWriteText(self.openFile, self.editor.text)) {
        self.dirty = NO; self.dirtyDot.hidden = YES;
        [self flash:@"已保存"];
    } else {
        [self flash:@"保存失败"];
    }
}

- (NSString *)projectRootFor:(NSString *)file {
    NSString *d = [file stringByDeletingLastPathComponent];
    for (int i = 0; i < 10; i++) {
        if (XCExists([d stringByAppendingPathComponent:@"xc_build.sh"]) ||
            XCExists([d stringByAppendingPathComponent:@"Makefile"])) {
            return d;
        }
        NSString *up = [d stringByDeletingLastPathComponent];
        if ([up isEqualToString:d] || up.length < XCRootDir.length) break;
        d = up;
    }
    return [file stringByDeletingLastPathComponent];
}

#pragma mark - 补全（Xcode 那个下拉）

- (NSString *)wordBeforeCaret {
    UITextView *tv = self.editor;
    UITextRange *r = tv.selectedTextRange;
    if (!r || !r.isEmpty) return nil;
    NSInteger loc = [tv offsetFromPosition:tv.beginningOfDocument toPosition:r.start];
    NSString *t = tv.text ?: @"";
    if (loc <= 0 || loc > (NSInteger)t.length) return nil;
    NSInteger i = loc;
    while (i > 0 && XCIsWordChar([t characterAtIndex:(NSUInteger)(i - 1)])) i--;
    if (i == loc) return nil;
    self.compRange = NSMakeRange((NSUInteger)i, (NSUInteger)(loc - i));
    return [t substringWithRange:self.compRange];
}

- (NSArray<NSString *> *)completionCandidatesFor:(NSString *)prefix {
    static NSArray<NSString *> *kw = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kw = @[@"UIView", @"UIViewController", @"UIWindow", @"UILabel", @"UIButton",
               @"UITableView", @"UIImage", @"UIColor", @"UIFont", @"UIScreen",
               @"UIApplication", @"UIAlertController", @"UIAlertAction", @"UIScrollView",
               @"UITextView", @"UITextField", @"UIStackView", @"UISegmentedControl",
               @"NSObject", @"NSString", @"NSMutableArray", @"NSArray", @"NSDictionary",
               @"NSMutableDictionary", @"NSUserDefaults", @"NSNotificationCenter", @"NSError",
               @"NSFileManager", @"NSData", @"NSDate", @"NSDateFormatter", @"NSRegularExpression",
               @"alloc", @"init", @"initWithFrame", @"frame", @"bounds", @"center",
               @"backgroundColor", @"textColor", @"font", @"text", @"numberOfLines",
               @"addSubview", @"addTarget", @"forControlEvents", @"setTitle", @"setTitleColor",
               @"translatesAutoresizingMaskIntoConstraints", @"activateConstraints",
               @"constraintEqualToAnchor", @"constraintEqualToConstant", @"setNeedsLayout",
               @"layoutIfNeeded", @"reloadData", @"delegate", @"dataSource", @"viewDidLoad",
               @"removeFromSuperview", @"stringWithFormat", @"stringByAppendingPathComponent",
               @"objectForKey", @"setObject", @"dispatch_once", @"dispatch_async",
               @"@interface", @"@implementation", @"@end", @"@property", @"#import", @"#include"];
    });

    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *s in kw) {
        if ([s hasPrefix:prefix] && ![seen containsObject:s]) {
            [out addObject:s];
            [seen addObject:s];
        }
    }
    // 再把当前文件里的词加进来（自己写的方法名、变量名也能补）
    NSString *txt = self.editor.text ?: @"";
    NSUInteger cap = MIN(txt.length, (NSUInteger)40000);
    NSRegularExpression *re = [NSRegularExpression
        regularExpressionWithPattern:@"[A-Za-z_][A-Za-z0-9_]{2,}" options:0 error:NULL];
    NSInteger added = 0;
    for (NSTextCheckingResult *m in [re matchesInString:txt options:0 range:NSMakeRange(0, cap)]) {
        NSString *w = [txt substringWithRange:m.range];
        if (![w hasPrefix:prefix] || [seen containsObject:w]) continue;
        [out addObject:w];
        [seen addObject:w];
        if (++added >= 40) break;
    }
    [out sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        if (a.length != b.length) return (a.length < b.length) ? NSOrderedAscending : NSOrderedDescending;
        return [a compare:b];
    }];
    if (out.count > 6) return [out subarrayWithRange:NSMakeRange(0, 6)];
    return out;
}

- (void)scheduleCompletions {
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(updateCompletions)
                                               object:nil];
    [self performSelector:@selector(updateCompletions) withObject:nil afterDelay:0.12];
}

- (void)updateCompletions {
    if (!self.editor.isFirstResponder) { [self hideCompletions]; return; }
    NSString *w = [self wordBeforeCaret];
    if (w.length < 2) { [self hideCompletions]; return; }
    NSArray<NSString *> *cands = [self completionCandidatesFor:w];
    if (!cands.count) { [self hideCompletions]; return; }
    self.compItems = cands;

    UITextRange *r = self.editor.selectedTextRange;
    CGRect caret = [self.editor caretRectForPosition:r.end];
    CGFloat lineH = 23, boxW = 216;
    CGFloat boxH = cands.count * lineH + 4;
    CGRect ef = self.editor.frame;
    CGFloat x = ef.origin.x + caret.origin.x + 2;
    CGFloat y = ef.origin.y + caret.origin.y + caret.size.height + 2;
    if (x + boxW > self.view.bounds.size.width - 6) x = self.view.bounds.size.width - 6 - boxW;
    if (x < 4) x = 4;
    CGFloat limitY = self.status.frame.origin.y - 4;
    if (y + boxH > limitY) y = limitY - boxH;
    if (y < ef.origin.y) y = ef.origin.y;

    for (UIView *v in self.compBox.subviews) [v removeFromSuperview];
    for (NSUInteger i = 0; i < cands.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.frame = CGRectMake(1, 2 + i * lineH, boxW - 2, lineH);
        b.tag = (NSInteger)i;
        [b setTitle:cands[i] forState:UIControlStateNormal];
        [b setTitleColor:XCText() forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightRegular];
        b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        b.contentEdgeInsets = UIEdgeInsetsMake(0, 8, 0, 8);
        [b addTarget:self action:@selector(onCompTap:) forControlEvents:UIControlEventTouchUpInside];
        [self.compBox addSubview:b];
    }
    self.compBox.frame = CGRectMake(x, y, boxW, boxH);
    self.compBox.hidden = NO;
    self.compVisible = YES;
    [self.view bringSubviewToFront:self.compBox];
}

- (void)hideCompletions {
    if (!self.compVisible) {
        self.compBox.hidden = YES;
        return;
    }
    self.compVisible = NO;
    self.compBox.hidden = YES;
}

- (void)onCompTap:(UIButton *)b {
    if (b.tag < 0 || b.tag >= (NSInteger)self.compItems.count) return;
    [self insertCompletion:self.compItems[(NSUInteger)b.tag]];
}

- (void)insertCompletion:(NSString *)s {
    if (!s.length) return;
    UITextView *tv = self.editor;
    NSRange r = self.compRange;
    if (NSMaxRange(r) > tv.text.length) return;
    tv.text = [tv.text stringByReplacingCharactersInRange:r withString:s];
    NSUInteger caret = r.location + s.length;
    tv.selectedRange = NSMakeRange(MIN(caret, tv.text.length), 0);
    self.dirty = YES; self.dirtyDot.hidden = NO;
    self.gutter.lineStarts = nil;
    if (self.openFile) [self.editedSources addObject:self.openFile.stringByStandardizingPath];
    self.gutter.markers = nil;
    [self updateStatus];
    [self hideCompletions];
}

#pragma mark - 语法着色


- (void)textViewDidChange:(UITextView *)textView {
    self.dirty = YES; self.dirtyDot.hidden = NO;
    self.gutter.lineStarts = nil;
    if (self.openFile) [self.editedSources addObject:self.openFile.stringByStandardizingPath];
    self.gutter.markers = nil;
    [self updateStatus];
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(applySyntax)
                                               object:nil];
    [self performSelector:@selector(applySyntax) withObject:nil afterDelay:0.4];
    // 打字也别丢：1 秒没动静就存一份界面状态
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(saveUIState)
                                               object:nil];
    [self performSelector:@selector(saveUIState) withObject:nil afterDelay:1.0];
    [self scheduleCompletions];
}

- (void)textViewDidEndEditing:(UITextView *)textView {
    [self saveUIState];
    [self hideCompletions];
}

- (void)textViewDidChangeSelection:(UITextView *)textView {
    if (textView != self.editor) return;
    [self updateCaret];
    [self scheduleCompletions];
}

// 补全弹窗开着时按回车 = 选中第一条，而不是换行（Xcode 也是这个手感）
- (BOOL)textView:(UITextView *)textView shouldChangeTextInRange:(NSRange)range
                                              replacementText:(NSString *)text {
    if (self.compVisible && [text isEqualToString:@"\n"] && self.compItems.count) {
        [self insertCompletion:self.compItems.firstObject];
        return NO;
    }
    return YES;
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (scrollView == self.editor) [self.gutter setNeedsDisplay];
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    if (scrollView == self.editor) [self saveUIState];
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (scrollView == self.editor && !decelerate) [self saveUIState];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self saveUIState];
}

- (void)applySyntax {
    UITextView *tv = self.editor;
    NSTextStorage *ts = tv.textStorage;
    if (!ts || ts.length == 0) return;
    if (ts.length > 150000) return;     // 大文件不做高亮，避免卡顿

    UIFont *mono = tv.font ?: [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightRegular];
    NSDictionary *base = @{
        NSFontAttributeName : mono,
        NSForegroundColorAttributeName : XCText()
    };

    [ts beginEditing];
    [ts setAttributes:base range:NSMakeRange(0, ts.length)];

    NSString *text = ts.string;
    NSRange all = NSMakeRange(0, text.length);

    void (^paint)(NSString *, UIColor *, NSUInteger) = ^(NSString *pat, UIColor *color, NSUInteger opts) {
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pat
                                                                          options:opts
                                                                            error:NULL];
        if (!re) return;
        [re enumerateMatchesInString:text options:0 range:all usingBlock:^(NSTextCheckingResult *m,
                                                                        NSMatchingFlags flags,
                                                                        BOOL *stop) {
            if (m.range.location == NSNotFound) return;
            if (NSMaxRange(m.range) > text.length) return;
            [ts addAttribute:NSForegroundColorAttributeName value:color range:m.range];
        }];
    };

    // 字符串 → 注释 → 关键字（后者覆盖前者）
    paint(@"@?\"(?:\\\\.|[^\"\\\\])*\"", [UIColor systemRedColor], 0);
    paint(@"//[^\n]*", [UIColor systemGreenColor], 0);
    paint(@"#[ \t]*[a-z]+", [UIColor systemPurpleColor], 0);
    paint(@"\\b(if|else|for|while|do|switch|case|break|continue|return|default|"
          @"void|int|char|float|double|long|short|signed|unsigned|const|static|"
          @"struct|enum|typedef|sizeof|BOOL|YES|NO|nil|NULL|self|super|"
          @"@interface|@implementation|@end|@property|@synthesize|@autoreleasepool|"
          @"@try|@catch|@finally|@selector|@protocol|@class|"
          @"NSString|NSArray|NSDictionary|NSMutableArray|NSMutableDictionary|"
          @"UIView|UIViewController|UIWindow|UIColor|UIFont|UILabel|UIButton)\\b",
          [UIColor systemPinkColor], 0);

    [ts endEditing];
}

#pragma mark - 新建项目

- (void)onNew {
    XCNewProjectController *w = [[XCNewProjectController alloc] init];
    w.modalPresentationStyle = UIModalPresentationFormSheet;
    __weak typeof(self) weakSelf = self;
    w.onCreate = ^(NSString *name, NSString *kind, NSString *bundle, NSString *minios) {
        [weakSelf createProjectFromWizard:name kind:kind bundle:bundle minios:minios];
    };
    [self presentViewController:w animated:YES completion:nil];
}

- (void)createProjectFromWizard:(NSString *)name kind:(NSString *)kind
                         bundle:(NSString *)bundle minios:(NSString *)minios {
    NSError *err = nil;
    if ([self createProject:name kind:kind bundle:bundle minios:minios error:&err]) {
        [self flash:[NSString stringWithFormat:@"已创建 %@", name]];
    } else {
        [self alertTitle:@"创建失败" message:err.localizedDescription ?: @"未知原因"];
    }
}


- (void)promptProjectNameFor:(NSString *)kind {
    NSString *ph = @"MyApp";
    if ([kind isEqualToString:@"tweak"]) ph = @"MyTweak";
    else if ([kind isEqualToString:@"plugin"]) ph = @"MyPlugin";
    __weak typeof(self) weakSelf = self;
    XCShowSheet(self, @"项目名", @"只允许字母、数字、下划线，字母开头", nil, @"创建",
                ph, nil, nil, ^(NSString *text) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        NSString *name = [(text ?: @"") stringByTrimmingCharactersInSet:
                          [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (![s validName:name]) {
            [s alertTitle:@"项目名不合规" message:@"只允许字母、数字、下划线，字母开头，1-32 位"];
            return;
        }
        NSError *err = nil;
        if ([s createProject:name kind:kind error:&err]) {
            [s flash:[NSString stringWithFormat:@"已创建 %@", name]];
        } else {
            [s alertTitle:@"创建失败" message:err.localizedDescription ?: @"未知原因"];
        }
    });
}

- (BOOL)validName:(NSString *)s {
    if (s.length < 1 || s.length > 32) return NO;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"^[A-Za-z][A-Za-z0-9_]*$"
                                                                      options:0
                                                                        error:NULL];
    return [re numberOfMatchesInString:s options:0 range:NSMakeRange(0, s.length)] == 1;
}

- (BOOL)createProject:(NSString *)name kind:(NSString *)kind error:(NSError **)error {
    NSString *bundle = [NSString stringWithFormat:@"com.fujiang.%@", [name lowercaseString]];
    return [self createProject:name kind:kind bundle:bundle minios:@"14.0" error:error];
}

- (BOOL)createProject:(NSString *)name kind:(NSString *)kind bundle:(NSString *)bundle
               minios:(NSString *)minios error:(NSError **)error {
    XCInitRoots();
    NSString *dst = [XCRootDir stringByAppendingPathComponent:name];
    if (XCExists(dst)) {
        if (error) *error = [NSError errorWithDomain:@"xcpad"
                                                code:2
                                            userInfo:@{NSLocalizedDescriptionKey : @"项目已存在"}];
        return NO;
    }

    // 先探一下根目录到底能不能写：写不了就别装成没事，直接把原因说清楚
    NSString *probe = [XCRootDir stringByAppendingPathComponent:@".xcp_probe"];
    if (![@"ok" writeToFile:probe atomically:YES encoding:NSUTF8StringEncoding error:NULL]) {
        if (error) *error = [NSError errorWithDomain:@"xcpad"
                                                code:3
                                            userInfo:@{NSLocalizedDescriptionKey :
                                                           [NSString stringWithFormat:
                                                            @"根目录写不进去：%@（%@）\n这个 App 没拿到写权限",
                                                            XCRootDir, gRootNote ?: @"?"]}];
        return NO;
    }
    [[NSFileManager defaultManager] removeItemAtPath:probe error:NULL];

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *tplRoot = XCResolvedTplDir();
    NSString *tpl = tplRoot ? [tplRoot stringByAppendingPathComponent:kind] : nil;
    BOOL usedBuiltin = NO;
    if (XCIsDir(tpl)) {
        if (![fm copyItemAtPath:tpl toPath:dst error:error]) return NO;
    } else {
        // 模板目录没了就用内置模板，绝不让「新建」变哑巴
        if (![self writeBuiltinProject:name kind:kind at:dst error:error]) return NO;
        usedBuiltin = YES;
    }

    for (NSString *rel in XCWalk(dst)) {
        NSString *full = [dst stringByAppendingPathComponent:rel];
        if (XCIsDir(full)) continue;
        NSDictionary *attr = [fm attributesOfItemAtPath:full error:NULL];
        if ([attr[NSFileSize] unsignedLongLongValue] > 512 * 1024) continue;
        NSString *txt = XCReadText(full);
        if (!txt) continue;
        txt = [txt stringByReplacingOccurrencesOfString:@"__APPNAME__" withString:name];
        txt = [txt stringByReplacingOccurrencesOfString:@"__BUNDLEID__" withString:bundle];
        txt = [txt stringByReplacingOccurrencesOfString:@"__MINIOS__"
                                                   withString:(minios.length ? minios : @"14.0")];
        txt = [txt stringByReplacingOccurrencesOfString:@"__STAMP__" withString:XCStamp()];
        XCWriteText(full, txt);
    }
    NSString *bs = [dst stringByAppendingPathComponent:@"xc_build.sh"];
    if (XCExists(bs)) XCChmodX(bs);
    if (usedBuiltin) {
        [self logLine:@"（没有模板目录，已用 App 内置模板生成）" color:XCDim()];
    }

    // 切到新项目并打开入口文件
    self.listDir = dst;
    self.projectRoot = dst;
    [self reloadList];
    NSString *entry = [dst stringByAppendingPathComponent:
                       ([kind isEqualToString:@"tweak"] ? @"Tweak.xm" : @"main.m")];
    if (XCExists(entry)) [self openFile:entry];
    if (self.rows.count == 0) {
        [self.rows addObject:@"⚠ 项目建好了，但列表里 0 行"];
        [self.rows addObject:@"   点 ↻ 刷新；还这样就是读目录有问题"];
        [self.list reloadData];
    }
    return YES;
}

// 内置模板落盘（模板目录缺失时走这条路）
- (BOOL)writeBuiltinProject:(NSString *)name kind:(NSString *)kind
                         at:(NSString *)dst error:(NSError **)error {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm createDirectoryAtPath:dst withIntermediateDirectories:YES
                        attributes:nil error:error]) return NO;

    NSMutableDictionary<NSString *, NSString *> *files = [NSMutableDictionary dictionary];
    if ([kind isEqualToString:@"tweak"]) {
        files[@"Makefile"] = XCBuiltinTweakMakefile();
        files[@"control"]  = XCBuiltinTweakControl();
        files[@"Tweak.xm"] = XCBuiltinTweakXm();
    } else if ([kind isEqualToString:@"plugin"]) {
        files[@"main.m"]      = XCBuiltinPluginMain();
        files[@"xc_build.sh"] = XCBuiltinPluginBuildSH();
        files[@"Filter.plist"] = XCBuiltinPluginFilter();
    } else {
        files[@"main.m"]             = XCBuiltinAppMain();
        files[@"Info.plist"]         = XCBuiltinAppInfoPlist();
        files[@"entitlements.plist"] = XCBuiltinEntitlements();
        files[@"xc_build.sh"]        = XCBuiltinBuildSH();
    }
    for (NSString *fn in files) {
        NSString *full = [dst stringByAppendingPathComponent:fn];
        if (![files[fn] writeToFile:full atomically:YES
                           encoding:NSUTF8StringEncoding error:error]) return NO;
    }
    return YES;
}

#pragma mark - 界面状态还原（重开 App 回到上次那一页）

static NSString *const XCStateKey = @"XCPadUIState";

- (void)saveUIState {
    if (self.restoring) return;
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    if (self.listDir.length)  d[@"dir"]     = self.listDir;
    if (self.openFile.length) d[@"file"]    = self.openFile;
    d[@"navTab"]  = @(self.navTab);
    d[@"console"] = @(self.consoleVisible);
    d[@"arch"]    = self.buildArch ?: @"arm64";
    d[@"scroll"]  = @((double)self.editor.contentOffset.y);
    d[@"sel"]     = @((unsigned long long)self.editor.selectedRange.location);
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setObject:d forKey:XCStateKey];
    [ud synchronize];
}

- (void)onEnterBackground:(NSNotification *)n {
    [self saveUIState];
}

- (void)restoreUIState {
    self.restoring = YES;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSDictionary *d = [ud dictionaryForKey:XCStateKey];
    if (d.count) {
        // 1) 左栏目录
        NSString *dir = d[@"dir"];
        if ([dir isKindOfClass:[NSString class]] && XCIsDir(dir)) self.listDir = dir;

        // 2) 分段页（文件 / 问题 / 产物）
        NSInteger tab = [d[@"navTab"] integerValue];
        if (tab < 0 || tab > 2) tab = 0;
        self.navTab = tab;
        [self refreshNavTabs];
        self.sectLbl.text = (tab == 1) ? @"ISSUES" : ((tab == 2) ? @"PRODUCTS" : @"PROJECT");
        [self reloadList];

        // 3) 调试区 + 架构
        if ([d[@"console"] boolValue]) [self setConsoleVisible:YES];
        NSString *arch = d[@"arch"];
        if ([arch isKindOfClass:[NSString class]] && arch.length) self.buildArch = arch;

        // 4) 上次打开的文件 + 光标 + 滚动
        NSString *file = d[@"file"];
        if ([file isKindOfClass:[NSString class]] && XCExists(file)) {
            [self openFile:file];
            NSInteger sel = [d[@"sel"] integerValue];
            if (sel >= 0 && (NSUInteger)sel <= self.editor.text.length) {
                [self.editor setSelectedRange:NSMakeRange((NSUInteger)sel, 0)];
            }
            CGFloat y = [d[@"scroll"] doubleValue];
            if (y > 0) self.editor.contentOffset = CGPointMake(0, y);
            [self.gutter setNeedsDisplay];
            [self updateStatus];
            [self logLine:[NSString stringWithFormat:@"↺ 还原上次打开的文件 %@", [file lastPathComponent]]
                    color:XCDim()];
        } else if (self.listDir.length) {
            [self logLine:[NSString stringWithFormat:@"↺ 还原上次的目录 %@", self.listDir] color:XCDim()];
        }
    }
    self.restoring = NO;
}

// 产物页数据：项目里能装的、能分享的东西
- (void)loadProducts {
    NSString *root = self.projectRoot;
    NSMutableArray<NSDictionary *> *hits = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    if (root.length) {
        [dirs addObject:[root stringByAppendingPathComponent:@"build"]];
        [dirs addObject:[root stringByAppendingPathComponent:@"packages"]];
        [dirs addObject:root];
    }
    // 所有工程的 build/ 都列（路线 B 的产物会回写到宿主这里）
    [dirs addObject:[XCRootDir stringByAppendingPathComponent:@"Builds"]];
    for (NSString *nm in XCList(XCRootDir)) {
        if ([nm hasPrefix:@"."]) continue;
        NSString *p = [XCRootDir stringByAppendingPathComponent:nm];
        if (!XCIsDir(p)) continue;
        [dirs addObject:[p stringByAppendingPathComponent:@"build"]];
        [dirs addObject:p];
    }

    for (NSString *d in dirs) {
        for (NSString *nm in XCList(d)) {
            if ([nm hasPrefix:@"."]) continue;
            BOOL ok = [nm hasSuffix:@".ipa"] || [nm hasSuffix:@".deb"] ||
                      [nm hasSuffix:@".dylib"] || [nm hasSuffix:@".app"];
            if (!ok) continue;
            NSString *full = [d stringByAppendingPathComponent:nm];
            if ([seen containsObject:full]) continue;
            [seen addObject:full];
            NSDictionary *a = [[NSFileManager defaultManager] attributesOfItemAtPath:full error:NULL];
            NSDate *date = a[NSFileModificationDate] ?: [NSDate dateWithTimeIntervalSince1970:0];
            unsigned long long sz = [a[NSFileSize] unsignedLongLongValue];
            // 不在当前工程里的，名字前面带上是哪个工程，免得一堆同名 ipa
            NSString *shown = nm;
            if (![full hasPrefix:(root.length ? root : @"///")]) {
                NSString *proj = [[full stringByDeletingLastPathComponent] lastPathComponent];
                if ([proj isEqualToString:@"build"]) {
                    proj = [[[full stringByDeletingLastPathComponent] stringByDeletingLastPathComponent] lastPathComponent];
                }
                if ([proj isEqualToString:@"Builds"]) proj = nil;
                if (proj.length) shown = [NSString stringWithFormat:@"%@/%@", proj, nm];
            }
            [hits addObject:@{@"path" : full, @"name" : shown, @"date" : date, @"size" : @(sz)}];
        }
    }
    [hits sortUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
        return [y[@"date"] compare:x[@"date"]];
    }];
    for (NSDictionary *h in hits) {
        unsigned long long sz = [h[@"size"] unsignedLongLongValue];
        NSString *human = (sz >= 1024ULL * 1024ULL)
            ? [NSString stringWithFormat:@"%.1f MB", (double)sz / (1024.0 * 1024.0)]
            : [NSString stringWithFormat:@"%.0f KB", (double)sz / 1024.0];
        [self.rows addObject:[NSString stringWithFormat:@"%@   %@", h[@"name"], human]];
        [self.rowPaths addObject:h[@"path"]];
    }
    if (self.rows.count == 0) {
        [self.rows addObject:@"（还没有产物）"];
        [self.rows addObject:@" 点上面「▶ 构建」先编一次"];
    }
    self.sectLbl.text = [NSString stringWithFormat:@"PRODUCTS  %lu", (unsigned long)hits.count];
    self.titleLbl.text = [NSString stringWithFormat:@"%@  ·  产物", XCVer];
    [self.list reloadData];
}

// 产物点一下就能 AirDrop 到手机 / 存到「文件」
- (void)sharePath:(NSString *)path {
    if (!XCExists(path)) { [self flash:@"产物不见了，重新构建一次"]; return; }
    NSURL *u = [NSURL fileURLWithPath:path];
    UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:@[u]
                                                                    applicationActivities:nil];
    if (vc.popoverPresentationController) {
        vc.popoverPresentationController.sourceView = self.view;
        vc.popoverPresentationController.sourceRect =
            CGRectMake(self.view.bounds.size.width * 0.5, 60, 1, 1);
    }
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)alertTitle:(NSString *)t message:(NSString *)m {
    XCShowSheet(self, t, m, nil, @"知道了", nil, nil, nil, nil);
}

#pragma mark - 构建

- (void)onSettings {
    NSString *root = self.projectRoot ?: self.listDir;
    if (!root || !XCIsDir(root)) {
        [self alertTitle:@"先打开一个项目" message:@"左边点进项目目录（有 xc_build.sh 或 Makefile 的那层），再点 ⚙ 设置"];
        return;
    }
    XCProjectSettingsController *s = [[XCProjectSettingsController alloc] init];
    s.root = root;
    s.arch = self.buildArch ?: @"arm64";
    s.route = self.routeChoice ?: @"auto";
    __weak typeof(self) weakSelf = self;
    s.onArch = ^(NSString *a) {
        __strong typeof(weakSelf) self2 = weakSelf;
        if (!self2) return;
        self2.buildArch = a;
        [self2 logLine:[NSString stringWithFormat:@"架构 → %@", a] color:XCDim()];
        [self2 updateStatus];
        [self2 saveUIState];
    };
    s.onRoute = ^(NSString *r) {
        __strong typeof(weakSelf) self2 = weakSelf;
        if (!self2) return;
        self2.routeChoice = r;
        [self2 refreshRouteBtn];
        [self2 updateStatus];
        [self2 logLine:[NSString stringWithFormat:@"路线 → %@", [self2 routeLabel]] color:XCDim()];
    };
    s.onSdk = ^{
        __strong typeof(weakSelf) self2 = weakSelf;
        if (!self2) return;
        NSString *sc = XCReadText(@"/var/jb/opt/xcpad/sdk.choice");
        sc = [(sc ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        self2.sdkLabel = sc.length ? [NSString stringWithFormat:@"SDK %@", [sc lastPathComponent]]
                                   : @"SDK 自动";
        [self2 updateStatus];
        [self2 logLine:@"SDK 已切换（下一次构建生效）" color:XCDim()];
    };
    s.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:s animated:YES completion:nil];
}

- (void)setBuildStatus:(NSString *)text color:(UIColor *)c {
    self.statusPill.text = text;
    self.statusPill.textColor = c ?: XCDim();
    self.statusDot.backgroundColor = c ?: XCDim2();
    [self.view setNeedsLayout];
}

- (void)onBuild {
    [self buildThenInstall:NO];
}

- (void)onInstall {
    [self buildThenInstall:YES];
}

- (NSString *)baseEnv {
    return [NSString stringWithFormat:
        // 世界 J：工具在 /usr/bin、/bin、/basebin；后面几段是给 rootless/兼容路径兜底的
        @"export PATH=/usr/bin:/bin:/usr/local/bin:/basebin:/usr/sbin:/sbin"
         ":/var/jb/usr/bin:/var/jb/bin:/rootfs/usr/bin:/rootfs/bin\n"
        @"export THEOS=%@\n"
        @"export THEOS_PACKAGE_SCHEME=rootless\n"
        @"export ARCH=%@\n"
        @"export XCP_ROUTE=%@\n"
        @"export XCPAD_TOOLS=%@\n"
        @"export SDK=%@\n"
        @"export XCPAD=1\n",
        XCJBToolPath(XCJBP(XCTheosDir)), self.buildArch ?: @"arm64", self.routeChoice ?: @"auto",
        XCJBToolPath(XCResolvedToolsDir()) ?: @"/var/jb/opt/xcpad/tools",
        (XCPickedSDK() ?: @"")];
}

// 路线 B 的入口：把工程推给 guest 的内核，边跑边把日志接到控制台。
// 不碰 sh / 守护进程 / jbroot —— 这几样在未越狱设备上一样都没有。
// 构建日志一行一行往 UIKit 里塞会拖慢主线程（模拟器本身在吃 CPU），
// 这里攒 0.1 秒批量刷一次：输入响应的优先级高于日志的实时性。
static NSMutableArray<NSString *> *gBuildLogBuf = nil;
static NSTimer *gBuildLogTimer = nil;

- (void)enqueueBuildLine:(NSString *)line {
    if (!line) return;
    if (!gBuildLogBuf) {
        gBuildLogBuf = [NSMutableArray array];
    }
    [gBuildLogBuf addObject:line];
    if (gBuildLogTimer) return;
    __weak typeof(self) weakSelf = self;
    gBuildLogTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) {
            [t invalidate];
            gBuildLogTimer = nil;
            return;
        }
        [s flushBuildLogLines];
    }];
}

- (void)flushBuildLogLines {
    if (gBuildLogBuf.count == 0) {
        if (gBuildLogTimer) {
            [gBuildLogTimer invalidate];
            gBuildLogTimer = nil;
        }
        return;
    }
    NSArray<NSString *> *batch = [gBuildLogBuf copy];
    [gBuildLogBuf removeAllObjects];
    for (NSString *l in batch) {
        [self handleOutputLine:l];
    }
}

- (void)buildViaRouteB:(BOOL)installAfter root:(NSString *)root command:(NSString *)cmd builtin:(BOOL)useBuiltin {
    self.building = YES;
    self.pendingInstall = installAfter;
    [self setBuildStatus:@"构建中（路线 B · 设备内 Linux）…" color:[UIColor systemYellowColor]];
    [self resetDiagnostics];
    [self clearConsole];
    [self setConsoleVisible:YES];
    [self logLine:@"== 路线 B：App 进程内 iSH 内核（Alpine）==" color:[UIColor systemGrayColor]];

    __weak typeof(self) weakSelf = self;
    NSString *bundle = [[NSBundle mainBundle] bundlePath];
    NSString *container = XCRootDir;

    // 这里所有 UI 操作都必须回主线程。之前这几行是在后台队列里直接摸 UIKit，
    // 真机上表现为「点构建就卡住、一行日志都不出」——这就是那个根因。
    void (^uiLog)(NSString *, UIColor *) = ^(NSString *s, UIColor *c) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) me = weakSelf;
            if (me) { [me logLine:s color:c]; }
        });
    };
    void (^uiDone)(int) = ^(int st) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) me = weakSelf;
            if (me) { [me finishBuild:st]; }
        });
    };

    // 心跳：每 15 秒一行，彻底杜绝「界面像死了」
    __block dispatch_source_t hb = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                          dispatch_get_main_queue());
    dispatch_source_set_timer(hb, dispatch_time(DISPATCH_TIME_NOW, 15ull * NSEC_PER_SEC),
                              15ull * NSEC_PER_SEC, 1ull * NSEC_PER_SEC);
    dispatch_source_set_event_handler(hb, ^{
        __strong typeof(weakSelf) me = weakSelf;
        if (!me || !me.building) { dispatch_source_cancel(hb); hb = nil; return; }
        [me logLine:@"[B] 仍在跑…（每 15 秒一行，说明没死）" color:XCDim()];
    });
    dispatch_resume(hb);
    [UIApplication sharedApplication].idleTimerDisabled = YES;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *reason = nil;
        XCIBuildRunner *runner = [XCIBuildRunner shared];
        NSString *rootfs = [runner prepareRootfsWithBundleRoot:bundle
                                               containerRoot:container
                                                   progress:^(NSString *line) {
            __strong typeof(weakSelf) me = weakSelf;
            if (me) { [me handleOutputLine:line]; }
        }
                                                     reason:&reason];
        if (!rootfs) {
            uiLog([NSString stringWithFormat:@"✗ rootfs 准备失败：%@", reason ?: @"原因不明"],
                  [UIColor systemRedColor]);
            uiDone(-1);
            return;
        }
        uiLog([NSString stringWithFormat:@"rootfs %@", rootfs], XCDim());
        uiLog(@"boot 内核中（首次会挂载 fakefs，可能要几十秒）…", XCDim());
        if (![runner ensureBooted:rootfs reason:&reason]) {
            uiLog([NSString stringWithFormat:@"✗ 内核 boot 失败：%@", reason ?: @"原因不明"],
                  [UIColor systemRedColor]);
            uiDone(-1);
            return;
        }
        uiLog(@"✓ 内核 boot 完成", XCDim());

        // 工具链已经预装在 fakefs 里（构建这份 IPA 时就在 CI 装好了，照参考包 TheosLab 的做法：
        // 运行时不再 apk / 不再下载），这里只做一件事：把 clang 包装脚本放进 PATH 最前，
        // 并把 SDK 路径交给项目脚本——项目模板一行都不用改。
        // 用 export 而不是前缀赋值：自证那几行也要看得见这些变量
        NSString *envLine =
            @"export PATH=/opt/xcpad/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin\n"
             "export SDK=/opt/sdk/iPhoneOS16.5.sdk\n"
             "export THEOS=/opt/theos\n"
             "export ARCHS=arm64\n"
             "export TARGET=iphone:clang:16.5:16.0\n"
             "export HOME=/root\n";
        // 构建前自证：环境、工具、工程脚本长什么样——真机上一眼看出死在谁身上
        NSString *preflight =
            @"echo '[B] --- 环境 ---'\n"
             "echo \"PATH=$PATH\"\n"
             "echo \"THEOS=$THEOS\"\n"
             "echo \"SDK=$SDK\"\n"
             "printf 'make: '; make --version 2>&1 | head -1\n"
             "printf 'clang: '; /usr/lib/llvm17/bin/clang --version 2>&1 | head -1\n"
             "printf 'ldid: '; ldid 2>&1 | head -1\n"
             "echo '[B] --- 工程目录 ---'\n"
             "ls -la 2>&1 | head -20\n"
             "echo '[B] --- 源文件大小 ---'\n"
             "wc -c *.m *.plist 2>/dev/null\n"
             "echo '[B] --- main.m 前 3 行 ---'\n"
             "head -3 main.m 2>/dev/null\n"
             "if [ -f xc_build.sh ]; then echo '[B] --- xc_build.sh 前 3 行 ---'; head -3 xc_build.sh; fi\n"
             "if [ -f Makefile ]; then echo '[B] --- Makefile 前 3 行 ---'; head -3 Makefile; fi\n"
             "echo '[B] --- 开始构建 ---'\n";
        NSString *realCmd = cmd;
        if (useBuiltin) {
            // heredoc 用带引号的分隔符，脚本里的 $ 不会被提前展开
            realCmd = [NSString stringWithFormat:
                       @"cat > /tmp/xc_rb.sh <<'XCRBEOF'\n%@\nXCRBEOF\nsh /tmp/xc_rb.sh\n",
                       XCRouteBBuildSH()];
        }
        NSString *cmd2 = [NSString stringWithFormat:@"%@%@%@", envLine, preflight, realCmd];
        uiLog(@"✓ 工具链已预置（clang17 + ld64.lld + SDK + ldid），开始推工程文件", XCDim());
        [runner buildProjectAt:root command:cmd2 log:^(NSString *line) {
            __strong typeof(weakSelf) me = weakSelf;
            if (me) { [me enqueueBuildLine:line]; }
        } done:^(int status) {
            uiDone(status);
        }];
    });
}

- (void)buildThenInstall:(BOOL)installAfter {
    if (self.building) { [self flash:@"正在构建…"]; return; }
    [self saveIfDirty];

    NSString *root = self.projectRoot;
    if (!root || !XCIsDir(root)) { [self flash:@"先打开一个项目文件"]; return; }

    BOOL isRouteB = [self.routeChoice isEqualToString:@"b"];
    BOOL hasScript   = XCExists([root stringByAppendingPathComponent:@"xc_build.sh"]);
    BOOL hasMakefile = XCExists([root stringByAppendingPathComponent:@"Makefile"]);

    NSString *cmd = nil;
    BOOL useBuiltinRB = NO;
    if (isRouteB) {
        // 路线 B：Theos 工程的 Makefile 是可靠入口；没有 Makefile 时**不用**工程自带的
        // xc_build.sh（真机日志里它第 1 行就是裸命令 Theos，必然在编译前就死），
        // 改用 App 内置的路线 B 构建脚本。
        if (hasMakefile) {
            cmd = @"make package FINALPACKAGE=1 2>&1";
        } else {
            useBuiltinRB = YES;
            cmd = @"(内置路线 B 构建脚本)";
        }
    } else {
        if (hasScript) {
            cmd = @"sh ./xc_build.sh";
        } else if (hasMakefile) {
            cmd = @"make package FINALPACKAGE=1 2>&1";
        }
    }
    if (!cmd) { [self flash:@"项目里没有 xc_build.sh 或 Makefile"]; return; }

    // 路线 B：不走 sh、不走守护进程，直接在 App 进程里的 iSH 内核里编（未越狱设备也能用）
    if (isRouteB) {
        [self buildViaRouteB:installAfter root:root command:cmd builtin:useBuiltinRB];
        return;
    }

    if (!XCShellPath()) { [self buildWithoutShell:installAfter]; return; }

    self.building = YES;
    self.pendingInstall = installAfter;
    [self setBuildStatus:@"构建中…" color:[UIColor systemYellowColor]];
    [self resetDiagnostics];
    [self clearConsole];
    [self setConsoleVisible:YES];

    NSString *env = [self baseEnv];

    // 路径要给 vroot 世界能认的（jbroot 路径，或 /rootfs/ 前缀）
    NSString *toolRoot = XCJBToolPath(root);
    NSString *script = [NSString stringWithFormat:@"%@\ncd %@ || exit 1\n%@\n",
                        env, XCQ(toolRoot), cmd];

    [self logLine:[NSString stringWithFormat:@"$ cd %@", root] color:[UIColor systemGrayColor]];
    [self logLine:[NSString stringWithFormat:@"$ %@", cmd] color:[UIColor systemGrayColor]];

    __weak typeof(self) weakSelf = self;
    [XCRunner run:script
             env:nil
           title:@"build"
          onLine:^(NSString *line) {
        [weakSelf handleOutputLine:line];
    }
          onDone:^(int status) {
        __strong typeof(weakSelf) self2 = weakSelf;
        if (!self2) return;
        [self2 finishBuild:status];
    }];
}

// 没有 sh 时的三条出路：守护进程 → 免 shell 直编 → 说清楚为什么编不了
- (void)buildWithoutShell:(BOOL)installAfter {
    [self setConsoleVisible:YES];
    [self logLine:XCEnvReport() color:XCDim()];

    NSDictionary *st = [XCXcpd probe:1.2];
    if (st) { [self buildViaDaemon:installAfter status:st]; return; }
    [self logLine:@"== 守护进程没开（127.0.0.1:8231 连不上），试免 shell 直编" color:XCDim()];
    if ([self buildDirect:installAfter]) return;

    self.building = NO;
    [self setBuildStatus:@"编不了" color:[UIColor systemRedColor]];
    [self alertTitle:@"这个装法要开守护进程"
             message:[NSString stringWithFormat:
        @"%@\n\n"
        @"结论：TrollStore 装的 App 带沙盒，看不到越狱根、也起不了进程，"
        @"所以编译必须交给守护进程。\n\n"
        @"一步就好（NewTerm 里跑）：\n"
        @"    xcp-serve start\n"
        @"没有这个命令就跑：\n"
        @"    sh /var/jb/opt/xcpad/tools/xcp-serve start\n\n"
        @"想开机自启（可选）：\n"
        @"    sh /var/jb/opt/xcpad/install/05-daemon.sh\n\n"
        @"回来点「▶ 构建」，会自动走 127.0.0.1:8231。"
        @"项目就留在 App 自己的沙盒里也能编——守护进程读得到它。", XCEnvReport()]];
}

- (void)buildViaDaemon:(BOOL)installAfter status:(NSDictionary *)st {
    if (self.building) { [self flash:@"正在构建…"]; return; }
    self.building = YES;
    self.pendingInstall = installAfter;
    [self resetDiagnostics];
    [self clearConsole];
    [self setConsoleVisible:YES];
    [self setBuildStatus:@"构建中…" color:[UIColor systemYellowColor]];

    [self logLine:@"== 本地起不了 sh → 走 xcpd 守护进程编译" color:[UIColor systemGrayColor]];
    [self logLine:[NSString stringWithFormat:@"   守护进程 clang=%@  sdk=%@",
                     st[@"clang"] ?: @"?", st[@"sdk"] ?: @"?"]
            color:[UIColor systemGrayColor]];

    // 项目可能在 App 自己的沙盒容器里；守护进程是特权进程，绝对路径能直接读，
    // 只要落在白名单（共享目录 / App 容器）里就放行。
    NSString *dir = self.projectRoot;
    gXCDaemonSdk = XCPickedSDK();
    [self logLine:[NSString stringWithFormat:@"$ POST /api/build {dir: %@, route: %@, sdk: %@}",
                     dir, self.routeChoice ?: @"auto", XCPickedSDK() ?: @"自动"]
            color:[UIColor systemGrayColor]];

    __weak typeof(self) weakSelf = self;
    [XCXcpd buildDir:dir
               route:self.routeChoice ?: @"auto"
             install:installAfter
              onLine:^(NSString *line) { [weakSelf handleOutputLine:line]; }
              onDone:^(int code) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        [s finishBuild:code];
    }];
}

// 免 shell 直编：clang/ldid/python3 直接 exec，App 和插件都能出
- (BOOL)buildDirect:(BOOL)installAfter {
    NSString *proj = self.projectRoot;
    if (!proj) return NO;
    if (XCExists([proj stringByAppendingPathComponent:@"Makefile"])) return NO;   // tweak 要 make

    NSString *clang = XCFindTool(@[@"clang", @"clang-14", @"clang-16", @"clang-17"]);
    NSString *ldid  = XCFindTool(@[@"ldid"]);
    if (!clang || !ldid) return NO;

    NSString *sdk = nil;
    NSArray *sdkCands = @[@"/usr/share/SDKs/iPhoneOS.sdk",
                          @"/var/jb/opt/xcpad/sdks/iPhoneOS.sdk",
                          @"/var/jb/opt/theos/sdks/iPhoneOS16.5.sdk",
                          @"/var/jb/opt/theos/sdks/iPhoneOS16.4.sdk",
                          @"/var/jb/opt/theos/sdks/iPhoneOS16.6.sdk"];
    for (NSString *c in sdkCands) {
        NSString *rp = XCJBP(c);
        if (access(rp.fileSystemRepresentation, R_OK) == 0) { sdk = rp; break; }
    }
    if (!sdk) return NO;

    NSMutableArray<NSString *> *srcs = [NSMutableArray array];
    for (NSString *n in XCList(proj)) {
        NSString *low = n.lowercaseString;
        if ([low hasSuffix:@".m"] || [low hasSuffix:@".mm"] ||
            [low hasSuffix:@".c"] || [low hasSuffix:@".cpp"]) {
            [srcs addObject:[proj stringByAppendingPathComponent:n]];
        }
    }
    if (!srcs.count) return NO;

    BOOL isApp = XCExists([proj stringByAppendingPathComponent:@"Info.plist"]);
    NSString *name = proj.lastPathComponent;
    NSString *bundle = [NSString stringWithFormat:@"com.fujiang.%@", [name lowercaseString]];
    NSString *ent = nil;
    if (isApp) {
        NSDictionary *pl = [NSDictionary dictionaryWithContentsOfFile:
                            [proj stringByAppendingPathComponent:@"Info.plist"]];
        if ([pl isKindOfClass:[NSDictionary class]]) {
            NSString *e = pl[@"CFBundleExecutable"];
            if ([e isKindOfClass:[NSString class]] && e.length) name = e;
            NSString *b = pl[@"CFBundleIdentifier"];
            if ([b isKindOfClass:[NSString class]] && b.length) bundle = b;
        }
        NSString *ep = [proj stringByAppendingPathComponent:@"entitlements.plist"];
        if (XCExists(ep)) ent = ep;
    }

    NSString *buildDir = [proj stringByAppendingPathComponent:@"build"];
    XCEnsureDir(buildDir);

    NSMutableArray<NSString *> *args = [NSMutableArray array];
    [args addObjectsFromArray:@[@"-target",
        [NSString stringWithFormat:@"%@-apple-ios16.0", self.buildArch ?: @"arm64"],
        @"-isysroot", sdk, @"-fobjc-arc", @"-fblocks", @"-O2", @"-I", proj]];
    [args addObjectsFromArray:srcs];
    [args addObjectsFromArray:@[@"-framework", @"Foundation", @"-framework", @"UIKit"]];
    if (isApp) [args addObjectsFromArray:@[@"-framework", @"CoreGraphics"]];

    NSString *outBin = nil;
    NSString *appDir = nil;
    if (isApp) {
        XCEnsureDir([buildDir stringByAppendingPathComponent:@"Payload"]);
        appDir = [buildDir stringByAppendingPathComponent:
                  [NSString stringWithFormat:@"Payload/%@.app", name]];
        XCEnsureDir(appDir);
        outBin = [appDir stringByAppendingPathComponent:name];
    } else {
        [args addObjectsFromArray:@[@"-dynamiclib", @"-install_name",
            [NSString stringWithFormat:@"@executable_path/%@.dylib", name]]];
        outBin = [buildDir stringByAppendingPathComponent:
                  [NSString stringWithFormat:@"%@.dylib", name]];
    }
    [args addObjectsFromArray:@[@"-o", outBin]];

    self.building = YES;
    self.pendingInstall = installAfter;
    [self resetDiagnostics];
    [self clearConsole];
    [self setConsoleVisible:YES];
    [self setBuildStatus:@"构建中…" color:[UIColor systemYellowColor]];
    [self logLine:@"== 免 shell 直编：clang 直接 exec，不经过 sh" color:[UIColor systemGrayColor]];

    __weak typeof(self) weakSelf = self;
    NSDictionary *env = @{@"PATH" : @"/var/jb/usr/bin:/var/jb/bin:/var/jb/usr/local/bin:/usr/bin:/bin"};
    [XCRunner runExec:clang args:args env:env title:@"clang"
               onLine:^(NSString *line) { [weakSelf handleOutputLine:line]; }
               onDone:^(int code) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        if (code != 0) { [s finishBuild:code]; return; }
        [s logLine:[NSString stringWithFormat:@"✓ 编译完成 %@", outBin]
             color:[UIColor systemGreenColor]];
        [s signWith:ldid entitlements:ent binary:outBin then:^{
            if (isApp) [s packageAppAtDir:appDir name:name bundle:bundle];
            else       [s finishBuild:0];
        }];
    }];
    return YES;
}

- (void)signWith:(NSString *)ldid
    entitlements:(NSString *)ent
          binary:(NSString *)bin
            then:(void (^)(void))next {
    NSMutableArray<NSString *> *a = [NSMutableArray array];
    [a addObject:(ent.length ? [NSString stringWithFormat:@"-S%@", ent] : @"-S")];
    [a addObject:bin];
    __weak typeof(self) weakSelf = self;
    [XCRunner runExec:ldid args:a env:nil title:@"ldid"
               onLine:^(NSString *line) { [weakSelf handleOutputLine:line]; }
               onDone:^(int code) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        if (code != 0) {
            [s logLine:@"✗ ldid 签名失败（没签名装上去会 Killed: 9）" color:[UIColor systemRedColor]];
            [s finishBuild:code];
            return;
        }
        [s logLine:@"✓ 已签名（ldid）" color:[UIColor systemGreenColor]];
        if (next) next();
    }];
}

- (void)packageAppAtDir:(NSString *)appDir name:(NSString *)name bundle:(NSString *)bundle {
    NSString *proj = self.projectRoot;
    NSString *srcPlist = [proj stringByAppendingPathComponent:@"Info.plist"];
    NSString *dstPlist = [appDir stringByAppendingPathComponent:@"Info.plist"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:dstPlist error:NULL];
    if (![fm copyItemAtPath:srcPlist toPath:dstPlist error:NULL]) {
        [self logLine:@"✗ 复制 Info.plist 失败" color:[UIColor systemRedColor]];
    }
    XCWriteText([appDir stringByAppendingPathComponent:@"PkgInfo"], @"APPL????");
    chmod([appDir stringByAppendingPathComponent:name].fileSystemRepresentation, 0755);

    NSString *tools = XCResolvedToolsDir();
    NSString *ipaPy = tools ? [tools stringByAppendingPathComponent:@"ipa.py"] : nil;
    NSString *py = XCFindTool(@[@"python3", @"python"]);
    if (!py || !ipaPy || !XCExists(ipaPy)) {
        [self logLine:@"✗ 没 python3 或 ipa.py，跳过打 IPA（.app 已在 build/Payload 下）"
                color:[UIColor systemRedColor]];
        [self finishBuild:0];
        return;
    }
    NSString *payload = [proj stringByAppendingPathComponent:@"build/Payload"];
    NSString *ipa = [proj stringByAppendingPathComponent:
                     [NSString stringWithFormat:@"build/%@.ipa", name]];
    __weak typeof(self) weakSelf = self;
    [XCRunner runExec:py args:@[ipaPy, payload, ipa, bundle] env:nil title:@"ipa.py"
               onLine:^(NSString *line) { [weakSelf handleOutputLine:line]; }
               onDone:^(int code) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        if (code == 0) {
            [s logLine:[NSString stringWithFormat:@"✓ 打出 %@", ipa]
                 color:[UIColor systemGreenColor]];
        }
        [s finishBuild:code];
    }];
}

- (NSString *)relToRoot:(NSString *)abs {
    NSString *r = XCRootDir ?: @"";
    if (r.length && [abs hasPrefix:r]) {
        NSString *s = [abs substringFromIndex:r.length];
        while ([s hasPrefix:@"/"]) s = [s substringFromIndex:1];
        return s;
    }
    return abs ?: @"";
}

// 构建产物在 guest 的 fakefs 里，宿主看不到——用 base64 从 stdin 反着拉回来（小文件够用）
- (void)exportArtifactFromProject:(NSString *)proj {
    if (!proj.length) return;
    NSString *name = [proj lastPathComponent];
    NSString *guestIpa = [proj stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"build/%@.ipa", name]];
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"MMdd-HHmmss";
    NSString *builds = [XCRootDir stringByAppendingPathComponent:@"Builds"];
    [[NSFileManager defaultManager] createDirectoryAtPath:builds
                             withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *dest = [builds stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"%@-%@.ipa", name, [df stringFromDate:[NSDate date]]]];

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        NSData *data = nil;
        if ([XCIRouteB shared].isBooted) {
            data = [[XCIBuildRunner shared] pullGuestFile:guestIpa];
        }
        if (data.length == 0) {
            data = [NSData dataWithContentsOfFile:guestIpa];   // 路线 A：本来就在设备盘上
        }
        if (data.length == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [s logLine:@"（没有取到 ipa，产物可能没生成：看上面 == 打包 那几行）"
                      color:XCDim()];
            });
            return;
        }
        // 顺手在工程目录 build/ 里放一份：guest 里的 build/ 宿主看不见，左栏也就一直是空的
        NSString *hostBuild = [proj stringByAppendingPathComponent:@"build"];
        [[NSFileManager defaultManager] createDirectoryAtPath:hostBuild
                                 withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *hostIpa = [hostBuild stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"%@.ipa", name]];
        [data writeToFile:hostIpa options:NSDataWritingAtomic error:NULL];

        NSError *err = nil;
        if (![data writeToFile:dest options:NSDataWritingAtomic error:&err]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [s logLine:[NSString stringWithFormat:@"✗ 导出失败：%@", err.localizedDescription]
                      color:[UIColor systemRedColor]];
            });
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [s logLine:[NSString stringWithFormat:@"✓ 产物已导出：%@（%.1f KB）",
                        dest, data.length / 1024.0]
                  color:[UIColor systemGreenColor]];
            [s logLine:[NSString stringWithFormat:@"✓ 工程里也放了一份：%@/build/%@.ipa", name, name]
                  color:XCDim()];
            [s reloadList];
            [s shareArtifactAt:dest];
        });
    });
}

- (void)shareArtifactAt:(NSString *)path {
    UIActivityViewController *vc =
        [[UIActivityViewController alloc] initWithActivityItems:@[ [NSURL fileURLWithPath:path] ]
                                         applicationActivities:nil];
    if (vc.popoverPresentationController) {
        vc.popoverPresentationController.sourceView = self.view;
        vc.popoverPresentationController.sourceRect =
            CGRectMake(self.view.bounds.size.width / 2.0, self.view.bounds.size.height / 2.0, 1, 1);
    }
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)finishBuild:(int)status {
    [self flushBuildLogLines];
    self.building = NO;
    [self updateStatus];
    if (status != 0 && self.navTab == 1) [self reloadList];
    [UIApplication sharedApplication].idleTimerDisabled = NO;
    if (status == 0) {
        [self logLine:@"✓ 构建成功" color:[UIColor systemGreenColor]];
        self.status.text = @"构建成功";
        [self setBuildStatus:[NSString stringWithFormat:@"✓ 构建成功 · %@", XCClock()]
                        color:[UIColor systemGreenColor]];
        [self reloadList];
        [self exportArtifactFromProject:self.projectRoot];
        if (self.pendingInstall) {
            self.pendingInstall = NO;
            [self doInstall];
        }
    } else {
        [self logLine:[NSString stringWithFormat:@"✗ 构建失败（exit %d）", status]
                 color:[UIColor systemRedColor]];
        [self setBuildStatus:[NSString stringWithFormat:@"✗ 构建失败 · %lu 错误",
                               (unsigned long)self.problems.count]
                        color:[UIColor systemRedColor]];
        self.status.text = [NSString stringWithFormat:@"构建失败 %d / 错误 %lu",
                             status, (unsigned long)self.problems.count];
        self.pendingInstall = NO;
    }
}

- (void)resetDiagnostics {
    [self.problems removeAllObjects];
    self.diagnosticRoot = (self.projectRoot ?: self.listDir).stringByStandardizingPath;
    self.editedSources = [NSMutableSet set];
    self.issueChip.accessibilityLabel = @"构建中";
    self.issueChip.text = @"构建中…";
    self.issueChip.textColor = XCDim2();
    self.gutter.markers = nil;
    [self.gutter setNeedsDisplay];
    if (self.navTab == 1) [self reloadList];
}

// 保留子目录及构建时的工程根，不能拿另一个工程的同名文件兜底。
- (NSString *)diagnosticPath:(NSString *)file {
    NSString *root = self.diagnosticRoot;
    if (!root.length || !file.length) return nil;
    if ([file hasPrefix:@"/rootfs/"]) file = [file substringFromIndex:7];
    NSString *path = file.isAbsolutePath ? file : [root stringByAppendingPathComponent:file];
    path = path.stringByStandardizingPath;
    return [path hasPrefix:[root stringByAppendingString:@"/"]] ? path : nil;
}

- (void)refreshMarkers {
    NSString *path = self.openFile.stringByStandardizingPath;
    NSMutableDictionary *markers = [NSMutableDictionary dictionary];
    if (path && ![self.editedSources containsObject:path]) {
        for (NSDictionary *p in self.problems) {
            if (![p[@"path"] isEqualToString:path]) continue;
            NSNumber *line = p[@"line"];
            BOOL warning = [p[@"sev"] isEqualToString:@"warning"];
            if (!warning || !markers[line]) markers[line] = warning ? XCWarn() : XCErr();
        }
    }
    self.gutter.markers = markers;
    [self.gutter setNeedsDisplay];
}

- (void)handleOutputLine:(NSString *)line {
    UIColor *c = [UIColor colorWithWhite:0.92 alpha:1.0];
    NSRegularExpression *re = [NSRegularExpression
        regularExpressionWithPattern:@"^(.+?):([0-9]+):([0-9]+): (error|warning|note|fatal error): (.+)$"
                             options:0
                               error:NULL];
    NSTextCheckingResult *m = [re firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
    if (m) {
        NSString *file = [line substringWithRange:[m rangeAtIndex:1]];
        NSInteger ln  = [[line substringWithRange:[m rangeAtIndex:2]] integerValue];
        NSInteger col = [[line substringWithRange:[m rangeAtIndex:3]] integerValue];
        NSString *sev = [line substringWithRange:[m rangeAtIndex:4]];
        NSString *msg = [line substringWithRange:[m rangeAtIndex:5]];
        if (![sev isEqualToString:@"note"]) {
            NSString *path = [self diagnosticPath:file] ?: @"";
            [self.problems addObject:@{@"file" : file, @"path" : path, @"line" : @(ln),
                                       @"col" : @(col), @"sev" : sev, @"msg" : msg}];
            if ([path isEqualToString:self.openFile.stringByStandardizingPath]) [self refreshMarkers];
        }
        c = [sev hasSuffix:@"error"] ? [UIColor systemRedColor] : [UIColor systemYellowColor];
        self.status.text = [NSString stringWithFormat:@"%@:%ld:%ld %@", [file lastPathComponent], (long)ln, (long)col, sev];
    } else if ([line hasPrefix:@"✓"] || [line hasPrefix:@"OK:"] || [line rangeOfString:@"构建成功"].location != NSNotFound) {
        c = [UIColor systemGreenColor];
    } else if ([line rangeOfString:@"错误"].location != NSNotFound ||
               [line rangeOfString:@"error:"].location != NSNotFound) {
        c = [UIColor systemRedColor];
    }
    [self logLine:line color:c];
}

#pragma mark - 安装

- (void)doInstall {
    NSString *root = self.projectRoot;
    if (!root) { [self flash:@"没有项目"]; return; }

    NSArray<NSString *> *dirs = @[ [root stringByAppendingPathComponent:@"build"],
                                   [root stringByAppendingPathComponent:@"packages"] ];
    NSString *best = nil;
    NSDate *bestDate = nil;
    for (NSString *d in dirs) {
        for (NSString *name in XCList(d)) {
            if (!([name hasSuffix:@".deb"] || [name hasSuffix:@".ipa"] ||
                  [name hasSuffix:@".app"] || [name hasSuffix:@".dylib"])) continue;
            NSString *full = [d stringByAppendingPathComponent:name];
            NSDictionary *a = [[NSFileManager defaultManager] attributesOfItemAtPath:full error:NULL];
            NSDate *date = a[NSFileModificationDate];
            if (!bestDate || [date compare:bestDate] == NSOrderedDescending) {
                bestDate = date;
                best = full;
            }
        }
    }
    if (!best) { [self flash:@"没找到 .ipa / .deb / .app"]; return; }

    NSString *ent = [root stringByAppendingPathComponent:@"entitlements.plist"];
    NSString *script = nil;

    if ([best hasSuffix:@".dylib"]) {
        // 插件：塞进越狱注入目录，配同名 Filter.plist
        NSString *base = [[best lastPathComponent] stringByDeletingPathExtension];
        NSString *filter = [root stringByAppendingPathComponent:@"Filter.plist"];
        NSString *cpFilter = XCExists(filter)
            ? [NSString stringWithFormat:@"cp %@ \"$D/%@.plist\"\n", XCQ(filter), base]
            : @"";
        script = [NSString stringWithFormat:
            @"export PATH=/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin\n"
            @"set -e\n"
            @"D=/var/jb/Library/MobileSubstrate/DynamicLibraries\n"
            @"mkdir -p \"$D\"\n"
            @"cp %@ \"$D/%@.dylib\"\n"
            @"%@"
            @"chmod 755 \"$D/%@.dylib\"\n"
            @"echo '✓ 插件已放进注入目录，重启目标 App 生效'\n"
            @"echo \"   $D\"\n", XCQ(best), base, cpFilter, base];
    } else if ([best hasSuffix:@".deb"]) {
        script = [NSString stringWithFormat:
            @"export PATH=/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin\n"
            @"set -e\n"
            @"echo '==> dpkg -i %@'\n"
            @"dpkg -i %@\n"
            @"(/var/jb/usr/bin/sbreload >/dev/null 2>&1 || killall -9 SpringBoard) &\n"
            @"echo '✓ 已安装 deb，正在注销桌面'\n", XCQ(best), XCQ(best)];
    } else {
        // 安装优先级（按实机报告）：TrollStore(uiopen) → 特权目录 + uicache
        NSString *tryTroll = [best hasSuffix:@".ipa"] ? [NSString stringWithFormat:
            @"if [ -x /var/jb/usr/bin/uiopen ] || command -v uiopen >/dev/null 2>&1; then\n"
            @"  echo '==> 先试 TrollStore: uiopen'\n"
            @"  uiopen --url \"apple-magnifier://install?url=file://%@\" >/dev/null 2>&1 && {\n"
            @"    echo '✓ 已交给 TrollStore 安装，看桌面'\n"
            @"    exit 0\n"
            @"  }\n"
            @"  echo '    uiopen 没成功，回退到 /var/jb/Applications'\n"
            @"fi\n", best] : @"";

        NSString *src = best;
        NSString *unzip = @"";
        if ([best hasSuffix:@".ipa"]) {
            src = @"/tmp/xcpad-install-payload";
            unzip = [NSString stringWithFormat:
                @"rm -rf /tmp/xc_ipd /tmp/xcpad-install-payload\n"
                @"mkdir -p /tmp/xc_ipd\n"
                @"unzip -q -o %@ -d /tmp/xc_ipd 2>/dev/null || python3 -c \"import zipfile,sys;zipfile.ZipFile(sys.argv[1]).extractall('/tmp/xc_ipd')\" %@\n"
                @"APP=$(ls -d /tmp/xc_ipd/Payload/*.app 2>/dev/null | head -1)\n"
                @"[ -n \"$APP\" ] || { echo '错误: IPA 里没有 Payload/*.app'; exit 1; }\n"
                @"rm -rf /tmp/xcpad-install-payload\n"
                @"mv \"$APP\" /tmp/xcpad-install-payload\n", XCQ(best), XCQ(best)];
        }
        NSString *sign = XCExists(ent)
            ? [NSString stringWithFormat:
                   @"ldid -S%@ \"/var/jb/Applications/$NAME.app/$NAME\" 2>/dev/null || true\n", XCQ(ent)]
            : @"ldid -S \"/var/jb/Applications/$NAME.app/$NAME\" 2>/dev/null || true\n";

        script = [NSString stringWithFormat:
            @"export PATH=/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin\n"
            @"set -e\n"
            @"%@"
            @"%@"
            @"APP=%@\n"
            @"NAME=$(basename \"$APP\" .app)\n"
            @"echo \"==> 安装 $NAME\"\n"
            @"mkdir -p /var/jb/Applications\n"
            @"rm -rf \"/var/jb/Applications/$NAME.app\"\n"
            @"cp -R \"$APP\" \"/var/jb/Applications/$NAME.app\"\n"
            @"chmod -R 0755 \"/var/jb/Applications/$NAME.app\"\n"
            @"%@"
            @"chmod 0755 \"/var/jb/Applications/$NAME.app/$NAME\" 2>/dev/null || true\n"
            @"/var/jb/usr/bin/uicache -p \"/var/jb/Applications/$NAME.app\" 2>/dev/null || true\n"
            @"echo \"✓ 已装到 /var/jb/Applications/$NAME.app，回桌面看图标\"\n", tryTroll, unzip, XCQ(src), sign];
    }

    [self setConsoleVisible:YES];
    [self logLine:@"$ 安装产物…" color:[UIColor systemGrayColor]];
    __weak typeof(self) weakSelf = self;
    [XCRunner run:script
             env:nil
           title:@"install"
          onLine:^(NSString *line) { [weakSelf logLine:line color:[UIColor colorWithWhite:0.92 alpha:1.0]]; }
          onDone:^(int status) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        if (status == 0) {
            [s logLine:@"✓ 安装完成" color:[UIColor systemGreenColor]];
            s.status.text = @"安装完成";
        } else {
            [s logLine:[NSString stringWithFormat:@"✗ 安装失败 exit %d", status]
                 color:[UIColor systemRedColor]];
            s.status.text = @"安装失败";
        }
    }];
}

#pragma mark - 手动跑命令（别拿编辑器当终端）

- (void)onCommand {
    if (self.building) { [self flash:@"还在跑，等它完"]; return; }
    __weak typeof(self) ws = self;
    XCShowSheet(self, @"跑一条命令", @"和 SSH 里敲的一样，输出进调试区", nil, @"跑",
                @"clang --version", nil, nil, ^(NSString *text) {
        __strong typeof(ws) s = ws;
        if (s) [s runCommand:text];
    });
}

- (void)runCommand:(NSString *)cmd {
    cmd = [cmd stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!cmd.length) return;
    if (self.building) { [self flash:@"还在跑，等它完"]; return; }

    [self saveIfDirty];
    self.building = YES;
    [self resetDiagnostics];
    [self clearConsole];
    [self setConsoleVisible:YES];
    [self logLine:[NSString stringWithFormat:@"$ %@", cmd] color:[UIColor systemGrayColor]];

    NSString *script = [[self baseEnv] stringByAppendingString:cmd];
    __weak typeof(self) weakSelf = self;
    [XCRunner run:script
             env:nil
           title:@"cmd"
          onLine:^(NSString *line) { [weakSelf handleOutputLine:line]; }
          onDone:^(int status) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        s.building = NO;
        if (status == 0) {
            [s logLine:@"✓ 结束（exit 0）" color:[UIColor systemGreenColor]];
        } else {
            [s logLine:[NSString stringWithFormat:@"✗ 结束（exit %d）", status]
                 color:[UIColor systemRedColor]];
        }
        if (s.navTab == 1) [s reloadList];
        [s updateStatus];
    }];
}

- (void)onClearConsole {
    [self clearConsole];
}

- (void)onPullRefresh {
    [self saveIfDirty];
    [self reloadList];
    [self.list.refreshControl endRefreshing];
}

- (void)onBecameActive {
    if (self.building) return;
    [self reloadList];
}

#pragma mark - 日志 / 状态

- (void)clearConsole {
    self.consoleHasOutput = NO;
    NSDictionary *attrs = @{
        NSFontAttributeName : self.console.font ?: [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular],
        NSForegroundColorAttributeName : XCDim2()
    };
    NSString *hint = [NSString stringWithFormat:
        @"%@ · 还没有输出 · 点「▶ 构建」，或「命令」跑一条（比如 clang --version）\n", XCVer];
    self.console.attributedText = [[NSAttributedString alloc] initWithString:hint
                                                                attributes:attrs];
}

- (void)logLine:(NSString *)line color:(UIColor *)color {
    if (!line) return;
    if (!self.consoleHasOutput) {
        self.consoleHasOutput = YES;
        self.console.text = @"";
    }
    NSString *text = [line stringByAppendingString:@"\n"];
    NSDictionary *attrs = @{
        NSFontAttributeName : self.console.font ?: [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular],
        NSForegroundColorAttributeName : color ?: [UIColor whiteColor]
    };
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:text attributes:attrs];
    [[self.console textStorage] appendAttributedString:as];
    if (self.console.textStorage.length > 2) {
        [self.console scrollRangeToVisible:NSMakeRange(self.console.textStorage.length - 1, 1)];
    }
}

- (void)setConsoleVisible:(BOOL)v {
    // 注意：这是 property 的 setter，必须直接写 ivar，否则递归
    if (_consoleVisible == v) return;
    _consoleVisible = v;
    self.console.hidden = !v;
    self.consoleHead.hidden = !v;
    [self.view setNeedsLayout];
    [self saveUIState];
}

- (void)onToggleConsole {
    [self setConsoleVisible:!self.consoleVisible];
}

- (void)onDiag {
    NSString *proj = self.projectRoot ?: @"（没打开项目）";
    NSArray *head = @[
        [NSString stringWithFormat:@"== XCPad 诊断 %@ ==", XCVer],
        [NSString stringWithFormat:@"root    %@ (%@)", XCRootDir ?: @"?", gRootNote ?: @"?"],
        [NSString stringWithFormat:@"proj    %@", proj],
        [NSString stringWithFormat:@"sh      %@", XCShellPath() ?: @"✗ 没有"],
        XCEnvReport(),
    ];
    [self setConsoleVisible:YES];
    [self logLine:[head componentsJoinedByString:@"\n"] color:[UIColor colorWithWhite:0.88 alpha:1]];

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *st = [XCXcpd getJSON:@"/api/status" timeout:1.2];
        NSDictionary *dg = st ? [XCXcpd getJSON:@"/api/diag" timeout:2.0] : nil;
        NSMutableArray *out = [head mutableCopy];
        if (st) {
            [out addObject:[NSString stringWithFormat:@"xcpd    √ clang=%@ sdk=%@ jailbreak=%@",
                            st[@"clang"] ?: @"?", st[@"sdk"] ?: @"?", st[@"jailbreak"] ?: @"?"]];
        } else {
            [out addObject:@"xcpd    × 127.0.0.1:8231 连不上"];
            [out addObject:@"        先跑：sh /var/jb/opt/xcpad/install/05-daemon.sh"];
        }
        if ([dg isKindOfClass:[NSDictionary class]]) {
            NSDictionary *w = dg[@"which"];
            NSArray *sdk = dg[@"sdk_hit"];
            [out addObject:[NSString stringWithFormat:@"守护    user=%@ uname=%@ root可写=%@",
                            dg[@"user"] ?: @"?", dg[@"uname"] ?: @"?", dg[@"root_writable"]]];
            [out addObject:[NSString stringWithFormat:@"守护    jb=%@ real=%@ 可读=%@",
                            dg[@"jb"] ?: @"?", dg[@"jb_real"] ?: @"?", dg[@"jb_readable"]]];
            [out addObject:[NSString stringWithFormat:@"守护    which clang=%@ ldid=%@ py=%@ make=%@",
                            w[@"clang"] ?: @"-", w[@"ldid"] ?: @"-",
                            w[@"python3"] ?: @"-", w[@"make"] ?: @"-"]];
            [out addObject:[NSString stringWithFormat:@"守护    sdk=%@",
                            [sdk isKindOfClass:[NSArray class]] && sdk.count
                                ? [sdk componentsJoinedByString:@" , "] : @"没找到"]];
            [out addObject:[NSString stringWithFormat:@"守护    PATH=%@", dg[@"path"] ?: @""]];
        }
        NSString *blk = [out componentsJoinedByString:@"\n"];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            [s logLine:blk color:[UIColor colorWithWhite:0.88 alpha:1]];
            [UIPasteboard generalPasteboard].string = blk;
            [s alertTitle:@"诊断已复制"
                  message:@"整段发我，我就能定位。内容是：版本 / 根目录 / sh / App 视角 / 守护进程视角。"];
        });
    });
}

- (void)onGutterTap:(UITapGestureRecognizer *)tap {
    if (!self.openFile || self.presentedViewController || !self.gutter.markers.count) return;
    NSInteger line = [self.gutter lineAtY:[tap locationInView:self.gutter].y];
    if (line < 1 || !self.gutter.markers[@(line)]) return;
    NSString *path = self.openFile.stringByStandardizingPath;
    NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
    NSMutableArray<NSString *> *titles = [NSMutableArray array];
    for (NSInteger pass = 0; pass < 2; ++pass) {
        for (NSDictionary *p in self.problems) {
            if (![path isEqualToString:p[@"path"]] || [p[@"line"] integerValue] != line) continue;
            BOOL warning = [p[@"sev"] isEqualToString:@"warning"];
            if (warning != (pass == 1)) continue;
            [matches addObject:p];
            [titles addObject:[NSString stringWithFormat:@"%@ · 第 %@ 列  %@",
                               warning ? @"警告" : @"错误", p[@"col"], p[@"msg"]]];
        }
    }
    if (!matches.count) return;
    [self hideCompletions];
    NSString *title = [NSString stringWithFormat:@"第 %ld 行  ·  %@", (long)line, path.lastPathComponent];
    __weak typeof(self) weakSelf = self;
    XCSheetController *sheet = XCShowSheet(nil, title, nil, titles, nil, nil, nil, ^(NSInteger i) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || (NSUInteger)i >= matches.count) return;
        if (![s.openFile.stringByStandardizingPath isEqualToString:path] ||
            [s.problems indexOfObjectIdenticalTo:matches[i]] == NSNotFound) {
            [s flash:@"诊断已更新，请重新选择"];
            return;
        }
        [s jumpToProblem:matches[i]];
    }, nil);
    sheet.multilineRows = YES;
    XCPresentSheet(self, sheet, 0);
}

- (void)onJumpError {
    if (!self.problems.count) { [self flash:@"没有编译错误"]; return; }
    for (NSDictionary *p in self.problems) {
        if (![p[@"sev"] isEqualToString:@"warning"] && [p[@"path"] length]) {
            [self jumpToProblem:p];
            return;
        }
    }
    [self jumpToProblem:self.problems.firstObject];
}

- (void)jumpToProblem:(NSDictionary *)p {
    NSString *file = p[@"path"];
    if (!file.length || !XCExists(file)) { [self flash:@"找不到工程内的出错文件"]; return; }
    if ([self.editedSources containsObject:file]) { [self flash:@"源码已修改，请重新构建以更新位置"]; return; }
    if (![file isEqualToString:self.openFile.stringByStandardizingPath]) [self openFile:file];
    if (![file isEqualToString:self.openFile.stringByStandardizingPath]) return;
    NSInteger line = [p[@"line"] integerValue];
    if (line < 1 || line > [self.gutter lineAtOffset:self.editor.textStorage.length]) {
        [self flash:@"诊断行号已失效，请重新构建"];
        return;
    }
    NSRange r = XCRangeForLine(self.editor.text, line);
    [self.editor setSelectedRange:r];
    [self.editor scrollRangeToVisible:r];
    [self.editor becomeFirstResponder];
    [self updateStatus];
    self.status.text = [NSString stringWithFormat:@"→ %@:%ld %@", [file lastPathComponent], (long)line, p[@"msg"]];
}

#pragma mark - 编译路线（两条都留，用户自己挑）

- (NSString *)routeLabel {
    if ([self.routeChoice isEqualToString:@"b"]) return @"B · 内嵌 Linux";
    if ([self.routeChoice isEqualToString:@"a"]) return @"A · 原生";
    return @"自动";
}

- (void)refreshRouteBtn {
    [self.routeBtn setTitle:[self routeLabel] forState:UIControlStateNormal];
}

- (void)onRoute {
    NSDictionary *st = [XCXcpd probe:0.7];
    NSDictionary *rs = [st[@"routes"] isKindOfClass:[NSDictionary class]] ? st[@"routes"] : nil;
    NSDictionary *rr = [rs[@"routes"] isKindOfClass:[NSDictionary class]] ? rs[@"routes"] : nil;
    NSDictionary *rb = [rr[@"b"] isKindOfClass:[NSDictionary class]] ? rr[@"b"] : nil;
    BOOL bReady = [rb[@"ready"] boolValue];
    NSString *bBackend = [rb[@"backend"] isKindOfClass:[NSString class]] ? rb[@"backend"] : @"";
    NSString *bTitle = @"B TheosLab（内嵌 Linux）· 缺运行时";
    if (bReady) {
        bTitle = [bBackend isEqualToString:@"theoslab"] ? @"B TheosLab（内嵌 Linux）"
                                                       : @"B Theos（原生 make package）";
    }

    NSArray *titles = @[@"A 原生（越狱工具链）", bTitle, @"自动（A 可用走 A）"];
    NSArray *vals = @[@"a", @"b", @"auto"];
    __weak typeof(self) ws = self;
    XCShowSheet(self, @"编译路线",
                @"A 原生（越狱工具链）/ B 内嵌 Linux（App 进程内 iSH，未越狱设备也能用），两条都留着，你自己挑",
                titles, nil, nil, nil, ^(NSInteger i) {
        __strong typeof(ws) s = ws;
        if (!s || i < 0 || (NSUInteger)i >= vals.count) return;
        NSString *val = vals[(NSUInteger)i];
        s.routeChoice = val;
        XCWriteText(XCRouteChoicePath(), [val stringByAppendingString:@"\n"]);
        [s refreshRouteBtn];
        if ([val isEqualToString:@"b"]) {
            [s flash:(bReady ? [NSString stringWithFormat:@"路线 B 就绪（%@）", bBackend]
                             : @"B 缺运行时，构建会自动降级到路线 A")];
        } else {
            [s flash:[NSString stringWithFormat:@"路线：%@", [s routeLabel]]];
        }
    }, nil);
}

- (void)updateCaret {
    NSUInteger sel = MIN(self.editor.selectedRange.location, self.editor.textStorage.length);
    NSInteger line = [self.gutter lineAtOffset:sel];
    if (line < 1) return;
    NSInteger col = (NSInteger)(sel - self.gutter.lineStarts[line - 1].unsignedIntegerValue) + 1;
    self.gutter.currentLine = line;
    [self.gutter setNeedsDisplay];
    if (self.building) return;
    self.status.text = [NSString stringWithFormat:@"Ln %ld, Col %ld     %@%@",
                        (long)line, (long)col, self.dirty ? @"未保存     " : @"", self.issueChip.accessibilityLabel ?: @""];
}

- (void)updateStatus {
    if (self.building) { [self updateCaret]; return; }
    NSUInteger errs = 0, warns = 0;
    for (NSDictionary *p in self.problems) {
        if ([p[@"sev"] isEqualToString:@"warning"]) warns++;
        else errs++;
    }
    NSString *issueTxt = (errs || warns)
        ? [NSString stringWithFormat:@"%lu 个错误  %lu 个警告", (unsigned long)errs, (unsigned long)warns]
        : @"✓ 无问题";
    self.issueChip.accessibilityLabel = issueTxt;
    if (errs || warns) {
        NSMutableAttributedString *counts = [[NSMutableAttributedString alloc] init];
        if (errs) [counts appendAttributedString:[[NSAttributedString alloc]
            initWithString:[NSString stringWithFormat:@"● %lu", (unsigned long)errs]
            attributes:@{NSForegroundColorAttributeName:XCErr()}]];
        if (warns) [counts appendAttributedString:[[NSAttributedString alloc]
            initWithString:[NSString stringWithFormat:@"%@▲ %lu", errs ? @"    " : @"", (unsigned long)warns]
            attributes:@{NSForegroundColorAttributeName:XCWarn()}]];
        self.issueChip.attributedText = counts;
    } else {
        self.issueChip.text = issueTxt;
        self.issueChip.textColor = XCDim();
    }
    [self updateCaret];
    self.status.textColor = [UIColor colorWithWhite:0.69 alpha:1];
    self.statusRight.text = [NSString stringWithFormat:@"%@    %@    UTF-8",
                             [self routeLabel], self.sdkLabel ?: @"SDK 自动"];

    self.emptyView.hidden = (self.openFile != nil);
    self.gutter.hidden = (self.openFile == nil);
    [self.consoleBtn setImage:XCSym(@"rectangle.bottomthird.inset.filled", 14,
                                    self.consoleVisible ? XCAccent() : XCDim())
                     forState:UIControlStateNormal];
}


- (void)flash:(NSString *)msg {
    self.status.text = msg ?: @"";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self updateStatus];
    });
}

@end

// ---------------------------------------------------------------------------
// AppDelegate
// ---------------------------------------------------------------------------
@interface XCAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) XCRootController *root;
@end

@implementation XCAppDelegate

- (BOOL)application:(UIApplication *)application
didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.backgroundColor = XCBg();
    if (@available(iOS 13.0, *)) self.window.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.root = [[XCRootController alloc] initWithNibName:nil bundle:nil];
    self.window.rootViewController = self.root;
    [self.window makeKeyAndVisible];
    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([XCAppDelegate class]));
    }
}
