# -*- coding: utf-8 -*-
"""一次性补丁：v0.6 —— 内置模板兜底 + 创建失败弹框 + 版本号"""
import io, sys, os

P = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ide", "main.m")
src = io.open(P, encoding="utf-8").read()

BUILTIN = r'''
// ---- 内置模板：模板目录没了也能建项目（只装 IPA 时的兜底）------------------
static NSString *XCBuiltinAppMain(void) {
    return @"#import <UIKit/UIKit.h>\n"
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
           "CLANG=${CLANG:-/var/jb/usr/bin/clang}\nLDID=${LDID:-/var/jb/usr/bin/ldid}\n"
           "[ -x \"$CLANG\" ] || CLANG=clang\n[ -x \"$LDID\" ] || LDID=ldid\n"
           "echo \"== SDK  : $SDK\"\n"
           "echo \"== 编译 $NAME ($ARCH / iOS $MIN)\"\n"
           "rm -rf build\nmkdir -p build/Payload/$NAME.app\n"
           "\"$CLANG\" -target \"$ARCH-apple-ios$MIN\" -isysroot \"$SDK\" -fobjc-arc -fblocks -O2 -I. \\\n"
           "  $(ls *.m 2>/dev/null) -framework Foundation -framework UIKit \\\n"
           "  -o build/Payload/$NAME.app/$NAME\n"
           "cp Info.plist build/Payload/$NAME.app/Info.plist\n"
           "printf 'APPL????' > build/Payload/$NAME.app/PkgInfo\n"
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
    return @"%hook SpringBoard\n"
           "- (void)applicationDidFinishLaunching:(id)app {\n"
           "    %orig;\n"
           "    NSLog(@\"[__APPNAME__] loaded\");\n"
           "}\n"
           "%end\n";
}

static void XCInitRoots(void) {
'''

OLD_CREATE_HEAD = r'''- (BOOL)createProject:(NSString *)name kind:(NSString *)kind error:(NSError **)error {
    NSString *tplRoot = XCResolvedTplDir();
    NSString *tpl = tplRoot ? [tplRoot stringByAppendingPathComponent:kind] : nil;
    if (!XCIsDir(tpl)) {
        if (error) *error = [NSError errorWithDomain:@"xcpad"
                                                code:1
                                            userInfo:@{NSLocalizedDescriptionKey :
                                                           @"模板缺失：App 包里没有 templates/，/var/jb/opt/xcpad/templates 也没有"}];
        return NO;
    }
    NSString *dst = [XCRootDir stringByAppendingPathComponent:name];
    if (XCExists(dst)) {
        if (error) *error = [NSError errorWithDomain:@"xcpad"
                                                code:2
                                            userInfo:@{NSLocalizedDescriptionKey : @"项目已存在"}];
        return NO;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm copyItemAtPath:tpl toPath:dst error:error]) return NO;
'''

NEW_CREATE_HEAD = r'''- (BOOL)createProject:(NSString *)name kind:(NSString *)kind error:(NSError **)error {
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
'''

OLD_CHMOD = r'''    NSString *bs = [dst stringByAppendingPathComponent:@"xc_build.sh"];
    if (XCExists(bs)) XCChmodX(bs);
'''

NEW_CHMOD = r'''    NSString *bs = [dst stringByAppendingPathComponent:@"xc_build.sh"];
    if (XCExists(bs)) XCChmodX(bs);
    if (usedBuiltin) {
        [self logLine:@"（没有模板目录，已用 App 内置模板生成）" color:XCDim()];
    }
'''

OLD_TAIL = r'''    if (XCExists(entry)) [self openFile:entry];
    return YES;
}
'''

NEW_TAIL = r'''    if (XCExists(entry)) [self openFile:entry];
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

- (void)alertTitle:(NSString *)t message:(NSString *)m {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:t
                                                                 message:m
                                                          preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"知道了"
                                           style:UIAlertActionStyleDefault
                                         handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}
'''

OLD_PROMPT = r'''        if (![weakSelf validName:name]) {
            [weakSelf flash:@"名字不合规"];
            return;
        }
        NSError *err = nil;
        if ([weakSelf createProject:name kind:kind error:&err]) {
            [weakSelf flash:[NSString stringWithFormat:@"已创建 %@", name]];
        } else {
            [weakSelf flash:err.localizedDescription ?: @"创建失败"];
        }
'''

NEW_PROMPT = r'''        if (![weakSelf validName:name]) {
            [weakSelf alertTitle:@"项目名不合规"
                         message:@"只允许字母、数字、下划线，字母开头，1-32 位"];
            return;
        }
        NSError *err = nil;
        if ([weakSelf createProject:name kind:kind error:&err]) {
            [weakSelf flash:[NSString stringWithFormat:@"已创建 %@", name]];
        } else {
            [weakSelf alertTitle:@"创建失败" message:err.localizedDescription ?: @"未知原因"];
        }
'''

IFACE_OLD = '- (BOOL)createProject:(NSString *)name kind:(NSString *)kind error:(NSError **)error;\n'
IFACE_NEW = ('- (BOOL)createProject:(NSString *)name kind:(NSString *)kind error:(NSError **)error;\n'
             '- (BOOL)writeBuiltinProject:(NSString *)name kind:(NSString *)kind at:(NSString *)dst error:(NSError **)error;\n'
             '- (void)alertTitle:(NSString *)t message:(NSString *)m;\n')

reps = [
    ('static NSString *const XCVer      = @"v0.5-ui3";                 // 认包用，别删',
     'static NSString *const XCVer      = @"v0.6-ui4";                 // 认包用，别删'),
    ('static void XCInitRoots(void) {', BUILTIN.lstrip('\n')),
    (OLD_CREATE_HEAD, NEW_CREATE_HEAD),
    (OLD_CHMOD, NEW_CHMOD),
    (OLD_TAIL, NEW_TAIL),
    (OLD_PROMPT, NEW_PROMPT),
    (IFACE_OLD, IFACE_NEW),
]

fail = 0
for old, new in reps:
    if old not in src:
        print("MISS:", old.splitlines()[0][:70])
        fail += 1
        continue
    # IFACE 要替换两处？declaration 只应出现一次
    src = src.replace(old, new, 1)
    print("ok  :", old.splitlines()[0][:70])

io.open(P, "w", encoding="utf-8", newline="\n").write(src)
print("fail =", fail)
