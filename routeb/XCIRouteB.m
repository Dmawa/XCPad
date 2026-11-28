//
//  XCIRouteB.m
//  XCPad · 路线 B 的 ObjC 外壳。对外约定写在 XCIRouteB.h 里，这里只解释“为什么这么写”。
//

#import "XCIRouteB.h"

#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <math.h>

// 没链接内核时（例如 CI 里还没下载 xcframework）也要能编过：
// 所有接口退化成返回 XCIStatusNotSupported 的空实现，调用方不用改代码。
#if __has_include("ishembed.h")
#  define XCI_HAVE_KERNEL 1
#  import "ishembed.h"
#else
#  define XCI_HAVE_KERNEL 0
#endif

#if XCI_HAVE_KERNEL
// 头文件里的 ABI 版本是 1。库和头对不上时，宁可编译期报错，也不要运行时莫名其妙崩。
#  if ISH_EMBED_ABI_VERSION != 1
#    error "ishembed.h 的 ABI 版本不是 1，接线前先核对 upsteam 的协议变更"
#  endif

// 注意：这个变量不在 ishembed.h 里，它是 iSH 内核自己的全局符号
// （kernel/uname.c 的 do_uname 用它决定 guest 看到的 hostname）。
// tools/ishsmoke/ishsmoke.c 已实测：boot 之前不设它，guest 一跑 sh 就 SIGTRAP ——
// do_uname 会 strcpy 宿主 nodename 到 char hostname[65]，宿主名一长就溢出。
// 必须在 ish_embed_boot() 之前赋值，且字符串要活到进程结束（用字面量）。
extern const char *uname_hostname_override;
#endif

#pragma mark - 失败码定义（与 .h 一一对应）

const NSInteger XCIStatusOK              = 0;
const NSInteger XCIStatusNotSupported    = -1001;
const NSInteger XCIStatusNotBooted       = -1002;
const NSInteger XCIStatusAlreadyBooted   = -1003;
const NSInteger XCIStatusRootfsInvalid   = -1004;
const NSInteger XCIStatusInvalidArgument = -1005;
const NSInteger XCIStatusBootFailed      = -1006;
const NSInteger XCIStatusSpawnFailed     = -1007;
const NSInteger XCIStatusKernelError     = -1008;
const NSInteger XCIStatusTimeout         = -1009;
const NSInteger XCIStatusSignalKilled    = -1010;
const NSInteger XCIStatusCanceled        = -1011;
const NSInteger XCIStatusShuttingDown    = -1012;
const NSInteger XCIStatusBusy            = -1013;

// ishembed.h 只给 stream kind 写了注释（1=stdout、2=stderr、3=session_exited），没给宏。
// 只有“结束”这一种要分支，所以只给它起名；1/2 都往同一条缓冲里塞
// （spawn 时 merge_stderr_into_stdout=1，正常只会收到 1，收到 2 也照样收下不丢内容）。
static const int XCIStreamKindExited = 3;

// 单行上限：进度条、minified 日志会吐超长行，不设上限就是把整份输出攒在内存里。
static const NSUInteger XCIMaxLineBytes = 64 * 1024;
// boot 兜底超时：正常是亚秒到几秒；真卡住就别再堵着调用线程了。
static const NSTimeInterval XCIBootDeadline = 180.0;
// 空转上限：session_read 每轮 250ms，4,000,000 轮 ≈ 11 天。真到这一步说明内核没在动。
static const NSUInteger XCIIdleReadLimit = 4000000;

#pragma mark - 小工具

// NULL 结尾的 char* 数组，每条都是 strdup，必须用 XCICStringArrayFree 释放。
static char **XCICStringArrayCreate(NSArray<NSString *> *items) {
    if (items.count == 0) {
        return NULL;
    }
    char **arr = (char **)calloc(items.count + 1, sizeof(char *));
    if (!arr) {
        return NULL;
    }
    NSUInteger i = 0;
    for (id obj in items) {
        if (![obj isKindOfClass:[NSString class]]) {
            continue;
        }
        const char *utf8 = [(NSString *)obj UTF8String];
        arr[i++] = strdup(utf8 ? utf8 : "");
    }
    arr[i] = NULL;
    return arr;
}

static void XCICStringArrayFree(char **arr) {
    if (!arr) {
        return;
    }
    for (char **p = arr; *p != NULL; p++) {
        free(*p);
    }
    free(arr);
}

// guest 输出可能是任意字节（中文、二进制、半截 UTF-8）。先试 UTF-8，再退 Latin-1：
// 宁可显示乱码，也不要丢掉一行 —— 构建日志少一条比乱码更难查。
static NSString *XCIStringFromData(NSData *data) {
    if (data.length == 0) {
        return @"";
    }
    NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!s) {
        s = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    }
    return s ?: @"";
}

static NSString *XCIStringFromBytes(const uint8_t *bytes, size_t len) {
    if (!bytes || len == 0) {
        return @"";
    }
    return XCIStringFromData([NSData dataWithBytes:bytes length:len]);
}

// 从累积缓冲里切出完整的行，剩下的半行留在 acc 等下一次 read。
// 每切一行回调一次 emit（dispatch 到哪条线程由调用方决定）。
static void XCIDrainLines(NSMutableData *acc, void (^emit)(NSString *line)) {
    if (acc.length == 0) {
        return;
    }
    const uint8_t *bytes = (const uint8_t *)acc.bytes;
    NSUInteger len = acc.length;
    NSUInteger start = 0;
    for (NSUInteger i = 0; i < len; i++) {
        if (bytes[i] != '\n') {
            continue;
        }
        NSUInteger lineLen = i - start;
        if (lineLen > 0 && bytes[i - 1] == '\r') {   // \r\n 也算行尾
            lineLen -= 1;
        }
        NSData *lineData = [acc subdataWithRange:NSMakeRange(start, lineLen)];
        emit(XCIStringFromData(lineData));
        start = i + 1;
    }
    if (start > 0) {
        // 用 setData 而不是 replaceBytesInRange:withBytes:length: —— 前者各版本语义都一样，
        // 日志缓冲最大 64KB，这点拷贝不心疼。
        [acc setData:[acc subdataWithRange:NSMakeRange(start, acc.length - start)]];
    }
    if (acc.length > XCIMaxLineBytes) {   // 攒到上限还没换行：当一行吐出去
        emit(XCIStringFromData([acc copy]));
        [acc setLength:0];
    }
}

#pragma mark - 私有声明

@class XCICommandHandle;

// 句柄的内部协议：只有本文件里的 XCIRouteB 会用。
@interface XCICommandHandle (XCIPrivate)
- (BOOL)xci_isCancelRequested;
- (void)xci_markFinished;
#if XCI_HAVE_KERNEL
- (instancetype)xci_initWithSession:(ish_embed_session_t *)session
                            command:(NSString *)command
                             router:(XCIRouteB *)router;
- (ish_embed_session_t *)xci_sessionForRead;   // 只读拿指针，不清空
- (ish_embed_session_t *)xci_takeSession;      // 摘走（只成功一次），调用方负责 close
#endif
@end

@interface XCIRouteB () {
#if XCI_HAVE_KERNEL
    ish_embed_instance_t *_inst;
#endif
    int _kernelLogFD;
    BOOL _bootAttempted;      // 进程级单向门：试过一次就永不再试
    BOOL _bootPhaseFinished;  // boot 这一段（成或败）已经有结果
    BOOL _shutdownRequested;
    BOOL _shutdownFinished;
    NSUInteger _shutdownGraceMs;
    NSCondition *_cond;       // 一把锁管全部状态：状态机 / inst / 会话表 / 日志 fd
    dispatch_queue_t _cmdQueue;              // runCommand 的串行队列
    NSHashTable<XCICommandHandle *> *_liveSessions;   // 弱引用，句柄被丢就自动消失
}

@property (nonatomic, readwrite) XCIBootState bootState;
@property (nonatomic, readwrite, copy, nullable) NSString *rootfsPath;
@property (nonatomic, readwrite) NSInteger lastKernelStatus;
@property (nonatomic, readwrite, copy) NSString *lastKernelStatusText;

- (instancetype)xci_init;
- (void)xci_noteKernelStatus:(int)rc;
#if XCI_HAVE_KERNEL
- (void)xci_kernelThreadMain;
- (ish_embed_instance_t *)xci_instanceOrNull;
- (void)xci_fillSpawnOpts:(ish_embed_spawn_opts_t *)sp
                    argvC:(char **)argvC
                     envC:(char **)envC
                     cwdC:(char *)cwdC
                  timeout:(NSTimeInterval)timeout;
- (void)xci_pumpHandle:(XCICommandHandle *)handle
                onLine:(void (^)(NSString *line))onLine
            completion:(void (^)(NSInteger status, int32_t exitCode))completion;
#endif
@end

@implementation XCIRouteB

+ (instancetype)shared {
    static XCIRouteB *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [[XCIRouteB alloc] xci_init];
    });
    return s;
}

- (instancetype)xci_init {
    self = [super init];
    if (!self) {
        return nil;
    }
    _cond = [[NSCondition alloc] init];
    _cmdQueue = dispatch_queue_create("com.xcpad.routeb.cmd", DISPATCH_QUEUE_SERIAL);
    _liveSessions = [NSHashTable hashTableWithOptions:NSPointerFunctionsWeakMemory |
                                                    NSPointerFunctionsObjectPointerPersonality];
    _defaultWorkingDirectory = @"/";
    _shellPath = @"/bin/sh";
    // 不依赖 supervisor 的默认环境：PATH 覆盖 Alpine 的 sbin/bin，
    // HOME=/root（rootfs 里有），TMPDIR=/tmp，TERM=dumb 因为管道模式没有终端。
    _guestEnvironment = @[
        @"PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        @"HOME=/root",
        @"TMPDIR=/tmp",
        @"TERM=dumb",
        @"LC_ALL=C",
    ];
    _bootState = XCIBootStateIdle;
    _lastKernelStatus = 0;
#if XCI_HAVE_KERNEL
    _inst = NULL;
    _lastKernelStatusText = @"(ish_embed_status_t)0 ISH_OK";
#else
    _lastKernelStatusText = @"未链接 libIshKernel：编译时没有 ishembed.h";
#endif
    _kernelLogFD = -1;
    return self;
}

#pragma mark - 状态

- (BOOL)isBooted {
    [_cond lock];
    BOOL booted = (self.bootState == XCIBootStateBooted);
#if XCI_HAVE_KERNEL
    booted = booted && (_inst != NULL);
#endif
    [_cond unlock];
    return booted;
}

- (BOOL)canBootAgain {
    [_cond lock];
    BOOL canBoot = (!_bootAttempted && self.bootState == XCIBootStateIdle);
    [_cond unlock];
    return canBoot;
}

+ (NSString *)nameForBootState:(XCIBootState)state {
    switch (state) {
        case XCIBootStateIdle:         return @"未启动";
        case XCIBootStateBooting:      return @"启动中";
        case XCIBootStateBooted:       return @"已启动";
        case XCIBootStateShuttingDown: return @"关闭中";
        case XCIBootStateShutDown:     return @"已关闭";
        case XCIBootStateFailed:       return @"启动失败";
    }
    return @"未知";
}

// 记下 C ABI 的原始返回码。任何一条排错日志都该带上它和它的文字说明。
- (void)xci_noteKernelStatus:(int)rc {
    [_cond lock];
    self.lastKernelStatus = (NSInteger)rc;
#if XCI_HAVE_KERNEL
    const char *msg = ish_embed_strerror((int32_t)rc);
    self.lastKernelStatusText = [NSString stringWithFormat:@"(ish_embed_status_t)%d %s",
                                 rc, msg ? msg : "?"];
#else
    self.lastKernelStatusText = [NSString stringWithFormat:@"(无内核)%d", rc];
#endif
    [_cond unlock];
}

#pragma mark - rootfs 体检

+ (BOOL)validateRootfsAtPath:(NSString *)path reason:(NSString *_Nullable *_Nullable)reason {
    NSString *why = nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;

    do {
        if (path.length == 0) {
            why = @"没给 rootfs 路径";
            break;
        }
        if (![fm fileExistsAtPath:path isDirectory:&isDir] || !isDir) {
            why = [NSString stringWithFormat:@"%@ 不存在或不是目录：rootfs 还没解压", path];
            break;
        }
        NSString *data = [path stringByAppendingPathComponent:@"data"];
        if (![fm fileExistsAtPath:data isDirectory:&isDir] || !isDir) {
            why = [NSString stringWithFormat:
                   @"%@ 里没有 data/：路径要多指一层 —— fs.tar.gz 解出来是 fs/{data,meta.db}，"
                   @"这里要传那条 fs 目录", path];
            break;
        }
        NSString *meta = [path stringByAppendingPathComponent:@"meta.db"];
        if (![fm fileExistsAtPath:meta isDirectory:&isDir] || isDir) {
            why = [NSString stringWithFormat:
                   @"%@ 里没有 meta.db：fakefs 的目录树就存在这个 sqlite 里，"
                   @"meta.db / meta.db-wal / meta.db-shm 三个必须一起解开", path];
            break;
        }
    } while (0);

    if (reason) {
        *reason = why;
    }
    return (why == nil);
}

#pragma mark - boot

- (BOOL)bootWithRootfs:(NSString *)rootfsPath error:(NSString *_Nullable *_Nullable)error {
    NSString *why = nil;

#if XCI_HAVE_KERNEL
    if (![XCIRouteB validateRootfsAtPath:rootfsPath reason:&why]) {
        why = [NSString stringWithFormat:@"%ld %@", (long)XCIStatusRootfsInvalid, why ?: @"rootfs 不合格"];
        if (error) {
            *error = why;
        }
        return NO;
    }

    NSString *logPath = nil;
    [_cond lock];
    if (_bootAttempted) {
        [_cond unlock];
        why = @"本进程已经试过 boot：一进程只能 boot 一次，失败也一样；要再试只能重启 App";
        if (error) {
            *error = why;
        }
        return NO;
    }
    _bootAttempted = YES;                        // 先占位再干活，并发调用只有一个能进
    self.bootState = XCIBootStateBooting;
    self.rootfsPath = rootfsPath;
    logPath = self.kernelLogPath;                // 快照，避免 boot 期间被改
    _bootPhaseFinished = NO;
    [_cond unlock];

    // 内核 printk 的去处：能给文件就给文件。iOS 上进程 stderr 等于系统日志，
    // 平时只有挂 Console.app 才看得见，现场排查等于没有。
    int logFD = -1;
    if (logPath.length > 0) {
        logFD = open(logPath.fileSystemRepresentation, O_CREAT | O_WRONLY | O_APPEND, 0644);
        if (logFD < 0) {
            logFD = -1;                          // 打不开就退回 stderr，不因为日志影响 boot
        }
    }
    [_cond lock];
    _kernelLogFD = logFD;
    [_cond unlock];

    // 常驻线程：boot 在这条线程上跑，之后它一直闲着，到 shutdown 在它身上收尾。
    // 栈手动 8MB：iOS 主线程 1MB、普通 NSThread 512KB，boot 阶段（fakefs + sqlite）不够保险。
    NSThread *thread = [[NSThread alloc] initWithTarget:self
                                               selector:@selector(xci_kernelThreadMain)
                                                 object:nil];
    thread.name = @"XCIRouteB.kernel";
    thread.stackSize = 8 * 1024 * 1024;
    [thread start];

    // 等 boot 出结果。用带超时的等待，避免把调用线程永远堵在这里。
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:XCIBootDeadline];
    [_cond lock];
    while (!_bootPhaseFinished) {
        if (![_cond waitUntilDate:deadline]) {
            break;
        }
    }
    BOOL finished = _bootPhaseFinished;
    XCIBootState st = self.bootState;
    NSInteger krc = self.lastKernelStatus;
    NSString *kText = self.lastKernelStatusText;
    [_cond unlock];

    if (!finished) {
        why = [NSString stringWithFormat:
               @"boot 超过 %.0fs 没返回，内核线程可能卡死（last kernel status %ld %@）",
               XCIBootDeadline, (long)krc, kText];
        if (error) {
            *error = why;
        }
        return NO;
    }
    if (st != XCIBootStateBooted) {
        why = [NSString stringWithFormat:@"%ld ish_embed_boot 失败：%ld %@",
               (long)XCIStatusBootFailed, (long)krc, kText];
        if (error) {
            *error = why;
        }
        return NO;
    }
    return YES;

#else
    why = @"这一份构建没链接 libIshKernel（编译时没找到 ishembed.h），路线 B 不可用";
    if (error) {
        *error = why;
    }
    return NO;
#endif
}

- (void)bootInBackgroundWithRootfs:(NSString *)rootfsPath
                        completion:(void (^)(BOOL ok, NSString *_Nullable errorMessage))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *err = nil;
        BOOL ok = [self bootWithRootfs:rootfsPath error:&err];
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(ok, ok ? nil : (err ?: @"boot 失败"));
            });
        }
    });
}

#if XCI_HAVE_KERNEL
// 常驻内核线程，三个阶段：boot -> 等 shutdown 指令 -> shutdown。
- (void)xci_kernelThreadMain {
    @autoreleasepool {
        NSString *rootfs = nil;
        int logFD = -1;
        [_cond lock];
        rootfs = [self.rootfsPath copy];
        logFD = _kernelLogFD;
        [_cond unlock];

        char *cRootfs = strdup(rootfs.fileSystemRepresentation ?: "");
        ish_embed_boot_opts_t opts;
        memset(&opts, 0, sizeof(opts));
        opts.rootfs_path = cRootfs ? cRootfs : "";
        opts.workdir = "/";
        opts.supervisor_guest_path = NULL;   // 用内核默认 /sbin/ishsv（rootfs 里 fs/data/sbin/ishsv 确实在）
        opts.kernel_log_fd = logFD;          // -1 = 交给进程 stderr
        opts.reserved_flags = 0;

        // 必须在 boot 之前。见文件头 do_uname 溢出的说明。
        uname_hostname_override = "xcpad";

        ish_embed_instance_t *inst = NULL;
        int rc = ish_embed_boot(&opts, &inst);
        if (cRootfs) {
            // 参考实现（IshEmbed.swift）也是 boot 返回后就释放这些字符串
            free(cRootfs);
        }

        [_cond lock];
        self.lastKernelStatus = (NSInteger)rc;
        const char *msg = ish_embed_strerror((int32_t)rc);
        self.lastKernelStatusText = [NSString stringWithFormat:@"(ish_embed_status_t)%d %s",
                                     rc, msg ? msg : "?"];
        if (rc == ISH_OK && inst != NULL) {
            _inst = inst;
            self.bootState = XCIBootStateBooted;
        } else {
            _inst = NULL;
            self.bootState = XCIBootStateFailed;
        }
        _bootPhaseFinished = YES;
        [_cond broadcast];

        // 常驻等待：内核调度线程在内核里，这条线程只负责“活着”和最后收尾。
        while (!_shutdownRequested) {
            [_cond waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.0]];
        }
        NSUInteger grace = _shutdownGraceMs;
        ish_embed_instance_t *closing = _inst;
        _inst = NULL;
        self.bootState = XCIBootStateShuttingDown;
        [_cond unlock];

        int src = ISH_OK;
        if (closing != NULL) {
            src = ish_embed_shutdown(closing, (uint32_t)grace);
        }

        int fdToClose = -1;
        [_cond lock];
        self.lastKernelStatus = (NSInteger)src;
        const char *smsg = ish_embed_strerror((int32_t)src);
        self.lastKernelStatusText = [NSString stringWithFormat:@"(ish_embed_status_t)%d %s",
                                     src, smsg ? smsg : "?"];
        // 不管 shutdown 返回什么，这个进程里的内核都用不了了
        self.bootState = XCIBootStateShutDown;
        _shutdownFinished = YES;
        fdToClose = _kernelLogFD;
        _kernelLogFD = -1;
        [_cond broadcast];
        [_cond unlock];

        if (fdToClose >= 0) {
            close(fdToClose);   // 内核已经不写了，这时关日志 fd 才安全
        }
    }
}
#endif

- (NSInteger)shutdownWithGraceMilliseconds:(NSUInteger)graceMs force:(BOOL)force {
#if XCI_HAVE_KERNEL
    NSArray<XCICommandHandle *> *live = nil;

    [_cond lock];
    if (self.bootState != XCIBootStateBooted) {
        [_cond unlock];
        return XCIStatusNotBooted;
    }
    live = [_liveSessions allObjects];
    if (live.count > 0 && !force) {
        [_cond unlock];
        return XCIStatusBusy;   // 还有会话在跑：关内核等于把人脚下的地抽走
    }
    [_cond unlock];

    if (live.count > 0) {
        // force：先掐掉所有会话，给它们 2s 把自己的 session_close 走完，再关内核。
        for (XCICommandHandle *h in live) {
            [h cancel];
        }
        NSDate *waitUntil = [NSDate dateWithTimeIntervalSinceNow:2.0];
        while ([[NSDate date] compare:waitUntil] == NSOrderedAscending) {
            [_cond lock];
            NSUInteger left = _liveSessions.allObjects.count;
            [_cond unlock];
            if (left == 0) {
                break;
            }
            [NSThread sleepForTimeInterval:0.05];
        }
    }

    [_cond lock];
    _shutdownRequested = YES;
    _shutdownGraceMs = graceMs;
    _shutdownFinished = NO;
    self.bootState = XCIBootStateShuttingDown;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:(NSTimeInterval)graceMs / 1000.0 + 8.0];
    while (!_shutdownFinished) {
        if (![_cond waitUntilDate:deadline]) {
            break;
        }
    }
    BOOL done = _shutdownFinished;
    NSInteger krc = self.lastKernelStatus;
    [_cond unlock];

    if (!done) {
        return XCIStatusKernelError;      // 内核线程没在预期时间内收尾
    }
    return (krc == ISH_OK) ? XCIStatusOK : XCIStatusKernelError;
#else
    return XCIStatusNotSupported;
#endif
}

#pragma mark - 同步命令

- (NSInteger)runCommand:(NSString *)command
                timeout:(NSTimeInterval)timeout
               exitCode:(int32_t *)exitCode
                 output:(NSString *_Nullable *_Nullable)output {
    if (command.length == 0) {
        return XCIStatusInvalidArgument;
    }
#if XCI_HAVE_KERNEL
    __block NSInteger status = XCIStatusKernelError;
    __block int32_t code = -1;
    __block NSString *text = @"";

    // 串行执行：一条跑完再跑下一条（命令本身可能是 make，没必要并发）。
    // dispatch_sync 是刻意的：本方法要求“跑完再返回”。
    dispatch_sync(_cmdQueue, ^{
        ish_embed_instance_t *inst = [self xci_instanceOrNull];
        if (inst == NULL) {
            status = (self.bootState == XCIBootStateShuttingDown) ? XCIStatusShuttingDown : XCIStatusNotBooted;
            return;
        }

        NSString *shell = (self.shellPath.length > 0) ? self.shellPath : @"/bin/sh";
        char **argvC = XCICStringArrayCreate(@[shell, @"-c", command]);
        char **envC = (self.guestEnvironment.count > 0) ? XCICStringArrayCreate(self.guestEnvironment) : NULL;
        NSString *cwd = (self.defaultWorkingDirectory.length > 0) ? self.defaultWorkingDirectory : @"/";
        char *cwdC = strdup(cwd.UTF8String ?: "/");

        ish_embed_spawn_opts_t sp;
        [self xci_fillSpawnOpts:&sp argvC:argvC envC:envC cwdC:cwdC timeout:timeout];

        ish_embed_oneshot_result_t res;
        memset(&res, 0, sizeof(res));
        int rc = ish_embed_run_oneshot(inst, &sp, &res);
        [self xci_noteKernelStatus:rc];

        XCICStringArrayFree(argvC);
        XCICStringArrayFree(envC);
        if (cwdC) {
            free(cwdC);
        }

        if (rc != ISH_OK) {
            // 失败时缓冲也可能已经分配，按 ABI 一律用 ish_embed_free 释放
            if (res.stdout_buf) {
                ish_embed_free(res.stdout_buf);
            }
            if (res.stderr_buf) {
                ish_embed_free(res.stderr_buf);
            }
            status = XCIStatusKernelError;
            return;
        }

        text = XCIStringFromBytes(res.stdout_buf, res.stdout_len);
        if (res.stderr_buf) {
            // merge_stderr_into_stdout=1 时这里本该是 NULL/0；真出现了就接到后面，别丢
            if (res.stderr_len > 0) {
                text = [text stringByAppendingString:XCIStringFromBytes(res.stderr_buf, res.stderr_len)];
            }
            ish_embed_free(res.stderr_buf);
        }
        if (res.stdout_buf) {
            ish_embed_free(res.stdout_buf);
        }

        if (res.timed_out != 0) {
            status = XCIStatusTimeout;
            code = -1;
            return;
        }
        if (res.signal != 0) {
            status = XCIStatusSignalKilled;
            code = -1;
            return;
        }
        code = res.exit_code;    // guest 进程退出码；非 0 是“命令失败”，不是本类失败
        status = XCIStatusOK;
    });

    if (exitCode) {
        *exitCode = code;
    }
    if (output) {
        *output = text;
    }
    return status;
#else
    return XCIStatusNotSupported;
#endif
}

#pragma mark - 流式命令

- (XCICommandHandle *)streamCommand:(NSString *)command
                             onLine:(void (^)(NSString *))onLine
                         completion:(void (^)(NSInteger, int32_t))completion {
    if (command.length == 0) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(XCIStatusInvalidArgument, -1); });
        }
        return nil;
    }
#if XCI_HAVE_KERNEL
    ish_embed_instance_t *inst = [self xci_instanceOrNull];
    if (inst == NULL) {
        NSInteger st = (self.bootState == XCIBootStateShuttingDown) ? XCIStatusShuttingDown : XCIStatusNotBooted;
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(st, -1); });
        }
        return nil;
    }

    NSString *shell = (self.shellPath.length > 0) ? self.shellPath : @"/bin/sh";
    char **argvC = XCICStringArrayCreate(@[shell, @"-c", command]);
    char **envC = (self.guestEnvironment.count > 0) ? XCICStringArrayCreate(self.guestEnvironment) : NULL;
    NSString *cwd = (self.defaultWorkingDirectory.length > 0) ? self.defaultWorkingDirectory : @"/";
    char *cwdC = strdup(cwd.UTF8String ?: "/");

    ish_embed_spawn_opts_t sp;
    [self xci_fillSpawnOpts:&sp argvC:argvC envC:envC cwdC:cwdC timeout:0];   // 流式不设内核超时

    ish_embed_session_t *sess = NULL;
    int rc = ish_embed_spawn(inst, &sp, &sess);
    [self xci_noteKernelStatus:rc];

    XCICStringArrayFree(argvC);
    XCICStringArrayFree(envC);
    if (cwdC) {
        free(cwdC);
    }

    if (rc != ISH_OK || sess == NULL) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(XCIStatusSpawnFailed, -1); });
        }
        return nil;
    }

    XCICommandHandle *handle = [[XCICommandHandle alloc] xci_initWithSession:sess
                                                                   command:command
                                                                    router:self];
    [_cond lock];
    [_liveSessions addObject:handle];
    [_cond unlock];

    // 每条会话一个工作线程：session_read 会阻塞到有数据或退出，不能占主线程。
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self xci_pumpHandle:handle onLine:onLine completion:completion];
    });
    return handle;
#else
    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(XCIStatusNotSupported, -1); });
    }
    return nil;
#endif
}

#if XCI_HAVE_KERNEL
// 取当前可用实例；拿不到返回 NULL（调用方据此回 XCIStatusNotBooted）。
- (ish_embed_instance_t *)xci_instanceOrNull {
    ish_embed_instance_t *inst = NULL;
    [_cond lock];
    if (self.bootState == XCIBootStateBooted) {
        inst = _inst;
    }
    [_cond unlock];
    return inst;
}

// 组装 spawn 选项。两个固定值是有意写死的：
//   allocate_tty = 0              : allocate_tty=1 会让 run_oneshot 挂死在 pty 上（已实测）
//   merge_stderr_into_stdout = 1  : 只要一条管道，stdout/stderr 的相对顺序才不会乱
- (void)xci_fillSpawnOpts:(ish_embed_spawn_opts_t *)sp
                    argvC:(char **)argvC
                     envC:(char **)envC
                     cwdC:(char *)cwdC
                  timeout:(NSTimeInterval)timeout {
    memset(sp, 0, sizeof(*sp));
    sp->argv = (const char *const *)argvC;
    sp->cwd = cwdC;
    sp->envp = (const char *const *)envC;    // NULL = 让 supervisor 用它自己的最小默认环境
    sp->allocate_tty = 0;
    sp->merge_stderr_into_stdout = 1;
    if (timeout > 0.0) {
        double ms = timeout * 1000.0;
        if (ms > 2147483000.0) {
            ms = 2147483000.0;               // 别让 double 溢出到 uint32
        }
        sp->timeout_ms = (uint32_t)llround(ms);
    } else {
        sp->timeout_ms = 0;                  // 0 = 不超时（只有 run_oneshot 认这个字段）
    }
    sp->chroot_path = NULL;
    sp->reserved_flags = 0;
    sp->init_rows = 0;
    sp->init_cols = 0;
    sp->init_xpixel = 0;
    sp->init_ypixel = 0;
}

// 读取循环：一直读到 session_exited，期间把字节切成行丢给主线程。
- (void)xci_pumpHandle:(XCICommandHandle *)handle
                onLine:(void (^)(NSString *))onLine
            completion:(void (^)(NSInteger, int32_t))completion {
    ish_embed_session_t *session = [handle xci_sessionForRead];
    if (session == NULL) {
        return;   // 句柄已经被关掉了
    }

    NSMutableData *acc = [NSMutableData data];
    NSInteger status = XCIStatusOK;
    BOOL exited = NO;
    int32_t exitCode = -1;
    int32_t signalNo = 0;
    NSUInteger idleReads = 0;

    while (!exited) {
        uint8_t *buf = NULL;
        size_t len = 0;
        int kind = 0;
        uint64_t seq = 0;
        int32_t ec = 0;
        int32_t sg = 0;
        // 250ms 一轮：既能及时响应取消，也不空转烧 CPU
        int rc = ish_embed_session_read(session, 250, &buf, &len, &kind, &seq, &ec, &sg);

        if (rc == ISH_ERR_TIMEOUT) {
            // 实现里可能是“超时返回错误”，也可能是“返回空数据”。两种都当没数据继续等。
            if (buf) {
                ish_embed_free(buf);
            }
            if (++idleReads > XCIIdleReadLimit) {
                status = XCIStatusKernelError;
                break;
            }
            continue;
        }
        if (rc != ISH_OK) {
            [self xci_noteKernelStatus:rc];
            status = XCIStatusKernelError;
            if (buf) {
                ish_embed_free(buf);
            }
            break;
        }

        if (kind == XCIStreamKindExited) {   // session_exited：句柄已排空，之后只能 close
            exited = YES;
            exitCode = ec;
            signalNo = sg;
            if (buf) {
                ish_embed_free(buf);
            }
            break;
        }

        if (buf && len > 0) {
            idleReads = 0;
            [acc appendBytes:buf length:len];
            XCIDrainLines(acc, ^(NSString *line) {       // 剩下的半行留在 acc 里
                if (!onLine) {
                    return;
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    onLine(line);
                });
            });
        } else if (++idleReads > XCIIdleReadLimit) {
            status = XCIStatusKernelError;
            break;
        }
        if (buf) {
            ish_embed_free(buf);
        }
    }

    // 退出时缓冲里可能还剩最后一行（没有结尾换行）——必须吐出去，否则日志少最后一行
    if (acc.length > 0) {
        NSString *tail = XCIStringFromData([acc copy]);
        [acc setLength:0];
        if (tail.length > 0 && onLine) {
            dispatch_async(dispatch_get_main_queue(), ^{
                onLine(tail);
            });
        }
    }

    // 取消优先判定：terminate 之后 session_read 可能先报错再报 exited，
    // 不先看取消标志就会把“宿主主动掐掉”误报成内核错误。
    if ([handle xci_isCancelRequested]) {
        status = XCIStatusCanceled;            // 取消也是“有结果的结束”，不当错误
    } else if (status == XCIStatusOK) {
        if (!exited) {
            status = XCIStatusKernelError;
        } else if (signalNo != 0) {
            status = XCIStatusSignalKilled;
            exitCode = -1;
        }
    }

    [handle xci_markFinished];
    ish_embed_session_t *toClose = [handle xci_takeSession];
    if (toClose) {
        ish_embed_session_close(toClose);      // 只在读到 exited（或读出错）之后关一次
    }

    [_cond lock];
    [_liveSessions removeObject:handle];
    [_cond unlock];

    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(status, exitCode);      // 先标记 finished 再回调，宿主查状态才是对的
        });
    }
}
#endif

@end

#pragma mark - 会话句柄

@interface XCICommandHandle () {
    NSLock *_hlock;
    BOOL _cancelRequested;
#if XCI_HAVE_KERNEL
    ish_embed_session_t *_session;
#endif
}
@property (nonatomic, readwrite) BOOL finished;
@property (nonatomic, readwrite, copy) NSString *command;
@property (nonatomic, weak) XCIRouteB *router;
@end

@implementation XCICommandHandle

#if XCI_HAVE_KERNEL
- (instancetype)xci_initWithSession:(ish_embed_session_t *)session
                            command:(NSString *)command
                             router:(XCIRouteB *)router {
    self = [super init];
    if (!self) {
        return nil;
    }
    _hlock = [[NSLock alloc] init];
    _session = session;
    _cancelRequested = NO;
    self.finished = NO;
    self.command = command;
    self.router = router;
    return self;
}

- (ish_embed_session_t *)xci_sessionForRead {
    [_hlock lock];
    ish_embed_session_t *s = _session;
    [_hlock unlock];
    return s;
}

// 把 session 摘出来（只会成功一次），返回后调用方负责 ish_embed_session_close。
// 这样 sendInput/cancel 之后拿到的一定是 NULL，不会往已释放的句柄上写。
- (ish_embed_session_t *)xci_takeSession {
    [_hlock lock];
    ish_embed_session_t *s = _session;
    _session = NULL;
    [_hlock unlock];
    return s;
}
#endif

- (void)cancel {
    BOOL first = NO;
    [_hlock lock];
    if (!_cancelRequested) {
        _cancelRequested = YES;
        first = YES;
    }
    [_hlock unlock];
    if (!first) {
        return;   // 幂等
    }
#if XCI_HAVE_KERNEL
    [_hlock lock];
    ish_embed_session_t *s = _session;
    if (s) {
        // SIGTERM，1 秒后补 SIGKILL。这是 C ABI 里唯一“真能杀掉”的入口，
        // 也正是 runCommand 超时那条路做不到的事（那边句柄在内核手里）。
        ish_embed_session_terminate(s, 1000);
    }
    [_hlock unlock];
#endif
}

- (NSInteger)sendInput:(NSData *)data {
    if (data.length == 0) {
        return XCIStatusInvalidArgument;
    }
#if XCI_HAVE_KERNEL
    [_hlock lock];      // 和 cancel / close 互斥：写的时候不能让句柄在下面被释放
    ish_embed_session_t *s = _session;
    NSInteger st = XCIStatusNotBooted;
    if (s) {
        int rc = ish_embed_session_write(s, (const uint8_t *)data.bytes, data.length);
        st = (rc == ISH_OK) ? XCIStatusOK : XCIStatusKernelError;
    }
    [_hlock unlock];
    return st;
#else
    return XCIStatusNotSupported;
#endif
}

- (NSInteger)closeInput {
#if XCI_HAVE_KERNEL
    [_hlock lock];
    ish_embed_session_t *s = _session;
    NSInteger st = XCIStatusNotBooted;
    if (s) {
        int rc = ish_embed_session_close_stdin(s);
        st = (rc == ISH_OK) ? XCIStatusOK : XCIStatusKernelError;
    }
    [_hlock unlock];
    return st;
#else
    return XCIStatusNotSupported;
#endif
}

- (BOOL)xci_isCancelRequested {
    [_hlock lock];
    BOOL v = _cancelRequested;
    [_hlock unlock];
    return v;
}

- (void)xci_markFinished {
    self.finished = YES;
}

- (void)dealloc {
#if XCI_HAVE_KERNEL
    // 宿主提前把句柄丢了：session 仍然要释放，不能让内核那头泄漏。
    ish_embed_session_t *s = [self xci_takeSession];
    if (s) {
        ish_embed_session_close(s);
    }
#endif
}

@end
