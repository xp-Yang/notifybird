import Foundation
import Darwin

// The shared shortcut consumes notification properties, not URL text. Bind the
// run to a one-time success callback AND a new, empty notification envelope.
struct InboxTrial: Codable, Equatable {
    static let shortcut = "知更鸟-聆听"
    let id: UUID
    let issued: Date
    var completed: Date?
    var interrupted = false
    func valid(at date: Date) -> Bool { (0..<300).contains(date.timeIntervalSince(issued)) }

    struct Reply: Equatable {
        let id: UUID
        let success: Bool
        init?(_ url: URL) {
            guard url.scheme == "notifybird-inbox", let host = url.host,
                  ["done", "cancel", "error"].contains(host), url.pathComponents.count == 2,
                  let id = UUID(uuidString: url.lastPathComponent) else { return nil }
            self.id = id
            success = host == "done"
        }
    }
    var runURL: URL {
        var url = URLComponents(string: "shortcuts://x-callback-url/run-shortcut")!
        url.queryItems = [URLQueryItem(name: "name", value: Self.shortcut),
                          URLQueryItem(name: "x-success", value: "notifybird-inbox://done/\(id)"),
                          URLQueryItem(name: "x-cancel", value: "notifybird-inbox://cancel/\(id)"),
                          URLQueryItem(name: "x-error", value: "notifybird-inbox://error/\(id)")]
        return url.url!
    }
}

struct IntakeLog: Equatable, Codable {
    var day: Int?
    var files = 0, actions = 0
    var processed: Int { files + actions }
    var probe: ProbeResult?
    // Older logs have neither field. Counts and previously collected messages
    // cannot attest to the new shortcut's access to the renamed folder.
    var pendingTrial: InboxTrial?
    var verifiedAt: Date?

    mutating func prune(_ now: Date) {
        if pendingTrial?.valid(at: now) == false { pendingTrial = nil }
        let today = InboxDay.number(now)
        if day != today { files = 0; actions = 0; day = today }
        // Only anonymous diagnostics have a fixed lifetime. This never
        // touches a notification, a saved reading or a retention preference.
        let cutoff = InboxDay.start(today - 29)
        if let probe, probe.date < cutoff { self.probe = nil }
    }
    mutating func accept(_ source: EntrySource, at date: Date) {
        prune(date)
        switch source {
        case .archive: return
        case .file: files += 1
        case .shortcut: actions += 1
        }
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
    case incomplete, invalidText, noNotification, invalidJSON, template, oversized, expired, future, conflict, storage, cleanup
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
        case .template: return "请替换占位符，使用模板时勿重复加结束标记"
        case .oversized: return "文件超过 140 KB，或字段超出长度限制"
        case .expired: return "通知超出所选保留期限，文件仍在 notify-bird-inbox。可在设置中延长保留期限后重试。"
        case .future: return "时间异常，请检查设备时钟"
        case .conflict: return "事件标识重复但内容不同，原记录未覆盖。请检查来源的事件编号。"
        case .storage: return "读写失败，请检查权限、解锁状态和剩余空间"
        case .cleanup: return "已入库或去重，暂存文件未能移除"
        }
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
    static let folderName = "notify-bird-inbox"
    static var directory: URL { URL.documentsDirectory.appendingPathComponent(folderName, isDirectory: true) }
    static func open(documents: URL = .documentsDirectory) throws -> LocalDrop {
        let target = documents.appendingPathComponent(folderName, isDirectory: true)
        let legacy = documents.appendingPathComponent("待导入", isDirectory: true)
        let fm = FileManager.default
        // Rename in place on upgrade; never merge, overwrite, or follow a link.
        if !fm.fileExists(atPath: target.path),
           (try? fm.attributesOfItem(atPath: legacy.path)[.type] as? FileAttributeType) == .typeDirectory {
            try fm.moveItem(at: legacy, to: target)
        }
        return LocalDrop(folder: try LocalVault.folder(target))
    }
    struct Problem: Equatable, Identifiable {
        let name: String
        let reason: DropError
        let fingerprint: String?
        var id: String { name }
        var removable: Bool {
            fingerprint != nil && ![.storage, .cleanup, .conflict].contains(reason)
        }
    }
    struct Outcome {
        var imported = 0, duplicate = 0, probes = 0
        var problems = [Problem]()
        var failed: Int { problems.count }
        var total: Int { imported + duplicate + failed + probes }
        var waitingForTrial = false
        var completedSetup = false // One scan only; never replay a stored receipt.
        var retryable: Bool { waitingForTrial || problems.contains { $0.reason.retryable } }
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
            do {
                let decoded = try decode(target, now: now)
                if let vault, try !vault.retention().includes(decoded.item.day, today: InboxDay.number(now)) {
                    throw DropError.expired
                }
                throw LocalIssue.stale
            }
            catch let issue as DropError { guard issue == problem.reason else { throw LocalIssue.stale } }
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
        let nameID = "file-" + url.lastPathComponent.digest
        let probe = DropProbe.identify(url.lastPathComponent, data)
        let id = probe == nil ? vault?.textID(nameID: nameID, date: date, bytes: data) : nil
        let item: Entry
        do {
            let content = framed.dropLast(footer.count)
            if senderFormat {
                item = try Self.senderEntry(content, date: date, id: id ?? nameID)
            } else {
                item = try Self.templateEntry(content, name: url.lastPathComponent, tag: tag, footer: footer, date: date, id: id ?? nameID)
            }
        } catch LocalIssue.tooLarge { throw DropError.oversized }
          catch is LocalIssue { throw DropError.invalidText }
        return Decoded(item: item, bytes: data, probe: probe)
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
    private static func templateEntry(_ content: Substring, name: String, tag: String, footer: String, date: Date, id: String) throws -> Entry {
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
                    let inserted = try vault.add(item, at: now, probe: probe)
                    do {
                        guard fingerprint(target) == stamp, try read(target) == decoded.bytes else { throw DropError.cleanup }
                        try FileManager.default.removeItem(at: target)
                    } catch { throw DropError.cleanup }
                    if probe != nil { result.probes += 1 }
                    else if inserted { result.imported += 1 }
                    else { result.duplicate += 1 }
                }
            } catch {
                let reason: DropError
                switch error {
                case let drop as DropError: reason = drop
                case LocalIssue.conflict: reason = .conflict
                default: reason = .storage
                }
                result.problems.append(Problem(name: url.lastPathComponent, reason: reason, fingerprint: stamp))
            }
        }
        return result
    }
    func beginTrial(in vault: LocalVault, now: Date = .now) throws -> InboxTrial {
        let request = InboxTrial(id: UUID(), issued: now)
        return try vault.transaction {
            var log = try vault.intake()
            log.pendingTrial = request
            try vault.save(log)
            return request
        }
    }

    // Without a notification, the shared action can only supply four empty
    // fields followed by '#'. Never infer success from an arbitrary TXT file,
    // an ordinary delivery, a callback alone or an existing empty envelope.
    private func isTrialOutput(_ url: URL, for request: InboxTrial, at now: Date) -> Bool {
        guard url.lastPathComponent.matches(#"^notify-bird---[0-9]{13}\.txt$"#),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let created = attrs[.creationDate] as? Date, let modified = attrs[.modificationDate] as? Date,
              created >= request.issued, modified >= request.issued,
              max(created, modified) <= (request.completed ?? now),
              (attrs[.size] as? NSNumber)?.intValue == 5 else { return false }
        return (try? read(url)) == Data("\n\n\n\n#".utf8)
    }

    private func consume(_ url: URL, request: InboxTrial, in vault: LocalVault, at now: Date) throws -> Bool {
        guard let stamp = fingerprint(url) else { return false }
        return try coordinate(url) { target in
            guard target.lastPathComponent == url.lastPathComponent,
                  fingerprint(target) == stamp, isTrialOutput(target, for: request, at: now) else { return false }
            return try vault.transaction {
                var log = try vault.intake()
                guard log.pendingTrial == request, request.valid(at: now), request.completed != nil,
                      !request.interrupted, fingerprint(target) == stamp else { return false }
                log.pendingTrial = nil
                log.verifiedAt = now
                try vault.save(log)
                // A cleanup failure rolls back the receipt. Never recursively delete.
                guard unlink(target.path) == 0 else { throw DropError.cleanup }
                return true
            }
        }
    }

    func collect(into vault: LocalVault, now: Date = .now) throws -> Outcome {
        var urls = try candidates()
        let log = try vault.intake()
        var waiting = false, completedSetup = false
        if let request = log.pendingTrial, request.valid(at: now), !request.interrupted {
            let trials = urls.filter { isTrialOutput($0, for: request, at: now) }
            if trials.count == 1, let file = trials.first {
                // The file and callback can arrive in either order.
                if request.completed != nil {
                    let consumed = try consume(file, request: request, in: vault, at: now)
                    waiting = !consumed
                    completedSetup = consumed && log.verifiedAt == nil
                }
                urls.removeAll { $0 == file }
            } else {
                waiting = request.completed != nil && trials.isEmpty
            }
        }
        var result = try collect(urls, into: vault, now: now)
        result.waitingForTrial = waiting
        result.completedSetup = completedSetup
        return result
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
