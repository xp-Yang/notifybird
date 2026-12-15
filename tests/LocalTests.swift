import Foundation
import CryptoKit
import SQLite3

// Tests run with an ephemeral database, fake keys and a controlled in-process
// model. No access to a real inbox, the developer's Keychain or the network.
private func require(_ value: Bool, line: Int = #line) {
    precondition(value, "Check failed on line \(line)")
}
private func rejects(_ operation: () throws -> Void, line: Int = #line) {
    do { try operation(); fatalError("Unexpected success on line \(line)") } catch {}
}
private struct TestVector: Decodable {
    struct Expected: Decodable {
        let sender, kind: String
        let hidden: Bool
        let excerpt: String?
    }
    let input: LocalEvent
    let expected: Expected
}
private final class MemoryKey: ModelKeyStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func read() -> Data? { lock.withLock { data } }
    func replace(_ data: Data?) { lock.withLock { self.data = data } }
}
private let answer = Reading(summary: "确认评审时间。", evidence: "评审时间", emotions: [.init(label: "期待", percent: 100)], need: nil, thought: nil)
private actor ModelSpy {
    var requests = [[String]]()
    var suspended: CheckedContinuation<Reading, Never>?
    var waiting: CheckedContinuation<Void, Never>?
    func call(_ lines: [String]) async throws -> Reading {
        requests.append(lines)
        switch requests.count {
        case 1: return answer
        case 2: throw LocalIssue.network
        case 3: return Reading(summary: "内容错误", evidence: "捏造的引文", emotions: [], need: nil, thought: nil)
        default:
            return await withCheckedContinuation { reply in
                suspended = reply
                waiting?.resume(); waiting = nil
            }
        }
    }
    func waitForRequest() async {
        if suspended == nil { await withCheckedContinuation { waiting = $0 } }
    }
    func finish() { suspended?.resume(returning: answer); suspended = nil }
}

@main struct Test {
    static func main() async throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try vectors()
        try summaries()
        try ingestion(dir)
        try reusedSlots(dir)
        try acceptance(dir)
        try persistence(dir)
        try versions(dir)
        try retention(dir)
        try transfer(dir)
        try indexedPaging(dir)
        try indexedReadings(dir)
        try migration(dir)
        try boundaries()
        try await inference(dir)
    }

    static func vectors() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "shared/local-v1/vectors.json"))
        let list = try JSONDecoder().decode([TestVector].self, from: data)
        let instant = Date(timeIntervalSince1970: 1_780_000_001)
        require(list.count >= 7)
        for row in list {
            let v = try LocalEvent.decode(JSONEncoder().encode(row.input)).entry(source: .file, now: instant)
            let e = row.expected
            require(v.sender == e.sender && v.kind.rawValue == e.kind)
            require(v.excerpt == e.excerpt && v.hidden == e.hidden)
            require(InboxDay.format(v.date, "yyyy-MM-dd") == "2026-05-29")
            if v.hidden { require(v.body == "［敏感内容已过滤］" && v.title.isEmpty) }
        }
        let original = try JSONEncoder().encode(list[0].input)
        var obj = try JSONSerialization.jsonObject(with: original) as! [String: Any]
        for (field, value) in [("schema", 2 as Any), ("event_id", "bad/id"), ("time_ms", 0), ("time_ms", -1), ("time_ms", 1_780_000_100_000 as Int64), ("api_key", "injection"), ("app", "bad\nname"), ("title", "bad\0title"), ("body", "  "), ("body", String(repeating: "字", count: 32769))] {
            let old = obj[field]; obj[field] = value
            rejects { _ = try LocalEvent.decode(JSONSerialization.data(withJSONObject: obj)).entry(source: .file, now: instant) }
            obj[field] = old
        }
        for value in ["验\u{200b}证码 ABC", "短信动态码 ABCD", "１ ２ ３ ４ ５ ６", "password: test", "领取口令"] {
            let e = try Entry.make(app: "微信", title: "敏感标题", body: value, source: .manual)
            require(e.hidden && e.excerpt == nil && e.sender == "微信")
        }
        print("PASS: shared v1 vectors, UTC+8, QQ prefixes, malformed fields and secret filtering")
    }

    static func summaries() throws {
        func entry(_ text: String) throws -> Entry {
            try Entry.make(app: "微信", title: "同事", body: text, source: .manual)
        }
        let earlier = try entry("资料有更新。请确认评审时间。另有封邮件。")
        let latest = try entry("在楼下会合。")
        let hidden = try entry("验证码：TEST")
        let duplicate = try entry("在楼下会合。")
        let list = [hidden, latest, duplicate, earlier]
        let digest = LocalDigest(list)
        require(digest.total == 4 && digest.hidden == 1)
        require(digest.overview.contains("已过滤 1 条"))
        let excerpts = LocalDigest.excerpts(list)
        require(excerpts.map(\.id) == [latest.id, earlier.id])
        require(excerpts[0].text == latest.body && excerpts[1].text == earlier.body)
        require(LocalDigest.excerpts([latest, duplicate]).count == 1)
        require(LocalDigest.excerpts([hidden]).isEmpty)
        print("PASS: offline excerpts follow arrival order, coalesce repeats and omit hidden content")
    }

    static func ingestion(_ dir: URL) throws {
        let path = dir.appendingPathComponent("capture.sqlite3"), key = SymmetricKey(size: .bits256)
        let db = try LocalVault(url: path, key: key)
        let folder = try LocalVault.folder(dir.appendingPathComponent("drop", isDirectory: true))
        let drop = LocalDrop(folder: folder)
        try drop.selfCheck(into: db)
        require(try db.snapshot().entries.isEmpty && !drop.hasCandidates())
        let fm = FileManager.default
        let a = folder.appendingPathComponent("知更鸟-1.txt"), other = folder.appendingPathComponent("keep.txt")
        let symlink = folder.appendingPathComponent("知更鸟-2.txt")
        let empty = Data("微信\n\n#知更鸟结束".utf8)
        require(empty.count == 24)
        require(LocalDrop.tag(for: "知更鸟-1.txt") == "知更鸟")
        require(LocalDrop.tag(for: "样例-1.txt", additional: "样例") == "样例")
        require(LocalDrop.tag(for: "样例-1.txt", additional: "") == nil)
        require(LocalDrop.tag(for: "-1.txt", additional: "") == nil)
        try empty.write(to: a)
        let missing = try drop.collect(into: db)
        require(missing.problems.map(\.reason) == [.noNotification] && !missing.retryable)
        require(try db.snapshot().entries.isEmpty && Data(contentsOf: a) == empty)
        require(Entry.isGenericPreview("你收到了一条新消息。") && !Entry.isGenericPreview("你收到了一条新消息，明天见！"))
        let whole = Data("微信\r\n小西\r\n请回复评审时间。\r\n#知更鸟结束\r\n".utf8)
        try whole.write(to: other)
        try fm.createSymbolicLink(at: symlink, withDestinationURL: other)
        try Data("微信\n没写完".utf8).write(to: a)
        require(try drop.collect(into: db).failed == 1)
        require(fm.fileExists(atPath: a.path) && fm.fileExists(atPath: other.path))
        try Data("[应用名称]\n[通知文本]\n#知更鸟结束".utf8).write(to: a)
        require(try drop.collect(into: db).failed == 1 && db.snapshot().entries.isEmpty)
        let originalTime = Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970) - 4)
        func stageOriginal() throws {
            try whole.write(to: a)
            try fm.setAttributes([.modificationDate: originalTime], ofItemAtPath: a.path)
        }
        try stageOriginal()
        require(try drop.collect(into: db).imported == 1)
        let first = try db.snapshot().entries[0]
        require(first.title == "小西" && first.body == "请回复评审时间。")
        // Replay the post-COMMIT, pre-unlink crash window.
        try stageOriginal()
        let reopened = try LocalVault(url: path, key: key)
        require(try drop.collect(into: reopened).duplicate == 1)
        require(try db.snapshot().entries.count == 1)
        try Data("微信\n另一条消息\n#知更鸟结束".utf8).write(to: a)
        require(try drop.collect(into: db).imported == 1 && !fm.fileExists(atPath: a.path))
        let distinct = try db.snapshot().entries
        require(distinct.count == 2 && distinct.contains(first))
        for item in distinct { try db.delete(item.id) }
        try stageOriginal()
        require(try drop.collect(into: db).duplicate == 1 && db.snapshot().entries.isEmpty)
        let time = Int64(Date.now.timeIntervalSince1970 * 1000)
        let event = LocalEvent(schema: 1, event_id: "stable-1", time_ms: time, app: "QQ", title: "读书会", body: "小西：请回复评审时间。")
        for name in ["知更鸟-a.json", "知更鸟-b.json"] { try JSONEncoder().encode(event).write(to: folder.appendingPathComponent(name)) }
        let result = try drop.collect(into: db)
        require(result.imported == 1 && result.duplicate == 1 && result.failed == 0)
        let changed = LocalEvent(schema: 1, event_id: event.event_id, time_ms: time, app: "QQ", title: "读书会", body: "不同正文")
        try JSONEncoder().encode(changed).write(to: folder.appendingPathComponent("知更鸟-冲突.json"))
        require(try drop.collect(into: db).problems.map(\.reason) == [.conflict])
        try drop.purge()
        require(try Data(contentsOf: other) == whole && fm.fileExists(atPath: symlink.path))
        rejects { _ = try LocalVault(url: path, key: SymmetricKey(size: .bits256)) }
        require(try db.snapshot().entries.count == 1)
        for text in ["小西", "评审时间", "读书会"] { require(try Data(contentsOf: path).range(of: Data(text.utf8)) == nil) }
        print("PASS: self-check, complete-file gate, replay after restart, collision, delete, symlink and wrong-key protection")
    }

    static func reusedSlots(_ dir: URL) throws {
        let key = SymmetricKey(size: .bits256)
        let path = dir.appendingPathComponent("slots.db")
        let db = try LocalVault(url: path, key: key)
        let folder = try LocalVault.folder(dir.appendingPathComponent("slots", isDirectory: true))
        let drop = LocalDrop(folder: folder)
        let date = InboxDay.start(InboxDay.number())
        let name = "知更鸟-测试01-2.txt", fileID = "file-" + name.digest
        let file = folder.appendingPathComponent(name)
        func stage(_ body: String, _ seconds: Double = 0) throws {
            try Data("微信\n小西\n\(body)\n#知更鸟结束".utf8).write(to: file, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.modificationDate: date.addingTimeInterval(seconds)], ofItemAtPath: file.path)
        }
        let original = "请回复评审时间。"
        let old = try Entry.make(app: "微信", title: "小西", body: original, source: .file, date: date, id: fileID)
        try db.add(old)
        let input = ReadingInput([old])!
        try db.store(answer, for: input, revision: "sample-model")
        let before = try db.snapshot()
        try stage(original)
        require(try drop.collect(into: db).duplicate == 1)
        try stage("晚上另有会议。") // Even the same timestamp cannot collapse distinct contents.
        require(try drop.collect(into: db).imported == 1)
        try stage(original, 1) // Same name & text, genuinely later delivery.
        require(try drop.collect(into: db).imported == 1)
        let reopened = try LocalVault(url: path, key: key)
        try stage(original, 1)
        require(try drop.collect(into: reopened).duplicate == 1)
        let after = try reopened.snapshot()
        require(after.entries.count == 3 && after.entries.contains(before.entries[0]))
        require(after.readings[input.group]?.basis == [fileID] && after.readings[input.group]?.revision == "sample-model")
        try db.delete(fileID)
        try stage(original)
        require(try drop.collect(into: db).duplicate == 1)
        try stage("同名文件还会再次使用。", 2)
        require(try drop.collect(into: db).imported == 1)
        for value in ["验证码 123456", "验证码 654321"] {
            try stage(value, 3)
            require(try drop.collect(into: db).imported == 1)
        }
        let hidden = try db.snapshot().entries.filter(\.hidden)
        require(hidden.count == 2 && hidden[0].id != hidden[1].id)
        let raw = try Data(contentsOf: path)
        for literal in [name, original, "123456", "654321"] { require(raw.range(of: Data(literal.utf8)) == nil) }
        print("PASS: reused TXT slots, matching timestamps, repeat text, file IDs/readings, replays and filtered inputs")
    }

    static func acceptance(_ dir: URL) throws {
        let key = SymmetricKey(size: .bits256)
        let path = dir.appendingPathComponent("upgrade.sqlite3")
        let folder = try LocalVault.folder(dir.appendingPathComponent("run", isDirectory: true))
        let drop = LocalDrop(folder: folder)
        let vault = try LocalVault(url: path, key: key)
        let now = Date.now
        let round = CaptureTrial(goal: 3, start: now)
        try vault.setTrial(round)
        let token = SetupSample.random()
        try vault.startSetup(token)
        let template = folder.appendingPathComponent("知更鸟-121111111-121113333.txt")
        try Data((SetupSample.input(token) + "\n#知更鸟结束").utf8).write(to: template)
        let setup = try drop.collect(into: vault)
        require(setup.probes == 1 && setup.failed == 0)
        require(try vault.snapshot().intake.setupVerified != nil)
        try drop.selfCheck(into: vault, count: 100)
        let first = try vault.snapshot()
        require(first.intake.probe?.indices.count == 100 && first.entries.isEmpty && first.intake.files == 0)
        let a = folder.appendingPathComponent("知更鸟-a.txt"), b = folder.appendingPathComponent("知更鸟-b.txt")
        try Data("微信\n未完成".utf8).write(to: a)
        try Data("[应用名称]\n[通知文本]\n#知更鸟结束".utf8).write(to: b)
        let initial = try drop.collect(into: vault)
        require(initial.failed == 2 && initial.problems.map(\.reason) == [.incomplete, .template])
        var retries = IntakeRetry()
        require((0..<6).compactMap { _ in retries.next(needed: initial.retryable) } == [1,3,10])
        require(retries.next(needed: false) == nil && retries.next(needed: true) == 1)
        try drop.remove(initial.problems[1])
        let complete = Data(("微信\n朋友\n" + round.text(1) + "\n#知更鸟结束").utf8)
        try complete.write(to: a, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: ceil(now.timeIntervalSince1970))], ofItemAtPath: a.path)
        rejects { try drop.remove(initial.problems[0]) }
        require(try drop.collect(into: vault).imported == 1)
        let collected = try vault.snapshot().entries[0]
        try complete.write(to: a)
        try FileManager.default.setAttributes([.modificationDate: collected.date], ofItemAtPath: a.path)
        require(try drop.collect(into: vault).duplicate == 1)
        try drop.collect(into: vault).problems.forEach { _ in fatalError() }
        let later = try LocalVault(url: path, key: key)
        for (i, source) in [(1, EntrySource.shortcut), (2, .shortcut), (3, .manual)] {
            try later.add(Entry.make(app: "QQ", title: "朋友", body: "朋友：" + round.text(i), source: source))
        }
        let summary = try later.snapshot()
        let progress = round.count(summary.entries)
        require(summary.intake.trial == round && summary.intake.latestBatch?.duplicate == 1)
        require(summary.intake.lastFile != nil && summary.intake.files == 1 && summary.intake.actions == 2)
        require(progress.unique == [1,2] && progress.duplicates == 1 && progress.files == 1 && progress.direct == 2)
        let raw = try Data(contentsOf: path)
        for literal in [token, round.token, "知更鸟-a.txt", "朋友"] { require(raw.range(of: Data(literal.utf8)) == nil) }
        try later.clear()
        let reset = try later.snapshot().intake
        require(reset.lastFile == nil && reset.trial == nil && reset.probe == nil && reset.latestBatch == nil)
        print("PASS: template test token, 100 encrypted probes, retry cap, stale deletion protection, real-vs-manual counts and durable encrypted diagnostics")
    }

    static func persistence(_ dir: URL) throws {
        let db = try LocalVault(url: dir.appendingPathComponent("history.db"), key: SymmetricKey(size: .bits256))
        let start = InboxDay.start(InboxDay.number())
        let items = try (0..<75).map { i in
            try Entry.make(app: "微信", title: "小西", body: "请回复评审时间。第\(i)次讨论。", source: .manual, date: start.addingTimeInterval(Double(i)))
        }
        for e in items { try db.add(e) }
        let frozen = ReadingInput(Array(items.prefix(49)))!
        require(frozen.shortened && frozen.lines.count == 48 && frozen.lines.first == items.first?.body && frozen.lines.last == items[48].body)
        try db.store(answer, for: frozen, revision: "a")
        let saved = try db.snapshot().readings[frozen.group]!
        let disk = try Data(contentsOf: dir.appendingPathComponent("history.db"))
        for raw in ["小西", frozen.group.digest, answer.summary, answer.evidence] {
            require(disk.range(of: Data(raw.utf8)) == nil)
        }
        require(saved.remaining(in: ReadingInput(items)!) == 26)
        rejects { try db.store(answer, for: frozen, revision: "a") }
        let last = items.last!
        try db.delete(last.id)
        require(try db.snapshot().readings.count == 1)
        rejects { try db.check(ReadingInput(items)!) }
        try db.delete(items[0].id)
        require(try db.snapshot().readings.isEmpty)
        rejects { try db.store(answer, for: frozen, revision: "a") }
        let now = InboxDay.number()
        try db.applyRetention(RetentionChange(.days30, in: db.snapshot(), today: now))
        require(try db.snapshot(today: InboxDay.number()+29).entries.count == 73)
        require(try db.snapshot(today: InboxDay.number()+30).entries.isEmpty)
        print("PASS: even sampling, old reading retention, source withdrawal and 30-day expiry")
    }

    static func versions(_ dir: URL) throws {
        let key = SymmetricKey(size: .bits256), path = dir.appendingPathComponent("versions.db")
        let db = try LocalVault(url: path, key: key)
        let stamp = InboxDay.start(InboxDay.number())
        let items = try (0..<4).map { n in
            try Entry.make(app: "微信", title: "甲", body: "请回复评审时间。讨论第\(n)次。", source: .shortcut,
                           date: stamp.addingTimeInterval(Double(n)))
        }
        let other = try Entry.make(app: "微信", title: "乙", body: "请确认评审时间。", source: .shortcut, date: stamp)
        try db.add(other)
        try db.store(answer, for: ReadingInput([other])!, revision: "other")
        for (index, item) in items.enumerated() {
            try db.add(item)
            if index == 3 { break }
            let input = ReadingInput(Array(items.prefix(index + 1)))!
            try db.store(answer, for: input, revision: "r-\(index)", model: "demo-local", now: stamp)
            rejects { try db.store(answer, for: input, revision: "again") }
        }
        let reopened = try LocalVault(url: path, key: key)
        let current = try reopened.snapshot()
        let all = ReadingInput(items)!, group = all.group
        let history = current.history[group]!
        require(current.readings.count == 2 && current.versionCount == 4 && current.readings[group] == history.first)
        require(history.map(\.revision) == ["r-2", "r-1", "r-0"] && Set(history.map(\.id)).count == 3)
        require(history.map(\.included) == [3,2,1] && history.compactMap { $0.remaining(in: all) } == [1,2,3])
        require(history.allSatisfy { $0.model == "demo-local" })
        let data = try Data(contentsOf: path)
        for literal in ["demo-local", answer.summary, answer.evidence, group] { require(data.range(of: Data(literal.utf8)) == nil) }
        try reopened.delete(items[1].id)
        let fallback = try reopened.snapshot()
        require(fallback.history[group] == [history[2]] && fallback.readings[group] == history[2])
        require(fallback.versionCount == 2 && fallback.readings[other.reportID] != nil)
        let next = ReadingInput([items[0], items[2], items[3]])!
        try reopened.store(answer, for: next, revision: "after-delete")
        require(try reopened.snapshot().versionCount == 3)
        try reopened.clearReadings()
        let empty = try reopened.snapshot()
        require(empty.entries.count == 4 && empty.readings.isEmpty && empty.history.isEmpty)
        try reopened.store(answer, for: next, revision: "new")
        require(try reopened.snapshot(today: all.day + 730).versionCount == 1)
        try reopened.applyRetention(RetentionChange(.days30, in: reopened.snapshot(), today: all.day))
        require(try reopened.snapshot(today: all.day + 29).versionCount == 1)
        require(try reopened.snapshot(today: all.day + 30).history.isEmpty)
        print("PASS: append-only encrypted history, commit order, offline counts, targeted deletion, fallback, reset and expiry")
    }

    static func retention(_ dir: URL) throws {
        let today = InboxDay.number(), now = InboxDay.start(today).addingTimeInterval(43200)
        let key = SymmetricKey(size: .bits256), url = dir.appendingPathComponent("retention.db")
        let db = try LocalVault(url: url, key: key)
        let folder = try LocalVault.folder(dir.appendingPathComponent("old-files", isDirectory: true))
        let drop = LocalDrop(folder: folder)
        let old = InboxDay.start(today - 730)
        let txt = folder.appendingPathComponent("知更鸟-旧通知.txt"), json = folder.appendingPathComponent("知更鸟-旧通知.json")
        func stage() throws {
            try Data("微信\n测试\n请回复评审时间。\n#知更鸟结束".utf8).write(to: txt)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: txt.path)
            let event = LocalEvent(schema: 1, event_id: "retention-1", time_ms: Int64(old.timeIntervalSince1970)*1000,
                                   app: "微信", title: "测试", body: "再确认评审时间。")
            try JSONEncoder().encode(event).write(to: json)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: json.path)
        }
        func choose(_ policy: Retention) throws {
            let change = RetentionChange(policy, in: try db.snapshot(), today: today)
            try db.applyRetention(change, today: today)
        }
        try stage()
        require(try drop.collect(into: db, now: now).imported == 2)
        let first = try db.snapshot()
        require(first.retention == .forever && first.entries.count == 2)
        for n in 1...2 {
            let input = ReadingInput(Array(first.entries.prefix(n)))!
            try db.store(answer, for: input, revision: "old-\(n)", now: now)
        }
        let reopened = try LocalVault(url: url, key: key)
        let future = try reopened.snapshot(today: today + 3650)
        require(future.retention == .forever && future.versionCount == 2 && future.entries == first.entries)
        for policy in Retention.allCases where policy != .forever {
            let start = today - policy.rawValue + 1
            require(policy.includes(start, today: today) && !policy.includes(start - 1, today: today))
        }
        // Previewing/abandoning an option must not change any data. A new
        // expired record or a midnight rollover invalidates the confirmation.
        let change = RetentionChange(.week, in: future, today: today)
        require(change.entries == 2 && change.versions == 2)
        rejects { try db.applyRetention(change, today: today + 1) }
        let boundary = try Entry.make(app: "QQ", title: "讨论", body: "评审时间待定。", source: .shortcut,
                                      date: InboxDay.start(today - 6))
        let outside = try Entry.make(app: "QQ", title: "讨论", body: "评审时间待定。", source: .shortcut,
                                     date: boundary.date.addingTimeInterval(-1))
        try reopened.add(boundary); try reopened.add(outside)
        rejects { try db.applyRetention(change) }
        let still = try db.snapshot()
        require(still.retention == .forever && still.entries.count == 4 && still.versionCount == 2)
        let plan = RetentionChange(.week, in: still, today: today)
        require(plan.entries == 3 && plan.versions == 2)
        try db.applyRetention(plan)
        let limited = try LocalVault(url: url, key: key).snapshot()
        require(limited.retention == .week && limited.entries == [boundary] && limited.history.isEmpty)
        rejects { try reopened.add(outside) }
        rejects { try reopened.check(ReadingInput(first.entries)!) }
        try stage()
        let pending = try drop.collect(into: reopened, now: now)
        require(pending.failed == 2 && pending.problems.allSatisfy { $0.reason == .expired })
        require(FileManager.default.fileExists(atPath: txt.path) && FileManager.default.fileExists(atPath: json.path))
        try choose(.forever)
        require(try db.snapshot().entries == [boundary])
        rejects { try drop.remove(pending.problems[0], now: now, vault: db) }
        require(try drop.collect(into: reopened, now: now).imported == 2)
        require(try db.snapshot(today: today + 365).entries.count == 3)
        try choose(.days90)
        try db.clearReadings()
        require(try db.snapshot().retention == .days90)
        try db.clear()
        require(try reopened.snapshot().retention == .forever)
        print("PASS: unlimited by default, old TXT/JSON and readings, confirmation, UTC+8 cutoffs, stale changes, persistence, disabling and reset")
    }

    static func transfer(_ dir: URL) throws {
        let url = dir.appendingPathComponent("transfer.db"), key = SymmetricKey(size: .bits256)
        let db = try LocalVault(url: url, key: key)
        let stamp = InboxDay.start(InboxDay.number()).addingTimeInterval(0.123)
        let local = try Entry.make(app: "微信", title: "本地", body: "确认评审时间。", source: .shortcut, date: stamp)
        try db.add(local)
        try db.store(answer, for: ReadingInput([local])!, revision: "local")
        func record(_ id: String, _ text: String, sender: String = "样例发送者", days: Int = 0) -> ArchiveNotice {
            ArchiveNotice(id: id.digest, time_ms: Int64((stamp.timeIntervalSince1970 * 1000).rounded()) - Int64(days)*86400000,
                         app: "微信", title: "会议通知", subtitle: "", body: text, sender: sender)
        }
        let before = try db.snapshot()
        let sample = [record("a","相同的内容。"),record("b","相同的内容。"),record("c",""),record("d","验证码 123456"),record("e","旧消息。",days:400)]
        let sender = ArchiveTransfer.PrivateKey(), receiver = ArchiveTransfer.PrivateKey()
        let pin = ArchiveTransfer.fingerprint(sender.publicKey.rawRepresentation)
        func seal(_ rows: [ArchiveNotice]) throws -> Data {
            try ArchiveTransfer.seal(JSONEncoder().encode(rows), sender: sender, recipient: receiver.publicKey.rawRepresentation)
        }
        let packet = try seal(sample)
        func decode(_ data: Data) throws -> [Entry] {
            try ArchiveTransfer.decode(data, recipient: receiver, expected: pin, now: .now)
        }
        require(packet.range(of: Data("样例发送者".utf8)) == nil)
        rejects { _ = try decode(packet.dropLast()) }
        rejects { _ = try decode(seal([sample[0],sample[0]])) }
        rejects { _ = try ArchiveTransfer.decode(packet, recipient: receiver, expected: "bad", now: .now) }
        rejects { _ = try ArchiveTransfer.decode(packet, recipient: .init(), expected: pin, now: .now) }
        let rows = try decode(packet)
        require(rows[0].sender == "样例发送者" && rows[0].body == rows[1].body && rows[0].id != rows[1].id)
        require(rows[2].body == "会议通知" && rows[3].hidden && rows[4].day == local.day - 400)
        let digest = ArchiveTransfer.fingerprint(packet)
        let receipt = try db.importArchive(rows, digest: digest)
        require(receipt.before == 1 && receipt.after == 6 && receipt.inserted == 5 && receipt.versions == 1)
        let reopened = try LocalVault(url: url, key: key)
        let again = try reopened.importArchive(rows, digest: digest)
        require(again.matched == 5 && again.inserted == 0 && again.after == 6)
        let after = try reopened.snapshot()
        require(after.intake == before.intake && after.history == before.history && after.entries.contains(local))
        let changed = try decode(seal([record("new", "额外内容。"), record("a", "不应覆盖。")]))
        rejects { _ = try db.importArchive(changed, digest: digest) }
        require(try db.snapshot().entries == after.entries)
        try reopened.delete(rows[0].id)
        let replay = try db.importArchive(rows, digest: digest)
        require(replay.deleted == 1 && replay.inserted == 0 && replay.matched == 4)
        let plan = RetentionChange(.days30, in: try db.snapshot(), today: InboxDay.number())
        try db.applyRetention(plan)
        rejects { _ = try db.importArchive([changed[0],rows[4]], digest: digest) }
        require(try db.snapshot().entries.count == 4)
        print("PASS: encrypted historical transfer, sender and body fallback, preserved history, replay, delete marker, conflict rollback and retention")
    }

    static func indexedPaging(_ dir: URL) throws {
        let key = SymmetricKey(size: .bits256), path = dir.appendingPathComponent("indexed.db")
        let db = try LocalVault(url: path, key: key)
        let now = InboxDay.start(InboxDay.number()).addingTimeInterval(1)
        let trial = CaptureTrial(goal: 3, start: now)
        var rows = [Entry]()
        for i in 0..<650 {
            let contact = i < 135 ? "单独会话" : "小组\(i % 45)"
            let stamp = now.addingTimeInterval(i == 649 ? -400 * 86400 : Double(-(i % 2)))
            let body = i % 3 == 0 ? "分批测试 Alpha" : "不一样的原文"
            rows.append(try Entry.make(app: "测试来源", title: contact, body: body, source: .archive,
                                       date: stamp, id: "v1-test-\(i)"))
        }
        _ = try db.importArchive(rows.reversed(), digest: "synthetic")
        try db.setTrial(trial)
        let file = try Entry.make(app: "测试来源", title: "收集", body: trial.text(1), source: .file, date: now)
        try db.add(file, at: now)
        rows.append(file)
        rows.sort { ($0.date, $0.id) > ($1.date, $1.id) }
        db.releaseCache()
        let baseline = db.contentDecryptions, first = try db.overview()
        require(db.contentDecryptions - baseline <= 42 && first.total == rows.count)
        require(first.earliest == InboxDay.number(now) - 400 && first.apps == 1 && first.threads == 47)
        require(first.latest == file && first.progress.files == 1 && first.progress.unique == [1])
        let n = db.contentDecryptions
        try db.scanned(LocalDrop.Outcome(), now: now)
        let again = try db.overview()
        require(again.revision == first.revision && again.intake.lastCheck == now && db.contentDecryptions == n)
        let extra = try db.groups(after: Position(first.groups.last!.first))
        let all = first.groups + extra
        let expected = Dictionary(grouping: rows, by: \.thread)
        require(all.count == first.threads && Set(all.map(\.id)).count == all.count)
        require(all.map(\.first) == rows.filter { expected[$0.thread]?.first == $0 })
        require(all.allSatisfy { $0.count == expected[$0.id]?.count })
        let sources = try db.sources()
        require(sources.apps["测试来源"]?.count == rows.count && sources.overview == LocalDigest(rows).overview)
        let thread = all.first { $0.first.sender == "单独会话" }!.id
        var items = [Entry]()
        while items.count < 135 {
            let next = try db.messages(thread: thread, after: items.last.map(Position.init))
            require(!next.isEmpty && next.count <= 60)
            items += next
        }
        require(items == expected[thread])
        let previous = db.contentDecryptions
        _ = try db.messages(thread: thread)
        require(db.contentDecryptions == previous)
        var matches = [Entry](), after: Position?
        repeat {
            let batch = try db.search("aLPha", after: after)
            matches += batch.hits; after = batch.next
        } while after != nil
        require(matches == rows.filter { $0.body.contains("Alpha") })
        require(try db.daily(first.earliest!).entries == [rows.last!])
        let head = items[0]
        try db.delete(head.id)
        require(try db.messages(thread: thread).first == items[1] && db.messageCount(thread) == 134)
        try db.delete(file.id)
        let changed = try db.overview()
        require(changed.total == rows.count - 2 && changed.latest == nil && changed.progress.unique.isEmpty)
        let external = try LocalVault(url: path, key: key)
        let hidden = try Entry.make(app: "隐私样例", title: "验证码", body: "验证码 123456", source: .file, date: now)
        try external.add(hidden, at: now)
        let updated = try db.overview()
        require(updated.apps == 2 && updated.latest == hidden && updated.revision != changed.revision)
        let plan = try db.preview(.week)
        require(plan.entries == 1 && plan.versions == 0)
        try db.applyRetention(plan)
        let kept = try db.overview()
        require(kept.earliest == InboxDay.number(now) && kept.total == rows.count - 2)
        let raw = try Data(contentsOf: path)
        for literal in ["测试来源", "单独会话", "分批测试", "隐私样例"] { require(raw.range(of: Data(literal.utf8)) == nil) }
        try db.clear()
        let empty = try db.overview()
        require(empty.total == 0 && empty.apps == 0 && empty.threads == 0 && empty.groups.isEmpty)
        print("PASS: cold/warm decode bounds, keyset ties, grouped counts, search, automatic trials, external changes, expiry and reset")
    }

    static func indexedReadings(_ dir: URL) throws {
        let key = SymmetricKey(size: .bits256), path = dir.appendingPathComponent("report-index.db")
        let db = try LocalVault(url: path, key: key), today = InboxDay.number()
        let date = InboxDay.start(today).addingTimeInterval(10)
        var originals = [Entry]()
        for i in 0..<43 {
            let one = try Entry.make(app: "微信", title: "讨论组\(i)", body: "确认评审时间。", source: .shortcut, date: date)
            originals.append(one)
            try db.add(one)
            try db.store(answer, for: ReadingInput([one])!, revision: "synthetic", now: date)
        }
        let second = try Entry.make(app: "微信", title: originals[0].title, body: "请准备补充资料。", source: .shortcut, date: date)
        try db.add(second)
        let group = second.reportID
        try db.store(answer, for: ReadingInput([originals[0], second])!, revision: "synthetic", now: date)
        db.releaseCache()
        let before = db.contentDecryptions, page = try db.overview()
        require(page.versionCount == 44 && page.reports == 43 && db.contentDecryptions - before <= 41)
        db.releaseCache()
        let cold = db.contentDecryptions, daily = try db.daily(today)
        require(daily.counts[group] == 2 && daily.readings[group]?.basis.count == 2 && daily.readings.count == 43)
        require(db.contentDecryptions - cold == 44 + 43)
        db.releaseCache()
        let direct = db.contentDecryptions
        _ = try db.detail(group, includeVersions: false)
        require(db.contentDecryptions - direct == 2)
        let list = try db.reports(after: nil), rest = try db.reports(after: list.last)
        require(list.count == 40 && rest.count == 3 && Set((list + rest).map(\.id)).count == 43)
        require(list.first?.count == 2 && list.first?.id == group)
        let detail = try db.detail(group)
        require(detail.entries.count == 2 && detail.history[group]?.map(\.basis.count) == [2,1])
        let previous = db.contentDecryptions
        _ = try db.detail(group)
        require(db.contentDecryptions == previous)
        try db.delete(second.id)
        let fallback = try db.detail(group)
        require(fallback.entries == [originals[0]] && fallback.history[group]?.first?.basis == [originals[0].id])
        let summary = try db.overview()
        require(summary.versionCount == 43 && summary.reports == 43)
        try db.delete(originals[0].id)
        require(try db.overview().reports == 42 && db.detail(group).entries.isEmpty)
        try db.clearReadings()
        let cleared = try db.overview()
        require(cleared.reports == 0 && cleared.versionCount == 0 && cleared.total == 42)
        require(try db.reports(after: nil).isEmpty && db.daily(today).readings.isEmpty)
        print("PASS: history pages, tie-breaks, selected report cache, indexed source revocation and older-version fallback")
    }

    static func migration(_ dir: URL) throws {
        let key = SymmetricKey(size: .bits256), path = dir.appendingPathComponent("unindexed.db")
        let item = try Entry.make(app: "测试来源", title: "识别甲", body: "索引回填测试。", source: .file)
        let sealed = try AES.GCM.seal(JSONEncoder().encode(item), using: key, authenticating: Data(("entry:" + item.id).utf8)).combined!
        func sql(_ text: String) throws -> Int {
            var ptr: OpaquePointer?, raw: OpaquePointer?
            guard sqlite3_open(path.path, &ptr) == SQLITE_OK, let ptr else { throw LocalIssue.storage }
            defer { sqlite3_close(ptr) }
            guard sqlite3_prepare_v2(ptr, text, -1, &raw, nil) == SQLITE_OK, let raw else { throw LocalIssue.storage }
            defer { sqlite3_finalize(raw) }
            switch sqlite3_step(raw) {
            case SQLITE_ROW: return Int(sqlite3_column_int64(raw, 0))
            case SQLITE_DONE: return 0
            default: throw LocalIssue.storage
            }
        }
        _ = try sql("CREATE TABLE entry(id TEXT PRIMARY KEY, day INTEGER NOT NULL, data BLOB NOT NULL)")
        let hex = sealed.map { String(format: "%02x", $0) }.joined()
        _ = try sql("INSERT INTO entry VALUES('\(item.id)',\(item.day),x'\(hex)'),('corrupt',0,x'0102')")
        rejects { _ = try LocalVault(url: path, key: key) }
        require(try sql("PRAGMA user_version") == 0 && sql("SELECT count(*) FROM entry") == 2)
        require(try sql("SELECT count(*) FROM sqlite_master WHERE name='entry_ix'") == 0)
        _ = try sql("DELETE FROM entry WHERE id='corrupt'")
        let db = try LocalVault(url: path, key: key)
        require(try db.overview().groups.first?.first == item && sql("PRAGMA user_version") == 1)
        let second = try LocalVault(url: path, key: key)
        require(second.contentDecryptions == 0)
        _ = try db.overview()
        _ = try sql("UPDATE entry SET data=x'0102'")
        rejects { _ = try db.overview() }
        _ = try sql("UPDATE entry SET data=x'\(hex)'")
        require(try db.overview().groups.first?.first == item)
        _ = try sql("PRAGMA user_version=42")
        rejects { _ = try LocalVault(url: path, key: key) }
        require(try sql("PRAGMA user_version") == 42 && sql("SELECT count(*) FROM entry") == 1)
        print("PASS: unindexed backfill rollback on corrupt ciphertext, idempotent reopen, cache tamper rejection and newer schema guard")
    }

    static func boundaries() throws {
        let address = "https://api.example.org/v1"
        for bad in ["http://api.example.org", "https://127.0.0.1", "https://gateway.local", "https://u@host.org", "https://foo.org:443", "https://a.org/%2e", address + "?key=x", address+"/../escape", address+"#token", address + "\nsecret"] {
            rejects { _ = try ModelCredential.normalize(bad) }
        }
        let fakeKey = "synthetic-model-key"
        let credential = try ModelCredential(base: address + "/chat/completions/", model: "sample-model", key: fakeKey)
        let item = try Entry.make(app: "QQ", title: "不发送的标题", body: "测试发件人：请回复评审时间。", source: .shortcut)
        let input = ReadingInput([item])!
        let request = try credential.request(lines: input.lines)
        require(request.url?.absoluteString == address + "/chat/completions" && request.httpMethod == "POST")
        require(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + fakeKey)
        let body = String(decoding: request.httpBody!, as: UTF8.self)
        for s in [fakeKey,item.title,item.id,item.sender,item.app] { require(!body.contains(s)) }
        require(body.contains("请回复评审时间。"))
        let object = String(decoding: try JSONEncoder().encode(answer), as: UTF8.self)
        let valid = #"{"summary":"确认评审时间。","evidence":"评审时间","emotions":[],"need":null,"thought":null}"#
        func decode(_ value: String) throws -> Reading {
            let data = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content":value]]]])
            return try ModelReply.decode(data, lines: input.lines)
        }
        require(try decode(valid).evidence == "评审时间")
        require(try decode(valid.replacingOccurrences(of: "确认", with: "确认参加")).summary == "确认参加评审时间。")
        for phrase in ["参加三场", "参考8次", "参人到会"] {
            rejects { _ = try decode(valid.replacingOccurrences(of: "确认", with: phrase)) }
        }
        rejects { _ = try decode(object) } // missing required keys
        rejects { _ = try decode(valid.replacingOccurrences(of: "评审时间", with: "模型编造")) }
        rejects { _ = try decode(valid.replacingOccurrences(of: "确认", with: "https://bad.example/")) }
        rejects { _ = try decode(valid.replacingOccurrences(of: "[]", with: #"[{"label":"期待","percent":99}]"#)) }
        print("PASS: destination validation and inspected outbound body; invalid citations, scores and links rejected")
    }

    static func inference(_ dir: URL) async throws {
        let keys = MemoryKey(), spy = ModelSpy(), key = SymmetricKey(size: .bits256)
        let folder = try LocalVault.folder(dir.appendingPathComponent("incoming", isDirectory: true))
        let library = LocalLibrary(keys: keys, open: { try LocalVault(url: dir.appendingPathComponent("ai.db"), key: key) },
                                   drop: { LocalDrop(folder: folder) }, call: { _, lines in try await spy.call(lines) })
        let credential = try ModelCredential(base: "https://api.example.org/v1", model: "mock", key: "synthetic-key")
        let rev = credential.choice.revision
        func make(_ text: String) throws -> Entry { try Entry.make(app: "微信", title: "同事", body: text, source: .manual) }
        func snapshot() async throws -> Snapshot {
            _ = try await library.refresh(importFiles: true)
            let day = try await library.daily(InboxDay.number())
            guard let group = day.entries.first?.reportID else { return Snapshot() }
            return try await library.detail(group)
        }
        try await library.selfCheck()
        try await library.add(make("明天请确认评审时间。"))
        let input = ReadingInput(try await snapshot().entries)!
        do { try await library.interpret(input, revision: rev); fatalError() } catch LocalIssue.stale {}
        try await library.setCredential(credential)
        require(try await snapshot().readings.isEmpty)
        require(await spy.requests.isEmpty)
        try await library.interpret(input, revision: rev)
        let old = try await snapshot().readings[input.group]!
        try await library.add(make("下午也可以安排。"))
        let next = ReadingInput(try await snapshot().entries)!
        require(old.remaining(in: next) == 1)
        do { try await library.interpret(next, revision: rev); fatalError() } catch LocalIssue.network {}
        do { try await library.interpret(next, revision: rev); fatalError() } catch LocalIssue.invalid {}
        require(try await snapshot().readings[input.group] == old)
        let refresh = Task { try await library.interpret(next, revision: rev) }
        await spy.waitForRequest()
        try await library.add(make("我再确认一下地点。"))
        require(try await snapshot().readings[input.group] == old)
        await spy.finish(); try await refresh.value
        let latest = try await snapshot(), final = ReadingInput(latest.entries)!
        require(latest.readings[input.group]?.remaining(in: final) == 1)
        require(latest.versionCount == 2 && latest.history[input.group]?.last == old)
        require(latest.history[input.group]?.first?.model == "mock")
        let cancelled = Task { try await library.interpret(final, revision: rev) }
        await spy.waitForRequest(); await library.cancel(); await spy.finish()
        do { try await cancelled.value; fatalError() } catch {}
        require(try await snapshot().history == latest.history)
        let stale = Task { try await library.interpret(final, revision: rev) }
        await spy.waitForRequest(); try await library.setCredential(nil); await spy.finish()
        do { try await stale.value; fatalError() } catch {}
        require(try await snapshot().history == latest.history)
        require(keys.read() == nil)
        try await library.setCredential(credential)
        let reinstall = LocalLibrary(keys: keys, open: { try LocalVault(url: dir.appendingPathComponent("fresh.db"), key: key) },
                                     drop: { LocalDrop(folder: folder) }, call: { _,_ in fatalError() })
        require(try await reinstall.refresh(importFiles: false).choice == nil)
        require(keys.read() == nil)
        try await library.clear(true)
        let wiped = try await snapshot()
        require(wiped.entries.isEmpty && wiped.readings.isEmpty && wiped.history.isEmpty)
        print("PASS: no implicit AI calls, failed updates preserve old reading, arrivals during refresh, late answer after key removal and erase")
    }
}
