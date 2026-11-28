/* iSH 内核接入探针（XCPad 路线 B 的第一道门）
 *
 * 只做一件事：在这台机器的进程里 boot 一次 fakefs，跑一条命令，把输出打出来。
 * 能跑通 = 沙盒 App 里“进程内启动 Linux”成立，路线 B 才有下一步；
 * 跑不通 = 别再往上堆 rootfs / Theos，先查 boot。
 *
 * 编译（simulator 切片，CI 用）：
 *   clang -target arm64-apple-ios16.0-simulator -isysroot $SDK \
 *         -I tools/ishsmoke tools/ishsmoke/ishsmoke.c \
 *         $XC/libIshKernel.xcframework/ios-arm64-simulator/libIshKernel.a \
 *         -lsqlite3 -o ishsmoke
 * 设备切片同理，把目录换成 ios-arm64、target 去掉 -simulator。
 *
 * 用法：ishsmoke <fakefs 根目录>        # 这个目录下要有 data/ 和 meta.db
 */

#include <stdio.h>
#include <string.h>

#include "ishembed.h"

static void dump(const char *tag, const uint8_t *buf, size_t len) {
    if (!buf || !len) {
        return;
    }
    printf("---- %s (%zu bytes) ----\n", tag, len);
    fwrite(buf, 1, len, stdout);
    if (buf[len - 1] != '\n') {
        printf("\n");
    }
}

int main(int argc, char **argv) {
    const char *root = (argc > 1) ? argv[1] : "fs";
    printf("ishsmoke: rootfs=%s\n", root);

    ish_embed_boot_opts_t boot;
    memset(&boot, 0, sizeof(boot));
    boot.rootfs_path = root;
    boot.workdir = "/";
    boot.supervisor_guest_path = "/sbin/ishsv";
    boot.kernel_log_fd = -1;
    boot.reserved_flags = 0;

    ish_embed_instance_t *inst = NULL;
    int rc = ish_embed_boot(&boot, &inst);
    if (rc != ISH_OK) {
        printf("BOOT-FAIL rc=%d (%s)\n", rc, ish_embed_strerror(rc));
        return 10;
    }
    printf("BOOT-OK\n");

    const char *av[] = {
        "/bin/sh", "-c",
        "echo SMOKE-OK; uname -a; echo -n 'musl: '; ls /lib/ld-musl-aarch64.so.1 2>/dev/null || echo none; "
        "busybox 2>/dev/null | head -1; cat /etc/alpine-release 2>/dev/null",
        NULL
    };
    ish_embed_spawn_opts_t sp;
    memset(&sp, 0, sizeof(sp));
    sp.argv = av;
    sp.cwd = "/";
    sp.envp = NULL;
    sp.allocate_tty = 0;
    sp.merge_stderr_into_stdout = 1;
    sp.timeout_ms = 120000;
    sp.chroot_path = NULL;

    ish_embed_oneshot_result_t res;
    memset(&res, 0, sizeof(res));
    rc = ish_embed_run_oneshot(inst, &sp, &res);
    if (rc != ISH_OK) {
        printf("SPAWN-FAIL rc=%d (%s)\n", rc, ish_embed_strerror(rc));
        ish_embed_shutdown(inst, 1000);
        return 11;
    }

    dump("stdout", res.stdout_buf, res.stdout_len);
    dump("stderr", res.stderr_buf, res.stderr_len);
    printf("exit=%d signal=%d timeout=%d\n", res.exit_code, res.signal, res.timed_out);

    int saw_ok = (res.stdout_len > 0 && res.stdout_buf != NULL &&
                  strstr((const char *)res.stdout_buf, "SMOKE-OK") != NULL);
    if (res.stdout_buf) {
        ish_embed_free(res.stdout_buf);
    }
    if (res.stderr_buf) {
        ish_embed_free(res.stderr_buf);
    }

    ish_embed_shutdown(inst, 2000);

    if (res.exit_code != 0) {
        printf("SMOKE-FAIL exit=%d\n", res.exit_code);
        return 12;
    }
    if (!saw_ok) {
        printf("SMOKE-FAIL 没看到 SMOKE-OK\n");
        return 13;
    }
    printf("SMOKE-PASS\n");
    return 0;
}
