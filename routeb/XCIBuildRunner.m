#import "XCIBuildRunner.h"
#import "XCIRouteB.h"
#import <sys/stat.h>
#include <unistd.h>

static const unsigned long long kMaxFileBytes = 4ull * 1024 * 1024;    // 单文件上限
static const unsigned long long kMaxTotalBytes = 24ull * 1024 * 1024;  // 一次推送总量上限

@implementation XCIBuildRunner

+ (instancetype)shared {
    static XCIBuildRunner *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [[XCIBuildRunner alloc] init];
    });
    return s;
}

#pragma mark - rootfs

- (nullable NSString *)prepareRootfsWithBundleRoot:(NSString *)bundleRoot
                                     containerRoot:(NSString *)containerRoot
                                            reason:(NSString *_Nullable *_Nullable)reason {
    if (containerRoot.length == 0) {
        if (reason) *reason = @"容器根目录是空的";
        return nil;
    }
    NSString *dst = [containerRoot stringByAppendingPathComponent:@"routeb/fs"];
    NSString *meta = [dst stringByAppendingPathComponent:@"meta.db"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:meta]) {
        return dst;
    }
    NSString *src = [bundleRoot stringByAppendingPathComponent:@"routeb/fs"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:src]) {
        if (reason) *reason = @"安装包里没有 routeb/fs（构建时没把 rootfs 塞进包）";
        return nil;
    }
    NSError *err = nil;
    [[NSFileManager defaultManager] createDirectoryAtPath:[containerRoot stringByAppendingPathComponent:@"routeb"]
                             withIntermediateDirectories:YES attributes:nil error:&err];
    if (err) {
        if (reason) *reason = [NSString stringWithFormat:@"建 routeb 目录失败：%@", err.localizedDescription];
        return nil;
    }
    err = nil;
    if (![[NSFileManager defaultManager] copyItemAtPath:src toPath:dst error:&err]) {
        if (reason) *reason = [NSString stringWithFormat:@"拷 rootfs 失败：%@", err.localizedDescription];
        return nil;
    }
    if (reason) *reason = nil;
    return dst;
}

#pragma mark - boot

- (BOOL)ensureBooted:(NSString *)rootfsPath reason:(NSString *_Nullable *_Nullable)reason {
    XCIRouteB *b = [XCIRouteB shared];
    if (b.isBooted) {
        return YES;
    }
    if (!b.canBootAgain) {
        if (reason) *reason = [NSString stringWithFormat:@"本进程已经 boot 过（%@），不能再 boot 第二个实例",
                               [XCIRouteB nameForBootState:b.bootState]];
        return NO;
    }
    NSString *why = nil;
    if (![XCIRouteB validateRootfsAtPath:rootfsPath reason:&why]) {
        if (reason) *reason = why ?: @"rootfs 不合格";
        return NO;
    }
    __block BOOL ok = NO;
    __block NSString *bootErr = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [b bootInBackgroundWithRootfs:rootfsPath completion:^(BOOL booted, NSString *errorMessage) {
        ok = booted;
        bootErr = errorMessage;
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(180 * NSEC_PER_SEC)));
    if (!ok && reason) {
        *reason = bootErr.length ? bootErr : @"boot 超时（180s）";
    }
    return ok;
}

#pragma mark - 小工具

// guest 和宿主用同一个绝对路径，省掉翻译；顺手把重复斜杠压掉。
static NSString *XCINormalize(NSString *p) {
    NSString *s = p;
    while ([s rangeOfString:@"//"].location != NSNotFound) {
        s = [s stringByReplacingOccurrencesOfString:@"//" withString:@"/"];
    }
    return s;
}

static NSString *XCIQuote(NSString *s) {
    NSString *q = [s stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
    return [NSString stringWithFormat:@"'%@'", q];
}

// 关键：iOS 上 NSURL.path 会把 /var 解析成 /private/var，
// 拿它去 guest 里 mkdir 出来的是一棵不同的树，后面的 cd 必然 ENOENT。
// 所以一律把路径改写成「用户给的 projectDir + 相对路径」。
- (NSArray<NSDictionary *> *)collectEntriesUnder:(NSString *)projectDir {
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *canon = [projectDir stringByResolvingSymlinksInPath];
    unsigned long long sum = 0;

    NSURL *rootURL = [NSURL fileURLWithPath:projectDir isDirectory:YES];
    NSDirectoryEnumerator<NSURL *> *en = [fm enumeratorAtURL:rootURL
                                  includingPropertiesForKeys:@[NSURLIsDirectoryKey, NSURLFileSizeKey]
                                                     options:NSDirectoryEnumerationSkipsHiddenFiles
                                                errorHandler:^BOOL(NSURL *url, NSError *error) {
        return YES;
    }];
    for (NSURL *u in en) {
        NSNumber *isDir = nil;
        [u getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:NULL];
        if (isDir.boolValue) {
            NSString *n = u.lastPathComponent;
            if ([n isEqualToString:@"build"] || [n isEqualToString:@".git"]) {
                [en skipDescendants];
            }
            continue;
        }
        NSString *hostPath = u.path;
        NSString *rel = nil;
        if ([hostPath hasPrefix:canon]) {
            rel = [hostPath substringFromIndex:canon.length];
        } else if ([hostPath hasPrefix:projectDir]) {
            rel = [hostPath substringFromIndex:projectDir.length];
        }
        if (rel.length == 0) {
            continue;
        }
        NSString *guest = XCINormalize([projectDir stringByAppendingString:rel]);
        NSData *data = [NSData dataWithContentsOfFile:hostPath];
        if (data.length == 0) {
            continue;
        }
        if (data.length > kMaxFileBytes) {
            continue;
        }
        if (sum + data.length > kMaxTotalBytes) {
            continue;
        }
        sum += data.length;
        [out addObject:@{@"guest" : guest, @"data" : data, @"host" : hostPath}];
    }
    return out;
}

#pragma mark - 构建

- (void)buildProjectAt:(NSString *)projectDir
               command:(NSString *)command
                   log:(XCIBuildLogBlock)log
                   done:(XCIBuildDoneBlock)done {
    XCIBuildLogBlock logCb = [log copy];
    XCIBuildDoneBlock doneCb = [done copy];
    void (^emit)(NSString *) = ^(NSString *line) {
        if (logCb) dispatch_async(dispatch_get_main_queue(), ^{ logCb(line); });
    };
    void (^finish)(int) = ^(int status) {
        if (doneCb) dispatch_async(dispatch_get_main_queue(), ^{ doneCb(status); });
    };

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *guestProj = XCINormalize(projectDir);

        NSArray<NSDictionary *> *entries = [self collectEntriesUnder:projectDir];
        unsigned long long total = 0;
        for (NSDictionary *e in entries) {
            total += [e[@"data"] length];
        }
        emit([NSString stringWithFormat:@"[B] 工程文件 %lu 个 / %.1f KB",
              (unsigned long)entries.count, total / 1024.0]);

        NSMutableString *script = [NSMutableString string];
        NSMutableSet<NSString *> *dirs = [NSMutableSet setWithObject:guestProj];
        for (NSDictionary *e in entries) {
            NSString *d = [e[@"guest"] stringByDeletingLastPathComponent];
            if (d.length) {
                [dirs addObject:d];
            }
        }
        [script appendString:@"mkdir -p"];
        for (NSString *d in dirs) {
            [script appendFormat:@" %@", XCIQuote(d)];
        }
        [script appendString:@"\n"];
        // 必须用 head -c：cat 会一直读到 EOF，第一个 cat 就把后面所有文件的内容吞掉。
        for (NSDictionary *e in entries) {
            NSUInteger n = [e[@"data"] length];
            [script appendFormat:@"head -c %lu > %@\n", (unsigned long)n, XCIQuote(e[@"guest"])];
        }
        [script appendFormat:@"cd %@ || exit 127\n", XCIQuote(guestProj)];
        [script appendFormat:@"%@\n", command];

        emit([NSString stringWithFormat:@"[B] guest: %@", guestProj]);

        __block int finalStatus = -1;
        XCIRouteB *b = [XCIRouteB shared];
        XCICommandHandle *handle = [b streamCommand:script
                                             onLine:^(NSString *line) {
            emit(line);
        }
                                         completion:^(NSInteger status, int32_t exitCode) {
            if (status == XCIStatusOK) {
                finalStatus = exitCode;
            } else {
                emit([NSString stringWithFormat:@"[B] 会话异常：status=%ld rc=%d", (long)status, exitCode]);
                finalStatus = (int)status;
            }
            finish(finalStatus);
        }];
        if (!handle) {
            emit(@"[B] spawn 失败：内核没接住这条命令");
            finish(-1);
            return;
        }

        [self feed:[script dataUsingEncoding:NSUTF8StringEncoding] handle:handle];
        for (NSDictionary *e in entries) {
            if (handle.finished) {
                break;
            }
            [self feed:e[@"data"] handle:handle];
        }
        [handle closeInput];
    });
}

// 分块写，块之间让一口气：一次塞大块会撞管道上限。
- (void)feed:(NSData *)data handle:(XCICommandHandle *)handle {
    const uint8_t *bytes = data.bytes;
    NSUInteger left = data.length;
    NSUInteger off = 0;
    const NSUInteger chunk = 32 * 1024;
    while (left > 0 && !handle.finished) {
        NSUInteger n = left > chunk ? chunk : left;
        NSData *part = [NSData dataWithBytesNoCopy:(void *)(bytes + off) length:n freeWhenDone:NO];
        NSInteger rc = [handle sendInput:part];
        if (rc != XCIStatusOK) {
            usleep(20 * 1000);
            continue;
        }
        off += n;
        left -= n;
    }
}

@end
