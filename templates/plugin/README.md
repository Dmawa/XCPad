# 插件模板（dylib）

跟视频里同一个路子：写一个 dylib，注入目标 App，`__attribute__((constructor))` 到点弹窗。

- 编：`sh xc_build.sh` → `build/__APPNAME__.dylib`（已 ldid 签名）
- 装/注入，三选一：
  1. 越狱机：App 里点「安装」，dylib 进 `/var/jb/Library/MobileSubstrate/DynamicLibraries/`，配同名 `.plist`（Filter）按 bundle id 生效，重启目标 App。
  2. TrollFools：直接把 `build/__APPNAME__.dylib` 喂给它，选目标 App。
  3. 打包成 deb：`XCP_PACKAGE_DEB=1 sh xc_build.sh`，出 `build/__APPNAME__.deb`，`dpkg -i`。
- `Filter.plist` 里的 `Bundles` 改成要注入的 App 的 bundle id（`com.apple.mobilesafari` 只是例子）。

验证注入成功：目标 App 起来 2 秒后弹「__APPNAME__ 插件已加载」，控制台有 `[__APPNAME__] 已注入`。
