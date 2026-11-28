#!/usr/bin/env sh
# XCPad 越狱编译自检 v1
# 用法：NewTerm 里整段粘贴；或传到设备后 `sh xc-smoke.sh`
# 判据：最后 FAIL=0 且 PASS>=6  →  这台机器能本地编 iOS 程序
# 只写 $HOME/xc-smoke，不碰系统文件；装 App 那步需要 root，失败会告诉你怎么手动装

JB=/var/jb; [ -d "$JB" ] || JB=
B="$JB/usr/bin"
CC="$B/clang";  [ -x "$CC" ]  || CC=clang
LDID="$B/ldid"; [ -x "$LDID" ] || LDID=ldid
WORK="$HOME/xc-smoke"; APP="$WORK/Smoke.app"
ARCH=arm64; MIN=16.0
PASS=0; FAIL=0; SKIP=0

pt(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
pf(){ printf '  [FAIL] %s\n' "$1"; FAIL=$((FAIL+1)); }
ps(){ printf '  [SKIP] %s\n' "$1"; SKIP=$((SKIP+1)); }
h1(){ printf '\n=== %s\n' "$1"; }

h1 "0 环境"
printf '  whoami=%s uid=%s uname=%s\n' "$(id -un 2>/dev/null)" "$(id -u)" "$(uname -m)"
printf '  jailbreak root: %s\n' "${JB:-<没 /var/jb，这不是 rootless 越狱机>}"
if [ -e /var/jb/basebin/jbctl ]; then printf '  越狱类型: roothide（有 jbctl）\n'; else printf '  越狱类型: rootless / 普通\n'; fi
command -v sw_vers >/dev/null 2>&1 && printf '  %s\n' "$(sw_vers | tr '\n' ' ')"

h1 "1 工具链"
for t in clang ld64 ldid make perl; do
  tp="$(command -v "$t" 2>/dev/null)"
  if [ -n "$tp" ]; then pt "$t -> $tp"; else pf "$t 找不到（apt install theos-dependencies）"; fi
done
"$CC" --version 2>/dev/null | head -1 | sed 's/^/  /'

h1 "2 SDK"
SDK=
for c in "$JB/usr/share/SDKs/iPhoneOS.sdk" /usr/share/SDKs/iPhoneOS.sdk \
         "$JB/opt/xcpad/sdks/iPhoneOS16.4.sdk" "$JB/opt/theos/sdks/iPhoneOS16.5.sdk"; do
  [ -d "$c" ] && { SDK="$c"; break; }
done
if [ -z "$SDK" ]; then
  for c in "$JB/opt/theos/sdks"/*.sdk "$JB/opt/xcpad/sdks"/*.sdk; do
    [ -d "$c" ] && { SDK="$c"; break; }
  done
fi
if [ -n "$SDK" ]; then pt "SDK = $SDK"; else pf "没有 SDK（设备自带 /usr/share/SDKs/iPhoneOS.sdk 呢？没有就跑 install/02-sdk.sh）"; fi

mkdir -p "$WORK" 2>/dev/null || { echo "建不了 $WORK"; exit 1; }
cd "$WORK" || exit 1

h1 "3 C 编译 + 直接执行（证明 exec / dyld / libSystem 都通）"
cat > hi.c <<'EOF'
#include <stdio.h>
int main(void){ printf("hello-from-ios\n"); return 0; }
EOF
if [ -n "$SDK" ]; then
  "$CC" -target $ARCH-apple-ios$MIN -isysroot "$SDK" -O2 -Wall hi.c -o hi 2>"$WORK/cc1.err"
  st=$?
  if [ $st -eq 0 ] && [ -x hi ]; then
    pt "clang 出二进制（$(wc -c <hi | tr -d ' ') 字节）"
    "$LDID" -S hi >/dev/null 2>&1 && pt "ldid 签名通过" || ps "ldid 签 hi 失败（CLI 多数情况也要签）"
    out="$(./hi 2>&1)"
    if [ "$out" = "hello-from-ios" ]; then pt "执行成功：$out"; else pf "执行失败：$out"; fi
  else
    pf "clang 编译失败：$(head -6 "$WORK/cc1.err")"
  fi
else
  ps "没 SDK，跳过"
fi

h1 "4 ObjC：编一个真 App（UIKit + ARC + ldid）"
mkdir -p "$APP"
cat > main.m <<'EOF'
#import <UIKit/UIKit.h>
#import <unistd.h>

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts {
    UIWindow *w = [[UIWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]];
    UIViewController *vc = [[UIViewController alloc] init];
    vc.view.backgroundColor = [UIColor colorWithWhite:0.10 alpha:1.0];
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectInset(vc.view.bounds, 28, 150)];
    l.numberOfLines = 0;
    l.textColor = [UIColor colorWithWhite:0.95 alpha:1.0];
    l.font = [UIFont monospacedSystemFontOfSize:15 weight:UIFontWeightRegular];
    l.text = [NSString stringWithFormat:@"编译链路 OK\nbundle: %@\niOS: %@\nuid: %d  pid: %d",
              [[NSBundle mainBundle] bundleIdentifier],
              [[UIDevice currentDevice] systemVersion],
              getuid(), getpid()];
    [vc.view addSubview:l];
    w.rootViewController = vc;
    self.window = w;
    [w makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
EOF
cat > Info.plist <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleExecutable</key><string>Smoke</string>
  <key>CFBundleIdentifier</key><string>com.fujiang.xcsmoke</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>Smoke</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>MinimumOSVersion</key><string>16.0</string>
  <key>LSRequiresIPhoneOS</key><true/>
  <key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
  <key>UILaunchScreen</key><dict/>
  <key>UIStatusBarStyle</key><string>UIStatusBarStyleLightContent</string>
</dict>
</plist>
EOF
cat > ent.plist <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>platform-application</key><true/>
  <key>get-task-allow</key><true/>
</dict>
</plist>
EOF
printf 'APPL????' > PkgInfo

if [ -n "$SDK" ]; then
  "$CC" -target $ARCH-apple-ios$MIN -isysroot "$SDK" -fobjc-arc -fblocks -O2 -Wall \
        main.m -framework UIKit -framework Foundation -o "$APP/Smoke" 2>"$WORK/cc2.err"
  st=$?
  if [ $st -eq 0 ]; then
    pt "ObjC 编译+链接通过：$(file -b "$APP/Smoke" 2>/dev/null || echo '?')"
    cp Info.plist PkgInfo "$APP/" && pt "App 包结构（Info.plist + PkgInfo）齐了"
    command -v plutil >/dev/null 2>&1 && { plutil -lint "$APP/Info.plist" >/dev/null 2>&1 && pt "Info.plist 合法"; }
  else
    pf "ObjC 编译失败：$(head -10 "$WORK/cc2.err")"
  fi
else
  ps "没 SDK，跳过"
fi

h1 "5 签名校验"
if [ -x "$APP/Smoke" ]; then
  "$LDID" -S"$WORK/ent.plist" "$APP/Smoke" 2>"$WORK/ldid.err"
  st=$?
  if [ $st -eq 0 ]; then
    pt "ldid -S 带 entitlements 签名成功"
    n="$("$LDID" -e "$APP/Smoke" 2>/dev/null | grep -c platform-application)"
    [ "$n" = "1" ] && pt "读回 entitlements 正常（platform-application=1）" || pf "读回 entitlements 异常（$n）"
  else
    pf "ldid 签名失败：$(head -4 "$WORK/ldid.err")"
  fi
else
  ps "没编出 Smoke，跳过"
fi

h1 "6 装到桌面（需要 root，装不上会给你手动命令）"
DEST="$JB/Applications"
if [ -x "$APP/Smoke" ]; then
  mkdir -p "$DEST" 2>/dev/null
  if cp -R "$APP" "$DEST/" 2>/dev/null; then
    pt "已复制到 $DEST/Smoke.app"
  elif command -v sudo >/dev/null 2>&1 && sudo -n cp -R "$APP" "$DEST/" 2>/dev/null; then
    pt "已用 sudo 复制到 $DEST/Smoke.app"
  else
    ps "没写权限，手动两行：sudo cp -R \"$APP\" \"$DEST/\" ; sudo uicache -p \"$DEST/Smoke.app\""
  fi
  if [ -d "$DEST/Smoke.app" ]; then
    if command -v uicache >/dev/null 2>&1; then
      uicache -p "$DEST/Smoke.app" >/dev/null 2>&1 || sudo -n uicache -p "$DEST/Smoke.app" >/dev/null 2>&1
      if [ $? -eq 0 ]; then pt "uicache 刷新完成 -> 回桌面找 Smoke"; else ps "uicache 没成，手动 uicache -a"; fi
    else
      ps "没 uicache（apt install uikittools）"
    fi
  fi
else
  ps "没编出 Smoke，跳过"
fi

h1 "7 顺手跑一下 xcp doctor（有装 XCPad 的话）"
if command -v xcp >/dev/null 2>&1; then
  if xcp doctor; then pt "xcp doctor 通过"; else pf "xcp doctor 报错（上面输出就是原因）"; fi
else
  ps "没装 xcp（跑 sh install.sh）"
fi

h1 "结论"
printf '  PASS=%s  FAIL=%s  SKIP=%s\n' "$PASS" "$FAIL" "$SKIP"
if [ "$FAIL" -eq 0 ] && [ "$PASS" -ge 6 ]; then
  printf '  => 这台机器能本地编 iOS 程序，可以开干了\n'
  printf '     产物都在 %s（Smoke.app 就是刚编的）\n' "$WORK"
  exit 0
else
  printf '  => 没过，把上面 [FAIL] 行贴给富江\n'
  exit 1
fi