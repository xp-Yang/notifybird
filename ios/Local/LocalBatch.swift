import Foundation
import SQLite3

struct ModelOutput {
    let content: String?
    let tokens: Int?

    // Only unwrap the Chat Completions transport. A probe never reads an
    // interpretation, and reasoning_content is never used as a final reply.
    static func response(_ data: Data) throws -> Self {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]], let first = choices.first else { throw LocalIssue.model }
        let message = first["message"] as? [String: Any]
        let usage = json["usage"] as? [String: Any]
        let tokens = (usage?["total_tokens"] as? Int).flatMap { (0...100_000_000).contains($0) ? $0 : nil }
        return Self(content: message?["content"] as? String, tokens: tokens)
    }
}
struct UsageSummary {
    var attempts = 0, successes = 0, probes = 0, tokens = 0, metered = 0
    var last: Date?
}
extension LocalVault {
    // Aggregate by Beijing day. No per-request rows, addresses, prompts or text.
    func beginCall(_ day: Int, probe: Bool) throws {
        try transaction {
            try execute("DELETE FROM usage_log WHERE day<?", [.integer(day - 29)])
            try execute("""
                INSERT INTO usage_log VALUES(?,1,0,?,0,0,?) ON CONFLICT(day) DO UPDATE SET
                    attempts=attempts+1,probes=probes+excluded.probes,last=excluded.last
                """, [.integer(day), .integer(probe ? 1 : 0), .real(Date.now.timeIntervalSinceReferenceDate)])
        }
    }
    func finishCall(_ day: Int, tokens: Int?) throws {
        try execute("UPDATE usage_log SET successes=successes+1,tokens=tokens+?,metered=metered+? WHERE day=?",
                    [.integer(tokens ?? 0), .integer(tokens == nil ? 0 : 1), .integer(day)])
    }
    func usage(today: Int = InboxDay.number()) throws -> UsageSummary {
        var result = UsageSummary()
        try execute("""
            SELECT sum(attempts),sum(successes),sum(probes),sum(tokens),sum(metered),max(last)
            FROM usage_log WHERE day BETWEEN ? AND ?
            """, [.integer(today - 29), .integer(today)]) { row in
            result.attempts = Int(sqlite3_column_int64(row,0)); result.successes = Int(sqlite3_column_int64(row,1))
            result.probes = Int(sqlite3_column_int64(row,2)); result.tokens = Int(sqlite3_column_int64(row,3))
            result.metered = Int(sqlite3_column_int64(row,4))
            if result.attempts > 0 { result.last = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(row,5)) }
        }
        return result
    }
}

enum BatchMode {
    case pending(app: String?), single(String)
}

extension DailyPage {
    func plan(_ mode: BatchMode, watched: Set<String>) throws -> [ReadingInput] {
        var priority = [ReadingInput](), others = [ReadingInput]()
        for group in Conversation.grouped(entries) {
            try Task.checkCancellation()
            let key = group.first.reportID, saved = readings[key]
            switch mode {
            case .pending(let app):
                if let app, app != group.first.app { continue }
            case .single(let target):
                if target != key { continue }
            }
            guard let input = ReadingInput(group.entries) else { continue }
            if case .pending = mode, let saved, (saved.remaining(in: input) ?? 0) == 0 { continue }
            if watched.contains(group.id) { priority.append(input) } else { others.append(input) }
        }
        return priority + others
    }
}

struct BatchStatus {
    var day: Int?
    var running = false, paused = false
    var current: String?
    var successes = 0, errors = 0
    var note: String?
    var failures: [String: String] = [:]
}

// One serial queue for the entire app, independent of the visible tab. The
// plan freezes inputs once, including the model revision, before dispatch.
@MainActor final class BatchRunner {
    private let library: LocalLibrary
    private let changed: (BatchStatus) -> Void
    private let saved: () async -> Void
    private(set) var status = BatchStatus() { didSet { changed(status) } }
    private var ticket = UUID()
    private var task: Task<Void, Never>?
    private var waiting: CheckedContinuation<Void, Never>?
    init(library: LocalLibrary, changed: @escaping (BatchStatus) -> Void, saved: @escaping () async -> Void) {
        self.library = library; self.changed = changed; self.saved = saved
    }
    func start(day: Int, mode: BatchMode, revision: String) {
        guard !status.running else { return }
        let id = UUID(); ticket = id
        status = BatchStatus(day: day, running: true, failures: status.failures)
        task = Task {
            defer {
                if ticket == id { status.running = false; status.paused = false; status.current = nil; task = nil }
            }
            do {
                let plan = try await library.plan(day, mode: mode, revision: revision)
                guard ticket == id else { return }
                if plan.isEmpty { status.note = "暂无新消息"; return }
                for input in plan {
                    while status.paused && ticket == id { await withCheckedContinuation { waiting = $0 } }
                    guard ticket == id, !Task.isCancelled else { return }
                    status.current = input.group
                    do {
                        try await library.interpret(input, revision: revision)
                        guard ticket == id else { return }
                        status.successes += 1; status.failures[input.group] = nil
                        await saved()
                    } catch {
                        guard ticket == id, !Task.isCancelled else { return }
                        let issue = error as? LocalIssue ?? .storage
                        status.failures[input.group] = issue.localizedDescription; status.errors += 1
                        if issue == .stale || issue == .locked || issue == .storage { throw issue }
                    }
                    guard ticket == id else { return }
                    status.current = nil
                }
                status.note = "已完成 \(status.successes) 组" + (status.errors > 0 ? "，失败 \(status.errors) 组" : "")
            } catch {
                if ticket == id { status.note = (error as? LocalIssue ?? .storage).localizedDescription }
            }
        }
    }
    func pause() { if status.running { status.paused = true } }
    func resume() { status.paused = false; waiting?.resume(); waiting = nil }
    func stop(reset: Bool = false) {
        ticket = UUID(); task?.cancel(); task = nil; waiting?.resume(); waiting = nil
        if reset { status = BatchStatus() }
        else if status.running {
            status.running = false; status.paused = false; status.current = nil
            status.note = "已取消，已完成的解读仍然保留。"
        }
    }
}
