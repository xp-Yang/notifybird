import SwiftUI
import Darwin

// While visible, follow writes to the drop folder. The process can be suspended
// or killed: the authoritative, durable queue is always the files, not this watch.
private final class DropWatch {
    private let source: DispatchSourceFileSystemObject
    private var continuation: AsyncStream<Void>.Continuation
    let changes: AsyncStream<Void>

    init?() {
        let fd = open(LocalDrop.directory.path, O_EVTONLY | O_NOFOLLOW | O_DIRECTORY)
        guard fd >= 0 else { return nil }
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        changes = pair.stream
        continuation = pair.continuation
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
            eventMask: [.write, .rename, .delete], queue: .main)
        self.source = source
        let sink = pair.continuation
        source.setEventHandler { sink.yield(()) }
        source.setCancelHandler { close(fd) }
        source.resume()
    }
    deinit { source.cancel(); continuation.finish() }
}

// Cover potentially private content, including presented editors, in the switcher.
extension View {
    func privateWhenInactive() -> some View { modifier(InactiveCover()) }
}
private struct InactiveCover: ViewModifier {
    @Environment(\.scenePhase) private var phase
    func body(content: Content) -> some View {
        content.overlay {
            if phase != .active {
                ZStack {
                    Color(.systemBackground).ignoresSafeArea()
                    Label("知更鸟 · 私人收件箱", systemImage: "lock.fill").font(.title3.weight(.semibold))
                }
            }
        }
    }
}

@MainActor
final class LocalStore: ObservableObject {
    @Published private(set) var data = Overview()
    @Published private(set) var model: ModelChoice?
    @Published private(set) var ready = false
    @Published private(set) var lastImport: LocalDrop.Outcome?
    @Published private(set) var lastScan: Date?
    @Published private(set) var today = InboxDay.number()
    @Published var issue: String?
    @Published var tab = 0
    @Published private(set) var batch = BatchStatus()
    @Published var testing = false
    lazy var runner = BatchRunner(library: library, changed: { [weak self] in self?.batch = $0 },
                                  saved: { [weak self] in await self?.load(scan: false) })
    private var refreshID = UUID()
    let library = LocalLibrary.shared
    private var locked = false
    private var watching = false
    private var retry = IntakeRetry()
    private var retryJob: Task<Void, Never>?
    @Published private(set) var retryDelay: Int?
    @Published private(set) var scanError = false

    func pauseIntake() {
        watching = false
        stopRetry()
    }
    private func stopRetry() {
        retryJob?.cancel(); retryJob = nil
        retryDelay = nil; retry = IntakeRetry()
    }
    private func scheduleRetry(_ needed: Bool) {
        guard needed, watching else { stopRetry(); return }
        guard retryJob == nil, let delay = retry.next(needed: true) else { return }
        retryDelay = delay
        retryJob = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, self.watching, !Task.isCancelled else { return }
            self.retryJob = nil; self.retryDelay = nil
            await self.load(automatic: true)
        }
    }
    func trial(_ value: CaptureTrial?) async {
        do { try await library.setTrial(value); await load(scan: false) }
        catch { issue = Self.message(error) }
    }
    func discard(_ problem: LocalDrop.Problem) async {
        do { try await library.discard(problem); await load() }
        catch { await load(); issue = "文件已改变或无法删除，请重新检查。" }
    }
    func checkSamples(_ count: Int) async throws {
        do { try await library.selfCheck(count: count); await load() }
        catch { await load(); throw error }
    }

    func releaseCache(lock: Bool = false) {
        if lock {
            locked = true
            refreshID = UUID()
            data = Overview(); ready = false; lastImport = nil
            runner.stop(reset: true); model = nil
            Task { await library.cancel() }
        }
        Task { await library.releaseCache() }
    }
    static func message(_ error: Error) -> String {
        (error as? LocalIssue ?? LocalIssue.storage).localizedDescription
    }
    func load(scan: Bool = true, automatic: Bool = false) async {
        guard !locked else { return }
        if scan && !automatic { stopRetry() }
        let id = UUID()
        refreshID = id
        do {
            let page = try await library.refresh(importFiles: scan)
            guard !locked else { return }
            if scan {
                scanError = page.issue == .storage
                if !scanError { lastImport = page.outcome; lastScan = page.overview.intake.lastCheck }
                scheduleRetry(scanError || page.outcome.retryable)
            }
            guard refreshID == id else { return }
            data = page.overview
            today = InboxDay.number()
            model = page.choice
            if !automatic || !scanError { issue = page.issue?.localizedDescription }
            ready = true
        } catch {
            guard refreshID == id else { return }
            if scan { scanError = true; scheduleRetry(true) }
            if !automatic { issue = Self.message(error) }
        }
    }
    func observeFiles() async {
        locked = false
        watching = true
        // Observe before scanning even when older broken files are still present.
        // On first launch the directory may not exist until the scan creates it.
        let existingWatch = DropWatch()
        await load()
        guard !Task.isCancelled, let watch = existingWatch ?? DropWatch() else { return }
        defer { withExtendedLifetime(watch) {} }
        if existingWatch == nil, (try? await library.hasPendingFiles()) == true { await load(automatic: true) }
        for await _ in watch.changes {
            do {
                try await Task.sleep(for: .milliseconds(380))
                guard !Task.isCancelled else { return }
                if try await library.hasPendingFiles() || lastImport?.failed ?? 0 > 0 { await load(automatic: true) }
            } catch is CancellationError { return }
            catch { scanError = true; scheduleRetry(true) }
        }
    }
    func delete(_ id: String) {
        runner.stop(reset: true)
        Task {
            do { try await library.delete(id); await load(scan: false) }
            catch { issue = Self.message(error) }
        }
    }
    private var archiveStarted = false
    func receiveArchiveIfRequested() async {
        let prefix = "notifybird-transfer-"
        guard !archiveStarted, let argument = ProcessInfo.processInfo.arguments.dropFirst().first(where: { $0.hasPrefix(prefix) }) else { return }
        archiveStarted = true
        do {
            try await library.receiveArchive(String(argument.dropFirst(prefix.count)))
            await load(scan: false)
        } catch is CancellationError {
            archiveStarted = false
        } catch { issue = "通知迁入未完成，请重试。已保存的消息不会被覆盖。" }
    }
    func applyRetention(_ change: RetentionChange) async {
        do {
            runner.stop(reset: true)
            try await library.applyRetention(change)
            await load()
        } catch {
            await load(scan: false)
            issue = Self.message(error)
        }
    }
    func configure(_ value: ModelCredential?) async throws {
        runner.stop()
        try await library.setCredential(value)
        await load(scan: false)
    }
    func clear(all: Bool) async {
        do {
            runner.stop(reset: true)
            try await library.clear(all)
            if all { stopRetry(); lastImport = nil; lastScan = nil; scanError = false }
            await load(scan: false)
        } catch { issue = Self.message(error) }
    }
    func start(_ mode: BatchMode, day: Int) {
        guard !testing, !locked, let model else { return }
        runner.start(day: day, mode: mode, revision: model.revision)
    }
    func watches(_ key: String) -> Bool { data.watched.contains { $0.id == key } }
    func toggleWatch(_ key: String) {
        let enable = !watches(key)
        Task {
            do { try await library.setWatch(key, enabled: enable); await load(scan: false) }
            catch { issue = Self.message(error) }
        }
    }
}

@main
struct NotifyBirdApp: App {
    @AppStorage("theme") private var theme = "system"
    @StateObject private var store = LocalStore()
    @StateObject private var security = InboxSecurity()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            Group {
                if security.locked {
                    UnlockInbox()
                } else {
                    TabView(selection: $store.tab) {
                        GroupsView().tabItem { Label("分组", systemImage: "rectangle.stack") }.tag(0)
                        LocalBrief().tabItem { Label("简报", systemImage: "sun.horizon") }.tag(1)
                        LocalSettings().tabItem { Label("设置", systemImage: "slider.horizontal.3") }.tag(2)
                    }
                }
            }
            .environmentObject(store)
            .environmentObject(security)
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .tint(Color(red: 0.035, green: 0.43, blue: 0.86))
            .preferredColorScheme(theme == "dark" ? .dark : theme == "light" ? .light : nil)
            .privacySensitive()
            .privateWhenInactive()
            .onChange(of: phase) { _, newPhase in
                if newPhase == .background {
                    store.runner.pause()
                    security.lockIfNeeded()
                    if security.locked { store.releaseCache(lock: true) }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                store.releaseCache()
            }
            .task(id: phase == .active && !security.locked) {
                if phase == .active && !security.locked { await store.observeFiles() }
                else { store.pauseIntake() }
            }
            .task(id: phase == .active && !security.locked) {
                if phase == .active && !security.locked { await store.receiveArchiveIfRequested() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .localNoticeSaved)) { _ in
                if phase == .active && !security.locked { Task { await store.load(scan: false) } }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                if phase == .active && !security.locked { Task { await store.load() } }
            }
            .alert("知更鸟", isPresented: Binding(get: { store.issue != nil }, set: { if !$0 { store.issue = nil } })) {
                Button("关闭", role: .cancel) {}
            } message: { Text(store.issue ?? "") }
        }
    }
}

struct PageRequest: Equatable {
    let revision: UUID
    let key: String
}

// No stale page from a previous generation is presented after removal or expiry.
struct OnDemand<Value: Sendable, Content: View>: View {
    @EnvironmentObject private var store: LocalStore
    let key: String
    let revision: UUID?
    let read: (LocalLibrary) async throws -> Value
    @ViewBuilder let content: (Value) -> Content
    @State private var loaded: PageRequest?
    @State private var result: Value?
    @State private var failure: String?
    init(_ key: String, revision: UUID? = nil, read: @escaping (LocalLibrary) async throws -> Value,
         @ViewBuilder content: @escaping (Value) -> Content) {
        self.key = key; self.revision = revision; self.read = read; self.content = content
    }
    var body: some View {
        let request = PageRequest(revision: revision ?? store.data.revision, key: key)
        Group {
            if loaded == request, let result { content(result) }
            else if let failure { Text(failure).foregroundStyle(.secondary) }
            else { ProgressView() }
        }.task(id: request) {
            guard loaded != request else { return }
            failure = nil; result = nil; loaded = nil
            do {
                let value = try await read(store.library)
                try Task.checkCancellation()
                guard request.revision == (revision ?? store.data.revision) else { return }
                result = value; loaded = request
            } catch is CancellationError {} catch { failure = LocalStore.message(error) }
        }
    }
}

private struct GroupsView: View {
    @EnvironmentObject private var store: LocalStore
    @State private var query = ""
    @State private var matches = Matches()
    @State private var active: PageRequest?
    @State private var visible: [GroupPreview] = []
    @State private var scanning = false
    @State private var more = false
    private var request: PageRequest { PageRequest(revision: store.data.revision, key: query.trimmed) }

    private func update(_ ticket: PageRequest) async {
        if active == ticket && !scanning && matches.watermark == store.data.watermark { return }
        let page = store.data
        let reuse = active?.key == ticket.key && matches.epoch == page.scope.reset
        let result = reuse ? matches : Matches(epoch: page.scope.reset, watermark: page.watermark)
        matches = result; active = ticket; more = false
        scanning = !ticket.key.isEmpty && !result.complete
        do {
            if ticket.key.isEmpty {
                if reuse && visible.count > 40 {
                    let changes = try await store.library.changedGroups(from: result.watermark, through: page.watermark)
                    guard !Task.isCancelled, request == ticket else { return }
                    visible = GroupPreview.merged(visible, changes, limit: max(visible.count, 40))
                } else { visible = page.groups }
            } else {
                if !reuse { visible = []; try await Task.sleep(for: .milliseconds(250)) }
                var published = ContinuousClock.now
                while !result.complete {
                    try Task.checkCancellation()
                    let chunk = try await store.library.search(ticket.key, after: result.cursor, through: result.watermark)
                    guard matches === result, request == ticket, !Task.isCancelled else { return }
                    result.include(chunk.hits); result.cursor = chunk.next; result.complete = chunk.next == nil
                    if result.complete || published.duration(to: .now) > .milliseconds(140) {
                        visible = result.visible; published = .now
                    }
                }
                if result.watermark != page.watermark {
                    let hits = try await store.library.matches(ticket.key, from: result.watermark, through: page.watermark)
                    guard matches === result, request == ticket, !Task.isCancelled else { return }
                    if !hits.isEmpty { result.merge(hits); visible = result.visible }
                }
            }
            result.watermark = page.watermark; scanning = false
        } catch is CancellationError {} catch {
            if matches === result { scanning = false; active = nil; store.issue = LocalStore.message(error) }
        }
    }
    private func nextPage() async {
        guard !more, let last = visible.last else { return }
        let ticket = request, result = matches
        more = true
        defer { if matches === result { more = false } }
        do {
            if ticket.key.isEmpty {
                let extra = try await store.library.groups(after: Position(last.first))
                guard request == ticket, matches === result else { return }
                visible.append(contentsOf: extra)
            } else {
                try await result.more(store.library)
                guard request == ticket, matches === result else { return }
                visible = result.visible
            }
        } catch { store.issue = LocalStore.message(error) }
    }
    private func row(_ group: GroupPreview) -> some View {
        NavigationLink { ThreadView(key: group.id, title: group.first.sender) } label: {
            GroupRow(group: group, watched: store.watches(group.id))
        }.contextMenu { WatchButton(key: group.id) }
    }
    var body: some View {
        let ticket = request
        let same = active?.key == ticket.key && matches.epoch == store.data.scope.reset
        let groups = same ? visible : (ticket.key.isEmpty ? store.data.groups : [])
        let count = ticket.key.isEmpty ? store.data.threads : (same ? matches.total : 0)
        let pinned = ticket.key.isEmpty ? store.data.watched : []
        let pinnedIDs = Set(pinned.map(\.id))
        NavigationStack {
            List {
                if let latest = store.data.latest {
                    let stale = latest.date.timeIntervalSinceNow < -86400
                    let receipt = [store.data.intake.lastFile, store.data.intake.lastAction].compactMap { $0 }.max()
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("来源最近记录：\(displayTimestamp(latest.date))").font(.footnote.weight(.medium))
                            if stale {
                                Text("最近 24 小时没有新记录。可以在设置中查看各应用的收集时间。")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else if let receipt {
                                Text("最近收集：\(displayTimestamp(receipt))").font(.caption).foregroundStyle(.secondary)
                            }
                        }.foregroundStyle(stale ? Color.orange : Color.primary)
                    }
                }
                if store.scanError || (store.lastImport?.failed ?? 0) > 0 {
                    NavigationLink { IntakeDiagnostics() } label: {
                        Label(store.scanError ? "无法检查收集目录" : "\(store.lastImport?.failed ?? 0) 个文件未处理，查看原因", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).font(.footnote)
                    }
                }
                if let trial = store.data.intake.trial {
                    NavigationLink { IntakeDiagnostics() } label: {
                        Label("通知验收 · \(store.data.progress.unique.count)/\(trial.goal) 条", systemImage: "checklist")
                    }
                }
                if !pinned.isEmpty {
                    Section("特别关注") { ForEach(pinned) { group in row(group) } }
                }
                Section {
                    ForEach(groups.filter { !pinnedIDs.contains($0.id) }) { group in row(group) }
                    if groups.count < count && active == ticket {
                        Button("加载更多分组") { Task { await nextPage() } }.disabled(more)
                    }
                    if !store.ready || scanning || !same {
                        HStack { Spacer(); ProgressView("正在读取…"); Spacer() }.padding()
                    } else if groups.isEmpty {
                        ContentUnavailableView(query.trimmed.isEmpty ? "暂无消息" : "未找到匹配的消息", systemImage: "tray",
                            description: Text(query.trimmed.isEmpty ? "收到通知后会在这里显示。" : "请更换搜索词，或清空搜索框。"))
                        if store.data.total == 0 {
                            NavigationLink { CaptureGuide() } label: { Label("本机收集指南", systemImage: "bolt.circle") }
                        }
                    }
                } header: {
                    HStack { Text("消息分组"); Spacer(); if store.ready { Text("共 \(count) 组") } }
                } footer: {
                    if store.ready {
                        let policy = store.data.retention
                        Text(policy == .forever ? "仅保存在本机，不自动清除。" : "本机保留最近 \(policy.rawValue) 天。")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("分组")
            .task(id: ticket) { await update(ticket) }
            .searchable(text: $query, prompt: "搜索发送者、正文或应用")
            .refreshable { await store.load() }
        }
    }
}

private func displayTimestamp(_ date: Date) -> String {
    date.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().locale(Locale(identifier: "zh_CN")))
}

private struct WatchButton: View {
    @EnvironmentObject private var store: LocalStore
    let key: String
    var body: some View {
        let active = store.watches(key)
        Button { store.toggleWatch(key) } label: {
            Label(active ? "取消特别关注" : "特别关注", systemImage: active ? "star.fill" : "star")
        }
    }
}

private struct GroupRow: View {
    let group: GroupPreview
    let watched: Bool
    var body: some View {
        let notice = group.first
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                if watched { Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel("特别关注") }
                Text(verbatim: notice.app).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("\(group.count)条").font(.caption).foregroundStyle(.secondary)
            }
            Text(verbatim: notice.sender).font(.headline)
            Text(verbatim: notice.body).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
            HStack {
                Spacer()
                Text(notice.date, format: .dateTime.month().day().hour().minute()).font(.caption2).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 7)
    }
}

private struct NoticeRow: View {
    let notice: Entry
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(verbatim: notice.app).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                Text(notice.date, format: .dateTime.month().day().hour().minute()).font(.caption2).foregroundStyle(.secondary)
            }
            Text(verbatim: notice.title.isEmpty ? notice.sender : notice.title).font(.headline).lineLimit(2)
            if !notice.title.isEmpty && notice.sender != notice.title {
                Text(verbatim: notice.sender).font(.caption).foregroundStyle(.secondary)
            }
            Text(verbatim: notice.body).font(.subheadline).foregroundStyle(.secondary)
            Text(notice.kind.rawValue).font(.caption2).foregroundStyle(.secondary)
        }.padding(.vertical, 7)
    }
}

struct ThreadView: View {
    @EnvironmentObject private var store: LocalStore
    let key, title: String
    @State private var cursors: [Position] = []
    @State private var generation: UUID?
    var body: some View {
        let revision = store.data.scope.reset
        let page = generation == revision ? cursors.count : 0
        let cursor = page == 0 ? nil : cursors.last
        // The current historical page stays anchored on new arrivals. Older
        // pages are keyed by the actual boundary, not by a shifting offset.
        OnDemand("\(key)\0\(cursor?.id ?? "")", revision: page == 0 ? store.data.scope.thread(key) : revision,
                 read: { try await $0.messages(key, after: cursor) }) { result in
            let (items, count, hasOlder) = result
            List {
                if let first = items.first {
                    Section {
                        Text("\(first.app) · \(count)条消息").font(.footnote).foregroundStyle(.secondary)
                        if page > 0 { Button("查看较新消息") { _ = cursors.popLast() } }
                    }
                    ForEach(items) { item in
                        NavigationLink { EntryDetail(id: item.id) } label: { NoticeRow(notice: item) }
                    }
                    if hasOlder, let last = items.last {
                        Button("查看更早消息") {
                            if generation != revision { cursors = []; generation = revision }
                            cursors.append(Position(last))
                        }
                    }
                } else { Text("本组已没有通知。").foregroundStyle(.secondary) }
            }.refreshable { await store.load() }
        }.navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { WatchButton(key: key) } }
    }
}

struct EntryDetail: View {
    @EnvironmentObject private var store: LocalStore
    @Environment(\.dismiss) private var dismiss
    @State private var deleting = false
    let id: String
    var body: some View {
        OnDemand(id, revision: store.data.scope.reset, read: { try await $0.entry(id) }) { item in
            List {
                if let item {
                    Section {
                        Text(verbatim: item.title.isEmpty ? item.sender : item.title).font(.title2.bold()).textSelection(.enabled)
                        Text(verbatim: item.app)
                    }
                    Section("原始通知") { Text(verbatim: item.body).textSelection(.enabled) }
                    Section("消息信息") {
                        LabeledContent("发送者", value: item.sender)
                        LabeledContent("类别", value: item.kind.rawValue)
                        LabeledContent("通知时间", value: displayTimestamp(item.date))
                        LabeledContent("收集方式", value: item.source.rawValue)
                    }.font(.footnote)
                    Section { Button("删除通知", role: .destructive) { deleting = true } }
                } else { Text("这条通知已不在本机收件箱。") }
            }
        }.navigationTitle("通知详情").navigationBarTitleDisplayMode(.inline)
        .alert("永久删除这条通知？", isPresented: $deleting) {
            Button("删除", role: .destructive) { store.delete(id); dismiss() }
            Button("取消", role: .cancel) {}
        } message: { Text("删除会同步移除以这条消息为依据的解读。") }
    }
}
