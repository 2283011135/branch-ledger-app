#!/usr/bin/env python3
"""JS 语法预检 —— 改完 resources/index.html 或 src/SelfTestJS.swift 后先跑这个。

★ 为什么不直接把 harness 提取出来丢给 node --check：
  自检 harness 是 Swift 的**多行字符串字面量**。Swift 会**先解一层转义**再把它注入 JS ——
  源码里写「反斜杠 + n」，Swift 把它变成**真换行**，进到 JS 就成了字符串里的**裸换行** → 语法错误。
  更坑的是注释里的转义序列也会被解掉，把注释**截断成裸代码**，报错行号指到注释中间。
  而「按原文正则提取再 node --check」这种预检**看不见**这一层（它拿到的还是两个字符），
  于是「检查通过、一跑就崩」—— 2026-10-14 就是这么连着踩了两次
  （`const BODY = '…\\n…'` 和正则里的 `[^\\n]`）。
  所以这里必须先按 Swift 规则解一层转义，再交给 node。

★ 还有一道反过来漏的：Swift **不认的**转义（反斜杠 + `.` / 竖线 / 左方括号 …）在 JS 里
  可能只是注释或普通字符，`node --check` 照样放行，Swift 却直接编译不过 ——
  2026-10-14 就在 harness 的**注释**里写了个裸的反斜杠 + 竖线，预检全绿、编译才炸。
  所以这里额外做一遍 `swift_escape_lint()`（拿**原文**跑，在解转义之前）。

用法：
    python3 tools/jscheck.py        # 单跑
    ./build.sh                      # 编译前会自动调它（失败即中止）
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Swift 简单转义表。未知的 `\x` 原样留着，让 node 去报错。
_SIMPLE = {'n': '\n', 't': '\t', 'r': '\r', '0': '\0',
           '"': '"', "'": "'", '\\': '\\'}

# Swift 字符串字面量里**认**的转义首字符，别的（反斜杠 + `.` / 竖线 / 左方括号 …）Swift 直接
# 报 `invalid escape sequence`，**注释里的也算**。而「按原文提取再 node --check」看不见它们
# （对 JS 来说注释就是注释）—— 2026-10-14 就在注释里写了个裸的反斜杠 + 竖线，预检放行、编译才炸。
_SWIFT_OK = set('0\\tnr"\'u')


def swift_escape_lint(js: str, name: str) -> bool:
    """挑出 Swift 不认的转义。这一步必须在**解转义之前**、拿原文跑。"""
    bad = []
    for i, line in enumerate(js.split('\n'), 1):
        for m in re.finditer(r'\\(.)', line):
            if m.group(1) not in _SWIFT_OK:
                bad.append("行 %d: 反斜杠 + %s    %s" % (i, m.group(1), line.strip()[:80]))
        if line.endswith('\\') and not line.endswith('\\\\'):      # 行尾单个反斜杠
            bad.append("行 %d: 反斜杠在行尾    %s" % (i, line.strip()[:80]))
    if bad:
        print("    ❌ %s 里有 Swift 不认的转义（编译会直接报 invalid escape sequence）：" % name)
        for b in bad[:12]:
            print("       " + b)
        if len(bad) > 12:
            print("       …还有 %d 处" % (len(bad) - 12))
        return False
    return True


def swift_unescape(s: str) -> str:
    """按 Swift 字符串字面量的规则解一层转义（够 harness 用）。"""
    out, i, n = [], 0, len(s)
    while i < n:
        c = s[i]
        if c == '\\' and i + 1 < n:
            nxt = s[i + 1]
            if nxt in _SIMPLE:
                out.append(_SIMPLE[nxt])
                i += 2
                continue
            if nxt == 'u' and i + 2 < n and s[i + 2] == '{':        # \u{1F600}
                j = s.find('}', i + 3)
                if j > 0:
                    try:
                        out.append(chr(int(s[i + 3:j], 16)))
                        i = j + 1
                        continue
                    except ValueError:
                        pass
            if nxt == '(':
                raise SystemExit(
                    "❌ harness 里出现 Swift 字符串插值 \\( —— 它会破坏注入，改用字符串拼接")
            out.append(c)              # 未知转义：原样留
            i += 1
            continue
        out.append(c)
        i += 1
    return ''.join(out)


def check(node: str, name: str, js: str) -> bool:
    fd, path = tempfile.mkstemp(suffix='.js')
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as f:
            f.write(js)
        r = subprocess.run([node, '--check', path], capture_output=True, text=True)
        if r.returncode == 0:
            print(f"    ✅ {name} 语法 OK（{len(js)} 字节）")
            return True
        print(f"    ❌ {name} 语法错误：")
        for line in r.stderr.strip().splitlines()[:12]:
            print("       " + line)
        return False
    finally:
        os.unlink(path)


def main() -> int:
    node = shutil.which('node')
    if not node:
        print("    (没找到 node，跳过 JS 预检)")
        return 0

    html_path = os.path.join(ROOT, 'resources', 'index.html')
    js_path = os.path.join(ROOT, 'src', 'SelfTestJS.swift')
    ok = True

    # 1) index.html 的内联脚本（HTML 里没有 Swift 那一层，原样 check）
    html = open(html_path, encoding='utf-8').read()
    blocks = re.findall(r'<script(?![^>]*\bsrc=)[^>]*>(.*?)</script>', html, re.S)
    ok &= check(node, f'index.html 内联脚本（{len(blocks)} 块）', '\n'.join(blocks))

    # 2) 自检 harness：★ 先做 Swift 转义白名单校验，再解一层转义，包成 async 函数体
    sw = open(js_path, encoding='utf-8').read()
    m = re.search(r'static let harness = """\n(.*?)\n    """', sw, re.S)
    if not m:
        print("    ❌ 没找到 harness 字面量 —— src/SelfTestJS.swift 的结构变了？")
        return 1
    ok &= swift_escape_lint(m.group(1), '自检 harness')
    ok &= check(node, '自检 harness（已按 Swift 规则解一层转义）',
                'async function __h(){\n' + swift_unescape(m.group(1)) + '\n}\n')

    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
