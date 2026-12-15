import SwiftUI

private struct Channel: Identifiable {
    let app: String
    let people: [Conversation]
    var id: String { app }
    var count: Int { people.reduce(0) { $0 + $1.entries.count } }
    var titles: String { people.map { "\($0.first.sender)（\($0.entries.count)）" }.joined(separator: "、") }
    var color: Color { sourceColor(app) }
}

private func sourceColor(_ app: String) -> Color {
    switch app {
    case "QQ": return .blue
    case "微信": return .green
    case "抖音": return .pink
    default: return .teal
    }
}

private struct SourceBadge: View {
    let app: String
    var body: some View {
        Text(verbatim: app).font(.caption.bold()).padding(.horizontal,7).padding(.vertical,4)
            .background(sourceColor(app).opacity(0.14),in:RoundedRectangle(cornerRadius:6))
    }
}

struct LocalBrief: View {
    @EnvironmentObject private var store: LocalStore
    @State private var selectedDate: Int?
    private var day: Int {
        get { max(0, store.today - (selectedDate ?? store.today)) }
        nonmutating set { selectedDate = newValue <= 0 ? nil : store.today - newValue }
    }
    @State private var filter: String?
    @State private var pickingDate = false
    @State private var loaded: PageRequest?
    @State private var snapshot = DailyPage()
    @State private var grouped: [Channel] = []
    @State private var epoch: UUID?
    @State private var contentClock: UUID?
    private var request: PageRequest? {
        guard store.ready else { return nil }
        return PageRequest(revision: store.data.scope.day(date), key: String(date))
    }
    private var earliest: Int {
        min(store.today, store.data.retention.cutoff(today: store.today) ?? store.data.earliest ?? store.today)
    }
    private var date: Int { max(earliest, store.today - day) }
    private var dayName: String { day == 0 ? "今天" : day == 1 ? "昨天" : "\(day) 天前" }
    private func channels(_ items: [Entry]) -> [Channel] {
        let bySource = Dictionary(grouping: items, by: \.app)
        let first = ["QQ", "微信", "抖音"]
        let order = first + bySource.keys.filter { !first.contains($0) }.sorted()
        return order.compactMap { name in
            guard let rows = bySource[name] else { return nil }
            return Channel(app: name, people: Conversation.grouped(rows))
        }
    }
    var body: some View {
        let ticket = request
        let current = ticket != nil && loaded?.key == ticket?.key && epoch == store.data.scope.reset
        let items = current ? snapshot.entries : []
        let apps = current ? grouped : []
        NavigationStack {
            List {
                Section { calendar }
                    .listRowBackground(Color.clear).listRowInsets(EdgeInsets(top:0,leading:0,bottom:0,trailing:0))
                if store.batch.running && items.isEmpty { BatchProgress() }
                if !current { ProgressView() }
                else if items.isEmpty {
                    ContentUnavailableView("这天没有通知",systemImage:"bubble.left.and.text.bubble.right")
                        .listRowBackground(Color.clear)
                } else {
                    overview(apps, items)
                    ForEach(apps) { channel in
                        if filter == nil || filter == channel.app {
                            ForEach(channel.people) { group in
                                DailyGroup(group: group, saved: snapshot.readings[group.first.reportID],
                                           failed: snapshot.failed.contains(group.first.reportID)).id(group.first.reportID)
                            }
                        }
                    }
                }
            }
            .listSectionSpacing(14)
            .contentMargins(.top,5,for:.scrollContent)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("简报")
            .navigationDestination(isPresented: $configure) { ModelEditor() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if day != 0 { ToolbarItem(placement:.topBarLeading) { Button("今天") {day=0} } }
            }
            .sheet(isPresented: $pickingDate) {
                NavigationStack {
                    DatePicker("消息日期", selection: Binding(
                        get: { InboxDay.start(date) },
                        set: { day = max(0, store.today - InboxDay.number($0)) }
                    ), in: InboxDay.start(earliest)...InboxDay.start(store.today + 1).addingTimeInterval(-1), displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .environment(\.timeZone, TimeZone(secondsFromGMT: 28800)!)
                    .padding(.horizontal)
                    .navigationTitle("选择日期 · 北京时间").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { pickingDate = false } } }
                }.privateWhenInactive()
            }
            .onChange(of: earliest) { _, first in day = min(day, store.today - first) }
            .onChange(of: date) { _, _ in filter = nil }
            .onChange(of: apps.map(\.app)) { _, names in
                if current, let filter, !names.contains(filter) { self.filter = nil }
            }
            .task(id: store.tab == 1 ? ticket : nil) {
                guard store.tab == 1, let ticket else { return }
                guard ticket != loaded else { return }
                do {
                    let scope = store.data.scope
                    let content = scope.contentDay(date)
                    let result = try await store.library.daily(date)
                    guard !Task.isCancelled, request == ticket else { return }
                    if contentClock != content || loaded?.key != ticket.key { grouped = channels(result.entries) }
                    epoch = scope.reset; contentClock = content
                    snapshot = result; loaded = ticket
                } catch { store.issue = LocalStore.message(error) }
            }
            .refreshable { await store.load() }
        }
    }
    private var calendar: some View {
        HStack {
            Button { day += 1 } label: { Image(systemName:"chevron.left").frame(width:44,height:44) }
                .disabled(date <= earliest).accessibilityLabel("前一天")
            Spacer()
            Button { pickingDate = true } label: {
                VStack(spacing:2) {
                    Text(InboxDay.format(InboxDay.start(date), day > 180 ? "yyyy年M月d日" : "M月d日") + " · " + dayName)
                        .font(.headline).foregroundStyle(.primary)
                }
            }.buttonStyle(.plain).accessibilityHint("选择消息日期")
            Spacer()
            Button { day -= 1 } label: { Image(systemName:"chevron.right").frame(width:44,height:44) }
                .disabled(day <= 0).accessibilityLabel("后一天")
        }.buttonStyle(.borderless)
    }
    private func overview(_ apps: [Channel], _ items: [Entry]) -> some View {
        let people = apps.flatMap(\.people)
        return Section {
            HStack {
                Label("消息总览",systemImage:"chart.bar.fill").font(.headline)
                Spacer()
                Text("\(people.count) 位 · \(items.count) 条").font(.subheadline).foregroundStyle(.secondary)
            }.padding(.vertical,3)
            ForEach(apps) { channel in
                if channel.count > 0 {
                    Button { filter = filter == channel.app ? nil : channel.app } label: {
                        HStack(alignment:.firstTextBaseline,spacing:10) {
                            HStack(spacing:6) {
                                Circle().fill(channel.color).frame(width:8,height:8)
                                Text(channel.app).font(.subheadline.weight(.semibold))
                            }
                            Text(channel.titles).font(.subheadline).lineSpacing(4).multilineTextAlignment(.leading)
                                .lineLimit(filter == channel.app ? nil : 3).frame(maxWidth:.infinity,alignment:.leading)
                            if filter == channel.app { Image(systemName:"checkmark.circle.fill").foregroundStyle(.tint) }
                            else { Text("\(channel.count)").monospacedDigit().font(.footnote.weight(.medium)).foregroundStyle(.secondary) }
                        }.contentShape(Rectangle()).padding(.vertical,3)
                    }.buttonStyle(.plain).accessibilityHint("点按筛选该应用，再次点按显示全部")
                }
            }
            if store.batch.running {
                BatchProgress()
            } else {
                HStack(spacing: 12) {
                    if filter != nil {
                        Button("全部应用") { filter = nil }.buttonStyle(.borderless)
                    }
                    if store.batch.day == date, let note = store.batch.note {
                        Text(note).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer(minLength: 0)
                    if store.model == nil {
                        Button { configure = true } label: { interpretLabel }
                    } else {
                        Button { store.start(.pending(app: filter), day: date) } label: { interpretLabel }
                            .disabled(store.testing || request != loaded)
                    }
                }.font(.subheadline).buttonStyle(.borderless)
            }
        }
    }
    @State private var configure = false
    private var interpretLabel: some View {
        Label("解读", systemImage: "sparkles").font(.subheadline.weight(.semibold))
            .frame(minHeight: 40).contentShape(Rectangle())
    }
}

private struct DailyGroup: View {
    @EnvironmentObject private var store: LocalStore
    let group: Conversation
    let saved: SavedReading?
    let failed: Bool
    private var key: String { group.first.reportID }
    private var busy: Bool { store.batch.current == key }
    var body: some View {
        let first = group.first
        let problem = store.batch.failures[key] ?? (failed ? "上次解读未成功。" : nil)
        Section {
            VStack(alignment:.leading,spacing:13) {
                HStack(alignment:.firstTextBaseline,spacing:9) {
                    if store.watches(group.id) { Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel("特别关注") }
                    SourceBadge(app: first.app)
                    Text(verbatim: first.sender).font(.headline).textSelection(.enabled)
                    Spacer(minLength:1)
                    Text("\(group.entries.count) 条").font(.subheadline.weight(.medium)).foregroundStyle(.secondary).fixedSize()
                }
                if let saved {
                    let count = group.entries.count - saved.basis.count
                    if count > 0 {
                        Label("另有 \(count) 条新消息未纳入本次解读", systemImage: "text.bubble").font(.footnote).foregroundStyle(.secondary)
                    }
                    ReadingBody(saved: saved)
                } else {
                    let excerpts = LocalDigest.excerpts(group.entries)
                    VStack(alignment:.leading,spacing:7) {
                        ForEach(excerpts) { quote in
                            Text(verbatim: quote.text).font(.subheadline).textSelection(.enabled)
                        }
                    }
                }
                if let failure = problem, !busy {
                    Text(failure + (saved == nil ? "" : " 已保留上次解读。"))
                        .font(.footnote).foregroundStyle(.orange)
                }
                if store.model != nil {
                    if busy {
                        HStack { ProgressView().controlSize(.small); Text("正在解读…").font(.footnote) }
                    } else if saved != nil || problem != nil {
                        Button { store.start(.single(key), day: first.day) } label: {
                            Label(saved == nil ? "重试解读" : "重新解读", systemImage: "arrow.clockwise")
                        }.buttonStyle(.borderless).font(.subheadline.weight(.medium))
                            .disabled(store.batch.running || store.testing)
                    }
                }
            }.padding(.vertical,7).listRowSeparator(.hidden,edges:.top)
            NavigationLink {
                DayMessages(key: key)
            } label: {
                HStack {
                    Text("查看当天消息").foregroundStyle(.tint); Spacer()
                    Text("最近 " + InboxDay.format(first.date, "HH:mm")).monospacedDigit().foregroundStyle(.secondary)
                }.font(.footnote)
            }
        }
    }
}

private struct ReadingBody: View {
    let saved: SavedReading
    private let tints: [Color] = [.teal,.indigo,.orange,.pink]
    var body: some View {
        let a = saved.result
        Text(verbatim: a.summary).font(.body).lineSpacing(3).textSelection(.enabled)
        if !a.emotions.isEmpty {
            VStack(alignment:.leading,spacing:7) {
                let labels = a.emotions.map { "\($0.label) \($0.percent)%" }.joined(separator:"  ·  ")
                Text("\(Text("情绪").fontWeight(.semibold))  \(labels)")
                GeometryReader { proxy in
                    HStack(spacing:0) {
                        ForEach(Array(a.emotions.enumerated()),id:\.offset) { i, e in
                            tints[i % tints.count].frame(width: proxy.size.width * min(1, max(0, CGFloat(e.percent) / 100)))
                        }
                    }.frame(width: proxy.size.width, alignment: .leading).clipShape(Capsule())
                }.frame(height:6).accessibilityHidden(true)
            }.font(.subheadline)
        }
        if let need = a.need { inference("可能的需求",need) }
        if let thought = a.thought { inference("可能的想法",thought) }
        if !a.evidence.isEmpty {
            HStack(spacing:9) {
                RoundedRectangle(cornerRadius:2).fill(.tertiary).frame(width:3)
                Text("“\(a.evidence)”").font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
            }.fixedSize(horizontal:false,vertical:true)
        }
        let time = InboxDay.format(saved.created, "M月d日 HH:mm") + " 解读 · "
        Label(time + "AI 参考了 \(saved.included) 条通知" + (saved.shortened ? " · 正文有节选" : ""),systemImage:"sparkles")
            .font(.caption).foregroundStyle(.secondary)
    }
    private func inference(_ title: String, _ estimate: Reading.Guess) -> some View {
        VStack(alignment:.leading,spacing:4) {
            HStack(spacing:6) {
                Text(title).font(.subheadline.weight(.semibold))
                Text("\(estimate.score)%").font(.caption.weight(.medium)).monospacedDigit().foregroundStyle(.secondary)
            }
            Text(verbatim: estimate.text).font(.subheadline).lineSpacing(2).textSelection(.enabled)
        }
    }
}

private struct DayMessages: View {
    @EnvironmentObject private var store: LocalStore
    let key: String
    @State private var offset = 0
    var body: some View {
        OnDemand(key, revision: store.data.scope.group(key), read: { try await $0.detail(key) }) { entries in
            let items = entries.reversed()
            let start = min(offset, max(0, (items.count - 1) / 40 * 40))
            List {
                if let first = items.first {
                    Section {
                        ForEach(Array(items.dropFirst(start).prefix(40))) { item in
                            NavigationLink { EntryDetail(id:item.id) } label: {
                                VStack(alignment:.leading,spacing:6) {
                                    Text(InboxDay.format(item.date,"HH:mm")).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    Text(verbatim:item.body).font(.subheadline)
                                }.padding(.vertical,4)
                            }
                        }
                        if items.count > 40 {
                            HStack {
                                Button("上一页") { offset = max(0, start - 40) }.disabled(start == 0)
                                Spacer(); Text("第 \(start / 40 + 1) 页").font(.footnote); Spacer()
                                Button("下一页") { offset = start + 40 }.disabled(start + 40 >= items.count)
                            }.buttonStyle(.borderless)
                        }
                    } header: { Text("\(first.app) · " + InboxDay.format(first.date, "yyyy-MM-dd") + " · 北京时间") }
                } else { Text("这一天没有通知。").foregroundStyle(.secondary) }
            }
            .navigationTitle(items.first?.sender ?? "当天消息").navigationBarTitleDisplayMode(.inline)
            .refreshable { await store.load() }
        }
    }
}
