// Store.swift — 台账状态 ↔ SQLite 的映射
//
// 对外只暴露三个动作：loadState() / saveState(_) / exportJSON()
// 状态结构与 JavaScript 侧完全一致（就是原来那个 JSON 文件的对象）。

import Foundation

enum Store {

    /// 物料类型的「出厂默认」。只在 type_def 表为空时写入一次 —— 属于配置默认值，不是用户数据。
    static let defaultTypes: [[String: Any]] = [
        ["k": "sql",     "t": "SQL 脚本",      "c": "#2563eb", "sec": 2, "fence": "sql"],
        ["k": "nacos",   "t": "Nacos 配置",    "c": "#7c3aed", "sec": 3, "fence": "yaml"],
        ["k": "gateway", "t": "网关白名单",    "c": "#0d9488", "sec": 3, "fence": "yaml"],
        ["k": "bpmn",    "t": "流程定义",      "c": "#c2410c", "sec": 3, "fence": "xml"],
        ["k": "procdef", "t": "流程监听器配置", "c": "#b45309", "sec": 3, "fence": "sql"],
        ["k": "pom",     "t": "依赖/构建",     "c": "#4b5563", "sec": 3, "fence": "xml"],
        ["k": "mq",      "t": "MQ 配置",       "c": "#9333ea", "sec": 3, "fence": "json"],
        ["k": "job",     "t": "XXL-Job 任务",  "c": "#0891b2", "sec": 4, "fence": ""],
        ["k": "front",   "t": "前端发布",      "c": "#db2777", "sec": 3, "fence": ""],
        ["k": "other",   "t": "其他",          "c": "#64748b", "sec": 3, "fence": ""]
    ]

    static let defaultUI: [String: Any] = [
        "view": "dashboard", "repoFilter": "", "q": "", "fStatus": "", "fType": "",
        "onlyUnexec": false, "detail": NSNull(),
        "plan": ["env": "PROD", "title": "", "sel": [String]()]
    ]

    // ---------------------------------------------------------- 读

    static func loadState(_ db: DB) -> [String: Any] {
        if db.one("SELECT COUNT(*) c FROM type_def")?["c"] as? Int == 0 {
            seedTypes(db)
        }
        var repos: [[String: Any]] = []
        for r in db.rows("SELECT * FROM repo ORDER BY sort, rowid") {
            repos.append([
                "id": str(r["id"]), "name": str(r["name"]), "kind": str(r["kind"]),
                "path": str(r["path"]), "main": str(r["main_ref"]),
                "current": str(r["current_branch"]),
                "branchCount": int(r["branch_count"]), "remoteCount": int(r["remote_count"]),
                "lastFetchAt": str(r["last_fetch_at"]), "note": str(r["note"])
            ])
        }
        var branches: [[String: Any]] = []
        for b in db.rows("SELECT * FROM branch ORDER BY sort, rowid") {
            let bid = str(b["id"])
            let arts = db.rows("SELECT * FROM artifact WHERE branch_id=? ORDER BY sort, rowid", [bid]).map { a -> [String: Any] in
                var d: [String: Any] = [
                    "id": str(a["id"]), "type": str(a["type"]), "name": str(a["name"]),
                    "note": str(a["note"]), "content": str(a["content"]),
                    "executed": int(a["executed"]) == 1
                ]
                let fp = str(a["file_path"])
                if !fp.isEmpty { d["filePath"] = fp }
                return d
            }
            branches.append([
                "id": bid, "repoId": str(b["repo_id"]), "name": str(b["name"]),
                "title": str(b["title"]), "desc": str(b["descr"]), "owner": str(b["owner"]),
                "status": str(b["status"]), "env": str(b["env"]),
                "masterBase": str(b["master_base"]), "masterBaseHow": str(b["master_base_how"]),
                "lastCommitAt": str(b["last_commit_at"]), "releasedAt": str(b["released_at"]),
                "lastFetchAt": str(b["last_fetch_at"]), "notes": str(b["notes"]),
                "modules": jsonArray(str(b["modules"])),
                "dependsOn": jsonArray(str(b["depends_on"])),
                "commits": jsonArray(str(b["commits"])),
                "artifacts": arts
            ])
        }
        let types = db.rows("SELECT * FROM type_def ORDER BY sort, rowid").map { t -> [String: Any] in
            ["k": str(t["k"]), "t": str(t["t"]), "c": str(t["color"]),
             "sec": int(t["sec"]), "fence": str(t["fence"])]
        }
        var ui = defaultUI
        if let raw = db.metaGet("ui"), let d = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] {
            for (k, v) in d { ui[k] = v }
        }
        return ["ver": 2, "repos": repos, "branches": branches, "typeDefs": types, "ui": ui]
    }

    // ---------------------------------------------------------- 写

    /// 整体替换。台账数据量小（几条到几百条），全量重写最简单也最不容易错。
    static func saveState(_ db: DB, _ state: [String: Any]) {
        let repos = state["repos"] as? [[String: Any]] ?? []
        let branches = state["branches"] as? [[String: Any]] ?? []
        let types = state["typeDefs"] as? [[String: Any]] ?? []
        let ui = state["ui"] as? [String: Any] ?? [:]

        db.tx {
            db.exec("DELETE FROM artifact; DELETE FROM branch; DELETE FROM repo;")
            for (i, r) in repos.enumerated() {
                db.run("INSERT OR REPLACE INTO repo(id,name,kind,path,main_ref,current_branch,branch_count,remote_count,last_fetch_at,note,sort) VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                       [str(r["id"]), str(r["name"]), str(r["kind"]), str(r["path"]),
                        str(r["main"]), str(r["current"]), int(r["branchCount"]), int(r["remoteCount"]),
                        str(r["lastFetchAt"]), str(r["note"]), i])
            }
            for (i, b) in branches.enumerated() {
                let bid = str(b["id"])
                db.run("INSERT OR REPLACE INTO branch(id,repo_id,name,title,descr,owner,status,env,master_base,master_base_how,last_commit_at,released_at,last_fetch_at,notes,modules,depends_on,commits,sort) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                       [bid, str(b["repoId"]), str(b["name"]), str(b["title"]), str(b["desc"]),
                        str(b["owner"]), str(b["status"]), str(b["env"]),
                        str(b["masterBase"]), str(b["masterBaseHow"]),
                        str(b["lastCommitAt"]), str(b["releasedAt"]), str(b["lastFetchAt"]),
                        str(b["notes"]),
                        jsonText(b["modules"]), jsonText(b["dependsOn"]), jsonText(b["commits"]), i])
                let arts = b["artifacts"] as? [[String: Any]] ?? []
                for (j, a) in arts.enumerated() {
                    db.run("INSERT OR REPLACE INTO artifact(id,branch_id,type,name,note,content,file_path,executed,sort) VALUES(?,?,?,?,?,?,?,?,?)",
                           [str(a["id"]), bid, str(a["type"]), str(a["name"]), str(a["note"]),
                            str(a["content"]), str(a["filePath"]),
                            (a["executed"] as? Bool) == true ? 1 : 0, j])
                }
            }
            if !types.isEmpty {
                db.exec("DELETE FROM type_def;")
                for (i, t) in types.enumerated() {
                    db.run("INSERT OR REPLACE INTO type_def(k,t,color,sec,fence,sort) VALUES(?,?,?,?,?,?)",
                           [str(t["k"]), str(t["t"]), str(t["c"]),
                            (t["sec"] as? Int) ?? 3, str(t["fence"]), i])
                }
            }
            if let d = try? JSONSerialization.data(withJSONObject: ui),
               let s = String(data: d, encoding: .utf8) {
                db.metaSet("ui", s)
            }
            db.metaSet("schema", "2")
        }
    }

    private static func seedTypes(_ db: DB) {
        for (i, t) in defaultTypes.enumerated() {
            db.run("INSERT OR REPLACE INTO type_def(k,t,color,sec,fence,sort) VALUES(?,?,?,?,?,?)",
                   [str(t["k"]), str(t["t"]), str(t["c"]), int(t["sec"]), str(t["fence"]), i])
        }
    }

    // ---------------------------------------------------------- 导出

    @discardableResult
    static func exportJSON(_ db: DB) -> String {
        let state = loadState(db)
        guard let d = try? JSONSerialization.data(withJSONObject: state,
                                                 options: [.prettyPrinted, .sortedKeys]),
              let s = String(data: d, encoding: .utf8) else { return "" }
        try? s.write(toFile: Paths.exportJSON, atomically: true, encoding: .utf8)
        return Paths.exportJSON
    }

    // ---------------------------------------------------------- 小工具

    static func str(_ v: Any?) -> String {
        if v == nil || v is NSNull { return "" }
        return v as? String ?? String(describing: v!)
    }
    static func int(_ v: Any?) -> Int {
        if let n = v as? Int { return n }
        if let s = v as? String { return Int(s) ?? 0 }
        return 0
    }
    static func jsonText(_ v: Any?) -> String {
        guard let v = v, JSONSerialization.isValidJSONObject(v),
              let d = try? JSONSerialization.data(withJSONObject: v),
              let s = String(data: d, encoding: .utf8) else { return "[]" }
        return s
    }
    static func jsonArray(_ s: String) -> [Any] {
        guard !s.isEmpty, let d = s.data(using: .utf8),
              let a = try? JSONSerialization.jsonObject(with: d) as? [Any] else { return [] }
        return a
    }
}
