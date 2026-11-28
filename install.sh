#!/usr/bin/env sh
# !! 注意：这个脚本会 apt 装包、往 /var/jb 写文件。默认不建议跑。
# 只想让 App 能编译，看 docs/守护进程-手工部署.md（纯手工、可回滚）。
# ---------------------------------------------------------------------------
# install.sh —— 一条命令装完整个 XCPad 工具链（越狱路线）
# 用法:  sh install.sh                 全装（工具链 + 运行时 + 特权形态 IDE）
#        sh install.sh --no-ide        只装工具链和运行时（不装 IDE）
#        sh install.sh --trollstore    工具链 + 运行时 + TrollStore 形态 IDE
#        sh install.sh --download-sdk  强制下载多版本 SDK（不只用设备自带的）
# ---------------------------------------------------------------------------
set -e
cd "$(dirname "$0")"

MODE_IDE=1
IDE_ARG=""
SDK_ARG=""
for a in "$@"; do
  case "$a" in
    --no-ide)      MODE_IDE=0 ;;
    --trollstore)  IDE_ARG="--trollstore" ;;
    --download-sdk) SDK_ARG="--download" ;;
    *) echo "未知参数: $a"; exit 1 ;;
  esac
done

echo "##########################################################"
echo "#  XCPad 安装器（越狱路线）"
echo "#  目标: rootless / roothide 越狱，iOS 15 ~ 16.6，/var/jb"
echo "#  非越狱机器请改用 jailed/README.md 的 TheosLab 方案"
echo "##########################################################"

sh install/01-toolchain.sh
sh install/02-sdk.sh $SDK_ARG
sh install/03-theos.sh
sh install/04-runtime.sh
# 形态 C：编译特权必须待在守护进程里（报告 4.4 / 7）。
# 没 python3 或 launchd 不通时不致命，跳过即可，App 里会指路。
sh install/05-daemon.sh || echo "!! 守护进程没装上，App 构建前先手动 xcp-serve start"

if [ "$MODE_IDE" = "1" ]; then
  sh ide/build-ide.sh $IDE_ARG
fi

echo
echo "##########################################################"
echo "#  装完了。按这个顺序验收："
echo "#"
echo "#  1) xcp doctor                  ← 会真编译一个 ObjC 程序"
echo "#  2) xcp-serve start             ← 起编译守护进程"
echo "#  3) Safari 开 http://127.0.0.1:8231   ← 网页 IDE，能编能装"
echo "#"
echo "#  命令行走法: xcp new MyApp app && xcp run MyApp"
echo "#  卡住了看:   docs/排错.md"
echo "##########################################################"
