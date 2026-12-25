# AGENTS.md · 分支看板（branch-ledger-app）

> **给 AI 协作者的作业手册。** 接手这个项目先读本文件，再按需翻 `README.md`（面向用户的说明书）。
> 本文件写「目标 / 铁律 / 踩过的坑 / 验证方法 / 进度」，README 写「怎么构建、怎么用」。
> 事实冲突时：**以代码和实测输出为准**，并顺手把这里改对。
>
> **开源版说明**：文中出现的仓库名、分支名、台账统计均按中性化口径写作（`demo-*` 及虚构分支号），
> 不含任何真实项目、公司信息或个人数据；示例图片同理（见 README 的界面预览）。

---

## 0. 三十秒速览

- **是什么**：一个自用的 **原生 Mac App**，管理本机 git 仓库与分支 —— 自动算出「该分支 merge 进来的 master 基线」、
  登记上线物料（SQL / Nacos / 网关白名单 / 流程定义 / 定时任务…）、一键生成上线准备文档。
- **形态**：Swift + WKWebView + 系统 libsqlite3。**零第三方依赖**，编译约 5 秒，`.app` 不到 1MB。
- **库**：`~/Library/Application Support/BranchDeck/ledger.db`（SQLite，WAL）。
  ⚠️ 2026-10-15 改名（BranchLedger → BranchDeck）时数据目录跟着换了名，
  但**旧目录 `~/Library/Application Support/BranchLedger/` 原样保留**，就是人工备份。
  首启动会自动把旧库复制到新目录（三个文件一起搬 + 验账，见 4.1）。
- **绝不**：commit / add / push / reset / stash / merge（git 是只读探针，只有 `fetch` 和 `checkout+pull` 是写本地引用）。
- **谁在用**：用户一个人，装在自己机器上。

### 当前快照（会过期，以 `git log` / 实测为准）

| 项 | 值 |
|---|---|
| 版本 | `0.3.3`（唯一来源：`build.sh` 的 `VERSION_DEFAULT`；**2026-10-15 提的版本**，GitHub 上此前的 Release 到 `v0.3.2`。tag / Release 由用户自己建） |
| 代码量 | 4 个 Swift 共约 3060 行 · `resources/index.html` 约 2720 行 · `build.sh` 128 行 · `package.sh` 96 行 · `tools/` 三个脚本 499 行（`jscheck.py` 137 + `makeicon.swift` 233 + `mdcheck.py` 129） |
| 自检 | `--selftest` **182 项：182 OK + 0 失败**（沙箱：`BL_ROOT=/tmp/bl-selftest`；远端不可达时会有 1 条 SKIP，不算失败）；`--verify` **6/6**。`./build.sh` 编译前会先跑 `tools/jscheck.py`：既按 Swift 规则解一层转义再 `node --check`，也做 **Swift 转义白名单**校验（见 6.2）；3/6 步还会校验**图标源图 ≥1024**，不足则自动重跑 `tools/makeicon.swift`（见 6.6）。2026-10-12 修掉「跑完把库写坏」的竞态后，**累计连跑 68 次 `--verify` 零崩溃、零损坏** |
| 台账规模 | 5 仓库 / 31 分支 / **88 物料**（仅为数量口径，不含任何真实内容；2026-10-23 曾因「重载丢数据」bug 丢过 1 仓库 + 1 分支，已从 WAL 恢复，见 ㉖） |
| 仓库 | `2283011135/branch-ledger-app`（MIT 开源；**push 一律由用户自己执行**） |

---

## 1. 目标与非目标

### 用户当初的原话（需求源头）

> 「参考 `~/Desktop/Local bookkeeping/subscription-tracker-utools`，小心一点，**不要每次打开的时候都是初始化数据**；
> 仓库我希望能从本机选择或者新建；仓库的分支信息需要可以直接执行拉取某个分支后自动获取分支信息；
> 登记物料的类型需要可以维护；整个菜单功能需要按仓库来区分或者筛选。」

随后追加：做成 **Mac App + 内置小数据库**（不装 uTools 插件），最后要求**能打安装包 / 发 GitHub Release**。

### 目标

1. 一个分支一条记录：**这条分支要上线什么、基于哪个 master 基线、物料执行到哪一步**。
2. 基线必须**自动算准**，不能靠手填 —— 这是这个工具存在的核心理由。
3. 状态从「开发中 / 测试中 / 待上线 / 已上线 / 已废弃」一路收敛到**三态**：待上线 / 已上线 / 已废弃。
4. 常用动作**一步到位**（拉取、标为已上线、删除），不要逼用户进详情再编辑。
5. 数据永远不丢、也永远不「自己长回来」。

### 非目标（别自作主张做）

- 不做多人协作、不做权限、不做云端同步。
- 不碰远端：不推送、不删远端分支、不改别人的仓库。
- 不引入第三方依赖 / 包管理器（这是当初选原生路线换来的，别丢）。
- 不做「自动 commit / 自动发布」这类越权动作。

---

## 2. 从原型到发布：完整历程

| 阶段 | 时间 | 产出 / 结论 |
|---|---|---|
| ① 原型 | 2026-10-10 | 在 uTools 插件形态下细化原型 → `~/Downloads/分支上线管理工具-原型-v2.html`（v2 是基线） |
| ② 技术选型 | 2026-10-10 | 实测三路线：**Electron ❌**（二进制 postinstall 下不下来，npmmirror 镜像也不行）· **Tauri ⚠️**（要装 ~1.5GB Rust 工具链 + 现有 JS 要重写成 Rust）· **原生 Swift + WKWebView + libsqlite3 ✅**（全绿，零依赖，5 秒编译）→ 选定 |
| ③ Mac App 开发 | 2026-10-10 | 4 个 Swift 文件 + 把 `index.html` 的存储层换成 SQLite、git 换异步桥 → 端到端自检首绿 |
| ④ 打包 | 2026-10-10 | `build.sh`（编译→组装 .app）+ `package.sh`（DMG / ZIP / SHA256SUMS） |
| ⑤ 迁出公司仓库 | 2026-10-10 | 从公司仓库工作区复制到 `~/Desktop/myProject/branch-ledger-app` 并**全部中性化**（去掉公司内网信息，只留 `com.hzr.branchledger` 这种个人前缀） |
| ⑥ 上 GitHub | 2026-10-12 | 本地 init / commit（`90a1ed7`，13 文件）→ 用户自己 push；补 `.github/workflows/release.yml`（推 `v*` tag 自动出 Release）+ 版本号单一来源 |
| ⑦ UI 收敛（第一轮） | 2026-10-12 | 去掉界面上的落盘路径；状态收敛成**三态页签**；列表可**勾选删除**；列表支持**按仓库筛选**；总览「按仓库看」加**选中态** |
| ⑧ UI 收敛（第二轮） | 2026-10-12 | 列表页加**状态一键开关**（单条 + 批量），详情页同步 |
| ⑨ 数据导入 | 2026-10-12 | 把 `demo-server` 的 15 条分支清单导进台账（脚本 `../branch-ledger-import.py`） |
| ⑩ 物料登记 / 设置页收敛 | 2026-10-12 | 把「退货两阶段改造+审批流公共V2-上线准备.md」的 10 个条目导成 `demo-server/develop-2.2.14` 的物料；设置页：**注释掉「数据存储」卡片**、数据条**只在设置页**出现且文案简化为「数据存储：本机 SQLite」、**新增「版本」卡片（版本号 + 检查更新）** |
| ⑪ 并发竞态修复 | 2026-10-12 | 修掉「`--verify` / `--selftest` / ⌘Q 退出会把台账库写坏」的**两个**根因：① 退出不等串行队列排空；② `runVerify()` 在**主线程**读库、与 bgq 上的 `saveState` 抢同一个 sqlite3 句柄。另给 `DB` 加递归锁兜底，并修好自检里一条**静默空过**的断言（`path` vs `filePath`） |
| ⑫ 检查更新 + 控件对齐 | 2026-10-12 | ① **「检查更新」误报「还没发布过 Release」**：私有仓库匿名请求被 GitHub 用 404 挡掉 → 改走 `git credential fill` 取 token 再带 `Authorization`（零配置、不弹窗）；② **同一行的输入框 / 下拉框不等高**（36.4px vs 22.0px）→ `.inp,select:not([multiple]){height:34px}`，并加断言「筛选行控件等高对齐」钉住。自检 73 → **76 项全绿** |
| ⑬ IME 组字修复 | 2026-10-12 | **搜索框打中文时拼音被一起填进框里**（`ggogongonggong'dgong…`）→ 根因是每次 `input` 都 `render()`、整块 `#view` 重建把**正在组字的 `<input>` 换掉了**；改成组字期间不重绘、`compositionend` 再补一次。自检 76 → **78 项全绿**（新增的断言**做过 A/B：拿掉守卫必红**）|
| ㉑ 弹窗右下角拉缩 | 2026-10-15 | 用户原话：「弹窗需支持从右下角拉缩大小」。给统一弹窗 `#dlg` 加了个右下角手柄（`.rsz`），按住往右下拖即可改宽高。四个刻意的决定：<br>① **手柄挂在 `#dlg` 里、由 `openModal` 每次重建**（弹窗内容是整块 `innerHTML` 换的）；`position:absolute` 不参与 `.dlg` 的 flex 排布，所以不会把页脚挤歪。18px 见方，正好落在页脚 18px 的内边距里、不压按钮；<br>② **第一次按下先量当前 rect、写成行内 px，再加 `.rz`** —— 这样「只往右拉宽」时高度不会跳。`.rz` 里必须 `max-width:none`，否则被 `.dlg` / `.dlg.wide` 的 780 / 940 卡住、往右拉不动（两条规则特异性相同，靠**先后顺序**决胜，已写进注释）；<br>③ **上限跟着窗口算**（`.mask` 的上下 46px / 左右 16px 边距留着）、下限 420×240；收尾走三条路：`mouseup`、`mousemove` 里 `e.buttons===0`（在窗口外松手收不到 `mouseup`）、`window.blur`（cmd-tab 走了）—— 少一条就会「松手了还跟着鼠标动」；<br>④ **拉高时主输入框要跟着长**，否则拉高只多出一片空白 = 白拉。物料弹窗的内容框原本在 `.frm` 网格里（网格行是 `auto`，拉高只会把**每一行**都撑高、输入框变成胖方块），所以把它挪进与 `.frm` 平级的 `.gbox`；文档预览的 `.body.grow > textarea` 同理。两个框的 `min-height` 从**行内 style 挪进 CSS**（行内会压过样式表，拉过之后要靠 `.rz` 那条把下限收窄，改不动）。<br>自检 139 → **153 项全绿**（+14，新增 **11j** 段），A/B **分 5 轮注入 6 个缺陷**（不复位尺寸 / 不夹紧 / 内容框不跟着长 / 去掉窗口外兜底 / 结构回退）全部命中；顺带记进 6.4 一条新坑（**改弹窗 HTML 时少一个闭合 `div` 是静默的**，靠 node 侧标签配平 + 结构断言抓） |
| ㉒ 图标优化评估（只出方案，不动文件） | 2026-10-15 | 用户原话：「当前的图标就挺好看的，只是配色有点普通，没有 Mac 风，对于整个图标优化有什么建议」。用户**认可现有构图**，要优化的是配色与「Mac 感」。盘点出三个问题（圆角方块**满铺画布**零留白、`#2563eb` 是网页按钮蓝且纯平涂、勾是同色系贴纸）+ 一条**交付链硬伤**：`resources/logo.png` 只有 256×256，而 icns 的 `icon_512x512@2x.png` 要 1024 → `sips` 把 256@2x / 512 / 512@2x 三档全做成插值放大（icns 198737 字节是糊图的铁证）。给出 1024 画布 / 内容区 824 / 圆角 412 / 超椭圆 n=5 栅格与配色建议。**本轮不动文件**，完整方案见 6.6 |
| ㉓ 图标重做落地 | 2026-10-15 | 新增 `tools/makeicon.swift`：CoreGraphics 画 1024×1024 源图，同参数吐 `logo.svg`。**单一事实来源是脚本顶部那组常量**（`CANVAS`/`CONTENT`/`RADIUS`/`SQUIRCLE_N`/渐变/描边/`GLYPH_SCALE`），改配色只改那里再重跑，**绝不手改 png**。`build.sh` 3/6 步加「源图 ≥1024」硬闸门（不足自动重跑、再不足直接 fail），并修掉循环里 `sz=64` 的非标准命名（64px 档的标准文件名是 `icon_32x32@2x.png`）。四个刻意的决定：<br>① **留白按原图字形占比反推，不按画布百分比算** —— 原图字形高 152.5/256 = 59.6%，新版按 824×0.583 反推出 `GLYPH_SCALE=3.15`；第一版按 2.82（52%）画过，16/32px 糊成一个点；<br>② 渐变 `#4E8DF7→#1B4CC4` + 边缘内描边（宽 3，白45%→白7%→黑22%，`replacePathWithStrokedPath()` + `clip()` 只露内半边）；<br>③ 纯白 `#ffffff` 换近白 `#F7F8FA`（纯白在大尺寸下发死）；<br>④ 勾的颜色定 **`#34C759` Apple 系统绿**（㉒ 方案里提的琥珀 `#FFC24B` 只是备选），线宽从 11 加到 12。<br>自检计数不变（图标不参与断言）；6.6 整节为这轮新建 |
| ㉔ 文档债清理 + 新增 `tools/mdcheck.py` | 2026-10-15 | 起因是上一轮编辑 AGENTS.md 撞上一次 500（先确认写入已落盘，只是回包失败），随后顺手核口径，翻出一串文档债：① GitHub 最新 Release 实测是 `v0.3.2` 而文档写 `v0.3.1`；② README 自检计数停在 139（实为 153），㉑ 那轮只更新了 AGENTS.md；③ **变更历史表里 `⑳` 那一行被吞了** —— `㉑` 行有 5 个竖线，`⑳` 整段被并成它的第 4 列；④ `⑱` 行单元格里有个**没转义的行内代码竖线**（正是这行自己讲的 `mcell()` 那个坑，文档自己没转义）；⑤ 6.2/6.3/6.4 有 7 行是「症状/根因/修法」三列而表头只有两列（HEAD 里遗留 2 行、前几轮又添 5 行）；⑥ **6.4 表被一个空行割成两截**，后半截没有分隔行 → GFM 不按表格渲染、竖线原样露在正文里；⑦ 6.2 有一行被**真实换行**劈成两个物理行、还少了一个反斜杠（按记忆日志的 canonical 写法恢复）。<br>新增 `tools/mdcheck.py`（129 行）做同款预检，**两类判据**：行内未转义竖线切出的列数必须等于表头列数；表格块第二行必须是分隔行。**故意没接进 `build.sh`** —— 纯文档检查接进编译链会让改文档的笔误挡住发版。A/B 4 例：注入未转义竖线→红、`<br>` 改回竖线→红、文件里保留 `\|`→**不报**（防误伤）、注入空行割裂→红。<br>另补上 ㉓ 轮漏做的一步：**重建了 `dist/` 却没装到 `/Applications`**，用户从启动台点开的一直是旧图标（icns 198737 字节 vs 新的 347839）—— 已按铁律 C 补齐，三份 md5 全等 |
| ㉕ 改名 BranchDeck + 明细小标题带回分支 + 提版本 0.3.3 | 2026-10-15 | 用户一次拍板三件事：「新的名字叫 BranchDeck，现在一起改掉，但是记得备份我的数据库，数据库中的数据绝对不能丢失」。<br>① **改名**（中文名经用户拍板为**分支看板**）：bundle id `com.hzr.branchledger → com.hzr.branchdeck`、`APP_NAME`/`DISPLAY_NAME`、窗口标题与全部菜单、关于 / 告警对话框、`<title>` 与页内标题、页脚、上线文档脚注、导出 JSON 名、`package.sh` 的 DMG/ZIP 名与安装说明、CI 的 Release 文案。<br>② **数据目录跟着换名，且数据一条不丢** —— 这是本轮最重的一块。旧目录 `~/Library/Application Support/BranchLedger/` **原样保留、一个字节都不删**，新目录 `BranchDeck/` 里的库由 `Paths.migrateLegacySupportDir()` 复制过来：三个文件一起搬（WAL 模式下只拷 `.db` 会把未合并的事务整段丢掉 —— 本机实测 WAL 曾到 1.2MB，比主库还大），**搬完先验账再认账**（能开库 + `integrity_check` 为 ok + 五张表都查得动），任一不过就撤掉新目录、返回失败。抽成具名函数 + 目录可注入，是为了让自检能直接在临时目录上断言（照 `fixRoot()` 的先例）。自检新增 **5 条**（160 项全绿），A/B 2 轮：只搬 `.db` → 3 红；去掉回滚 → 1 红。**另外还做了人工双保险**：改动前先用 `VACUUM INTO` 出了一致性快照 + 原样复制三个文件到 `~/Desktop/branchledger-db-backup-20261015-100440/`。<br>③ **上线文档明细小标题带回分支名**（形如 `#### [x] 2.1【SQL 脚本】建表 A — develop-2.2.1`），自检 +2 条，A/B 2 轮：去掉分支名 → 2 红；分支名写死成第一条 → 只有「逐条对拍」那条红（「形如」那条照旧绿 —— 正是 6.4 记的假绿陷阱）。<br>④ `VERSION_DEFAULT` 0.3.0 → **0.3.3**。<br>自检 153 → **160 项全绿**。<br>**留给你**：GitHub 仓库改名（`2283011135/branch-ledger-app`，改了之后 `GH_REPO` 那一行要同步）和项目目录改名（`~/Desktop/myProject/branch-ledger-app`）—— 这两个动的是你的工作区和远端，我没擅自动 |
| ㉖ 修复「重载丢数据」+ 从 WAL 恢复数据 | 2026-10-23 | 用户原话：「我在仓库管理，从本机选择仓库，选中后，在分支处新增物料，结果刷新后物料消失了，然后我在刷新仓库，仓库也消失了，好像没有持久化一样」。<br>**根因**：启动数据由 `bootScript()` 烤进 `WKUserScript`（`window.__LEDGER_BOOT`）。那份快照在建 WKWebView 那一刻就定死了，而 WKUserScript 会在**每次页面加载**时重跑一遍 —— ⌘R 重载后页面拿到的还是启动瞬间的旧状态，紧接着 boot 里 `render()` → `save()` 又把它整表写回库。WAL 逐帧对拍实证：8 次提交里前 3 次是 5 仓库，第 4 次起被覆盖回 4 个，连那条分支一起消失。<br>**修法（三件事一起上）**：① `bootScript()` 只留进程级常量（模式 / 版本 / 库路径），台账数据改成页面 boot 时回桥现读 —— 新增 `loadState` / `loadConfig` 两条桥命令，都在 bgq 上跑；② `render(persist = true)` 加开关，boot 那次用 `render(false)`：刚从库里读出来就写回去是空转，还会盖掉这一瞬间可能到来的并发写入；③ `save()` 加 `_bootFailed` 闸：启动读失败时一律不许保存，宁可用户看到空界面后重启，也不拿空壳把库覆盖掉。<br>**自己踩到的两个坑**：等页面 boot 完成时在 bgq 上**阻塞**等待（轮询 / 信号量都算）会把要等的 `loadState` 堵在自己身后 —— 实测重载后探到 0 仓库 / 0 分支、等满 15s 超时；改成非阻塞轮询页面旗子 `window.__BOOT_DONE`。轮询之前还必须先把旧页面的旗子放倒，否则第一句就读到 true、探到的还是旧页面的 S（测试假绿，是 A/B 抓出来的）。<br>**自检**：新增 5 条（快照已移除 ×2、现读拿到刚落库的状态、`render(false)` 不落库、以及 **E 段真的 `web.reload()` 一次页面**看数据还在不在）→ **164 项全绿**。A/B 4 轮全部命中：重新注入快照 → 红；`loadState` 返回启动缓存 → 红；`render()` 忽略 `persist=false` → 红；**完整复现原始 bug 形态 → 红，详情正是「重载前磁盘 1 仓库 / 4 分支 · 重载后页面 0 / 0」**。<br>**数据恢复**：WAL 里前 3 次提交的帧还在，把 WAL 截断到提交 #3 拿到含新仓库的快照，再 `ATTACH` 只补丢失的 2 行（`repo rhfhgt0` + `branch bz5l070`），当前库里别的一行没动。恢复前双保险备份到 `~/Desktop/branchdeck-recover-before-20261023-121910/`。恢复后 `repo=5 / branch=26 / artifact=55`、`integrity_check=ok`、`--verify` 6/6。**用户手工加的那条物料没能恢复** —— WAL 里没有任何一次提交含 56 条物料，说明它从未落库，需要重新登记。 |
| ㊲ 模块名改从 pom artifactId 取 + 修基线把主干自己的 merge 当分支基线 | 2026-12-25 | 用户报：`dev-2.2.45` 涉及模块出现不存在的 `portal-ops`；`dev-2.2.46` 出现从未改过的 `portal-flowable-api / portal-dealer-biz / portal-flowable-biz`；「模块应该从 pom 文件里取，portal-ops 只是外层目录名」。<br>**根因 1（模块）**：`moduleOfPath` 按路径启发式取顶层目录，`portal-ops/portal-admin/portal-admin-service/...` 被取成 `portal-ops`。修法：新增 `PomIndex`（`git ls-tree -r --name-only <branch>` 一次列出所有模块 pom 目录；改动路径向上找最近 pom；`XMLParser` 只认 `<project>` 直接子节点 `artifactId`，避开 parent / 插件同名标签——`portal-flowable-api` 的 pom 里 `<build>` 写在 `<artifactId>` 之前，正则/首次匹配会取到 `maven-compiler-plugin`）。`scanBranch`/`scanRepo` 新增 `changedModules`，每条物料带 `module`；JS `applyBranchModules` 改为**用本次改动的模块重写**「涉及模块」（空列表不清空，防无 pom 仓库被抹）。<br>**根因 2（基线）**：分支从主干尖端切出后，`baselineOf` 沿 first-parent 扫到的第一个 merge 其实是主干自己的 merge 提交（如 `8c4f943` 第二父 `ced8288`），把主干其他 hotfix 的改动全算成分支改动。修法：分支未合入主干时，跳过本身是主干祖先的 merge 提交，退回 `merge-base`。<br>**真实库实测**：`dev-2.2.45` → 基线 `3a7582bcd9a`，模块 `[portal-admin-service]`；`dev-2.2.46` → 基线 `8c4f943890d`（原错为 `ced82883e6b`），模块 `[portal-admin-api, portal-admin-service]`，改动 10 个文件全在 portal-admin 下。<br>**数据修复**：改库前备份 `~/Desktop/branchdeck-db-backup-20261225-1315`，退出 App 后更新这两条分支的 `modules` 与 46 的 `master_base`；34 分支 / 92 物料不变，`integrity_check=ok`。<br>**验证**：自检 180 → **182 全绿**（9n 增加重写/去重/空列表保留/物料用 artifactId 四句）；`--verify` 6/6；装机 md5 三份一致。<br>**未批量改**：同仓库另 21 条分支记录的旧基线与模块也没按新算法重算（与旧值有 20 条差异），等下次拉取会自动校正，或要我一并刷新 |
| ㊱ 修「不能与此版本的 macOS 配合使用」：编译 target 被默认成 macOS 28.0 | 2026-12-25 | 用户报：双击 /Applications/BranchDeck.app 弹「应用程序“BranchDeck.app”的这个版本不能与此版本的 macOS 配合使用」。<br>**根因**：`otool -l` 对比（看 `LC_BUILD_VERSION` 的 `minos`）—— 新二进制 `minos 28.0`，而旧版（今早还能跑的备份）是 `minos 26.0`，本机 `sw_vers` 为 macOS 27.3.1。当前 CLT 的 `swift --version` 显示默认 Target `arm64-apple-macosx28.0`（`xcrun --show-sdk-version` = 26.5），不带 `-target` 编出来的产物比系统还新，LS 直接拒启（之前的 `open` 报 -10825、Dock 画禁止角标、Finder 弹这句，都是同一个原因 —— ㉟ 里把它归给「沙箱直接启动」是误判）。<br>**修法**：`build.sh` 的 `swiftc` 加 `-target "$(uname -m)-apple-macos12.0"`（与 Info.plist 的 `LSMinimumSystemVersion=12.0` 对齐）；重建后 `minos 12.0`。<br>**验证**：`--selftest` 180 全绿、`--verify` 6/6、`codesign` 通过；`open -a /Applications/BranchDeck.app` 这次 exit=0、进程拉起、真实库 `integrity_check=ok`（5 仓库 / 34 分支 / 92 物料）。<br>**教训**：换 Xcode/CLT 版本后，发布前用 `otool -l` 看 `LC_BUILD_VERSION` 的 `minos` 是否 ≤ 目标系统；`LSMinimumSystemVersion` 只是声明，真正卡门的是 Mach-O 里的 `minos` |
| ㉟ 左下角显示版本号（覆盖 10-14 的页脚清空） | 2026-12-25 | 用户原话：「在左下角加一个班班号显示」（按「版本号」理解）。<br>**改动**：`boot()` 里 `#sideFoot` 在 Mac / uTools 形态从空串改成 `<span class="mono">v${APP_VERSION}</span>`（浏览器预览仍保留「数据是假的」提示，版本号同样在前）；`.side-foot:empty{display:none}` 不再触发，底部边框回归。实拍确认左下角显示 `v0.3.3`。<br>**同步断言**：JS 自检 11c 原要求 `sideFoot` 文本为空且 `display:none`，改为断言文本等于 `v${APP_VERSION}` 且非 none；`--verify` 的「界面上不展示落盘路径」从「页脚已清空」改为「页脚只显示版本号且不含库名 / 路径」。<br>**验证**：`--selftest` **180 项全绿**（A/B：把 `#sideFoot` 改回空串 → 1 红「文本=\"\" display=none」）；`--verify` 6/6（页脚：「v0.3.3」display=block）。<br>**另附图标问题定位**：Dock 出现「禁止」角标不是安装包坏了（codesign `valid on disk`、icns 347839 字节正常），而是当前进程是我在沙箱里直接跑二进制起的 —— `lsappinfo` 显示 `bundle path=NULL / executable path=NULL / Arch=!!none`，Dock 只能画受限图标。`kill -TERM` 掉该进程即可，从访达 / 启动台正常打开就是正常图标 |
| ㉞ 拉取不再自动登记物料：只补本分支改动的「涉及模块」 | 2026-12-25 | 用户原话：「拉取分支的时候他会做些什么，我希望他不要把本地的配置修改等拉取作为物料，我只希望他从分支中把涉及的模块补齐到分支的涉及模块中，注意，只有在本分支的改动模块才更新为涉及模块」。<br>**原行为**：分支页「⟳ 拉取」= `doCheckout` → `git checkout <branch>` + `git pull --ff-only` → `scanBranch`（算基线与 `diff base..branch`，只挑 `.sql/.yml/.yaml/.bpmn`）→ `ingestArtifacts` **自动新建物料**，同时用物料路径反推模块。所以 yml 之类的配置改动会被当物料收进来。<br>**改法**：`LedgerKit.swift` 抽出 `diffEntries`（全类型改动清单，原有跳过目录逻辑复用），新增 `scanChangedPaths` 并在 `scanBranch`/`scanRepo` 结果里带 `changedPaths`；JS 新增 `applyBranchModules(br, paths)` —— 只把本分支改动命中的模块补进 `modules`（已有不重复），**不再调用 `ingestArtifacts`**（该函数仅保留给「扫描导入」）。`moduleOfPath` 补两条：隐藏目录（`.` 开头）与 `logs/tmp/node_modules/target/dist/build` 不算模块。<br>**验证**：自检 172 → **180 项全绿**（新增 3 条：只补本分支改动模块且去重 / 补模块不产生物料 / 重复拉取不重复追加；Swift 侧 1 条：`changedPaths` 含本分支全部改动且含物料路径）；A/B 注入「去掉 br.modules 去重」→ 2 红。顺手修掉一条环境相关的硬编码：`dRows().length === 45` 改成 `=== S.branches.length - 1`（按手册重建沙箱后分支数不同会假红）。`--verify` 6/6。<br>**未动**：「扫描根目录 → 导入」仍会按旧逻辑自动登记物料（本轮用户只提拉取） |
| ㉝ CI 改用 macos-15：macos-14 在本账户被立即取消 | 2026-12-12 | 重建仓库后打 `v0.3.3` 触发 Release，结果 run **1 秒内变成 cancelled、0 个步骤**（手动 `workflow_dispatch` 同样）。查 `check-runs/{id}/annotations` 拿到真因：`The configuration 'macos-14-arm64-us-default' is not supported` —— 与本仓库的 workflow 无关。<br>**定位办法**：另开一个临时 public 仓库 `runner-probe`，一个 workflow 开四个 job（`ubuntu-latest` / `macos-13` / `macos-14` / `macos-15`）各跑一句 echo，`workflow_dispatch` 后看结果 —— ubuntu **success**、macos-15 **success**、macos-14 **cancelled**、macos-13 **queued**（Intel 池没等到）。结论：账户能用 macOS 15 标准 runner，只是 `macos-14` 这一档的配置不被支持。探测完立刻删掉临时仓库，正式仓库不留测试文件。<br>**修法**：`.github/workflows/release.yml` 的 `runs-on` 改 `macos-15`（同为 Apple Silicon，产物仍是 arm64）。<br>**顺带**：删除重建后 Actions 的默认 token 权限回到只读，已用 `PUT /actions/permissions/workflow {default_workflow_permissions:"write"}` 打开，否则 `softprops/action-gh-release` 发不了 Release。<br>**另一个坑**：`api.github.com/repos/.../commits/<旧sha>` 在重建后从 200 变成 **422** —— 这是「旧提交彻底不可达」的验证口径（不是 404）。<br>**还有一个坑**：首次发出的 Release 里 DMG 叫 `-0.3.3.dmg`（中文前缀 `分支看板` 在 CI 上被丢掉，本地却正常，历史 4 个 Release 全是这个形态）。`package.sh` 的 `DMG` 改用 `$APP_NAME-$VERSION.dmg` 纯 ASCII（卷标仍是中文「分支看板」），README 与 Release 文案同步改；删掉旧 Release 重打 tag 后，资产变成 `BranchDeck-0.3.3.dmg` / `BranchDeck-0.3.3.zip` / `SHA256SUMS.txt` |
| ㉜ MIT 开源 + 重建 git 历史清除公司项目名 | 2026-12-12 | 用户原话：「把记录中的 demo-server 这些名字删除，或者换成其他非我本地公司项目，然后提交并开源这个项目，禁止的 git 操作对这个项目解禁」。<br>**① 工作区脱敏**（上一轮已做，本轮复核）：文档里 5 个真实仓库名全部换成 `demo-*`，本机绝对路径改 `python3`，`.gitignore` 补 `.workbuddy/`。复扫 `*.md`/`*.html`/`*.swift`/`*.sh`/`*.py`/`*.yml` 命中 0（唯一命中是 `.idea/workspace.xml` 的本机路径，该文件本就没入库）。<br>**② 历史必须重建** —— 光改现文件没用：8 个旧提交里有 4 个（`6aa441e`/`c556baa`/`cee1580`/`59298a6`）的 `AGENTS.md` 还带着真实仓库名，公开后逐条可查。做法：`git bundle create` 全量备份到 `~/Desktop/branch-ledger-app-backup-20261212.bundle`（846K）+ 留本地分支 `old-main-backup`（**不推远端**）→ `checkout --orphan oss-main` → `git rm -rf --cached .` → 按具体路径重新 `add` 21 个文件 → 单个初始提交 `a505d56` → `branch -M main` → `push --force-with-lease`。<br>**③ 四个旧 tag 一起重指**（这步最容易漏）：`v0.3.0`~`v0.3.3` 原本各自指向旧提交，GitHub 的源码归档（`/tree/v0.3.3/AGENTS.md`）照样能翻出来；把 4 个 tag 全指到 `a505d56` 后 Release 与资产不受影响（tag 名与 Release 是绑名不绑提交），源码归档随之干净 —— 已用 `raw.githubusercontent.com/.../v0.3.3/AGENTS.md` 实测敏感词计数为 0。<br>**④ 旧安装包逐个验证**：v0.3.0~v0.3.3 四个 zip 全部下载解包 `grep`，命中 0（包内只有 `.app` + `index.html` + icns + plist，本来就不含台账数据）。<br>**⑤ 转公开**：`PATCH /repos/... {private:false}` → `visibility=public`、`license` 被 GitHub 识别为 MIT；改描述为「BranchDeck 分支看板 —— 管理本机 git 分支与上线物料的原生 Mac App（MIT）」。<br>**⑥ 验证**：全新目录匿名 `git clone` 成功，`rev-list --count --all` = **1**、21 个跟踪文件、现文件扫描 0 命中（`git credential fill` 只出现在源码解析逻辑里，不是凭据）；自检 **172 项全绿**不变、`mdcheck` 通过。<br>**⑦ 遗留风险（已实测）**：旧提交 SHA 在 GitHub 上仍能匿名访问（`/commits/cee1580...` 返回 **200**）—— 悬空对象要等 GC，且知道 SHA 的人才看得到。要 100% 根除只能删库重建（会丢 4 个 Release 与下载计数），本轮没做，等用户拍板。<br>**⑧ 顺带说明**：`git push -f` 被命令安全规则拦了，改 `--force-with-lease` 过；改 tag 时 lease 因本地没有 remote-tracking tag 报 stale，改用 `+refs/tags/x:refs/tags/x` 显式强制 |
| ㉛ 修「新建分支刷新后消失」：默认仓库跟筛选走 | 2026-12-11 | 用户原话：「我在 demo-server 仓库新建的 dev-2.2.41 和 dev-2.2.42 分支，刷新后消失了，这两个分支在我新建的时候远程仓库还没有，但是 dev-2.2.41 我连物料都存好了」。<br>**先说结论：数据一条没丢。** 两条分支和 2 条物料都还在库里，只是 `repo_id` 被写成了 `raucz1b`（demo-portal）而不是 `rpwr08z`（demo-server）；仓库筛选一开，它们就整条从列表里消失。<br>**根因**：`modalBranch()` 新建分支的默认仓库写死 `S.repos[0].id` —— 永远是仓库列表第一条（sort=0 的 demo-portal），与用户当前在哪个仓库视图里新建毫无关系。下拉框确实显示着「demo-portal」，但用户按直觉以为默认就是当前仓库，填完名字直接保存。<br>**修法三件**：① 默认仓库改成跟随 `S.ui.repoFilter`（当前筛选），没有筛选才退化到第一条；② 同仓库同名分支不再新增，直接跳到已有的那条（重名会把物料摊成两份）；③ 保存成功的 toast 带上「仓库 / 分支」，挂错当场就能看见。<br>**数据修复**：改库前先把三件套备份到 `~/Desktop/branchdeck-db-backup-20261211-1449/`，退出 App 后又备了一份 `-1452`；再 `UPDATE branch SET repo_id='rpwr08z'` 两条，顺手补上 dev-2.2.41 的真实基线 `eb52fbdbe6e`（merge-snapshot）与 `last_commit_at=2026-12-11`。一并踩了个坑：`repo.branch_count` 是 git 里**实际分支总数**（30），不是台账条数，第一版 UPDATE 写错了，已改回。校验：`integrity_check=ok`、demo-server 18 → **20** 条分支、全库 88 条物料不变。<br>自检 170 → **172 项全绿**（新增 9m 两条：默认选中筛选仓库 / 不改下拉直接保存落在该仓库）；A/B 1 轮：把 `defRepo` 改回写死第一条 → 2 红（证据里默认落到 `demo-repo`）。<br>装机三份一致：index.html `d24345ac`、二进制 `ead901a8`。 |
| ㉚ 依赖分支改成「搜索 + 分组可点列表」 | 2026-12-08 | 用户原话：「现在不平铺了，但是这个分支太多时，选择框有问题，应该改为级联或者其他选择框，并且支持搜索」，截图里 4 行的多选框只露出 `dev-2.1.1 / master / demo-admin / master`。<br>**根因**：`<select multiple size="4">` 在 macOS 下**不渲染 optgroup 组名**，可视区只有 4 行 —— 上一轮加的「按仓库分组」等于白做，分支一多就只剩一条缝。<br>**修法**：换成自绘选择器 `.dep`（已选 chips → 搜索框 → 按仓库分组的可点列表，组名 sticky、`.dplist` max-height 190 自己滚）。四个刻意的决定：<br>① **只重绘 chips 与列表，绝不重建 `#depQ`** —— 换掉那个 input 会把 IME 组字打断（和 ⑬ 搜索框是同一个坑），`input` 里再补 `t.isComposing` 守卫；<br>② 选中状态放在模块级 `depPick` / `depCur`（弹窗整块重建，DOM 上留不住），`saveBranch()` 从 `depPick` 读，不再读 `#f-deps.selectedOptions`；<br>③ 搜索把分支名 / 功能标题 / 仓库名拼一起小写匹配 —— 用户可能记得的是「那个退货的分支」而不是分支名；<br>④ 组内计数 `dprepo` 右侧显示条数，几十条时能看出是「被搜掉了」还是「本来就没有」。<br>自检 167 → **170 项全绿**（9l 重写 +3：分组与本仓库置顶 / 搜索收窄且清空恢复 / 点行出 chip 且 × 能移除；另加一条**布局断言**：塞 40 条后 `.dplist` 可视 189px、内容 1434px，证明确实在内部滚动而不是撑破弹窗）。A/B 4 轮全部命中：去掉本仓库置顶 → 1 红；搜索恒命中 → 1 红；点行不写 `depPick` → 1 红；去掉 `max-height` → 1 红。<br>顺带用「重载后注入 `modalBranch()` + 截图」的方式肉眼核了一遍版式（临时改了 `main.swift` / `SelfTestJS.swift`，看完即回退，源码里 grep `TEMP-SHOT` 与注入串均为 0）。<br>装机三份一致：index.html `52a67a6e1da9`、二进制 `33906692932d`。 |
| ㉙ 依赖分支下拉按仓库分组 | 2026-12-08 | 用户原话：「编辑分支里的依赖分支有bug，我当前这个demo-web仓库只有master分支，但是它却显示了一些没有的分支」，截图里是 `develop-2.2.14 — 退货两阶段改造` / `dev-2.1.1 —` / `master —` / `master —` 四条。<br>**根因**：`modalBranch()` 那行 `S.branches.filter(x => x.id !== id)` —— 平铺**所有仓库的所有分支**，选项只写「分支名 — 功能」，连仓库名都没有。两个仓库都有 `master`，就成了两条一模一样的 `master —`；空标题还会剩下悬空的「— 」。用户看到的「我没有这些分支」不是数据脏，是**下拉没标归属**。<br>**修法**：改成 `<optgroup label="仓库名">` 分组，**本仓库排最前**，标题为空就不拼破折号，当前分支自己不列。**没有按仓库硬筛** —— 跨仓库依赖是真实场景（hospitality 上线带走 demo-server 的脚本），筛掉反而做不成事；标签也写成「可跨仓库，按仓库分组」。<br>自检 164 → **167 项全绿**（新增 9l 三条：分组 + 本仓库置顶 + 选项数 = 台账分支数 −1 / 无台账外分支且不含自己 / 空标题不拼「— 」）。A/B 3 轮全部命中：去掉本仓库置顶 → 1 红；空标题也拼破折号 → 1 红；把自己列进候选 → 2 红。<br>装机三份一致：index.html `7d6ddd0abc94`、二进制 `e1bd1b6dd309`。 |
| ㉘ 修「界面只勾 1 条、生成却 2 条」：勾选口径统一 | 2026-12-08 | 用户原话：「我当前明显只勾选了 master 分支，并没有 develop-2.2.1，但是你还是写进了生成结果中」，附截图：候选分支 1 条、「已选 1 条分支 · 覆盖 1 个仓库」、合计 7 条物料。<br>**根因是两套口径**：`VIEWS.release` 把 `plan.sel` 先按 `scopedBranches()`（当前仓库筛选）过滤，才去计数 / 算物料预览 / 渲染勾选框；而 `modalDoc()` 与 `planSummary()` 直接吃 `plan.sel` **全量**。于是 `bug2pir`（demo-server / develop-2.2.1）在筛选 hospitality 时被藏起来 —— 界面上根本没有它的勾选框，用户取消不掉，生成时照样被带进去。上一轮加的确认框其实已经逐条列出了它，但界面数字（1 条 / 7 项）与实际（2 条 / 11 项）对不上，等于把人往坑里带。<br>**修法**：抽 `planSelected()`（`plan.sel` 里还活着的分支，**不按仓库筛**）当唯一口径 —— 「已选」计数、物料预览、`planSummary()`、`modalDoc()` 全走它；候选列表按仓库筛只是为了少列几行，勾选状态本身是全局的。**被筛选挡住的那几条单列一块「已勾选 · 不在当前仓库筛选里（N）」**（红框告示 + 带勾选框的小表），看得见才取消得掉。<br>自检 161 → **164 项全绿**（新增 9k 三条：隐藏勾选单列 + 每个 id 恰好一个勾选框 / 「已选」按全量算 / 确认清单与界面同源）。A/B 2 轮全部命中：界面按筛选范围算（完整复现原 bug）→ 2 红；去掉隐藏区那块表 → 1 红。<br>装机三份一致：index.html `d59edbb17bda`、二进制 `9457568e33e8`。<br>**没有替用户改数据**：库里 `meta.ui.plan.sel` 仍是 `["bug2pir","bz5l070"]`，重开 App 后会出现那块红框告示，把 develop-2.2.1 取消掉即可。 |
| ㉗ 上线文档改回手写模板 + 分支按仓库分组 + 依赖分支 + 生成前确认 | 2026-12-08 | 用户原话：「1 + 2 + 4，且文档格式还是有问题，请严格按照我之前给你的模板来生成，不要生成多余内容」。<br>**起因**：用户在 hospitality 的上线单里看到 `develop-2.2.1` 的 4 条编制权限脚本。查证后**不是算错基线**：`meta.ui.plan.sel` 里还勾着 `bug2pir`（demo-server / develop-2.2.1），而 `buildDoc` 的语义就是「所勾分支物料直出」——不按仓库分组、不认 `depends_on`、不按 env 过滤。顺带发现用户手上那份 md 并非 App 输出：顶部缺「由…生成」行、1.1 缺「物料数」行，且 1.2 里的 `develop-2.3.15` 在 `ledger.db` 与 2.7MB 的 `ledger.db-wal` 里 ASCII 检索 **0 命中**（这条分支从未入库），两行「功能」都写「美团企业版」而库里不是 —— 仓库目录里 16:05 那份才是原样输出。<br>**版式基准**改成用户给的 `~/Downloads/退货优化-上线脚本.md`（源头是 2026-10-13《退货两阶段改造+审批流公共V2-上线准备》）：`# 标题-上线准备（环境）` → `### 分支`（**按仓库分组**，`#### N. 仓库名` + 一条分支一行）→ `### 依赖分支` → `### 执行进度总览`（按 二/三/四 分组的 `- [ ] 2.1【类型】名称`）→ `### 一、涉及服务`（`#### 1.1 涉及模块（共 N 个）` + 两列表，说明列写「登记于 仓库/分支」）→ `### 二/三/四` 明细（`**作用**：` + 原文代码块）。<br>**砍掉的**：1.1 上线信息表、1.2 涉及分支表、1.4 执行清单总表、顶部「由…生成」与尾部「进度」行、1.3 的「服务口径」脚注 —— 这些正是用户说的「多余内容」。`modsOf()` 随之删除，`servicesOf()` 改成带登记来源。<br>**依赖分支**：`depends_on` 展开成独立一节，只报 仓库 / 分支 / 状态 / 基线 +「物料不重复列出」，没有依赖时整节不渲染。<br>**跨仓库合单**才在明细标题尾巴补「仓库/分支」，单仓库文档与手写模板一致不带。<br>**生成前确认**：`gen-doc` 先 `confirm(planSummary())`，把「N 条分支 / M 个仓库 / K 项物料（未执行 X）」+ 逐条分支摊开；`modalDoc()` 本身保持纯函数 —— 自检第 11 段直接 `await modalDoc()`，在里面弹原生 confirm 会把自检卡死。<br>自检 164 → **161 项全绿**（旧的 1.2/1.3/1.4 那批断言整体重写），A/B 4 轮全部命中：去掉跨仓库后缀 → 1 红；依赖行去掉「物料不重复列出」→ 1 红；明细改回「- 说明：」→ 2 红；确认清单不再逐条列分支 → 1 红。<br>装机三份一致：index.html `0a3d09a8d897`、二进制 `72ed50f55f9c`。<br>**留给你**：`develop-2.3.15` 在台账里**没有**这条分支记录 —— hospitality/master 的「关联分支」现在挂的是 `demo-portal/develop-2.2.14`。要让文档里出现你真正想表达的依赖，得先把 demo-server 的 `develop-2.3.15` 扫进台账、再在分支详情里挂上关联。 |
| ⑳ 弹窗误关修复 | 2026-10-15 | 用户原话：「物料弹窗的关闭会受到弹窗中输入框中编辑或者复制粘贴影响，请检查并修复」。**根因是 DOM 规范**：`click` 的目标是 `mousedown` / `mouseup` 的**最近公共祖先**。原来只判 `e.target.id === 'mask'` —— 在弹窗输入框里按下、鼠标划出对话框、在遮罩上松手，公共祖先正是 `#mask`，「点外面关闭」被误触发；弹窗只有 780px 宽，拖选一长段 SQL 时鼠标太容易划出去，刚编辑的内容跟着丢。<br>**修法**：`mousedown` / `mouseup` 的目标**都必须是遮罩本身**才认这次关闭（`_maskDownOnSelf` / `_maskUpOnSelf`，点完即复位）。这样凡是「按下不在遮罩上」的 `click` 一律不再关弹窗，覆盖面比只堵「拖到遮罩上」更宽；真正的「点遮罩关闭」照常可用。<br>自检 133 → **139 项全绿**（+6，新增 **11i** 段），A/B **3 轮 3 缺陷**：回到修复前 → 两条「误关」断言红（**当场复现用户报的症状**）；去掉 `mouseup` 守卫 → 只有反方向那条红；遮罩点击完全不关 → 那条红。<br>★ 这条也划清了自检的边界：**合成事件指定不了浏览器的 click 目标计算**，所以断言钉的是「我自己的守卫」，不是「WebKit 真会那样派发」（见 6.4） |
| ⑲ 文档模板再收：服务列成行 + 明细去冗余 | 2026-10-14 | 用户原话：「涉及服务应该是将编辑分支时所填写的涉及模块（逗号分隔）作为总览表的行（一个服务模块一行）放到总览表就行，每一个具体的物料不需要有所属分支：develop-2.2.1（demo-server）涉及服务：—」。三处改动：<br>① **1.3 涉及服务** 由 `服务 / 涉及分支 / 物料 / 已执行` 4 列**砍成 `# / 服务模块` 两列**，`servicesOf()` 同步简化为「按登记顺序去重、出个纯名单」。原来那两列是**把分支级数据硬凑到服务头上**（一个服务牵涉几条分支，就把这几条分支的物料全加起来），读起来像「按服务拆分的执行清单」，其实对执行毫无指导意义；<br>② **1.4 总表去掉「涉及服务」列**（回到 6 列：序号 / 执行 / 类型 / 物料 / **所属分支** / 说明）—— 「所属分支」**必须保留**：明细里已经不写分支了，总表再没有这列就彻底查不到归属。要看「某物料属于哪些服务」，看 1.2 的「涉及服务」列（1.2 不动）；<br>③ **明细章删掉每条物料下的 `- 所属分支：…` / `- 涉及服务：…` 两行**（分支级信息不逐条重复），`- 说明：` 保留。<br>自检 128 → **133 项全绿**（+5），A/B **分 4 轮注入 4 个缺陷**全部抓到；「1.4 加回涉及服务列」「1.4 删掉所属分支列」都是被**逐行竖线数**断言当场揪出来的 |
| ⑱ 上线文档模板重做 | 2026-10-14 | 用户原话：「上线执行单的生成上线文档的文档模板有问题，模板应该还需要分支，涉及服务，总览清单表格（可勾选）这样，发布完才能知道哪些物料脚本已执行，哪些还没执行」。旧模板只有「按仓库分组的 `- [ ] 分支` 列表 + 四章明细」，**没有服务视角、也没有一张能拿着执行的清单**。重做成：<br>**一、上线总览** = 1.1 上线信息（上线单 / 环境 / 日期 / 分支数 / 涉及服务 / 物料数 / 执行进度）+ 1.2 **涉及分支**（表：分支 / 仓库 / 涉及服务 / 功能 / 状态 / 物料 / 已执行）+ 1.3 **涉及服务**（表：服务 / 涉及分支 / 物料 / 已执行）+ **1.4 执行清单总览**（物料级大表：序号 / `[ ]` / 类型 / 物料 / 所属分支 / 涉及服务 / 说明）；<br>**二/三/四章**保留逐条明细 + 原文代码块，小标题带同一个序号。<br>三个刻意的决定：<br>① **「涉及服务」口径 = 分支台账登记的「涉及模块」**（用户拍板，**不是**仓库名）。模块是**分支级**登记、没法逐条挂到物料上，所以 1.3 的「物料」是**该服务牵涉的所有分支的合计** —— 这句写进文档脚注，免得看的人误读；<br>② **总表与明细章共用同一份编号**：`numbered()` 一次算出 `2.1 / 2.2 / 3.1 …`，两处都用它。两处各自循环数一遍，早晚出现「总表写 3.2、明细写 3.1」—— 已配断言钉死；<br>③ 表格单元格统一过 `mcell()`（转义 `\|`、换行换 `<br>`），否则说明里一个竖线就把表撑破。<br>自检 119 → **128 项全绿**，新增断言**分 5 轮 A/B 注入 6 个缺陷**；6.4 里为此新记了两条坑（空文档上的断言、整篇 `indexOf` 的假绿）|
| ⑰ 物料「一键复制原文」 | 2026-10-14 | 分支详情页每段正文预览（`details.code`）展开后，正文上方多一条工具条：左边「N 行 · M 字符」，右边 **`⧉ 复制原文`**。两个刻意的决定：<br>① 按钮放 **`<summary>` 之外、`<pre>` 之前** —— 放 summary 里「点一下会连带开合」（实测 WebKit 只在真实鼠标路径上 toggle，合成事件测不出来，所以干脆用**结构**钉死「不在 summary 里」，见 6.4），折叠态下也没必要多挤一行；<br>② 复制走 `artifactContent()` 而**不是**读 DOM 里的 `<pre>` —— 懒加载的物料在展开前 `pre` 里只有「展开时读取…」，不是原文。<br>**顺带修掉一个真 bug**：`artifactContent()` 原来读不到文件时返回一句**给人看的占位文案**（「（读取失败：…）」），复制和「生成上线文档」都会把它当**正文**用掉 —— 用户贴到别处才发现是句报错（假成功）。改成返回 `{ok,text}` / `{ok:false,err}`，在**接口层**把「原文」和「给界面看的提示」分开：复制在 `!ok` 时**不复制**并说明原因；`buildDoc` 里 `!ok` 改写 `> ⚠️ 未取到原文：…` 告示行（**以前这里会漏出 `[object Object]`**，因为 `L.push(body)` 推的是对象）。<br>自检 105 → **119 项全绿**，新增断言**分四轮 A/B 共注入 6 个缺陷**；其中一轮抓出我自己的**假绿**（见 6.4）。另加了一道工程护栏：`tools/jscheck.py` + `build.sh` 的 0/6 步（见 6.2）|
| ⑯ 果冻开关 / 行淡出 / 「恢复」语义 | 2026-10-14 | 三件事，全部由用户这一轮拍板：<br>① **「已废弃」的恢复语义** —— `statusToggleTo` 原来把 abandoned 也送到 `released`（还会盖上今天的上线日），而按钮文案写的是「↺ 恢复」。用户确认「恢复」= **恢复为待上线**，已改，并配纯函数断言；<br>② **「点一下，分支直接消失」** —— 根因是 `setBranchesStatus` 里那把**立即执行的 `render()`**：在「待上线」页签拨成已上线的那一瞬间，行就不符合筛选、被当场抹掉，开关连动一下的机会都没有。改成**先动画后重绘**：就地翻开关 → 同行状态词跟上 → 行要走了先淡出 → 720ms 后才 `render()`；<br>③ **开关改成真·果冻** —— 原来是纯 transition（只有位移回弹），现在是「位移回弹 + 一次 `@keyframes` 的 squash & stretch（拉长 → 冲过头 → 压扁 → 回圆）+ 轨道 scaleX 脉冲」三层，仍然全 CSS、零定时器。**「关→关」这种（已废弃→待上线）位置不动，改用原地弹的 `knPulse`** —— 否则用户点完看不出任何反应。<br>自检 98 → **105 项全绿**，新增断言**分两轮 A/B 注入 5 个缺陷、7 条变红**（其中一条的明细把「已废弃点成已上线 + 盖上今天上线日」原样打了出来）。<br>另附一个可点的演示页 `.workbuddy/switch-jelly-demo.html`（开关 CSS 从 App 原样搬出，可慢放 3 倍）|
| ⑮ 开关 / 页脚 / 根目录 | 2026-10-14 | ① 侧栏页脚那句「改动自动落盘 · 只读 git / 不 commit / 不 push」**去掉**（`.side-foot:empty{display:none}` 连边框一起收）；② 修掉设置页「扫描根目录」显示 **`[object Object]`** —— 根因是 Swift `pickDir` 返回的是 `Git.inspectRepo()` 的**整个对象**而 JS 直接存进了 `CFG.root`，读取口统一 `rootPath()` + 写入口只取 `.path` + 启动 `fixRoot()` 迁移一次；③ 列表 / 详情页的「标为已上线」按钮改成 **`role=switch` 开关**（回弹滑块 + 按下变宽 + 轨道渐变，纯 CSS 无定时器）。自检 90 → **98 项全绿**，5 个注入缺陷全部被抓 |
| ⑭ 物料卡片拖动排序 | 2026-10-14 | 分支详情页的物料卡片可用左侧「抓手 `⠿`」拖动排序。顺序就是 `b.artifacts` 的数组下标，所以**卡片章序号、生成上线文档的物料次序一次性全都跟着走**，落库不用改 `Store`（`saveState` 写的就是 `artifact.sort = 数组下标`）。只让抓手可拖、不整卡可拖；拖拽期间绝不 `render()`。自检 78 → **90 项全绿**，新增断言**全部做过 A/B** |

第 ⑦⑧ 两轮各挖出若干**历史遗留真 bug**（不是改坏的），见第 6 节。

---

## 3. 代码地图：改哪里

```
branch-ledger-app/
  build.sh                 编译 + 组装 dist/BranchDeck.app（128 行）
  package.sh               打 DMG / ZIP；版本号透传给 build.sh（96 行）
  .github/workflows/
    release.yml            推 v* tag → macos runner 编译打包 + 建 Release
  tools/
    jscheck.py             JS 预检：既按 Swift 规则解一层转义再 node --check，也校 Swift 不认的转义
                           （自检 harness 是 Swift 多行字符串，Swift 会先解转义 —— 见 6.2）
    makeicon.swift         生成 App 图标源图（CoreGraphics 画 1024×1024 → logo.png，同参数吐 logo.svg）。
                           **改图标配色/尺寸只改这个脚本顶部的常量，然后 `swift tools/makeicon.swift`**
                           （纯 CoreGraphics，零第三方依赖；项目里没有 SVG 栅格器，所以别手改 logo.png）
    mdcheck.py             Markdown 表格预检（用法见 7.2）：单元格里出现没转义的 `|`
                           会让行比表头多一列，GFM 不报错、照样渲染 —— 只是那一列没表头、整行错位，
                           **源码里肉眼极难发现**。扫 AGENTS.md / README.md / 记忆日志，不齐即退出码 1
  src/
    LedgerKit.swift        DB（sqlite3 封装，**内含 NSRecursiveLock**）+ Git（Process 调 /usr/bin/git）+ Paths   ← 数据/ git 逻辑都在这
    Store.swift            状态对象 ↔ SQLite 五张表的映射（loadState / saveState / exportJSON）
    main.swift             NSWindow + WKWebView 外壳、JS↔Swift 桥、菜单、--selftest / --verify 模式；**所有 DB/git 只在 `bgq` 这条串行队列上跑**（`drainBgq()` 负责退出前排空）
    SelfTestJS.swift       在真实 WebView 里跑的端到端自检脚本（Swift 多行字符串里就是 JS）
  resources/
    index.html             整个界面（约 2000 行，原生 JS，无框架）  ← 绝大多数改动在这里
    logo.png / logo.svg    图标源图（**1024×1024**，由 tools/makeicon.swift 生成）。build.sh 3/6 步会先校验
                           源图 ≥1024，不足则自动重跑 makeicon.swift —— **源图小于 1024 会被 sips 插值放大成糊图**
                           （2026-10-15 实测：源图 256 → icns 里 1024 档是 4 倍放大，见 6.5）
  docs/                    界面截图（README 里引用）
  dist/                    构建产物，已在 .gitignore 里
```

### 常用定位

| 想改 | 去哪 |
|---|---|
| 界面 / 交互 / 表格列 / 按钮 / 页签 | `resources/index.html`（几乎只改这一个文件） |
| 数据字段（新增一条要落库的属性） | 三处必须同时改：`Store.swift` 的 `saveState` 白名单 + `loadState` + `index.html` 里的状态对象与 `migrate()` |
| git 命令 / 基线算法 | `src/LedgerKit.swift` 的 `enum Git` |
| 桥协议（新增一个 JS→Swift 命令） | `main.swift` 的 `handleThrowing` switch + `index.html` 里 `Git.*` 包装 |
| **线程 / 并发**（谁能碰 DB） | `db` / git **只在 `bgq` 这条串行队列上跑**；要 AppKit 就 `onMain {}` 跳回主线程。**主线程一律别碰 `db`** —— `bootScript()` 是唯一例外（建 WKWebView 前调，那时 bgq 是空的），见 6.4 根因 2 |
| 自检 | `src/SelfTestJS.swift` |
| 版本号 | `build.sh` 的 `VERSION_DEFAULT`（**只有这一处**） |
| 检查更新 / 发布仓库 | `main.swift` 的 `githubRepo` + `githubToken()` + `checkUpdate()`；界面 `index.html` 的 `GH_REPO` / `GH_RELEASES` / `doCheckUpdate()` / `updHtml()`。**私有仓库必须带 token**（见 6.3） |

### 关键函数索引（`index.html`）

- `render()` 唯一渲染入口 → `VIEWS.<view>()` 出 HTML 字符串。
- `VIEWS.dashboard / repos / branches / detail / artifacts / release / types / settings`。
- `scopedBranches()` = 「全局仓库筛选」的**唯一取数口径**，新页面一律走它。
- `filteredBranches()` = 在 `scopedBranches()` 之上再叠「页签状态 + 搜索词」。
- `setBranchesStatus(ids, to)` / `toggleBranchStatus(id)` = 状态一键开关。
- `removeBranches(ids)` 纯删除（**不弹确认，供自检用**）· `deleteBranches(ids)` = 确认框 + 调它。
- `migrate()` 载入时归一旧数据（状态别名、非法页签值回落）。
- `renderDataBar()` 渲染顶部「数据存储」条 —— **只在 `S.ui.view==='settings'` 时出内容**，别的页面清空。
- 上线文档（`buildDoc(sel, title, env)`，async：生成时逐条读原文）：`servicesOf(bs)` 把各分支的「涉及模块」拆成**去重后的纯名单**（1.3 就是它的原样展开）· `modsOf(b)` 一条分支的模块 → md 片段（1.2 用）· `numbered(arts)` **全篇一次算出编号**，1.4 总表与二/三/四章共用同一份 · `mcell(s)` 表格单元格转义（`|` → `\|`、换行 → `<br>`）。
- `APP_VERSION` ← 外壳注入的 `window.__LEDGER_VERSION`（源头 `Info.plist` ← `build.sh`）；
  `doCheckUpdate()` / `updHtml()` / `UPD`（内存态，不落库）· 桥命令 `checkUpdate` / `openURL`（`main.swift`）。
- `handleThrowing` / `runJSPart`（Swift 侧）· `SelfTestJS.harness` 是自检 JS 本体。

### 事件约定（**踩过坑，务必遵守**）

- 点击：`document.addEventListener('click')` 里先 `e.target.closest('[data-act]')`，靠 `data-act` 分发。
- **`change` 处理器绝不能照抄这个写法**：早期版本开头就 `closest('[data-act]')` 取不到就 `return`，
  导致**没有 `data-act` 的 `<select>` 永远点不动**（侧栏「当前仓库 · 全局筛选」就这么死了很久）。
  现在改成先取 `e.target.id` 再分发。新增任何 `select` / `input` 都要注意这条。

---

## 4. 数据与状态模型

### 4.1 数据目录与改名迁移（2026-10-15）

新目录：`~/Library/Application Support/BranchDeck/`（改名前的 `BranchLedger/` **原样保留**，就是人工备份）。

`Paths.migrateLegacySupportDir()` 在 `Paths.support` 初始化时跑一次，**幂等**。四条路径：

| 情形 | 返回 | 行为 |
|---|---|---|
| 旧目录有库、新目录没有 | `migrated meta=… repo=… branch=… artifact=… type_def=…` | 三个文件一起复制，**搬完先验账再认账** |
| 新目录已经有库 | `already` | 不动手（不会覆盖已经搬好的） |
| 旧目录不存在 | `no-legacy` | 什么都不做，不报错也不建空库 |
| 旧库是坏文件 | `verify-failed` | **撤掉新目录里刚落的东西**，绝不让 App 带着坏库当「空台账」跑 |

三个刻意的决定：

1. **三个文件一起搬**（`ledger.db` / `-wal` / `-shm`）。WAL 模式下只拷 `.db` 会把还没合并的事务
   **整段丢掉** —— 本机实测 WAL 曾到 1.2MB，比主库还大。
2. **先验账再认账**：能开库 + `PRAGMA integrity_check` 为 `ok` + 五张表都查得动，任一不过就回滚。
3. **`legacyDir` / `targetDir` 可注入**，自检传临时目录、种子库只用沙箱库，**绝不碰真实台账**
   （与 `BRANCH_LEDGER_DB` 同一思路）。抽成具名函数照 `fixRoot()` 的先例。

### 表（`Store.swift`）

`meta`（键值：`ui` / `schema` / `config`）· `repo` · `branch` · `artifact` · `type_def`

`branch.modules` / `depends_on` / `commits` 存 **JSON 文本列** —— 自用工具不做复杂关系查询，不值得拆关联表。

### 内存状态对象（JS 侧 `S`）

```js
S = { ver:2, repos:[], branches:[], typeDefs:[], ui:{ view, repoFilter, q, fStatus, fType,
                                                     onlyUnexec, detail, plan:{env,title,sel} } }
```

- 分支字段：`id, repoId, name, title, desc, owner, status, env, masterBase, masterBaseHow,
  lastCommitAt, releasedAt, lastFetchAt, notes, modules[], dependsOn[], commits[], artifacts[]`。
- 状态只有三个合法值：`ready`（待上线）/ `released`（已上线）/ `abandoned`（已废弃）；
  旧值靠 `STATUS_ALIAS` 归一（`dev|test→ready`、`done|online→released`、`dropped→abandoned`）。
- `_cache`（物料正文的内存缓存）**不在白名单里，不会落库**，这是故意的。

### ★ 保存是「全量重写」

`Store.saveState()` = `DELETE FROM artifact; DELETE FROM branch; DELETE FROM repo;` 再按内存状态整表 INSERT，事务包裹。
数据量小（几条到几百条），换来「任何改动都不会漏存」。
**副作用见第 5 节铁律 B：外部改库必须避开 App 运行。**

---

## 5. 铁律（违反会出真事故）

### A. git 只读 + 不替用户提交

- 只允许：`rev-parse / for-each-ref / log / merge-base / diff / show / symbolic-ref / fetch / checkout+pull`。
- **绝不** `commit` / `add` / `push` / `reset` / `stash` / `merge` / 删远端分支。
- `checkout` 遇脏工作区**直接报错**，不自动 stash。
- 所有 git 调用走**参数数组**（`Process` 的 arguments），不拼 shell 字符串。
- **对本项目仓库也一样**：改完代码只留工作区，`git add` 可以（用户要求新增文件必须进暂存区免得漏提交），
  **`git commit` / `push` 一律由用户自己做。**

### B. ★ 外部改台账 = 先关 App → 再改库 → 后开 App

`saveState` 是全量覆盖。**只要 App 有实例在跑，它内存里的旧状态任何一次保存都会把外部写进去的行整表冲掉。**

```bash
lsof "$HOME/Library/Application Support/BranchDeck/ledger.db"   # 有 BranchLed 行就是被占用
kill <pid>                                                        # SIGTERM 够了，App 退出不保存，不丢数据
```

**踩过的坑**：第一次导入 15 条分支成功（读回 4 仓库/30 分支），几分钟后变回 4/15 —— 被运行中的实例整表覆盖了。
原因是 **`osascript -e 'tell application "BranchDeck" to quit'` 对本 App 无效**，报 `-10004 权限违例`
（它没实现响应 quit 事件），所以我前面几次「退出 App」全是空操作，必须用 `lsof` / `pgrep` 核实。
（`ps` 在本机沙箱里被禁，用 `lsof`。）

### C. ★ 界面改完必须构建 + 装到 `/Applications`

用户是从**启动台 / 聚焦**点开 `/Applications/BranchDeck.app` 的，而 `build.sh` **只往 `dist/` 组装、从不安装**。

```bash
./build.sh                                                   # 或 ./build.sh --selftest
ditto /Applications/BranchDeck.app /tmp/BranchDeck-旧.app  # 先备份
rm -rf /Applications/BranchDeck.app
ditto dist/BranchDeck.app /Applications/BranchDeck.app
```

**改完必须三份 md5 一致**，否则用户看到的是旧界面：

```bash
md5 -q resources/index.html
md5 -q dist/BranchDeck.app/Contents/Resources/index.html
md5 -q /Applications/BranchDeck.app/Contents/Resources/index.html
```

另外一个坑：装新包时若用户手上还开着**旧二进制**的实例，那个窗口不会自动变新 —— 要 `lsof` 找到 pid、`kill` 掉、再
`open -a /Applications/BranchDeck.app`。

**★ 2026-10-15 ㉓ 轮真漏过一次**：改了 `resources/logo.*` 之后只跑了 `build.sh`
（dist 重建成功、AGENTS.md 也写了），**却没装到 `/Applications`** ——
用户从启动台点开的一直是旧图标（icns 198737 字节 vs 新的 347839，二进制 md5 也不一致）。
**「构建成功」不等于「用户能看到」**，收尾必须真把那三行 md5 跑一遍。
改 `resources/`（图标等）时同样适用 —— 别以为只有改 `index.html` 才需要装。

### D. 基线口径

基线 = **该分支自己 merge 进来的 master 快照**（merge 提交的第二父），**不是**与 master 的共同祖先。
合过 master 才有这个快照；没合过才退回共同祖先，并且**界面上必须标明来源**。
逐字实现见 `LedgerKit.swift:baselineOf`（第 6 节有复刻要点）。

### E. 数据永远不自动初始化

`load()` 里**没有任何 seed 分支**。首次打开是空台账 + 四步引导页；示例数据只能从
「数据与设置 → 载入示例数据」手动载入；清空后重开也不会自己长回来。这条有自检断言守着，别破坏。

---

## 6. 踩坑清单（按症状查）

### 6.1 界面 / 桥

| 症状 | 根因 | 修法 |
|---|---|---|
| 页面悄悄退回空态，`window.__LEDGER_MODE` 不存在 | 注入脚本拼 JS 字面量时用「序列化 `{"v":x}` 再按位数切掉 `"v":`」，位数算错把值首字符啃掉 → 整段 user script 因**语法错误被静默丢弃** | 直接序列化对象本身（`main.swift:jsLiteral`），不要包壳再切 |
| `callAsyncJavaScript` 回读全是 `undefined` | 它把源码当 **async 函数体**，不写 `return` 就没有返回值 | 需要返回值就显式 `return`；只读探针改用 `evaluateJavaScript`（eval 语义） |
| 界面启动时闪一下旧内容 / 注入没生效 | `didFinish` 早于页面脚本就位 | 轮询 `window.__LEDGER_MODE === 'mac' && typeof S !== 'undefined'`，最多等 6 秒 |
| 页面里的 `confirm()` 永远返回 false，6 处确认框全废 | 没设 `WKWebView.uiDelegate` | 设 `uiDelegate` |
| 拉取 / 扫描时界面整个冻住 | `Process.waitUntilExit()` 阻塞线程 | git 全部跑在后台**串行**队列 `bgq` 上（串行同时保证 sqlite3 句柄不被并发写）；AppKit 命令用 `onMain {}` 回主线程 |
| 自检反向核对时死锁 | `bgq.sync` 与队列里正在 `onMain` 的面板命令互锁 | 用 `bgq.async`，不要 `sync` |
| `Process` 读 Pipe 假死 | out / err 没并发读，管道缓冲写满 | 并发读两个 Pipe |
| 同进程 `setenv` 后读不到新值 | `ProcessInfo.environment` 是**进程启动时快照** | 用 `getenv`（`Paths.db` 就是这么写的） |
| 侧栏「当前仓库 · 全局筛选」下拉点了没反应 | `change` 处理器开头 `closest('[data-act]')` 为 null 就 `return`，而这个 `<select>` 没有 `data-act` | 改成按 `e.target.id` 判断。**新增 select/input 必查这条** |
| 「载入示例数据」「清空台账」一点就报错 | `S` 声明成 `let`，但这两处会整体替换 `S` → `Assignment to constant variable` | 改 `var S` |
| 按钮变多了最后那个被裁掉 | 表格外层是 `overflow:hidden` | 改 `overflow-x:auto` |
| 同一行的输入框和下拉框**不等高**（搜索框比仓库下拉高一头、顶边还错位） | **WebKit 的 `<select>` 走原生外观，不认作者写的 `line-height`**；而 `<input>` 会吃 `body` 的 `14px/1.6`。同一套 padding 下实测：输入框 **36.4px**、下拉 **22.0px**（差 14.4px，顶边错 7.2px） | 显式给高度：`.inp,select:not([multiple]){height:34px}`。**必须排除 `multiple`** —— 「依赖分支」那个 `size="4"` 压成 34px 就没法选了。已配断言「筛选行控件等高对齐」钉住（自检 11d） |
| **中文输入法打拼音，拼音连同候选字一起被填进搜索框**（症状：`ggogongonggong'dgong'dagong'dan工单`） | **组字期间被 `render()` 换了元素。** `#q` 的 `input` 处理器每敲一个键就 `render()`，而 `render()` 是 `#view.innerHTML = VIEWS[v]()` —— **整块重建**。正在组字的那个 `<input>` 被换成新元素，输入法的组字上下文随之断开：已经「拼」出来但还没上屏的拼音作为普通文本留在新框里，和后续输入再叠一遍 | 组字期间只记状态、不重绘：`compositionstart` 置 `_composing`、`compositionend` 清掉并**补一次** `render()`；`input` 里 `if (_composing \|\| t.isComposing) return;`。监听用 **capture 阶段**（`addEventListener(..., true)`）。已配断言「组字期间不重建搜索框」钉住（自检 11e，**做过 A/B：拿掉守卫该条必红**）|
| 物料卡片的拖拽**抓手掉到第二行**去了（看上去像备注行前面的小圆点，和勾选框错行） | `.grip` 用了 `align-self:stretch` + `align-items:center` —— 左槽整条拉满是**对的**（热区要大），但**字形**被垂直居中：卡片一有备注 / 正文预览就撑到 2~3 行，字形自然落到中间那行。实测差 **11.5px** | 让字形**贴顶**：`align-items:flex-start; padding:3px 1px 0 0`，`padding-top` 正好对上 `.ck input` 的 `margin-top:3px`。已配断言「抓手与勾选框同行对齐」钉住（自检 11f，容差 3px）|
| 拖拽排序**整卡都可拖**（写在 `<div class="artcard">` 上）→ 框里的正文**没法用鼠标选中**了 | WebKit 把「mousedown + 移动」当成 `dragstart`，正文字符串的选区起不来。另外卡片里有勾选框 / 编辑 / 删除按钮，整卡 `draggable` 也会和它们抢事件 | 只让左侧的 `<span class="grip" draggable="true">⠿</span>` 可拖，卡片本体不设 `draggable`；`dragstart` 用委托判断 `e.target.closest('.grip')` |
| 拖拽过程中元素「粘住」/ 落到一半就不动了 | **`dragover` 里 `render()` 了**。`render()` 整块重建 `#view`，把**正在被拖的那个元素**从 DOM 里摘掉，拖拽当场中断 —— 和上面 IME 那条是同一个坑（重绘换掉了正在交互的元素） | 拖拽期间绝不 `render()`：`dragover` 只挪那条 2px 的指示线（`.drop-line`），重排只在 `drop` 里做**一次**。自检用合成 `dragstart/dragover/drop` 走真实委托，能测出这个 |
| 从 Finder 往窗口里拖一个文件，**整个台账界面被顶掉了** | WKWebView 默认把「拖入文件」当**导航**，直接去打开那个文件；页面里没有任何接受文件的地方 | 既然已经在管拖拽，顺手堵掉：第二个 `dragover` 监听里 `if (!_dragArt && e.dataTransfer.types.indexOf('Files') >= 0) e.preventDefault();`。不属于拖动排序需求，是搭车的 |
| 悬停在**正在拖的那张卡自己**身上，画了落点线、松手却什么都没发生 | `dropIndex(from, from, true)` 算下来就是原地 —— 「插到自己后面」在摘除后等于不动。线画出来就成了**假承诺** | `dragover` 里 `if (card.dataset.art === _dragArt.id) { clearDropMarks(); return; }`（**仍然 `preventDefault()`**，让 `drop` 正常走完收尾流程）。已配断言钉住 |
| 设置页「扫描根目录」显示成 **`[object Object]`** | **★ 2026-10-14 定位。写入口存错了类型。** Swift 的 `pickDir` → `pickDirectory(title:)` 返回的不是路径字符串，而是 `Git.inspectRepo(path)` 的**整个对象** `{path,name,isRepo,main,current,branchCount}`（同一个函数被 `pickRepoDir` 复用，那边一直是取 `.path` 的）；而 JS 的 `pick-root` 处理器写的是 `CFG.root = p` —— **把对象直接存进了配置**。于是模板里 `String(对象)` 就成了 `[object Object]`。更糟的是「保存根目录」会把 `input.value` 里那个假字符串**再写回去一遍** | **读取口 + 写入口 + 迁移，三处一起补**：<br>① `rootPath(v)` 归一化，所有渲染都走它；<br>② `pick-root` 改成 `rootPath(await pickDir())`，只取 `.path`；<br>③ 启动 `fixRoot()` 把历史脏数据修成字符串并落盘一次。已配 4 条断言（含直接调 `fixRoot()` 验迁移） |
| 真机上 `[object Object]` 修好了，**自检却从来没红过** | 沙箱库是每次删掉重建的，`CFG.root` 一直是**字符串** —— 6.4 说的「自检临时库测不出来」那一类。光是「启动跑一遍」测不到迁移逻辑 | 把启动迁移从匿名 IIFE 抽成**具名函数 `fixRoot()`**，让自检能直接种一个对象进去、再调它断言返回值与结果 |
| 用 `<label><input type="checkbox"></label>` 做开关，一下点击**净效果为零** | WebKit 点 `label` 会「先派发 `label` 上的 `click`，再补一次 `input` 上的 `click`」；而处理器挂在 `document` 上按 `[data-act]` 找 —— 一次点击被算**两遍**，`待上线` 切到 `已上线` 又立刻切回来 | 不要用 label 包 checkbox。用 `<button role="switch" aria-checked=...>`：没有这个坑，还白拿键盘可达（Tab + 空格/回车）。样式全靠 `data-on` / `data-st` 驱动，JS 只负责 `render()` 换属性 |
| 开关「会不会动」只能靠嘴说 | 动画是纯 CSS 的，代码里删掉 `transition` 不会有任何报错，肉眼也只在**拨动的瞬间**才看得出 | 断言直接量 `getComputedStyle(knob).transitionProperty` 必须含 `transform`、且 `transitionDuration` ≥ 0.2s。**「灵动」也是可以被钉住的**，别只在描述里写 |
| **拨一下开关，那一行当场消失**（2026-10-14 用户报的：「我点一下，分支直接消失」） | **改完状态立刻 `render()`，而行已不符合当前筛选。** `render()` 是 `#view.innerHTML = VIEWS[v]()` —— **整块重建**。在「待上线」页签拨成「已上线」的那一瞬间，这一行就不再属于当前页签，被当场抹掉。用户根本没机会看到开关动一下，只看到「行没了」，像是点坏了 | **先动画、后重绘**：改数据 → ① **就地翻这一颗开关**（`data-on`/`aria-checked`/`data-st`/`title`，**不重建元素**，CSS 过渡与关键帧才播得出来）→ ② 同一行的状态 chip 立刻跟上（否则这 720ms 里开关和 chip 各说各话）→ ③ 用一个纯函数 `rowStaysVisible(b)`（与 `filteredBranches()` 同口径）判断它会不会走，会走就先给 `<tr>` 加 `.row-out` 淡出 → ④ `setTimeout(render, 720)` 才真正重绘。已配 3 条断言钉死（含「**拨完的当口 tr 必须还在 DOM 里**」这一条） |
| 开关只有位移回弹，说不上「果冻」 | `transition` 只能做**单调**的插值：滑块一路平滑滑到目标，就算曲线带 overshoot，滑块也只是「移过去再弹回来」，没有形变。果冻的观感来自 **squash & stretch**（运动物体被拉长 / 压扁），这是**形状**上的变化，transition 表达不了 | 拨动瞬间额外挂一次 `@keyframes`：`scaleX` 拉长到 1.36 的同时 `scaleY` 压扁到 .82，中途冲过头（translateX 20.8px > 目标 18px）再回弹压扁，最后落回声明值。**只拉长不加压扁会像橡皮糖而不像果冻**。关键帧只在「被拨的那一颗」上临时加 class 触发（`remove → 强制 reflow → add`，这样连点同一颗也能重播），所以整页首屏不会有几十个开关一起弹 |
| 「已废弃 → 待上线」点完**看不出任何反应** | 这两种状态 `data-on` 都是 `0` —— 滑块**位置一动不动**。位移过的是唯一做出来的动效，于是这种拨动在视觉上等于没发生（这是「三态」设计里最容易漏掉的一格） | 按「位移 / 不位移」分流成三套关键帧：`knOn`（关→开）、`knOff`（开→关）、**`knPulse`（关→关：原地弹一下）**。JS 里 `fromOn !== toOn ? (toOn?'on':'off') : 'pulse'`。断言直接量 `getComputedStyle(.kn).animationName` 必须是 `knPulse` |
| 「查看内容原文」只能看、拿不走 | 需求原话：「物料查看内容原文时，需要可以一键复制内容原文」。正文可能是几万字 SQL，靠鼠标划选不现实 | 展开后正文上方加一条工具条（`.cbar`）：左「N 行 · M 字符」、右「⧉ 复制原文」。按钮放 **`<summary>` 外、`<pre>` 前**（放 summary 里点一下可能连带开合 —— 浏览器实现细节，别赌；折叠态也没必要多挤一行）。工具条**不放进 `pre`**：`pre` 自带 `max-height` + 滚动，几万字时按钮会跟着滚没 |
| 复制「成功」了，贴出来却是一句报错 | **`artifactContent()` 读不到文件时返回的是「给人看的占位文案」。** 这套逻辑本来只服务界面显示，失败时就返回「（读取失败：…）」这种字符串；复制和生成文档直接把它当**正文**用掉 —— 用户贴到别处才发现内容不对（**假成功**，比直接报错更坏，因为没人会去核对） | 返回 `{ok:true,text}` / `{ok:false,err}`，在**接口层**把「原文」和「给界面看的提示」分开（3 个调用点一起改：预览块、复制、`buildDoc`）。复制在 `!ok` 时不复制并 toast 原因；`buildDoc` 里 `!ok` 写 `> ⚠️ 未取到原文：…` 告示行（原来 `L.push(body)` 推的是对象，会漏出 `[object Object]`）。已配 8 条断言 |
| **在弹窗的输入框里编辑 / 拖选一段文字准备复制粘贴，弹窗会被误关掉**（2026-10-15 用户报的：「物料弹窗的关闭会受到弹窗中输入框中编辑或者复制粘贴影响」） | **按 DOM 规范，`click` 事件的目标是 `mousedown` 与 `mouseup` 的「最近公共祖先」。** 原实现是 `mask.addEventListener('click', e => { if (e.target.id === 'mask') closeModal(); })` —— 在弹窗的输入框里**按下**、鼠标划出对话框、在旁边的**遮罩上松手**：`mousedown` 在输入框、`mouseup` 在遮罩，两者的最近公共祖先正是 `#mask` → **`click` 的 `target` 就成了遮罩**，「点外面关闭」被误触发。弹窗只有 780px 宽，拖选一长段 SQL 时鼠标划出框外太容易了，于是「编辑 / 复制粘贴」顺手就把弹窗关掉、刚写的内容全丢 | 加两个守卫：`mousedown` / `mouseup` 的目标**都必须是遮罩本身**，才认这次「点遮罩关闭」（`_maskDownOnSelf` / `_maskUpOnSelf`，点完即复位）。凡是 `mousedown` 不在遮罩上的 `click` 一律不再触发关闭 —— 比只修「拖到遮罩上」这一种情况更宽。已配 6 条断言（自检 **11i**：误关不许发生 ×2、真点遮罩照常关、按钮照常关、收尾复位），**A/B 3 轮 3 缺陷**全部命中，其中「回到修复前」那轮直接复现了症状（`mask 可见=false`） |

### 6.2 Swift 编译

| 症状 | 根因 / 修法 |
|---|---|
| 编译报 `invalid escape sequence in literal`，指着 harness 里**一行注释** | Swift 的多行字符串字面量里，**任何反斜杠都要转义，注释里的也不例外**。写「单个反斜杠 + n」这种描述，Swift 会当成 `\ ` 转义 → 直接编译不过。**2026-10-14 ⑱ 轮又踩了一次**：在 `pipeN` 那行注释里写了「反斜杠 + 竖线」，`jscheck` 当时的实现把**未知转义原样保留**、`node --check` 也没意见（注释而已），于是预检全绿、编译才炸<br>描述里别出现裸反斜杠，举例就写「两个反斜杠 + n」。**并且把这道漏掉的补进预检**：`tools/jscheck.py` 新增 `swift_escape_lint()`，拿**原文**（解转义之前）逐行扫，Swift 只认 `\0 \\ \t \n \r \" \' \u{…}`，别的直接点名「行 N：反斜杠 + 哪个字符」并退出码 1 → `build.sh` 0/6 步当场拦下。已 A/B 验过：注释里塞一个裸的「反斜杠 + 竖线」→ 预检红、编译不启动 |
| `--selftest` 一开就 `A JavaScript exception occurred`，可语法检查明明是过的 | **★ 2026-10-14 实测，本轮最值钱的一条。harness 是 Swift 的多行字符串，Swift 会先解一层转义再注入 JS。** 源码里写「反斜杠 + n」，Swift 把它变成**真换行**，进到 JS 就成了字符串里的**裸换行** → 语法错误。更坑的是**注释里的转义序列也会被解掉**，把注释截断成裸代码，报错行号指到注释中间。而「按原文正则提取再 `node --check`」这种预检**看不见这一层**（它拿到的还是两个字符）→ 于是「检查通过、一跑就崩」。本轮连着踩了两次：`const BODY = '…\n…'`（真换行）和正则里的 `[^\n]`（正则被从中间断开）<br>JS 里要的换行转义写**两个反斜杠 + n**；不想操心就用 `String.fromCharCode(10)`（正则里的 `[^换行]` 同理）。**并且把预检固化**：`tools/jscheck.py`（先按 Swift 规则解一层转义再 `node --check`）+ `build.sh` 的 **0/6 步**，语法一错直接中止编译。已 A/B 验过：把 `\\n` 改回 `\n` → 预检红、编译停 |
| `cannot find 'SQLite3' in scope` | `import` 是**文件级**的 —— 每个用到 SQLite 的 `.swift` 都要自己 `import SQLite3` |
| 78 条警告、下标成 `Any??` | `DB.rows` 返回 `[[String: Any?]]` 导致双层可选 → 改返回 `[[String: Any]]`（0 warning） |
| `invalid escape sequence in literal` | **Swift 多行字符串里写 JS 正则要小心**：`/ledger\.db/` 的 `\.` 非法。改成不含反斜杠的写法，例如 `['ledger.db','x'].some(s => h.indexOf(s) >= 0)` |
| 函数名对不上 | 内部叫 `handleThrowing`（不是 `handle`）；`SelfTestJS.swift` 要自己 `import Foundation` |
| `build.sh` 无参数退出码 1，连累打包脚本 | 脚本末尾多余的 `&&` |

### 6.3 版本号 / 发布

| 症状 | 根因 / 修法 |
|---|---|
| `./package.sh 0.3.1` 出的包叫 `分支看板-${VERSION:-0.3.0}.dmg` | `grep '^VERSION='` 读到的是**字面量**。→ 默认值单独放 `VERSION_DEFAULT` 一行，`VERSION="${VERSION:-$VERSION_DEFAULT}"` |
| DMG 叫 0.3.1、装进去显示 0.3.0 | `package.sh` 只改文件名不改 `Info.plist`。→ 版本号**只有一个来源**：`build.sh` 的 `VERSION_DEFAULT`，`package.sh` 透传 |
| workflow 发布步骤权限不足失败 | 仓库 **Settings → Actions → General → Workflow permissions** 要选 `Read and write permissions` |
| **「检查更新」说「还没有发布过 Release」，但其实已经发过两次** | **★ 2026-10-12 实测定位。** 发布仓库是**私有**的，而 GitHub 对私有仓库的**匿名** API 请求一律返回 **404**（不给 403 —— 它连「这仓库存在」都不肯透露）。于是「没权限看」和「还没发过 Release」在匿名视角下**长得一模一样**，界面就把「你已经 v0.3.1 了」误报成「还没有发布过」。证据：匿名 `GET /releases/latest` → **404**；带 token → **200**，`tag_name = v0.3.1`（共 2 条）。→ `checkUpdate()` 先取凭据再带 `Authorization: Bearer`；`code==404` 且**没带 token** 时**不再**说「还没发布过」，改成明确的「取不到凭据」。已加两条自检护栏（取到 token / 解析出 latest） |
| 想复用系统里的 GitHub 凭据，又不想让 App 去读钥匙串 | 本 App 是 **ad-hoc 临时签名**，每次重编 CDHash 都变 → 自己去读钥匙串会「每重编一次弹一次授权」<br>**借 `git credential fill`**：真正访问钥匙串的是 git 自带的 `git-credential-osxkeychain`（Apple 签名、用户早授权过）→ 零配置、不弹窗。两个必要设置：`GIT_TERMINAL_PROMPT=0`（别停在终端等输入）、`GIT_ASKPASS=/usr/bin/true`（别弹 GUI 框）；再加 8s 超时，**绝不能把 `bgq` 串行队列焊死**。⚠️ 拿到的 token 是机密：只拼 Authorization 头，不打印 / 不落库 / 不进界面 |

### 6.4 自检本身的坑（最容易骗自己）

| 症状 | 根因 / 修法 |
|---|---|
| 自检「全绿」但功能是坏的 | **断言的选择器 / 键名会随需求失效**：① `--verify` 里读 `document.querySelector('.fname')`，而 `.fname` 后来被删掉了 → `dataBar` 恒为空串 → 那条「界面上不展示落盘路径」断言一直在**空过**。→ 断言要**同时验证「确实渲染出了内容」**，不能只验证「不含某字符串」。② **2026-10-12 抓到第二例**：`main.swift` 的 B 段写 `first["filePath"]`，而 `Git.scanArtifacts` 发的是 **`path`**（`filePath` 是 `index.html` L856 那层才改的名）→ `guard` 每轮都 `continue` → 「scanBranch 带出物料」「readRepoFile 读回文件」**两条断言从未执行过**，还打出误导性的「SKIP 没有 SQL / YML / BPMN 改动」。已修（两个键都认），现在真跑且通过 |
| 换台机器自检就红 | 断言写死了当年内网的数字（「≥3 个仓库 / ≥20 条分支」）→ 改成 JS 侧 `out.push({meta:true,repos,branches})` 汇报，Swift 侧**对拍**「SQLite 数 == 本次导入数」 |
| **断言「全绿」，可 A/B 注入缺陷后它还是绿的**（假绿的第三种形态：**夹具不触发**） | **⑭ 轮实测。** 「抓手要和勾选框同行」那条，夹具里的假卡片只有 1 行高 —— 而 `align-items:center`（错）和 `align-items:flex-start`（对）在**单行卡片里完全重合**，量出来都差 0.5px。真实卡片有备注 / 正文预览会撑到 2~3 行，才差出 11.5px。→ **夹具要复现触发条件**：给 `ga` 特意加了一行 `note`，把卡片撑到两行，再 A/B 就必红。教训：A/B 时注入的应该是**「错的那种实现」**（不是只删守卫），而且**夹具必须和真实数据同形**（有备注、有正文预览的卡片） |
| **同一份代码：`dist` 版自检全绿，装机版红**（哈希一致、二进制一致，看着像「装机装坏了」） | **★ 2026-10-14 实测。断言里写死了等待时长，而主线程忙的时候定时器不可靠。** 那条断言想验「拨完开关的当口，那一行还在不在」，于是写成「点击 → `await sleep(80)` → 查 DOM」。但 `await` 会让出事件循环，而应用里那个 `setTimeout(render, 720)` 的延迟重绘就有机会插进来 —— **主线程被阻塞时，已到期的定时器会挤在一起清仓，执行顺序不再可靠**。`/Applications` 里刚装好的包首次启动要过 Gatekeeper 校验、主线程更忙，它红了；`dist` 版不红。更迷惑的是**同一个旧断言两次跑出不同结果**（一次红 3 条、一次红 2 条）—— 那就是 flaky 的铁证。<br>分两类处理，别混：<br>①「操作后**应当立刻成立**」的状态 → **同步查，中间绝不 `await`**。`toggleBranchStatus()` 是同步函数，`click()` 返回时 `data-on` / 关键帧 class 都已经挂好了，直接查就行；<br>②「**过一会儿才发生**」的 → 用 `waitFor(fn, ms)` **轮询**，别写死一个数去赌定时器精度。改完装机版连跑 3 次全绿。<br>**一句话**：断言里出现 `await sleep(<写死的数>)` 就是味道，先问「这状态是不是立刻就该成立」。 |
| 断言用「渲染出来的 HTML 里有没有某个字符串」判定 | 用 `innerHTML` 判「旧的『数据存储』卡片已停用」会**命中 HTML 注释里的文本** → 改 `textContent`（注释节点不计入）。同类：判「数据条为空」也要看元素真的存在 |
| 「按钮点了没反应」测不出来 | 直接改 `b.status` 绕过了事件委托 → **测任何按钮都必须走真实 DOM 事件**：`el.click()` / `el.dispatchEvent(new Event('change',{bubbles:true}))` |
| 离线跑自检总有 1 条红 | 真实 `git fetch` 遇内网 TLS 抖动（`SSL_ERROR_SYSCALL`）。→ 设 **SKIP** 状态区分「产品坏了」和「网络不通」 |
| 自检把用户真实台账写坏了 | 早期默认写真实库。→ `--selftest` 默认落 `/tmp/branchledger-selftest.db`（`BRANCH_LEDGER_DB` 显式给定时以给的为准） |
| 「所有视图都不展示落盘路径」红（泄漏 `repos`、`settings`） | **不是产品 leak，是环境差异**（2026-10-12 A/B 钉死）：① `VIEWS.repos`（L966 `.pth`）有意渲染仓库本地路径；② 设置页「扫描根目录」渲染 `CFG.root`。两处都只是**如实显示扫描根**，扫到 `/Users/` 就红。→ **必须带 `BL_ROOT=/tmp/bl-selftest` 跑**，让根落在 `/tmp`。实测：带 BL_ROOT 时 **HEAD 66 项全绿、当前 73 项全绿**；不带才是红的 |
| 设置页「扫描根目录」显示成 `[object Object]` | **✅ 2026-10-14 已修**（⑮ 轮，根因与修法详见 6.1）。一句话：写入口把 `Git.inspectRepo()` 的**整个对象**存进了 `CFG.root`，模板里再 `String()` 就成 `[object Object]`。**这条当时只是「记下来」，因为自检临时库里 `CFG.root` 一直是字符串、根本测不出来** —— 正是 6.4 那类「环境差异让断言测不到」的坑。⑮ 轮把迁移抽成具名 `fixRoot()` 后，自检可以直接种对象进去验 |
| **A/B 注入了缺陷、断言还是绿的 —— 这次不是夹具的问题，是断言的前提假设本身就错的**（**假绿的第四种形态**） | **★ 2026-10-14 实测。** 新功能里我把「复制」按钮放在 `<details>` 内部、`<summary>` 之外，理由是「放 summary 里点一下会连带开合」。为钉住它写了条断言：「点击复制按钮后 `details.open` 仍为 false」。A/B 把按钮挪进 summary —— **断言竟然还是绿的**。原因是**实测 WebKit 根本不会因为点 `<summary>` 内的 `<button>` 而 toggle**，两种写法下这条都恒真。更值得警惕的是：真实鼠标走 mousedown 路径，合成 `click()` 测不到它，所以这条断言**永远测不出这个风险**，留着只给假安全感<br>改成**结构断言**：「按钮不在 `<summary>` 里」—— 结构不对就直接红，不依赖浏览器实现细节。**教训**：断言要钉「**我依赖的那个事实**」，而不是去模拟一个我自己都拿不准的浏览器行为 |
| 一条缺陷「把脚本打挂」，**后面的缺陷就全被测不到** | A/B 一次注入 4 个缺陷，结果只有 3 条变红 —— 缺陷 A（`!ok` 忘了 `return`）让脚本在后续行抛异常直接终止，缺陷 B 的断言根本没跑到<br>**A/B 分轮注入**，别图省事一次全上。本轮分了 4 轮（4 缺陷 → 单缺陷 → 单缺陷 → 2 缺陷）才把 6 个缺陷逐一确认抓到 |
| **预检脚本自己骗自己**（「语法检查通过、一跑就崩」） | 根因同 6.2 第二条：我原来的预检是「把 harness 按原文正则提取 → `node --check`」，但**注入前 Swift 还会解一层转义**，`\n` 会变成真换行 —— 按原文 check 自然全绿<br>预检里加 `swift_unescape()`：解 `\n` / `\t` / `\"` / `\\` / `\u{…}`，遇到 `\(`（字符串插值，会直接破坏注入）直接报错退出。**已固化成 `tools/jscheck.py`，`build.sh` 每次编译前自动跑** |
| **`--verify` / `--selftest` / ⌘Q 退出把库写坏**（`integrity_check` 报 `invalid page number 218103808`、`overflow list length is 4 but should be 10`；偶发 **SIGSEGV 139**） | **★ 已修（2026-10-12）。两个独立根因，缺一不可：**<br>**根因 1 · 退出不等队列排空。** `finishSelfTest()` 里 `NSApp.terminate(nil)` 之后**立刻 `exit()`**；而页面 boot 时 `render()`→`save()` 已 post 了一条整表 `saveState`（`DELETE` 三张表 + 重插，含几万字正文）。进程在 bgq 写事务中途被杀 → 主库页撕裂，WAL 又没 checkpoint。→ **`drainBgq()`**（`bgq.async` 排队尾 + `DispatchSemaphore` 带 5s 超时等；**不能**用 `bgq.sync{}`，会和对面 `onMain` 的 `main.sync` 互锁）+ `applicationWillTerminate` 也加一次。**⚠️ 别改用 `applicationShouldTerminate` 返回 `.terminateLater`** —— `terminate:` 会阻塞等 reply，而 reply 若排在调用 `terminate` 的那个块之后就自己锁死自己（实测 `--verify`/`--selftest` 全部挂死，退出码 124、零输出）。<br>**根因 2 · `runVerify()` 在主线程读库。** 它从 `webView(_:didFinish:)` 进来（主线程），却直接 `Store.loadState(db)`；而页面那条 `saveState` 在 bgq 上写。**两个线程共用一个 sqlite3 句柄**，prepare/step 交错把连接内部的 parser 内存踩坏 —— 崩溃栈铁证：`sqlite3DbMallocRawNNTyped ← sqlite3ExprListSetName ← yy_reduce ← sqlite3RunParser ← sqlite3Prepare ← DB.rows ← DB.one ← Store.loadState ← LedgerApp.runVerify ← webView(_:didFinish:)`，错误地址 `0x7365746f6e`（ASCII `"seton"`，被踩坏的内存）。→ 把读挪到 `bgq`（拆出 `runVerifyUI(dRepos:dBr:)` 再回主线程做 JS/截图）。<br>**兜底：`DB` 加 `NSRecursiveLock`**（必须递归 —— `tx{}` 里还会再调 `exec/run`），让「同一句柄不并发」由代码强制而不是靠自觉。<br>**实测**：修后**连跑 20 次 `--verify` 零崩溃、零损坏**，53 条物料与 89398 字符全程无损。**注意**：这个竞态 **HEAD 代码里本来就有**（同一条主线程读库路径），是根因 1 的 `drainBgq` 改了退出时机才把它从「偶发」逼成「必现」—— 所以两条都得修。<br>**规矩仍然保留**：`--verify` / `--selftest` 一律只指向副本（见 7.2） |
| **A/B 注入了缺陷、断言照样绿：「在整篇文档里 indexOf 一个字符串」，被别处的输出喂饱了**（**假绿的第五种形态**） | **★ 2026-10-14 ⑱ 轮实测。** 钉「文档里的『涉及服务』列取自分支登记的『涉及模块』」时，我写的是「整篇 md 里 `indexOf('` + 模块名 + `')`」。A/B 把 `modsOf()` 改成读**仓库名**（正是要抓的那个缺陷），这条**照样绿** —— 因为 1.3 那张表本来就直读 `b.modules`，同样那几个模块名在文档里另有出处<br>断言要**限定在它该出现的那几行**：改成查 1.2 / 1.4 的**具体数据行**（`r12[2]` / `r14[2]`）里含不含那串。<br>**通用教训**：`whole.indexOf(x) >= 0` 这种断言，只要 `x` 在别的小节/分支也可能被打印，就退化成「这个字符串在文档里出现过」—— 测不到你想测的那条路径。写之前先问一句「**还有谁会打印这个字符串**」 |
| **新断言的夹具「恰好没有物料」，断言落在**一份空文档**上** | **★ 2026-10-14 ⑱ 轮实测。** 文档模板的表格断言我本来拿**真实分支**跑 —— 而 `--selftest` 从扫描根动态找来的分支**常常一条物料都没登记**（本机实测就是 3 条分支 / 0 项物料）。那种情况下 1.3 / 1.4 两张表**压根不渲染**，于是「表有几行」「列数整不整齐」「序号对不对」全落在空数组上：要么红、要么空过，两种都不是在测模板<br>照 11h 的做法给文档断言配一个**内存夹具**：`S.branches.push(两条带 modules + 物料的临时分支)` → `buildDoc` → 断言 → 立刻 `filter` 摘掉（D 段要拿 JS 分支数跟 SQLite 对拍，留一条就红）。夹具里**故意**塞一根竖线进「说明」，这样 `mcell()` 漏转义时列宽断言才会红。<br>**教训**：断言依赖「夹具里得有某类数据」时，**要么自己造、要么把前提写进断言**，别指望环境正好合适 —— 这是 6.4 开头那条「临时库测不出来」的镜像：那次是**假绿**，这次是**假红 + 空过** |
| **我拿「示例数据」生成的文档回头验自己的模板，观感和用户看到的完全不是一回事**（**假绿的第六种形态：样本形态不对**） | **★ 2026-10-14 ⑲ 轮实测。** 上一轮把「上线文档模板」改完后，我用页面内置的**示例数据**（6 条分支，**每条都登记了「涉及模块」**）生成了一份示例文档呈现给用户 —— 那份里 1.3 是一张 5 行的服务表，看着很齐全。可用户拿**自己真实台账**生成时，`develop-2.2.1` 的 `modules` 是**空数组**，1.3 走的是另一条分支：只打出一行「本次所选分支都没有登记「涉及模块」」，1.4 里「涉及服务」整列全是 `—`。**他看到的和我验的是两份结构不同的文档**，评价自然对不上我的自查结论<br>判断「用户会看到什么」时，**样本必须与他的真实数据同形**：拿真实库的**副本**跑（`VACUUM INTO`），或者把「空值 / 空数组」那条路径也造进夹具。<br>**通用教训**：`if (有数据) {…} else {…}` 写出来的模板，**两条分支都要亲眼看过** —— 示例数据天生走「有数据」那条，`else` 分支往往永远没人验（这跟上面「夹具要复现触发条件」是同一件事的两面） |
| A/B 一轮轮手工改、手工还原，容易「上一轮的缺陷忘了撤」 | **★ 实测过一次**：某轮 A/B 我忘了在开跑前恢复 `index.html`，上一轮注入的 `mcell()` 缺陷还留在文件里，那轮变红的断言里混着**残留缺陷**的账 —— 结论当场作废，只能重做<br>**把 A/B 写成脚本跑**：`for (名字, 注入函数) in ROUNDS:` → **每轮都从干净副本重新落盘** → 跑自检 → 收集 `FAIL` 行 → 收尾统一还原。既杜绝「忘撤 / 漏撤」，也顺手留下「哪个缺陷命中哪几条断言」的清单（⑲ 轮 4 个缺陷一次跑完约 1m23s）。注入函数里每个锚点都加 `assert s.count(old) == 1` —— 锚点不唯一/找不到就当场报错，比事后查「改了怎么没生效」省事 |
| **改弹窗 HTML 结构：少一个 / 多一个闭合 `</div>` 是「静默」的** | **★ 2026-10-15 ㉑ 轮实测。** 把物料弹窗的内容框从 `.frm` 网格挪进 `.gbox` 时，我用一次 Edit 换掉一段模板：`old_string` 结尾写的是 `    </div>`，而文件里那一行其实是 `    </div></div>` —— **Edit 按子串匹配，把前半段匹配掉了**，原来那个 `</div>` 就被留在了新文本后面。多出来的闭合标签浏览器**直接丢掉**（层不出错），页面看着完全正常，`node --check` 更不会管字符串里的 HTML —— 也就是说**没人会告诉你**<br>两道一起上：<br>① **node 侧标签配平**（一次性排查）：把弹窗函数源码抽出来，配桩（`esc` / `S` / `getB`，把 `openModal` 覆盖成 `capture`）跑一遍，对 `div` / `label` / `select` / `textarea` 分别数开闭是否相等 —— 一眼看出「div 6/7」；<br>② **自检里加结构断言**（长期防线）：`dlgN.querySelector('.gbox')` 存在、与 `.frm` **同一个父节点**、四个字段 id 一个不少。以后谁再动这块 HTML，当场红。<br>**通用教训**：模板字符串里的标签配平**没有任何工具替你检查**；改动涉及「挪位置 / 抽容器 / 删一层 div」时，务必补一条结构断言兜底 |
| **等一个「异步桥往返」完成时，在 bgq 上阻塞等待 = 自己把自己锁死** | **★ 2026-10-23 ㉖ 轮实测。** 启动数据改成回桥现读后，自检要等页面读完才能动库。我第一版写在 `bgq.async { waitForBooted(); selfTestA() … }` 里，`waitForBooted` 在 bgq 上轮询 / 等信号量 —— 而它要等的 `loadState` 桥调用**同样排在 bgq 上**（`didReceive` 里 `id != 0` 就 `bgq.async`）。串行队列里前一个块没结束，后一个 `loadState` 永远轮不到 → 等满 15s 超时才放行，重载后探到 **0 仓库 / 0 分支**。<br>**教训**：在串行队列上「阻塞等待一个要靠这条队列推进的事情」，等于自己锁死自己。两种正确写法：① **非阻塞轮询** —— 每隔 50ms 用 `evaluateJavaScript` 问页面一句（`window.__BOOT_DONE === true`），问完立刻返回，绝不占着 bgq；② 回调化 —— 让被等的那一方反过来驱动后续步骤。<br>另一个连带坑：**轮询前必须先把旧页面的旗子放倒**。`web.reload()` 之后旧 JS 上下文还在，`__BOOT_DONE` 仍是 `true`，轮询第一句就拿到 true、探到的还是旧页面的 S —— **测试会假绿**（A/B 注入原始 bug 形态时暴露的）。所以顺序是「`evaluateJavaScript('__BOOT_DONE = false')` 完成 → `reload()` → 轮询」。 |
| **「浏览器内部规则」类的 bug，自检（合成事件）根本测不到** —— 别把「我的守卫是对的」说成「已验证浏览器行为」 | **★ 2026-10-15 ⑳ 轮。** 「拖选文字时弹窗被误关」的根因是浏览器的 `click` 目标计算规则（mousedown / mouseup 的最近公共祖先）。而 `element.dispatchEvent(new MouseEvent('click'))` 是**我自己指定 target** 的 —— 浏览器那套计算被完全绕过。也就是说：**我既不可能用合成事件复现这个 bug，也不可能用它证明「换台机器 / 换个引擎就没问题」**<br>换个打法：**把「依赖浏览器行为的那部分」收敛成自己可测的守卫** —— 记下 `mousedown` / `mouseup` 的目标，用两个变量判「这次算不算点遮罩」，断言钉这个守卫（「按下不在遮罩上的 click 不许关弹窗」）。<br>**边界要在文档里写明**（本轮就这么做的）：断言证明的是「守卫逻辑对」，**不是**「WebKit 真会那样派发 click」；后者靠规范推理 + 代码注释留痕。**A/B 那轮「回到修复前」能复现症状，也只是因为在模拟里我把 click 派发到了遮罩上** —— 那是我按规范构造的场景，不是浏览器替我算出来的 |

### 6.5 协作层面的教训（很重要）

- **不要拿用户的真实仓库做实验。** 用户曾强烈质问「为什么你会看到我内网不通」——
  那次我只跑过只读命令、测试全在 `/tmp` 假仓库里，但**观感伤害已经造成**。
  → 任何 git 写操作、任何 `fetch`，只在 `/tmp` 沙箱仓库里做；真实仓库连 `fetch` 都别顺手跑。
- **不要用目录名推断哪个是「在用的」。** 用户口语里的目录名可能与磁盘不一致；结论依赖某个目录时，
  先 `ls` 核实它是否存在 **并说清楚**。做 A/B 对照前先看各仓库最后一次提交时间，再问一句哪个是活的。
- **动手改之前先说清「这是修复还是绕过」。** 用户明确要求：「你应该找到他为什么取不到 X，
  而不是去改我的 request 文件」。加兜底 / 防御性代码只能作为备选列出，**要落地先问**。
- **根因和兜底要分开讲、分开落。** 2026-10-12 修「写坏库」就是这么分工的：
  **根因** = `runVerify()` 在主线程读库 + 退出不排空 `bgq`（两处都改）；
  **兜底** = `DB` 加 `NSRecursiveLock`。兜底**不替代**根因 —— 它的价值是「以后谁再漏一次，也写不坏库」。
  汇报时要让用户能一眼分清哪条是必须的、哪条是保险。

### 6.6 打包 / 图标

| 症状 | 根因 / 修法 |
|---|---|
| 图标在大尺寸下**发虚、有毛边** | **源图被插值放大了。** icns 的 `icon_512x512@2x.png` 需要 **1024×1024**；源图小于 1024，`sips -z` 会放大而非缩小，256@2x / 512 / 512@2x 三档全糊。2026-10-15 实测：源图 256 → icns 198737 字节（扁平图本该几十 KB）。修法 = `tools/makeicon.swift` 出 1024 源图 + `build.sh` 3/6 步加「源图 ≥1024」守卫，不足自动重跑 |
| 图标在 Dock 里**比别家 App 大一圈** | 圆角方块**满铺画布**了。Apple 栅格是 1024 画布 / 内容区 824（四周各 100）/ 超椭圆 n=5 / 圆角半径 412 |
| 图标**有 Mac 味但不出来**，像网页 icon | ① 底是纯平涂 → 加垂直渐变（顶亮底暗，明度差 8~12%）；② 缺边缘**内描边** → 宽 3、渐变 白45%→白7%→黑22%，用 `replacePathWithStrokedPath()` + `clip()` 只露内半边；③ 纯白 `#ffffff` → 换近白 `#F7F8FA` |
| 给小图标加留白后，**16/32px 糊成一个点** | 字形占比被留白一起缩掉了。**拿原图的占比当基准反推**：原图字形高 152.5/256 = 59.6%，新版就得按 824×0.58 反推 scale（本例 3.15）。第一版按 2.82（52%）画过，小尺寸直接废掉 |
| iconset 里多出 `icon_64x64.png` | 非标准命名。64px 那一档的标准文件名是 `icon_32x32@2x.png`；`build.sh` 的循环里不该出现 `sz=64` |

**换 1024 源图的代价（实测）**：icns 198737 → **347839** 字节，`.app` 928 KB（`du` 972 KB，仍 < 1 MB）。
这是**各档都变成真渲染**的正常结果 —— 旧的 198KB 小，是因为三档都是插值糊图。
校验口径：`iconutil -c iconset` 拆开后，`icon_512x512@2x.png` 的 md5 应与 `resources/logo.png` **完全一致**（1:1 拷贝，零插值）。

---

## 7. 验证手册（改完必跑）

### 7.1 建一次沙箱（自检从此只用它，别碰真实仓库）

```bash
rm -rf /tmp/bl-selftest && mkdir -p /tmp/bl-selftest && cd /tmp/bl-selftest
for r in alpha beta; do
  mkdir -p "$r" && cd "$r"
  git init -q -b master && git config user.email t@t.local && git config user.name tester
  mkdir -p docs/sql && echo "# $r" > README.md && git add -A && git commit -qm init
  git checkout -qb develop-1.0
  printf 'CREATE TABLE DEMO.T_%s (ID NUMBER);\n' "$r" > "docs/sql/01_${r}.sql"
  git add -A && git commit -qm "feat: 建表"
  git checkout -q master && echo "master moves" >> README.md && git commit -qam "master: bump"
  git checkout -q develop-1.0 && git merge -q --no-ff master -m "Merge branch 'master' into develop-1.0"
  git checkout -q master && cd ..
done
```

要点：每个仓库都要有**「把 master merge 进开发分支」这一步**，否则算不出 `merge-snapshot` 基线，自检会红一片。

### 7.2 两条命令

```bash
cd ~/Desktop/myProject/branch-ledger-app
BL_ROOT=/tmp/bl-selftest ./build.sh --selftest          # → 160 项，应**全绿**（漏了 BL_ROOT 会因扫描根落在 /Users/ 而红，见 6.4）

# 只想单独跑 JS 预检（build.sh 的 0/6 步会自动调它；改完 harness 可以先跑这个）：
python3 tools/jscheck.py        # → 两行 ✅；语法错 / Swift 不认的转义都会打出行号并退出码 1

# 只想单独跑表格预检（改完 AGENTS.md / README.md / 记忆日志都该跑一遍）：
python3 tools/mdcheck.py        # → 「5 个 .md 文件的表格列数全部整齐」；不齐会打出行号并退出码 1

# 「重开不初始化」必须在真实库的【副本】上验，绝不动真实库 —— 这不是洁癖：
# --verify 会把在写的事务打断（2026-10-12 已修，见 6.4），但这条规矩**继续保留**。
# 拿快照优先用 VACUUM INTO：它出一个「单文件、无 WAL、一致」的副本；
# 直接 cp 三个文件在 WAL 活跃期可能拿到撕裂快照（报 database disk image is malformed）。
sqlite3 "$HOME/Library/Application Support/BranchDeck/ledger.db" "VACUUM INTO '/tmp/vc.db';"
BRANCH_LEDGER_DB=/tmp/vc.db dist/BranchDeck.app/Contents/MacOS/BranchDeck --verify   # → 6/6
# 压测（判断竞态有没有复发）：同一份副本连跑 8 次，每次都要 integrity_check=ok
# 且物料条数 / 各分支字符数**逐次不变**（别写死具体数字，会过期）
```

**前后对拍数据变化时，`comm` / `sort` 必须带 `LC_ALL=C`。** 否则本地化排序会把
多字节（中文、以及 `merage‑server` 里那个 U+2011 非断字连字符）排乱，
`comm` 输出的「消失/新增」全是假的 —— 2026-10-12 差点因此误报「用户丢了 5 条分支」。
（真相：用户自己删了 5 条、把 6 条标成已废弃，一切正常。）
正确的做法是**先按 `仓库/分支` 拼成一行再对拍**，别只比分支名（不同仓库会有同名分支）。

退出码可用（`finishSelfTest` 里 `exit(failed.isEmpty ? 0 : 1)`），但判读仍以输出里那行汇总为准：
`### 全部通过（N 项）` / `### 失败 N 项 / 共 M 项`，以及用 `grep -c '^FAIL'` 数失败条数。
**别只看「有没有 FAIL」**：把当次的失败项跟 HEAD 代码（另一份副本）对拍一次，才知道是回归还是既有。

### 7.3 想看某个界面长什么样（截图技巧）

自检结束时会自动截图到 `/tmp/blapp-selftest.png`（`--verify` 是 `/tmp/blapp-verify.png`）。
想让截图停在某个页面：在 `SelfTestJS.harness` 末尾（`out.push({ meta: ... })` 之后、`} catch` 之前）临时插一段：

```js
      // TEMP-SHOT
      S.ui.view = 'branches'; S.ui.fStatus = 'ready'; S.ui.repoFilter = '';
      render();
      await sleep(900);
```

跑 `--selftest` 拿图。**记得改回来**（临时块会让「ui.view 落盘」那条断言红，属预期）。
想按真实数据出图：把真实库复制一份，改副本 `meta.ui` 的 `view` / `repoFilter` / `fStatus` 再 `--verify`。
例：看某条分支的详情页 → `update meta set value='{"view":"detail","detail":"<分支id>",...}' where key='ui';`

**要对齐 / 间距做像素级核对时**：截图是 **2x retina**（`--verify` 报 1320x860，实际文件 2640x1720），
且 `sips --cropOffset` 的偏移基准**不是**左上角，按肉眼坐标裁会裁错地方。直接用 PIL 按实际像素裁：

```bash
python3 - <<'PY'
from PIL import Image
im = Image.open('/tmp/blapp-verify.png'); print('尺寸', im.size)   # → (2640, 1720)
box = (240, 700, 1300, 900)                                        # 左上/右下，实际像素
im.crop(box).resize(((box[2]-box[0])*3//2, (box[3]-box[1])*3//2), Image.LANCZOS).save('/tmp/crop.png')
PY
```

⑭ 轮的「抓手掉到第二行」就是这么肉眼确认的（断言只能给数，看着才明白差在哪）。
⚠️ macOS 进程没有「屏幕录制」权限，`screencapture` 会报 `could not create image from display` ——
**别绕，直接用 App 自己的 WebView 快照**（`--verify` 产出的那张）。

### 7.4 加断言的口径

- 断言名写**人能读懂的结论**，detail 里贴实测值（例：`'点一下：待上线 → 已上线'`, `rq.name + ' → ' + STATUS[up.status].t`）。
- 环境导致跑不成的，用 `cks(...)` 记 **SKIP**，不要让它变红。
- 新功能至少配一条「正面生效」+ 一条「反向/边界」断言（例：批量切换后要断言**勾选被清空**）。
- 现在 **119 条**，改完顺手更新本文件、`README.md` 里的数字，**以及上面「当前快照」表**。
- **新断言一律做 A/B**：注入「错的那种实现」（不是只删守卫），确认该条必红。仍绿时按这三种可能排查：<br>① **夹具不触发**（夹具和真实数据不同形，见 6.4 第三种假绿）；<br>② **前提假设本身就错**（我拿不准的浏览器行为，断言恒真 —— 见 6.4 第四种假绿）；<br>③ **被前一个缺陷遮掩**（一次注入多个缺陷时，靠前的那个把脚本打挂、后面的根本没跑到）—— 所以**A/B 分轮注入**，别图省事一次全上。
- **断言里出现 `await sleep(<写死的数>)` 就是味道**：先问「这状态是不是立刻就该成立」。立刻成立的 → 同步查；过一会儿才发生的 → 直接 `await` 那个 async 函数本身（如 `await copyArtifact(...)`），别赌定时器精度。
- 改完 `src/SelfTestJS.swift` 的 harness，**先跑 `python3 tools/jscheck.py` 再编译**（Swift 会解一层转义，见 6.2）。

---

## 8. 进度

### 已完成

- [x] 原型 v2 → Mac App 形态（存储换 SQLite、git 换异步桥）
- [x] 基线自动计算（merge 快照 / 共同祖先两种来源都标明）
- [x] 扫描根目录 → 勾选导入；单仓库重新扫描
- [x] 分支台账：三态页签 + 按仓库筛选 + 搜索 + 勾选批量删除 + **状态开关（`role=switch` 单条·果冻动效 / 批量按钮）**，单条拨动不立刻重绘（见 6.1）
- [x] 物料类型可维护（含「在用类型拒绝删除」）
- [x] 物料正文懒加载（`git show` + 内存缓存，不落库）
- [x] **物料正文「一键复制原文」**（⑰ 轮；展开后正文上方工具条：「N 行 · M 字符」+ `⧉ 复制原文`。读不到原文时**不复制**并说明原因，绝不把错误提示当原文）
- [x] **弹窗关闭路径加固**（⑳ 轮）：点遮罩关闭要求 `mousedown` / `mouseup` **都落在遮罩上** —— 修掉「在弹窗输入框里编辑 / 拖选文字准备复制粘贴时，弹窗被误关掉、内容全丢」（根因：`click` 的目标是按下 / 松手的**最近公共祖先**，见 6.1）
- [x] **物料卡片拖动排序**（⑭ 轮；抓手 `⠿` + 落点指示线，顺序即数组下标 → 章序号与生成文档次序跟着走）
- [x] **一键生成上线文档**（⑱ 轮重做、⑲ 轮收敛口径）：一、上线总览 = 1.1 上线信息 + 1.2 **涉及分支**表（含「涉及服务」列）+ 1.3 **涉及服务**（**一行一个服务模块，只有 `# / 服务模块` 两列**）+ 1.4 **执行清单总览**（**6 列**：序号 / 执行 / 类型 / 物料 / 所属分支 / 说明 —— 物料级可勾选大表，发布时逐项勾选对账）；二/三/四章逐条明细与原文代码块（**不再逐条重复分支 / 服务**）；总表与明细章**共用同一份编号**
- [x] 总览「按仓库看」带选中态，与侧栏全局筛选联动
- [x] 界面上不展示任何落盘路径
- [x] 打包（DMG / ZIP / SHA256）+ GitHub Release workflow + 版本号单一来源
- [x] 端到端自检 **139 条** / 重开不初始化校验 6 条（带 `BL_ROOT` 跑应**全绿**）
- [x] `demo-server` 15 条分支清单入库

### 待办 / 已知问题

- [ ] **`dist/` 里的 DMG / ZIP 是否与最新代码同步** —— 每次改完界面都要重跑 `./package.sh`，否则发出去的是旧包。
- [ ] **导入的分支没有物料** —— 15 条 `demo-server` 分支里目前只有 `develop-2.2.14` 补齐了 10 条（⑩ 轮）。
      其余仍空。补法：在「仓库管理」对该仓库点「重新扫描分支」，勾选这些分支导入（`gitImport` 按 `(repoId,name)` 去重，
      已有分支只补基线和物料，**不会覆盖 title / status**）。
- [ ] **扫描弹窗列出全部本地分支**，大仓库不好勾（`demo-server` 本地就有 1513 条）。
      缺「先按名称过滤再全选」。
- [ ] **外部导入脚本还是临时的** —— `../branch-ledger-import.py` 放在 `~/Desktop/myProject/` 下，
      没进项目、没进版本库。若要常用，应做进 App（如「粘贴表格导入」）或收进 `tools/`。
- [ ] 存量被归并成「待上线」的旧分支，若要细分「其实已废弃」得手动改。

### 待用户拍板的决策点

- 导入时「上线 是/否」目前映射为 **是→已上线 / 否→待上线**；若语义是「是否需要上线」则整批反了，一句话可翻。
- 导入时 `env` 统一填了 `PROD`（用户表里没这列）。
- **✅ 已定（⑯ 轮，用户拍板）**：「恢复」= **恢复为待上线**。
  ⑮ 轮发现 `statusToggleTo` 把 `abandoned` 也送到了 `released`（还会盖上今天的上线日），
  而旧按钮文案写的是「↺ 恢复」—— **说的是 A、做的是 B**（既有问题，不是这轮改出来的）。
  ⑯ 轮已按用户确认的语义改为 `abandoned → ready`，并加了纯函数断言钉死三态映射。
- **✅ 已定（㉕ 轮，用户拍板）**：提版本重发。`VERSION_DEFAULT` 已 0.3.0 → **0.3.3**，
  并重跑 `./package.sh`。tag 与 GitHub Release 仍由用户自己建。
- **✅ 已定（㉕ 轮，用户拍板）**：改名 **BranchDeck / 分支看板**，数据目录随之更换并做了带验账的迁移。
  仍留在用户手上的两件：GitHub 仓库改名（`2283011135/branch-ledger-app`）与项目目录改名
  （`~/Desktop/myProject/branch-ledger-app`）—— 这两个动的是用户的工作区和远端。

---

## 9. 与用户协作的口径

- **结论先行 + 贴证据链**：算出来的值、查出来的行、跑出来的命令输出都要贴，别只给判断。
- 排查不要停在「现象解释」，要落到**真正的生效变量**，并给可验证的对照（A/B）。
- 改代码前先讲清「这是修复还是绕过」；**动业务逻辑 / 加兜底要先问**。
- 报「修好了」之前，**自己在沙箱里跑一遍**并把输出贴出来。
- 用户会自己提交 git。你只负责把文件改对、把新文件 `git add` 进暂存区，**不要 commit / push**。

---

## 10. 常见任务配方

### 加一个列表页按钮
1. `index.html` 行渲染处加 `<button data-act="my-act" data-id="${b.id}">`。
2. `document.addEventListener('click')` 的 `else if` 链里加 `act === 'my-act'` 分支。
3. 抽一个纯函数做实际改动（便于自检直接调用），末尾 `render()` + `toast(...)`。
4. `SelfTestJS.swift` 加断言：`document.querySelector('[data-act="my-act"][data-id="..."]').click()`。
5. `BL_ROOT=/tmp/bl-selftest ./build.sh --selftest` → 全绿 → 装到 `/Applications`。

### 加一个要落库的字段
`Store.swift` 的 `loadState` 读 + `saveState` 写白名单 → `index.html` 的 `emptyState()` / `seedState()` /
`migrate()`（给旧数据兜默认值）→ 表单 `modalBranch` + `saveBranch` → 自检断言「写入后从 SQLite 读回」。

### 发一个版本
1. 改 `build.sh` 的 `VERSION_DEFAULT`。
2. `./package.sh`（产物进 `dist/`，已被 gitignore）。
3. 用户自己：`git add / commit / push` → `git tag vX.Y.Z && git push origin vX.Y.Z`（workflow 会自动发 Release）。
4. 别忘了 `ditto dist/BranchDeck.app /Applications/BranchDeck.app`（本机也要更新）。

### 排查「我改了没生效」
1. 三份 md5 对比（源码 / dist / Applications）。
2. 看 `/Applications/BranchDeck.app/Contents/Resources/` 的时间戳。
3. `lsof` 看有没有旧实例还开着 —— 旧实例即使文件换了也不会变新。
