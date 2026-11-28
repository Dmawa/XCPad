#import "XCIBuildRunner.h"
#import "XCIRouteB.h"
#include <unistd.h>

static const NSUInteger kMaxFileBytes = 4u * 1024u * 1024u;   // 单文件上限
static const NSUInteger kMaxTotalBytes = 24u * 1024u * 1024u; // 一次推送总量上限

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
        return dst;   // 已经拷过了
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
    // 内核 boot 是秒级的，给足 120 秒；真的卡住就别把 UI 永远挂在这儿
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_SEC)));
    if (!ok && reason) {
        *reason = bootErr.length ? bootErr : @"boot 超时（120s）";
    }
    return ok;
}

#pragma mark - 路径与脚本

// guest 和宿主用同一个绝对路径，省掉翻译；但要去掉可能出现的双斜杠。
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

- (NSArray<NSString *> *)collectFilesUnder:(NSString *)dir totalBytes:(NSUInteger *)total {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSUInteger sum = 0;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *rootURL = [NSURL fileURLWithPath:dir isDirectory:YES];
    NSDirectoryEnumerator<NSURL *> *en = [fm enumeratorAtURL:rootURL
                                  includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLFileSizeKey]
                                                     options:NSDirectoryEnumerationSkipsHiddenFiles
                                                errorHandler:^BOOL(NSURL *url, NSError *error) {
        return YES;
    }];
    for (NSURL *u in en) {
        NSNumber *isDir = nil;
        [u getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:NULL];
        if (isDir.boolValue) {
            NSString *name = u.lastPathComponent;
            if ([name isEqualToString:@"build"] || [name isEqualToString:@".git"]) {
                [en skipDescendants];
            }
            continue;
        }
        NSNumber *size = nil;
        [u getResourceValue:&size forKey:NSURLFileSizeKey error:NULL];
        if (size.unsignedLongLongValue > kMaxFileBytes) {
            continue;
        }
        if (sum + size.unsignedLongLongValue > kMaxTotalBytes) {
            continue;
        }
        sum += size.unsignedLongLongValue;
        [out addObject:u.path];
    }
    if (total) *total = sum;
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

        NSUInteger totalBytes = 0;
        NSArray<NSString *> *files = [self collectFilesUnder:projectDir totalBytes:&totalBytes];
        emit([NSString stringWithFormat:@"[B] 工程文件 %lu 个 / %.1f KB",
              (unsigned long)files.count, totalBytes / 1024.0]);

        NSMutableString *script = [NSMutableString string];
        NSMutableSet<NSString *> *dirs = [NSMutableSet set];
        for (NSString *path in files) {
            NSString *g = XCINormalize(path);
            NSString *d = [g stringByDeletingLastPathComponent];
            if (d.length && ![dirs containsObject:d]) {
                [dirs addObject:d];
            }
        }
        if (dirs.count) {
            [script appendString:@"mkdir -p"];
            for (NSString *d in dirs) {
                [script appendFormat:@" %@", XCIQuote(d)];
            }
            [script appendString:@"\n"];
        }
        for (NSString *path in files) {
            [script appendFormat:@"cat > %@\n", XCIQuote(XCINormalize(path))];
        }
        [script appendFormat:@"cd %@ || exit 127\n", XCIQuote(guestProj)];
        [script appendFormat:@"%@\n", command];

        XCIRouteB *b = [XCIRouteB shared];
        emit([NSString stringWithFormat:@"[B] guest: %@", guestProj]);

        __block int finalStatus = -1;
        __block BOOL exited = NO;
        XCICommandHandle *handle = [b streamCommand:script
                                             onLine:^(NSString *line) {
            emit(line);
        }
                                         completion:^(NSInteger status, int32_t exitCode) {
            exited = YES;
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

        // 把脚本 + 每个文件的内容按顺序喂进 stdin
        NSData *scriptData = [script dataUsingEncoding:NSUTF8StringEncoding];
        [self feed:scriptData handle:handle];
        for (NSString *path in files) {
            if (handle.finished) {
                break;
            }
            NSData *d = [NSData dataWithContentsOfFile:path];
            if (d.length == 0) {
                continue;
            }
            [self feed:d handle:handle];
        }
        [handle closeInput];
    });
}

// 分块写，块之间让一口气，避免把 guest 的管道挤爆（实测大文件一次塞会返回错误）。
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
            usleep(20 * 1000);   // 内核还没接上或管道满：等 20ms 再试同一块
            continue;
        }
        off += n;
        left -= n;
    }
}

@end
