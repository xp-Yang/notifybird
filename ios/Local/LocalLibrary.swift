import Foundation

struct ModelProfile: Identifiable, Equatable {
    let name: String
    let choice: ModelChoice
    var id: String { choice.revision }
}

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
    func read() throws -> Data? { try DeviceKeychain.read("model.profiles") }
    func replace(_ data: Data?) throws {
        if let data { try DeviceKeychain.saveModel(data) }
        else { try DeviceKeychain.remove("model.profiles") }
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
    private let call: @Sendable (ModelCredential, [String]?) async throws -> ModelOutput
    init(keys: any ModelKeyStorage, open: @escaping @Sendable () throws -> LocalVault,
         drop: @escaping @Sendable () throws -> LocalDrop,
         call: @escaping @Sendable (ModelCredential, [String]?) async throws -> ModelOutput) {
        self.keys = keys
        self.open = open
        self.drop = drop
        self.call = call
    }
    private var database: LocalVault?
    private struct Profile: Codable {
        let name: String
        let config: ModelCredential
        var id: String { config.choice.revision }
    }
    // First item is the active profile. One device-only Keychain update
    // commits both the selection and every key; UI receives metadata only.
    private struct ProfileBook: Codable {
        let installation: String
        var profiles: [Profile]
    }
    private var pending: UUID?
    private var inference: Task<ModelOutput, Error>?

    private func vault() throws -> LocalVault {
        if let database { return database }
        let value = try open()
        database = value
        return value
    }
    func beginInboxTrial() throws -> InboxTrial { try drop().beginTrial(in: vault()) }
    func receiveTrialReply(_ reply: InboxTrial.Reply, now: Date = .now) throws {
        let db = try vault()
        try db.transaction {
            var log = try db.intake()
            guard var request = log.pendingTrial, request.id == reply.id,
                  request.valid(at: now), request.completed == nil, !request.interrupted else { return }
            if reply.success { request.completed = now } else { request.interrupted = true }
            log.pendingTrial = request
            try db.save(log)
        }
    }
    func hasPendingFiles() throws -> Bool { try drop().hasCandidates() }
    func selfCheck(count: Int = 1) throws {
        try drop().selfCheck(into: vault(), count: count)
    }
    func discard(_ problem: LocalDrop.Problem) throws { try drop().remove(problem, vault: vault()) }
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
    func groups(after: Position?, app: String?) throws -> [GroupPreview] { try vault().groups(after: after, app: app) }
    func groupCount(app: String) throws -> Int { try vault().groupCount(app: app) }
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
    func search(_ term: String, after: Position?, through end: Int, app: String?) throws -> SearchBatch {
        try vault().search(term, after: after, through: end, app: app)
    }
    func matches(_ term: String, from mark: Int, through end: Int, app: String?) throws -> [Entry] {
        try vault().arrivals(after: mark, through: end).filter { (app == nil || $0.app == app) && $0.contains(term) }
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
    func detail(_ group: String) throws -> [Entry] { try vault().detail(group) }
    func sourceApps() throws -> [String] { try vault().sourceApps() }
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
    func clear() throws {
        cancel()
        try drop().purge()
        try vault().clear()
        try keys.replace(nil)
    }
    private func book() throws -> ProfileBook {
        let empty = try ProfileBook(installation: vault().installation, profiles: [])
        guard let data = try keys.read() else { return empty }
        let saved = try JSONDecoder().decode(ProfileBook.self, from: data)
        guard empty.installation == saved.installation else {
            try keys.replace(nil)
            return empty
        }
        return saved
    }
    private func credential() throws -> ModelCredential? { try book().profiles.first?.config }
    func profiles() throws -> [ModelProfile] {
        try book().profiles.map { ModelProfile(name: $0.name, choice: $0.config.choice) }
    }
    private func commit(_ saved: ProfileBook) throws {
        cancel()
        try keys.replace(saved.profiles.isEmpty ? nil : JSONEncoder().encode(saved))
    }
    func saveProfile(_ config: ModelCredential, name: String = "", replacing id: String? = nil) throws {
        var saved = try book()
        if let id {
            guard let index = saved.profiles.firstIndex(where: { $0.id == id }) else { throw LocalIssue.stale }
            saved.profiles.remove(at: index)
        }
        guard !saved.profiles.contains(where: { $0.id == config.choice.revision }) else { throw LocalIssue.stale }
        let stem = name.trimmed.isEmpty ? config.choice.model : String(name.trimmed.prefix(128))
        var label = stem, suffix = 2
        while saved.profiles.contains(where: { $0.name == label }) {
            label = "\(stem) (\(suffix))"; suffix += 1
        }
        saved.profiles.insert(Profile(name: label, config: config), at: 0)
        try commit(saved)
    }
    func selectProfile(_ id: String) throws {
        var saved = try book()
        guard let index = saved.profiles.firstIndex(where: { $0.id == id }) else { throw LocalIssue.stale }
        guard index != 0 else { return }
        let selected = saved.profiles.remove(at: index)
        saved.profiles.insert(selected, at: 0)
        try commit(saved)
    }
    func deleteProfile(_ id: String) throws {
        var saved = try book()
        guard let index = saved.profiles.firstIndex(where: { $0.id == id }) else { throw LocalIssue.stale }
        saved.profiles.remove(at: index)
        try commit(saved)
    }
    func cancel() {
        pending = nil
        inference?.cancel()
        inference = nil
    }
    func usage() throws -> UsageSummary { try vault().usage() }
    func draft(base: String, model: String, key: String, prompt: String, thinking: Bool = false, editing id: String? = nil) throws -> ModelCredential {
        if key.trimmed.isEmpty, let id {
            guard let saved = try book().profiles.first(where: { $0.id == id })?.config else { throw LocalIssue.stale }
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
            if !Task.isCancelled, [.network, .model, .noReply].contains(issue),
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
        let lines = input?.lines
        let ticket = UUID(), day = InboxDay.number()
        pending = ticket
        defer { if pending == ticket { pending = nil; inference = nil } }
        try db.beginCall(day, probe: input == nil)
        let job = Task { try Task.checkCancellation(); return try await call(config, lines) }
        inference = job
        let result = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try Task.checkCancellation()
        guard pending == ticket else { throw CancellationError() }
        if let input {
            guard try credential()?.choice == config.choice else { throw LocalIssue.stale }
            guard let content = result.content, !content.trimmed.isEmpty else { throw LocalIssue.noReply }
            try db.store(Reading.display(content), for: input)
        }
        // A statistics write must never make a committed result look like a failure.
        try? db.finishCall(day, tokens: result.tokens)
    }
}
