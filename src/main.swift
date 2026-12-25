// main.swift — 分支看板 · Mac App 外壳
//
// 结构：原生 NSWindow + WKWebView 装现有 index.html，数据走 SQLite，git 走 Process。
//
// 桥的方向：
//   JS → Swift  window.webkit.messageHandlers.ledger.postMessage({id,name,args})
//   Swift → JS  evaluateJavaScript("ledgerBridge._resolve(id, ok, data)")
//   启动注入    WKUserScript(atDocumentStart)：把 window.ledgerBridge 和 window.__LEDGER_BOOT 塞进去
//               —— 读类操作（load/loadConfig）因此可以保持同步，页面脚本不用等。
//
// 用法：
//   ./BranchDeck              正常运行
//   ./BranchDeck --selftest   跑端到端自检（真实 SQLite + 真实 git + 真实 WebView），打完报告退出

import Cocoa
import WebKit
import SQLite3          // import 是文件级作用域：LedgerKit 里 import 了，这里也要 import 才看得见 sqlite3_*

let SELFTEST = CommandLine.arguments.contains("--selftest")
/// --verify：不清库、不写库，只把页面加载起来，报告它从磁盘读到了什么，然后截图退出。
/// 用来验证那条铁律 —— 「重开拿到的是磁盘上的台账，不是初始化出来的空台账」。
let VERIFY = CommandLine.arguments.contains("--verify")
let SELFTEST_SHOT = "/tmp/blapp-selftest.png"

// 自检写到临时库，绝不动用户真实的 ledger.db
if SELFTEST && getenv("BRANCH_LEDGER_DB") == nil {
    let tmp = "/tmp/branchledger-selftest.db"
    for suffix in ["", "-wal", "-shm"] {
        try? FileManager.default.removeItem(atPath: tmp + suffix)
    }
    setenv("BRANCH_LEDGER_DB", tmp, 1)
}

// ════════════════════════════════════════════════════════ 桥协议

/// 把任意 JSON 可序列化对象转成能塞进 JS 源码的字面量。
/// 注意 U+2028 / U+2029：JSON 允许，但 JS 源码里是换行符，会炸语法。
func jsLiteral(_ any: Any) -> String {
    func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{2028}", with: "\\u2028")
         .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }
    // 对象 / 数组：直接序列化就是合法字面量
    if JSONSerialization.isValidJSONObject(any),
       let d = try? JSONSerialization.data(withJSONObject: any),
       let s = String(data: d, encoding: .utf8) {
        return escape(s)
    }
    // 字符串 / 数字 / 布尔 / null：包一层数组再剥掉 [ ]（不能靠数位数去切 {"v":...}，
    // 那样很容易把值的第一个字符也切掉 —— 一旦切坏，整个注入脚本会因语法错误被静默丢弃）
    if let d = try? JSONSerialization.data(withJSONObject: [any]),
       var s = String(data: d, encoding: .utf8) {
        s.removeFirst()     // [
        s.removeLast()      // ]
        return escape(s)
    }
    return "null"
}

func asDict(_ v: Any?) -> [String: Any] { (v as? [String: Any]) ?? [:] }

// ════════════════════════════════════════════════════════ App

final class LedgerApp: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {

    var db: DB!
    var win: NSWindow!
    var web: WKWebView!

    /// 所有 git / SQLite 工作都在这条**串行**后台队列上跑。
    /// 两个理由：
    ///   1. git（Process.waitUntilExit）会阻塞执行它的线程 —— 放主线程会让界面在
    ///      fetch / 扫描期间整个冻住（分支多的大仓库，光远端分支就上千条）。
    ///   2. 串行 → 同一个 sqlite3 句柄不会被并发写，也不会有两个 git 同时抢仓库锁。
    /// 需要 AppKit 的命令（面板/剪贴板/Finder/退出）在 handleThrowing 里用 onMain 跳回主线程。
    private let bgq = DispatchQueue(label: "com.hzr.branchdeck.bg")

    /// ★ 等页面 boot 完成（2026-10-23 随「启动数据改为回桥现读」一起加）。
    ///
    /// 启动数据以前由 `bootScript()` 烤进 WKUserScript，页面 synchronously 就有；
    /// 现读之后是一次异步桥往返，`didFinish` 触发自检 / `--verify` 时页面可能还没读完。
    /// 那两个入口都要先等它跑完，否则量到的是空 S（会把一百多条断言全带红）。
    ///
    /// ★★ 只能**非阻塞**地等。`loadState` 那次桥调用排在 bgq 上，如果在 bgq 上
    /// 阻塞等待（轮询 / 信号量都算），就把要等的那次调用堵在了自己身后 ——
    /// 2026-10-23 实测：在 bgq 上轮询等 booted，重载后探到 0 仓库 / 0 分支，
    /// 等满 15s 超时才轮到 loadState 执行。所以这里是「每隔一会问页面一句」，
    /// 问完立刻返回，绝不占着 bgq。
    ///
    /// 判据用页面自己竖的旗子 `window.__BOOT_DONE`，不再走桥传哨兵消息：
    /// 少一条消息往返，也不用在 Swift 侧维护「第几次 boot」的代次。
    private func pollBootReady(_ body: @escaping () -> Void, _ deadline: Double = 20) {
        let js = "(window.__BOOT_DONE === true)"
        web.evaluateJavaScript(js) { [weak self] v, _ in
            guard let self = self else { return }
            if (v as? Bool) == true { body(); return }
            if deadline <= 0 { body(); return }        // 页面没起来也照样往下走（断言会红，但不会挂住）
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.pollBootReady(body, deadline - 0.05)
            }
        }
    }

    /// 自检用
    var checks: [(Bool, String, String)] = []
    var skips: [(String, String)] = []
    var shotDone = false
    /// 自检只跑一遍（E 段会真的 reload 页面，didFinish 会因此再来一次）
    private var selftestStarted = false

    /// 需要在主线程执行的命令（AppKit 面板、剪贴板、Finder、退出…）
    private static let mainThreadCommands: Set<String> = [
        "pickRepoDir", "pickDir", "openPath", "openDataDir", "revealDb",
        "exportFile", "copy", "quit", "notify"
    ]

    /// 从后台队列回到主线程同步执行
    @discardableResult
    private func onMain<T>(_ body: () -> T) -> T {
        if Thread.isMainThread { return body() }
        return DispatchQueue.main.sync(execute: body)
    }

    // ────────────────────────────────── 启动

    func applicationDidFinishLaunching(_ note: Notification) {
        db = DB(Paths.db)
        if db == nil {
            let a = NSAlert()
            a.messageText = "打不开数据库"
            a.informativeText = Paths.db
            a.runModal()
            NSApp.terminate(nil)
            return
        }

        buildMenu()

        let cfg = WKWebViewConfiguration()
        let ucc = WKUserContentController()
        ucc.add(self, name: "ledger")
        ucc.addUserScript(WKUserScript(source: bootScript(), injectionTime: .atDocumentStart,
                                       forMainFrameOnly: true))
        cfg.userContentController = ucc
        cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")   // 允许右键"检查元素"

        let rect = NSRect(x: 0, y: 0, width: 1320, height: 860)
        web = WKWebView(frame: rect, configuration: cfg)
        web.navigationDelegate = self
        web.uiDelegate = self          // 不设的话 confirm()/alert() 会被静默丢掉，确认框全部返回 false
        web.setValue(false, forKey: "drawsBackground")

        win = NSWindow(contentRect: rect,
                       styleMask: [.titled, .closable, .miniaturizable, .resizable],
                       backing: .buffered, defer: false)
        win.title = "分支看板"
        win.minSize = NSSize(width: 1040, height: 620)
        win.contentView = web
        win.center()
        win.makeKeyAndOrderFront(nil)

        if SELFTEST || VERIFY { NSApp.setActivationPolicy(.accessory) }

        let html = Bundle.main.url(forResource: "index", withExtension: "html")
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath + "/app/index.html")
        web.loadFileURL(html, allowingReadAccessTo: html.deletingLastPathComponent())

        if !SELFTEST && !VERIFY { NSApp.activate(ignoringOtherApps: true) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }

    /// ★ 退出前必须等串行队列排空（见 AGENTS.md 6.4）。
    /// 页面每次 render() 都会 post 一次整表 saveState（DELETE 三张表 + 重插，正文几万字）；
    /// 进程如果在它写事务的中途被杀，主库会落下撕裂的页（`integrity_check` 报
    /// `invalid page number`），此时 WAL 也救不回来 —— 实测跑 3 次坏 2 次。
    /// 用「排到队尾 + 带超时等待」而不是 `bgq.sync { }`：万一队列里正堵着一条要
    /// onMain 的命令（打开面板 / 剪贴板那几条），sync 会和主线程互相等死；
    /// 带超时最坏只是晚退几秒，不会把 App 卡住。
    /// 试过用 applicationShouldTerminate 返回 .terminateLater，**不行**：
    /// `terminate:` 会阻塞等 reply，而 reply 若排在调用 terminate 的那个块之后就是自己锁死自己。
    private func drainBgq(_ seconds: Double = 5) {
        let sem = DispatchSemaphore(value: 0)
        bgq.async { sem.signal() }
        _ = sem.wait(timeout: .now() + seconds)
    }

    /// ⌘Q / 关窗退出走这条：等写事务做完再退
    func applicationWillTerminate(_ n: Notification) { drainBgq() }

    /// 页面脚本运行前注入：桥 + 运行模式 + 版本 + 库路径。
    ///
    /// ★ 这里**刻意不注入台账数据**（2026-10-23 删掉 `__LEDGER_BOOT` / `__LEDGER_CONFIG`）。
    ///
    /// 以前是把 `Store.loadState(db)` 的结果烤进这段脚本文本里。WKUserScript 的源码
    /// 在建 WKWebView 那一刻就定死了，而它会在**每次页面加载**时重新执行 —— 于是
    /// ⌘R 重载（`reload()`）或 WebKit 进程重启后，页面拿到的还是**启动瞬间**的旧快照；
    /// 紧接着 boot() 里的 render() → save() 又把这份旧状态整表写回库，用户启动后
    /// 新加的仓库 / 分支 / 物料被当场抹掉。实测复现：库里 5 个仓库被覆盖回 4 个，
    /// 连那条分支一起消失（WAL 逐帧对拍确认）。
    ///
    /// 现在启动数据由页面 boot 时回桥现读（`loadState` / `loadConfig` 两条命令，
    /// 都在 bgq 上跑），重载多少次读到的都是当次磁盘上的最新数据。
    /// 剩下的都是进程级常量，重载不会变，留在注入里是安全的。
    private func bootScript() -> String {
        return """
        (function(){
          window.__LEDGER_MODE = 'mac';
          window.__LEDGER_VERSION = \(jsLiteral(appVersion));
          window.__LEDGER_DB = \(jsLiteral(Paths.db));
          window.__LEDGER_SELFTEST_ROOT = \(jsLiteral(ProcessInfo.processInfo.environment["BL_ROOT"] ?? ""));
          var seq = 0, cbs = {};
          window.ledgerBridge = {
            call: function(name, args){
              return new Promise(function(resolve, reject){
                var id = ++seq; cbs[id] = { res: resolve, rej: reject };
                window.webkit.messageHandlers.ledger.postMessage({ id: id, name: name, args: args || {} });
              });
            },
            post: function(name, args){
              window.webkit.messageHandlers.ledger.postMessage({ id: 0, name: name, args: args || {} });
            },
            _resolve: function(id, ok, data){
              var cb = cbs[id]; if (!cb) return; delete cbs[id];
              if (ok) { cb.res(data); }
              else { cb.rej(new Error(typeof data === 'string' ? data : '桥调用失败')); }
            }
          };
        })();
        """
    }

    // ────────────────────────────────── 配置（根目录 / 仓库路径）

    /// 版本号唯一来源是 Info.plist 的 CFBundleShortVersionString，由 build.sh 的
    /// VERSION_DEFAULT 写进去（package.sh / Actions 可覆盖）。直接 swiftc 跑源码时
    /// 没有 bundle，退回 "dev" —— 界面上就是 v dev，一眼能看出是没打包的临时跑法。
    private var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "dev"
    }

    private func loadConfig() -> [String: Any] {
        if let raw = db.metaGet("config"),
           let d = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] {
            return d
        }
        return ["root": NSHomeDirectory() + "/Desktop", "repos": [String]()]
    }
    private func saveConfig(_ cfg: [String: Any]) {
        if let d = try? JSONSerialization.data(withJSONObject: cfg),
           let s = String(data: d, encoding: .utf8) { db.metaSet("config", s) }
    }

    // ────────────────────────────────── 命令分发

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let body = m.body as? [String: Any],
              let name = body["name"] as? String else { return }
        let id = body["id"] as? Int ?? 0
        let args = asDict(body["args"])

        if id == 0 {                                   // fire-and-forget
            bgq.async { [weak self] in self?.handle(name, args) }
            return
        }
        bgq.async { [weak self] in
            guard let self = self else { return }
            var payload: Any = NSNull()
            var ok = true
            do {
                payload = try self.handleThrowing(name, args)
            } catch {
                ok = false
                payload = error.localizedDescription
            }
            let js = "window.ledgerBridge && window.ledgerBridge._resolve(\(id), \(ok ? "true" : "false"), \(jsLiteral(payload)));"
            DispatchQueue.main.async { self.web.evaluateJavaScript(js) }
        }
    }

    /// fire-and-forget 分支用（写类命令：不看结果，但错误也不能炸）
    @discardableResult
    private func handle(_ name: String, _ a: [String: Any]) -> Any {
        do { return try handleThrowing(name, a) }
        catch { return ["ok": false, "err": error.localizedDescription] }
    }

    private func handleThrowing(_ name: String, _ a: [String: Any]) throws -> Any {
        switch name {
        case "loadState":
            // 启动数据现读的入口（2026-10-23，见 bootScript 的注释）。
            // 必须走桥而不能烤进 WKUserScript：那份快照在重载后会变旧，并被 boot 的
            // render()→save() 整表写回库，把用户启动后新增的数据抹掉。
            return Store.loadState(db)

        case "loadConfig":
            return loadConfig()

        case "save":
            Store.saveState(db, asDict(a["data"]))
            return ["ok": true]

        case "saveConfig":
            saveConfig(a["cfg"] as? [String: Any] ?? [:])
            return ["ok": true]

        case "inspectRepo":
            return Git.inspectRepo(str(a, "path")) ?? NSNull()

        case "pickRepoDir":
            return pickDirectory(title: "选择 git 仓库目录") ?? NSNull()

        case "pickDir":
            return pickDirectory(title: "选择目录") ?? NSNull()

        case "newRepo":
            return Git.newRepo(parent: str(a, "parent"), name: str(a, "name"),
                               main: str(a, "main"), remote: str(a, "remote"))

        case "listRepos":
            return Git.listRepos(str(a, "root"))

        case "scanRepo":
            return Git.scanRepo(str(a, "repo"))

        case "scanBranch":
            return Git.scanBranch(str(a, "repo"), str(a, "branch"))

        case "scanAll":
            let root = str(a, "root")
            let repos = (a["repos"] as? [String]) ?? []
            if !repos.isEmpty { return repos.map { Git.scanRepo($0) } }
            return Git.listRepos(root).map { Git.scanRepo($0["path"] ?? "") }

        case "gitFetch":
            return Git.gitFetch(str(a, "repo"))

        case "gitFetchAll":
            let repos = (a["repos"] as? [String]) ?? []
            return repos.map { p -> [String: Any] in
                let r = Git.gitFetch(p)
                return ["path": p, "name": (p as NSString).lastPathComponent,
                        "ok": r["ok"] ?? false, "err": r["err"] ?? "", "remoteCount": r["remoteCount"] ?? 0]
            }

        case "gitCheckout":
            return Git.gitCheckout(str(a, "repo"), str(a, "branch"), pull: (a["pull"] as? Bool) ?? true)

        case "currentBranch":
            return Git.currentBranch(str(a, "repo"))

        case "readRepoFile":
            return Git.readRepoFile(str(a, "repo"), str(a, "rel"), str(a, "ref"))

        case "openPath":
            let p = str(a, "path")
            if !p.isEmpty { onMain { NSWorkspace.shared.open(URL(fileURLWithPath: p)) } }
            return ["ok": true]

        case "openURL":
            let u = str(a, "url")
            if !u.isEmpty, let url = URL(string: u) { onMain { NSWorkspace.shared.open(url) } }
            return ["ok": true]

        case "checkUpdate":
            return checkUpdate()

        case "openDataDir":
            onMain { NSWorkspace.shared.open(Paths.support) }
            return ["ok": true]

        case "revealDb":
            onMain { NSWorkspace.shared.selectFile(Paths.db, inFileViewerRootedAtPath: Paths.support.path) }
            return ["ok": true]

        case "exportJson":
            return ["path": Store.exportJSON(db), "dir": Paths.support.path]

        case "copy":
            onMain {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(str(a, "text"), forType: .string)
            }
            return ["ok": true]

        case "exportFile":
            return onMain { saveTextToFile(name: str(a, "filename"), text: str(a, "text")) }

        case "notify":
            return ["ok": true]

        case "quit":
            DispatchQueue.main.async { NSApp.terminate(nil) }
            return ["ok": true]

        case "ping":
            return ["pong": true, "app": "分支看板", "sqlite": String(cString: sqlite3_libversion())]

        /// 自检专用：在临时目录里把「改名迁移」的几条路径全跑一遍。
        /// 种子库 = 当前正在用的库（自检模式下就是 /tmp/branchledger-selftest.db 沙箱库），
        /// **绝不碰真实台账**。真实迁移在 Paths.support 初始化时已经跑过，且幂等。
        /// 返回各场景的结果串，JS 侧逐条断言。
        case "selftestMigrate":
            let fm = FileManager.default
            let base = NSTemporaryDirectory()
            let rm:   (String) -> Void = { p in try? fm.removeItem(atPath: p) }
            let mkdir:(String) -> Void = { p in try? fm.createDirectory(atPath: p, withIntermediateDirectories: true) }
            let seed: (String, Bool) -> Void = { dir, garbage in
                rm(dir); mkdir(dir)
                let dst = dir + "/ledger.db"
                if garbage {                                   // 坏种子：内容不是 SQLite 库
                    try? "这不是一个 SQLite 库".write(toFile: dst, atomically: true, encoding: .utf8)
                    return
                }
                // 三个文件一起搬 —— WAL 模式下只拷 .db 会丢未合并的事务
                for suf in ["", "-wal", "-shm"] {
                    let src = Paths.db + suf
                    if fm.fileExists(atPath: src) { try? fm.copyItem(atPath: src, toPath: dst + suf) }
                }
            }
            let o1 = base + "bl-mig-old-1", n1 = base + "bl-mig-new-1"
            let o2 = base + "bl-mig-old-2", n2 = base + "bl-mig-new-2"
            seed(o1, false)
            // 源目录里实际有几个文件（沙箱库的 WAL 可能恰好是空的，所以不能写死）
            let srcFiles = ["", "-wal", "-shm"].filter { fm.fileExists(atPath: Paths.db + $0) }
            let fresh    = Paths.migrateLegacySupportDir(legacyDir: o1, targetDir: n1)
            let copied   = ["", "-wal", "-shm"].filter { fm.fileExists(atPath: n1 + "/ledger.db" + $0) }
            let again    = Paths.migrateLegacySupportDir(legacyDir: o1, targetDir: n1)   // 幂等
            let noLegacy = Paths.migrateLegacySupportDir(legacyDir: base + "bl-mig-nope", targetDir: n1)
            seed(o2, true)
            let garbage   = Paths.migrateLegacySupportDir(legacyDir: o2, targetDir: n2)
            let rolledBack = !fm.fileExists(atPath: n2 + "/ledger.db")   // 坏库必须被撤掉
            for d in [o1, n1, o2, n2] { rm(d) }                          // 收尾清干净
            return ["ok": true, "fresh": fresh, "again": again, "noLegacy": noLegacy,
                    "garbage": garbage, "rolledBack": rolledBack,
                    "srcFiles": srcFiles, "copiedFiles": copied]

        default:
            throw NSError(domain: "ledger", code: 404,
                          userInfo: [NSLocalizedDescriptionKey: "未知命令：\(name)"])
        }
    }

    // ────────────────────────────────── 检查更新

    /// 发布仓库（GitHub Releases）。改远端只改这一处。
    private static let githubRepo = "2283011135/branch-ledger-app"

    /// 从系统 git 凭据里取 github.com 的 token。
    ///
    /// **为什么必须要有它**：发布仓库是**私有**的，而 GitHub 对私有仓库的匿名 API
    /// 请求一律返回 **404**（不给 403 —— 它连「这仓库存在」都不肯透露）。
    /// 于是「没权限看」和「还没发布过 Release」在匿名视角下长得一模一样，
    /// 界面就把「你已经有 v0.3.1 了」误报成了「还没有发布过 Release」。
    /// 2026-10-12 实测：匿名 404；带上 token → 200，latest = v0.3.1（共 2 条 Release）。
    ///
    /// **为什么借 `git credential fill`、而不是自己读钥匙串**：
    /// 真正访问钥匙串的是 git 自带的 `git-credential-osxkeychain`（Apple 签名、
    /// 用户早就授权过）；而本 App 是 **ad-hoc 临时签名**，每次重编 CDHash 都变，
    /// 自己去读就变成「每重编一次弹一次授权」。借 git 的手 → 零配置、不弹窗。
    ///
    /// ⚠️ 返回值是机密：只用来拼 Authorization 头，**不打印、不落库、不进界面**。
    /// 拿不到（换机器 / 没配凭据 / 钥匙串真弹框超时）就返回空串，调用方降级成匿名请求。
    private func githubToken() -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["credential", "fill"]
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"       // 别停在终端上等输入
        env["GIT_ASKPASS"] = "/usr/bin/true"   // 也别弹 GUI 输入框
        p.environment = env

        let stdinPipe = Pipe(), stdoutPipe = Pipe()
        p.standardInput = stdinPipe
        p.standardOutput = stdoutPipe
        p.standardError = FileHandle.nullDevice

        let sem = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in sem.signal() }      // 必须在 run() 之前挂好，否则有竞态

        var data = Data()
        let group = DispatchGroup()
        do { try p.run() } catch { return "" }

        // 管道输出只有几十字节，但保险起见还是并发读，别让它和 wait() 互等
        DispatchQueue.global().async(group: group) {
            data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        }
        stdinPipe.fileHandleForWriting.write(Data("protocol=https\nhost=github.com\n\n".utf8))
        try? stdinPipe.fileHandleForWriting.close()

        // 带超时：万一钥匙串真弹了个授权框，git 会一直等 —— 不能把 bgq 串行队列焊死在这儿
        if sem.wait(timeout: .now() + 8) == .timedOut {
            p.terminate()
            _ = sem.wait(timeout: .now() + 2)
            try? stdoutPipe.fileHandleForReading.close()
            return ""
        }
        group.wait()

        guard p.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8) else { return "" }
        for line in text.split(separator: "\n") where line.hasPrefix("password=") {
            return String(line.dropFirst("password=".count))
        }
        return ""
    }

    /// 查 GitHub 最新 Release，跟当前版本比。
    /// 注意：这条命令跑在 bgq 串行后台队列上，所以这里用信号量**同步等**结果不会冻界面。
    /// 「网络不通」「还没发布过 Release」都当成正常结果返回（ok=false / latest=""），
    /// 交给界面去说，不抛异常 —— 否则用户只会看到一句桥调用失败。
    private func checkUpdate() -> [String: Any] {
        let current = appVersion
        var out: [String: Any] = [
            "ok": true, "current": current, "latest": "", "hasUpdate": false,
            "url": "https://github.com/\(Self.githubRepo)/releases", "err": ""
        ]
        guard let url = URL(string: "https://api.github.com/repos/\(Self.githubRepo)/releases/latest") else {
            out["ok"] = false; out["err"] = "发布地址无效"; return out
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("BranchDeck/\(current)", forHTTPHeaderField: "User-Agent")

        // 私有仓库：匿名请求会被 GitHub 用 404 挡掉（见 githubToken 的注释），
        // 所以尽量带上系统 git 凭据里的 token。只有 token 为空才退回匿名。
        let token = githubToken()
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }

        let sem = DispatchSemaphore(value: 0)
        var data: Data?, code = 0, netErr = ""
        URLSession.shared.dataTask(with: req) { d, resp, e in
            data = d
            code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            netErr = e?.localizedDescription ?? ""
            sem.signal()
        }.resume()
        /* 超时兜底：URLSession 自己也会超时，但万一回调没回来也别把后台队列焊死 */
        _ = sem.wait(timeout: .now() + 25)

        if !netErr.isEmpty { out["ok"] = false; out["err"] = netErr; return out }
        if code == 404 {
            /* 带 token 还是 404 → 这才是真的「仓库里还没有 Release」。
               没带 token 的 404 说明不了问题：私有仓库匿名一律 404，别再说成
               「还没发布过」—— 那句话正是 2026-10-12 那次误报的来源。 */
            if token.isEmpty {
                out["ok"] = false
                out["err"] = "取不到 GitHub 凭据，查不了私有仓库的 Release"
                    + "（匿名请求一律 404）。配置一次 git 凭据即可："
                    + "git credential 里存一个带 repo 权限的 PAT"
            }
            return out
        }
        if code == 401 || code == 403 {
            out["ok"] = false
            out["err"] = "GitHub 凭据无效或权限不足（HTTP \(code)）："
                + "该仓库的 Release 需要带 repo 权限的 token"
            return out
        }
        if code != 200 { out["ok"] = false; out["err"] = "GitHub 返回 HTTP \(code)"; return out }
        guard let d = data,
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            out["ok"] = false; out["err"] = "返回内容不是 JSON"; return out
        }
        let tag = (j["tag_name"] as? String) ?? ""
        let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        if let u = j["html_url"] as? String, !u.isEmpty { out["url"] = u }
        out["latest"] = latest
        out["name"] = (j["name"] as? String) ?? ""
        out["publishedAt"] = (j["published_at"] as? String) ?? ""
        out["hasUpdate"] = !latest.isEmpty && Self.versionNewer(latest, than: current)
        return out
    }

    /// 语义化版本比较：a 比 b 新才返回 true。
    /// 不能直接比字符串 —— "0.10.0" < "0.9.0" 会算错。逐段比数字，缺的段按 0 补。
    static func versionNewer(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            s.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
        }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0
            let r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    private func str(_ a: [String: Any], _ k: String) -> String { (a[k] as? String) ?? "" }

    private func pickDirectory(title: String) -> [String: Any]? {
        /* 面板必须在主线程；选完之后的 git 探针回到调用线程（后台队列）跑，
           免得 inspectRepo 那几个 git 调用卡在面板会话里。 */
        let picked: String? = onMain {
            let panel = NSOpenPanel()
            panel.title = title
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return nil }
            return url.path
        }
        guard let path = picked else { return nil }
        return Git.inspectRepo(path)
            ?? ["path": path, "name": (path as NSString).lastPathComponent, "isRepo": false]
    }

    private func saveTextToFile(name: String, text: String) -> [String: Any] {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name.isEmpty ? "上线准备.md" : name
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return ["ok": false, "cancel": true] }
        do { try text.write(to: url, atomically: true, encoding: .utf8) }
        catch { return ["ok": false, "err": error.localizedDescription] }
        return ["ok": true, "path": url.path]
    }

    // ────────────────────────────────── 菜单

    private func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 分支看板", action: #selector(showAbout), keyEquivalent: "")
            .target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "打开数据目录", action: #selector(openData), keyEquivalent: "d").target = self
        appMenu.addItem(withTitle: "在访达中显示数据库", action: #selector(revealDB), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 分支看板", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 分支看板", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit

        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let view = NSMenu(title: "视图")
        view.addItem(withTitle: "重新载入", action: #selector(reload), keyEquivalent: "r").target = self
        view.addItem(withTitle: "开发者工具", action: #selector(devTools), keyEquivalent: "i").target = self
        view.addItem(.separator())
        view.addItem(withTitle: "实际大小", action: #selector(zoomReset), keyEquivalent: "0").target = self
        viewItem.submenu = view

        NSApp.mainMenu = main
    }

    @objc private func showAbout() {
        let a = NSAlert()
        a.messageText = "分支看板"
        a.informativeText = """
        管理本地 git 仓库与分支，自动识别 master 基线，
        汇总上线物料（SQL / Nacos / 流程定义 / 定时任务），
        一键生成上线准备文档。

        数据：\(Paths.db)
        SQLite \(String(cString: sqlite3_libversion()))
        """
        a.runModal()
    }
    @objc private func openData() { NSWorkspace.shared.open(Paths.support) }
    @objc private func revealDB() { NSWorkspace.shared.selectFile(Paths.db, inFileViewerRootedAtPath: Paths.support.path) }
    @objc private func reload() { web.reload() }
    @objc private func devTools() {
        if #available(macOS 13.3, *) { web.isInspectable = true }
    }
    @objc private func zoomReset() { web.pageZoom = 1.0 }

    // ────────────────────────────────── window.confirm / alert / prompt

    func webView(_ w: WKWebView, runJavaScriptConfirmPanelWithMessage msg: String,
                 initiatedByFrame f: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        if SELFTEST { completionHandler(true); return }   // 自检不弹框
        let a = NSAlert()
        a.messageText = "请确认"
        a.informativeText = msg
        a.addButton(withTitle: "继续")
        a.addButton(withTitle: "取消")
        a.alertStyle = .warning
        completionHandler(a.runModal() == .alertFirstButtonReturn)
    }

    func webView(_ w: WKWebView, runJavaScriptAlertPanelWithMessage msg: String,
                 initiatedByFrame f: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = NSAlert()
        a.messageText = "分支看板"
        a.informativeText = msg
        a.addButton(withTitle: "好")
        a.runModal()
        completionHandler()
    }

    func webView(_ w: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame f: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let a = NSAlert()
        a.messageText = "请输入"
        a.informativeText = prompt
        a.addButton(withTitle: "确定")
        a.addButton(withTitle: "取消")
        let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        tf.stringValue = defaultText ?? ""
        a.accessoryView = tf
        completionHandler(a.runModal() == .alertFirstButtonReturn ? tf.stringValue : nil)
    }

    // ────────────────────────────────── 加载完成 → 自检 or 截图

    func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
        // E 段（selfTestReload）会真的 web.reload() 一次，didFinish 因此会再来一遍 ——
        // 自检整体只能跑一次，否则 A/B/C 段全部重跑、计数翻倍。
        if SELFTEST {
            if selftestStarted { return }
            selftestStarted = true
            runSelfTest()
        }
        else if VERIFY { runVerify() }
    }

    func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) {
        FileHandle.standardError.write("导航失败：\(e.localizedDescription)\n".data(using: .utf8)!)
        if SELFTEST { finishSelfTest() }
    }

    // ────────────────────────────────── 自检

    private func check(_ ok: Bool, _ name: String, _ detail: String = "") {
        checks.append((ok, name, detail))
        let mark = ok ? "OK  " : "FAIL"
        print("\(mark) \(name)\(detail.isEmpty ? "" : "  → \(detail)")")
    }

    /// 环境原因没跑成的项：记 SKIP —— 不算产品缺陷，也不计入总数（7.4 的口径）。
    /// 别把它写成 check(true, ...)：那样「假绿」会把真失败盖住。
    private func skip(_ name: String, _ detail: String = "") {
        skips.append((name, detail))
        print("SKIP \(name)\(detail.isEmpty ? "" : "  → \(detail)")")
    }

    /// 只读验证：问页面内存里的 S 是从哪来的、有多少内容，然后截图。
    /// 注意用 evaluateJavaScript 而不是 callAsyncJavaScript：
    /// 后者把源码当 async 函数体，等于 `return (async function(){ <源码> })()`，
    /// 不写显式 return 就拿到 undefined（踩过一次：IIFE 的值被丢掉，
    /// 回读到的全是 `??` 兜底值，看起来像"页面里没有 S"）。
    /// evaluateJavaScript 走 eval 语义，末语句的完成值就是结果。
    private func runVerify() {
        print("=== 分支看板 · 打开即读（--verify）===")
        print("db: \(Paths.db)")
        print()

        // ★ 磁盘状态必须在 bgq 上读（AGENTS.md 6.4）。
        //   本方法是从 webView(_:didFinish:) 进来的，也就是**主线程**；
        //   而页面 boot 的 render()→save() 早在这里之前就把一条整表 saveState
        //   排进了 bgq。原先这里直接在主线程 Store.loadState(db)，等于两个线程
        //   共用一个 sqlite3 句柄：prepare/step 交错会把连接内部的 parser 内存踩坏
        //   （实测崩溃栈顶 sqlite3RunParser ← sqlite3ExprListSetName，错误地址
        //   0x7365746f6e），同时那条写事务被撕裂，主库落下 invalid page number。
        //   挪到 bgq（串行队列）之后，谁先谁后都无所谓 —— 反正不会交错。
        //   另外必须先等页面把台账现读完，否则 evaluateJavaScript 探到的是空 S，
        //   「页面内容 = 磁盘内容」那条会假红（页面还没读，不是没存）。
        //   等待同样只能非阻塞，见 pollBootReady 的注释。
        pollBootReady { [weak self] in
            guard let self = self else { return }
            self.bgq.async {
                let onDisk = Store.loadState(self.db)
                let dRepos = (onDisk["repos"] as? [Any])?.count ?? 0
                let dBr = (onDisk["branches"] as? [Any])?.count ?? 0
                let dView = ((onDisk["ui"] as? [String: Any])?["view"] as? String) ?? "-"
                self.onMain {
                    print("磁盘：\(dRepos) 个仓库 / \(dBr) 条分支 / ui.view=\(dView)")
                    self.runVerifyUI(dRepos: dRepos, dBr: dBr)
                }
            }
        }
    }

    /// runVerify 的界面部分（WKWebView / JS 只能在主线程用）。
    /// 磁盘计数由 bgq 那边读完传进来 —— 这里**不再碰 db**。
    private func runVerifyUI(dRepos: Int, dBr: Int) {
        let js = """
        (function(){
          var viewEl = document.getElementById('view');
          var html = viewEl ? viewEl.innerHTML : '';
          return {
            mode: window.__LEDGER_MODE || null,
            repos: (typeof S !== 'undefined' && S.repos) ? S.repos.length : -1,
            branches: (typeof S !== 'undefined' && S.branches) ? S.branches.length : -1,
            view: (typeof S !== 'undefined' && S.ui) ? S.ui.view : null,
            types: (typeof S !== 'undefined' && S.typeDefs) ? S.typeDefs.length : -1,
            guide: html.indexOf('还没有台账内容') >= 0 || html.indexOf('从本机选择仓库') >= 0,
            dataBar: (function(){
              var a = document.getElementById('dataBar');
              return (a ? a.textContent : '').split('\\n').join(' ').trim();
            })(),
            // 侧栏页脚：2026-10-14 起 Mac / uTools 形态下已清空，单独探针把「是否真的没了」量出来
            footText: (function(){
              var f = document.getElementById('sideFoot');
              return f ? (f.textContent || '').split('\\n').join(' ').trim() : '(无元素)';
            })(),
            footDisplay: (function(){
              var f = document.getElementById('sideFoot');
              return f ? getComputedStyle(f).display : '(无元素)';
            })(),
            bootPath: window.__LEDGER_DB || ''
          };
        })();
        """
        web.evaluateJavaScript(js) { [weak self] v, err in
            guard let self = self else { return }
            if let e = err {
                self.check(false, "读取页面状态失败", e.localizedDescription)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.snapshot() }
                return
            }
            let d = (v as? [String: Any]) ?? [:]
            let pRepos = (d["repos"] as? Int) ?? -1
            let pBr = (d["branches"] as? Int) ?? -1
            print("页面：\(pRepos) 个仓库 / \(pBr) 条分支 / ui.view=\(d["view"] ?? "-") / 物料类型 \(d["types"] ?? -1)")
            print("引导页：\((d["guide"] as? Bool) == true ? "是" : "否")   数据条：\(d["dataBar"] ?? "-")")
            print()
            self.check((d["mode"] as? String) == "mac", "运行在 Mac 桥模式", "\(d["mode"] ?? "nil")")
            self.check(pRepos == dRepos && pBr == dBr,
                       "页面内容 = 磁盘内容（重开没有初始化）",
                       "页面 \(pRepos)/\(pBr) vs 磁盘 \(dRepos)/\(dBr)")
            self.check(pRepos > 0 || (d["guide"] as? Bool) == true,
                       "要么有台账，要么是空态引导页（不会偷偷塞示例数据）",
                       (d["guide"] as? Bool) == true ? "显示引导页" : "有 \(pRepos) 个仓库")
            // 界面上不展示落盘路径（用户明确要求：页面里不要出现 ledger.db / Application Support 这些路径）
            // 探针覆盖「数据条 + 侧栏页脚」，并且**正反两面都查**：
            //   反面 —— 逐字匹配有没有落盘路径；
            //   正面 —— 该渲染出内容的确实渲染出了（否则选择器一旦失配，这条断言会变成空过）。
            // 注意两点：
            //   ① 数据条自 2026-10-12 起**只在「数据与设置」页**渲染，所以「有内容」只在当前视图是 settings 时才要求；
            //   ② 侧栏页脚自 2026-10-14 起在 Mac / uTools 形态下**主动清空**
            //      （用户要求去掉「改动自动落盘 · 只读 git / 不 commit / 不 push」），
            //      所以这条改成断言「它真的空了、而且连边框一起收掉（display:none）」。
            let bar = (d["dataBar"] as? String) ?? ""
            let dbName = (Paths.db as NSString).lastPathComponent
            let leaked = bar.contains(dbName) || bar.contains("/Users/")
                || bar.contains("Application Support") || bar.contains("~")
            let onSettings = (d["view"] as? String) == "settings"
            let footTxt = (d["footText"] as? String) ?? ""
            let footDisp = (d["footDisplay"] as? String) ?? ""
            let footGone = footTxt.isEmpty && footDisp == "none"
            let barOK = onSettings ? bar.contains("数据存储") : true
            let barNote = onSettings ? (barOK ? "有「数据存储」" : "缺内容") : "非设置页不渲染"
            self.check(!leaked && barOK && footGone, "界面上不展示落盘路径（页脚已清空）",
                       "数据条：" + barNote + " · 页脚："
                       + (footGone ? "已清空且不占位" : "文本=\(footTxt) display=\(footDisp)"))
            self.check(((d["bootPath"] as? String) ?? "").count > 0, "外壳注入了库路径",
                       "\(d["bootPath"] ?? "-")")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.snapshot() }
        }
    }

    private func runSelfTest() {
        print("=== 分支看板 · 端到端自检 ===")
        print("db: \(Paths.db)")
        print("sqlite: \(String(cString: sqlite3_libversion()))")
        print()

        // 页面要把台账现读完再动库。只能非阻塞地等，理由见 pollBootReady 的注释
        // （在 bgq 上等会把要等的 loadState 堵死）。
        pollBootReady { [weak self] in
            guard let self = self else { return }
            // ---- 原生层：SQLite 往返 ----
            // 整段放进 bgq 跑：等 boot 这期间页面可能又 post 了 save，那个写也在 bgq 上。
            // 放同一条串行队列里，A 段的「写→读回→清空」才是一个原子段落。
            self.bgq.async {
                self.selfTestA()
                // ---- 原生层：真实 git（不碰 DB，可以留在主线程跑）----
                DispatchQueue.main.async {
                    self.selfTestB()
                    DispatchQueue.main.async { self.runJSPart() }
                }
            }
        }
    }

    private func selfTestA() {
        print("== A. SQLite 往返 ==")
        var probe = Store.loadState(db)
        let before = (probe["branches"] as? [Any])?.count ?? 0
        probe["repos"] = [["id": "T1", "name": "selftest-repo", "kind": "后端", "path": "/tmp/x",
                           "main": "master", "current": "master", "branchCount": 0,
                           "remoteCount": 0, "lastFetchAt": "", "note": "自检写入"]]
        probe["branches"] = [["id": "TB1", "repoId": "T1", "name": "selftest-branch", "title": "自检分支",
                              "desc": "", "owner": "", "status": "dev", "env": "UAT",
                              "masterBase": "", "masterBaseHow": "", "lastCommitAt": "",
                              "releasedAt": "", "lastFetchAt": "", "notes": "",
                              "modules": ["m1", "m2"], "dependsOn": [String](), "commits": [Any](),
                              "artifacts": [["id": "TA1", "type": "sql", "name": "自检物料",
                                             "note": "", "content": "select 1 from dual;", "executed": false]]]]
        probe["ui"] = ["view": "repos", "repoFilter": "", "q": "", "fStatus": "", "fType": "",
                       "onlyUnexec": false, "detail": NSNull(),
                       "plan": ["env": "PROD", "title": "自检", "sel": ["TB1"]]]
        Store.saveState(db, probe)
        let back = Store.loadState(db)
        check((back["branches"] as? [Any])?.count == 1, "写入后读回分支数=1")
        let bb = (back["branches"] as? [[String: Any]])?.first ?? [:]
        check((bb["modules"] as? [Any])?.count == 2, "modules 多值字段往返", "\(bb["modules"] ?? [])")
        check(bb["name"] as? String == "selftest-branch", "分支名字段往返")
        let ba = (bb["artifacts"] as? [[String: Any]])?.first ?? [:]
        check(ba["content"] as? String == "select 1 from dual;", "物料内容往返")
        check((back["ui"] as? [String: Any])?["view"] as? String == "repos", "ui 状态往返")
        check((back["typeDefs"] as? [Any])?.count == 10, "物料类型默认 10 种", "\((back["typeDefs"] as? [Any])?.count ?? -1)")
        // 还原
        Store.saveState(db, ["repos": [Any](), "branches": [Any](), "typeDefs": back["typeDefs"] ?? [],
                             "ui": Store.defaultUI])
        let cleared = Store.loadState(db)
        check((cleared["repos"] as? [Any])?.count == 0, "清空后仓库数=0（" + "before=\(before)" + "）")
    }

    /// 自检用的真实仓库：优先 BL_REPO，其次在 BL_ROOT（或默认根）下一层里找第一个 git 仓库。
    /// 脚本里不写死任何具体路径 —— 换台机器加两个环境变量就能跑。
    private func selfTestRepo() -> String? {
        let env = ProcessInfo.processInfo.environment
        if let p = env["BL_REPO"], !p.isEmpty, Git.isRepo(p) { return p }
        let root = (env["BL_ROOT"].flatMap { $0.isEmpty ? nil : $0 }) ?? (NSHomeDirectory() + "/Desktop")
        if Git.isRepo(root) { return root }
        return Git.listRepos(root).first?["path"]
    }

    private func selfTestB() {
        print()
        print("== B. 真实 git ==")
        guard let repo = selfTestRepo() else {
            check(false, "找一个真实 git 仓库",
                  "用 BL_REPO=<仓库路径> 或 BL_ROOT=<放仓库的目录> 指定（默认根下没找到仓库）")
            return
        }
        print("    使用仓库：\((repo as NSString).lastPathComponent)")

        let info = Git.inspectRepo(repo)
        check((info?["isRepo"] as? Bool) == true, "inspectRepo 识别为仓库",
              "main=\(info?["main"] ?? "") current=\(info?["current"] ?? "") branches=\(info?["branchCount"] ?? "")")

        let branches = Git.listBranches(repo)
        check(!branches.isEmpty, "listBranches 拿到本地分支", "\(branches.count) 条")

        // 基线口径：值必须是 16 进制 commit，且必须是主分支的祖先（用独立命令交叉验证，
        // 而不是拿某个仓库的固定哈希去比 —— 换仓库照样有说服力）
        let main = Git.mainRef(repo)
        var baselineChecked = false
        for b in branches.prefix(40) {
            guard let name = b["name"] as? String else { continue }
            let bl = Git.baselineOf(repo, name)
            let base = bl["base"] ?? "", full = bl["full"] ?? ""
            guard !base.isEmpty, !full.isEmpty else { continue }
            check(base.count >= 7 && base.count <= 40 && base.allSatisfy { $0.isHexDigit },
                  "基线是 16 进制 commit（来源 \(bl["how"] ?? "-")）", "\(name) → \(base)")
            check(Git.isAncestor(repo, full, main), "基线是主分支祖先 —— 口径正确",
                  "\(base) 是 \(main) 的祖先")
            baselineChecked = true
            break
        }
        if !baselineChecked { print("SKIP 没有能算出基线的分支（这些分支可能都没合过主分支）") }

        // 扫描 → 物料 → 实时读原文
        var scanChecked = false
        for b in branches.prefix(40) {
            guard let name = b["name"] as? String else { continue }
            let sc = Git.scanBranch(repo, name)
            let arts = (sc["artifacts"] as? [[String: Any]]) ?? []
            // ⚠️ 键名是 `path`，不是 `filePath`：`Git.scanArtifacts` 发的是 `path`，
            //    只有 index.html 那层才把它改名成 `filePath`（`index.html` 里 `filePath: a.path`）。
            //    这里直接调 Swift 的 `Git.scanBranch`，拿的是**没改名**的原始结果 ——
            //    早先写死 `first["filePath"]` 导致这两条断言一直**空过**，还打出误导性的
            //    「SKIP 该仓库近期分支没有 SQL / YML / BPMN 改动」。两个键都认，防止再退化。
            guard let first = arts.first,
                  let fp = (first["path"] as? String) ?? (first["filePath"] as? String) else { continue }
            check(true, "scanBranch 带出物料", "\(name) → \(arts.count) 条，首条 \(fp)")
            let chg = (sc["changedPaths"] as? [String]) ?? []
            check(chg.contains(fp) && chg.count >= arts.count, "changedPaths 含本分支全部改动路径（物料文件在内）",
                  "\(chg.count) 条改动 / \(arts.count) 条物料")
            let txt = Git.readRepoFile(repo, fp, name)
            check(!txt.isEmpty, "readRepoFile（git show）读回分支上的文件", "\(txt.count) 字符")
            scanChecked = true
            break
        }
        if !scanChecked { print("SKIP 该仓库近期分支没有 SQL / YML / BPMN 改动") }

        // ---- 检查更新：私有仓库必须带凭据，否则 GitHub 会用 **404** 假装成「还没有 Release」
        //      （2026-10-12 实测：匿名 404 / 带 token → 200 + v0.3.1，共 2 条 Release）。
        //      这两条是那次误报的回归护栏：token 拿不到算环境问题记 SKIP，
        //      但「拿到了 token 却查不出 latest」必须红。
        let tok = githubToken()
        if tok.isEmpty {
            skip("能从 git 凭据取到 GitHub token", "没取到（换机器 / 没配凭据会退化成匿名请求）")
        } else {
            check(true, "能从 git 凭据取到 GitHub token", "长度 \(tok.count)（内容不打印）")
        }
        let up = checkUpdate()
        if (up["ok"] as? Bool) == true {
            let latest = (up["latest"] as? String) ?? ""
            check(!latest.isEmpty, "检查更新解析出最新 Release 版本号",
                  "latest = v\(latest) / 当前 v\(appVersion)")
        } else {
            skip("检查更新解析出最新 Release 版本号",
                 "环境原因：\((up["err"] as? String) ?? "未知")")
        }
    }

    /// C 段：把页面脚本真正跑一遍（用页面里的 S / render / modalScan / gitImport / buildDoc）
    /// D 段：JS 返回后，Swift 直接读 SQLite 核对「真的落盘了」
    private func runJSPart() {
        print()
        print("== C. 桥 + WebView 全流程 ==")
        let js = SelfTestJS.harness
        // JS 侧汇报的「本次导入进来的仓库/分支数」——D 段拿它当基准对拍，不写死具体数字
        var expRepos = -1
        var expBranches = -1
        // 11f 拖动排序留下的探针：某条分支的物料 id 顺序（JS 侧认为已经写进去的次序）
        var expArtBid = ""
        var expArtIds = ""
        web.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let e):
                self.check(false, "JS 自检执行失败", e.localizedDescription)
            case .success(let v):
                let rows = (v as? [[String: Any]]) ?? []
                if rows.isEmpty {
                    self.check(false, "JS 自检没返回结果", "\(String(describing: v))")
                }
                for r in rows {
                    let name = (r["name"] as? String) ?? "?"
                    let detail = (r["detail"] as? String) ?? ""
                    // meta：外壳内部用的结构化摘要，不是一条断言，也不打印
                    if (r["meta"] as? Bool) == true {
                        expRepos = (r["repos"] as? Int) ?? -1
                        expBranches = (r["branches"] as? Int) ?? -1
                        expArtBid = (r["artBid"] as? String) ?? ""
                        expArtIds = (r["artIds"] as? String) ?? ""
                        continue
                    }
                    // skip：环境原因没跑成（例如远端当下不可达）——不算产品缺陷，也不计入总数
                    if (r["skip"] as? Bool) == true {
                        self.skip(name, detail)
                        continue
                    }
                    self.check((r["ok"] as? Bool) ?? false, name, detail)
                }
            }
            // ---- D. 反向核对：JS 刚写进去的东西，Swift 直接读 SQLite 能不能看见 ----
            // 这一环才是「真的落盘了」，而不是只落在 JS 内存里。
            // 用 bgq.async（不是 sync）：队列里可能还有命令正要 onMain 弹面板，
            // 主线程若在这儿卡着等 bgq，就会和对面的 main.sync 互锁。
            self.bgq.async {
                print()
                print("== D. SQLite 读回（JS 写入后） ==")
                let st = Store.loadState(self.db)
                let repos = (st["repos"] as? [Any])?.count ?? 0
                let brs = (st["branches"] as? [Any])?.count ?? 0
                let ui = (st["ui"] as? [String: Any]) ?? [:]
                let plan = (ui["plan"] as? [String: Any]) ?? [:]
                self.check(expRepos >= 0 && repos == expRepos, "落盘后仓库数与本次导入一致",
                           "SQLite \(repos) / JS \(expRepos)")
                self.check(expBranches >= 0 && brs == expBranches, "落盘后分支数与本次导入一致",
                           "SQLite \(brs) / JS \(expBranches)")
                self.check((ui["view"] as? String) == "dashboard", "ui.view 落盘", "\(ui["view"] ?? "-")")
                self.check((plan["title"] as? String) == "自检上线单", "上线单标题落盘", "\(plan["title"] ?? "-")")
                self.check((st["typeDefs"] as? [Any])?.count == 10, "物料类型仍是 10 种（没被写坏）",
                           "\((st["typeDefs"] as? [Any])?.count ?? -1)")
                // 物料正文是从 git 实时读的，不应被写进 artifact.content
                let bl = (st["branches"] as? [[String: Any]]) ?? []
                let leaked = bl.flatMap { ($0["artifacts"] as? [[String: Any]]) ?? [] }
                               .filter { !(($0["content"] as? String) ?? "").isEmpty }.count
                self.check(leaked == 0, "git 扫来的物料正文没被误写进 DB（content 为空）", "非空 content: \(leaked) 条")
                // 拖动排序：顺序必须真的写进 artifact.sort —— 这是这个功能唯一有意义的产物
                // （卡片章序号、生成上线文档的物料次序，都跟着它对）。
                if !expArtBid.isEmpty {
                    let target = bl.first { ($0["id"] as? String) == expArtBid }
                    let got = ((target?["artifacts"] as? [[String: Any]]) ?? [])
                        .map { ($0["id"] as? String) ?? "?" }.joined(separator: ",")
                    self.check(got == expArtIds, "拖动后的物料顺序落盘（SQLite 读回）",
                               "SQLite \(got.isEmpty ? "—（库里没这条分支）" : got) / JS \(expArtIds)")
                }
                // E 段：真 reload 一次页面，确认没被旧快照覆盖，再截图收尾
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self = self else { return }
                    self.selfTestReload { self.snapshot() }
                }
            }
        }
    }

    /// E 段（2026-10-23 数据丢失回归）：**真的把页面重载一次**，再看数据还在不在。
    ///
    /// 以前启动数据由 `bootScript()` 烤进 WKUserScript，那份快照在建 WKWebView 时就
    /// 定死了。页面重载（⌘R / WebKit 进程重启）后注入的还是启动瞬间的旧值，紧接着
    /// boot 里 render() → save() 把它整表写回库 —— 用户启动后新增的仓库 / 分支 /
    /// 物料被当场抹掉。这一段拿真 reload 复现那条路径：重载前记下磁盘行数，
    /// 重载后问页面要，两边必须一致（不一致就是旧快照又回来了）。
    private func selfTestReload(then done: @escaping () -> Void) {
        bgq.async { [weak self] in
            guard let self = self else { return }
            let before = Store.loadState(self.db)
            let nRepos = (before["repos"] as? [Any])?.count ?? 0
            let nBr = (before["branches"] as? [Any])?.count ?? 0
            self.onMain {
                // ★ 先把旧页面竖的旗子放倒，再 reload。
                //   不然 pollBootReady 第一句就读到 true（那是**旧页面**的），
                //   于是探到的还是旧页面的 S —— 测试会假绿（A/B 实测踩到过）。
                self.web.evaluateJavaScript("window.__BOOT_DONE = false;") { [weak self] _, _ in
                    guard let self = self else { return }
                    self.web.reload()
                    // ★ 必须非阻塞地等新页面 boot，理由同 pollBootReady：
                    //   在 bgq 上等会把 loadState 堵死（实测重载后探到 0/0）。
                    self.pollBootReady {
                        let js = """
                        (function(){
                          return { repos:   (typeof S !== 'undefined' && S.repos)   ? S.repos.length   : -1,
                                   branches:(typeof S !== 'undefined' && S.branches)? S.branches.length: -1 };
                        })();
                        """
                        self.web.evaluateJavaScript(js) { [weak self] v, _ in
                            guard let self = self else { return }
                            let d = (v as? [String: Any]) ?? [:]
                            let pRepos = (d["repos"] as? Int) ?? -1
                            let pBr = (d["branches"] as? Int) ?? -1
                            self.check(pRepos == nRepos && pBr == nBr,
                                       "页面重载后数据没被旧快照覆盖（⌘R 不再丢数据）",
                                       "重载前磁盘 \(nRepos) 仓库 / \(nBr) 分支 · 重载后页面 \(pRepos) / \(pBr)")
                            done()
                        }
                    }
                }
            }
        }
    }

    private func snapshot() {
        let cfg = WKSnapshotConfiguration()
        let out = VERIFY ? "/tmp/blapp-verify.png" : SELFTEST_SHOT
        web.takeSnapshot(with: cfg) { [weak self] img, err in
            guard let self = self else { return }
            if let img = img, let tiff = img.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: out))
                self.check(true, "界面截图", "\(Int(img.size.width))x\(Int(img.size.height)) → \(out)")
            } else {
                self.check(false, "界面截图", err?.localizedDescription ?? "无图像")
            }
            self.finishSelfTest()
        }
    }

    private func finishSelfTest() {
        let failed = checks.filter { !$0.0 }
        let skipNote = skips.isEmpty ? "" : "，跳过 \(skips.count) 项（环境原因）"
        print()
        print(failed.isEmpty ? "### 全部通过（\(checks.count) 项\(skipNote)）"
                             : "### 失败 \(failed.count) 项 / 共 \(checks.count) 项\(skipNote)")
        if !skips.isEmpty {
            print("    跳过的项：")
            for s in skips { print("      · \(s.0)  → \(s.1)") }
        }
        // ★ 关键：先把串行队列排空，再退。
        //   页面 boot 时 render()→save() 已经 post 了一次整表 saveState，
        //   直接 exit() 会把那个事务截断在主库里（AGENTS.md 6.4 有实测：3 次坏 2 次）。
        drainBgq()
        NSApp.terminate(nil)
        // terminate 是异步的，而 --selftest / --verify 要立刻给出退出码。
        // 走到这里写事务已做完，直接退是安全的。
        exit(failed.isEmpty ? 0 : 1)
    }
}

// ════════════════════════════════════════════════════════ 启动

let app = NSApplication.shared
let delegate = LedgerApp()
app.delegate = delegate
app.setActivationPolicy((SELFTEST || VERIFY) ? .accessory : .regular)
app.run()
