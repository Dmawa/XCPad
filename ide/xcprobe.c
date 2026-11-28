#include <stdio.h>
int main(void) {
    /* 能被 App posix_spawn 起来就说明：包里带的二进制可以执行。
       这一条决定"把 clang/ldid/SDK 全内置进 IPA"这条路走不走得通。 */
    printf("xcprobe ok\n");
    fflush(stdout);
    return 0;
}
