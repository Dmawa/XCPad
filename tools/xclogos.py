#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""XCPad 的 Logos 子集预处理器（不依赖 perl，不依赖 substrate/ellekit）。

为什么要自己写：设备上通常没有 perl，Theos 的 logos.pl 跑不起来；
路线 B 想真的编 .xm，就必须有一个能在这台设备上跑起来的预处理器。

支持：
  %hook C ... %end        实例方法 - / 类方法 +
  %orig / %orig(args)     调用原实现（IMP 在注册时存下来）
  %new                    新增方法（class_addMethod）
  %ctor { } / %dtor { }   构造 / 析构
  %c(ClassName)           -> objc_getClass("ClassName")
  %group g ... %end       扁平化处理（等价于不分组的 %hook）
  %init(g)                忽略

不支持（遇到直接报错退出，绝不生成半截代码）：
  %hookf、%property、%subclass、%class、%config、%log 之外的 % 指令

用法：
  xclogos.py build Tweak.xm -o build/Tweak.xm.mm
  xclogos.py dump  Tweak.xm          # 只打印，不写文件
"""

import os
import re
import sys

IDENT = re.compile(r"[A-Za-z_]\w*")


class LogosError(Exception):
    pass


def _bal(s, i, open_ch="(", close_ch=")"):
    """从 s[i] 开始找配对的右括号，返回索引；找不到返回 -1。"""
    depth = 0
    while i < len(s):
        ch = s[i]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return -1


def _skip_ws(s, i):
    while i < len(s) and s[i] in " \t\r\n":
        i += 1
    return i


def _strip_last_ident(t):
    """'NSString *name' -> ('NSString *', 'name')；'id' -> ('', 'id')。"""
    m = re.search(r"([A-Za-z_]\w*)\s*$", t)
    if not m:
        return t.strip(), None
    return t[: m.start()].strip(), m.group(1)


def _split_ret(s, i):
    """读返回值类型：'(void)' 或裸类型，返回 (type, next_i)。"""
    i = _skip_ws(s, i)
    if i < len(s) and s[i] == "(":
        j = _bal(s, i)
        if j < 0:
            raise LogosError("返回值类型的括号不配对: " + s[:80])
        return s[i + 1: j].strip() or "id", j + 1
    m = re.match(r"([A-Za-z_]\w*(?:\s+\*?[A-Za-z_]\w*)*\s*\*?)", s[i:])
    if m:
        return m.group(1).strip(), i + m.end()
    return "id", i


def _parse_method(sig):
    """sig 形如 '- (void)foo:(int)a bar:(id)b'，不含函数体。

    返回 dict(kind, ret, labels, params, selector)
    params 每项 = (type, name)
    """
    s = sig.strip()
    kind = "class" if s[0] == "+" else "instance"
    ret, i = _split_ret(s, 1)
    i = _skip_ws(s, i)
    m = re.match(r"[A-Za-z_]\w*", s[i:])
    if not m:
        raise LogosError("读不出方法名: " + s[:80])
    first = m.group(0)
    i += m.end()
    labels = [first]
    params = []
    guard = 0
    while True:
        guard += 1
        if guard > 64:
            raise LogosError("参数太多或者解析死循环: " + s[:80])
        i = _skip_ws(s, i)
        if i >= len(s) or s[i] in "{;":
            break
        if s[i] != ":":
            raise LogosError("方法签名里有读不懂的字符 %r: %s" % (s[i], s[:80]))
        i += 1
        # 截取本参数段：到下一个顶层 ':' 或 '{' 之前
        j = i
        depth = 0
        while j < len(s):
            ch = s[j]
            if ch in "([":
                depth += 1
            elif ch in ")]":
                depth -= 1
            elif depth == 0 and (ch == ":" or ch in "{;"):
                break
            j += 1
        seg = s[i:j].strip()
        has_next = j < len(s) and s[j] == ":"
        next_label = None
        if has_next:
            if not seg:
                raise LogosError("参数段是空的（少了类型/变量名）: " + s[:80])
            seg, next_label = _strip_last_ident(seg)
        if not seg:
            raise LogosError("参数段是空的（少了类型/变量名）: " + s[:80])
        # 剩下的是 type[ name]
        if seg.endswith(")"):
            typ, name = seg, None
        else:
            typ, name = _strip_last_ident(seg)
            if name is None:
                typ, name = seg, None
        typ = typ.strip()
        if typ.startswith("(") and typ.endswith(")"):
            typ = typ[1:-1].strip() or "id"
        if not typ:
            typ = "id"
        if name is None:
            name = "arg%d" % (len(params) + 1)
        params.append((typ, name))
        if next_label:
            labels.append(next_label)
        i = j
    selector = labels[0] if not params else "".join(l + ":" for l in labels[: len(params)])
    return {"kind": kind, "ret": ret, "labels": labels, "params": params,
            "selector": selector}


def _match_paren_arg(text, start):
    """text[start] 应该是 '%orig' 之后的 '('，返回括号内内容和右括号后的索引。"""
    j = _bal(text, start)
    if j < 0:
        raise LogosError("这里的括号不配对: " + text[start: start + 60])
    return text[start + 1: j], j + 1


def _skip_literal(body, i):
    """跳过字符串/字符字面量或注释，返回结束位置（不是字面量就原样返回 i）。"""
    ch = body[i]
    if ch in "\"'":
        quote = ch
        i += 1
        while i < len(body):
            if body[i] == "\\":
                i += 2
                continue
            if body[i] == quote:
                return i + 1
            i += 1
        return i
    if body.startswith("//", i):
        j = body.find("\n", i)
        return len(body) if j < 0 else j + 1
    if body.startswith("/*", i):
        j = body.find("*/", i + 2)
        return len(body) if j < 0 else j + 2
    return i


def _rewrite_body(body, cls, info, params, allow_orig=True):
    """把 %orig / %c / %init / %log / [super 同名] 换成真实代码。

    字符串和注释里的 % 一律不动（Logos 也不动）。
    """
    orig = "_logos_orig$%s$%s" % (cls, info["mangle"]) if info else ""
    arg_names = ", ".join([p[1] for p in params])
    base_sel = info["selector"].split(":")[0] if info else ""
    out = []
    i = 0
    while i < len(body):
        if body[i] in "\"'/" or body.startswith("//", i) or body.startswith("/*", i):
            j = _skip_literal(body, i)
            if j > i:
                out.append(body[i:j])
                i = j
                continue
        if allow_orig and body.startswith("%orig", i):
            j = i + 5
            if j < len(body) and body[j] == "(":
                inner, j = _match_paren_arg(body, j)
                inner = inner.strip()
                call = orig + "(self, _cmd" + (", " + inner if inner else "") + ")"
                out.append(call)
                i = j
                continue
            call = orig + "(self, _cmd" + (", " + arg_names if arg_names else "") + ")"
            out.append(call)
            i = j
            continue
        if allow_orig and body.startswith("[super", i):
            m = re.match(r"\[\s*super\s*([A-Za-z_]\w*)\s*\]", body[i:])
            if m:
                if m.group(1) != base_sel:
                    raise LogosError(
                        "[super %s] 这个写法只在同名方法里支持；跨方法请改用 %%orig(...)"
                        % m.group(1))
                out.append(orig + "(self, _cmd" + (", " + arg_names if arg_names else "") + ")")
                i += m.end()
                continue
        if body.startswith("%c", i):
            j = i + 2
            m = re.match(r"\s*\(\s*([A-Za-z_]\w*)\s*\)", body[j:])
            if m:
                out.append('objc_getClass("%s")' % m.group(1))
                i = j + m.end()
                continue
        if body.startswith("%init", i):
            j = i + 5
            if j < len(body) and body[j] == "(":
                _inner, j = _match_paren_arg(body, j)
                out.append("(void)0")
                i = j
                continue
        if body.startswith("%log", i):
            j = i + 4
            if j < len(body) and body[j] == ";":
                j += 1
            out.append("(void)0;")
            i = j
            continue
        out.append(body[i])
        i += 1
    return "".join(out)


def _enc(t):
    """把 C 类型粗略映射成 Objective-C type encoding（只给 %new 用）。"""
    t = (t or "").replace("  ", " ").strip()
    t = t.replace("const ", "").replace("__strong ", "").replace("__weak ", "")
    if t in ("", "void"):
        return "v"
    if "BOOL" in t:
        return "B"
    if t.endswith("*") or t in ("id", "instancetype", "Class", "NSObject *"):
        return "@"
    if t.startswith("CGRect"):
        return "{CGRect={CGPoint=dd}{CGSize=dd}}"
    if t.startswith("CGPoint"):
        return "{CGPoint=dd}"
    if t.startswith("CGSize"):
        return "{CGSize=dd}"
    if t in ("NSInteger", "long", "intptr_t", "long long", "int64_t", "ptrdiff_t"):
        return "q"
    if t in ("NSUInteger", "unsigned long", "uintptr_t", "unsigned long long", "uint64_t"):
        return "Q"
    if t in ("CGFloat", "double"):
        return "d"
    if t in ("float",):
        return "f"
    if t in ("int", "int32_t", "unsigned int", "uint32_t"):
        return "i"
    if t in ("short", "int16_t"):
        return "s"
    if t in ("char", "int8_t"):
        return "c"
    if t in ("unsigned char", "uint8_t"):
        return "C"
    if t in ("SEL",):
        return ":"
    if t in ("CGFloat *",):
        return "^d"
    return "@"


def _encoding(ret, params):
    return _enc(ret) + "@:" + "".join([_enc(t) for t, _n in params])


def _mangle(cls, info):
    sel = info["selector"].replace(":", "$")
    while sel.endswith("$"):
        sel = sel[:-1]
    return "%s$%s" % (sel, info["kind"])


def preprocess(src, filename="<input>"):
    """返回 (生成代码, [(class,type,selector,mangle,return,params)])。"""
    hooks = []          # [(cls, info)]
    ctors = []          # 代码
    dtors = []
    i = 0
    n = len(src)
    head = []
    while i < n:
        if src.startswith("%", i):
            m = re.match(r"%([A-Za-z_]\w*)", src[i:])
            if not m:
                head.append(src[i])
                i += 1
                continue
            d = m.group(1)
            i += m.end()
            if d in ("hook", "group"):
                # %hook Class  /  %group g
                i = _skip_ws(src, i)
                m2 = re.match(r"[A-Za-z_]\w*", src[i:])
                if not m2:
                    raise LogosError("%%%s 后面没有名字" % d)
                cls = m2.group(0)
                i += m2.end()
                body_start = i
                end = _find_block_end(src, body_start)
                block = src[body_start:end]
                if d == "hook":
                    _parse_hook_block(cls, block, hooks)
                # %group 的内容按%hook 解析过了
                i = end + len("%end")
                i = _skip_ws(src, i)
                continue
            if d in ("end",):
                # 孤立的 %end：%group 结束后可能还有
                i = _skip_ws(src, i)
                continue
            if d in ("ctor", "dtor"):
                i = _skip_ws(src, i)
                if i >= n or src[i] != "{":
                    raise LogosError("%%%s 后面应该是 { ... }" % d)
                j = _bal(src, i, "{", "}")
                if j < 0:
                    raise LogosError("%%%s 的花括号不配对" % d)
                code = src[i + 1: j]
                (ctors if d == "ctor" else dtors).append(code)
                i = j + 1
                continue
            if d == "init":
                i = _skip_ws(src, i)
                if i < n and src[i] == "(":
                    _inner, i = _match_paren_arg(src, i)
                continue
            if d == "c":
                head.append(src[i - len(d) - 1: i])
                continue
            raise LogosError("%s 里遇到不支持的 Logos 指令 %%%s（第 %d 字节）"
                             % (filename, d, i))
        head.append(src[i])
        i += 1

    return _emit("".join(head), hooks, ctors, dtors)


def _find_block_end(src, i):
    """从 i 开始找 %hook 块的结束（顶层 %end），返回 %end 的位置。"""
    depth = 0
    while i < len(src):
        if src.startswith("%end", i) and depth == 0:
            return i
        if src[i] == "{":
            depth += 1
        elif src[i] == "}":
            depth -= 1
        i += 1
    raise LogosError("找不到匹配的 %end（%hook 没闭合）")


def _parse_hook_block(cls, block, hooks):
    """block 是 %hook 与 %end 之间的内容：若干方法定义。"""
    i = 0
    n = len(block)
    while i < n:
        ch = block[i]
        if ch in "-+":
            # 收集签名到 '{'
            j = block.find("{", i)
            if j < 0:
                raise LogosError("%s 里有个方法没有函数体" % cls)
            sig = block[i:j]
            if "(" not in sig:
                i = j + 1
                continue
            k = _bal(block, j, "{", "}")
            if k < 0:
                raise LogosError("%s 里 %s 的花括号不配对" % (cls, sig.strip()[:40]))
            body = block[j + 1: k]
            info = _parse_method(sig)
            info["body"] = body
            info["mangle"] = _mangle(cls, info)
            info["is_new"] = False
            hooks.append((cls, info))
            i = k + 1
            continue
        if block.startswith("%new", i):
            i = _skip_ws(block, i + 4)
            if i >= n or block[i] not in "-+":
                raise LogosError("%new 后面应该是方法定义")
            j = block.find("{", i)
            if j < 0:
                raise LogosError("%new 的方法没有函数体")
            sig = block[i:j]
            k = _bal(block, j, "{", "}")
            if k < 0:
                raise LogosError("%new 的方法花括号不配对")
            info = _parse_method(sig)
            info["body"] = block[j + 1: k]
            info["mangle"] = _mangle(cls, info)
            info["is_new"] = True
            hooks.append((cls, info))
            i = k + 1
            continue
        if block.startswith("%property", i):
            raise LogosError("%property 暂不支持，请手写 getter/setter 并用 %new 挂上去")
        i += 1


def _emit(head, hooks, ctors, dtors):
    classes = []
    for cls, _info in hooks:
        if cls not in classes:
            classes.append(cls)
    out = []
    out.append("// ==== 由 XCPad xclogos.py 生成，别改这一份，改 .xm ====")
    out.append(head.rstrip())
    out.append("")
    out.append("#import <objc/runtime.h>")
    for cls in classes:
        out.append("@class %s;" % cls)
    out.append("")
    for cls, info in hooks:
        ret, name = info["ret"], info["mangle"]
        selftype = "Class" if info["kind"] == "class" else "%s *" % cls
        params = "".join([", %s %s" % (t, n) for t, n in info["params"]])
        impl = "_logos_method$%s$%s" % (cls, name)
        orig = "_logos_orig$%s$%s" % (cls, name)
        body = _rewrite_body(info["body"], cls, info, info["params"])
        if info["is_new"]:
            out.append("static %s %s(%s self, SEL _cmd%s) {" % (ret, impl, selftype, params))
            out.append(body.strip())
            out.append("}")
        else:
            out.append("static %s (*%s)(%s, SEL%s);" % (ret, orig, selftype, params))
            out.append("static %s %s(%s self, SEL _cmd%s) {" % (ret, impl, selftype, params))
            out.append(body.strip())
            out.append("}")
        out.append("")
    # 注册函数
    out.append("static void _logos_register_all(void) {")
    out.append("    Class _cls;")
    for cls in classes:
        out.append('    _cls = objc_getClass("%s");' % cls)
        out.append("    if (_cls) {")
        for c2, info in hooks:
            if c2 != cls:
                continue
            sel = info["selector"]
            impl = "&_logos_method$%s$%s" % (cls, info["mangle"])
            if info["is_new"]:
                out.append('        class_addMethod(_cls, @selector(%s), (IMP)%s, "v@:");'
                           % (sel, impl))
            else:
                getter = "class_getClassMethod" if info["kind"] == "class" else "class_getInstanceMethod"
                out.append('        { Method _m = %s(_cls, @selector(%s));' % (getter, sel))
                out.append("          if (_m) {")
                out.append("            _logos_orig$%s$%s = (void *)method_getImplementation(_m);"
                           % (cls, info["mangle"]))
                out.append("            method_setImplementation(_m, (IMP)%s);" % impl)
                out.append("          } }")
        out.append("    }")
    out.append("}")
    out.append("")
    out.append("__attribute__((constructor)) static void _logos_ctor_all(void) {")
    out.append("    _logos_register_all();")
    for code in ctors:
        out.append(_rewrite_body(code, "", None, [], allow_orig=False).strip())
    out.append("}")
    if dtors:
        out.append("")
        out.append("__attribute__((destructor)) static void _logos_dtor_all(void) {")
        for code in dtors:
            out.append(_rewrite_body(code, "", None, [], allow_orig=False).strip())
        out.append("}")
    out.append("")
    return "\n".join(out), [(c, i["kind"], i["selector"], i["mangle"], i["ret"], i["params"])
                            for c, i in hooks]


def main(argv):
    if len(argv) < 2:
        sys.stderr.write(__doc__)
        return 2
    cmd = argv[1]
    src_path = argv[2] if len(argv) > 2 else None
    out_path = None
    if "-o" in argv:
        out_path = argv[argv.index("-o") + 1]
    if not src_path:
        sys.stderr.write("缺输入文件\n")
        return 2
    try:
        with open(src_path, "r", encoding="utf-8", errors="replace") as f:
            src = f.read()
        code, hooks = preprocess(src, os.path.basename(src_path))
    except LogosError as e:
        sys.stderr.write("xclogos: %s\n" % e)
        return 1
    if cmd == "dump":
        sys.stdout.write(code)
        return 0
    if cmd == "build":
        if not out_path:
            out_path = src_path + ".mm"
        d = os.path.dirname(out_path)
        if d and not os.path.isdir(d):
            os.makedirs(d)
        with open(out_path, "w", encoding="utf-8") as f:
            f.write(code)
        sys.stderr.write("xclogos: %s -> %s（%d 个 hook）\n"
                         % (os.path.basename(src_path), os.path.basename(out_path), len(hooks)))
        return 0
    sys.stderr.write("未知命令 %s\n" % cmd)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
