import Foundation
import SQLite3

struct Position: Hashable {
    let stamp: Double
    let id: String
    init(_ entry: Entry) { stamp = entry.date.timeIntervalSinceReferenceDate; id = entry.id }
    var bindings: [SQLValue] { [.real(stamp), .text(id)] }
}
struct GroupPreview: Identifiable {
    let first: Entry
    var count: Int
    var id: String { first.thread }
}
struct Overview {
    var revision = UUID() // inbox rows only, not saved readings or diagnostics
    var scope = PageScope()
    var watched: [GroupPreview] = []
    var watermark = 0
    var retention: Retention = .forever
    var intake = IntakeLog()
    var progress = CaptureTrial.Progress()
    var total = 0, threads = 0, apps = 0, reports = 0, versionCount = 0
    var earliest: Int?
    var latest: Entry?
    var groups: [GroupPreview] = []
}
// Only one successful reading per group and Beijing day.
struct DailyPage {
    var entries: [Entry] = []
    var readings: [String: SavedReading] = [:]
    var failed: Set<String> = []
}
struct SourceSummary {
    struct Source { let count: Int; let date: Date }
    var apps: [String: Source] = [:]
    var overview = ""
}
struct ReportPreview: Identifiable {
    let report: SavedReading
    let first: Entry
    let count: Int
    let sequence: Int
    var id: String { report.group }
}
struct SearchBatch {
    var next: Position?
    var hits: [Entry] = []
}

extension LocalVault {
    // Includes only one original per visible conversation. Summary counters and
    // the earliest day are independent of the number of loaded pages.
    func overview(today: Int = InboxDay.number()) throws -> Overview {
        try transaction {
            var page = Overview()
            page.retention = try retention()
            try expire(page.retention, today: today)
            var log = try intake()
            let prior = log
            log.prune(today == InboxDay.number() ? .now : InboxDay.start(today))
            if log != prior { try save(log) }
            // A scan updates its diagnostic timestamp, not content. Only skip
            // page queries if neither local mutations nor another connection
            // changed the data, and the active trial has not changed.
            var generation: Int64 = -1, external: Int64 = -1, total = 0
            try execute("SELECT generation,messages FROM totals WHERE n=1") {
                generation = sqlite3_column_int64($0, 0); total = Int(sqlite3_column_int64($0, 1))
            }
            try execute("PRAGMA data_version") { external = sqlite3_column_int64($0, 0) }
            guard generation >= 0, external >= 0 else { throw LocalIssue.storage }
            if let old = cachedOverview {
                let added = total - old.page.total
                // Each immutable insert advances both counters once. A removal,
                // an unaccounted write, or a gap forces a clean snapshot.
                let valid = added >= 0 && added <= 2048 && generation - old.generation == Int64(added + pages.writes)
                    && (external == old.external || added > 0) && old.page.intake.trial == log.trial
                if valid, var hit = try increment(old.page, added: added) {
                    hit.retention = page.retention; hit.intake = log
                    cachedOverview = (generation, external, hit)
                    return hit
                }
                releaseCache()
            }
            page.intake = log
            if let trial = log.trial {
                try execute("""
                    SELECT e.id,e.data FROM entry_ix i JOIN entry e ON e.id=i.id
                    WHERE i.auto=1 AND i.stamp>=?
                    """, [.real(trial.start.timeIntervalSinceReferenceDate - 1)]) { row in
                    let item: Entry = try self.decode(row, "entry", cache: false)
                    trial.include(item, in: &page.progress)
                }
            }
            try execute("SELECT messages,threads,apps,reports,versions FROM totals WHERE n=1") { row in
                page.total = Int(sqlite3_column_int64(row, 0)); page.threads = Int(sqlite3_column_int64(row, 1))
                page.apps = Int(sqlite3_column_int64(row, 2)); page.reports = Int(sqlite3_column_int64(row, 3))
                page.versionCount = Int(sqlite3_column_int64(row, 4))
            }
            try execute("SELECT day FROM entry ORDER BY day LIMIT 1") { page.earliest = Int(sqlite3_column_int64($0, 0)) }
            try execute("SELECT id FROM entry_ix WHERE auto=1 ORDER BY stamp DESC,id DESC LIMIT 1") { row in
                guard let id = sqlite3_column_text(row, 0) else { throw LocalIssue.storage }
                page.latest = try self.entry(String(cString: id), cache: true)
            }
            page.groups = try groups()
            page.watched = try watchedGroups()
            try execute("SELECT max(rowid) FROM entry") { page.watermark = Int(sqlite3_column_int64($0,0)) }
            cachedOverview = (generation, external, page)
            return page
        }
    }
    func groups(after: Position? = nil) throws -> [GroupPreview] {
        let seek = after == nil ? "" : " AND (h.stamp,h.latest)<(?,?)"
        var result: [GroupPreview] = []
        try execute("""
            SELECT e.id,e.data,h.qty FROM head h JOIN entry e ON e.id=h.latest
            WHERE h.scope=0\(seek) ORDER BY h.stamp DESC,h.latest DESC LIMIT 40
            """, after?.bindings ?? []) { row in
            let first: Entry = try self.decode(row, "entry")
            result.append(GroupPreview(first: first, count: Int(sqlite3_column_int64(row, 2))))
        }
        return result
    }
    func messages(thread: String, after: Position? = nil) throws -> [Entry] {
        let seek = after == nil ? "" : " AND (i.stamp,i.id)<(?,?)"
        let result: [Entry] = try rows("""
            SELECT e.id,e.data FROM entry_ix i JOIN entry e ON e.id=i.id
            WHERE i.thread=?\(seek) ORDER BY i.stamp DESC,i.id DESC LIMIT 60
            """, [.blob(token("thread", thread))] + (after?.bindings ?? []), "entry")
        guard result.allSatisfy({ $0.thread == thread }) else { throw LocalIssue.storage }
        return result
    }
    func hasEarlier(_ thread: String, than position: Position) throws -> Bool {
        var found = false
        try execute("SELECT 1 FROM entry_ix WHERE thread=? AND (stamp,id)<(?,?) LIMIT 1",
                    [.blob(token("thread", thread))] + position.bindings) { _ in found = true }
        return found
    }
    func messageCount(_ thread: String) throws -> Int {
        var count = 0
        try execute("SELECT qty FROM head WHERE scope=0 AND token=?", [.blob(token("thread", thread))]) {
            count = Int(sqlite3_column_int64($0, 0))
        }
        return count
    }
    // Preserve substring, case, locale and Chinese matching. No FTS plaintext,
    // no persisted search terms. Yield to the actor between small keyset scans.
    func search(_ term: String, after: Position?, through ceiling: Int = Int.max) throws -> SearchBatch {
        var batch = SearchBatch()
        guard !term.isEmpty else { return batch }
        let seek = after == nil ? "" : " AND (i.stamp,i.id)<(?,?)"
        var scanned = 0
        try execute("""
            SELECT e.id,e.data FROM entry_ix i JOIN entry e ON e.id=i.id WHERE e.rowid<=?\(seek)
            ORDER BY i.stamp DESC,i.id DESC LIMIT 256
            """, [.integer(ceiling)] + (after?.bindings ?? [])) { row in
            try Task.checkCancellation()
            let e: Entry = try self.decode(row, "entry", cache: false)
            if e.contains(term) {
                batch.hits.append(e)
            }
            scanned += 1
            if scanned == 256 { batch.next = Position(e) }
        }
        return batch
    }
    func sources() throws -> SourceSummary {
        try transaction {
            var result = SourceSummary()
            try execute("SELECT e.id,e.data,h.qty FROM head h JOIN entry e ON e.id=h.latest WHERE h.scope=1") { row in
                let first: Entry = try self.decode(row, "entry")
                result.apps[first.app] = .init(count: Int(sqlite3_column_int64(row, 2)), date: first.date)
            }
            var parts = [String]()
            for kind in Kind.allCases {
                try execute("SELECT qty FROM categories WHERE token=?", [.blob(token("kind", kind.rawValue))]) {
                    parts.append("\(kind.rawValue) \(sqlite3_column_int64($0, 0)) 条")
                }
            }
            try execute("SELECT qty FROM categories WHERE token=?", [.blob(token("kind", ""))]) {
                parts.append("已过滤 \(sqlite3_column_int64($0, 0)) 条")
            }
            result.overview = parts.joined(separator: " · ")
            return result
        }
    }
    func preview(_ policy: Retention, today: Int = InboxDay.number()) throws -> RetentionChange {
        try transaction {
            let previous = try retention()
            var entries = 0, versions = 0
            if let first = policy.cutoff(today: today) {
                try execute("SELECT (SELECT COUNT(*) FROM entry WHERE day<?), (SELECT COUNT(*) FROM reading WHERE day<?)",
                            [.integer(first), .integer(first)]) { row in
                    entries = Int(sqlite3_column_int64(row, 0)); versions = Int(sqlite3_column_int64(row, 1))
                }
            }
            return RetentionChange(previous: previous, policy: policy, today: today, entries: entries, versions: versions)
        }
    }
    func markFailure(_ input: ReadingInput) throws {
        guard let id = input.basis.last else { return }
        try execute("INSERT OR REPLACE INTO retry(grp,eid) VALUES(?,?)", [.blob(token("report",input.group)),.text(id)])
        pages.failed(input)
    }
    // Only the selected Beijing day, with the current reading per thread.
    func daily(_ day: Int) throws -> DailyPage {
        try transaction {
            var page = DailyPage()
            page.entries = try rows("SELECT id,data FROM entry WHERE day=?", [.integer(day)], "entry")
            page.entries.sort(by: Entry.newer)
            var anchors = Set<String>()
            try execute("SELECT e.id FROM entry e JOIN retry t ON t.eid=e.id WHERE e.day=?", [.integer(day)]) { row in
                guard let id = sqlite3_column_text(row,0) else { throw LocalIssue.storage }
                anchors.insert(String(cString: id))
            }
            if !anchors.isEmpty {
                page.failed = Set(page.entries.lazy.filter { anchors.contains($0.id) }.map(\.reportID))
            }
            try execute("""
                SELECT r.id,r.data FROM reading r JOIN version_ix v ON v.id=r.id
                JOIN report_head h ON h.grp=v.grp AND h.seq=v.seq WHERE r.day=?
                """, [.integer(day)]) { row in
                let saved: SavedReading = try self.decode(row, "reading")
                page.readings[saved.group] = saved
            }
            return page
        }
    }
    func detail(_ group: String, includeVersions: Bool = true) throws -> Snapshot {
        let parts = group.split(separator: "\0", maxSplits: 1)
        guard parts.count == 2, let day = Int(parts[0]), day >= 0, day < 10_000_000 else { throw LocalIssue.invalid }
        return try transaction {
            let entries: [Entry] = try rows("""
                SELECT e.id,e.data FROM entry_ix i JOIN entry e ON e.id=i.id
                WHERE i.thread=? AND i.stamp>=? AND i.stamp<? ORDER BY i.stamp DESC,i.id DESC
                """, [.blob(token("thread", String(parts[1]))), .real(InboxDay.start(day).timeIntervalSinceReferenceDate),
                      .real(InboxDay.start(day + 1).timeIntervalSinceReferenceDate)], "entry")
            guard entries.allSatisfy({ $0.reportID == group }) else { throw LocalIssue.storage }
            return Snapshot(entries: entries, history: includeVersions ? [group: try versions(group)] : [:])
        }
    }
    func reports(after: ReportPreview?) throws -> [ReportPreview] {
        let seek = after == nil ? "" : " WHERE (h.stamp,h.seq)<(?,?)"
        let params: [SQLValue] = after.map { [.real($0.report.created.timeIntervalSinceReferenceDate), .integer($0.sequence)] } ?? []
        var results: [ReportPreview] = []
        try execute("""
            SELECT r.id,r.data,h.qty,h.seq FROM report_head h JOIN version_ix v ON v.seq=h.seq
            JOIN reading r ON r.id=v.id\(seek) ORDER BY h.stamp DESC,h.seq DESC LIMIT 40
            """, params) { row in
            let report: SavedReading = try self.decode(row, "reading")
            guard let eid = report.basis.first, let first = try self.entry(eid, cache: true), first.reportID == report.group else { throw LocalIssue.storage }
            results.append(ReportPreview(report: report, first: first, count: Int(sqlite3_column_int64(row, 2)),
                                         sequence: Int(sqlite3_column_int64(row, 3))))
        }
        return results
    }
}
