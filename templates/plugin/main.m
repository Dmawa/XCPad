//
//  main.m
//  __APPNAME__
//
//  Created by XCPad on __STAMP__.
//
// 插件（dylib）：注入目标 App 后 2 秒弹窗，弹出来就说明真加载了
// 编译：sh xc_build.sh  →  build/__APPNAME__.dylib
// 注入：TrollFools 直接喂 dylib；越狱机也可以点「安装」放进注入目录
#import <UIKit/UIKit.h>

static UIWindow *XCPluginKeyWindow(void) {
    UIWindow *key = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)sc).windows) {
                if (w.isKeyWindow) { key = w; break; }
            }
            if (key) break;
        }
    }
    if (!key) key = [UIApplication sharedApplication].keyWindow;
    return key;
}

__attribute__((constructor)) static void XCPluginLoad(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIViewController *host = XCPluginKeyWindow().rootViewController;
        if (!host) return;
        NSLog(@"[__APPNAME__] 已注入");
        UIAlertController *ac =
            [UIAlertController alertControllerWithTitle:@"__APPNAME__ 插件已加载"
                                                message:@"这是内容\nby XCPad"
                                         preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"确定"
                                               style:UIAlertActionStyleCancel
                                             handler:nil]];
        [host presentViewController:ac animated:YES completion:nil];
    });
}
