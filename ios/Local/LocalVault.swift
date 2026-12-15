import Foundation
import CryptoKit
import Security
import SQLite3

// Never synchronize credentials. The OS protects both keys on this device only.
enum DeviceKeychain {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "notifybird") + ".private.v1",
         kSecAttrAccount as String: account, kSecAttrSynchronizable as String: false]
    }
    static func read(_ account: String) throws -> Data? {
        var q = query(account), value: CFTypeRef?
        q[kSecReturnData as String] = true
        let status = SecItemCopyMatching(q as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = value as? Data else { throw LocalIssue.locked }
        return bytes
    }
    static func remove(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw LocalIssue.locked }
    }
    static func saveModel(_ bytes: Data) throws {
        let q = query("model.profiles")
        let fields: [String: Any] = [kSecValueData as String: bytes,
                                    kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(q as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(q.merging(fields) { _, v in v } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw LocalIssue.locked }
    }
    // Allow a Shortcuts action while locked after the first unlock. A racing
    // writer can only use the winning key, never replace it or a locked key.
    static func diskKey(_ account: String, create: Bool) throws -> SymmetricKey {
        if try read(account) == nil && create {
            let key = SymmetricKey(size: .bits256)
            var q = query(account)
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            q[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
            let status = SecItemAdd(q as CFDictionary, nil)
            guard status == errSecSuccess || status == errSecDuplicateItem else { throw LocalIssue.locked }
        }
        guard let data = try read(account), data.count == 32 else { throw LocalIssue.locked }
        return SymmetricKey(data: data)
    }
}

enum SQLValue {
    case text(String), integer(Int), blob(Data), real(Double)
}

// A bounded, memory-only cache of authenticated records. Always compare the
// complete ciphertext, not just the ID or nonce, before returning plaintext.
private final class DecodedRecord {
    let bytes: Data
    let value: Any
    init(_ bytes: Data, _ value: Any) { self.bytes = bytes; self.value = value }
}

// Confined to the library actor. Only opaque IDs, timestamps and AES-GCM envelopes
// reach SQLite, including the journals. The table and row key are authenticated.
final class LocalVault {
    // The cryptographic domain is independent of the localized display name.
    private static let namespace: String = {
        if let domain = Bundle.main.object(forInfoDictionaryKey: "VaultNamespace") as? String,
           !domain.isEmpty { return domain }
        return "notifybird.local"
    }()
    private let db: OpaquePointer
    private let key: SymmetricKey
    private let indexKey: SymmetricKey
    private let decoded = NSCache<NSString, DecodedRecord>()
    let pages = InboxCache()
    var cachedOverview: (generation: Int64, external: Int64, page: Overview)?
    func releaseCache() {
        decoded.removeAllObjects()
        cachedOverview = nil; pages.reset()
    }
    #if !os(iOS)
    private(set) var contentDecryptions = 0
    #endif
    private var statements: [String: OpaquePointer] = [:]
    func token(_ domain: String, _ value: String) -> Data {
        // Swift compares canonically equivalent strings as equal. Use NFC to
        // prevent differences in Unicode composition from splitting a thread.
        let input = Data((domain + "\0" + value.precomposedStringWithCanonicalMapping).utf8)
        return Data(HMAC<SHA256>.authenticationCode(for: input, using: indexKey).prefix(16))
    }
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    // The provider credential is bound to this database installation. Keychain
    // items can outlive an uninstall. An empty inbox must never re-enable AI.
    private(set) var installation = ""
    private static var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    static func folder(_ path: URL) throws -> URL {
        var url = path
        let fm = FileManager.default
        guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { throw LocalIssue.storage }
        #if os(iOS)
        try fm.createDirectory(at: url, withIntermediateDirectories: true,
                               attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        #else
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        #endif
        return url
    }
    static func open() throws -> LocalVault {
        let fm = FileManager.default
        let folder = try folder(URL.applicationSupportDirectory.appendingPathComponent("LocalInbox", isDirectory: true))
        let url = folder.appendingPathComponent("inbox-v3.sqlite3")
        let account = "inbox.v3.data"
        let key = try DeviceKeychain.diskKey(account, create: !fm.fileExists(atPath: url.path))
        return try LocalVault(url: url, key: key)
    }
    init(url: URL, key: SymmetricKey) throws {
        self.key = key
        indexKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: key,
            info: Data("\(Self.namespace).lookup.v1".utf8), outputByteCount: 32)
        var ptr: OpaquePointer?
        var flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        #if os(iOS)
        flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
        #endif
        guard sqlite3_open_v2(url.path, &ptr, flags, nil) == SQLITE_OK, let ptr else {
            if let ptr { sqlite3_close(ptr) }; throw LocalIssue.storage
        }
        db = ptr
        decoded.countLimit = 384
        decoded.totalCostLimit = 8 * 1024 * 1024
        sqlite3_busy_timeout(db, 4000)
        try execute("PRAGMA foreign_keys=ON")
        try execute("PRAGMA secure_delete=ON")
        try execute("PRAGMA synchronous=FULL")
        try transaction {
            try createSchemaIfNeeded()
            let ids: [String] = try rows("SELECT id,data FROM identity WHERE id=1", [], "identity")
            if let existing = ids.first { installation = existing }
            else {
                installation = UUID().uuidString
                try execute("INSERT INTO identity(id,data) VALUES(1,?)", [.blob(try seal(installation, "identity:1"))])
            }
        }
    }
    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close_v2(db)
    }
    // Statement reuse matters on bulk import. A checked-out
    // statement cannot be reused by a nested query. Never cache bound values.
    func execute(_ sql: String, _ params: [SQLValue] = [], row: ((OpaquePointer) throws -> Void)? = nil) throws {
        let p: OpaquePointer
        if let known = statements.removeValue(forKey: sql) { p = known }
        else {
            var prepared: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &prepared, nil) == SQLITE_OK, let prepared else { throw LocalIssue.storage }
            p = prepared
        }
        defer {
            sqlite3_reset(p)
            sqlite3_clear_bindings(p)
            if statements.count < 96, statements[sql] == nil, !sql.hasPrefix("CREATE ") { statements[sql] = p }
            else { sqlite3_finalize(p) }
        }
        guard sqlite3_bind_parameter_count(p) == params.count else { throw LocalIssue.storage }
        for (i, value) in params.enumerated() {
            let n = Int32(i + 1), rc: Int32
            switch value {
            case .text(let s): rc = sqlite3_bind_text(p, n, s, -1, Self.transient)
            case .real(let x): rc = sqlite3_bind_double(p, n, x)
            case .integer(let x): rc = sqlite3_bind_int64(p, n, Int64(x))
            case .blob(let data): rc = data.withUnsafeBytes { sqlite3_bind_blob(p, n, $0.baseAddress, Int32($0.count), Self.transient) }
            }
            guard rc == SQLITE_OK else { throw LocalIssue.storage }
        }
        while true {
            switch sqlite3_step(p) {
            case SQLITE_ROW: try row?(p)
            case SQLITE_DONE: return
            default: throw LocalIssue.storage
            }
        }
    }
    func transaction<T>(_ operation: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do { let result = try operation(); try execute("COMMIT"); return result }
        catch { try? execute("ROLLBACK"); releaseCache(); throw error }
    }
    private func reportKey(_ group: String) -> String {
        token("report", group).base64EncodedString()
    }
    private func seal<T: Encodable>(_ value: T, _ identity: String) throws -> Data {
        let box = try AES.GCM.seal(encoder.encode(value), using: key, authenticating: Data(identity.utf8))
        guard let bytes = box.combined else { throw LocalIssue.storage }
        return bytes
    }
    func decode<T: Decodable>(_ row: OpaquePointer, _ table: String, cache: Bool = true) throws -> T {
        guard let text = sqlite3_column_text(row, 0), let bytes = sqlite3_column_blob(row, 1) else { throw LocalIssue.storage }
        let identity = table + ":" + String(cString: text)
        let encrypted = Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 1)))
        let content = table == "entry" || table == "reading"
        if content && cache, let hit = decoded.object(forKey: identity as NSString),
           hit.bytes == encrypted, let value = hit.value as? T { return value }
        #if !os(iOS)
        if content { contentDecryptions += 1 }
        #endif
        let box = try AES.GCM.SealedBox(combined: encrypted)
        let data = try AES.GCM.open(box, using: key, authenticating: Data(identity.utf8))
        let value = try decoder.decode(T.self, from: data)
        if content && cache {
            decoded.setObject(DecodedRecord(encrypted, value), forKey: identity as NSString, cost: 512 + 2 * encrypted.count)
        }
        return value
    }
    func rows<T: Decodable>(_ sql: String, _ params: [SQLValue], _ table: String) throws -> [T] {
        var items = [T]()
        try execute(sql, params) { items.append(try self.decode($0, table)) }
        return items
    }
    func entry(_ id: String, cache: Bool = false) throws -> Entry? {
        var result: Entry?
        try execute("SELECT id,data FROM entry WHERE id=?", [.text(id)]) { row in
            result = try self.decode(row, "entry", cache: cache)
        }
        return result
    }
    func intake() throws -> IntakeLog {
        let rows: [IntakeLog] = try rows("SELECT id,data FROM intake WHERE id=1", [], "intake")
        return rows.first ?? IntakeLog()
    }
    func save(_ log: IntakeLog) throws {
        try execute("INSERT OR REPLACE INTO intake(id,data) VALUES (1,?)", [.blob(try seal(log, "intake:1"))])
    }
    func scanned(_ pass: LocalDrop.Outcome, now: Date) throws {
        try transaction {
            var log = try intake()
            log.prune(now)
            log.lastCheck = now
            if pass.imported + pass.duplicate > 0 { log.latestBatch = pass.receipt(at: now) }
            try save(log)
        }
    }
    func startSetup(_ token: String, now: Date = .now) throws {
        try transaction {
            var log = try intake()
            log.setupToken = token; log.setupStarted = now; log.setupVerified = nil
            try save(log)
        }
    }
    func setTrial(_ value: CaptureTrial?) throws {
        try transaction {
            var log = try intake()
            log.trial = value
            try save(log)
        }
    }
    // Shortcuts can reuse the same path as soon as we remove a file. Identify a
    // TXT *revision*, not a slot in the folder. The tag commits to the original
    // bytes but isn't a guessable plaintext digest in SQLite.
    func textID(nameID: String, date: Date, bytes: Data) -> String {
        let micros = Int64((date.timeIntervalSince1970 * 1_000_000).rounded())
        let subkey = HKDF<SHA256>.deriveKey(inputKeyMaterial: key,
            info: Data("\(Self.namespace).txt-revision.v2".utf8), outputByteCount: 32)
        var mac = HMAC<SHA256>(key: subkey)
        mac.update(data: Data("\(nameID):\(micros):".utf8))
        mac.update(data: bytes)
        return "txt-" + Data(mac.finalize()).base64EncodedString()
    }
    private func retired(_ id: String) throws -> Bool {
        var found = false
        try execute("SELECT 1 FROM retired WHERE id=?", [.text(id)]) { _ in found = true }
        return found
    }
    @discardableResult func add(_ e: Entry, at now: Date = .now, probe: DropProbe? = nil) throws -> Bool {
        try transaction {
            if let probe {
                // Reserved synthetic samples are recognized only by exact bytes and
                // filename. They have no authority over existing user data.
                guard probe.matches(e) else { throw LocalIssue.conflict }
                var log = try intake()
                if log.probe?.batch != probe.batch { log.probe = ProbeResult(probe, date: now) }
                guard log.probe?.total == probe.total else { throw LocalIssue.conflict }
                if log.probe?.indices.contains(probe.index) == true { return false }
                try insert(e)
                guard try entry(e.id) == e else { throw LocalIssue.storage }
                try execute("DELETE FROM entry WHERE id=?", [.text(e.id)])
                log.probe?.indices.insert(probe.index)
                try save(log)
                return true
            }
            if e.source == .file, e.app == SetupSample.app, e.title == SetupSample.title {
                var log = try intake()
                guard let start = log.setupStarted, now.timeIntervalSince(start) <= 3600,
                      e.body == log.setupToken else { throw LocalIssue.stale }
                if log.setupVerified != nil { return false }
                try insert(e)
                guard try entry(e.id) == e else { throw LocalIssue.storage }
                try execute("DELETE FROM entry WHERE id=?", [.text(e.id)])
                log.setupVerified = now
                try save(log)
                return true
            }
            // Check in the same transaction as the insert. An expired staged
            // file must not be acknowledged and removed as a successful import.
            guard try retention().includes(e.day, today: InboxDay.number(now)) else { throw DropError.expired }
            if try retired(e.id) { return false }
            if let previous = try entry(e.id) {
                guard previous.app == e.app, previous.title == e.title, previous.body == e.body,
                      previous.source == e.source, (!e.id.hasPrefix("event-") || previous.date == e.date) else { throw LocalIssue.conflict }
                return false
            }
            try insert(e)
            // Commit the receipt with the row, even if the process stops before unlink.
            if e.source.automatic {
                var log = try intake()
                log.accept(e.source, at: now)
                try save(log)
            }
            return true
        }
    }
    // An archive ID, not its content, identifies each notification. Equal
    // messages with different IDs are separate events. Never overwrite local
    // entries or reinterpret the history of an existing reading.
    func importArchive(_ items: [Entry], digest: String, today: Int = InboxDay.number()) throws -> ArchiveReceipt {
        try transaction {
            guard !items.isEmpty, Set(items.map(\.id)).count == items.count else { throw LocalIssue.invalid }
            let policy = try retention()
            func count(_ sql: String) throws -> Int {
                var value = 0
                try execute(sql) { value = Int(sqlite3_column_int64($0, 0)) }
                return value
            }
            let before = try count("SELECT COUNT(*) FROM entry")
            let reports = try count("SELECT COUNT(*) FROM reading")
            var inserted = 0, matched = 0, deleted = 0
            for item in items {
                guard item.source == .archive, item.id.hasPrefix("v1-"), policy.includes(item.day, today: today) else {
                    throw LocalIssue.invalid
                }
                if try retired(item.id) { deleted += 1; continue }
                if let existing = try entry(item.id) {
                    guard existing == item else { throw LocalIssue.conflict }
                    matched += 1
                } else {
                    try insert(item)
                    guard try entry(item.id) == item else { throw LocalIssue.storage }
                    inserted += 1
                }
            }
            let after = try count("SELECT COUNT(*) FROM entry")
            guard after == before + inserted, try count("SELECT COUNT(*) FROM reading") == reports else {
                throw LocalIssue.storage
            }
            return ArchiveReceipt(digest: digest, before: before, inserted: inserted, matched: matched,
                                 deleted: deleted, after: after, reports: reports)
        }
    }
    private func insert(_ e: Entry) throws {
        try execute("INSERT INTO entry(id,day,data) VALUES (?,?,?)", [.text(e.id), .integer(e.day), .blob(try seal(e, "entry:" + e.id))])
        try index(e)
    }
    func delete(_ id: String) throws {
        defer { releaseCache() }
        try transaction {
            guard let e = try entry(id) else { return }
            // Revoke the reading only when this message is part of its basis.
            try execute("DELETE FROM reading WHERE id IN (SELECT rid FROM basis WHERE eid=?)", [.text(id)])
            if e.source == .file || e.source == .archive {
                try execute("INSERT INTO retired(id) VALUES(?)", [.text(id)])
            }
            try execute("DELETE FROM entry WHERE id=?", [.text(id)])
        }
    }
    func clear() throws {
        defer { releaseCache() }
        try transaction {
            try execute("DELETE FROM reading")
            try execute("DELETE FROM entry")
            try execute("DELETE FROM retired")
            try execute("DELETE FROM intake")
            try execute("DELETE FROM preference")
            try execute("DELETE FROM watched")
            try execute("DELETE FROM usage_log")
        }
    }
    // An absent preference means unlimited retention. Fail closed on decoding errors.
    func retention() throws -> Retention {
        let saved: [Retention] = try rows("SELECT id,data FROM preference WHERE id=1", [], "preference")
        return saved.first ?? .forever
    }
    func expire(_ policy: Retention, today: Int) throws {
        guard let cutoff = policy.cutoff(today: today) else { return }
        // Keep opaque, body-free manual deletion markers even if the user
        // later extends the window and a producer retries the original file.
        try execute("DELETE FROM reading WHERE day<?", [.integer(cutoff)])
        if sqlite3_changes(db) > 0 { releaseCache() }
        try execute("DELETE FROM entry WHERE day<?", [.integer(cutoff)])
        if sqlite3_changes(db) > 0 { releaseCache() }
    }
    func applyRetention(_ change: RetentionChange, today: Int = InboxDay.number()) throws {
        try transaction {
            guard try retention() == change.previous else { throw LocalIssue.staleRetention }
            if let first = change.policy.cutoff(today: today) {
                // Re-check the confirmation under the write lock. A midnight
                // rollover, late import or model response can change its scope.
                var matches = false
                try execute("SELECT (SELECT COUNT(*) FROM entry WHERE day<?), (SELECT COUNT(*) FROM reading WHERE day<?)",
                            [.integer(first), .integer(first)]) { row in
                    matches = Int(sqlite3_column_int64(row, 0)) == change.entries &&
                              Int(sqlite3_column_int64(row, 1)) == change.reports
                }
                guard today == change.today, matches else { throw LocalIssue.staleRetention }
            }
            try execute("INSERT OR REPLACE INTO preference(id,data) VALUES (1,?)",
                        [.blob(try seal(change.policy, "preference:1"))])
            try expire(change.policy, today: today)
        }
    }
    func check(_ input: ReadingInput, today: Int = InboxDay.number()) throws {
        guard input.day <= today, try retention().includes(input.day, today: today), !input.basis.isEmpty else { throw LocalIssue.stale }
        // Rebuild the submitted group from its immutable IDs, not a newly sampled list.
        let ids = Set(input.basis)
        let entries = try input.basis.compactMap { try entry($0) }
        guard entries.count == ids.count, ReadingInput(entries) == input else { throw LocalIssue.stale }
        let saved: [SavedReading] = try rows("SELECT id,data FROM reading WHERE id=?", [.text(reportKey(input.group))], "reading")
        if let last = saved.first, !Set(last.basis).isSubset(of: ids) { throw LocalIssue.stale }
    }
    func store(_ result: Reading, for input: ReadingInput, now: Date = .now) throws {
        let id = reportKey(input.group)
        let record = SavedReading(group: input.group, day: input.day, basis: input.basis, included: input.lines.count,
                                  shortened: input.shortened, created: now, result: result)
        try transaction {
            try check(input, today: InboxDay.number(now))
            // Keep the previous answer and all its links intact if any write fails.
            try execute("""
                INSERT INTO reading(id,day,data) VALUES (?,?,?)
                ON CONFLICT(id) DO UPDATE SET data=excluded.data
                """, [.text(id), .integer(input.day), .blob(try seal(record, "reading:" + id))])
            try execute("DELETE FROM basis WHERE rid=?", [.text(id)])
            for eid in input.basis {
                try execute("INSERT INTO basis(rid,eid) VALUES(?,?)", [.text(id), .text(eid)])
            }
            try execute("DELETE FROM retry WHERE grp=?", [.blob(token("report",input.group))])
        }
        decoded.removeObject(forKey: ("reading:" + id) as NSString)
        if cachedOverview != nil { pages.wrote(record) }
    }
}

struct RetentionChange {
    let previous, policy: Retention
    let today, entries, reports: Int
}
