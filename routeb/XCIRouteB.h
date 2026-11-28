//
//  XCIRouteB.h
//  XCPad · 路线 B：在未越狱设备的 App 沙盒进程里内嵌 iSH 内核，跑 Alpine 编译。
//
//  结论先说：
//    1. 这一层只做一件事——把 ishembed.h 的 C ABI 包成 ObjC，线程和生命周期收在一处。
//       它不认识 XCPad 的 project / 构建脚本 / 沙盒路径，也不碰守护进程（路线 B 里没有 root）。
//    2. 一个进程只能 boot 一次，且 shutdown 之后也不能再 boot（内核用进程全局状态）。
//       所以本单例的 boot 是单向门：失败一次就锁死，唯一的补救是重启 App。
//    3. 只用管道模式（allocate_tty=0、merge_stderr_into_stdout=1）。
//       allocate_tty=1 会让 run_oneshot 挂死，这是实测过的坑，不开放给调用方。
//
//  依赖：ishembed.h（vendored 在 tools/ishsmoke/ishembed.h，xcframework 里也带一份）
//        + libIshKernel.a 的 ios-arm64 切片。
//        编译时找不到 ishembed.h 会自动降级成“空实现”，所有接口返回 XCIStatusNotSupported，
//        所以没接内核时把这个目录加进构建也不会炸。
//
//  线程模型（调用方必须知道的全部）：
//    - boot：内部起一条常驻 NSThread（底层就是 pthread）去调 ish_embed_boot()。它在 boot 之后不退出，
//      一直挂在条件变量上等到 shutdown，然后在同一条线程上调 ish_embed_shutdown()。
//      这么做是因为 C ABI 明说 boot 是“在调用线程上同步执行”，而内核里还有 TLS 状态，
//      把调用线程换掉属于未验证区（ishsmoke 里是 main 线程 boot、main 线程 shutdown）。
//      该线程栈手动调到 8MB：iOS 主线程只有 1MB，boot 阶段（fakefs 挂载 + sqlite 打开）不够用。
//    - boot 之后，C ABI 里所有函数都允许从任意宿主线程调用。
//      本封装仍然把 runCommand 串到一条私有串行队列上（简单、可预测，不让两条命令同时改写 guest 里同一个目录）。
//    - streamCommand 每条命令独立一条工作线程 + 独立 session 句柄，可以并发。
//    - 所有 block 回调（onLine / completion）都 dispatch 到主队列；
//      宿主后台时主队列不跑，回调会推迟到回到前台，输出不会丢（数据在 session 里）。
//    - shutdown 必须等所有会话关掉。还有活跃会话时会返回 XCIStatusBusy，
//      传 force:YES 才由本类替你 cancel 全部会话再关内核。
//
//  失败码约定：返回值 0 = 调用本身成功。命令自己的非 0 退出码走 exitCode，不算失败。
//  负数 = 本类的失败码（见下面常量）；更底下的 C ABI 原码放在 lastKernelStatus。
//

#import <Foundation/Foundation.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

#pragma mark - 失败码

// 全部是 NSInteger 常量。除 XCIStatusOK 外都是负数，宿主可以统一用 < 0 判断失败。
extern const NSInteger XCIStatusOK;             //    0  成功（命令退出码另看 exitCode）
extern const NSInteger XCIStatusNotSupported;   // -1001 编译期没找到 ishembed.h：本包没链内核，路线 B 不可用
extern const NSInteger XCIStatusNotBooted;      // -1002 还没 boot（或 boot 正在进行中、已 shutdown）
extern const NSInteger XCIStatusAlreadyBooted;  // -1003 本进程已经 boot 过（含失败过的尝试），不能再 boot
extern const NSInteger XCIStatusRootfsInvalid;  // -1004 rootfs 目录不合格：缺 data/ 或 meta.db
extern const NSInteger XCIStatusInvalidArgument;// -1005 命令是空串 / 参数非法
extern const NSInteger XCIStatusBootFailed;     // -1006 ish_embed_boot 返回非 0，原码在 lastKernelStatus
extern const NSInteger XCIStatusSpawnFailed;    // -1007 ish_embed_spawn 返回非 0
extern const NSInteger XCIStatusKernelError;    // -1008 其他 C ABI 调用返回非 0
extern const NSInteger XCIStatusTimeout;        // -1009 run_oneshot 自己判的超时（res.timed_out != 0）
extern const NSInteger XCIStatusSignalKilled;   // -1010 guest 子进程被信号杀死，exitCode 无意义
extern const NSInteger XCIStatusCanceled;       // -1011 调用方 -cancel 主动取消
extern const NSInteger XCIStatusShuttingDown;   // -1012 正在 shutdown，拒绝新命令
extern const NSInteger XCIStatusBusy;           // -1013 还有活跃会话，shutdown 被拒（force:YES 可强关）

#pragma mark - boot 状态

typedef NS_ENUM(NSInteger, XCIBootState) {
    XCIBootStateIdle = 0,     // 还没开始（首次也可以 boot）
    XCIBootStateBooting,      // 正在 boot，接口一律返回 XCIStatusNotBooted
    XCIBootStateBooted,       // 可以跑命令
    XCIBootStateShuttingDown, // 正在关内核
    XCIBootStateShutDown,     // 已关；本进程不能再 boot
    XCIBootStateFailed,       // boot 失败；本进程不能再 boot
};

@class XCICommandHandle;

#pragma mark - 路线 B 单例

@interface XCIRouteB : NSObject

+ (instancetype)shared;

// ---- 状态 ----
@property (nonatomic, readonly) XCIBootState bootState;
@property (nonatomic, readonly) BOOL isBooted;
// 本进程是否还允许发起 boot。一旦跑过一次 boot（不管成没成）就永久变 NO。
@property (nonatomic, readonly) BOOL canBootAgain;
// boot 成功后是传进来的 rootfs 根（里面应当是 data/ + meta.db）。
@property (nonatomic, readonly, copy, nullable) NSString *rootfsPath;
// 最近一次 C ABI 调用返回的原始码（等同于 ish_embed_status_t），配合 lastKernelStatusText 打日志。
@property (nonatomic, readonly) NSInteger lastKernelStatus;
@property (nonatomic, readonly, copy) NSString *lastKernelStatusText;

+ (NSString *)nameForBootState:(XCIBootState)state;   // 打日志用的中文名

// ---- 可调参数：必须在 boot 之前设好 ----
// 命令的 guest 工作目录，默认 "/"。runCommand / streamCommand 都用它。
@property (nonatomic, copy) NSString *defaultWorkingDirectory;
// 起的 shell，默认 "/bin/sh"。command 会以 [shell, "-c", command] 的形式执行。
@property (nonatomic, copy) NSString *shellPath;
// 传给 guest 的环境变量（"K=V" 数组）。默认给 PATH/HOME/TMPDIR/TERM/LC_ALL。
// 传空数组 = 让 supervisor 用它自己的最小默认值（ishembed.h：envp 为 NULL 时如此）。
@property (nonatomic, copy) NSArray<NSString *> *guestEnvironment;
// 内核 printk 落盘路径（相对/绝对都行，目录得自己先建好）。默认 nil = 直接丢给进程 stderr
// （iOS 上就是系统日志，只有接 Console.app 才看得到；上机调试建议设成本地文件）。
@property (nonatomic, copy, nullable) NSString *kernelLogPath;

// ---- rootfs 体检：不 boot，纯查目录 ----
// 合格条件：path 是目录、path/data 是目录、path/meta.db 是文件。
// 不合格时 reason 会说明到底缺什么（中文，可直接丢进日志）。
+ (BOOL)validateRootfsAtPath:(NSString *)path reason:(NSString *_Nullable *_Nullable)reason;

// ---- boot / shutdown ----
// 同步 boot：会阻塞调用线程（boot 期间在做 fakefs 挂载 + sqlite 打开）。
// 不要在 main 线程直接调；UI 里请用下面的 bootInBackground。
- (BOOL)bootWithRootfs:(NSString *)rootfsPath error:(NSString *_Nullable *_Nullable)error;

// 后台 boot，completion 在主队列回调（ok=YES 时 errorMessage 为 nil）。
- (void)bootInBackgroundWithRootfs:(NSString *)rootfsPath
                        completion:(nullable void (^)(BOOL ok, NSString *_Nullable errorMessage))completion;

// 同步 shutdown。活跃会话未清空时返回 XCIStatusBusy（不关内核）；
// force:YES 会先对每个活跃会话发 SIGTERM（1s 后 SIGKILL），再关内核。
// 返回 XCIStatusOK / XCIStatusNotBooted / XCIStatusBusy / XCIStatusKernelError。
- (NSInteger)shutdownWithGraceMilliseconds:(NSUInteger)graceMs force:(BOOL)force;

// ---- 同步跑一条命令 ----
// 内部走 ish_embed_run_oneshot，管道模式，stderr 并进 stdout，跑完就返回。
//   command   ：shell 命令行，例如 [cd /root/p && make]
//   timeout   ：秒；<=0 表示不设超时（不推荐，卡死就是永久卡死）
//   exitCode  ：可为 NULL，输出 guest 进程退出码（0-255）
//   output    ：可为 NULL，输出合并后的 stdout（UTF-8，非法字节按 Latin-1 兜底）
// 返回 XCIStatusOK / XCIStatusTimeout / XCIStatusSignalKilled / 其他失败码。
// 警告：超时后 C ABI 只回报 timed_out，句柄在内核手里，本类拿不到它去做 SIGKILL，
//       guest 里的进程可能还赖着。要能真的杀掉，请用 streamCommand + cancel。
- (NSInteger)runCommand:(NSString *)command
                timeout:(NSTimeInterval)timeout
               exitCode:(nullable int32_t *)exitCode
                 output:(NSString *_Nullable *_Nullable)output;

// ---- 流式跑（构建日志用这个）----
// 走 ish_embed_spawn + ish_embed_session_read，边跑边吐行。
//   onLine      ：每行一次，主队列回调；行尾 \n 已剥掉，\r\n 也处理了；空行照样回调。
//   completion  ：结束时一次，主队列回调。status 为 XCIStatusOK 表示正常退出（退出码看 exitCode），
//                 XCIStatusCanceled 表示被 -cancel 干掉。
// 返回句柄用于取消；spawn 就失败时返回 nil（completion 仍会以失败码回调一次，便于统一处理）。
// 没有内建超时：要防构建卡死，宿主自己起定时器调 -cancel（见 INTEGRATION.md）。
- (nullable XCICommandHandle *)streamCommand:(NSString *)command
                                      onLine:(nullable void (^)(NSString *line))onLine
                                  completion:(nullable void (^)(NSInteger status, int32_t exitCode))completion;

@end

#pragma mark - 会话句柄

// 一条流式命令的句柄。线程安全：任何线程都能 cancel / sendInput。
@interface XCICommandHandle : NSObject

@property (nonatomic, readonly) BOOL finished;        // completion 已经（或即将）回调
@property (nonatomic, readonly, copy) NSString *command;

// 取消：对 guest 进程组发 SIGTERM，1 秒后 SIGKILL（ish_embed_session_terminate）。
// 幂等，重复调用无副作用。completion 会以 XCIStatusCanceled 回调。
- (void)cancel;

// 往 guest stdin 写数据（例如 apk 的交互输入）。会话没跑起来时返回 XCIStatusNotBooted。
- (NSInteger)sendInput:(NSData *)data;
// 关掉 guest stdin（EOF）。
- (NSInteger)closeInput;

@end

NS_ASSUME_NONNULL_END
