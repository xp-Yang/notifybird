// Optional macOS benchmark. Only generated rows and a disposable key are used.
import Foundation
import SQLite3
import CryptoKit

@main struct StorageBench {
    static func main() throws {
        let n = Int(CommandLine.arguments.dropFirst().first ?? "100000") ?? 0
        guard (1000...1_000_000).contains(n) else { throw LocalIssue.invalid }
        let dir = URL.temporaryDirectory.appendingPathComponent("notifybird-bench-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("unindexed.db"), key = SymmetricKey(size: .bits256)
        var start = DispatchTime.now().uptimeNanoseconds
        func elapsed() -> Double {
            let now = DispatchTime.now().uptimeNanoseconds
            defer { start = now }
            return Double(now - start) / 1_000_000
        }
        print("synthetic rows: \(n), 2000/day, 1000 conversations")
        try seed(url, key, n)
        print("fixture ms", elapsed())
        try migrate(url, key, n)
        print("build indexes ms", elapsed())
        let db = try LocalVault(url: url, key: key)
        let page = try db.overview()
        let cold = elapsed()
        precondition(page.total == n && page.groups.count == 40 && page.threads == 1000 && db.contentDecryptions <= 41)
        print("reopen + first 40 ms", cold, "decoded", db.contentDecryptions)
        let count = db.contentDecryptions
        var times = [Double]()
        for _ in 0..<100 {
            let hit = try db.overview()
            times.append(elapsed())
            precondition(hit.revision == page.revision && db.contentDecryptions == count)
        }
        print("100 warm database refreshes ms: median", times.sorted()[49], "p95", times.sorted()[94], "decoded", db.contentDecryptions - count)
        let first = page.groups[0].first
        let rows = try db.messages(thread: first.thread)
        precondition(rows.count == min(60, page.groups[0].count))
        print("thread page ms", elapsed(), "rows", rows.count)
        let today = try db.daily(first.day)
        precondition(today.entries.count == min(n, 2000))
        print("one day ms", elapsed(), "rows", today.entries.count)
        try db.execute("PRAGMA quick_check") { row in
            precondition(String(cString: sqlite3_column_text(row, 0)) == "ok")
        }
        print("PASS: SQLite quick_check, size MiB", (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) / 1048576)
    }
    static func migrate(_ url: URL, _ key: SymmetricKey, _ n: Int) throws {
        let db = try LocalVault(url: url, key: key)
        precondition(db.contentDecryptions == n)
    }
    // Same ciphertext format and row binding as a pre-index installation, but
    // with no shipping app, device credentials, user input or live database.
    static func seed(_ url: URL, _ key: SymmetricKey, _ n: Int) throws {
        var ptr: OpaquePointer?
        guard sqlite3_open(url.path, &ptr) == SQLITE_OK, let db = ptr else { throw LocalIssue.storage }
        defer { sqlite3_close(db) }
        let setup = "CREATE TABLE entry(id TEXT PRIMARY KEY, day INTEGER NOT NULL, data BLOB NOT NULL); BEGIN IMMEDIATE;"
        var stmt: OpaquePointer?
        guard sqlite3_exec(db, setup, nil, nil, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "INSERT INTO entry VALUES(?,?,?)", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { throw LocalIssue.storage }
        defer { sqlite3_finalize(stmt) }
        let encoder = JSONEncoder(), copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let today = InboxDay.number() - 1
        for i in 0..<n {
            let day = today - i / 2000
            let e = Entry(id: "bench-\(i)", date: InboxDay.start(day).addingTimeInterval(Double(60000 - i % 2000)),
                          source: .file, app: "样例\(i % 8)", title: "读书会", body: "这是一条生成的本地数据库测试消息，仅用于性能测试。",
                          sender: "测试分组\(i % 1000)", kind: .social, hidden: false)
            let box = try AES.GCM.seal(encoder.encode(e), using: key, authenticating: Data(("entry:" + e.id).utf8))
            guard let data = box.combined, sqlite3_bind_text(stmt, 1, e.id, -1, copy) == SQLITE_OK,
                  sqlite3_bind_int64(stmt, 2, Int64(day)) == SQLITE_OK,
                  data.withUnsafeBytes({ sqlite3_bind_blob(stmt, 3, $0.baseAddress, Int32($0.count), copy) }) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_DONE else { throw LocalIssue.storage }
            sqlite3_reset(stmt)
        }
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw LocalIssue.storage }
    }
}
