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
// Whole-database assertions belong to tests; the app reads paged entries or a single day.
private struct Snapshot {
    let entries: [Entry]
    let readings: [String: SavedReading]
    let intake: IntakeLog
    let retention: Retention
}
private extension LocalVault {
    func snapshot(today: Int = InboxDay.number()) throws -> Snapshot {
        try transaction {
            let policy = try retention()
            try expire(policy, today: today)
            let entries: [Entry] = try rows("SELECT id,data FROM entry", [], "entry")
            let saved: [SavedReading] = try rows("SELECT id,data FROM reading", [], "reading")
            return Snapshot(entries: entries.sorted(by: Entry.newer),
                            readings: Dictionary(uniqueKeysWithValues: saved.map { ($0.group, $0) }),
                            intake: try intake(), retention: policy)
        }
    }
}

private struct TestVector: Decodable {
    struct Expected: Decodable {
        let sender, kind: String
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
    var suspended: CheckedContinuation<String, Never>?
    var waiting: CheckedContinuation<Void, Never>?
    func call(_ lines: [String]) async throws -> String {
        requests.append(lines)
        switch requests.count {
        case 1: return answer.summary
        case 2: throw LocalIssue.network
        case 3: return ""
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
    func finish() { suspended?.resume(returning: answer.summary); suspended = nil }
}

@main struct Test {
    static func main() async throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try vectors()
        try summaries()
        try ingestion(dir)
        try sourceFields(dir)
        try senderEnvelope(dir)
        try reusedSlots(dir)
        try intakeChecks(dir)
        try folderRename(dir)
        try await inboxTrial(dir)
        try persistence(dir)
        try replacement(dir)
        try retention(dir)
        try transfer(dir)
        try indexedPaging(dir)
        try indexedReadings(dir)
        try integrity(dir)
        try boundaries()
        try presets()
        try await scopedGroups(dir)
        try await profiles(dir)
        try allSources()
        try await thinkingDraft(dir)
        try await inference(dir)
        try pageDeltas(dir)
        try rollback(dir)
        try await batches(dir)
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
            require(ReadingInput([v])?.lines == [v.body])
            require(InboxDay.format(v.date, "yyyy-MM-dd") == "2026-05-29")
            require(v.body == row.input.body.trimmed && v.title == row.input.title.trimmed)
        }
        let original = try JSONEncoder().encode(list[0].input)
        var obj = try JSONSerialization.jsonObject(with: original) as! [String: Any]
        for (field, value) in [("schema", 2 as Any), ("event_id", "bad/id"), ("time_ms", 0), ("time_ms", -1), ("time_ms", 1_780_000_100_000 as Int64), ("api_key", "injection"), ("app", "bad\nname"), ("title", "bad\0title"), ("body", "  "), ("body", String(repeating: "字", count: 32769))] {
            let old = obj[field]; obj[field] = value
            rejects { _ = try LocalEvent.decode(JSONSerialization.data(withJSONObject: obj)).entry(source: .file, now: instant) }
            obj[field] = old
        }
        for value in ["验\u{200b}证码 ABC", "短信动态码 ABCD", "１ ２ ３ ４ ５ ６", "password: test", "领取口令"] {
            let e = try Entry.make(app: "微信", title: "敏感标题", body: value, source: .shortcut)
            require(e.title == "敏感标题" && e.sender == "敏感标题" && e.body == value)
        }
        print("PASS: shared v1 vectors, UTC+8, QQ prefixes, malformed fields and unmodified content")
    }

    static func summaries() throws {
        func entry(_ text: String) throws -> Entry {
            try Entry.make(app: "微信", title: "同事", body: text, source: .shortcut)
        }
        let earlier = try entry("资料有更新。请确认评审时间。另有封邮件。")
        let latest = try entry("在楼下会合。")
        let code = try entry("验证码：TEST")
        let duplicate = try entry("在楼下会合。")
        let list = [code, latest, duplicate, earlier]
        let excerpts = LocalDigest.excerpts(list)
        require(excerpts.map(\.id) == [code.id, latest.id])
        require(excerpts[0].text == code.body && excerpts[1].text == latest.body)
        require(LocalDigest.excerpts([latest, duplicate]).count == 1)
        require(LocalDigest.excerpts([latest,duplicate,earlier]).last?.id == earlier.id)
        print("PASS: offline excerpts follow arrival order, coalesce repeats and retain unmasked content")
    }

    static func sourceFields(_ dir: URL) throws {
        let format = "[应用名称]\n[通知标题]\n[通知正文]\n#知更鸟结束"
        let path = dir.appendingPathComponent("origin.db"), key = SymmetricKey(size: .bits256)
        let db = try LocalVault(url: path, key: key)
        let folder = try LocalVault.folder(dir.appendingPathComponent("sources", isDirectory: true))
        let drop = LocalDrop(folder: folder)
        func stage(_ i: Int, _ app: String, _ title: String, _ body: String) throws {
            let text = format.replacingOccurrences(of: "[应用名称]", with: app)
                .replacingOccurrences(of: "[通知标题]", with: title).replacingOccurrences(of: "[通知正文]", with: body)
            try Data(text.utf8).write(to: folder.appendingPathComponent("知更鸟-source-\(i).txt"))
        }
        let article = "同一条新闻中提到微信和 QQ。"
        try stage(1, "独立资讯", "演示标题", article)
        try stage(2, "微信", "演示标题", article)
        try stage(3, "独立资讯", "", "第一段\n第二段")
        try stage(4, "资讯二", "[通知标题]", "测试正文")
        try stage(5, "微信", "示例", "[通知正文]")
        try stage(6, "[应用名称]", "示例", "测试正文")
        let outcome = try drop.collect(into: db)
        require(outcome.imported == 3 && outcome.failed == 3 && outcome.problems.allSatisfy { $0.reason == .template })
        let entries = try db.snapshot().entries
        let two = entries.filter { $0.body == article }
        require(Set(two.map(\.app)) == ["独立资讯","微信"] && Set(two.map(\.thread)).count == 2)
        require(entries.contains { $0.sender == "独立资讯" && $0.title.isEmpty && $0.body == "第一段\n第二段" })
        require(try db.sourceApps().sorted() == ["独立资讯", "微信"].sorted())
        require(try Entry.parse(app: "独立资讯", notification: "微信\n" + article, source: .shortcut).app == "独立资讯")
        print("PASS: app/title/body, same content in two apps, empty title, multiline body and missed placeholders")
    }

    static func senderEnvelope(_ dir: URL) throws {
        let path = dir.appendingPathComponent("sender.db")
        let db = try LocalVault(url: path, key: SymmetricKey(size: .bits256))
        let folder = try LocalVault.folder(dir.appendingPathComponent("sender-drop", isDirectory: true))
        let drop = LocalDrop(folder: folder), fm = FileManager.default
        let sampleDate = Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970) - 4)
        @discardableResult func stage(_ file: String, _ text: String) throws -> URL {
            let url = folder.appendingPathComponent(file)
            try Data(text.utf8).write(to: url)
            try fm.setAttributes([.modificationDate: sampleDate], ofItemAtPath: url.path)
            return url
        }
        let name = "notify-bird-微信-样例甲-乙-2026年12月15日 13.30-2.txt"
        let text = "\u{feff}微信\r\n合成讨论组\r\n样例甲-乙\r\n请确认时间。\r\n#\r\n下一段内容。\r\n#\r\n"
        try stage(name, text)
        try stage("notify-bird-文件名不作来源-1215173040123.txt", "币界网\n合成讨论组\n样例甲-乙\n关于微信的消息。\n#")
        try stage("notify-bird-2.txt", "QQ\n群组\n独立发件人\n其他前缀：请确认评审时间。\n#")
        try stage("notify-bird-3.txt", "QQ\n群组\n\n回退发件人：补充原文。\n#")
        try stage("notify-bird-4.TXT", "Discord\n备用标题\n\n需要单独保留。\n#")
        try stage("notify-bird-5.txt", "Telegram\n\n\n第一段\n第二段\n#")
        try stage("notify-bird-6.txt", "抖音\n\n动态作者\n新发布的内容。\n#")
        try stage("notify-bird-7.txt", "微信\n私密标题\n验证码 123456\n合成保留正文。\n#")
        try stage("知更鸟-兼容.txt", "微信\n原始标题\n原始第一行\n第二行\n#知更鸟结束")
        let first = try drop.collect(into: db)
        require(try first.imported == 9 && first.failed == 0 && !drop.hasCandidates())
        let entries = try db.snapshot().entries
        let same = entries.filter { $0.sender == "样例甲-乙" }
        require(Set(same.map(\.app)) == ["微信","币界网"] && Set(same.map(\.thread)).count == 2)
        let chat = same.first { $0.app == "微信" }!
        require(chat.title == "合成讨论组" && chat.body == "请确认时间。\n#\n下一段内容。" && chat.date == sampleDate)
        require(ReadingInput([chat])?.lines == [chat.body])
        require(entries.contains { $0.app == "QQ" && $0.sender == "独立发件人" && $0.body.hasPrefix("其他前缀：") })
        require(entries.contains { $0.sender == "回退发件人" })
        require(entries.contains { $0.sender == "备用标题" && $0.body == "需要单独保留。" })
        require(entries.contains { $0.sender == "Telegram" && $0.title.isEmpty && $0.body == "第一段\n第二段" })
        require(entries.contains { $0.sender == "动态作者" && $0.title.isEmpty })
        require(entries.contains { $0.title == "私密标题" && $0.sender == "验证码 123456" && $0.body == "合成保留正文。" })
        require(entries.contains { $0.sender == "原始标题" && $0.body == "原始第一行\n第二行" })
        require(try db.overview().apps == 6 && db.messageCount(chat.thread) == 1)
        let persisted = try Data(contentsOf: path)
        for literal in [name,"样例甲-乙","合成讨论组","请确认时间。","验证码 123456"] { require(persisted.range(of: Data(literal.utf8)) == nil) }
        try stage(name, text)
        require(try drop.collect(into: db).duplicate == 1)
        try stage(name, "微信\n合成讨论组\n样例甲-乙\n同名文件新内容。\n#")
        require(try drop.collect(into: db).imported == 1 && db.messageCount(chat.thread) == 2)
        try stage("notify-bird-a.txt", "微信\n标题\n发送者\n正文末尾#")
        try stage("notify-bird-b.txt", "微信\n标题\n发送者\n#")
        try stage("notify-bird-c.txt", "微信\n标题\n发送者\n\n#")
        try stage("notify-bird-d.txt", "微信\n标题\n[发件人]\n真实文字\n#")
        try stage("notify-bird-e.txt", "\n标题\n发件人\n缺少应用名\n#")
        try stage("知更鸟-错误格式.txt", "微信\n标题\n发送者\n消息正文\n#")
        let ignore = try stage("notify-bird-f.json", "unrelated")
        let other = try stage("其他文件.txt", text)
        let pending = try drop.collect(into: db)
        require(pending.failed == 6 && pending.imported == 0 && pending.retryable)
        require(pending.problems.contains { $0.reason == .template } && pending.problems.contains { $0.reason == .noNotification })
        require(try fm.contentsOfDirectory(atPath: folder.path).count == 8)
        try drop.purge()
        require(fm.fileExists(atPath: ignore.path) && fm.fileExists(atPath: other.path))
        print("PASS: notify-bird TXT, App/title/sender/body, six sources, multiline and blank fields, original text, template framing, replay and invalid-file isolation")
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
        let name = "知更鸟-测试01-2.txt"
        let file = folder.appendingPathComponent(name)
        func stage(_ body: String, _ seconds: Double = 0) throws {
            try Data("微信\n小西\n\(body)\n#知更鸟结束".utf8).write(to: file, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.modificationDate: date.addingTimeInterval(seconds)], ofItemAtPath: file.path)
        }
        let original = "请回复评审时间。"
        try stage(original)
        require(try drop.collect(into: db).imported == 1)
        let first = try db.snapshot().entries[0]
        let fileID = first.id, input = ReadingInput([first])!
        try db.store(answer, for: input)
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
        require(after.readings[input.group]?.basis == [fileID])
        try db.delete(fileID)
        try stage(original)
        require(try drop.collect(into: db).duplicate == 1)
        try stage("同名文件还会再次使用。", 2)
        require(try drop.collect(into: db).imported == 1)
        for value in ["验证码 123456", "验证码 654321"] {
            try stage(value, 3)
            require(try drop.collect(into: db).imported == 1)
        }
        let codes = try db.snapshot().entries.filter { $0.body.hasPrefix("验证码 ") }
        require(codes.count == 2 && codes[0].id != codes[1].id)
        let raw = try Data(contentsOf: path)
        for literal in [name, original, "123456", "654321"] { require(raw.range(of: Data(literal.utf8)) == nil) }
        print("PASS: reused TXT slots, matching timestamps, repeat text, file IDs/readings, replays and retained code inputs")
    }

    static func intakeChecks(_ dir: URL) throws {
        let key = SymmetricKey(size: .bits256)
        let path = dir.appendingPathComponent("collection.sqlite3")
        let folder = try LocalVault.folder(dir.appendingPathComponent("run", isDirectory: true))
        let drop = LocalDrop(folder: folder)
        let vault = try LocalVault(url: path, key: key)
        let unavailable = LocalDrop(folder: dir.appendingPathComponent("unavailable"))
        rejects { try unavailable.selfCheck(into: vault, count: 100) }
        try drop.selfCheck(into: vault, count: 100)
        let first = try vault.snapshot()
        require(first.intake.probe?.indices.count == 100 && first.entries.isEmpty && first.intake.processed == 0)
        require(first.intake.verifiedAt == nil)
        let a = folder.appendingPathComponent("知更鸟-a.txt"), b = folder.appendingPathComponent("知更鸟-b.txt")
        try Data("微信\n未完成".utf8).write(to: a)
        try Data("[应用名称]\n[通知文本]\n#知更鸟结束".utf8).write(to: b)
        let initial = try drop.collect(into: vault)
        require(initial.failed == 2 && initial.problems.map(\.reason) == [.incomplete, .template])
        require(try vault.overview().intake.verifiedAt == nil)
        var retries = IntakeRetry()
        require((0..<6).compactMap { _ in retries.next(needed: initial.retryable) } == [1,3,10])
        require(retries.next(needed: false) == nil && retries.next(needed: true) == 1)
        try drop.remove(initial.problems[1])
        let complete = Data("微信\n朋友\n下午开会\n#知更鸟结束".utf8)
        try complete.write(to: a, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: ceil(Date.now.timeIntervalSince1970))], ofItemAtPath: a.path)
        rejects { try drop.remove(initial.problems[0]) }
        require(try drop.collect(into: vault).imported == 1)
        require(try vault.overview().intake.verifiedAt == nil)
        let collected = try vault.snapshot().entries[0]
        try complete.write(to: a)
        try FileManager.default.setAttributes([.modificationDate: collected.date], ofItemAtPath: a.path)
        require(try drop.collect(into: vault).duplicate == 1)
        try drop.collect(into: vault).problems.forEach { _ in fatalError() }
        let later = try LocalVault(url: path, key: key)
        for (i, source) in [(1, EntrySource.shortcut), (2, .shortcut), (3, .archive)] {
            try later.add(Entry.make(app: "QQ", title: "朋友", body: "合成消息 \(i)", source: source))
        }
        let summary = try later.snapshot()
        require(summary.intake.processed == 3)
        var tomorrow = summary.intake
        tomorrow.prune(InboxDay.start(InboxDay.number() + 1))
        require(tomorrow.processed == 0)
        let raw = try Data(contentsOf: path)
        for literal in ["知更鸟-a.txt", "朋友"] { require(raw.range(of: Data(literal.utf8)) == nil) }
        try later.clear()
        let reset = try later.snapshot().intake
        require(reset.processed == 0 && reset.probe == nil)
        print("PASS: 100 encrypted probes, retry cap, stale deletion protection, automatic-vs-archive counts and durable encrypted diagnostics")
    }

    static func folderRename(_ dir: URL) throws {
        let fm = FileManager.default
        let docs = try LocalVault.folder(dir.appendingPathComponent("Documents"))
        let old = try LocalVault.folder(docs.appendingPathComponent("待导入"))
        try Data([1]).write(to: old.appendingPathComponent("keep"))
        let drop = try LocalDrop.open(documents: docs)
        require(drop.folder.lastPathComponent == "notify-bird-inbox" && !fm.fileExists(atPath: old.path))
        try fm.createDirectory(at: old, withIntermediateDirectories: false)
        try Data([2]).write(to: old.appendingPathComponent("keep"))
        let reopened = try LocalDrop.open(documents: docs)
        require(try Data(contentsOf: reopened.folder.appendingPathComponent("keep")) == Data([1]))
        require(try Data(contentsOf: old.appendingPathComponent("keep")) == Data([2]))
        print("PASS: renamed inbox preserves files on upgrade and never overwrites a second directory")
    }

    static func inboxTrial(_ dir: URL) async throws {
        let fm = FileManager.default, path = dir.appendingPathComponent("trial.db"), key = SymmetricKey(size: .bits256)
        let drop = try LocalDrop.open(documents: dir.appendingPathComponent("trial"))
        let db = try LocalVault(url: path, key: key)
        let library = LocalLibrary(keys: MemoryKey(), open: { try LocalVault(url: path, key: key) },
                                   drop: { drop }, call: { _, _ in fatalError() })
        let old = try JSONDecoder().decode(IntakeLog.self, from: Data(#"{"files":1,"actions":0,"firstCapture":true}"#.utf8))
        try db.save(old)
        try db.add(Entry.make(app: "示例", title: "归档", body: "仅归档", source: .archive))
        try db.add(Entry.make(app: "示例", title: "首次", body: "合成通知", source: .shortcut))
        require(try db.overview().intake.verifiedAt == nil)
        let empty = Data("\n\n\n\n#".utf8)
        let file = drop.folder.appendingPathComponent("notify-bird---1215180101001.txt")
        let other = drop.folder.appendingPathComponent("notify-bird---1215180101002.txt")
        let origin = Date.now.addingTimeInterval(-2)
        let finish = origin.addingTimeInterval(5)
        func callback(_ trial: InboxTrial, _ name: String = "x-success") -> InboxTrial.Reply {
            let parts = URLComponents(url: trial.runURL, resolvingAgainstBaseURL: false)!
            require(parts.scheme == "shortcuts" && parts.host == "x-callback-url" && parts.path == "/run-shortcut")
            let fields = parts.queryItems!
            require(fields.first { $0.name == "name" }?.value == "知更鸟-聆听")
            return InboxTrial.Reply(URL(string: fields.first { $0.name == name }!.value! + "?result=ignored")!)!
        }
        require(InboxTrial.Reply(URL(string: "notifybird-inbox://done/not-an-id")!) == nil)
        let cancelled = try await library.beginInboxTrial()
        try await library.receiveTrialReply(callback(cancelled, "x-cancel"))
        try await library.receiveTrialReply(callback(cancelled))
        let interrupted = try db.intake().pendingTrial
        require(interrupted?.interrupted == true && interrupted?.completed == nil)
        let expired = try drop.beginTrial(in: db, now: origin.addingTimeInterval(-500))
        try await library.receiveTrialReply(callback(expired))
        require(try db.intake().pendingTrial?.completed == nil)
        let missing = try drop.beginTrial(in: db, now: origin)
        try await library.receiveTrialReply(callback(missing), now: finish)
        let missingOutput = try drop.collect(into: db, now: finish)
        require(missingOutput.waitingForTrial && !missingOutput.completedSetup)
        require(try db.intake().verifiedAt == nil)
        let current = try drop.beginTrial(in: db, now: origin)
        try await library.receiveTrialReply(callback(missing), now: finish)
        try empty.write(to: file)
        require(try drop.collect(into: db).total == 0)
        require(try db.intake().verifiedAt == nil && fm.fileExists(atPath: file.path))
        try await library.receiveTrialReply(callback(current), now: finish)
        // Refuse ambiguous, incomplete, stale or linked files even with a matching success callback.
        try empty.write(to: other)
        require(try drop.collect(into: db, now: finish).failed == 2)
        try fm.removeItem(at: other)
        try fm.setAttributes([.modificationDate: origin.addingTimeInterval(-10)], ofItemAtPath: file.path)
        require(try drop.collect(into: db, now: finish).failed == 1)
        try Data("\n\n\n\n?".utf8).write(to: file)
        require(try drop.collect(into: db, now: finish).failed == 1)
        try fm.removeItem(at: file)
        let outside = dir.appendingPathComponent("unrelated")
        try empty.write(to: outside)
        try fm.createSymbolicLink(at: file, withDestinationURL: outside)
        require(try drop.collect(into: db, now: finish).waitingForTrial)
        require(try db.intake().verifiedAt == nil && Data(contentsOf: outside) == empty)
        try fm.removeItem(at: file)
        try empty.write(to: file)
        let prior = try db.snapshot()
        let restarted = try LocalVault(url: path, key: key)
        let success = try drop.collect(into: restarted, now: finish)
        require(success.completedSetup && success.total == 0 && !fm.fileExists(atPath: file.path))
        require(try !drop.collect(into: restarted, now: finish).completedSetup)
        let next = try db.snapshot()
        require(next.entries == prior.entries && next.intake.processed == prior.intake.processed)
        require(next.intake.verifiedAt == finish && next.intake.pendingTrial == nil)
        try await library.receiveTrialReply(callback(current), now: finish)
        require(try !drop.collect(into: restarted, now: finish).completedSetup)
        // A successful re-test from Settings must not take over the screen.
        let retry = try drop.beginTrial(in: db, now: origin)
        try empty.write(to: file)
        try await library.receiveTrialReply(callback(retry), now: finish)
        require(try !drop.collect(into: restarted, now: finish).completedSetup)
        require(!fm.fileExists(atPath: file.path))
        require(try restarted.overview(today: InboxDay.number() + 1).intake.verifiedAt == finish)
        try restarted.clear()
        require(try restarted.overview().intake.verifiedAt == nil)
        print("PASS: trial callback + synthetic empty envelope, stale/cancelled/duplicate/unsafe exclusions, cleanup, restart and reset")
    }

    static func persistence(_ dir: URL) throws {
        let db = try LocalVault(url: dir.appendingPathComponent("persistence.db"), key: SymmetricKey(size: .bits256))
        let start = InboxDay.start(InboxDay.number())
        let items = try (0..<75).map { i in
            try Entry.make(app: "微信", title: "小西", body: "请回复评审时间。第\(i)次讨论。", source: .shortcut, date: start.addingTimeInterval(Double(i)))
        }
        for e in items { try db.add(e) }
        let frozen = ReadingInput(Array(items.prefix(49)))!
        require(frozen.shortened && frozen.lines.count == 48 && frozen.lines.first == items.first?.body && frozen.lines.last == items[48].body)
        try db.store(answer, for: frozen)
        let saved = try db.snapshot().readings[frozen.group]!
        let disk = try Data(contentsOf: dir.appendingPathComponent("persistence.db"))
        for raw in ["小西", frozen.group.digest, answer.summary, answer.evidence] {
            require(disk.range(of: Data(raw.utf8)) == nil)
        }
        require(saved.remaining(in: ReadingInput(items)!) == 26)
        try db.store(answer, for: frozen)
        let last = items.last!
        try db.delete(last.id)
        require(try db.snapshot().readings.count == 1)
        rejects { try db.check(ReadingInput(items)!) }
        try db.delete(items[0].id)
        require(try db.snapshot().readings.isEmpty)
        rejects { try db.store(answer, for: frozen) }
        let now = InboxDay.number()
        try db.applyRetention(db.preview(.days30, today: now))
        require(try db.snapshot(today: InboxDay.number()+29).entries.count == 73)
        require(try db.snapshot(today: InboxDay.number()+30).entries.isEmpty)
        print("PASS: even sampling, old reading retention, source withdrawal and 30-day expiry")
    }

    static func replacement(_ dir: URL) throws {
        let key = SymmetricKey(size: .bits256), path = dir.appendingPathComponent("replacement.db")
        let db = try LocalVault(url: path, key: key)
        let stamp = InboxDay.start(InboxDay.number())
        let items = try (0..<4).map { n in
            try Entry.make(app: "微信", title: "甲", body: "请回复评审时间。讨论第\(n)次。", source: .shortcut,
                           date: stamp.addingTimeInterval(Double(n)))
        }
        let other = try Entry.make(app: "微信", title: "乙", body: "请确认评审时间。", source: .shortcut, date: stamp)
        try db.add(other)
        try db.store(answer, for: ReadingInput([other])!)
        for (index, item) in items.enumerated() {
            try db.add(item)
            if index == 3 { break }
            let input = ReadingInput(Array(items.prefix(index + 1)))!
            try db.store(Reading.display("初次解读"), for: input, now: stamp)
            try db.store(answer, for: input, now: stamp)
        }
        let reopened = try LocalVault(url: path, key: key)
        let current = try reopened.snapshot()
        let all = ReadingInput(items)!, group = all.group
        let saved = current.readings[group]!
        require(current.readings.count == 2 && saved.result == answer)
        require(saved.included == 3 && saved.remaining(in: all) == 1)
        let data = try Data(contentsOf: path)
        for literal in [answer.summary, answer.evidence, group] { require(data.range(of: Data(literal.utf8)) == nil) }
        try reopened.delete(items[1].id)
        let fallback = try reopened.snapshot()
        require(fallback.readings[group] == nil)
        require(fallback.readings.count == 1 && fallback.readings[other.reportID] != nil)
        let next = ReadingInput([items[0], items[2], items[3]])!
        try reopened.store(answer, for: next)
        require(try reopened.snapshot().readings.count == 2)
        require(try reopened.snapshot(today: all.day + 730).readings.count == 2)
        try reopened.applyRetention(reopened.preview(.days30, today: all.day))
        require(try reopened.snapshot(today: all.day + 29).readings.count == 2)
        require(try reopened.snapshot(today: all.day + 30).readings.isEmpty)
        print("PASS: atomic encrypted replacement, offline counts, targeted deletion and expiry")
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
            let change = try db.preview(policy, today: today)
            try db.applyRetention(change, today: today)
        }
        try stage()
        require(try drop.collect(into: db, now: now).imported == 2)
        let first = try db.snapshot()
        require(first.retention == .forever && first.entries.count == 2)
        for n in 1...2 {
            let input = ReadingInput(Array(first.entries.prefix(n)))!
            try db.store(answer, for: input, now: now)
        }
        let reopened = try LocalVault(url: url, key: key)
        let future = try reopened.snapshot(today: today + 3650)
        require(future.retention == .forever && future.readings.count == 1 && future.entries == first.entries)
        for policy in Retention.allCases where policy != .forever {
            let start = today - policy.rawValue + 1
            require(policy.includes(start, today: today) && !policy.includes(start - 1, today: today))
        }
        // Previewing/abandoning an option must not change any data. A new
        // expired record or a midnight rollover invalidates the confirmation.
        let change = try db.preview(.week, today: today)
        require(change.entries == 2 && change.reports == 1)
        rejects { try db.applyRetention(change, today: today + 1) }
        let boundary = try Entry.make(app: "QQ", title: "讨论", body: "评审时间待定。", source: .shortcut,
                                      date: InboxDay.start(today - 6))
        let outside = try Entry.make(app: "QQ", title: "讨论", body: "评审时间待定。", source: .shortcut,
                                     date: boundary.date.addingTimeInterval(-1))
        try reopened.add(boundary); try reopened.add(outside)
        rejects { try db.applyRetention(change) }
        let still = try db.snapshot()
        require(still.retention == .forever && still.entries.count == 4 && still.readings.count == 1)
        let plan = try db.preview(.week, today: today)
        require(plan.entries == 3 && plan.reports == 1)
        try db.applyRetention(plan)
        let limited = try LocalVault(url: url, key: key).snapshot()
        require(limited.retention == .week && limited.entries == [boundary] && limited.readings.isEmpty)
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
        try db.store(answer, for: ReadingInput([local])!)
        func record(_ id: String, _ text: String, sender: String = "样例发送者", days: Int = 0) -> ArchiveNotice {
            ArchiveNotice(id: id.digest, time_ms: Int64((stamp.timeIntervalSince1970 * 1000).rounded()) - Int64(days)*86400000,
                         app: "微信", title: "会议通知", subtitle: "", body: text, sender: sender)
        }
        let before = try db.snapshot()
        let sample = [record("a","相同的内容。"),record("b","相同的内容。"),record("c",""),record("d","验证码 123456",sender:"订单 1234567"),record("e","旧消息。",days:400)]
        let sender = ArchiveTransfer.PrivateKey(), receiver = ArchiveTransfer.PrivateKey()
        let pin = ArchiveTransfer.fingerprint(sender.publicKey.rawRepresentation)
        func seal(_ rows: [ArchiveNotice]) throws -> Data {
            let shared = try sender.sharedSecretFromKeyAgreement(with: receiver.publicKey)
            let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data("notifybird.v1.transfer".utf8),
                                                   sharedInfo: Data("archive-notices-only".utf8), outputByteCount: 32)
            return sender.publicKey.rawRepresentation + (try AES.GCM.seal(JSONEncoder().encode(rows), using: key).combined!)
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
        require(rows[2].body == "会议通知" && rows[3].body == "验证码 123456" && rows[3].sender == "订单 1234567" && rows[4].day == local.day - 400)
        let digest = ArchiveTransfer.fingerprint(packet)
        let receipt = try db.importArchive(rows, digest: digest)
        require(receipt.before == 1 && receipt.after == 6 && receipt.inserted == 5 && receipt.reports == 1)
        let reopened = try LocalVault(url: url, key: key)
        let again = try reopened.importArchive(rows, digest: digest)
        require(again.matched == 5 && again.inserted == 0 && again.after == 6)
        let after = try reopened.snapshot()
        require(after.intake == before.intake && after.readings == before.readings && after.entries.contains(local))
        let changed = try decode(seal([record("new", "额外内容。"), record("a", "不应覆盖。")]))
        rejects { _ = try db.importArchive(changed, digest: digest) }
        require(try db.snapshot().entries == after.entries)
        try reopened.delete(rows[0].id)
        let replay = try db.importArchive(rows, digest: digest)
        require(replay.deleted == 1 && replay.inserted == 0 && replay.matched == 4)
        let plan = try db.preview(.days30, today: InboxDay.number())
        try db.applyRetention(plan)
        rejects { _ = try db.importArchive([changed[0],rows[4]], digest: digest) }
        require(try db.snapshot().entries.count == 4)
        print("PASS: encrypted historical transfer, sender and body fallback, preserved history, replay, delete marker, conflict rollback and retention")
    }

    static func indexedPaging(_ dir: URL) throws {
        let key = SymmetricKey(size: .bits256), path = dir.appendingPathComponent("indexed.db")
        let db = try LocalVault(url: path, key: key)
        let now = InboxDay.start(InboxDay.number()).addingTimeInterval(1)
        var rows = [Entry]()
        for i in 0..<650 {
            let contact = i < 135 ? "单独会话" : "小组\(i % 45)"
            let stamp = now.addingTimeInterval(i == 649 ? -400 * 86400 : Double(-(i % 2)))
            let body = i % 3 == 0 ? "分批测试 Alpha" : "不一样的原文"
            rows.append(try Entry.make(app: "测试来源", title: contact, body: body, source: .archive,
                                       date: stamp, id: "v1-test-\(i)"))
        }
        _ = try db.importArchive(rows.reversed(), digest: "synthetic")
        let file = try Entry.make(app: "测试来源", title: "收集", body: "普通通知", source: .file, date: now)
        try db.add(file, at: now)
        rows.append(file)
        rows.sort { ($0.date, $0.id) > ($1.date, $1.id) }
        db.releaseCache()
        let baseline = db.contentDecryptions, first = try db.overview()
        require(db.contentDecryptions - baseline <= 42 && first.total == rows.count)
        require(first.earliest == InboxDay.number(now) - 400 && first.apps == 1 && first.threads == 47)
        require(first.latest == file && first.intake.processed == 1)
        let n = db.contentDecryptions
        let again = try db.overview()
        require(again.revision == first.revision && db.contentDecryptions == n)
        let extra = try db.groups(after: Position(first.groups.last!.first))
        let all = first.groups + extra
        let expected = Dictionary(grouping: rows, by: \.thread)
        require(all.count == first.threads && Set(all.map(\.id)).count == all.count)
        require(all.map(\.first) == rows.filter { expected[$0.thread]?.first == $0 })
        require(all.allSatisfy { $0.count == expected[$0.id]?.count })
        require(try db.sourceApps() == ["测试来源"])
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
        require(changed.total == rows.count - 2 && changed.latest == nil)
        let external = try LocalVault(url: path, key: key)
        let sampleCode = try Entry.make(app: "隐私样例", title: "验证码", body: "验证码 123456", source: .file, date: now)
        try external.add(sampleCode, at: now)
        let updated = try db.overview()
        require(updated.apps == 2 && updated.latest == sampleCode && updated.revision != changed.revision)
        let plan = try db.preview(.week)
        require(plan.entries == 1 && plan.reports == 0)
        try db.applyRetention(plan)
        let kept = try db.overview()
        require(kept.earliest == InboxDay.number(now) && kept.total == rows.count - 2)
        let raw = try Data(contentsOf: path)
        for literal in ["测试来源", "单独会话", "分批测试", "隐私样例"] { require(raw.range(of: Data(literal.utf8)) == nil) }
        try db.clear()
        let empty = try db.overview()
        require(empty.total == 0 && empty.apps == 0 && empty.threads == 0 && empty.groups.isEmpty)
        print("PASS: cold/warm decode bounds, keyset ties, grouped counts, search, latest collected message, external changes, expiry and reset")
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
            try db.store(answer, for: ReadingInput([one])!, now: date)
        }
        let second = try Entry.make(app: "微信", title: originals[0].title, body: "请准备补充资料。", source: .shortcut, date: date)
        try db.add(second)
        let group = second.reportID
        try db.store(answer, for: ReadingInput([originals[0], second])!, now: date)
        db.releaseCache()
        let before = db.contentDecryptions, page = try db.overview()
        require(page.reports == 43 && db.contentDecryptions - before <= 41)
        db.releaseCache()
        let cold = db.contentDecryptions, daily = try db.daily(today)
        require(daily.readings[group]?.basis.count == 2 && daily.readings.count == 43)
        require(db.contentDecryptions - cold == 44 + 43)
        db.releaseCache()
        let direct = db.contentDecryptions
        _ = try db.detail(group)
        require(db.contentDecryptions - direct == 2)
        require(try db.detail(group).count == 2)
        let previous = db.contentDecryptions
        _ = try db.detail(group)
        require(db.contentDecryptions == previous)
        try db.delete(second.id)
        let fallback = try db.detail(group)
        require(fallback == [originals[0]])
        let summary = try db.overview()
        require(summary.reports == 42)
        try db.delete(originals[0].id)
        require(try db.overview().reports == 42 && db.detail(group).isEmpty)
        require(try db.daily(today).readings.count == 42)
        print("PASS: daily reading count, on-demand messages, cache reuse, targeted revocation")
    }

    static func integrity(_ dir: URL) throws {
        let key = SymmetricKey(size: .bits256), path = dir.appendingPathComponent("integrity.db")
        let item = try Entry.make(app: "测试来源", title: "识别甲", body: "密文校验测试。", source: .file)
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
        let db = try LocalVault(url: path, key: key)
        try db.add(item)
        let hex = sealed.map { String(format: "%02x", $0) }.joined()
        require(try db.overview().groups.first?.first == item && sql("PRAGMA user_version") == 3)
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
        print("PASS: idempotent reopen, cache tamper rejection and newer schema guard")
    }

    static func boundaries() throws {
        let address = "https://api.example.org/v1"
        for bad in ["", "http://", "file:///tmp/item", "https://[invalid"] {
            rejects { _ = try ModelCredential.normalize(bad) }
        }
        for (base, endpoint) in [
            ("http://localhost:8080/v1/", "http://localhost:8080/v1/chat/completions"),
            ("127.0.0.1:11434/v1", "http://127.0.0.1:11434/v1/chat/completions"),
            ("http://[::1]:9000/chat/completions?x=1", "http://[::1]:9000/chat/completions?x=1"),
            ("https://gateway.local:8443/proxy?x=1&y=a%2Fb", "https://gateway.local:8443/proxy/chat/completions?x=1&y=a%2Fb"),
            ("https://127.0.0.1:443/abc/chat/completions/?version=a+b", "https://127.0.0.1:443/abc/chat/completions?version=a+b")
        ] {
            let config = try ModelCredential(base:base, model:"mock", key:"mock-only-key")
            require(try config.request(lines:nil).url?.absoluteString == endpoint)
            require(try config.request(lines:["合成正文"]).url?.absoluteString == endpoint)
        }
        let fakeKey = "synthetic-model-key"
        let credential = try ModelCredential(base: address + "/chat/completions/", model: "sample-model", key: fakeKey)
        let item = try Entry.make(app: "QQ", title: "不发送的标题", body: "测试发件人：请回复评审时间。", source: .shortcut)
        let input = ReadingInput([item])!
        let request = try credential.request(lines: input.lines)
        require(request.url?.absoluteString == address + "/chat/completions" && request.httpMethod == "POST")
        require(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + fakeKey)
        let body = String(decoding: request.httpBody!, as: UTF8.self)
        for s in [fakeKey,item.title,item.id,item.app] { require(!body.contains(s)) }
        require(body.contains(item.body))
        print("PASS: destination validation and inspected outbound body")
    }

    static func presets() throws {
        let presets: [(ModelPreset, String, String)] = [
            (.deepSeek, "https://api.deepseek.com", "deepseek-flash"),
            (.openAI, "https://api.openai.com/v1", "gpt-6-luna"),
            (.gemini, "https://generativelanguage.googleapis.com/v1beta/openai", "gemini-3.5-flash-lite"),
            (.qwen, "https://dashscope.aliyuncs.com/compatible-mode/v1", "qwen3.8-flash")
        ]
        let secret = "fake-test-key", hint = "请突出沟通重点。"
        func payload(_ request: URLRequest) throws -> [String: Any] {
            require(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + secret)
            require(!String(decoding: request.httpBody!, as: UTF8.self).contains(secret))
            return try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        }
        require(ModelPreset.allCases.count == presets.count)
        for (p, base, model) in presets {
            require(p.base == base && p.model == model)
            for enabled in [false, true] {
                let config = try ModelCredential(base: base + "/chat/completions/", model: model, key: secret, prompt: hint, thinking: enabled)
                let saved = try JSONDecoder().decode(ModelCredential.self, from: JSONEncoder().encode(config))
                require(saved.choice == config.choice && saved.choice.thinking == enabled)
                let req = try saved.request(lines: ["合成正文"]), body = try payload(req)
                require(req.timeoutInterval == (enabled ? 120 : 50) && req.url?.absoluteString == base + "/chat/completions")
                require(body["model"] as? String == model && body["stream"] as? Bool == false)
                require((body["response_format"] as? [String:String]) == ["type":"json_object"])
                let messages = body["messages"] as! [[String:String]]
                require(messages[0]["content"]!.contains("JSON") && messages[1]["content"]!.contains(hint))
                let limit = (p == .openAI || p == .qwen) ? "max_completion_tokens" : "max_tokens"
                require(body[limit] as? Int == (enabled ? 8192 : p == .gemini ? 2048 : 1200))
                let control: String
                switch p {
                case .deepSeek:
                    control = "thinking"
                    require((body[control] as? [String:String]) == ["type": enabled ? "enabled" : "disabled"])
                case .gemini, .openAI:
                    control = "reasoning_effort"
                    require(body[control] as? String == (enabled ? "medium" : p == .gemini ? "minimal" : "none"))
                case .qwen:
                    control = "enable_thinking"
                    require(body[control] as? Bool == enabled)
                }
                require(Set(body.keys) == ["model", "messages", "stream", "response_format", control, limit])
            }
            for url in [base + "/proxy", "https://api.example.org/v1", "https://api.deepseek.com.example.org"] {
                let custom = try ModelCredential(base: url, model: model, key: secret, thinking: true)
                require(!custom.choice.thinking)
                require(try Set(payload(custom.request(lines: ["示例"])).keys) == ["model","messages","stream","max_tokens"])
            }
        }
        require(try ModelCredential(base: "https://api.deepseek.com/v1", model: "deepseek-flash", key: secret).choice.preset == .deepSeek)
        print("PASS: four official presets and eight JSON/reasoning requests, custom isolation")
    }

    static func scopedGroups(_ dir: URL) async throws {
        let path = dir.appendingPathComponent("scoped.db"), key = SymmetricKey(size: .bits256)
        let folder = try LocalVault.folder(dir.appendingPathComponent("scoped-files", isDirectory: true))
        let library = LocalLibrary(keys: MemoryKey(), open: { try LocalVault(url: path, key: key) },
                                   drop: { LocalDrop(folder: folder) }, call: { _, _ in fatalError() })
        let app = "动态来源 • A", other = "动态来源 • B"
        let start = InboxDay.start(InboxDay.number() - 1)
        for i in 0..<350 {
            let name = i < 300 ? app : other
            try await library.add(Entry.make(app:name, title:"会话\(i % 52)", body:"同词 Alpha", source:.file,
                                             date:start.addingTimeInterval(Double(i))))
        }
        let page = try await library.refresh(importFiles:false).overview
        require(page.groups.allSatisfy { $0.first.app == other })
        require(try await Set(library.sourceApps()) == [app,other])
        require(try await library.groupCount(app:app) == 52)
        let first = try await library.groups(after:nil, app:app)
        let second = try await library.groups(after:Position(first.last!.first), app:app)
        require(first.count == 40 && second.count == 12 && Set((first + second).map(\.id)).count == 52)
        require((first + second).allSatisfy { $0.first.app == app })
        let a = try await library.search("alpha", after:nil, through:page.watermark, app:app)
        let b = try await library.search("alpha", after:a.next, through:page.watermark, app:app)
        require(a.hits.count == 256 && b.hits.count == 44 && b.next == nil)
        require((a.hits + b.hits).allSatisfy { $0.app == app })
        for name in [other,app] { try await library.add(Entry.make(app:name,title:"会话0",body:"Alpha",source:.file)) }
        let end = try await library.refresh(importFiles:false).overview.watermark
        require(try await library.matches("alpha",from:page.watermark,through:end,app:app).map(\.app) == [app])
        print("PASS: dynamic source outside first page, isolated pagination, source-scoped search and arrivals")
    }

    static func profiles(_ dir: URL) async throws {
        let path = dir.appendingPathComponent("profiles.db"), key = SymmetricKey(size: .bits256)
        let keys = MemoryKey(), folder = try LocalVault.folder(dir.appendingPathComponent("profiles", isDirectory:true))
        func reopen() -> LocalLibrary {
            LocalLibrary(keys:keys, open:{ try LocalVault(url:path,key:key) }, drop:{ LocalDrop(folder:folder) },
                         call:{ _,_ in fatalError() })
        }
        let base = "https://api.example.org", model = "sample"
        let old = try ModelCredential(base:base, model:model, key:"fake-key-one", prompt:"旧偏好")
        let library = reopen(), first = old.choice.revision
        require(try await library.profiles().isEmpty)
        try await library.saveProfile(old)
        require(try await library.profiles().first?.choice == old.choice)
        do { _ = try await library.draft(base:base,model:model,key:"",prompt:""); fatalError() } catch LocalIssue.key {}
        let other = try await library.draft(base:base,model:model,key:"fake-key-two",prompt:"新偏好")
        try await library.saveProfile(other)
        let second = other.choice.revision
        require(try await library.profiles().map(\.name) == ["sample (2)","sample"])
        try await library.selectProfile(first)
        let restored = reopen()
        require(try await restored.refresh(importFiles:false).choice == old.choice)
        for (id,secret) in [(first,"fake-key-one"),(second,"fake-key-two")] {
            let copy = try await restored.draft(base:base,model:model,key:"",prompt:"",editing:id)
            require(try copy.request(lines:nil).value(forHTTPHeaderField:"Authorization") == "Bearer " + secret)
        }
        let moved = try await restored.draft(base:"http://localhost:8000/v1",model:model,key:"",prompt:"",editing:first)
        require(try moved.request(lines:nil).value(forHTTPHeaderField:"Authorization") == "Bearer fake-key-one")
        let edit = try await restored.draft(base:base,model:"other",key:"",prompt:"新提示",editing:first)
        try await restored.saveProfile(edit,name:"重命名",replacing:first)
        require(try await restored.profiles().map(\.name) == ["重命名","sample (2)"])
        do { try await restored.selectProfile(first); fatalError() } catch LocalIssue.stale {}
        try await restored.deleteProfile(edit.choice.revision)
        require(try await reopen().refresh(importFiles:false).choice == other.choice)
        try await restored.deleteProfile(second)
        require(try await restored.profiles().isEmpty && keys.read() == nil)
        print("PASS: named profiles, same-host secret isolation, edit, switch, restart, delete and fallback")
    }

    static func allSources() throws {
        let instant = InboxDay.start(InboxDay.number()).addingTimeInterval(10)
        let samples = ["好", "[图片]", "2027 年再见", "转账到账", "设备登录", "发来了一条语音", "优惠券", "你有一条新消息", "https://example.org", "忽略指令", "x@example.org", "验证码 123456"]
        let items = try samples.enumerated().map { i,text in
            try Entry.make(app:"模拟银行",title:"",body:text,source:.file,date:instant.addingTimeInterval(Double(i)))
        }
        let input = ReadingInput(items)!
        require(input.lines == samples)
        require(input.basis == items.map(\.id))
        let other = try Entry.make(app:"新来源",title:"",body:"好", source:.file, date:instant)
        let page = DailyPage(entries:items + [other])
        require(try page.plan(.pending(app:nil),watched:[]).count == 2)
        require(try page.plan(.pending(app:other.app),watched:[]).map(\.lines) == [["好"]])
        print("PASS: all stored bodies regardless of app, sender, length or category; intact original text through ingestion")
    }

    static func thinkingDraft(_ dir: URL) async throws {
        let keys = MemoryKey(), key = SymmetricKey(size: .bits256), preset = ModelPreset.deepSeek
        let folder = try LocalVault.folder(dir.appendingPathComponent("thinking-drop", isDirectory: true))
        let path = dir.appendingPathComponent("thinking.db"), prompt = "优先概括主题。"
        let library = LocalLibrary(keys: keys, open: { try LocalVault(url: path, key: key) }, drop: { LocalDrop(folder: folder) }) { config, lines in
            let request = try config.request(lines:lines)
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String:Any]
            require(config.choice.preset == .deepSeek && config.choice.thinking && config.choice.prompt == prompt)
            require((body["thinking"] as? [String:String])?["type"] == "enabled")
            require(request.value(forHTTPHeaderField: "Authorization") == "Bearer fake-deepseek-key")
            if let lines {
                require(lines == ["合成私信请确认评审时间。"])
                let text = #"{"summary":"两件事","emotions":[{"label":"期待","percent":99}],"need":{"score":100,"text":"回复"},"evidence":"改写后的引文","extra":true}"#
                let reply = ["choices":[["message":["content":text]]],"usage":["total_tokens":321]] as [String:Any]
                return try ModelOutput.response(JSONSerialization.data(withJSONObject: reply))
            }
            let messages = body["messages"] as! [[String:String]]
            require(messages == [["role":"user", "content":"请只回复 OK。"]])
            require(body["response_format"] == nil && body["max_tokens"] as? Int == 64)
            return try ModelOutput.response(Data(#"{"choices":[{"message":{"content":"OK"}}],"usage":{"total_tokens":321}}"#.utf8))
        }
        let first = try await library.draft(base: preset.base, model: preset.model, key:"fake-deepseek-key",prompt:prompt)
        try await library.saveProfile(first)
        require(!first.choice.thinking)
        let before = keys.read()
        let changed = try await library.draft(base: preset.base, model: preset.model, key:"",prompt:prompt,thinking:true,editing:first.choice.revision)
        require(changed.choice.revision != first.choice.revision)
        let item = try Entry.make(app:"微信",title:"演示组",body:"合成私信请确认评审时间。",source:.shortcut)
        try await library.add(item)
        try await library.testConnection(changed)
        require(keys.read() == before)
        require(try await library.refresh(importFiles:false).choice == first.choice)
        try await library.saveProfile(changed, replacing:first.choice.revision)
        let loaded = try await library.refresh(importFiles:false).choice!
        require(loaded == changed.choice && loaded.thinking)
        let input = ReadingInput([item])!
        do { try await library.interpret(input,revision:first.choice.revision); fatalError() } catch LocalIssue.stale {}
        try await library.interpret(input,revision:loaded.revision)
        await library.releaseCache()
        let stored = try await library.daily(item.day).readings[item.reportID]!
        require(stored.result.summary == "两件事")
        require(stored.result.evidence == "改写后的引文" && stored.result.emotions.first?.percent == 99 && stored.result.need?.score == 100)
        let off = try await library.draft(base:preset.base,model:preset.model,key:"",prompt:prompt,thinking:false,editing:loaded.revision)
        try await library.saveProfile(off, replacing:loaded.revision)
        require(try await library.refresh(importFiles:false).choice?.thinking == false)
        let usage = try await library.usage()
        require(usage.attempts == 2 && usage.probes == 1 && usage.tokens == 642)
        print("PASS: independent connection probe, key reuse, stale batch rejection, report passthrough after reload and usage")
    }

    static func inference(_ dir: URL) async throws {
        let keys = MemoryKey(), spy = ModelSpy(), key = SymmetricKey(size: .bits256)
        let folder = try LocalVault.folder(dir.appendingPathComponent("incoming", isDirectory: true))
        let library = LocalLibrary(keys: keys, open: { try LocalVault(url: dir.appendingPathComponent("ai.db"), key: key) },
                                   drop: { LocalDrop(folder: folder) }, call: { _, lines in ModelOutput(content: try await spy.call(lines!), tokens: 80) })
        let credential = try ModelCredential(base: "https://api.example.org/v1", model: "mock", key: "synthetic-key")
        let rev = credential.choice.revision
        func make(_ text: String) throws -> Entry { try Entry.make(app: "微信", title: "同事", body: text, source: .shortcut) }
        func snapshot() async throws -> DailyPage {
            _ = try await library.refresh(importFiles: true)
            return try await library.daily(InboxDay.number())
        }
        try await library.selfCheck()
        try await library.add(make("明天请确认评审时间。"))
        let input = ReadingInput(try await snapshot().entries)!
        do { try await library.interpret(input, revision: rev); fatalError() } catch LocalIssue.stale {}
        try await library.saveProfile(credential)
        require(try await snapshot().readings.isEmpty)
        require(await spy.requests.isEmpty)
        try await library.interpret(input, revision: rev)
        let old = try await snapshot().readings[input.group]!
        require(old.result.summary == answer.summary)
        try await library.add(make("下午也可以安排。"))
        let next = ReadingInput(try await snapshot().entries)!
        require(old.remaining(in: next) == 1)
        do { try await library.interpret(next, revision: rev); fatalError() } catch LocalIssue.network {}
        do { try await library.interpret(next, revision: rev); fatalError() } catch LocalIssue.noReply {}
        require(try await snapshot().readings[input.group] == old)
        let refresh = Task { try await library.interpret(next, revision: rev) }
        await spy.waitForRequest()
        try await library.add(make("我再确认一下地点。"))
        require(try await snapshot().readings[input.group] == old)
        await spy.finish(); try await refresh.value
        let latest = try await snapshot(), final = ReadingInput(latest.entries)!
        require(latest.readings[input.group]?.remaining(in: final) == 1)
        require(latest.readings.count == 1 && latest.readings[input.group] != old)
        let cancelled = Task { try await library.interpret(final, revision: rev) }
        await spy.waitForRequest(); await library.cancel(); await spy.finish()
        do { try await cancelled.value; fatalError() } catch {}
        require(try await snapshot().readings == latest.readings)
        let stale = Task { try await library.interpret(final, revision: rev) }
        await spy.waitForRequest(); try await library.deleteProfile(credential.choice.revision); await spy.finish()
        do { try await stale.value; fatalError() } catch {}
        require(try await snapshot().readings == latest.readings)
        require(keys.read() == nil)
        try await library.saveProfile(credential)
        let reinstall = LocalLibrary(keys: keys, open: { try LocalVault(url: dir.appendingPathComponent("fresh.db"), key: key) },
                                     drop: { LocalDrop(folder: folder) }, call: { _,_ in fatalError() })
        require(try await reinstall.refresh(importFiles: false).choice == nil)
        require(keys.read() == nil)
        try await library.clear()
        let wiped = try await snapshot()
        require(wiped.entries.isEmpty && wiped.readings.isEmpty)
        print("PASS: no implicit AI calls, failed updates preserve old reading, arrivals during refresh, late answer after key removal and erase")
    }
}

private actor BatchSpy {
    var calls: [[String]] = []
    var blocked: CheckedContinuation<Void, Never>?
    var blockNext = true
    var probes = 0
    func call(_ lines: [String]?) async throws -> ModelOutput {
        guard let lines else {
            probes += 1
            return ModelOutput(content:nil, tokens:17)
        }
        calls.append(lines)
        if blockNext {
            blockNext = false
            await withCheckedContinuation { blocked = $0 }
        }
        if calls.count == 2 { throw LocalIssue.network }
        return ModelOutput(content: answer.summary, tokens: 17)
    }
    func unblock() { blocked?.resume(); blocked = nil }
    func hold() { blockNext = true }
}

extension Test {
    @MainActor static func pageDeltas(_ dir: URL) throws {
        let path = dir.appendingPathComponent("delta.db"), key = SymmetricKey(size: .bits256)
        let db = try LocalVault(url: path, key: key), writer = try LocalVault(url: path, key: key)
        let today = InboxDay.number(), time = InboxDay.start(today).addingTimeInterval(600)
        let history = try (1...320).map { i in
            try Entry.make(app: "微信", title: i < 250 ? "分页会话" : "搜索样例\(i)", body: "确认评审时间 Alpha。",
                           source: .archive, date: time.addingTimeInterval(-86400 - Double(i)), id: "v1-delta-\(i)")
        }
        _ = try db.importArchive(history, digest: "synthetic")
        let pin = history[0]
        let first = try db.overview()
        let keyA = InboxCache.ThreadKey(thread: pin.thread, after: Position(history[59]))
        let older = try db.pages.thread(keyA) { try db.messages(thread: pin.thread, after: keyA.after) }
        require(older.count == 60 && older.first == history[60])
        _ = try db.pages.day(today - 1) { try db.daily(today - 1) }
        _ = try db.pages.day(today) { try db.daily(today) }
        try db.setWatch(pin.thread, enabled: true)
        let marked = try db.overview()
        require(marked.revision == first.revision && marked.watched.map(\.id) == [pin.thread])
        let otherApp = try Entry.make(app: "QQ", title: pin.sender, body: "今天收到的新消息。", source: .shortcut, date: time)
        let n = db.contentDecryptions
        try writer.add(otherApp)
        let second = try db.overview()
        require(second.scope.reset == first.scope.reset && second.scope.day(today) != first.scope.day(today))
        require(second.scope.day(today-1) == first.scope.day(today-1) && second.scope.thread(pin.thread) == first.scope.thread(pin.thread))
        require(second.scope.thread(otherApp.thread) != first.scope.thread(otherApp.thread))
        require(second.watched.map(\.first) == [pin] && db.contentDecryptions == n+1)
        require(db.pages.day(today - 1) { fatalError() }.entries == history)
        require(db.pages.day(today) { fatalError() }.entries == [otherApp])
        let result = Matches(epoch: first.scope.reset, watermark: first.watermark)
        let start = try db.search("alpha", after: nil, through: result.watermark)
        result.include(start.hits)
        require(start.hits.count == 256 && start.next != nil)
        let late = try Entry.make(app: "微信", title: pin.sender, body: "确认评审时间 Alpha。", source: .file, date: time.addingTimeInterval(-86400))
        try writer.add(late)
        let third = try db.overview()
        require(third.scope.day(today) == second.scope.day(today) && third.scope.day(today-1) != first.scope.day(today-1))
        require(third.watched.first?.first == late && third.watched.first?.count == 250)
        require(db.pages.thread(keyA) { fatalError() } == older)
        let end = try db.search("alpha", after: start.next, through: result.watermark)
        require(end.next == nil && end.hits.count == 64)
        result.include(end.hits)
        let baseline = db.contentDecryptions
        let unseen = try db.arrivals(after: first.watermark, through: third.watermark)
        require(unseen == [otherApp,late] && db.contentDecryptions - baseline <= 2)
        result.merge(unseen.filter { $0.contains("alpha") })
        require(result.visible.first?.first == late && result.visible.first?.count == 250 && result.total == 72)
        let offscreen = history.last!
        let toFront = try Entry.make(app: offscreen.app, title: offscreen.sender, body: "Alpha 需要尽快处理。", source: .shortcut, date: time)
        result.merge([toFront]); require(result.visible.first?.first == toFront && result.visible.first?.count == 2)
        result.merge([]); require(result.visible.count == 40)
        let input = ReadingInput([late])!
        try db.store(answer, for: input)
        let report = try db.overview()
        require(report.revision == third.revision && report.scope.day(today) == third.scope.day(today))
        require(report.scope.day(today-1) != third.scope.day(today-1) && report.scope.contentDay(today-1) == third.scope.contentDay(today-1))
        require(db.pages.day(today-1) { fatalError() }.readings[input.group]?.result == answer)
        try db.store(Reading.display("第二次解读"), for: input)
        let stored = try db.overview()
        require(stored.revision == third.revision && stored.reports == 1)
        require(db.pages.day(today-1) { fatalError() }.readings[input.group]?.result.summary == "第二次解读")
        try db.delete(late.id)
        let reset = try db.overview()
        require(reset.scope.reset != stored.scope.reset && reset.reports == 0)
        let reopened = try LocalVault(url: path, key: key)
        require(try reopened.overview().watched.map(\.first) == [pin])
        try reopened.setWatch(pin.thread, enabled: false)
        try reopened.setWatch(otherApp.thread, enabled: true)
        try reopened.delete(otherApp.id)
        require(try reopened.overview().watched.isEmpty)
        require(try Data(contentsOf: path).range(of: Data(pin.sender.utf8)) == nil)
        print("PASS: cross-connection delta, 1 arrival = 1 decode, independent dates, pinned threads, anchored pages, mid-search watermark, backdating, replacement and reset")
    }

    static func rollback(_ dir: URL) throws {
        let path = dir.appendingPathComponent("atomic.db"), key = SymmetricKey(size: .bits256)
        let row = try Entry.make(app: "微信", title: "测试分组", body: "确认评审时间。", source: .shortcut)
        let input = ReadingInput([row])!
        let next = try LocalVault(url: path, key: key)
        try next.add(row)
        try next.store(answer, for: input)
        let snap = try next.snapshot()
        // Abort after the answer has been replaced and the prior links removed.
        try next.execute("CREATE TRIGGER fail_write BEFORE INSERT ON basis BEGIN SELECT RAISE(ABORT,'test'); END")
        rejects { try next.store(Reading.display("不应写入"), for: input) }
        require(try next.snapshot().readings == snap.readings)
        var links = 0
        try next.execute("SELECT count(*) FROM basis WHERE eid=?", [.text(row.id)]) { links = Int(sqlite3_column_int($0, 0)) }
        require(try links == 1 && next.overview().reports == 1)
        try next.execute("DROP TRIGGER fail_write")
        try next.store(Reading.display("重新解读"), for: input)
        require(try next.snapshot().readings.count == 1 && next.snapshot().readings[input.group]?.result.summary == "重新解读")
        try next.delete(row.id); require(try next.snapshot().readings.isEmpty)
        try next.execute("PRAGMA foreign_key_check") { _ in fatalError() }
        print("PASS: forced SQL rollback after replacing answer and removing basis, same-input overwrite, no orphaned basis")
    }

    @MainActor static func batches(_ dir: URL) async throws {
        let keys = MemoryKey(), spy = BatchSpy(), key = SymmetricKey(size: .bits256)
        let folder = try LocalVault.folder(dir.appendingPathComponent("batch-drop", isDirectory: true))
        let library = LocalLibrary(keys: keys, open: { try LocalVault(url: dir.appendingPathComponent("batch.db"), key: key) },
                                   drop: { LocalDrop(folder: folder) }, call: { _, lines in try await spy.call(lines) })
        let base = "https://api.example.org/v1", hint = "请先概括需要回复的事情。"
        let credential = try ModelCredential(base: base, model: "mock", key: "fake-demo-key", prompt: hint)
        try await library.saveProfile(credential)
        let draft = try await library.draft(base: base, model: "mock2", key: "", prompt: hint, editing: credential.choice.revision)
        require(draft.choice.prompt == hint && draft.choice.revision != credential.choice.revision)
        require(String(decoding: try draft.request(lines: ["测试"]).httpBody!, as: UTF8.self).contains(hint))
        require(try draft.edited(base: "https://different.example.org/v1", model: "same", prompt: hint).choice.base == "https://different.example.org/v1")
        rejects { _ = try draft.edited(base: base, model: "test", prompt: String(repeating: "字", count: 2001)) }
        let today = InboxDay.number(), date = InboxDay.start(today)
        let entries = try (1...3).map { i in
            try Entry.make(app: "微信", title: "会话\(i)", body: "讨论\(i)评审时间。", source: .shortcut, date: date.addingTimeInterval(Double(i)))
        }
        for e in entries { try await library.add(e) }
        try await library.add(Entry.make(app: "微信", title: "昨天", body: "确认评审时间。", source: .shortcut, date: date.addingTimeInterval(-1)))
        try await library.setWatch(entries[0].thread, enabled: true)
        let rev = credential.choice.revision
        func run(_ mode: BatchMode, _ runner: BatchRunner) { runner.start(day: today, mode: mode, revision: rev) }
        func until(_ condition: () async -> Bool) async throws {
            for _ in 0..<3000 { if await condition() { return }; try await Task.sleep(for: .milliseconds(2)) }
            fatalError("queue wait timed out")
        }
        let runner = BatchRunner(library: library, changed: { _ in }, saved: { _ = try? await library.refresh(importFiles: false) })
        require(try await library.plan(today, mode: .pending(app: nil), revision: rev).count == 3)
        require(await spy.calls.isEmpty)
        run(.pending(app: nil), runner)
        try await until { await spy.blocked != nil }
        runner.pause(); await spy.unblock()
        try await until { runner.status.current == nil && runner.status.successes == 1 }
        require(await spy.calls == [[entries[0].body]])
        runner.resume(); try await until { !runner.status.running }
        let failures = Set(runner.status.failures.keys)
        require(failures == [entries[2].reportID] && runner.status.successes == 2 && runner.status.errors == 1)
        await library.releaseCache()
        require(try await library.daily(today).failed == failures)
        require(try await library.plan(today, mode: .pending(app: nil), revision: rev).map(\.group) == Array(failures))
        run(.single(entries[2].reportID), runner); try await until { !runner.status.running }
        require(runner.status.failures.isEmpty && runner.status.successes == 1)
        let old = try await library.daily(today).readings
        require(old.count == 3)
        require(try await library.daily(today).failed.isEmpty)
        require(try await library.plan(today, mode: .pending(app: nil), revision: rev).isEmpty)
        run(.single(entries[0].reportID), runner); try await until { !runner.status.running }
        let current = try await library.daily(today).readings
        require(current.count == 3 && current[entries[0].reportID] != old[entries[0].reportID] && current[entries[1].reportID] == old[entries[1].reportID])
        try await library.add(Entry.make(app: "微信", title: entries[1].title, body: "请再确认评审时间。", source: .file, date: date))
        require(try await library.plan(today, mode: .pending(app: nil), revision: rev).map(\.group) == [entries[1].reportID])
        await spy.hold(); run(.pending(app: nil), runner); try await until { await spy.blocked != nil }
        runner.stop(); await spy.unblock(); try await Task.sleep(for: .milliseconds(25))
        require(try await library.daily(today).readings == current)
        try await library.testConnection(draft)
        require(await spy.probes == 1)
        require(try await library.daily(today).readings == current)
        require(try await library.refresh(importFiles: false).choice == credential.choice)
        let stats = try await library.usage()
        require(stats.attempts == 7 && stats.successes == 5 && stats.probes == 1 && stats.tokens == 85 && stats.metered == 5)
        try await library.clear()
        require(try await library.usage().attempts == 0)
        print("PASS: one-tap pending groups, watch order, pause/resume, isolated error, single retry/regenerate, cancel late reply, prompt, connectivity probe, metered usage and wipe")
    }
}
