import Foundation

struct InboxPage {
    var overview = Overview()
    var outcome = LocalDrop.Outcome()
    var choice: ModelChoice?
    var issue: LocalIssue?
}

// Dependencies are injected so the privacy and cancellation tests run without
// opening any real Keychain item, network connection, or application container.
protocol ModelKeyStorage: Sendable {
    func read() throws -> Data?
    func replace(_ data: Data?) throws
}
private struct DeviceModelKey: ModelKeyStorage {
    func read() throws -> Data? { try DeviceKeychain.read("provider") }
    func replace(_ data: Data?) throws {
        if let data { try DeviceKeychain.saveModel(data) }
        else { try DeviceKeychain.remove("provider") }
    }
}

// Serialized disk access is shared by SwiftUI and the optional write-only action.
// Only a user-started batch, retry or connection test can call a provider.
actor LocalLibrary {
    static let shared = LocalLibrary(keys: DeviceModelKey(), open: { try LocalVault.open() }, drop: { try LocalDrop.open() }) { config, lines in
        try await DirectModel().call(config, lines: lines)
    }
    private let keys: any ModelKeyStorage
    private let open: @Sendable () throws -> LocalVault
    private let drop: @Sendable () throws -> LocalDrop
    private let call: @Sendable (ModelCredential, [String]) async throws -> ModelOutput
    init(keys: any ModelKeyStorage, open: @escaping @Sendable () throws -> LocalVault,
         drop: @escaping @Sendable () throws -> LocalDrop,
         call: @escaping @Sendable (ModelCredential, [String]) async throws -> ModelOutput) {
        self.keys = keys
        self.open = open
        self.drop = drop
        self.call = call
    }
    private var database: LocalVault?
    private struct SavedModel: Codable {
        let installation: String
        let config: ModelCredential
    }
    private var pending: UUID?
    private var inference: Task<ModelOutput, Error>?

    private func vault() throws -> LocalVault {
        if let database { return database }
        let value = try open()
        database = value
        return value
    }
    func hasPendingFiles() throws -> Bool { try drop().hasCandidates() }
    func selfCheck(count: Int = 1) throws {
        try drop().selfCheck(into: vault(), count: count)
    }
    func discard(_ problem: LocalDrop.Problem) throws { try drop().remove(problem, vault: vault()) }
    func startSetup(_ token: String) throws { try vault().startSetup(token) }
    func setTrial(_ trial: CaptureTrial?) throws { try vault().setTrial(trial) }
    func add(_ entry: Entry) throws { try vault().add(entry) }
    func refresh(importFiles: Bool) throws -> InboxPage {
        let db = try vault()
        var page = InboxPage()
        if importFiles {
            do { page.outcome = try drop().collect(into: db) }
            catch { page.issue = .storage }
        }
        page.overview = try db.overview()
        do { page.choice = try credential()?.choice }
        catch { if page.issue == nil { page.issue = .locked } }
        return page
    }
    func releaseCache() { database?.releaseCache() }
    func groups(after: Position) throws -> [GroupPreview] { try vault().groups(after: after) }
    func setWatch(_ thread: String, enabled: Bool) throws { try vault().setWatch(thread, enabled: enabled) }
    func messages(_ thread: String, after: Position?) throws -> ([Entry], Int, Bool) {
        let db = try vault()
        _ = try db.overview()
        return try db.transaction {
            let items = try db.pages.thread(.init(thread: thread, after: after)) {
                try db.messages(thread: thread, after: after)
            }
            let hasOlder = try items.count == 60 && db.hasEarlier(thread, than: Position(items[59]))
            return (items, try db.messageCount(thread), hasOlder)
        }
    }
    func changedGroups(from mark: Int, through end: Int) throws -> [GroupPreview] {
        let db = try vault()
        return try db.changedGroups(db.arrivals(after: mark, through: end))
    }
    func search(_ term: String, after: Position?, through end: Int) throws -> SearchBatch {
        try vault().search(term, after: after, through: end)
    }
    func matches(_ term: String, from mark: Int, through end: Int) throws -> [Entry] {
        try vault().arrivals(after: mark, through: end).filter { $0.contains(term) }
    }
    func entries(_ ids: [String]) throws -> [Entry] {
        let db = try vault()
        return try ids.map { id in
            guard let row = try db.entry(id, cache: true) else { throw LocalIssue.stale }
            return row
        }
    }
    func entry(_ id: String) throws -> Entry? { try vault().entry(id, cache: true) }
    func daily(_ day: Int) throws -> DailyPage {
        let db = try vault()
        _ = try db.overview()
        return try db.pages.day(day) { try db.daily(day) }
    }
    func plan(_ day: Int, mode: BatchMode, revision: String) throws -> [ReadingInput] {
        guard try credential()?.choice.revision == revision else { throw LocalIssue.stale }
        let page = try daily(day)
        return try page.plan(mode, watched: Set(vault().cachedOverview?.page.watched.map(\.id) ?? []))
    }
    func detail(_ group: String, includeVersions: Bool = true) throws -> Snapshot {
        try vault().detail(group, includeVersions: includeVersions)
    }
    func sources() throws -> SourceSummary { try vault().sources() }
    func reports(after: ReportPreview?) throws -> [ReportPreview] { try vault().reports(after: after) }
    func preview(_ policy: Retention) throws -> RetentionChange { try vault().preview(policy) }
    func importArchive(_ items: [Entry], digest: String) throws -> ArchiveReceipt {
        try vault().importArchive(items, digest: digest)
    }
    func applyRetention(_ change: RetentionChange) throws {
        try vault().applyRetention(change)
    }
    func delete(_ id: String) throws {
        cancel()
        try vault().delete(id)
    }
    func clear(_ all: Bool) throws {
        cancel()
        let db = try vault()
        if all {
            try drop().purge()
            try db.clear()
            try setCredential(nil)
        } else { try db.clearReadings() }
    }
    func setCredential(_ value: ModelCredential?) throws {
        cancel()
        if let value {
            let saved = try SavedModel(installation: vault().installation, config: value)
            try keys.replace(JSONEncoder().encode(saved))
        } else { try keys.replace(nil) }
    }
    private func credential() throws -> ModelCredential? {
        guard let data = try keys.read() else { return nil }
        let saved = try JSONDecoder().decode(SavedModel.self, from: data)
        guard try vault().installation == saved.installation else {
            try keys.replace(nil)
            return nil
        }
        return saved.config
    }
    func cancel() {
        pending = nil
        inference?.cancel()
        inference = nil
    }
    func usage() throws -> UsageSummary { try vault().usage() }
    func draft(base: String, model: String, key: String, prompt: String, thinking: Bool = false) throws -> ModelCredential {
        if key.trimmed.isEmpty, let saved = try credential() {
            return try saved.edited(base: base, model: model, prompt: prompt, thinking: thinking)
        }
        return try ModelCredential(base: base, model: model, key: key, prompt: prompt, thinking: thinking)
    }
    func testConnection(_ draft: ModelCredential) async throws {
        try await invoke(draft, input: nil)
    }
    func interpret(_ input: ReadingInput, revision: String) async throws {
        guard let config = try credential(), config.choice.revision == revision else { throw LocalIssue.stale }
        do { try await invoke(config, input: input) }
        catch let issue as LocalIssue {
            if !Task.isCancelled, [.network, .model, .invalid, .truncated].contains(issue),
               (try? credential()?.choice) == config.choice {
                try? vault().markFailure(input)
            }
            throw issue
        }
    }
    private func invoke(_ config: ModelCredential, input: ReadingInput?) async throws {
        try Task.checkCancellation()
        guard pending == nil else { throw LocalIssue.stale }
        let db = try vault()
        if let input { try db.check(input) }
        let lines = input?.lines ?? ["明天请确认评审时间。", "周末一起去公园吗？"]
        let ticket = UUID(), day = InboxDay.number()
        pending = ticket
        defer { if pending == ticket { pending = nil; inference = nil } }
        try db.beginCall(day, probe: input == nil)
        let job = Task { try Task.checkCancellation(); return try await call(config, lines) }
        inference = job
        let result = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try Task.checkCancellation()
        guard pending == ticket else { throw CancellationError() }
        try ModelReply.validate(result.reading, lines: lines)
        if let input {
            guard try credential()?.choice == config.choice else { throw LocalIssue.stale }
            try db.store(result.reading, for: input, revision: config.choice.revision, model: config.choice.model)
        }
        // A statistics write must never make a committed result look like a failure.
        try? db.finishCall(day, tokens: result.tokens)
    }
}
