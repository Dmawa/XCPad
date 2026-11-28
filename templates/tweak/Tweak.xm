//
//  Tweak.xm
//  __APPNAME__
//
//  Created by XCPad on __STAMP__.
//
// __APPNAME__ —— XCPad Tweak 模板（Logos 语法，由 Theos 预处理）
#import <UIKit/UIKit.h>

%hook UIViewController

- (void)viewDidLoad {
    %orig;
    NSLog(@"[__APPNAME__] viewDidLoad -> %@", NSStringFromClass([self class]));
}

%end
