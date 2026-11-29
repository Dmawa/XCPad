/* iSH 内核接入探针 v2（XCPad 路线 B）
 *
 * v1 只知道「signal 5」，不知道 trap 在哪一行 —— 这版先修可观测性：
 *   1) 崩溃时打印 backtrace（execinfo），直接指到 iSH 内部的函数；
 *   2) 任何模式都能加 @tty 后缀（分配到 pty），因为 ash 启动就摸进程组/tty，
 *      没 tty 时的行为和 iSH App 里（终端）根本不是一条路；
 *   3) 把「解释器」继续往下切：ash -c ':' / sh -c 'exit 0' / sh -i，
 *      判断是初始化就炸、还是带 I/O 才炸。
 *
 * 用法：
 *   ishsmoke <fakefs 根> <mode>[@tty]
 *   mode: oneshot-echo busybox-true busybox-ls busybox-sh busybox-ash-colon
 *         busybox-sh-exit0 busybox-sh-i oneshot-sh stream-sh
 *
 * 结果行统一成：MFMT|mode=..|tty=..|rc=..|exit=..|sig=..|to=..|ok=..
 */

#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/utsname.h>
#include <time.h>
#include <unistd.h>

#if defined(__has_include)
#  if __has_include(<execinfo.h>)
#    include <execinfo.h>
#    define HAVE_BT 1
#  endif
#endif
#ifndef HAVE_BT
#  define HAVE_BT 0
#endif

#include "ishembed.h"

/* iSH 内核里的全局开关：guest 看到的 hostname 由它决定。
 * 不给就会调 kernel/uname.c 的 do_uname → strcpy 把 host 的 nodename
 * 往 char hostname[65] 里拷，host 名字一长直接 fortify 溢出 → SIGTRAP。
 * 这就是「echo/true/ls 都行，sh 一跑就炸」的真凶。 */
extern const char *uname_hostname_override;

static const char *g_step = "start";

static void dump_host_uname(void) {
    struct utsname hu;
    memset(&hu, 0, sizeof hu);
    if (uname(&hu) != 0) {
        fprintf(stderr, "HOSTUNAME uname() failed errno=%d\n", errno);
        return;
    }
    fprintf(stderr, "HOSTUNAME nodename_len=%zu nodename=[%.80s]\n",
            strlen(hu.nodename), hu.nodename);
}

static void on_crash(int sig) {
    char buf[192];
    int n = snprintf(buf, sizeof buf, "\n===== CRASH sig=%d step=%s =====\n", sig, g_step);
    if (n > 0) {
        write(2, buf, (size_t)n);
    }
#if HAVE_BT
    void *bt[64];
    int frames = backtrace(bt, 64);
    backtrace_symbols_fd(bt, frames, 2);
#endif
    const char *end = "===== CRASH-END =====\n";
    write(2, end, strlen(end));
    _exit(70 + (sig & 0x3f));
}

/* 自带宽dog：perl alarm / 外层 timeout 都杀不掉「已经挂在 run_oneshot 里的 guest」，
 * 只有探针自己退出，管道才会关，CI 才不会整个卡死。 */
static void on_alarm(int sig) {
    (void)sig;
    char buf[192];
    int n = snprintf(buf, sizeof buf, "\n===== WATCHDOG 超时 step=%s =====\n", g_step);
    if (n > 0) {
        write(2, buf, (size_t)n);
    }
    _exit(90);
}

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec / 1e6;
}

static void step(const char *s) {
    g_step = s;
    fprintf(stderr, "[step] %s\n", s);
    fflush(stderr);
}

static void show(const char *tag, const uint8_t *buf, size_t len) {
    if (!buf || !len) {
        fprintf(stderr, "---- %s: 空 ----\n", tag);
        return;
    }
    fprintf(stderr, "---- %s (%zu bytes) ----\n", tag, len);
    fwrite(buf, 1, len, stdout);
    if (buf[len - 1] != '\n') {
        printf("\n");
    }
    fflush(stdout);
}

/* 跑一段脚本，打印 stdout/stderr 与计时，返回 0 表示正常退出。 */
static int run_script(ish_embed_instance_t *inst, const char *script,
                      const char *label, uint32_t timeout_ms) {
    ish_embed_spawn_opts_t sp;
    memset(&sp, 0, sizeof sp);
    static const char *av[3];
    av[0] = "/bin/sh";
    av[1] = "-c";
    av[2] = script;
    sp.argv = av;
    sp.cwd = "/";
    sp.allocate_tty = 0;
    sp.merge_stderr_into_stdout = 1;
    sp.timeout_ms = timeout_ms;

    ish_embed_oneshot_result_t res;
    memset(&res, 0, sizeof res);
    double t0 = now_ms();
    int rc = ish_embed_run_oneshot(inst, &sp, &res);
    double dt = now_ms() - t0;
    if (rc != ISH_OK) {
        printf("[%s] CALL-FAIL rc=%d (%s)\n", label, rc, ish_embed_strerror(rc));
        return rc;
    }
    printf("[%s] exit=%d signal=%d timeout=%d time_ms=%.0f\n",
           label, res.exit_code, res.signal, res.timed_out, dt);
    show(label, res.stdout_buf, res.stdout_len);
    show(label, res.stderr_buf, res.stderr_len);
    int ok = (res.exit_code == 0 && res.signal == 0);
    if (res.stdout_buf) {
        ish_embed_free(res.stdout_buf);
    }
    if (res.stderr_buf) {
        ish_embed_free(res.stderr_buf);
    }
    return ok ? 0 : (res.exit_code ? res.exit_code : 1);
}

/* 把宿主文件灌进 guest：spawn 一个 cat > path 的会话，靠 session_write 推字节。
 * App 侧下完 SDK 要送进 guest 也是同一条路——ish_embed 没有挂载点，只有 stdin。 */
static int push_file(ish_embed_instance_t *inst, const char *host_path, const char *guest_cmd) {
    ish_embed_spawn_opts_t sp;
    memset(&sp, 0, sizeof(sp));
    static const char *sh_argv[] = {"/bin/sh", "-c", NULL, NULL};
    sh_argv[2] = guest_cmd;
    sp.argv = sh_argv;
    sp.cwd = "/";
    sp.allocate_tty = 0;
    sp.merge_stderr_into_stdout = 1;
    sp.timeout_ms = 600000;

    ish_embed_session_t *sess = NULL;
    int rc = ish_embed_spawn(inst, &sp, &sess);
    if (rc != ISH_OK) {
        printf("PUSH-SPAWN-FAIL rc=%d (%s)\n", rc, ish_embed_strerror(rc));
        return rc;
    }

    FILE *fh = fopen(host_path, "rb");
    if (!fh) {
        printf("PUSH-OPEN-FAIL %s\n", host_path);
        ish_embed_session_close(sess);
        return -1;
    }

    static uint8_t chunk[65536];
    size_t sent = 0;
    for (;;) {
        size_t n = fread(chunk, 1, sizeof chunk, fh);
        if (n == 0) {
            break;
        }
        rc = ish_embed_session_write(sess, chunk, n);
        if (rc != ISH_OK) {
            printf("PUSH-WRITE-FAIL sent=%zu rc=%d\n", sent, rc);
            break;
        }
        sent += n;
    }
    fclose(fh);
    printf("PUSH-SENT %zu bytes -> %s\n", sent, guest_cmd);
    ish_embed_session_close_stdin(sess);

    for (int i = 0; i < 120; i++) {
        uint8_t *buf = NULL;
        size_t len = 0;
        int kind = 0;
        uint64_t seq = 0;
        int32_t ec = 0, sg = 0;
        rc = ish_embed_session_read(sess, 2000, &buf, &len, &kind, &seq, &ec, &sg);
        if (buf) {
            ish_embed_free(buf);
        }
        if (rc != ISH_OK) {
            printf("PUSH-READ-FAIL rc=%d\n", rc);
            break;
        }
        if (kind == 3) {
            printf("PUSH-EXIT exit=%d signal=%d\n", ec, sg);
            break;
        }
    }
    ish_embed_session_close(sess);
    return 0;
}

/* 一次会话推多个宿主文件进 guest：脚本用 head -c 精确切分。
 * 为什么不用 push_file 逐个推：同一个进程里 spawn 四五次之后，
 * ish_embed_spawn → build_spawn_payload 会 SIGSEGV（实测），所以次数要省着用。 */
static int push_files(ish_embed_instance_t *inst, const char **host_paths,
                      const char **guest_paths, int n) {
    char script[2048];
    size_t off = 0;
    size_t sizes[8];
    if (n > 8) {
        return -1;
    }
    off += (size_t)snprintf(script + off, sizeof script - off, "mkdir -p /tmp /usr/local/bin;\n");
    for (int i = 0; i < n; i++) {
        FILE *fp = fopen(host_paths[i], "rb");
        if (!fp) {
            printf("PUSH-OPEN-FAIL %s\n", host_paths[i]);
            return -1;
        }
        fseek(fp, 0, SEEK_END);
        long sz = ftell(fp);
        fclose(fp);
        if (sz <= 0) {
            return -1;
        }
        sizes[i] = (size_t)sz;
        off += (size_t)snprintf(script + off, sizeof script - off,
                                "head -c %zu > %s\n", sizes[i], guest_paths[i]);
    }

    ish_embed_spawn_opts_t sp;
    memset(&sp, 0, sizeof sp);
    static const char *av[3];
    av[0] = "/bin/sh";
    av[1] = "-c";
    av[2] = script;
    sp.argv = av;
    sp.cwd = "/";
    sp.allocate_tty = 0;
    sp.merge_stderr_into_stdout = 1;
    sp.timeout_ms = 900000;

    ish_embed_session_t *sess = NULL;
    int rc = ish_embed_spawn(inst, &sp, &sess);
    if (rc != ISH_OK) {
        printf("PUSH-SPAWN-FAIL rc=%d\n", rc);
        return rc;
    }
    static uint8_t chunk[65536];
    for (int i = 0; i < n; i++) {
        FILE *fp = fopen(host_paths[i], "rb");
        if (!fp) {
            break;
        }
        size_t sent = 0;
        for (;;) {
            size_t got = fread(chunk, 1, sizeof chunk, fp);
            if (got == 0) {
                break;
            }
            if (ish_embed_session_write(sess, chunk, got) != ISH_OK) {
                printf("PUSH-WRITE-FAIL after %zu\n", sent);
                break;
            }
            sent += got;
        }
        fclose(fp);
        printf("PUSH-SENT %zu -> %s\n", sent, guest_paths[i]);
    }
    ish_embed_session_close_stdin(sess);

    for (int i = 0; i < 300; i++) {
        uint8_t *buf = NULL;
        size_t len = 0;
        int kind = 0;
        uint64_t seq = 0;
        int32_t ec = 0, sg = 0;
        rc = ish_embed_session_read(sess, 3000, &buf, &len, &kind, &seq, &ec, &sg);
        if (buf) {
            ish_embed_free(buf);
        }
        if (rc != ISH_OK) {
            break;
        }
        if (kind == 3) {
            printf("PUSH-EXIT exit=%d signal=%d\n", ec, sg);
            break;
        }
    }
    ish_embed_session_close(sess);
    return 0;
}

/* 推一个 tar 进 guest 并在**同一次会话**里解包装配（省 spawn 次数）。
 * script 里必须已经带好 head -c <N> > /tmp/x.tar 这一行，我们把文件字节喂进去。 */
static int push_and_run(ish_embed_instance_t *inst, const char *host_path,
                        const char *script, const char *label) {
    FILE *fp = fopen(host_path, "rb");
    if (!fp) {
        printf("[%s] OPEN-FAIL %s\n", label, host_path);
        return -1;
    }
    fseek(fp, 0, SEEK_END);
    long sz = ftell(fp);
    fseek(fp, 0, SEEK_SET);
    if (sz <= 0) {
        fclose(fp);
        printf("[%s] EMPTY\n", label);
        return -1;
    }

    ish_embed_spawn_opts_t sp;
    memset(&sp, 0, sizeof sp);
    static const char *av[3];
    av[0] = "/bin/sh";
    av[1] = "-c";
    av[2] = script;
    sp.argv = av;
    sp.cwd = "/";
    sp.allocate_tty = 0;
    sp.merge_stderr_into_stdout = 1;
    sp.timeout_ms = 1800000;

    ish_embed_session_t *sess = NULL;
    int rc = ish_embed_spawn(inst, &sp, &sess);
    if (rc != ISH_OK) {
        fclose(fp);
        printf("[%s] SPAWN-FAIL rc=%d\n", label, rc);
        return rc;
    }

    static uint8_t chunk[65536];
    size_t sent = 0;
    for (;;) {
        size_t got = fread(chunk, 1, sizeof chunk, fp);
        if (got == 0) {
            break;
        }
        if (ish_embed_session_write(sess, chunk, got) != ISH_OK) {
            printf("[%s] WRITE-FAIL after %zu\n", label, sent);
            break;
        }
        sent += got;
    }
    fclose(fp);
    printf("[%s] PUSH-SENT %zu bytes\n", label, sent);
    ish_embed_session_close_stdin(sess);

    int status = -1;
    for (int i = 0; i < 600; i++) {
        uint8_t *buf = NULL;
        size_t len = 0;
        int kind = 0;
        uint64_t seq = 0;
        int32_t ec = 0, sg = 0;
        rc = ish_embed_session_read(sess, 3000, &buf, &len, &kind, &seq, &ec, &sg);
        if (rc != ISH_OK) {
            printf("[%s] READ-FAIL rc=%d\n", label, rc);
            break;
        }
        if (kind == 3) {
            printf("[%s] exit=%d signal=%d\n", label, ec, sg);
            status = ec;
            break;
        }
        if (buf && len) {
            fwrite(buf, 1, len, stdout);
            fflush(stdout);
        }
        if (buf) {
            ish_embed_free(buf);
        }
    }
    ish_embed_session_close(sess);
    return status;
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IONBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);
    signal(SIGTRAP, on_crash);
    signal(SIGSEGV, on_crash);
    signal(SIGABRT, on_crash);
    signal(SIGILL, on_crash);
    signal(SIGBUS, on_crash);
    signal(SIGFPE, on_crash);
    signal(SIGALRM, on_alarm);

    const char *root = (argc > 1) ? argv[1] : "fs";
    const char *raw = (argc > 2) ? argv[2] : "oneshot-sh";

    /* 拆 mode@tty */
    char modebuf[128];
    snprintf(modebuf, sizeof modebuf, "%s", raw);
    int use_tty = 0;
    char *at = strchr(modebuf, '@');
    if (at) {
        *at = '\0';
        if (strstr(at + 1, "tty")) {
            use_tty = 1;
        }
    }
    const char *mode = modebuf;
    unsigned wd_sec = 120;   /* 看门狗秒数，下面按模式覆盖 */

    printf("ishsmoke v2: rootfs=%s mode=%s tty=%d bt=%d\n", root, mode, use_tty, HAVE_BT);

    /* 先把 host 的 nodename 打出来（确认它到底多长），再把 guest 名字钉成短串 */
    dump_host_uname();
    uname_hostname_override = "xcpad";
    printf("HOSTNAME-OVERRIDE xcpad\n");

    static const char *av_echo[] = {"/bin/echo", "hi", NULL};
    static const char *av_sh[] = {
        "/bin/sh", "-c",
        "echo SMOKE-OK; uname -a; echo -n 'musl: '; ls /lib/ld-musl-aarch64.so.1 2>/dev/null || echo none",
        NULL
    };
    static const char *av_bb_true[] = {"/bin/busybox", "true", NULL};
    static const char *av_bb_ls[] = {"/bin/busybox", "ls", "/", NULL};
    static const char *av_bb_sh[] = {"/bin/busybox", "sh", "-c", "echo SMOKE-OK", NULL};
    static const char *av_bb_ash_colon[] = {"/bin/busybox", "ash", "-c", ":", NULL};
    static const char *av_bb_sh_exit0[] = {"/bin/busybox", "sh", "-c", "exit 0", NULL};
    static const char *av_bb_sh_i[] = {"/bin/busybox", "sh", "-i", NULL};
    static const char *av_bb_uname[] = {"/bin/busybox", "uname", "-a", NULL};
    /* 真正的门：guest 里能不能编出一个程序、跑起来、花多久（gcc 是确定存在的，tcc 视版本） */
    static const char *av_gcc_hello[] = {
        "/bin/sh", "-c",
        "mkdir -p /tmp/h && "
        "printf '#include <stdio.h>\nint main(void){puts(\"HELLO-FROM-GUEST\");return 0;}\n' > /tmp/h/a.c && "
        "echo '--- src ---'; cat /tmp/h/a.c; "
        "echo '--- gcc ---'; (gcc --version 2>&1 | head -2) || echo 'no gcc'; "
        "echo '--- build ---'; (gcc -O0 -o /tmp/h/a /tmp/h/a.c && echo BUILD-OK) || echo BUILD-FAIL; "
        "echo '--- run ---'; /tmp/h/a || echo RUN-FAIL; "
        "echo '--- tools ---'; ls /usr/bin | grep -E 'gcc|^cc$|clang|ld$' | head -10",
        NULL
    };
    static const char *av_tcc_hello[] = {
        "/bin/sh", "-c",
        "mkdir -p /tmp/h && "
        "printf '#include <stdio.h>\nint main(void){puts(\"HELLO-FROM-GUEST\");return 0;}\n' > /tmp/h/a.c && "
        "echo '--- src ---'; cat /tmp/h/a.c; "
        "echo '--- tcc ---'; (tcc -v 2>&1 | head -2) || echo 'no tcc'; "
        "echo '--- build ---'; (tcc -o /tmp/h/a /tmp/h/a.c && echo BUILD-OK) || echo BUILD-FAIL; "
        "echo '--- run ---'; /tmp/h/a || echo RUN-FAIL",
        NULL
    };
    /* guest 其实有网（apk update 实测通），所以包直接在 guest 里装 */
    static const char *av_apk_install[] = {
        "/bin/sh", "-c",
        "echo '--- apk add ---'; "
        "apk add --no-cache gcc musl-dev make binutils 2>&1 | tail -12; "
        "echo '--- verify ---'; (gcc --version 2>&1 | head -1) || echo 'still no gcc'; "
        "ls -l /usr/bin/gcc /usr/bin/cc 2>&1 | head -3",
        NULL
    };
    /* 装 LLVM 系工具链（Alpine 的包名是 clang17/lld 这套，clang 名字搜不到） */
    static const char *av_clang_install[] = {
        "/bin/sh", "-c",
        "echo '--- apk add clang17 ---'; "
        "apk add --no-cache clang17 clang17-libs clang17-headers lld lld-libs llvm17-libs "
        "libstdc++ libgcc file 2>&1 | tail -8; "
        "echo '--- verify ---'; "
        "ls -l /usr/bin/clang /usr/bin/ld64.lld 2>&1 | head -4; "
        "(clang --version 2>&1 | head -2) || echo 'no clang'",
        NULL
    };
    /* LLVM 能跑吗？能不能直接产 Mach-O 目标文件？ */
    static const char *av_clang_probe[] = {
        "/bin/sh", "-c",
        "mkdir -p /tmp/h && printf 'int main(void){return 0;}\n' > /tmp/h/t.c; "
        "echo '--- clang ---'; (clang --version 2>&1 | head -3) || echo 'no clang'; "
        "echo '--- ld64.lld ---'; (ls -l /usr/bin/ld64.lld 2>&1; ld64.lld --version 2>&1 | head -2) || echo 'no ld64.lld'; "
        "echo '--- ELF object ---'; (clang -c /tmp/h/t.c -o /tmp/h/t.o && file /tmp/h/t.o) || echo 'ELF-OBJ-FAIL'; "
        "echo '--- darwin object ---'; "
        "(clang -target arm64-apple-ios16.0 -c /tmp/h/t.c -o /tmp/h/tm.o && file /tmp/h/tm.o && ls -l /tmp/h/tm.o) "
        "|| echo 'MACHO-OBJ-FAIL'; "
        "echo '--- gcc cc1 ---'; gcc -print-prog-name=cc1; ls /usr/libexec/gcc 2>&1 | head -3",
        NULL
    };
    /* 把 iOS SDK 存根 + ldid 拉进 guest（guest 能联网，用 apk 装 curl 走 TLS） */
    static const char *av_ios_install[] = {
        "/bin/sh", "-c",
        "apk add --no-cache curl xz tar >/dev/null 2>&1; "
        "echo '--- sdk ---'; "
        "curl -sSL -o /tmp/sdk.tar.xz 'https://github.com/theos/sdks/releases/download/master-146e41f/iPhoneOS16.5.sdk.tar.xz' && ls -l /tmp/sdk.tar.xz; "
        "mkdir -p /opt/sdk; "
        "tar -xJf /tmp/sdk.tar.xz -C /opt/sdk 2>&1 | tail -2; "
        "ls -d /opt/sdk/*.sdk 2>&1 | head -2; "
        "echo '--- ldid ---'; "
        "curl -sSL -o /opt/ldid 'https://github.com/ProcursusTeam/ldid/releases/download/v2.1.5-procursus8/ldid_linux_aarch64' && chmod +x /opt/ldid && ls -l /opt/ldid; "
        "/opt/ldid 2>&1 | head -3",
        NULL
    };
    /* 真正的一道门：链接出 Mach-O 可执行文件并签名 */
    static const char *av_ios_build[] = {
        "/bin/sh", "-c",
        "mkdir -p /tmp/h; "
        "printf '#include <stdio.h>\nint main(void){puts(\"IOS-HELLO\");return 0;}\n' > /tmp/h/hello.c; "
        "echo '--- 环境诊断 ---'; "
        "readlink /proc/self/exe 2>&1; "
        "ls -l /usr/lib/llvm17/bin/clang 2>&1; "
        "ls -d /usr/lib/llvm17/lib/clang/* 2>&1; "
        "C=/usr/lib/llvm17/bin/clang; "
        "T='-target arm64-apple-ios16.0 -isysroot /opt/sdk/iPhoneOS16.5.sdk -O0'; "
        "echo '--- v1 全路径驱动 ---'; "
        "$C $T --ld-path=/usr/bin/ld64.lld /tmp/h/hello.c -o /tmp/h/hello 2>&1 | tail -6; "
        "[ -f /tmp/h/hello ] && echo V1-OK; "
        "echo '--- v2 全路径+resource-dir ---'; "
        "$C $T -resource-dir /usr/lib/llvm17/lib/clang/17 --ld-path=/usr/bin/ld64.lld "
        "/tmp/h/hello.c -o /tmp/h/hello 2>&1 | tail -8; "
        "[ -f /tmp/h/hello ] && echo V2-OK; "
        "echo '--- v3 -mlinker-version=820 ---'; "
        "$C $T -mlinker-version=820 --ld-path=/usr/bin/ld64.lld "
        "/tmp/h/hello.c -o /tmp/h/hello 2>&1 | tail -10; "
        "[ -f /tmp/h/hello ] && echo V3-OK; "
        "echo '--- v4 驱动命令行（-### ） ---'; "
        "$C $T -mlinker-version=820 --ld-path=/usr/bin/ld64.lld "
        "/tmp/h/hello.c -o /tmp/h/hello -### 2>&1 | tail -3; "
        "echo '--- file ---'; ls -l /tmp/h/hello 2>&1; file /tmp/h/hello 2>&1; "
        "echo '--- sign ---'; "
        "((/opt/ldid -S /tmp/h/hello && echo SIGN-OK) || echo SIGN-FAIL); "
        "echo '--- verify ---'; /opt/ldid -e /tmp/h/hello 2>&1 | head -3; "
        "sha256sum /tmp/h/hello 2>&1",
        NULL
    };
    /* 干净计时：一套能跑通的命令，量「编一个 iOS 可执行要多久」 */
    static const char *av_ios_bench[] = {
        "/bin/sh", "-c",
        "mkdir -p /tmp/h; "
        "printf '#include <stdio.h>\nint main(void){puts(\"IOS-HELLO\");return 0;}\n' > /tmp/h/hello.c; "
        "C=/usr/lib/llvm17/bin/clang; "
        "FLAGS='-target arm64-apple-ios16.0 -isysroot /opt/sdk/iPhoneOS16.5.sdk "
        "-mlinker-version=820 --ld-path=/usr/bin/ld64.lld -O0'; "
        "echo '--- 小文件 (3 行) ---'; "
        "time $C $FLAGS /tmp/h/hello.c -o /tmp/h/hello; "
        "file /tmp/h/hello; /opt/ldid -S /tmp/h/hello && echo SIGN-OK; "
        "echo '--- 大文件 (200 个函数) ---'; "
        ": > /tmp/h/big.c; i=0; "
        "while [ $i -lt 200 ]; do echo \"int f$i(int x){return x*$i+1;}\" >> /tmp/h/big.c; i=$((i+1)); done; "
        "echo 'int main(void){return f0(1);}' >> /tmp/h/big.c; "
        "wc -l /tmp/h/big.c; "
        "time $C $FLAGS /tmp/h/big.c -o /tmp/h/big; "
        "ls -l /tmp/h/big; file /tmp/h/big",
        NULL
    };
    static const char *av_net_check[] = {
        "/bin/sh", "-c",
        "echo '--- resolv.conf ---'; (cat /etc/resolv.conf 2>&1 | head -4) || echo 'no resolv.conf'; "
        "echo '--- apk update ---'; (apk update 2>&1 | head -8) || echo 'apk update FAIL'",
        NULL
    };
    static const char *av_guest_probe[] = {
        "/bin/sh", "-c",
        "echo '--- /usr/bin ---'; ls /usr/bin | head -8; "
        "echo '--- apk ---'; (apk --version 2>&1 | head -3) || echo 'no apk'; "
        "echo '--- cc ---'; (cc --version 2>&1 | head -2) || echo 'no cc'; "
        "echo '--- lib ---'; ls /lib | head -8; "
        "echo '--- etc/os-release ---'; (cat /etc/os-release 2>&1 | head -4) || echo 'no os-release'",
        NULL
    };

    const char *const *cmd_argv = av_sh;
    uint32_t timeout_ms = 30000;
    if (!strcmp(mode, "oneshot-echo")) {
        cmd_argv = av_echo;
    } else if (!strcmp(mode, "busybox-true")) {
        cmd_argv = av_bb_true;
    } else if (!strcmp(mode, "busybox-ls")) {
        cmd_argv = av_bb_ls;
    } else if (!strcmp(mode, "busybox-sh")) {
        cmd_argv = av_bb_sh;
    } else if (!strcmp(mode, "busybox-ash-colon")) {
        cmd_argv = av_bb_ash_colon;
    } else if (!strcmp(mode, "busybox-sh-exit0")) {
        cmd_argv = av_bb_sh_exit0;
    } else if (!strcmp(mode, "busybox-uname")) {
        cmd_argv = av_bb_uname;
    } else if (!strcmp(mode, "guest-probe")) {
        cmd_argv = av_guest_probe;
    } else if (!strcmp(mode, "gcc-hello")) {
        cmd_argv = av_gcc_hello;
        timeout_ms = 90000;
    } else if (!strcmp(mode, "tcc-hello")) {
        cmd_argv = av_tcc_hello;
    } else if (!strcmp(mode, "apk-install")) {
        cmd_argv = av_apk_install;
        wd_sec = 600;
        timeout_ms = 540000;
    } else if (!strcmp(mode, "clang-install")) {
        cmd_argv = av_clang_install;
        wd_sec = 900;
        timeout_ms = 840000;
    } else if (!strcmp(mode, "clang-probe")) {
        cmd_argv = av_clang_probe;
    } else if (!strcmp(mode, "ios-install")) {
        cmd_argv = av_ios_install;
        wd_sec = 900;
        timeout_ms = 840000;
    } else if (!strcmp(mode, "ios-bench")) {
        cmd_argv = av_ios_bench;
        wd_sec = 600;
        timeout_ms = 540000;
    } else if (!strcmp(mode, "ios-build")) {
        cmd_argv = av_ios_build;
        wd_sec = 600;
        timeout_ms = 540000;
    } else if (!strcmp(mode, "provision-apk") || !strcmp(mode, "provision-push") ||
               !strcmp(mode, "provision-finalize") || !strcmp(mode, "provision-theos") ||
               !strcmp(mode, "check-provision")) {
        wd_sec = 1800;      /* 装 400MB 工具链很慢，看门狗放宽 */
        timeout_ms = 1500000;
    } else if (!strcmp(mode, "net-check")) {
        cmd_argv = av_net_check;
        timeout_ms = 40000;
    } else if (!strcmp(mode, "busybox-sh-i")) {
        cmd_argv = av_bb_sh_i;
        timeout_ms = 8000;   /* -i 会一直读 stdin，只关心它是「炸」还是「等」 */
    } else if (!strcmp(mode, "oneshot-sh")) {
        cmd_argv = av_sh;
    }

    /* 每个模式的硬上限不一样：装包要几分钟，普通命令几十秒足够 */
    printf("WATCHDOG %us\n", wd_sec);
    alarm(wd_sec);

    int is_stream = !strcmp(mode, "stream-sh");

    ish_embed_boot_opts_t boot;
    memset(&boot, 0, sizeof(boot));
    boot.rootfs_path = root;
    boot.workdir = "/";
    boot.supervisor_guest_path = NULL;   /* 用内核默认，别自己猜路径 */
    boot.kernel_log_fd = 2;
    boot.reserved_flags = 0;

    ish_embed_instance_t *inst = NULL;
    double tm_boot0 = now_ms();
    double tm_run0 = 0;
    step("boot");
    int rc = ish_embed_boot(&boot, &inst);
    if (rc != ISH_OK) {
        printf("BOOT-FAIL rc=%d (%s)\n", rc, ish_embed_strerror(rc));
        printf("MFMT|mode=%s|tty=%d|rc=%d|exit=-1|sig=0|to=0|ok=0\n", mode, use_tty, rc);
        return 10;
    }
    double tm_boot1 = now_ms();
    printf("BOOT-OK\n");
    printf("TIME boot_ms=%.0f\n", tm_boot1 - tm_boot0);

    /* 打包用第一步：在 guest 里 apk 装工具链（单独一个进程，只开 1 次会话）。
     为什么拆两个进程：同一个进程连开 3 次会话后，再 spawn 会在 build_spawn_payload 里 SIGSEGV。 */
    if (!strcmp(mode, "provision-apk")) {
        int bad = run_script(inst,
            "apk add --no-cache clang17 clang17-libs clang17-headers lld lld-libs llvm17-libs "
            "2>&1 | tail -4; apk cache clean 2>/dev/null; echo BATCH-1-DONE; "
            "apk add --no-cache make binutils zip xz perl 2>&1 | tail -4; "
            "apk cache clean 2>/dev/null; echo BATCH-2-DONE",
            "apk", 1500000);
        printf("MFMT|mode=%s|tty=0|rc=%d|exit=%d|sig=0|to=0|ok=%d\n",
               mode, bad, bad ? 1 : 0, bad ? 0 : 1);
        printf(bad ? "SMOKE-FAIL\n" : "SMOKE-PASS\n");
        ish_embed_shutdown(inst, 3000);
        return bad ? 12 : 0;
    }

    /* 打包用第二步：只推 SDK / ldid 进去（1 次会话）。
     拆这么细是因为：fakefs 装到 400MB 之后，同一个进程第二次 spawn 就可能在
     build_spawn_payload 里 SIGSEGV，所以每个进程只干一次 spawn。 */
    if (!strcmp(mode, "provision-push")) {
        const char *sdk_path = (argc > 3) ? argv[3] : NULL;
        const char *ldid_path = (argc > 4) ? argv[4] : NULL;
        printf("PROVISION-PUSH sdk=%s ldid=%s\n", sdk_path ? sdk_path : "(null)",
               ldid_path ? ldid_path : "(null)");
        if (!sdk_path || !ldid_path) {
            printf("MFMT|mode=%s|tty=0|rc=-1|exit=-1|sig=0|to=1|ok=0\n", mode);
            ish_embed_shutdown(inst, 1000);
            return 13;
        }
        const char *hosts[2] = { sdk_path, ldid_path };
        const char *guests[2] = { "/tmp/sdk.tar.xz", "/tmp/ldid" };
        int bad = push_files(inst, hosts, guests, 2);
        printf("MFMT|mode=%s|tty=0|rc=%d|exit=%d|sig=0|to=0|ok=%d\n",
               mode, bad, bad ? 1 : 0, bad ? 0 : 1);
        printf(bad ? "SMOKE-FAIL\n" : "SMOKE-PASS\n");
        ish_embed_shutdown(inst, 3000);
        return bad ? 12 : 0;
    }

    /* 打包用第三步：解 SDK、装 ldid、写 clang 包装脚本、打标记（1 次会话） */
    if (!strcmp(mode, "provision-finalize")) {
        int bad = run_script(inst,
            "set -e; "
            "mkdir -p /opt/sdk /opt/xcpad/bin /usr/local/bin; "
            "tar -xJf /tmp/sdk.tar.xz -C /opt/sdk; "
            "ls -d /opt/sdk/*.sdk; "
            /* ldid 是二进制，宿主推过来有可能坏（这次就推成了前导全零）。
             * 先验 ELF 魔数，不对就在 guest 里自己下一份——apk 的 TLS 是好的。 */
            "MAGIC=$(head -c 4 /tmp/ldid 2>/dev/null | od -An -tx1 | tr -d ' \\n'); "
            "echo \"ldid magic=$MAGIC size=$(wc -c < /tmp/ldid)\"; "
            "if [ \"$MAGIC\" != \"7f454c46\" ]; then "
            "  echo 'LDID-BAD-PUSH，改用 guest 内下载'; "
            "  apk add --no-cache curl >/dev/null 2>&1 || true; "
            "  curl -fsSL -o /tmp/ldid "
            "https://github.com/ProcursusTeam/ldid/releases/download/v2.1.5-procursus8/ldid_linux_aarch64 "
            "|| echo 'LDID-DOWNLOAD-FAIL'; "
            "  MAGIC=$(head -c 4 /tmp/ldid 2>/dev/null | od -An -tx1 | tr -d ' \\n'); "
            "  echo \"ldid magic(after)=$MAGIC size=$(wc -c < /tmp/ldid)\"; "
            "fi; "
            "cp -f /tmp/ldid /usr/local/bin/ldid; chmod 755 /usr/local/bin/ldid; "
            /* 注意：Procursus ldid 的 -v 是「verbose 某个文件」，裸跑会非零退出，
             * 所以自检要「无参数跑一次、看 banner」。 */
            "if /usr/local/bin/ldid 2>&1 | grep -q 'Link Identity Editor'; then echo LDID-OK; else echo LDID-STILL-BROKEN; fi; "
            "printf '#!/bin/sh\\nexec /usr/lib/llvm17/bin/clang -fuse-ld=lld "
            "--ld-path=/usr/bin/ld64.lld \"$@\"\\n' > /opt/xcpad/bin/clang; "
            "chmod 755 /opt/xcpad/bin/clang; "
            "cp -f /opt/xcpad/bin/clang /opt/xcpad/bin/clang++; "
            "rm -f /tmp/sdk.tar.xz /tmp/ldid; "
            "touch /opt/.xcpad-ready; "
            "echo PROVISION-OK; "
            "/opt/xcpad/bin/clang --version | head -2",
            "finalize", 900000);
        printf("MFMT|mode=%s|tty=0|rc=%d|exit=%d|sig=0|to=0|ok=%d\n",
               mode, bad, bad ? 1 : 0, bad ? 0 : 1);
        printf(bad ? "SMOKE-FAIL\n" : "SMOKE-PASS\n");
        ish_embed_shutdown(inst, 3000);
        return bad ? 12 : 0;
    }

    /* 打包用第四步：把 Theos 推进 /opt/theos，并装配 SDK 软链 / toolchain 包装脚本
       （一次会话内完成：head -c 收 tar → 解包 → 装配，不额外 spawn） */
    if (!strcmp(mode, "provision-theos")) {
        const char *theos_tar = (argc > 3) ? argv[3] : NULL;
        if (!theos_tar) {
            printf("MFMT|mode=%s|tty=0|rc=-1|exit=-1|sig=0|to=1|ok=0\n", mode);
            ish_embed_shutdown(inst, 1000);
            return 13;
        }
        FILE *fp = fopen(theos_tar, "rb");
        if (!fp) {
            printf("NO-TAR %s\n", theos_tar);
            printf("MFMT|mode=%s|tty=0|rc=-1|exit=-1|sig=0|to=0|ok=0\n", mode);
            ish_embed_shutdown(inst, 1000);
            return 13;
        }
        fseek(fp, 0, SEEK_END);
        long tar_sz = ftell(fp);
        fclose(fp);
        if (tar_sz <= 0) {
            printf("EMPTY-TAR\n");
            printf("MFMT|mode=%s|tty=0|rc=-1|exit=-1|sig=0|to=0|ok=0\n", mode);
            ish_embed_shutdown(inst, 1000);
            return 13;
        }

        char script[4096];
        snprintf(script, sizeof script,
            "set -e; mkdir -p /opt /tmp /var/mobile /usr/share/SDKs; "
            "head -c %ld > /tmp/theos.tar; "
            "echo '[theos] 解包…'; "
            "tar -xf /tmp/theos.tar -C /opt; "
            "test -d /opt/theos || { echo NO-THEOS-DIR; exit 1; }; "
            "mkdir -p /opt/theos/sdks /opt/theos/toolchain/linux/iphone/bin; "
            /* 工程的脚本会按自己期望的版本号找 SDK（16.4/17.0/…），一律指到同一个
             * iPhoneOS16.5.sdk。注意 16.5 自己是真目录，不能进这个循环，
             * 否则 ln -sfn 会在真目录里再建一个同名链接。 */
            "for v in 15.6 16.0 16.4 17.0 17.5 18.0; do "
            "ln -sfn /opt/sdk/iPhoneOS16.5.sdk /opt/sdk/iPhoneOS$v.sdk; "
            "ln -sfn /opt/sdk/iPhoneOS16.5.sdk /opt/theos/sdks/iPhoneOS$v.sdk; "
            "done; "
            "ln -sfn /opt/sdk/iPhoneOS16.5.sdk /opt/theos/sdks/iPhoneOS16.5.sdk; "
            /* 越狱侧习惯的路径也备一份，脚本里写死 /usr/share/SDKs 的也能过 */
            "ln -sfn /opt/sdk/iPhoneOS16.5.sdk /usr/share/SDKs/iPhoneOS.sdk; "
            "ln -sfn /opt/theos /var/mobile/theos; "
            "printf '#!/bin/sh\\nexec /usr/lib/llvm17/bin/clang -fuse-ld=lld "
            "--ld-path=/usr/bin/ld64.lld \"$@\"\\n' > /opt/theos/toolchain/linux/iphone/bin/clang; "
            "cp -f /opt/theos/toolchain/linux/iphone/bin/clang "
            "/opt/theos/toolchain/linux/iphone/bin/clang++; "
            "chmod 755 /opt/theos/toolchain/linux/iphone/bin/clang*; "
            "rm -f /tmp/theos.tar; "
            "echo THEOS-OK; "
            "ls -d /opt/theos/makefiles /opt/theos/sdks/*.sdk 2>&1 | head -4",
            (long)tar_sz);

        int st = push_and_run(inst, theos_tar, script, "theos");
        printf("MFMT|mode=%s|tty=0|rc=%d|exit=%d|sig=0|to=0|ok=%d\n",
               mode, st, st, st == 0 ? 1 : 0);
        printf(st == 0 ? "SMOKE-PASS\n" : "SMOKE-FAIL\n");
        ish_embed_shutdown(inst, 3000);
        return st == 0 ? 0 : 12;
    }

    if (!strcmp(mode, "check-provision")) {
        int rc2 = run_script(inst,
            "ls -l /opt/.xcpad-ready /opt/xcpad/bin/clang /usr/local/bin/ldid; "
            "/opt/xcpad/bin/clang --version 2>&1 | head -2; "
            "/usr/local/bin/ldid 2>&1 | head -3; "
            "/usr/local/bin/ldid 2>&1 | grep -q 'Link Identity Editor' || { echo 'LDID-BROKEN-IN-IMAGE'; exit 9; }; "
            "ls -d /opt/sdk/*.sdk /opt/theos/makefiles "
            "/opt/theos/toolchain/linux/iphone/bin/clang 2>&1",
            "check", 180000);
        printf("MFMT|mode=%s|tty=0|rc=%d|exit=%d|sig=0|to=0|ok=%d\n",
               mode, rc2, rc2 ? 1 : 0, rc2 ? 0 : 1);
        printf(rc2 ? "SMOKE-FAIL\n" : "SMOKE-PASS\n");
        ish_embed_shutdown(inst, 2000);
        return rc2 ? 12 : 0;
    }

    /* 专用通道：宿主把 SDK + ldid 推进 guest（App 侧走的是同一条路） */
    if (!strcmp(mode, "ios-install-host")) {
        const char *sdk_path = (argc > 3) ? argv[3] : NULL;
        const char *ldid_path = (argc > 4) ? argv[4] : NULL;
        printf("HOSTPUSH sdk=%s ldid=%s\n", sdk_path ? sdk_path : "(null)",
               ldid_path ? ldid_path : "(null)");
        if (!sdk_path || !ldid_path) {
            printf("MFMT|mode=%s|tty=0|rc=-1|exit=-1|sig=0|to=1|ok=0\n", mode);
            ish_embed_shutdown(inst, 1000);
            return 13;
        }
        double tp0 = now_ms();
        push_file(inst, sdk_path, "mkdir -p /opt && cat > /tmp/sdk.tar.xz");
        push_file(inst, ldid_path, "mkdir -p /opt && cat > /opt/ldid && chmod +x /opt/ldid");
        printf("TIME push_ms=%.0f\n", now_ms() - tp0);

        static const char *av_x[] = {
            "/bin/sh", "-c",
            "echo '--- extract ---'; mkdir -p /opt/sdk; "
            "tar -xJf /tmp/sdk.tar.xz -C /opt/sdk 2>&1 | tail -3; "
            "ls -d /opt/sdk/*.sdk 2>&1 | head -2; "
            "du -sh /opt/sdk 2>/dev/null | head -1; "
            "echo '--- ldid ---'; /opt/ldid 2>&1 | head -3",
            NULL
        };
        ish_embed_spawn_opts_t sp2;
        memset(&sp2, 0, sizeof sp2);
        sp2.argv = av_x;
        sp2.cwd = "/";
        sp2.allocate_tty = 0;
        sp2.merge_stderr_into_stdout = 1;
        sp2.timeout_ms = 600000;
        ish_embed_oneshot_result_t res2;
        memset(&res2, 0, sizeof res2);
        double tx0 = now_ms();
        int rcx = ish_embed_run_oneshot(inst, &sp2, &res2);
        printf("TIME extract_ms=%.0f\n", now_ms() - tx0);
        int okx = 0;
        if (rcx == ISH_OK) {
            show("stdout", res2.stdout_buf, res2.stdout_len);
            show("stderr", res2.stderr_buf, res2.stderr_len);
            printf("oneshot: exit=%d signal=%d timeout=%d\n",
                   res2.exit_code, res2.signal, res2.timed_out);
            okx = (res2.exit_code == 0 && res2.signal == 0);
            if (res2.stdout_buf) {
                ish_embed_free(res2.stdout_buf);
            }
            if (res2.stderr_buf) {
                ish_embed_free(res2.stderr_buf);
            }
        } else {
            printf("EXTRACT-FAIL rc=%d (%s)\n", rcx, ish_embed_strerror(rcx));
        }
        ish_embed_shutdown(inst, 3000);
        printf("MFMT|mode=%s|tty=0|rc=%d|exit=%d|sig=0|to=0|ok=%d\n", mode, rcx, okx, okx);
        printf(okx ? "SMOKE-PASS\n" : "SMOKE-FAIL\n");
        return okx ? 0 : 12;
    }

    ish_embed_spawn_opts_t sp;
    memset(&sp, 0, sizeof(sp));
    sp.argv = cmd_argv;
    sp.cwd = "/";
    sp.envp = NULL;
    sp.allocate_tty = use_tty;
    sp.merge_stderr_into_stdout = 1;
    sp.timeout_ms = timeout_ms;
    sp.chroot_path = NULL;
    if (use_tty) {
        sp.init_rows = 40;
        sp.init_cols = 120;
    }

    if (is_stream) {
        ish_embed_session_t *sess = NULL;
        tm_run0 = now_ms();
        step("spawn");
        rc = ish_embed_spawn(inst, &sp, &sess);
        if (rc != ISH_OK) {
            printf("SPAWN-FAIL rc=%d (%s)\n", rc, ish_embed_strerror(rc));
            printf("MFMT|mode=%s|tty=%d|rc=%d|exit=-1|sig=0|to=0|ok=0\n", mode, use_tty, rc);
            ish_embed_shutdown(inst, 1000);
            return 11;
        }
        int exited = 0, code = -1, sig = 0;
        step("session_read");
        for (int i = 0; i < 60 && !exited; i++) {
            uint8_t *buf = NULL;
            size_t len = 0;
            int kind = 0;
            uint64_t seq = 0;
            int32_t ec = 0, sg = 0;
            rc = ish_embed_session_read(sess, 1000, &buf, &len, &kind, &seq, &ec, &sg);
            if (rc != ISH_OK) {
                printf("READ-FAIL rc=%d (%s)\n", rc, ish_embed_strerror(rc));
                break;
            }
            if (kind == 3) {
                exited = 1;
                code = ec;
                sig = sg;
            } else if (buf && len) {
                fwrite(buf, 1, len, stdout);
                fflush(stdout);
            }
            if (buf) {
                ish_embed_free(buf);
            }
        }
        step("session_close");
        ish_embed_session_close(sess);
        step("shutdown");
        ish_embed_shutdown(inst, 2000);
        int ok = (exited && code == 0 && sig == 0);
        printf("TIME run_ms=%.0f\n", now_ms() - tm_run0);
        printf("stream: exited=%d exit=%d signal=%d\n", exited, code, sig);
        printf("MFMT|mode=%s|tty=%d|rc=0|exit=%d|sig=%d|to=%d|ok=%d\n",
               mode, use_tty, code, sig, exited ? 0 : 1, ok);
        printf(ok ? "SMOKE-PASS\n" : "SMOKE-FAIL\n");
        return ok ? 0 : 12;
    }

    ish_embed_oneshot_result_t res;
    memset(&res, 0, sizeof(res));
    tm_run0 = now_ms();
    step("run_oneshot");
    rc = ish_embed_run_oneshot(inst, &sp, &res);
    if (rc != ISH_OK) {
        printf("ONESHOT-FAIL rc=%d (%s)\n", rc, ish_embed_strerror(rc));
        printf("MFMT|mode=%s|tty=%d|rc=%d|exit=-1|sig=0|to=0|ok=0\n", mode, use_tty, rc);
        ish_embed_shutdown(inst, 1000);
        return 11;
    }
    step("show");
    show("stdout", res.stdout_buf, res.stdout_len);
    show("stderr", res.stderr_buf, res.stderr_len);
    printf("TIME run_ms=%.0f\n", now_ms() - tm_run0);
    printf("oneshot: exit=%d signal=%d timeout=%d\n", res.exit_code, res.signal, res.timed_out);

    int ok = (res.exit_code == 0 && res.signal == 0);
    if (res.stdout_buf) {
        ish_embed_free(res.stdout_buf);
    }
    if (res.stderr_buf) {
        ish_embed_free(res.stderr_buf);
    }
    step("shutdown");
    ish_embed_shutdown(inst, 2000);
    printf("MFMT|mode=%s|tty=%d|rc=0|exit=%d|sig=%d|to=%d|ok=%d\n",
           mode, use_tty, res.exit_code, res.signal, res.timed_out, ok);
    printf(ok ? "SMOKE-PASS\n" : "SMOKE-FAIL\n");
    return ok ? 0 : 12;
}
