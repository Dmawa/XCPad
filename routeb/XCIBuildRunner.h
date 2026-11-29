// XCIBuildRunner.h —— 路线 B 的构建执行器
//
// 职责：把工程文件推进 guest（iSH 的 fakefs），然后在那里跑构建命令，输出逐行回调。
// 只依赖 XCIRouteB（内嵌 iSH 内核），不碰任何越狱能力，所以未越狱的沙盒 App 也能用。
//
// 关键约束（都是实测踩出来的）：
//   1. fakefs 是 sqlite（meta.db）——宿主往 data/ 里拷文件 guest 看不见，只能靠 stdin 推。
//   2. guest 的绝对路径可以和宿主的绝对路径一模一样（App 容器路径），省掉路径翻译。
//   3. 一次会话把「建目录 + 逐个 cat > 文件 + cd + 构建命令」串成一个脚本喂进去，
//      比每个文件开一个会话快得多。

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^XCIBuildLogBlock)(NSString *line);
typedef void (^XCIBuildDoneBlock)(int status);

@interface XCIBuildRunner : NSObject

+ (instancetype)shared;

// 首启把 App 包里的 routeb/fs 拷进容器（只拷一次），返回容器里 rootfs 的绝对路径。
// 失败返回 nil，reason 给中文原因。
- (nullable NSString *)prepareRootfsWithBundleRoot:(NSString *)bundleRoot
                                     containerRoot:(NSString *)containerRoot
                                            reason:(NSString *_Nullable *_Nullable)reason;

// 带进度的版本：首次解 657MB 的 fs.tar 要几十秒到几分钟，没有进度日志会看起来像卡死。
- (nullable NSString *)prepareRootfsWithBundleRoot:(NSString *)bundleRoot
                                     containerRoot:(NSString *)containerRoot
                                         progress:(void (^_Nullable)(NSString *line))progress
                                            reason:(NSString *_Nullable *_Nullable)reason;

// 同步 boot（内部会转到后台线程等，不占调用线程的 main queue）。已 boot 过就直接返回 YES。
- (BOOL)ensureBooted:(NSString *)rootfsPath reason:(NSString *_Nullable *_Nullable)reason;

// 一次性预置工具链：guest 里 apk 装 clang17/lld，宿主把 SDK 与 ldid 推进去，
// guest 里解包 + 装 ldid + 写 clang 包装脚本（追加 -fuse-ld=lld --ld-path=/usr/bin/ld64.lld），
// 最后 touch /opt/.xcpad-ready 做标记。已就绪时直接 done(XCIStatusOK)。
- (void)provisionWithSDKArchive:(NSString *)sdkPath
                     ldidBinary:(NSString *)ldidPath
                            log:(XCIBuildLogBlock)log
                           done:(void (^)(int status))done;

// 把 projectDir 下的普通文本文件推到 guest 同名路径，然后跑 command；log/done 在主队列回调。
// 把 guest 里的文件拉回宿主（base64 走 stdout）。失败返回 nil。
- (nullable NSData *)pullGuestFile:(NSString *)guestPath;

- (void)buildProjectAt:(NSString *)projectDir
               command:(NSString *)command
                   log:(XCIBuildLogBlock)log
                   done:(XCIBuildDoneBlock)done;

@end

NS_ASSUME_NONNULL_END
