/* iSH 内核接入探针（XCPad 路线 B 的第一道门）
 *
 * 用法：
 *   ishsmoke <fakefs 根目录> oneshot-echo   # /bin/echo hi，run_oneshot
 *   ishsmoke <fakefs 根目录> oneshot-sh     # /bin/sh -c "echo SMOKE-OK; uname -a"，run_oneshot
 *   ishsmoke <fakefs 根目录> stream-sh      # 同上，但走 spawn + session_read 流式
 *
 * 全部不缓冲、每步先打一行，崩溃时能看出卡在哪。
 * 编译见 .github/workflows/ish-smoke.yml。
 */

#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#include "ishembed.h"

static const char *g_step = "start";

static void on_crash(int sig) {
    char buf[256];
    snprintf(buf, sizeof(buf), "\nISH-SMOKE 崩了：signal %d，最后一步=%s\n", sig, g_step);
    write(2, buf, strlen(buf));
    _exit(70 + (sig & 0x3f));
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

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IONBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);
    signal(SIGTRAP, on_crash);
    signal(SIGSEGV, on_crash);
    signal(SIGABRT, on_crash);
    signal(SIGILL, on_crash);
    signal(SIGBUS, on_crash);

    const char *root = (argc > 1) ? argv[1] : "fs";
    const char *mode = (argc > 2) ? argv[2] : "oneshot-sh";
    printf("ishsmoke: rootfs=%s mode=%s\n", root, mode);

    ish_embed_boot_opts_t boot;
    memset(&boot, 0, sizeof(boot));
    boot.rootfs_path = root;
    boot.workdir = "/";
    boot.supervisor_guest_path = NULL;   /* 用内核默认，别自己猜路径 */
    boot.kernel_log_fd = 2;
    boot.reserved_flags = 0;

    ish_embed_instance_t *inst = NULL;
    step("boot");
    int rc = ish_embed_boot(&boot, &inst);
    if (rc != ISH_OK) {
        printf("BOOT-FAIL rc=%d (%s)\n", rc, ish_embed_strerror(rc));
        return 10;
    }
    printf("BOOT-OK\n");

    static const char *av_echo[] = {"/bin/echo", "hi", NULL};
    static const char *av_sh[] = {
        "/bin/sh", "-c",
        "echo SMOKE-OK; uname -a; echo -n 'musl: '; ls /lib/ld-musl-aarch64.so.1 2>/dev/null || echo none",
        NULL
    };
    static const char *av_bb_true[] = {"/bin/busybox", "true", NULL};
    static const char *av_bb_ls[] = {"/bin/busybox", "ls", "/", NULL};
    static const char *av_bb_sh[] = {"/bin/busybox", "sh", "-c", "echo SMOKE-OK", NULL};

    const char *const *cmd_argv;
    if (!strcmp(mode, "oneshot-echo")) {
        cmd_argv = av_echo;
    } else if (!strcmp(mode, "busybox-true")) {
        cmd_argv = av_bb_true;
    } else if (!strcmp(mode, "busybox-ls")) {
        cmd_argv = av_bb_ls;
    } else if (!strcmp(mode, "busybox-sh")) {
        cmd_argv = av_bb_sh;
    } else {
        cmd_argv = av_sh;
    }

    ish_embed_spawn_opts_t sp;
    memset(&sp, 0, sizeof(sp));
    sp.argv = cmd_argv;
    sp.cwd = "/";
    sp.envp = NULL;
    sp.allocate_tty = 0;
    sp.merge_stderr_into_stdout = 1;
    sp.timeout_ms = 120000;
    sp.chroot_path = NULL;

    if (strcmp(mode, "stream-sh") == 0) {
        ish_embed_session_t *sess = NULL;
        step("spawn");
        rc = ish_embed_spawn(inst, &sp, &sess);
        if (rc != ISH_OK) {
            printf("SPAWN-FAIL rc=%d (%s)\n", rc, ish_embed_strerror(rc));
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
            rc = ish_embed_session_read(sess, 1000, &buf, &len, &kind, &seq,
                                        &ec, &sg);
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
        ish_embed_session_close(sess);
        step("shutdown");
        ish_embed_shutdown(inst, 2000);
        printf("stream: exited=%d exit=%d signal=%d\n", exited, code, sig);
        printf(exited && code == 0 ? "SMOKE-PASS\n" : "SMOKE-FAIL\n");
        return (exited && code == 0) ? 0 : 12;
    }

    ish_embed_oneshot_result_t res;
    memset(&res, 0, sizeof(res));
    step("run_oneshot");
    rc = ish_embed_run_oneshot(inst, &sp, &res);
    if (rc != ISH_OK) {
        printf("ONESHOT-FAIL rc=%d (%s)\n", rc, ish_embed_strerror(rc));
        ish_embed_shutdown(inst, 1000);
        return 11;
    }
    show("stdout", res.stdout_buf, res.stdout_len);
    show("stderr", res.stderr_buf, res.stderr_len);
    printf("oneshot: exit=%d signal=%d timeout=%d\n", res.exit_code, res.signal, res.timed_out);

    /* 只看退出状态：哪个 applet 能正常退，就说明它那套 syscall 走通了 */
    int ok = (res.exit_code == 0 && res.signal == 0);
    if (res.stdout_buf) {
        ish_embed_free(res.stdout_buf);
    }
    if (res.stderr_buf) {
        ish_embed_free(res.stderr_buf);
    }
    step("shutdown");
    ish_embed_shutdown(inst, 2000);
    printf(ok && res.exit_code == 0 ? "SMOKE-PASS\n" : "SMOKE-FAIL\n");
    return (ok && res.exit_code == 0) ? 0 : 12;
}
