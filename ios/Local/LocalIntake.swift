import Foundation
import Darwin

enum SetupSample {
    static let app = "知更鸟配置测试"
    static let title = "验证文件通道"
    static func input(_ token: String) -> String { "\(app)\n\(title)\n\(token)" }
    static func random() -> String { String((0..<12).map { _ in "ABCDEFGHJKLMNPQRSTUVWXYZ".randomElement()! }) }
}

// Only aggregate activity and random trial markers are persisted. Never record
// file paths, notification contents or application names in diagnostic history.
struct IntakeLog: Equatable, Codable {
    struct Receipt: Codable, Equatable {
        let date: Date
        let imported, duplicate, failed: Int
    }
    var day: Int?
    var files = 0, actions = 0
    var lastFile: Date?
    var lastAction: Date?
    var lastCheck: Date?
    var latestBatch: Receipt?
    var setupToken: String?
    var setupStarted: Date?
    var setupVerified: Date?
    var trial: CaptureTrial?
    var probe: ProbeResult?

    mutating func prune(_ now: Date) {
        let today = InboxDay.number(now)
        if day != today { files = 0; actions = 0; day = today }
        // Only anonymous diagnostics have a fixed lifetime. This never
        // touches a notification, a saved reading or a retention preference.
        let cutoff = InboxDay.start(today - 29)
        if let lastFile, lastFile < cutoff { self.lastFile = nil }
        if let lastAction, lastAction < cutoff { self.lastAction = nil }
        if let lastCheck, lastCheck < cutoff { self.lastCheck = nil }
        if let latestBatch, latestBatch.date < cutoff { self.latestBatch = nil }
        if let probe, probe.date < cutoff { self.probe = nil }
        if let setupStarted, now.timeIntervalSince(setupStarted) > 3600 {
            self.setupStarted = nil; setupToken = nil
        }
        if let setupVerified, setupVerified < cutoff { self.setupVerified = nil }
        if let trial, trial.start < cutoff { self.trial = nil }
    }
    mutating func accept(_ source: EntrySource, at date: Date) {
        prune(date)
        switch source {
        case .manual, .archive: break
        case .file: files += 1; lastFile = date
        case .shortcut: actions += 1; lastAction = date
        }
    }
}

// End-to-end checks count messages users can actually find in the inbox. A
// manual paste or built-in synthetic probe is not proof of automatic receipt.
struct CaptureTrial: Equatable, Codable {
    let start: Date
    let token: String
    let goal: Int
    init(goal: Int, start: Date = .now) {
        self.start = start
        self.goal = [3, 10, 100].contains(goal) ? goal : 3
        token = String((0..<5).map { _ in "ABCDEFGHJKLMNPQRSTUVWXYZ".randomElement()! })
    }
    var prefix: String { "知更鸟验收-\(token)-" }
    func text(_ index: Int) -> String { prefix + String(index) }
    struct Progress {
        var unique = Set<Int>()
        var files = 0, direct = 0
        var duplicates: Int { files + direct - unique.count }
    }
    func count(_ entries: [Entry]) -> Progress {
        var result = Progress()
        for e in entries { include(e, in: &result) }
        return result
    }
    func include(_ e: Entry, in result: inout Progress) {
        guard e.source.automatic, !e.hidden, e.date >= start.addingTimeInterval(-1) else { return }
        let body = e.body.trimmed
        guard let range = body.range(of: prefix, options: .backwards) else { return }
        let leading = body[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        guard leading.isEmpty || leading.hasSuffix(":") || leading.hasSuffix("：") else { return }
        let number = String(body[range.upperBound...])
        guard let i = Int(number), (1...goal).contains(i), number == String(i) else { return }
        result.unique.insert(i)
        if e.source == .file { result.files += 1 } else { result.direct += 1 }
    }
}

// A file probe tests parsing, a real encrypted INSERT + read-back, then removal
// within ONE transaction. The only lasting result is its separate test counter.
struct DropProbe {
    let batch: UUID
    let index, total: Int
    var name: String { "知更鸟-自检-\(batch.uuidString)-\(index)-\(total).txt" }
    var body: String { "文件样本 \(index)/\(total)" }
    var data: Data { Data("知更鸟自检\n本机读写\n\(body)\n#知更鸟结束".utf8) }
    func matches(_ e: Entry) -> Bool {
        e.source == .file && e.id == "file-" + name.digest && e.app == "知更鸟自检" && e.title == "本机读写" && e.body == body
    }
    static func identify(_ name: String, _ data: Data) -> Self? {
        guard name.hasPrefix("知更鸟-自检-"), name.hasSuffix(".txt") else { return nil }
        let tail = name.dropFirst("知更鸟-自检-".count).dropLast(4)
        let numbers = tail.dropFirst(36).split(separator: "-")
        guard let id = UUID(uuidString: String(tail.prefix(36))), numbers.count == 2,
              let i = Int(numbers[0]), let n = Int(numbers[1]), [1, 3, 10, 100].contains(n), (1...n).contains(i) else { return nil }
        let sample = Self(batch: id, index: i, total: n)
        return name == sample.name && sample.data == data ? sample : nil
    }
}
struct ProbeResult: Codable, Equatable {
    let date: Date
    let batch: UUID
    let total: Int
    var indices = Set<Int>()
    init(_ sample: DropProbe, date: Date) {
        self.batch = sample.batch; self.total = sample.total; self.date = date
    }
}

enum DropError: Error, Equatable {
    case incomplete, invalidText, noNotification, invalidJSON, expiredTest, template, oversized, expired, future, conflict, ambiguousDeletion, storage, cleanup
    var retryable: Bool {
        switch self {
        case .incomplete, .invalidJSON, .invalidText, .storage, .cleanup: return true
        default: return false
        }
    }
    var reason: String {
        switch self {
        case .incomplete: return "文件未写完或末行标记不匹配。notify-bird- 文件末行是 #，知更鸟- 文件末行是 #知更鸟结束。"
        case .noNotification: return "没有收到通知正文。若点了播放键，改用真实通知触发；若由通知触发，检查正文变量是否能提供文本。"
        case .invalidText: return "请检查 UTF-8 编码、应用名和正文"
        case .invalidJSON: return "JSON 格式或事件字段不符合 v1 规范"
        case .expiredTest: return "旧的测试文字已过期，可删除后重新测试"
        case .template: return "请替换占位符，使用模板时勿重复加结束标记"
        case .oversized: return "文件超过 140 KB，或字段超出长度限制"
        case .expired: return "通知超出所选保留期限，文件仍在待导入目录。可在设置中延长保留期限后重试。"
        case .future: return "时间异常，请检查设备时钟"
        case .conflict: return "事件标识重复但内容不同，原记录未覆盖。请检查来源的事件编号。"
        case .ambiguousDeletion: return "已删除过同名消息。确认这是新通知后，请保留文件名前缀，换用新的文件名再检查。"
        case .storage: return "读写失败，请检查权限、解锁状态和剩余空间"
        case .cleanup: return "已入库或去重，暂存文件未能移除"
        }
    }
}

// The first field of every text format is always supplied
// by the trigger (or explicitly set by the owner of a single-app automation).
struct CaptureText {
    var dynamic = true
    var separate = true
    var fixed = ""
    var valid: Bool {
        dynamic || (!fixed.trimmed.isEmpty && !["[应用名称]", "[App]"].contains(fixed.trimmed) && fixed.unicodeScalars.count <= 128 && !fixed.contains(where: \.isNewline))
    }
    var senderTemplate: String {
        (dynamic ? "[App]" : fixed.trimmed) + "\n[标题]\n[发件人]\n[正文]\n#"
    }
    func template(manual: Bool) -> String {
        let app = dynamic ? "[应用名称]" : fixed.trimmed
        let fields = separate ? "[通知标题]\n[通知正文]" : "[通知文本]"
        return app + "\n" + fields + (manual ? "\n#知更鸟结束" : "")
    }
}

struct LocalDrop {
    // Only accept explicitly configured on-device automations. The filename
    // and the final line must agree; a text file is never a wildcard input.
    static let senderTag = "notify-bird"
    static func tag(for name: String, additional: String? = Bundle.main.object(forInfoDictionaryKey: "AdditionalDropTag") as? String) -> String? {
        if name.hasPrefix(senderTag + "-") { return senderTag }
        for tag in ["知更鸟", additional ?? ""] where !tag.isEmpty && name.hasPrefix(tag + "-") { return tag }
        return nil
    }
    let folder: URL
    static var directory: URL { URL.documentsDirectory.appendingPathComponent("待导入", isDirectory: true) }
    static func open() throws -> LocalDrop { LocalDrop(folder: try LocalVault.folder(directory)) }
    struct Problem: Equatable, Identifiable {
        let name: String
        let reason: DropError
        let fingerprint: String?
        var id: String { name }
        var removable: Bool {
            fingerprint != nil && ![.storage, .cleanup, .ambiguousDeletion, .conflict].contains(reason)
        }
    }
    struct Outcome {
        var imported = 0, duplicate = 0, probes = 0
        var problems = [Problem]()
        var failed: Int { problems.count }
        var total: Int { imported + duplicate + failed + probes }
        var retryable: Bool { problems.contains { $0.reason.retryable } }
        func receipt(at date: Date) -> IntakeLog.Receipt {
            .init(date: date, imported: imported, duplicate: duplicate, failed: failed)
        }
    }
    private func candidates() throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw LocalIssue.storage }
        let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
        return urls.filter { url in
            let name = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension.lowercased()
            guard let tag = Self.tag(for: name),
                  tag == Self.senderTag ? (ext == "txt" && name.count > tag.count + 1) : ["txt", "json"].contains(ext),
                  let values = try? url.resourceValues(forKeys: keys) else { return false }
            return values.isRegularFile == true && values.isSymbolicLink != true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    func hasCandidates() throws -> Bool { try !candidates().isEmpty }
    func purge() throws { for url in try candidates() { try FileManager.default.removeItem(at: url) } }
    // Only used to ensure a destructive confirmation is still about the same file.
    // The fingerprint and name stay in memory, and are not a persistent log.
    private func fingerprint(_ url: URL) -> String? {
        guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
              values[.type] as? FileAttributeType == .typeRegular,
              let inode = values[.systemFileNumber] as? NSNumber,
              let size = values[.size] as? NSNumber,
              let date = values[.modificationDate] as? Date else { return nil }
        return "\(inode):\(size):\(date.timeIntervalSinceReferenceDate)"
    }
    private func coordinate<T>(_ url: URL, _ work: (URL) throws -> T) throws -> T {
        var error: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &error) { target in
            result = Result { try work(target) }
        }
        guard let result else { throw DropError.storage }
        return try result.get()
    }
    func remove(_ problem: Problem, now: Date = .now, vault: LocalVault? = nil) throws {
        guard problem.removable,
              let url = try candidates().first(where: { $0.lastPathComponent == problem.name }) else { throw LocalIssue.stale }
        try coordinate(url) { target in
            guard fingerprint(target) == problem.fingerprint else { throw LocalIssue.stale }
            // If the writer has finished or the reason changed, refuse the old confirmation.
            if problem.reason != .expiredTest {
                do {
                    let decoded = try decode(target, now: now)
                    if let vault, try !vault.retention().includes(decoded.item.day, today: InboxDay.number(now)) {
                        throw DropError.expired
                    }
                    throw LocalIssue.stale
                }
                catch let issue as DropError { guard issue == problem.reason else { throw LocalIssue.stale } }
            }
            guard fingerprint(target) == problem.fingerprint else { throw LocalIssue.stale }
            try FileManager.default.removeItem(at: target)
        }
    }
    func selfCheck(into vault: LocalVault, count: Int = 1) throws {
        guard [1, 3, 10, 100].contains(count) else { throw LocalIssue.invalid }
        let batch = UUID()
        var files: [URL] = []
        for index in 1...count {
            let probe = DropProbe(batch: batch, index: index, total: count)
            let url = folder.appendingPathComponent(probe.name)
            try probe.data.write(to: url, options: .withoutOverwriting)
            files.append(url)
        }
        let report = try collect(files, into: vault, now: .now)
        guard report.probes == count, report.failed == 0 else { throw LocalIssue.storage }
    }
    private func read(_ url: URL) throws -> Data {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw DropError.storage }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw DropError.storage }
        let bytes = try handle.read(upToCount: 140_001) ?? Data()
        guard bytes.count <= 140_000 else { throw DropError.oversized }
        return bytes
    }
    private struct Decoded {
        let item: Entry
        let bytes: Data
        var probe: DropProbe?
        var filenameID: String?
    }
    private func decode(_ url: URL, now: Date, vault: LocalVault? = nil) throws -> Decoded {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey, .isRegularFileKey]
        let values = try url.resourceValues(forKeys: keys)
        guard values.isSymbolicLink != true, values.isRegularFile == true,
              let size = values.fileSize, let date = values.contentModificationDate else { throw DropError.storage }
        guard size > 0 else { throw DropError.incomplete }
        guard size <= 140_000 else { throw DropError.oversized }
        guard date <= now.addingTimeInterval(60) else { throw DropError.future }
        let data = try read(url)
        guard data.count == size else { throw DropError.incomplete }
        if url.pathExtension.lowercased() == "json" {
            guard let event = try? LocalEvent.decode(data) else { throw DropError.invalidJSON }
            guard event.schema == 1, event.time_ms > 0 else { throw DropError.invalidJSON }
            let time = Date(timeIntervalSince1970: Double(event.time_ms) / 1000)
            guard time <= now.addingTimeInterval(60) else { throw DropError.future }
            guard let item = try? event.entry(source: .file, now: now) else { throw DropError.invalidJSON }
            return Decoded(item: item, bytes: data)
        }
        guard let string = String(data: data, encoding: .utf8) else { throw DropError.invalidText }
        guard let tag = Self.tag(for: url.lastPathComponent) else { throw DropError.invalidText }
        let senderFormat = tag == Self.senderTag
        let footer = senderFormat ? "\n#" : "\n#\(tag)结束"
        let text = string.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let normalized = text.hasPrefix("\u{feff}") ? String(text.dropFirst()) : text
        guard !normalized.hasPrefix("\n") else { throw DropError.invalidText }
        let framed = normalized.trimmingCharacters(in: .newlines)
        guard framed.hasSuffix(footer) else { throw DropError.incomplete }
        let oldID = "file-" + url.lastPathComponent.digest
        let probe = DropProbe.identify(url.lastPathComponent, data)
        let id = probe == nil ? vault?.textID(nameID: oldID, date: date, bytes: data) : nil
        let item: Entry
        do {
            let content = framed.dropLast(footer.count)
            if senderFormat {
                item = try Self.senderEntry(content, date: date, id: id ?? oldID)
            } else {
                item = try Self.legacyEntry(content, name: url.lastPathComponent, tag: tag, footer: footer, date: date, id: id ?? oldID)
            }
        } catch LocalIssue.tooLarge { throw DropError.oversized }
          catch is LocalIssue { throw DropError.invalidText }
        return Decoded(item: item, bytes: data, probe: probe, filenameID: id == nil ? nil : oldID)
    }

    // The filename identifies the format only. App/sender can contain hyphens,
    // and Shortcuts may sanitize or auto-number the file. Never split its name.
    private static func senderEntry(_ content: Substring, date: Date, id: String) throws -> Entry {
        let fields = content.split(separator: "\n", maxSplits: 3, omittingEmptySubsequences: false)
        guard fields.count == 4 else { throw DropError.invalidText }
        let app = String(fields[0]).trimmed, title = String(fields[1]).trimmed
        let sender = String(fields[2]).trimmed, body = String(fields[3]).trimmed
        guard !app.isEmpty else { throw DropError.invalidText }
        guard !body.isEmpty else { throw DropError.noNotification }
        guard !["[App]", "[应用名称]"].contains(app), !["[标题]", "[通知标题]"].contains(title),
              sender != "[发件人]", !["[正文]", "[通知正文]", "[通知文本]"].contains(body) else { throw DropError.template }
        return try Entry.make(app: app, title: title, body: body, sender: sender, source: .file, date: date, id: id)
    }
    private static func legacyEntry(_ content: Substring, name: String, tag: String, footer: String, date: Date, id: String) throws -> Entry {
        let pair = content.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        guard pair.count == 2 else { throw DropError.invalidText }
        let app = String(pair[0]).trimmed, payload = String(pair[1])
        let notice = payload.trimmed
        guard !app.isEmpty else { throw DropError.invalidText }
        guard !notice.isEmpty else { throw DropError.noNotification }
        guard !notice.hasSuffix(footer) else { throw DropError.template }
        let fields = payload.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        guard app != "[应用名称]", notice != "[通知文本]", notice != "[通知正文]",
              fields.first.map({ String($0).trimmed }) != "[通知标题]",
              fields.last.map({ String($0).trimmed }) != "[通知正文]",
              name.lowercased() != tag.lowercased() + "-uuid.txt" else { throw DropError.template }
        return try Entry.parse(app: app, notification: payload, source: .file, date: date, id: id)
    }
    private func collect(_ urls: [URL], into vault: LocalVault, now: Date) throws -> Outcome {
        var result = Outcome()
        for url in urls {
            let stamp = fingerprint(url)
            do {
                try coordinate(url) { target in
                    let decoded = try decode(target, now: now, vault: vault)
                    let item = decoded.item, probe = decoded.probe
                    guard stamp != nil, fingerprint(target) == stamp else { throw DropError.incomplete }
                    let inserted = try vault.add(item, at: now, probe: probe, filenameID: decoded.filenameID)
                    do {
                        guard fingerprint(target) == stamp, try read(target) == decoded.bytes else { throw DropError.cleanup }
                        try FileManager.default.removeItem(at: target)
                    } catch { throw DropError.cleanup }
                    if probe != nil || item.app == SetupSample.app && item.title == SetupSample.title { result.probes += 1 }
                    else if inserted { result.imported += 1 }
                    else { result.duplicate += 1 }
                }
            } catch {
                let reason: DropError
                switch error {
                case let drop as DropError: reason = drop
                case LocalIssue.conflict: reason = .conflict
                case LocalIssue.stale: reason = .expiredTest
                default: reason = .storage
                }
                result.problems.append(Problem(name: url.lastPathComponent, reason: reason, fingerprint: stamp))
            }
        }
        try vault.scanned(result, now: now)
        return result
    }
    func collect(into vault: LocalVault, now: Date = .now) throws -> Outcome {
        try collect(candidates(), into: vault, now: now)
    }
}

// Retry transient writes only while active. Ordinary edits/failed scans never
// reset a running budget. A later foreground activation or manual scan can retry.
struct IntakeRetry {
    static let delays = [1, 3, 10]
    private(set) var attempt = 0
    mutating func next(needed: Bool) -> Int? {
        guard needed else { attempt = 0; return nil }
        guard attempt < Self.delays.count else { return nil }
        defer { attempt += 1 }
        return Self.delays[attempt]
    }
}
