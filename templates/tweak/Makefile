# 第 3 段是 SDK 版本，第 4 段是最低 iOS 版本。
# 如果你只装到 iPhoneOS16.5.sdk，就把 16.4 改成 16.5。
TARGET := iphone:clang:16.4:14.0
ARCHS = arm64
THEOS_PACKAGE_SCHEME = rootless
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = __APPNAME__

__APPNAME___FILES = Tweak.xm
__APPNAME___CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/tweak.mk
