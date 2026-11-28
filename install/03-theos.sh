#!/usr/bin/env sh
# ---------------------------------------------------------------------------
# 03-theos.sh —— 装 Theos（打 deb / Logos / tweak 用）
# 纯头文件 + perl 脚本，设备上原生跑，不需要 Linux 虚拟机
# ---------------------------------------------------------------------------
set -e
export PATH=/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin

THEOS=/var/jb/opt/theos
SDKSRC=/var/jb/opt/xcpad/sdks

mkdir -p /var/jb/opt
if [ ! -d "$THEOS/makefiles" ]; then
  echo "== clone Theos"
  rm -rf "$THEOS"
  git clone --recursive --shallow-submodules --depth 1 \
      https://github.com/theos/theos.git "$THEOS"
else
  echo "== Theos 已存在，跳过"
fi

mkdir -p "$THEOS/sdks"
if [ -d "$SDKSRC" ]; then
  ln -sfn "$SDKSRC"/iPhoneOS*.sdk "$THEOS/sdks/" 2>/dev/null || true
fi

# 环境变量（登录 shell 自动加载）
mkdir -p /var/jb/etc/profile.d
cat > /var/jb/etc/profile.d/xcpad.sh <<'EOF'
# XCPad / Theos
export THEOS=/var/jb/opt/theos
export PATH=/var/jb/usr/bin:$THEOS/bin:$PATH
export THEOS_PACKAGE_SCHEME=rootless
EOF
chmod 0644 /var/jb/etc/profile.d/xcpad.sh 2>/dev/null || true

echo
echo "== Theos: $THEOS"
ls "$THEOS" | head -20
echo
echo "== sdks:"
ls -l "$THEOS/sdks" 2>/dev/null | tail -5
echo
echo "✓ Theos 就绪。下一步: sh install/04-runtime.sh"
