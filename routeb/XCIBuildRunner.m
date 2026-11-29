#import "XCIBuildRunner.h"
#import "XCIRouteB.h"
#import <sys/stat.h>
#include <unistd.h>

@interface XCIBuildRunner ()
- (BOOL)extractTar:(NSString *)tarPath
              into:(NSString *)destDir
          progress:(void (^_Nullable)(NSString *line))progress
             error:(NSError *_Nullable *_Nullable)err;
@end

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
    return [self prepareRootfsWithBundleRoot:bundleRoot
                               containerRoot:containerRoot
                                    progress:nil
                                      reason:reason];
}

- (nullable NSString *)prepareRootfsWithBundleRoot:(NSString *)bundleRoot
                                     containerRoot:(NSString *)containerRoot
                                         progress:(void (^_Nullable)(NSString *line))progress
                                            reason:(NSString *_Nullable *_Nullable)reason {
    void (^report)(NSString *) = ^(NSString *line) {
        if (progress) {
            dispatch_async(dispatch_get_main_queue(), ^{ progress(line); });
        }
    };
    if (containerRoot.length == 0) {
        if (reason) *reason = @"容器根目录是空的";
        return nil;
    }
    NSFileManager *fm0 = [NSFileManager defaultManager];
    NSString *dst = [containerRoot stringByAppendingPathComponent:@"routeb/fs"];
    NSString *meta = [dst stringByAppendingPathComponent:@"meta.db"];
    NSString *stampPath = [containerRoot stringByAppendingPathComponent:@"routeb/rootfs.stamp"];

    // 版本戳：同名 routeb/fs 可能是旧版本 IPA 解出来的（缺 /opt/theos、缺 clang、缺 SDK），
    // 只看 meta.db 在不在会误判成「已就绪」，然后 boot 起来一个空壳 Linux —— 
    // 真机日志里 make/clang/ldid 全 not found 就是这么来的。
    NSString *tarballPath = [bundleRoot stringByAppendingPathComponent:@"routeb/fs.tar"];
    NSString *wantTag = nil;
    if ([fm0 fileExistsAtPath:tarballPath]) {
        NSDictionary *ta = [fm0 attributesOfItemAtPath:tarballPath error:NULL];
        NSDate *mt = ta[NSFileModificationDate];
        wantTag = [NSString stringWithFormat:@"%llu-%lld",
                   (unsigned long long)[ta fileSize], (long long)[mt timeIntervalSince1970]];
    } else {
        NSString *srcDir = [bundleRoot stringByAppendingPathComponent:@"routeb/fs"];
        NSDictionary *sa = [fm0 attributesOfItemAtPath:
                            [srcDir stringByAppendingPathComponent:@"meta.db"] error:NULL];
        wantTag = [NSString stringWithFormat:@"dir-%llu", (unsigned long long)[sa fileSize]];
    }
    NSString *haveTag = [NSString stringWithContentsOfFile:stampPath
                                                 encoding:NSUTF8StringEncoding error:NULL];
    haveTag = [haveTag stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    if ([fm0 fileExistsAtPath:meta] && wantTag && [wantTag isEqualToString:haveTag]) {
        return dst;   // 同一个包内 rootfs 已经解过，直接复用
    }
    if ([fm0 fileExistsAtPath:meta]) {
        report(@"发现旧版本解出来的 rootfs（版本戳不匹配），先清掉重解…");
        [fm0 removeItemAtPath:dst error:NULL];
        [fm0 removeItemAtPath:stampPath error:NULL];
    }

    // 包里放的是 routeb/fs.tar（单个数据文件）。为什么不用目录：
    // TrollStore 安装时会 ldid -s 整个 .app，目录里成千上万个带执行位的 ELF
    // 会让它报 "Unknown header magic"，装不上。tar 是纯数据，ldid 不碰。
    NSString *tarball = [bundleRoot stringByAppendingPathComponent:@"routeb/fs.tar"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:tarball]) {
        NSError *terr = nil;
        NSFileManager *fm = [NSFileManager defaultManager];
        // 先解到 staging 目录，成功后再整体挪成 routeb/fs。
        // 这样中途失败/被杀不会留下半截 fs（否则每次点构建都要从头再解一遍，看起来就是卡死）。
        NSString *stage = [containerRoot stringByAppendingPathComponent:@"routeb.build"];
        [fm removeItemAtPath:stage error:NULL];
        [fm createDirectoryAtPath:stage withIntermediateDirectories:YES attributes:nil error:NULL];

        NSDictionary *attrs = [fm attributesOfItemAtPath:tarball error:NULL];
        double mb = [attrs fileSize] / 1048576.0;
        report([NSString stringWithFormat:@"开始解 rootfs.tar（%.0f MB，首次几分钟，之后秒进）…", mb]);
        double t0 = CFAbsoluteTimeGetCurrent();
        if (![self extractTar:tarball into:stage progress:report error:&terr]) {
            if (reason) *reason = [NSString stringWithFormat:@"解 rootfs.tar 失败：%@", terr.localizedDescription];
            return nil;
        }
        double cost = CFAbsoluteTimeGetCurrent() - t0;
        report([NSString stringWithFormat:@"rootfs.tar 解完，用时 %.1f 秒，正在落位…", cost]);

        NSString *extracted = [stage stringByAppendingPathComponent:@"fs"];
        if (![fm fileExistsAtPath:[extracted stringByAppendingPathComponent:@"meta.db"]]) {
            [fm removeItemAtPath:stage error:NULL];
            if (reason) *reason = @"rootfs.tar 解开了但没有 meta.db";
            return nil;
        }
        [fm removeItemAtPath:dst error:NULL];          // 清掉可能残留的半截目录
        [fm createDirectoryAtPath:[dst stringByDeletingLastPathComponent]
      withIntermediateDirectories:YES attributes:nil error:NULL];
        NSError *mvErr = nil;
        if (![fm moveItemAtPath:extracted toPath:dst error:&mvErr]) {
            [fm removeItemAtPath:stage error:NULL];
            if (reason) *reason = [NSString stringWithFormat:@"rootfs 落位失败：%@", mvErr.localizedDescription];
            return nil;
        }
        [fm removeItemAtPath:stage error:NULL];
        [wantTag writeToFile:stampPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        report([NSString stringWithFormat:@"rootfs 就绪：%@（版本戳 %@）", dst, wantTag]);
        return dst;
    }

    NSString *src = [bundleRoot stringByAppendingPathComponent:@"routeb/fs"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:src]) {
        if (reason) *reason = @"安装包里既没有 routeb/fs.tar 也没有 routeb/fs";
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
    [wantTag writeToFile:stampPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    if (reason) *reason = nil;
    return dst;
}

#pragma mark - tar 解包

// 从 octal 字段里读数字（字段以 NUL 或空格结尾）
static unsigned long long XCIOctal(const uint8_t *field, size_t len) {
    unsigned long long v = 0;
    for (size_t i = 0; i < len; i++) {
        uint8_t c = field[i];
        if (c == 0 || c == ' ') {
            if (v == 0) {
                continue;
            }
            break;
        }
        if (c < '0' || c > '7') {
            break;
        }
        v = v * 8 + (unsigned long long)(c - '0');
    }
    return v;
}

- (BOOL)extractTar:(NSString *)tarPath
              into:(NSString *)destDir
          progress:(void (^_Nullable)(NSString *line))progress
             error:(NSError *_Nullable *_Nullable)err {
    void (^report)(NSString *) = ^(NSString *line) {
        if (progress) {
            dispatch_async(dispatch_get_main_queue(), ^{ progress(line); });
        }
    };
    NSFileManager *fm = [NSFileManager defaultManager];
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:tarPath];
    if (!fh) {
        if (err) *err = [NSError errorWithDomain:@"xcpad" code:1
                                        userInfo:@{NSLocalizedDescriptionKey : @"打不开 tar"}];
        return NO;
    }
    unsigned long long total = [[fm attributesOfItemAtPath:tarPath error:NULL] fileSize];
    unsigned long long pos = 0;
    double tStart = CFAbsoluteTimeGetCurrent();
    uint8_t hdr[512];
    NSUInteger written = 0;
    unsigned long long bytesWritten = 0;
    double tLastReport = 0;

    while (pos + 512 <= total) {
        NSData *h = [fh readDataOfLength:512];
        if (h.length < 512) {
            break;
        }
        [h getBytes:hdr length:512];
        pos += 512;

        BOOL allZero = YES;
        for (int i = 0; i < 512; i++) {
            if (hdr[i] != 0) {
                allZero = NO;
                break;
            }
        }
        if (allZero) {
            continue;   // 归档结尾的填充块
        }

        NSString *name = @"";
        char namebuf[101] = {0};
        memcpy(namebuf, hdr, 100);
        name = [NSString stringWithUTF8String:namebuf] ?: @"";
        char prefixbuf[156] = {0};
        memcpy(prefixbuf, hdr + 345, 155);
        NSString *prefix = [NSString stringWithUTF8String:prefixbuf] ?: @"";
        if (prefix.length) {
            name = [prefix stringByAppendingPathComponent:name];
        }
        unsigned long long size = XCIOctal(hdr + 124, 12);
        char typeflag = (char)hdr[156];

        NSString *target = [destDir stringByAppendingPathComponent:name];
        if ([name hasPrefix:@"/"]) {
            target = [destDir stringByAppendingPathComponent:[name substringFromIndex:1]];
        }

        if (typeflag == '5' || (name.length && [name hasSuffix:@"/"])) {
            [fm createDirectoryAtPath:target withIntermediateDirectories:YES attributes:nil error:NULL];
        } else if (typeflag == '0' || typeflag == 0 || typeflag == '\0') {
            [fm createDirectoryAtPath:[target stringByDeletingLastPathComponent]
                withIntermediateDirectories:YES attributes:nil error:NULL];
            [fm createFileAtPath:target contents:[NSData data] attributes:nil];
            NSFileHandle *out = [NSFileHandle fileHandleForWritingAtPath:target];
            if (!out) {
                if (err) *err = [NSError errorWithDomain:@"xcpad" code:2
                                                userInfo:@{NSLocalizedDescriptionKey :
                                                               [NSString stringWithFormat:@"写不了 %@", target]}];
                [fh closeFile];
                return NO;
            }
            unsigned long long left = size;
            while (left > 0) {
                NSUInteger want = (NSUInteger)(left > (256 * 1024) ? (256 * 1024) : left);
                NSData *chunk = [fh readDataOfLength:want];
                if (chunk.length == 0) {
                    break;
                }
                [out writeData:chunk];
                left -= chunk.length;
                pos += chunk.length;
            }
            [out closeFile];
            written++;
            bytesWritten += size;
            double nowTs = CFAbsoluteTimeGetCurrent();
            // 按时间报进度（每 2 秒一行），比「每 400 个文件」稳：
            // 大文件少的时候不会长时间没输出，小文件多的时候也不会刷屏
            if (nowTs - tLastReport > 2.0) {
                tLastReport = nowTs;
                double pct = total ? (100.0 * (double)pos / (double)total) : 0.0;
                report([NSString stringWithFormat:
                        @"[B] 解包中：%lu 个文件 / %.0f MB（%.0f%%，已用 %.0f 秒）",
                        (unsigned long)written, bytesWritten / 1048576.0, pct,
                        nowTs - tStart]);
                // 兜底：解包超过 15 分钟就当中断，别让界面永远停在"构建中"
                if (CFAbsoluteTimeGetCurrent() - tStart > 900) {
                    report(@"[B] 解包超过 15 分钟，判定失败");
                    if (err) *err = [NSError errorWithDomain:@"xcpad" code:3
                                                    userInfo:@{NSLocalizedDescriptionKey : @"解包超时"}];
                    [out closeFile];
                    [fh closeFile];
                    return NO;
                }
            }
            // 跳过数据区 512 对齐填充
            unsigned long long pad = (512 - (size % 512)) % 512;
            if (pad) {
                [fh seekToFileOffset:pos + pad];
                pos += pad;
            }
            continue;
        } else {
            // 软链 / 设备节点之类：rootfs 里没有，出现就跳过数据区
        }

        unsigned long long pad = (512 - (size % 512)) % 512;
        if (size) {
            [fh seekToFileOffset:pos + size];
            pos += size;
        }
        if (pad) {
            [fh seekToFileOffset:pos + pad];
            pos += pad;
        }
    }
    [fh closeFile];
    NSLog(@"[routeb] tar 解包完成：%lu 个文件", (unsigned long)written);
    return YES;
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

// 别依赖 NSURLEnumerator / NSURL.path：iOS 上 /var 会被解析成 /private/var，
// 建目录和 cd 会落到两棵不同的树（v0.26 就是这么 ENOENT 的）。
// 这里改成纯字符串遍历：host 路径和 guest 路径从同一个 projectDir 拼出来，天然一致。
- (void)walkHost:(NSString *)hostDir
         guestDir:(NSString *)guestDir
           into:(NSMutableArray<NSDictionary *> *)out
            sum:(unsigned long long *)sum
          depth:(int)depth
            log:(void (^)(NSString *))emit {
    if (depth > 8) {
        return;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:hostDir error:&err];
    if (!names) {
        emit([NSString stringWithFormat:@"[B] 读目录失败 %@：%@", hostDir, err.localizedDescription ?: @"未知"]);
        return;
    }
    for (NSString *name in names) {
        if ([name isEqualToString:@".git"] || [name isEqualToString:@"build"] || [name hasPrefix:@"."]) {
            continue;
        }
        NSString *h = [hostDir stringByAppendingPathComponent:name];
        NSString *g = [guestDir stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:h isDirectory:&isDir]) {
            continue;
        }
        if (isDir) {
            [self walkHost:h guestDir:g into:out sum:sum depth:depth + 1 log:emit];
            continue;
        }
        NSData *data = [NSData dataWithContentsOfFile:h];
        if (!data) {
            emit([NSString stringWithFormat:@"[B] 读不到文件（跳过）%@", name]);
            continue;
        }
        if (data.length > kMaxFileBytes) {
            emit([NSString stringWithFormat:@"[B] 跳过 >4MB 的文件 %@", name]);
            continue;
        }
        if (*sum + data.length > kMaxTotalBytes) {
            emit([NSString stringWithFormat:@"[B] 超过 24MB 总量上限，跳过 %@", name]);
            continue;
        }
        *sum += data.length;
        [out addObject:@{@"guest" : XCINormalize(g), @"data" : data, @"host" : h}];
    }
}

- (NSArray<NSDictionary *> *)collectEntriesUnder:(NSString *)projectDir log:(void (^)(NSString *))emit {
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    unsigned long long sum = 0;
    [self walkHost:projectDir guestDir:XCINormalize(projectDir) into:out sum:&sum depth:0 log:emit];
    if (out.count == 0) {
        emit(@"[B] 一个文件都没扫到：项目目录是空的 / 只有 build·.git / 全是隐藏文件？");
    }
    return out;
}

#pragma mark - 构建

- (nullable NSData *)pullGuestFile:(NSString *)guestPath {
    NSMutableString *b64 = [NSMutableString string];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSInteger st = -1;
    NSString *cmd = [NSString stringWithFormat:@"base64 < %@ | tr -d '\\n'", XCIQuote(guestPath)];
    XCICommandHandle *h = [[XCIRouteB shared] streamCommand:cmd
                                                    onLine:^(NSString *line) {
        [b64 appendString:line];
    }
                                                completion:^(NSInteger status, int32_t exitCode) {
        st = status;
        dispatch_semaphore_signal(sem);
    }];
    if (!h) {
        return nil;
    }
    [h closeInput];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(180 * NSEC_PER_SEC)));
    if (st != XCIStatusOK || b64.length == 0) {
        return nil;
    }
    return [[NSData alloc] initWithBase64EncodedString:b64
                                               options:NSDataBase64DecodingIgnoreUnknownCharacters];
}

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

        NSArray<NSDictionary *> *entries = [self collectEntriesUnder:projectDir log:emit];
        unsigned long long total = 0;
        for (NSDictionary *e in entries) {
            total += [e[@"data"] length];
        }
        emit([NSString stringWithFormat:@"[B] 工程文件 %lu 个 / %.1f KB",
              (unsigned long)entries.count, total / 1024.0]);

        // 文件不走 stdin：这条通道实测会丢字节（ldid 2901232 推过去只剩 2900216，
        // 工程文件也被截短），改把内容 base64 塞进脚本 argv —— 一次到位、还能自证。
        NSMutableString *script = [NSMutableString string];
        NSMutableSet<NSString *> *dirs = [NSMutableSet setWithObject:guestProj];
        for (NSDictionary *e in entries) {
            NSString *d = [e[@"guest"] stringByDeletingLastPathComponent];
            if (d.length) {
                [dirs addObject:d];
            }
        }
        [script appendString:@"B64=none\n"];
        [script appendString:@"if command -v base64 >/dev/null 2>&1; then B64=base64; "
                            "elif /bin/busybox base64 </dev/null >/dev/null 2>&1; then "
                            "B64='/bin/busybox base64'; fi\n"];
        [script appendString:@"[ \"$B64\" = none ] && { echo '[B] guest 里没有 base64，工程文件传不进去'; exit 9; }\n"];
        [script appendString:@"mkdir -p"];
        for (NSString *d in dirs) {
            [script appendFormat:@" %@", XCIQuote(d)];
        }
        [script appendString:@"\n"];

        NSUInteger embeddedBytes = 0;
        NSUInteger skippedFiles = 0;
        NSUInteger writtenFiles = 0;
        for (NSDictionary *e in entries) {
            NSData *d = e[@"data"];
            NSString *b64 = [d base64EncodedStringWithOptions:0];
            if (script.length + b64.length > 700 * 1024) {
                skippedFiles++;
                continue;
            }
            [script appendFormat:@"printf %%s '%@' | $B64 -d > %@\n", b64, XCIQuote(e[@"guest"])];
            [script appendFormat:@"[ \"$(wc -c < %@)\" = \"%lu\" ] || "
                                  "{ echo '[B] 文件长度不符，传输被破坏：%@'; exit 8; }\n",
                                  XCIQuote(e[@"guest"]), (unsigned long)d.length,
                                  [e[@"guest"] lastPathComponent]];
            embeddedBytes += d.length;
            writtenFiles++;
        }
        [script appendFormat:@"echo '[B] 内嵌文件 %lu 个 / %lu B（跳过 %lu 个大文件）'\n",
              (unsigned long)writtenFiles, (unsigned long)embeddedBytes, (unsigned long)skippedFiles];
        [script appendString:@"echo '[B] 文件长度校验通过'\n"];
        [script appendFormat:@"cd %@ || exit 127\n", XCIQuote(guestProj)];
        [script appendString:@"echo '[B] main.m 头两行：'\n"];
        [script appendString:@"head -2 main.m 2>/dev/null || true\n"];
        [script appendString:@"echo '[B] --- 构建脚本前 3 行 ---'\n"];
        [script appendString:@"sed -n '1,3p' xc_build.sh 2>/dev/null || true\n"];
        [script appendString:@"echo '[B] --- 环境 ---'\n"];
        [script appendString:@"echo \"PATH=$PATH\"\n"];
        [script appendString:@"echo \"SDK=$SDK THEOS=$THEOS\"\n"];
        [script appendString:@"ls -d /opt/theos /opt/sdk/*.sdk /opt/xcpad/bin/clang 2>&1 | head -5\n"];
        [script appendString:@"echo '[B] --- 开始执行 ---'\n"];
        [script appendFormat:@"%@\n", command];

        emit([NSString stringWithFormat:@"[B] 脚本长度 %lu 字符（含 base64）", (unsigned long)script.length]);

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
        // 脚本自己就是全部数据，stdin 用不到
        [handle closeInput];
    });
}

#pragma mark - 工具链预置

// 跑一段脚本，并把 blobs 依次从 stdin 喂进去（脚本里用 head -c N 精确对齐）。
- (void)runScript:(NSString *)script
            blobs:(NSArray<NSData *> *)blobs
              tag:(NSString *)tag
              log:(XCIBuildLogBlock)log
             done:(void (^)(int status))done {
    XCIBuildLogBlock logCb = [log copy];
    void (^emit)(NSString *) = ^(NSString *line) {
        if (logCb) dispatch_async(dispatch_get_main_queue(), ^{ logCb(line); });
    };
    XCICommandHandle *handle = [[XCIRouteB shared] streamCommand:script
                                                         onLine:^(NSString *line) {
        emit(line);
    }
                                                     completion:^(NSInteger status, int32_t exitCode) {
        if (status != XCIStatusOK) {
            emit([NSString stringWithFormat:@"[B] %@：会话异常 status=%ld", tag, (long)status]);
            if (done) done((int)status);
            return;
        }
        if (done) done(exitCode);
    }];
    if (!handle) {
        emit([NSString stringWithFormat:@"[B] %@：spawn 失败", tag]);
        if (done) done(-1);
        return;
    }
    for (NSData *b in blobs) {
        if (handle.finished) break;
        [self feed:b handle:handle];
    }
    [handle closeInput];
}

- (void)provisionWithSDKArchive:(NSString *)sdkPath
                     ldidBinary:(NSString *)ldidPath
                            log:(XCIBuildLogBlock)log
                           done:(void (^)(int status))done {
    XCIBuildLogBlock logCb = [log copy];
    void (^emit)(NSString *) = ^(NSString *line) {
        if (logCb) dispatch_async(dispatch_get_main_queue(), ^{ logCb(line); });
    };

    NSData *sdk = [NSData dataWithContentsOfFile:sdkPath];
    NSData *ldid = [NSData dataWithContentsOfFile:ldidPath];
    if (sdk.length == 0 || ldid.length == 0) {
        emit([NSString stringWithFormat:@"[B] 工具链包不存在：sdk=%lu ldid=%lu",
              (unsigned long)sdk.length, (unsigned long)ldid.length]);
        if (done) done(-1);
        return;
    }

    NSString *stage1 = [NSString stringWithFormat:
        @"if [ -f /opt/.xcpad-ready ]; then echo '[B] 工具链已就绪'; exit 0; fi\n"
         "echo '[B] apk 装 clang17 + lld（约 1 分钟）…'\n"
         "apk add --no-cache clang17 clang17-libs clang17-headers lld lld-libs llvm17-libs "
         "make binutils zip 2>&1 | tail -6\n"
         "mkdir -p /opt/sdk /opt/xcpad/bin /usr/local/bin\n"
         "head -c %lu > /tmp/sdk.tar.xz\n"
         "head -c %lu > /tmp/ldid\n",
        (unsigned long)sdk.length, (unsigned long)ldid.length];

    [self runScript:stage1 blobs:@[ sdk, ldid ] tag:@"预置-1" log:log done:^(int st1) {
        if (st1 != 0) {
            emit([NSString stringWithFormat:@"[B] 预置第一步失败（exit %d）", st1]);
            if (done) done(st1 ?: -1);
            return;
        }
        NSString *stage2 =
            @"set -e\n"
             "echo '[B] 解 SDK…'\n"
             "tar -xJf /tmp/sdk.tar.xz -C /opt/sdk\n"
             "ls -d /opt/sdk/*.sdk\n"
             "cp -f /tmp/ldid /usr/local/bin/ldid\n"
             "chmod 755 /usr/local/bin/ldid\n"
             "printf '#!/bin/sh\\nexec /usr/lib/llvm17/bin/clang -fuse-ld=lld --ld-path=/usr/bin/ld64.lld \"$@\"\\n' > /opt/xcpad/bin/clang\n"
             "chmod 755 /opt/xcpad/bin/clang\n"
             "cp -f /opt/xcpad/bin/clang /opt/xcpad/bin/clang++\n"
             "touch /opt/.xcpad-ready\n"
             "echo PROVISION-OK\n";
        [self runScript:stage2 blobs:@[] tag:@"预置-2" log:log done:^(int st2) {
            if (done) done(st2);
        }];
    }];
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
