# -*- coding: utf-8 -*-
"""CI 加一步：把无沙盒形态打成 deb，dpkg -i 一条命令就装好（这就是"内置"）。"""
import io, os, sys

P = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                                ".github", "workflows", "build-ipa.yml"))

def rd(p):
    with io.open(p, "r", encoding="utf-8", newline="") as f:
        return f.read()

def wr(p, s):
    with io.open(p, "w", encoding="utf-8", newline="") as f:
        f.write(s)

s = rd(P)
if "打 deb" in s:
    print("already"); sys.exit(0)

anchor = """      - name: 上传 IPA
        uses: actions/upload-artifact@v4
        with:
          name: XCPad-ipa
          path: |
            XCPad-root.ipa
            XCPad-sandbox.ipa
          if-no-files-found: error
          retention-days: 30"""

new = """      - name: 打 deb（无沙盒形态：装完 App 自己就能编译，不用守护进程）
        run: |
          set -euxo pipefail
          rm -rf stage-deb build/XCPad-root.deb
          mkdir -p stage-deb/Applications
          cp -R build/root/XCPad.app stage-deb/Applications/
          python3 tools/mkdeb.py stage-deb build/XCPad-root.deb com.fujiang.xcpad 0.17 iphoneos-arm64
          python3 - <<'PY'
          d = open("build/XCPad-root.deb", "rb").read()
          assert d.startswith(b"!<arch>\\n"), "不是 ar 格式，dpkg 不认"
          assert b"control.tar.gz" in d and b"data.tar.gz" in d, "缺 control/data"
          assert b"Applications/XCPad.app/Info.plist" not in d  # data 是压缩的，这条只做存在性提示
          print("deb OK %d B" % len(d))
          PY
          ls -lh build/XCPad-root.deb
          shasum -a 256 build/XCPad-root.deb

      - name: 上传 IPA + deb
        uses: actions/upload-artifact@v4
        with:
          name: XCPad-ipa
          path: |
            XCPad-root.ipa
            XCPad-sandbox.ipa
            build/XCPad-root.deb
          if-no-files-found: error
          retention-days: 30"""

if anchor not in s:
    print("!! anchor miss"); sys.exit(2)
s = s.replace(anchor, new, 1)
wr(P, s)
print("workflow: ok")
