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
        let url = dir.appendingPathComponent("inbox.db"), key = SymmetricKey(size: .bits256)
        var start = DispatchTime.now().uptimeNanoseconds
        func elapsed() -> Double {
            let now = DispatchTime.now().uptimeNanoseconds
            defer { start = now }
            return Double(now - start) / 1_000_000
        }
        print("synthetic rows: \(n), 2000/day, 1000 conversations")
        try seed(url, key, n)
        print("encrypted import and index ms", elapsed())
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
    static func seed(_ url: URL, _ key: SymmetricKey, _ n: Int) throws {
        let db = try LocalVault(url: url, key: key)
        let today = InboxDay.number() - 1
        for i in 0..<n {
            let day = today - i / 2000
            let e = Entry(id: "bench-\(i)", date: InboxDay.start(day).addingTimeInterval(Double(60000 - i % 2000)),
                          source: .file, app: "样例\(i % 8)", title: "读书会", body: "这是一条生成的本地数据库测试消息，仅用于性能测试。",
                          sender: "测试分组\(i % 1000)", kind: .social)
            try db.add(e)
        }
    }
}
