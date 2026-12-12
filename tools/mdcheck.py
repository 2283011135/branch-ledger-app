#!/usr/bin/env python3
# mdcheck.py —— Markdown 表格列数预检（AGENTS.md / README.md / 记忆日志）
#
#   python3 tools/mdcheck.py          扫仓库根目录 + .workbuddy/memory 下所有 .md
#   python3 tools/mdcheck.py a.md b.md 只扫指定的
#
# 为什么要有它（AGENTS.md 6.4「假绿的第五种形态」同源）：
#   Markdown 表格的**单元格里**再出现一个没转义的 `|`，行就会比表头多出一列。
#   GFM 遇到「行比表头多列」不报错、照样渲染 —— 只是那一列没有表头、整行错位，
#   **肉眼在编辑器里很难发现**（源码看着就是一串竖线）。
#   2026-10-15 实测：AGENTS.md 的变更历史表里，`㉑` 行把 `⑳` 整段吃成了第 4 列；
#   另有 5 行是「根因 | 修法」写成了两个单元格，而表头只有「症状 | 根因 / 修法」两列。
#   → 一律判为不齐，退出码 1。
#
# 第二种要抓的：**表格块的第二行不是分隔行**（`|---|---|`）。
#   GFM 规定「表头 + 分隔行」缺一不可；少分隔行的块不会按表格渲染，
#   那些竖线会**原样作为正文露出来**。典型成因是往表中间插了一个空行，
#   把一张表割成「前段有分隔行、后段没有」两截。
#
# 判据：同一张表内，任意行的**未转义竖线**切出来的单元格数 == 表头单元格数。
#   - 行首 / 行尾那个竖线不计入（先剥掉）
#   - `\|` 是转义竖线，不计入（表格里要表示字面竖线就得这么写）
#   - 分隔行 `|---|---|` 不参与（它本来就可能与表头同列，但 GFM 要求它和表头一致，
#     真不一致时表头那行就会先炸，所以不必单独判）

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# 分隔行：只允许 | - : 和空白
DELIM_RE = re.compile(r'^\|?[\s:|-]+\|?$')


def split_cells(line: str):
    """剥掉行首行尾竖线，按「未转义的 |」切列。"""
    s = line.strip()
    if s.startswith('|'):
        s = s[1:]
    if s.endswith('|') and not s.endswith('\\|'):
        s = s[:-1]
    # (?<!\\)：前面不是反斜杠的竖线才算分隔符
    return re.split(r'(?<!\\)\|', s)


def iter_tables(lines):
    """产出 (起始行号, [该表所有行])。连续以 | 开头的行算一张表。"""
    i = 0
    n = len(lines)
    while i < n:
        if lines[i].lstrip().startswith('|'):
            j = i
            while j < n and lines[j].lstrip().startswith('|'):
                j += 1
            yield i, lines[i:j]
            i = j
        else:
            i += 1


def check_file(path: Path):
    """返回 [(行号, 表头列数, 实际列数, 行文本), ...]"""
    try:
        text = path.read_text(encoding='utf-8')
    except (OSError, UnicodeDecodeError) as e:
        print('  ?? 读不了 %s：%s' % (path, e))
        return []
    lines = text.split('\n')
    problems = []
    for start, block in iter_tables(lines):
        if len(block) < 2:
            continue  # 单行不成表
        header = split_cells(block[0])
        want = len(header)
        # 第二行必须是分隔行，否则 GFM 不按表格渲染（竖线会露出来）
        if not DELIM_RE.match(block[1].strip()):
            problems.append((start + 2, want, -1,
                             '（第二行不是分隔行 `|---|`，整块不会按表格渲染）' + block[1]))
            continue
        for offset, line in enumerate(block):
            got = len(split_cells(line))
            if got != want:
                problems.append((start + offset + 1, want, got, line))
    return problems


def collect(argv):
    if argv:
        return [Path(a) for a in argv]
    files = sorted(ROOT.glob('*.md'))
    mem = ROOT / '.workbuddy' / 'memory'
    if mem.is_dir():
        files += sorted(mem.glob('*.md'))
    return files


def main(argv):
    files = collect(argv)
    if not files:
        print('没有找到 .md 文件')
        return 0
    total = 0
    for f in files:
        if not f.exists():
            print('  ?? 不存在：%s' % f)
            total += 1
            continue
        probs = check_file(f)
        if probs:
            total += len(probs)
            for ln, want, got, line in probs:
                if got < 0:
                    print('%s:%d  %s' % (f, ln, line[:120]))
                else:
                    print('%s:%d  表头 %d 列，这行 %d 列' % (f, ln, want, got))
                    print('    %s' % line[:120])
    if total:
        print('\n共 %d 处表格问题。常见成因：' % total)
        print('  ① 单元格里写了没转义的 `|`（要表示字面竖线得写 `\\|`），行就比表头多一列；')
        print('  ② 把本该用 <br> 连在一起的「根因 / 修法」用竖线分成了两列；')
        print('  ③ 往表中间插了空行，后半截没有分隔行 → 整块不按表格渲染。')
        return 1
    print('mdcheck：%d 个 .md 文件的表格列数全部整齐' % len(files))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
