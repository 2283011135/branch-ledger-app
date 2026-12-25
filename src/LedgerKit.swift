// LedgerKit.swift — 分支看板 Mac 版核心层
//
// 三块内容：
//   1. DB      —— 系统自带 libsqlite3，台账落 ~/Library/Application Support/BranchDeck/ledger.db
//   2. Git     —— 调 /usr/bin/git 做只读探针 + fetch / checkout / pull
//   3. Dispatch—— 把 JS 桥过来的命令分发到上面两块，返回 JSON 可序列化的结果
//
// 铁律（与 uTools 版、branch-release-checklist 技能一致）：
//   * 基线 = 该分支自己 merge 进来的 master 快照（merge 第二父），不是共同祖先
//   * 绝不 commit / add / push；checkout 遇脏工作区直接报错，不自动 stash
//   * 所有 git 调用走参数数组，不拼 shell

import Foundation
import SQLite3

let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// ============================================================ 路径

enum Paths {
    /// 数据目录名。2026-10-15 随 App 改名（BranchLedger → BranchDeck）一起换的。
    static let dirName = "BranchDeck"
    /// 改名前的旧目录名 —— 里面的库由 `migrateLegacySupportDir()` 复制过来，
    /// **旧目录原样保留、一个字节都不删**，它就是人工备份。
    static let legacyDirName = "BranchLedger"

    static let support: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent(dirName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // 改名后的数据迁移。幂等；有 BRANCH_LEDGER_DB 时根本走不到这里
        // （db 那个 getter 先返回环境变量），所以自检不会触发真实迁移。
        migrateLegacySupportDir()
        return dir
    }()
    /// 台账库路径。允许用 BRANCH_LEDGER_DB 覆盖 —— 端到端自检就是靠它写到临时文件，
    /// 免得把自己的数据跑没。
    /// 用 getenv 而不是 ProcessInfo.environment：后者是进程启动时的快照，
    /// 同进程里 setenv 之后再读它拿不到新值。
    static var db: String {
        if let c = getenv("BRANCH_LEDGER_DB"), let p = String(validatingUTF8: c), !p.isEmpty { return p }
        return support.appendingPathComponent("ledger.db").path
    }
    /// 导出文件跟库放一起 —— 库被 BRANCH_LEDGER_DB 指到临时目录时，
    /// 导出就不要再去污染真实的 Application Support 目录了。
    static var exportJSON: String {
        let dir = db as NSString
        return dir.deletingLastPathComponent + "/ledger-export.json"
    }

    /// ★ 一次性数据迁移（2026-10-15，App 改名 BranchLedger → BranchDeck）。
    ///
    /// 数据目录跟着换了名字，但**旧目录原样保留**，只把库复制过来：
    ///  * 三个文件一起复制（`ledger.db` / `-wal` / `-shm`）—— WAL 模式下只拷 `.db`
    ///    会把还没合并的事务**整段丢掉**（本机实测 WAL 曾到 1.2MB，比主库还大）。
    ///  * 复制完**先验账再认账**：能开库、`integrity_check` 为 ok、五张表都查得动。
    ///    任一不过就撤掉新目录里刚落的东西、返回失败 ——
    ///    绝不让 App 带着一份坏库当「空台账」跑（那比报错更坏：看着像数据丢了）。
    ///  * 任何时候都不删旧目录。
    ///
    /// `legacyDir` / `targetDir` 可注入：自检传临时目录，**绝不碰真实数据**
    /// （与 `BRANCH_LEDGER_DB` 同一思路）。抽成具名函数也是为了能被自检直接断言，
    /// 照 `fixRoot()` 的先例（AGENTS.md 6.1）。返回一段人能看懂的结果串。
    @discardableResult
    static func migrateLegacySupportDir(legacyDir: String? = nil, targetDir: String? = nil) -> String {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let oldDir = URL(fileURLWithPath: legacyDir ?? base.appendingPathComponent(legacyDirName).path)
        let newDir = URL(fileURLWithPath: targetDir ?? base.appendingPathComponent(dirName).path)
        let oldDB = oldDir.appendingPathComponent("ledger.db").path
        let newDB = newDir.appendingPathComponent("ledger.db").path

        guard fm.fileExists(atPath: oldDB) else { return "no-legacy" }
        guard !fm.fileExists(atPath: newDB) else { return "already" }

        try? fm.createDirectory(at: newDir, withIntermediateDirectories: true)
        for suf in ["", "-wal", "-shm"] {
            let src = oldDB + suf
            if fm.fileExists(atPath: src) { try? fm.copyItem(atPath: src, toPath: newDB + suf) }
        }
        // 逐字节核对大小（copyItem 理论上不会半途失败，但验一下不亏）
        let sizeOf: (String) -> Int = { p in
            (try? fm.attributesOfItem(atPath: p)[.size] as? Int) ?? -1
        }
        guard sizeOf(oldDB) > 0, sizeOf(oldDB) == sizeOf(newDB) else {
            rollback(newDB); return "copy-failed"
        }
        guard let summary = probe(newDB) else { rollback(newDB); return "verify-failed" }
        return "migrated " + summary
    }

    /// 撤掉这次迁移在新目录里落的东西（旧目录一律不动）
    private static func rollback(_ dbPath: String) {
        let fm = FileManager.default
        for suf in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: dbPath + suf) }
    }

    /// 开库验账：`integrity_check` 必须为 ok，五张表都必须查得动。
    /// 返回 `meta=3 repo=4 branch=25 artifact=55 type_def=10` 这样的摘要；不过关返回 nil。
    private static func probe(_ path: String) -> String? {
        var h: OpaquePointer?
        guard sqlite3_open(path, &h) == SQLITE_OK else { return nil }
        defer { sqlite3_close(h) }
        func scalar(_ sql: String) -> String? {
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(h, sql, -1, &st, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(st) }
            guard sqlite3_step(st) == SQLITE_ROW else { return nil }
            return String(cString: sqlite3_column_text(st, 0))
        }
        guard scalar("PRAGMA integrity_check") == "ok" else { return nil }
        var parts: [String] = []
        for t in ["meta", "repo", "branch", "artifact", "type_def"] {
            guard let n = scalar("SELECT COUNT(*) FROM " + t) else { return nil }
            parts.append(t + "=" + n)
        }
        return parts.joined(separator: " ")
    }
}

// ============================================================ 1. DB

final class DB {
    private var h: OpaquePointer?

    /// ★ 同一个 sqlite3 句柄绝不能被两个线程同时用。
    ///
    /// 本 App 的约定是「DB 只在 bgq 上碰」，但约定挡不住漏网：
    /// 2026-10-12 查出 `--verify` 就是漏的那一个 —— 它在主线程读库，而页面 boot 的
    /// 整表 saveState 在 bgq 上写，两边 prepare/step 交错，把连接内部的 parser
    /// 内存踩坏（崩溃栈顶 sqlite3RunParser ← sqlite3ExprListSetName，错误地址
    /// 0x7365746f6e）；写事务同时被撕裂，主库落下 `invalid page number`。
    ///
    /// 用**递归**锁（不是普通锁）：`tx {}` 内部还会再调 exec/run，必须可重入。
    ///
    /// 定位：这是兜底，不是根因修法。根因是那个漏网的主线程读 —— 已把它挪回 bgq
    /// （main.swift 的 runVerify）。锁只负责让「以后谁再漏一次」也写不坏库。
    private let lock = NSRecursiveLock()

    init?(_ path: String) {
        if sqlite3_open(path, &h) != SQLITE_OK { return nil }
        exec("PRAGMA journal_mode=WAL;")
        exec("PRAGMA foreign_keys=ON;")
        migrate()
    }
    deinit {
        lock.lock(); sqlite3_close(h); lock.unlock()
    }

    func exec(_ sql: String) {
        lock.lock(); defer { lock.unlock() }
        sqlite3_exec(h, sql, nil, nil, nil)
    }

    private func migrate() {
        exec("""
        CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
        CREATE TABLE IF NOT EXISTS repo(
          id TEXT PRIMARY KEY, name TEXT, kind TEXT, path TEXT,
          main_ref TEXT, current_branch TEXT, branch_count INTEGER DEFAULT 0,
          remote_count INTEGER DEFAULT 0, last_fetch_at TEXT, note TEXT, sort INTEGER DEFAULT 0);
        CREATE TABLE IF NOT EXISTS branch(
          id TEXT PRIMARY KEY, repo_id TEXT, name TEXT, title TEXT, descr TEXT,
          owner TEXT, status TEXT, env TEXT, master_base TEXT, master_base_how TEXT,
          last_commit_at TEXT, released_at TEXT, last_fetch_at TEXT, notes TEXT,
          modules TEXT, depends_on TEXT, commits TEXT, sort INTEGER DEFAULT 0);
        CREATE TABLE IF NOT EXISTS artifact(
          id TEXT PRIMARY KEY, branch_id TEXT, type TEXT, name TEXT, note TEXT,
          content TEXT, file_path TEXT, executed INTEGER DEFAULT 0, sort INTEGER DEFAULT 0);
        CREATE TABLE IF NOT EXISTS type_def(
          k TEXT PRIMARY KEY, t TEXT, color TEXT, sec INTEGER DEFAULT 3, fence TEXT, sort INTEGER DEFAULT 0);
        CREATE INDEX IF NOT EXISTS idx_branch_repo ON branch(repo_id);
        CREATE INDEX IF NOT EXISTS idx_artifact_branch ON artifact(branch_id);
        """)
    }

    private func bind(_ st: OpaquePointer?, _ args: [Any?]) {
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a {
            case nil:              sqlite3_bind_null(st, idx)
            case let s as String:  sqlite3_bind_text(st, idx, s, -1, SQLITE_TRANSIENT)
            case let n as Int:     sqlite3_bind_int64(st, idx, Int64(n))
            case let n as Bool:    sqlite3_bind_int64(st, idx, n ? 1 : 0)
            case let d as Double:  sqlite3_bind_double(st, idx, d)
            default:               sqlite3_bind_text(st, idx, String(describing: a!), -1, SQLITE_TRANSIENT)
            }
        }
    }

    @discardableResult
    func run(_ sql: String, _ args: [Any?] = []) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(h, sql, -1, &st, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(st) }
        bind(st, args)
        return sqlite3_step(st) == SQLITE_DONE
    }

    /// 行 → [列名: 值]。SQL NULL 一律给 NSNull()（不是 Swift nil），
    /// 这样字典是 [String: Any]，调用方取下标拿到的是 Any? 而不是 Any??（能消掉一大片隐式提升警告）。
    func rows(_ sql: String, _ args: [Any?] = []) -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(h, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        bind(st, args)
        var out: [[String: Any]] = []
        while sqlite3_step(st) == SQLITE_ROW {
            var row: [String: Any] = [:]
            for i in 0..<sqlite3_column_count(st) {
                let name = String(cString: sqlite3_column_name(st, i))
                switch sqlite3_column_type(st, i) {
                case SQLITE_INTEGER: row[name] = Int(sqlite3_column_int64(st, i))
                case SQLITE_FLOAT:   row[name] = sqlite3_column_double(st, i)
                case SQLITE_NULL:    row[name] = NSNull()
                default:             row[name] = String(cString: sqlite3_column_text(st, i))
                }
            }
            out.append(row)
        }
        return out
    }

    func one(_ sql: String, _ args: [Any?] = []) -> [String: Any]? { rows(sql, args).first }

    func tx(_ body: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        exec("BEGIN IMMEDIATE;"); body(); exec("COMMIT;")
    }

    // ---- meta（放 ui 状态、schema 版本这类单例数据）----
    func metaGet(_ k: String) -> String? { one("SELECT value FROM meta WHERE key=?", [k])?["value"] as? String }
    func metaSet(_ k: String, _ v: String) { run("INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)", [k, v]) }
}

// ============================================================ 2. Git

struct GitResult {
    var ok: Bool
    var out: String
    var err: String
}

enum Git {

    /// 跑一条 git 命令。刻意不设 GIT_TERMINAL_PROMPT，好让凭据走系统 credential helper；
    /// stdin 接到 nullDevice，所以一旦需要交互式输密码就会直接失败（而不是卡住）。
    @discardableResult
    static func run(_ repo: String?, _ args: [String], timeout: TimeInterval = 180) -> GitResult {
        var argv = ["-c", "core.quotepath=false"]
        if let r = repo, !r.isEmpty { argv.append(contentsOf: ["-C", r]) }
        argv.append(contentsOf: args)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = argv
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "en_US.UTF-8"
        env["GIT_TERMINAL_PROMPT"] = "0"
        p.environment = env

        let outPipe = Pipe(), errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        p.standardInput = FileHandle.nullDevice

        do { try p.run() } catch {
            return GitResult(ok: false, out: "", err: "无法启动 git：\(error.localizedDescription)")
        }

        // ⚠️ 必须并发读管道：for-each-ref 在 sales 仓库有 1500+ 行，串行 read 会因管道缓冲写满而假死
        var outData = Data(), errData = Data()
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { outData = outPipe.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global().async(group: group) { errData = errPipe.fileHandleForReading.readDataToEndOfFile() }

        let sem = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in sem.signal() }
        var timedOut = false
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            p.terminate()
            _ = sem.wait(timeout: .now() + 2)
        }
        group.wait()

        let out = String(data: outData, encoding: .utf8) ?? ""
        let err = String(data: errData, encoding: .utf8) ?? ""
        if timedOut { return GitResult(ok: false, out: out, err: "git 超时（\(Int(timeout))s）被杀，可能是网络卡住") }
        if p.terminationStatus != 0 {
            return GitResult(ok: false, out: out, err: err.isEmpty ? "git 退出码 \(p.terminationStatus)" : err)
        }
        return GitResult(ok: true, out: out, err: err)
    }

    static func text(_ repo: String?, _ args: [String]) -> String {
        let r = run(repo, args)
        return r.ok ? r.out.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    static func isRepo(_ p: String) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else { return false }
        return FileManager.default.fileExists(atPath: (p as NSString).appendingPathComponent(".git"))
    }

    static func mainRef(_ repo: String) -> String {
        for c in ["origin/master", "origin/main", "master", "main"] {
            let r = run(repo, ["rev-parse", "--verify", "--quiet", c])
            if r.ok && !r.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return c }
        }
        return text(repo, ["symbolic-ref", "--short", "HEAD"])   // 刚 init、还没有提交时也拿得到
    }

    static func isAncestor(_ repo: String, _ a: String, _ b: String) -> Bool {
        if a.isEmpty || b.isEmpty { return false }
        return run(repo, ["merge-base", "--is-ancestor", a, b]).ok
    }

    /// 当前 HEAD 分支。先 symbolic-ref（未出生分支也能给名字），detached 时退回 rev-parse 得到 "HEAD"
    static func currentBranch(_ repo: String) -> String {
        let sym = text(repo, ["symbolic-ref", "--short", "HEAD"])
        return sym.isEmpty ? text(repo, ["rev-parse", "--abbrev-ref", "HEAD"]) : sym
    }

    static func listBranches(_ repo: String) -> [[String: Any]] {
        let raw = text(repo, ["for-each-ref", "--sort=-committerdate",
                              "--format=%(refname:short)%09%(committerdate:short)%09%(authorname)%09%(subject)",
                              "refs/heads"])
        return raw.split(separator: "\n").compactMap { line in
            let c = line.components(separatedBy: "\t")
            guard let name = c.first, !name.isEmpty else { return nil }
            return ["name": name,
                    "lastCommitAt": c.count > 1 ? c[1] : "",
                    "author": c.count > 2 ? c[2] : "",
                    "subject": c.count > 3 ? c[3...].joined(separator: "\t") : ""]
        }
    }

    static func remoteBranchCount(_ repo: String) -> Int {
        let raw = text(repo, ["for-each-ref", "--format=%(refname:short)", "refs/remotes"])
        return raw.split(separator: "\n").filter { !$0.contains("/HEAD") }.count
    }

    static func headOf(_ repo: String, _ branch: String) -> [String: String] {
        let raw = text(repo, ["log", "-1", "--format=%h%x09%cd%x09%an%x09%s", "--date=short", branch])
        if raw.isEmpty { return ["hash": "", "date": "", "author": "", "subject": ""] }
        let c = raw.components(separatedBy: "\t")
        return ["hash": c.count > 0 ? c[0] : "", "date": c.count > 1 ? c[1] : "",
                "author": c.count > 2 ? c[2] : "", "subject": c.count > 3 ? c[3...].joined(separator: "\t") : ""]
    }

    /// 该分支的 master 基线。遍历分支上最近的 first-parent merge，取第一个「第二父是 master 祖先」的。
    static func baselineOf(_ repo: String, _ branch: String) -> [String: String] {
        let main = mainRef(repo)
        guard !main.isEmpty else { return ["base": "", "main": "", "how": "", "full": ""] }
        let branchMerged = isAncestor(repo, branch, main)
        let raw = text(repo, ["log", "--merges", "--first-parent", "--max-count=12", "--format=%H %P", branch])
        for line in raw.split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count >= 3 else { continue }
            let merge = String(parts[0])
            let p2 = String(parts[2])
            // 分支从主干尖端切出时，会扫到主干自己的 merge 提交；它的第二父只是主干上的另一个点，跳过
            if !branchMerged && isAncestor(repo, merge, main) { continue }
            if isAncestor(repo, p2, main) {
                return ["base": String(p2.prefix(11)), "main": main, "how": "merge-snapshot", "full": p2]
            }
        }
        let mb = text(repo, ["merge-base", main, branch])
        return ["base": mb.isEmpty ? "" : String(mb.prefix(11)), "main": main,
                "how": mb.isEmpty ? "" : "merge-base", "full": mb]
    }

    private static let skipSegments = ["/target/", "/node_modules/", "/dist/", "/build/", "/.git/", "/.idea/"]

    static func fileType(_ p: String) -> String {
        let l = p.lowercased()
        if l.hasSuffix(".sql") { return "sql" }
        if l.hasSuffix(".yml") || l.hasSuffix(".yaml") { return "nacos" }
        if l.hasSuffix(".bpmn") || l.hasSuffix(".bpmn20.xml") { return "bpmn" }
        return "other"
    }
    static func isArtifactPath(_ p: String) -> Bool {
        let l = p.lowercased()
        return l.hasSuffix(".sql") || l.hasSuffix(".yml") || l.hasSuffix(".yaml")
            || l.hasSuffix(".bpmn") || l.hasSuffix(".bpmn20.xml")
    }

    /// 基线 → 分支的改动清单（全类型文件，跳过构建产物目录），供涉及模块与物料共用
    private static func diffEntries(_ repo: String, base: String, branch: String) -> [(String, String)] {
        guard !base.isEmpty else { return [] }
        let r = run(repo, ["diff", "--name-status", "-z", base, branch])
        guard r.ok else { return [] }
        var parts = r.out.components(separatedBy: "\0")
        if parts.last == "" { parts.removeLast() }
        var out: [(String, String)] = []
        var i = 0
        while i < parts.count {
            let st = parts[i]; i += 1
            if st.isEmpty { continue }
            let kind = String(st.prefix(1))
            var path = ""
            if kind == "R" || kind == "C" {           // 重命名/复制：旧路径跳过，取新路径
                i += 1
                if i < parts.count { path = parts[i] }
                i += 1
            } else {
                if i < parts.count { path = parts[i] }
                i += 1
            }
            if path.isEmpty { continue }
            let s = "/" + path
            if skipSegments.contains(where: { s.contains($0) }) { continue }
            out.append((kind, path))
        }
        return out
    }

    /// 本分支改动的全部文件路径：只用于补「涉及模块」，不据此登记物料
    static func scanChangedPaths(_ repo: String, base: String, branch: String) -> [String] {
        return diffEntries(repo, base: base, branch: branch).map { $0.1 }
    }

    /// 基线 → 分支的改动里筛出可能是上线物料的文件。
    static func scanArtifacts(_ repo: String, base: String, branch: String) -> [[String: Any]] {
        return diffEntries(repo, base: base, branch: branch)
            .filter { isArtifactPath($0.1) }
            .map { ["path": $0.1, "status": $0.0, "type": fileType($0.1)] }
    }

    /// 解析 pom 项目自身 artifactId 的 XML 代理：只认 <project> 直接子节点，避开 parent / 插件同名标签
    private final class PomArtifactDelegate: NSObject, XMLParserDelegate {
        var depth = 0
        var capturing = false
        var value = ""
        var done = false
        /// 进入标签：深度 2 的 artifactId 即项目自身的
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attrs: [String: String] = [:]) {
            depth += 1
            if !done && depth == 2 && (name == "artifactId" || name.hasSuffix(":artifactId")) { capturing = true }
        }
        /// 收集文本内容
        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if capturing { value += string }
        }
        /// 读完项目 artifactId 立即停止
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) {
            if capturing { capturing = false; done = true; parser.abortParsing() }
            depth -= 1
        }
    }

    /// 模块名索引：改动路径 → 最近祖先 pom.xml 的 artifactId（按分支缓存目录与解析结果）
    private struct PomIndex {
        let repo: String
        let branch: String
        var pomDirs: Set<String>
        var cache: [String: String]

        /// 一次列出分支上所有模块 pom 所在目录
        init(repo: String, branch: String) {
            self.repo = repo
            self.branch = branch
            let raw = text(repo, ["ls-tree", "-r", "--name-only", branch])
            var dirs = Set<String>()
            for line in raw.split(separator: "\n") {
                let s = String(line)
                if s.hasSuffix("/pom.xml") { dirs.insert(String(s.dropLast(8))) }
            }
            pomDirs = dirs
            cache = [:]
        }

        /// 路径所属模块：向上找最近的 pom 目录取 artifactId；根目录 pom 与无 pom 路径不算模块
        mutating func module(forPath path: String) -> String {
            var dir = (path as NSString).deletingLastPathComponent
            while !dir.isEmpty {
                if pomDirs.contains(dir) {
                    if let hit = cache[dir] { return hit }
                    let xml = text(repo, ["show", "\(branch):\(dir)/pom.xml"])
                    let m = PomIndex.parseArtifactId(xml)
                    cache[dir] = m
                    return m
                }
                dir = (dir as NSString).deletingLastPathComponent
            }
            return ""
        }

        /// 解析项目自身 artifactId，解析失败给空串（不拿父 pom 或插件的 artifactId 顶替）
        static func parseArtifactId(_ xml: String) -> String {
            guard let data = xml.data(using: .utf8) else { return "" }
            let parser = XMLParser(data: data)
            let d = PomArtifactDelegate()
            parser.delegate = d
            parser.parse()
            return d.value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// 单条分支的 diff 扫描：基线、全类型改动路径、涉及模块（pom artifactId）、物料（带 module）
    private static func diffScan(_ repo: String, branch: String) -> [String: Any] {
        let bl = baselineOf(repo, branch)
        let base = bl["base"] ?? ""
        let paths = scanChangedPaths(repo, base: base, branch: branch)
        var idx = PomIndex(repo: repo, branch: branch)
        var mods: [String] = []
        for p in paths {
            let m = idx.module(forPath: p)
            if !m.isEmpty && !mods.contains(m) { mods.append(m) }
        }
        var arts: [[String: Any]] = []
        for a in scanArtifacts(repo, base: base, branch: branch) {
            var x = a
            x["module"] = idx.module(forPath: (a["path"] as? String) ?? "")
            arts.append(x)
        }
        return ["baseline": bl, "paths": paths, "modules": mods, "artifacts": arts]
    }

    static func scanBranch(_ repo: String, _ branch: String) -> [String: Any] {
        let d = diffScan(repo, branch: branch)
        let bl = (d["baseline"] as? [String: String]) ?? [:]
        let hd = headOf(repo, branch)
        return ["name": branch,
                "lastCommitAt": hd["date"] ?? "", "author": hd["author"] ?? "",
                "subject": hd["subject"] ?? "", "hash": hd["hash"] ?? "",
                "baseline": bl["base"] ?? "", "baselineHow": bl["how"] ?? "",
                "baselineFull": bl["full"] ?? "",
                "changedPaths": d["paths"] ?? [], "changedModules": d["modules"] ?? [],
                "artifacts": d["artifacts"] ?? []]
    }

    static func scanRepo(_ repoPath: String, only: [String]? = nil) -> [String: Any] {
        var bs: [[String: Any]] = []
        for b in listBranches(repoPath) {
            let name = b["name"] as? String ?? ""
            if let only = only, !only.contains(name) { continue }
            let d = diffScan(repoPath, branch: name)
            let bl = (d["baseline"] as? [String: String]) ?? [:]
            bs.append(["name": name,
                       "lastCommitAt": b["lastCommitAt"] ?? "", "author": b["author"] ?? "",
                       "subject": b["subject"] ?? "",
                       "baseline": bl["base"] ?? "", "baselineHow": bl["how"] ?? "",
                       "baselineFull": bl["full"] ?? "",
                       "changedPaths": d["paths"] ?? [], "changedModules": d["modules"] ?? [],
                       "artifacts": d["artifacts"] ?? []])
        }
        return ["name": (repoPath as NSString).lastPathComponent, "path": repoPath, "isRepo": true,
                "main": mainRef(repoPath), "current": currentBranch(repoPath), "branches": bs]
    }

    static func inspectRepo(_ p: String) -> [String: Any]? {
        let full = (p as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue else { return nil }
        let name = (full as NSString).lastPathComponent
        if !isRepo(full) {
            return ["path": full, "name": name, "isRepo": false, "main": "", "current": "", "branchCount": 0]
        }
        return ["path": full, "name": name, "isRepo": true,
                "main": mainRef(full), "current": currentBranch(full),
                "branchCount": listBranches(full).count]
    }

    static func listRepos(_ root: String) -> [[String: String]] {
        var out: [[String: String]] = []
        let fm = FileManager.default
        guard fm.fileExists(atPath: root) else { return out }
        if isRepo(root) { out.append(["name": (root as NSString).lastPathComponent, "path": root]) }
        let items = (try? fm.contentsOfDirectory(atPath: root)) ?? []
        for name in items.sorted() {
            if name.hasPrefix(".") { continue }
            let full = (root as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue else { continue }
            if isRepo(full) { out.append(["name": name, "path": full]) }
        }
        return out
    }

    /// 新建仓库：mkdir → git init -b <main> →（可选）remote add origin
    static func newRepo(parent: String, name: String, main: String, remote: String) -> [String: Any] {
        let p = parent.trimmingCharacters(in: .whitespaces)
        let n = name.trimmingCharacters(in: .whitespaces)
        let m = main.trimmingCharacters(in: .whitespaces).isEmpty ? "master" : main.trimmingCharacters(in: .whitespaces)
        if p.isEmpty { return ["ok": false, "err": "请先指定父目录"] }
        if n.isEmpty { return ["ok": false, "err": "仓库名必填"] }
        if n.contains("/") || n.contains("\\") || n == "." || n == ".." {
            return ["ok": false, "err": "仓库名不能包含路径分隔符"]
        }
        let full = (p as NSString).appendingPathComponent(n)
        let already = isRepo(full)
        do {
            try FileManager.default.createDirectory(atPath: full, withIntermediateDirectories: true)
        } catch {
            return ["ok": false, "err": "创建目录失败：\(error.localizedDescription)"]
        }
        if already {
            var r = inspectRepo(full) ?? [:]
            r["ok"] = true; r["created"] = false; r["note"] = "该目录已经是 git 仓库，直接加入台账"
            return r
        }
        var initR = run(full, ["init", "-b", m], timeout: 60)
        if !initR.ok {
            initR = run(full, ["init"], timeout: 60)
            if !initR.ok { return ["ok": false, "err": "git init 失败：\(initR.err)"] }
            _ = run(full, ["symbolic-ref", "HEAD", "refs/heads/\(m)"], timeout: 30)
        }
        var remoteErr = ""
        if !remote.isEmpty {
            let rr = run(full, ["remote", "add", "origin", remote], timeout: 30)
            if !rr.ok { remoteErr = rr.err }
        }
        var r = inspectRepo(full) ?? [:]
        r["ok"] = true; r["created"] = true; r["remoteErr"] = remoteErr
        return r
    }

    /// fetch --all --prune：只更新远端引用，不动工作区
    static func gitFetch(_ repo: String) -> [String: Any] {
        guard isRepo(repo) else { return ["ok": false, "err": "不是 git 仓库：\(repo)"] }
        let r = run(repo, ["fetch", "--all", "--prune"], timeout: 300)
        return ["ok": r.ok, "err": r.err, "out": r.out,
                "remoteCount": r.ok ? remoteBranchCount(repo) : 0,
                "current": currentBranch(repo)]
    }

    /// checkout [+ pull --ff-only]
    /// 工作区脏时 git 自己会拒绝（不会覆盖改动），把 stderr 原样带回。
    /// pull 只用 --ff-only：遇到分叉直接失败，绝不自动 merge / rebase。
    static func gitCheckout(_ repo: String, _ branch: String, pull: Bool) -> [String: Any] {
        guard isRepo(repo) else { return ["ok": false, "step": "pre", "err": "不是 git 仓库：\(repo)"] }
        let b = branch.trimmingCharacters(in: .whitespaces)
        if b.isEmpty { return ["ok": false, "step": "pre", "err": "分支名为空"] }

        let dirty = !text(repo, ["status", "--porcelain"]).isEmpty
        let cur = currentBranch(repo)
        if cur != b {
            let c = run(repo, ["checkout", b], timeout: 120)
            if !c.ok {
                return ["ok": false, "step": "checkout", "dirty": dirty, "current": cur, "err": c.err]
            }
        }
        var pullInfo: [String: Any] = ["ok": true, "skipped": true, "err": ""]
        if pull {
            let up = text(repo, ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"])
            if up.isEmpty {
                pullInfo = ["ok": true, "skipped": true, "err": "", "note": "该分支没有上游，跳过 pull"]
            } else {
                let p = run(repo, ["pull", "--ff-only"], timeout: 300)
                pullInfo = ["ok": p.ok, "skipped": false, "err": p.err]
            }
        }
        return ["ok": true, "step": "done", "dirtyBefore": dirty,
                "current": currentBranch(repo), "pull": pullInfo]
    }

    static func readRepoFile(_ repo: String, _ rel: String, _ ref: String, maxLen: Int = 200000) -> String {
        var t = ""
        if !ref.isEmpty {
            let r = run(repo, ["show", "\(ref):\(rel)"])
            if r.ok { t = r.out }
        }
        if t.isEmpty {
            let root = (repo as NSString).standardizingPath
            let full = ((repo as NSString).appendingPathComponent(rel) as NSString).standardizingPath
            if full.hasPrefix(root) { t = (try? String(contentsOfFile: full, encoding: .utf8)) ?? "" }
        }
        if t.count > maxLen { t = String(t.prefix(maxLen)) + "\n\n... 内容过长，已截断 ..." }
        return t
    }
}
