#!/usr/bin/env sh
# xc-apptest.sh —— 测「这个应用」自己的越狱编译链（不是只测 clang）
#
# 走 IDE 真正会走的那几条路：
#   0 安装布局   1 xcp doctor   2 起 xcpd   3 /api/status
#   4 xcp new    5 xcp build(CLI)   6 IPA 结构+签名
#   7 POST /api/build + SSE（网页 IDE 用的就是这条）   8 负向：不可用路线必须明确失败
#   9 可选 tweak 出 deb
#
# 用法：sh tools/xc-apptest.sh            默认保留测试工程
#       sh tools/xc-apptest.sh --clean    跑完删掉测试工程
# 退出码：0 = 全过；1 = 有 FAIL

XCP_ROOT=${XCP_ROOT:-/var/mobile/XCPad}
CLEAN=$1
TS=$(date +%H%M%S)
APP=XcTestApp$TS
TW=XcTestTweak$TS
PORT=${XCP_PORT:-8231}
PASS=0; FAIL=0; SKIP=0

pt(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
pf(){ printf '  [FAIL] %s\n' "$1"; FAIL=$((FAIL+1)); }
ps(){ printf '  [SKIP] %s\n' "$1"; SKIP=$((SKIP+1)); }
h1(){ printf '\n=== %s\n' "$1"; }
trim(){ head -4; }

h1 "0 安装布局"
for f in /var/jb/usr/bin/xcp /var/jb/usr/bin/xcp-serve /var/jb/opt/xcpad/tools/xcpd.py \
         /var/jb/opt/xcpad/tools/ipa.py /var/jb/opt/xcpad/templates/app/xc_build.sh; do
  if [ -e "$f" ]; then pt "$f"; else pf "缺 $f（先跑 sh install.sh）"; fi
done
if command -v python3 >/dev/null 2>&1; then
  pt "python3 $(python3 -V 2>&1 | cut -d' ' -f2)"
else
  pf "没有 python3，守护进程起不来"
fi

h1 "1 xcp doctor（应用自带体检，会真编译一个 hello）"
if command -v xcp >/dev/null 2>&1; then
  if xcp doctor >/tmp/xc-apptest-doctor.log 2>&1; then
    pt "xcp doctor 通过"
    tail -6 /tmp/xc-apptest-doctor.log | sed 's/^/     /'
  else
    pf "xcp doctor 失败，最后几行："
    tail -12 /tmp/xc-apptest-doctor.log | sed 's/^/     /'
  fi
else
  pf "没有 xcp 命令"
fi

h1 "2 守护进程 xcpd"
DAEMON_OK=0
if command -v xcp-serve >/dev/null 2>&1; then
  xcp-serve start >/tmp/xc-apptest-daemon.log 2>&1
  i=0
  while [ $i -lt 20 ]; do
    if python3 -c 'import sys,urllib.request;urllib.request.urlopen("http://127.0.0.1:%s/api/status"%sys.argv[1],timeout=2).read()' "$PORT" 2>/dev/null; then
      DAEMON_OK=1; break
    fi
    i=$((i+1)); sleep 0.5
  done
  if [ "$DAEMON_OK" = "1" ]; then pt "http://127.0.0.1:$PORT 就绪"; else pf "守护进程没起来（看 /tmp/xcpd.log）"; fi
else
  pf "没有 xcp-serve"
fi

h1 "3 /api/status 环境与路线"
if [ "$DAEMON_OK" = "1" ]; then
  python3 - "$PORT" >/tmp/xc-apptest-status.json 2>/tmp/xc-apptest-status.err <<'PY'
import json,sys,urllib.request
try:
    d=json.load(urllib.request.urlopen("http://127.0.0.1:%s/api/status" % sys.argv[1], timeout=5))
except Exception as e:
    d={"ok":False,"error":str(e)}
print(json.dumps(d,ensure_ascii=False))
PY
  python3 - <<'PY'
import json
d=json.load(open("/tmp/xc-apptest-status.json"))
if d.get("ok"):
    print("     sdk    =", d.get("sdk") or "<空>")
    print("     clang  =", d.get("clang_version") or d.get("clang") or "<空>")
    print("     theos  =", d.get("theos") or "<无>")
    print("     jailbk =", d.get("jailbreak"), " uiopen =", d.get("uiopen"))
    for k,v in (d.get("routes") or {}).items():
        print("     路线 %s = %-24s ready=%-5s why=%s" % (k, v.get("name"), v.get("ready"), v.get("why") or "-"))
else:
    print("     status 拿不到:", d.get("error"))
PY
  if python3 -c 'import json;d=json.load(open("/tmp/xc-apptest-status.json"));raise SystemExit(0 if (d.get("ok") and d.get("clang") and d.get("sdk")) else 1)'; then
    pt "/api/status 正常，clang 与 sdk 都有值"
  else
    pf "/api/status 缺 clang 或 sdk"
  fi
  WHY_A=$(python3 -c 'import json;d=json.load(open("/tmp/xc-apptest-status.json"));r=(d.get("routes") or {}).get("a") or {};print(r.get("why") or "")')
  if python3 -c 'import json;d=json.load(open("/tmp/xc-apptest-status.json"));r=(d.get("routes") or {}).get("a") or {};raise SystemExit(0 if r.get("ready") else 1)'; then
    pt "路线 A 可用"
  else
    pf "路线 A 不可用：$WHY_A"
  fi
else
  ps "守护进程没起来，跳过 status"
fi

h1 "4 xcp new：模板建工程"
mkdir -p "$XCP_ROOT"
if command -v xcp >/dev/null 2>&1 && xcp new "$APP" app >/tmp/xc-apptest-new.log 2>&1; then
  pt "建好 $XCP_ROOT/$APP"
  ls -l "$XCP_ROOT/$APP" | sed 's/^/     /'
else
  pf "xcp new 失败：$(trim </tmp/xc-apptest-new.log 2>/dev/null)"
fi

h1 "5 xcp build：CLI 路线真编一次"
IPA="$XCP_ROOT/$APP/build/$APP.ipa"
if [ -d "$XCP_ROOT/$APP" ]; then
  if xcp build "$XCP_ROOT/$APP" >/tmp/xc-apptest-build.log 2>&1; then
    pt "xcp build 退出码 0"
    grep -E "clang|ld64|ldid|\.ipa|✓" /tmp/xc-apptest-build.log | tail -8 | sed 's/^/     /'
    if [ -f "$IPA" ]; then pt "产物 $IPA（$(wc -c <"$IPA" | tr -d ' ') 字节）"; else pf "没出 $IPA"; fi
  else
    pf "xcp build 失败，日志："
    tail -20 /tmp/xc-apptest-build.log | sed 's/^/     /'
  fi
else
  ps "没工程，跳过"
fi

h1 "6 IPA 结构 + 签名"
if [ -f "$IPA" ]; then
  TMP=/tmp/xc-apptest-ipa.$$
  rm -rf "$TMP"; mkdir -p "$TMP"
  unzip -qo "$IPA" -d "$TMP" 2>/dev/null
  APPDIR="$TMP/Payload/$APP.app"
  if [ -f "$APPDIR/$APP" ]; then pt "二进制 Payload/$APP.app/$APP"; else pf "缺二进制"; fi
  if [ -f "$APPDIR/Info.plist" ]; then pt "Info.plist 在"; else pf "缺 Info.plist"; fi
  if [ -f "$APPDIR/PkgInfo" ]; then pt "PkgInfo 在"; else pf "缺 PkgInfo"; fi
  if find "$TMP" -name "*.dSYM" | grep -q .; then pf ".app 里混进 dSYM"; else pt "没有 dSYM"; fi
  if [ -f "$APPDIR/$APP" ]; then
    if ldid -e "$APPDIR/$APP" >"$TMP/ent.txt" 2>/dev/null && [ -s "$TMP/ent.txt" ]; then
      if grep -q platform-application "$TMP/ent.txt"; then
        pt "签名里带 platform-application"
      else
        ps "签名里没 platform-application（模板可能不需要，装不上再补）"
      fi
    else
      pf "ldid -e 读不回签名（没签上）"
    fi
  fi
  rm -rf "$TMP"
else
  ps "没 IPA，跳过"
fi

h1 "7 走守护进程再编一次（网页 IDE 用的就是这条：POST /api/build + SSE）"
if [ "$DAEMON_OK" != "1" ]; then
  ps "守护进程没起来，跳过这条"
else
  if python3 - "$PORT" "$APP" <<'PY'
import json,sys,urllib.request
port,d=sys.argv[1],sys.argv[2]
req=urllib.request.Request("http://127.0.0.1:%s/api/build"%port,
    data=json.dumps({"dir":d,"route":"a","install":False}).encode(),
    headers={"Content-Type":"application/json"})
r=json.load(urllib.request.urlopen(req,timeout=10))
print("     job=%s route=%s sdk=%s" % (r.get("id"),r.get("route"),r.get("sdk")))
resp=urllib.request.urlopen("http://127.0.0.1:%s/api/log?id=%s"%(port,r["id"]),timeout=900)
code=None; tail=[]
for raw in resp:
    s=raw.decode("utf-8","replace").strip()
    if not s.startswith("data: "): continue
    ev=json.loads(s[6:])
    if ev.get("type")=="line":
        tail.append(ev.get("line","")); tail=tail[-6:]
    elif ev.get("type")=="done":
        code=ev.get("code"); break
for ln in tail: print("     | "+ln)
print("     DONE code=%s" % code)
raise SystemExit(0 if code==0 else (code or 1))
PY
  then
    pt "守护进程构建成功（code 0）"
  else
    pf "守护进程构建失败（看上面 code）"
  fi
fi

h1 "8 负向：路线不可用时必须明确失败"
if [ "$DAEMON_OK" != "1" ]; then
  ps "守护进程没起来，跳过负向用例"
else
  CANB=$(python3 -c 'import json;d=json.load(open("/tmp/xc-apptest-status.json"));r=(d.get("routes") or {}).get("b") or {};print(1 if r.get("ready") else 0)')
  if [ "$CANB" = "1" ]; then
    ps "路线 B 可用（装了 TheosLab），跳过负向用例"
  else
    if python3 - "$PORT" "$APP" <<'PY'
import json,sys,urllib.request
port,d=sys.argv[1],sys.argv[2]
req=urllib.request.Request("http://127.0.0.1:%s/api/build"%port,
    data=json.dumps({"dir":d,"route":"b","install":False}).encode(),
    headers={"Content-Type":"application/json"})
r=json.load(urllib.request.urlopen(req,timeout=10))
resp=urllib.request.urlopen("http://127.0.0.1:%s/api/log?id=%s"%(port,r["id"]),timeout=120)
code=None; txt=""
for raw in resp:
    s=raw.decode("utf-8","replace").strip()
    if not s.startswith("data: "): continue
    ev=json.loads(s[6:])
    if ev.get("type")=="line": txt+=ev.get("line","")+"\n"
    elif ev.get("type")=="done": code=ev.get("code"); break
print("     code=%s" % code)
print("     日志含「缺」: %s" % ("是" if "缺" in txt else "否"))
raise SystemExit(0 if (code==3 and "缺" in txt) else 1)
PY
    then
      pt "路线 B 不可用时明确失败（code 3 + 说明缺什么）"
    else
      pf "负向用例不对：应该 code 3 且说明缺什么"
    fi
  fi
fi

h1 "9 可选：tweak 出 deb（要 Theos）"
if [ -d /var/jb/opt/theos/makefiles ]; then
  if xcp new "$TW" tweak >/dev/null 2>&1 && xcp build "$XCP_ROOT/$TW" >/tmp/xc-apptest-tweak.log 2>&1; then
    DEB=$(ls -t "$XCP_ROOT/$TW/packages/"*.deb 2>/dev/null | head -1)
    if [ -n "$DEB" ]; then pt "出 deb：$DEB"; else pf "编完没找到 deb"; fi
  else
    pf "tweak 编译失败：$(tail -8 /tmp/xc-apptest-tweak.log | trim)"
  fi
else
  ps "没 Theos，跳过 tweak"
fi

h1 "结论"
printf '  PASS=%s  FAIL=%s  SKIP=%s\n' "$PASS" "$FAIL" "$SKIP"
printf '  测试工程：%s/%s\n' "$XCP_ROOT" "$APP"
if [ "$CLEAN" = "--clean" ]; then
  rm -rf "$XCP_ROOT/$APP" "$XCP_ROOT/$TW"
  printf '  已按 --clean 删掉测试工程\n'
fi
if [ "$FAIL" -eq 0 ]; then
  printf '  => 应用的越狱编译链是通的（CLI + 守护进程两条都过）\n'
  exit 0
else
  printf '  => 有 %s 项没过，把 [FAIL] 那几行贴给富江\n' "$FAIL"
  exit 1
fi