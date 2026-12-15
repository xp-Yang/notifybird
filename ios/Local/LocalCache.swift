import Foundation
import SQLite3

extension Entry {
    func contains(_ term: String) -> Bool {
        [app, title, sender, body].contains { $0.localizedCaseInsensitiveContains(term) }
    }
    static func newer(_ a: Entry, _ b: Entry) -> Bool { (a.date, a.id) > (b.date, b.id) }
    var pageCost: Int { 512 + 2 * (app.utf8.count + sender.utf8.count + title.utf8.count + body.utf8.count) }
}

// A reset invalidates all anchors. Ordinary appends only advance clocks for
// the affected thread and Beijing date. Nothing here is written to disk.
struct PageScope {
    let reset = UUID()
    var days: [Int: UUID] = [:]
    var content: [Int: UUID] = [:]
    func contentDay(_ d: Int) -> UUID { content[d] ?? reset }
    var threads: [String: UUID] = [:]
    var groups: [String: UUID] = [:]
    func day(_ d: Int) -> UUID { days[d] ?? reset }
    func thread(_ key: String) -> UUID { threads[key] ?? reset }
    func group(_ key: String) -> UUID { groups[key] ?? reset }
}

extension GroupPreview {
    static func merged(_ existing: [Self], _ changed: [Self], limit: Int) -> [Self] {
        let replaced = Set(changed.map(\.id))
        let rows = existing.filter { !replaced.contains($0.id) } + changed
        return Array(rows.sorted { Entry.newer($0.first, $1.first) }.prefix(limit))
    }
}

// Actor-confined LRU. A page may be bigger than the budget: render it without
// retaining it here. The per-row decryption cache has a separate budget.
final class InboxCache {
    struct ThreadKey: Hashable { let thread: String; let after: Position? }
    private var days: [Int: DailyPage] = [:]
    private var threads: [ThreadKey: [Entry]] = [:]
    private enum Key: Hashable { case day(Int), thread(ThreadKey) }
    private var recency: [Key] = []
    private var sizes: [Key: Int] = [:]
    private(set) var writes = 0
    private var replacements: [String: SavedReading] = [:]
    var watchChanged = false
    private func remove(_ key: Key) {
        sizes[key] = nil; recency.removeAll { $0 == key }
        switch key { case .thread(let t): threads[t] = nil; case .day(let d): days[d] = nil }
    }
    private func touch(_ key: Key, cost: Int? = nil) {
        recency.removeAll { $0 == key }; recency.append(key)
        if let cost { sizes[key] = cost }
        while recency.count > 48 || sizes.values.reduce(0,+) > 8 * 1024 * 1024 { remove(recency[0]) }
    }
    func reset() {
        days = [:]; threads = [:]; recency = []; sizes = [:]
        writes = 0; replacements = [:]; watchChanged = false
    }
    func failed(_ input: ReadingInput) {
        days[input.day]?.failed.insert(input.group)
    }
    func wrote(_ reading: SavedReading, replacing: Bool) {
        writes += replacing ? 2 : 1
        replacements[reading.group] = reading
    }
    func day(_ d: Int, load: () throws -> DailyPage) rethrows -> DailyPage {
        if let hit = days[d] { touch(.day(d)); return hit }
        let page = try load(); put(d, page); return page
    }
    private func put(_ d: Int, _ page: DailyPage) {
        days[d] = page
        let bytes = page.entries.reduce(0) { $0 + $1.pageCost }
        touch(.day(d), cost: bytes + page.readings.count * 4096 + 512)
    }
    func thread(_ key: ThreadKey, load: () throws -> [Entry]) rethrows -> [Entry] {
        if let hit = threads[key] { touch(.thread(key)); return hit }
        let page = try load(); threads[key] = page
        touch(.thread(key), cost: page.reduce(256) { $0 + $1.pageCost }); return page
    }
    func patch(_ additions: [Entry], scope: inout PageScope) {
        let stamp = UUID()
        for (thread, rows) in Dictionary(grouping: additions, by: \.thread) {
            scope.threads[thread] = stamp
            for key in Array(threads.keys) where key.thread == thread {
                // Newer arrivals cannot affect a keyset page below its cursor.
                if let p = key.after, !rows.contains(where: { ($0.date.timeIntervalSinceReferenceDate, $0.id) < (p.stamp,p.id) }) { continue }
                remove(.thread(key))
            }
        }
        let arrivals = Dictionary(grouping: additions, by: \.day)
        let readings = Dictionary(grouping: replacements.values, by: \.day)
        for e in additions { scope.groups[e.reportID] = stamp }
        for d in Set(arrivals.keys).union(readings.keys) {
            scope.days[d] = stamp
            if arrivals[d] != nil { scope.content[d] = stamp }
            guard var page = days[d] else { continue }
            if let rows = arrivals[d] {
                page.entries.append(contentsOf: rows); page.entries.sort(by: Entry.newer)
            }
            for saved in readings[d] ?? [] {
                page.readings[saved.group] = saved; page.failed.remove(saved.group)
            }
            put(d, page)
        }
        writes = 0; replacements.removeAll()
    }
}

extension LocalVault {
    func setWatch(_ thread: String, enabled: Bool) throws {
        try transaction {
            let arg = SQLValue.blob(token("thread", thread))
            if enabled {
                guard try messageCount(thread) > 0 else { throw LocalIssue.stale }
                var size = 0
                try execute("SELECT count(*) FROM watched") { size = Int(sqlite3_column_int64($0,0)) }
                guard size < 100 else { throw LocalIssue.watchLimit }
                try execute("INSERT OR IGNORE INTO watched(token) VALUES(?)", [arg])
            } else { try execute("DELETE FROM watched WHERE token=?", [arg]) }
            pages.watchChanged = true
        }
    }
    func watchedGroups() throws -> [GroupPreview] {
        var result: [GroupPreview] = []
        try execute("""
            SELECT e.id,e.data,h.qty FROM watched w JOIN head h ON h.scope=0 AND h.token=w.token
            JOIN entry e ON e.id=h.latest ORDER BY h.stamp DESC,h.latest DESC
            """) { row in
            result.append(GroupPreview(first: try self.decode(row, "entry"), count: Int(sqlite3_column_int64(row,2))))
        }
        return result
    }
    // Rowid is an insertion watermark, independent of the notification time.
    // No persistent log of deleted IDs or duplicate copy of the message body.
    func arrivals(after: Int, through: Int) throws -> [Entry] {
        try rows("SELECT id,data FROM entry WHERE rowid>? AND rowid<=? ORDER BY rowid",
                 [.integer(after), .integer(through)], "entry")
    }
    func changedGroups(_ entries: [Entry]) throws -> [GroupPreview] {
        var result: [GroupPreview] = []
        for thread in Set(entries.map(\.thread)) {
            try execute("""
                SELECT e.id,e.data,h.qty FROM head h JOIN entry e ON e.id=h.latest WHERE h.scope=0 AND h.token=?
                """, [.blob(token("thread",thread))]) { row in
                result.append(GroupPreview(first: try self.decode(row, "entry"), count: Int(sqlite3_column_int64(row,2))))
            }
        }
        return result
    }
    func increment(_ old: Overview, added: Int) throws -> Overview? {
        var page = old
        if page.scope.groups.count > 4096 || page.scope.days.count > 4096 { return nil }
        if pages.watchChanged { page.watched = try watchedGroups(); pages.watchChanged = false }
        guard added > 0 || pages.writes > 0 else { return page }
        var additions: [Entry] = []
        if added > 0 {
            try execute("SELECT max(rowid) FROM entry") { page.watermark = Int(sqlite3_column_int64($0,0)) }
            additions = try arrivals(after: old.watermark, through: page.watermark)
            guard additions.count == added else { return nil }
            page.revision = UUID(); page.total += added
            let updates = try changedGroups(additions)
            page.groups = GroupPreview.merged(old.groups, updates, limit: 40)
            let watched = Set(page.watched.map(\.id))
            page.watched = GroupPreview.merged(page.watched, updates.filter { watched.contains($0.id) }, limit: 100)
            for e in additions {
                page.earliest = min(page.earliest ?? e.day, e.day)
                if e.source.automatic && (page.latest.map { Entry.newer(e,$0) } ?? true) { page.latest = e }
                page.intake.trial?.include(e, in: &page.progress)
            }
        }
        try execute("SELECT threads,apps,reports,versions FROM totals WHERE n=1") { row in
            page.threads = Int(sqlite3_column_int64(row,0)); page.apps = Int(sqlite3_column_int64(row,1))
            page.reports = Int(sqlite3_column_int64(row,2)); page.versionCount = Int(sqlite3_column_int64(row,3))
        }
        pages.patch(additions, scope: &page.scope)
        return page
    }
}

// Search remembers only a position and count for off-screen groups. Scanning the
// archive must not leave all the matched plaintext messages resident in memory.
@MainActor final class Matches {
    let epoch: UUID
    var watermark: Int
    var cursor: Position?
    var complete = false
    init(epoch: UUID = UUID(), watermark: Int = 0) { self.epoch = epoch; self.watermark = watermark }
    private var index: [String: Int] = [:]
    private var positions: [Position] = []
    private var ids: [String] = []
    private var counts: [Int] = []
    private(set) var visible: [GroupPreview] = []
    var total: Int { ids.count }
    func include(_ hits: [Entry]) {
        for e in hits {
            if let i = index[e.thread] {
                counts[i] += 1
                if i < visible.count { visible[i].count = counts[i] }
            } else {
                positions.append(Position(e)); index[e.thread] = ids.count; ids.append(e.id); counts.append(1)
                if visible.count < 40 { visible.append(GroupPreview(first: e, count: 1)) }
            }
        }
    }
    // Most imports miss the active term: do not touch the result set then.
    // For hits, merge even backdated messages by (time, id), not arrival order.
    func merge(_ hits: [Entry]) {
        guard !hits.isEmpty else { return }
        let limit = max(40, visible.count)
        var latest = Dictionary(uniqueKeysWithValues: visible.map { ($0.id, $0.first) })
        for e in hits {
            if let i = index[e.thread] {
                counts[i] += 1
                let pos = positions[i]
                guard (e.date.timeIntervalSinceReferenceDate, e.id) > (pos.stamp, pos.id) else { continue }
                ids[i] = e.id; positions[i] = Position(e)
            } else {
                index[e.thread] = ids.count; ids.append(e.id); positions.append(Position(e)); counts.append(1)
            }
            latest[e.thread] = e
        }
        let order = index.keys.sorted { a,b in
            let x = positions[index[a]!], y = positions[index[b]!]
            return (x.stamp, x.id) > (y.stamp, y.id)
        }
        let offsets = order.map { index[$0]! }
        positions = offsets.map { positions[$0] }; counts = offsets.map { counts[$0] }; ids = offsets.map { ids[$0] }
        index = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element,$0.offset) })
        visible = order.prefix(limit).compactMap { key in
            latest[key].map { GroupPreview(first: $0, count: counts[index[key]!]) }
        }
    }
    func more(_ library: LocalLibrary) async throws {
        let start = visible.count, stamp = watermark
        let entries = try await library.entries(Array(ids.dropFirst(start).prefix(40)))
        guard visible.count == start, stamp == watermark else { return }
        for e in entries { visible.append(GroupPreview(first: e, count: counts[visible.count])) }
    }
}
