# 分支看板 · Mac App

管理本地 git 仓库与分支，自动识别 master 基线，汇总上线物料（SQL / Nacos / 流程定义 / 定时任务），
一键生成上线准备文档。**只读 git，从不 commit / add / push。**

- 当前版本：0.3.3
- 形态：原生 Mac App（Swift + WKWebView + 系统 SQLite），单文件 `.app`，无第三方依赖
- 数据：`~/Library/Application Support/BranchDeck/ledger.db`（SQLite）
- 许可：[MIT](LICENSE)

---

## 界面预览

> 下列截图用的是虚构的演示数据（`shop-server` / `shop-web` / `shop-gateway`，物料内容也是示例），
> 不含任何真实仓库、分支或业务记录。

### 总览：按仓库看进度，待上线队列一眼可读

![总览](docs/截图-总览.png)

### 分支台账：三态页签、master 基线自动算、物料进度

![分支台账](docs/截图-分支台账.png)

### 分支详情：登记了哪些物料、哪条已执行

![分支详情](docs/截图-分支详情.png)

### 首次打开：空台账 + 四步引导，绝不自动塞示例数据

![空台账引导页](docs/截图-空台账引导页.png)

---

## 构建与安装

```bash
cd branch-ledger-app
./build.sh              # 编译 + 组装 dist/BranchDeck.app
./build.sh --run        # 组装后启动
./build.sh --selftest   # 组装后跑端到端自检
```

安装（任选其一）：

```bash
cp -R dist/BranchDeck.app ~/Applications/     # 装到自己用户目录
open dist/BranchDeck.app                      # 或者直接双击
```

> ⚠️ **已经装到 `/Applications/BranchDeck.app` 的旧副本不会自动更新。**
> 重新构建后要再覆盖一次，否则从启动台点开的还是旧版本：
> `rm -rf /Applications/BranchDeck.app && ditto dist/BranchDeck.app /Applications/BranchDeck.app`
> 另外，App 正在运行时装上新包，那个窗口不会变新 —— 按 ⌘Q 退出再打开。

首次打开若被 Gatekeeper 拦（未签名），右键 →「打开」，或：

```bash
xattr -dr com.apple.quarantine dist/BranchDeck.app
```

## 打包

```bash
./package.sh              # 编译 + 打 DMG / ZIP 到 dist/
./package.sh 0.4.0        # 指定版本号
./package.sh --no-build   # 用现有 dist/，不重新编译
```

产物：`dist/BranchDeck-<版本>.dmg`（拖拽安装）、`dist/BranchDeck-<版本>.zip`
（解压即用）、`dist/SHA256SUMS.txt`（校验和）。`dist/` 已在 `.gitignore` 里 ——
安装包走 GitHub Release，不入库。

### 版本号只有一个来源

`build.sh` 的 `VERSION_DEFAULT`（默认 `0.3.3`），可用环境变量 `VERSION` 覆盖。
`./package.sh 0.3.3` 会把 0.3.3 透给 `build.sh`，所以 **app 内 `Info.plist` 的版本
与安装包文件名始终一致**，不会出现「DMG 叫 0.3.3、装进去显示 0.3.0」。

## 发布 Release

**自动（推荐）**：仓库自带 `.github/workflows/release.yml` —— 推一个 `v*` 标签，
GitHub 会在自己的 macOS 机器上编译、打包，并把 DMG / ZIP / SHA256SUMS 发成 Release：

```bash
git tag v0.3.3 && git push origin v0.3.3
```

也可以在 GitHub 仓库的 **Actions** 页面手动触发（填个版本号即可）。
前提：**Settings → Actions → General → Workflow permissions** 要选
「Read and write permissions」，否则发布那一步会因权限不足失败。

> 公开仓库的 macOS runner 免费（公开仓库不消耗计费额度）；一次构建约 2–3 分钟。

**手动**：本地 `./package.sh` 出包 → 仓库页 **Releases → Draft a new release** →
Tag 填 `v0.3.3`（选 Create new tag）→ 上传 `dist/` 里的 `.dmg` 与 `SHA256SUMS.txt` → 发布。

## 目录结构

```
branch-ledger-app/
  build.sh                 编译 + 组装 .app（编译前先跑 tools/jscheck.py 做 JS 预检）
  package.sh               打 DMG / ZIP 安装包
  tools/
    jscheck.py             JS 预检：既按 Swift 规则解一层转义再 node --check，也校 Swift 不认的转义
                           （自检 harness 是 Swift 多行字符串，Swift 会先解转义 —— 见 AGENTS.md 6.2）
    makeicon.swift         生成 App 图标源图：CoreGraphics 画 1024×1024 → logo.png，同参数吐 logo.svg
                           （纯系统框架、零第三方依赖）。改图标配色 / 尺寸 / 构图只改脚本顶部的常量，
                           然后 `swift tools/makeicon.swift`；源图不足 1024 时 build.sh 会自动重跑它
    mdcheck.py             Markdown 表格列数预检：单元格里出现没转义的 `|` 会让行比表头多一列，
                           GFM 不报错、照样渲染（只是那一列没表头、整行错位，肉眼很难发现）。
                           扫 AGENTS.md / README.md / 记忆日志，列数不齐即退出码 1
  src/
    LedgerKit.swift        DB（SQLite 封装）+ Git（Process 调 /usr/bin/git）+ Paths
    Store.swift            台账状态 ↔ SQLite 表映射
    main.swift             NSWindow + WKWebView 外壳、桥协议、菜单、自检/验证模式
    SelfTestJS.swift       在真实 WebView 里跑的端到端自检脚本
  resources/
    index.html             界面（与 uTools 版同源，多了 Mac 桥分支）
    logo.png               图标源图（1024×1024，由 tools/makeicon.swift 生成）
    logo.svg               图标的矢量源（与 logo.png 同源，改完要重跑 makeicon.swift 同步）
  docs/                    界面截图
  dist/                    构建产物（不入库）
```

## 数据

| 项 | 位置 |
|---|---|
| 台账库 | `~/Library/Application Support/BranchDeck/ledger.db` |
| 导出的 JSON | 与库同目录的 `ledger-export.json`（「导出数据 JSON」时生成） |
| 库的目录根 | 存在 `meta` 表的 `config` 键里（App 内可改） |

表：`meta` / `repo` / `branch` / `artifact` / `type_def`。
`modules`、`depends_on`、`commits` 存 JSON 列 —— 自用工具不做复杂关系查询，不值得拆关联表。

**不会自动初始化数据。** 首次打开是空台账 + 四步引导页；示例数据只能从
「数据与设置 → 载入示例数据」手动载入。清空后重开也不会自己长回来。
（`load()` 里没有任何 seed 分支，这条有自检断言守着。）

## 快捷键 / 菜单

| 操作 | 快捷键 |
|---|---|
| 重新载入界面 | ⌘R |
| 开发者工具 | ⌘I |
| 打开数据目录 | ⌘D |
| 在访达中显示数据库 | 菜单「分支看板」 |
| 实际大小 | ⌘0 |

## 开发与验证

```bash
BIN=./dist/BranchDeck.app/Contents/MacOS/BranchDeck

# 自检 / 验证都会「扫描根目录」动态发现 git 仓库，用 BL_ROOT 指定扫哪里（默认 ~/Desktop）
BL_ROOT=~/code $BIN --selftest   # 端到端自检：真实 SQLite + 真实 git + 真实 WebView + 真实页面脚本
BL_ROOT=~/code $BIN --verify     # 只读：报告页面从磁盘读到什么（重开是否被初始化）

# 换个临时库反复试，不碰真实台账
BRANCH_LEDGER_DB=/tmp/try.db BL_ROOT=~/code $BIN --selftest
```

`--selftest` 默认写到 `/tmp/branchledger-selftest.db`，**不会动你的真实台账**
（显式传 `BRANCH_LEDGER_DB` 时以你给的为准）。

自检覆盖（共 180 项）：SQLite 多值字段往返、真实 git 基线对拍（merge 第二父）、
跨仓库同名分支按 `repoId` 隔离、扫描根目录 → 勾选导入、三态页签各自计数、
按仓库筛选、侧栏全局筛选下拉与总览卡片联动（走真实 DOM 事件）、
列表页**状态开关**（`role=switch`，单条 + 批量）—— 含三态映射（待上线→已上线 / 已上线→待上线 /
**已废弃→待上线**）、上线日写入/清空、三种状态的开关 / tooltip / `data-st` 标记、
「滑块真的有过渡动画」、**果冻关键帧确实挂上了**（`knOn` / `knOff` / 原地弹的 `knPulse`）、
以及**「拨完不当场消失」**（拨的当口那一行仍在 DOM 且已进入淡出，之后才移出）、勾选删除、
物料类型增删改 + 在用类型拒绝删除、物料正文实时 `git show`、
**物料卡片拖动排序**（合成拖拽事件走真实委托；含落点换算、抓手与勾选框同行对齐、
拖回原位不动、以及「拖动后的顺序真的进了 SQLite」）、
**物料正文「一键复制原文」**（每段预览都带按钮、工具条先报行数 / 字符数、按钮在 `<summary>` 之外、
点一下复制到的原文**一字不差**、**读不到原文时不复制**并说明原因、
生成文档里也不许把错误提示当正文、不许漏出 `[object Object]`）、
`CFG.root` 归一化（对象 → 字符串路径，含启动迁移）、
**上线文档模板**（内存夹具验：标题形如 `# 标题-上线准备（环境）`、**分支按仓库分组**（一个仓库一个小节）、
**依赖分支单列一节**（只报名字 / 状态 / 基线，物料不重复列）、
执行进度总览与二/三/四明细**共用同一份序号**、`[x]` / `[ ]` 分得开、
涉及模块表两列且**内容与顺序取自各分支的「涉及模块」**（模块名里的竖线被转义）、
**跨仓库合单才在明细标题补「仓库/分支」**、单仓库文档不带后缀、
**旧的四张总览表必须不在**、明细条目用「**作用**：」且不重复「说明 / 所属分支 / 涉及服务」、空单也留告示）、
**上线单的勾选是全局的**（被仓库筛选挡住的那条也要单列出来、带勾选框，「已选」数字与生成前的确认清单都按全量算 —— 不许出现「界面勾了 1 条、生成 2 条」）、
**依赖分支选择器**（搜索框按分支名 / 功能 / 仓库过滤、清空恢复全部；按仓库分组且本仓库置顶；点一行选中出 chip、点 chip 的 × 移除；不含自己；空标题不拼悬空「— 」；分支多时列表内部滚动、高度封顶不撑破弹窗）、
**弹窗的关闭路径**（在内容框里按下、松手落到遮罩上**不许误关**；反向「按下在遮罩、松手在弹窗里」同理；
真的点遮罩 / 点「关闭」按钮照常关 —— 修的是「编辑 / 拖选文字时弹窗被关掉」）、
**弹窗右下角拉缩**（按住手柄进入拉缩态、往右下拖宽高各自长、
**拉高时内容框跟着一起长**（不是只多一片空白）、松手 / 窗口外松手 / 失焦都能收尾、
拖到天边夹到可视区上限、往回拖有保底尺寸 420×240、关掉再打开尺寸复位且手柄重挂）、
**改名后的数据迁移**（在临时目录上跑，**不碰真实台账**：源目录有几个文件就搬几个、
`-wal` / `-shm` 一起搬；再跑一次不动手；没有旧目录时什么都不做；
旧库是坏文件 → 验账不过就撤掉新目录，绝不把坏库当空台账）、
**启动数据现读**（快照不再烤进 `WKUserScript`：`__LEDGER_BOOT` / `__LEDGER_CONFIG` 必须不存在；
回桥现读拿到的是刚落库的状态而非启动快照；`render(false)` 只重绘不落库；
以及 **E 段真的把页面 reload 一次**，确认重载后数据没被旧快照覆盖 —— ⌘R 不再丢数据）、
代码围栏成对、真实 `git fetch`（主线程未冻）、
导出 JSON、所有视图都不出现落盘路径，以及**JS 写入后 Swift 直接读 SQLite 核对**。

`--verify` 覆盖（共 6 项）：页面内容 == 磁盘内容（重开没有被初始化）、
空态是引导页而非示例数据、界面上不展示落盘路径（且数据条 / 侧栏页脚确实渲染出了内容）。

## 技术要点（踩过的坑）

- **`callAsyncJavaScript` 需要显式 `return`。** 它把源码当 async 函数体
  （等于 `return (async function(){ <源码> })()`），不写 `return` 就拿到 `undefined`。
  只读探针用 `evaluateJavaScript`（eval 语义，取末语句完成值）。
- **注入启动脚本要自己拼 JS 字面量。** 别用「序列化 `{"v":x}` 再按位数切掉 `"v":`」这种写法 ——
  位数算错会把值首字符一起啃掉，脚本因语法错误被 **静默丢弃**，症状是
  `window.__LEDGER_MODE` 不存在。直接序列化对象本身即可。
- **git 必须跑在后台串行队列上。** `Process.waitUntilExit()` 会阻塞执行它的线程；
  放主线程则 fetch / 扫描期间界面整个冻住（分支多的大仓库，光远端分支就上千条）。
  串行队列同时保证同一个 sqlite3 句柄不会被并发写。
  需要 AppKit 的命令（面板 / 剪贴板 / 访达 / 退出）用 `onMain {}` 跳回主线程。
- **不设 `WKWebView.uiDelegate`，页面里的 `confirm()` 会静默返回 false**，6 处确认框全废。
- **`Process` 读 Pipe 必须并发读** out / err，否则管道缓冲写满会假死。
- **`Paths.db` 用 `getenv` 而不是 `ProcessInfo.environment`** —— 后者是进程启动时的快照，
  同进程 `setenv` 之后读它拿不到新值。

## 铁律

- 基线 = **该分支自己 merge 进来的 master 快照**（merge 第二父），不是与 master 的共同祖先。
  这条分支合过 master 才有这个快照；没合过就退回共同祖先，并在界面上标明来源。
- 绝不 `commit` / `add` / `push`；`checkout` 遇脏工作区直接报错，不自动 stash / reset。
- 所有 git 调用走参数数组，不拼 shell。
- 全量重写台账（DELETE + INSERT，事务包裹）—— 数据量小（几条到几百条），最简单也最不容易错。

## 已知限制

- 未签名（ad-hoc），首次打开可能需要右键 →「打开」。
- 物料正文是**展开时才去读**（懒加载），读回来缓存在内存里，不落库；
  点「重新扫描」清掉缓存。所以切分支后要重新扫描才会看到新内容。
- 保存是每次 `render()` 全量 post 到 SQLite（约 1–3ms）。纯 UI 渲染也会写一遍，
  换来的是「任何改动都不会漏存」。窗口关闭时有 `pagehide` 兜底 flush。

## 隐私

- 仓库里**没有任何凭据**：GitHub token 只在运行时通过 `git credential fill` 向系统凭据库要，
  **不打印、不落库、不写界面**；源码中不存在私钥 / 密码 / API Key。
- 截图与示例数据全部虚构；默认**不自动初始化任何数据**，你的台账只在本机 SQLite 里。
- 「检查更新」只读你自己仓库的 Release，不上报任何信息。

## 许可

[MIT](LICENSE) © 2026 hzr

第三方：无。只链接系统自带的 `libsqlite3`、WebKit、AppKit、CoreGraphics。
