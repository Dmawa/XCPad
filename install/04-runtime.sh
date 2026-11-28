#!/usr/bin/env sh
# ---------------------------------------------------------------------------
# 04-runtime.sh —— 安装模板、工具（xcp / xcpd / ipa.py / web）、项目根目录
# ---------------------------------------------------------------------------
set -e
cd "$(dirname "$0")/.."
KIT="$(pwd)"
export PATH=/var/jb/usr/bin:/var/jb/basebin:/var/jb/bin:/usr/bin:/bin

echo "== 目录"
mkdir -p /var/jb/opt/xcpad/templates
mkdir -p /var/jb/opt/xcpad/tools/web
mkdir -p /var/jb/usr/bin
mkdir -p /var/mobile/XCPad

echo "== 模板"
rm -rf /var/jb/opt/xcpad/templates/app /var/jb/opt/xcpad/templates/tweak \
       /var/jb/opt/xcpad/templates/plugin
cp -R "$KIT/templates/app"    /var/jb/opt/xcpad/templates/app
cp -R "$KIT/templates/tweak"  /var/jb/opt/xcpad/templates/tweak
if [ -d "$KIT/templates/plugin" ]; then
    cp -R "$KIT/templates/plugin" /var/jb/opt/xcpad/templates/plugin
fi
chmod -R 0755 /var/jb/opt/xcpad/templates

echo "== 工具"
cp "$KIT/tools/xcp"        /var/jb/usr/bin/xcp
cp "$KIT/tools/xcp-serve"  /var/jb/usr/bin/xcp-serve
cp "$KIT/tools/xcpd.py"    /var/jb/opt/xcpad/tools/xcpd.py
cp "$KIT/tools/ipa.py"     /var/jb/opt/xcpad/tools/ipa.py
[ -f "$KIT/tools/xc-diag.sh" ] && cp "$KIT/tools/xc-diag.sh" /var/jb/opt/xcpad/tools/xc-diag.sh
cp -R "$KIT/tools/web/."   /var/jb/opt/xcpad/tools/web/
chmod 0755 /var/jb/usr/bin/xcp /var/jb/usr/bin/xcp-serve
chmod 0755 /var/jb/opt/xcpad/tools/xcpd.py /var/jb/opt/xcpad/tools/ipa.py

echo "== 安装脚本（App 里提示的路径要能对上）"
mkdir -p /var/jb/opt/xcpad/install
cp "$KIT"/install/*.sh /var/jb/opt/xcpad/install/ 2>/dev/null || true
chmod 0755 /var/jb/opt/xcpad/install/*.sh 2>/dev/null || true

echo "== 示例项目"
sedi() {
  if sed --version >/dev/null 2>&1; then sed -i "$@"; else sed -i '' "$@"; fi
}
if [ ! -d /var/mobile/XCPad/DemoApp ]; then
  cp -R "$KIT/templates/app" /var/mobile/XCPad/DemoApp
  for f in /var/mobile/XCPad/DemoApp/*; do
    [ -f "$f" ] || continue
    sedi -e 's/__APPNAME__/DemoApp/g' \
         -e 's/__BUNDLEID__/com.fujiang.demoapp/g' \
         -e 's/__MINIOS__/16.0/g' "$f"
  done
  chmod 0755 /var/mobile/XCPad/DemoApp/xc_build.sh
fi

echo
echo "✓ 模板 + CLI + 守护进程 就绪"
echo "   下一步 A（推荐）: xcp-serve   → Safari 开 http://127.0.0.1:8231"
echo "   下一步 B（可选）: sh ide/build-ide.sh（形态 A 才有编译能力）"
