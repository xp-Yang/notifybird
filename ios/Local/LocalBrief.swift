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
    @State private var day = 0
    @State private var filter: String?
    @State private var showingControls = false
    @State private var pickingDate = false
    @State private var loaded: PageRequest?
    @State private var snapshot = DailyPage()
    private var request: PageRequest? {
        guard store.tab == 1, store.ready else { return nil }
        return PageRequest(revision: store.data.revision, key: String(date))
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
        let current = ticket != nil && loaded == ticket
        let items = current ? snapshot.entries : []
        let apps = channels(items)
        NavigationStack {
            List {
                Section { calendar }
                    .listRowBackground(Color.clear).listRowInsets(EdgeInsets(top:0,leading:0,bottom:0,trailing:0))
                if !current { ProgressView() }
                else if items.isEmpty {
                    ContentUnavailableView("这天没有通知",systemImage:"bubble.left.and.text.bubble.right",
                        description:Text("可切换日期，或到设置查看通知来源。"))
                        .listRowBackground(Color.clear)
                } else {
                    overview(apps, items)
                    ForEach(apps) { channel in
                        if filter == nil || filter == channel.app {
                            ForEach(channel.people) { group in
                                DailyGroup(group: group, saved: snapshot.readings[group.first.reportID],
                                           versionCount: snapshot.counts[group.first.reportID] ?? 0).id(group.first.reportID)
                            }
                        }
                    }
                    Section {
                        Text("按通知中显示的名称分组，同名或群聊可能合并。只统计本机收到的通知，不代表完整聊天记录。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }.listRowBackground(Color.clear)
                }
            }
            .listSectionSpacing(14)
            .contentMargins(.top,5,for:.scrollContent)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("iPhone 通知日报")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if day != 0 { ToolbarItem(placement:.topBarLeading) { Button("今天") {day=0} } }
                ToolbarItem(placement:.topBarTrailing) {
                    Button { showingControls = true } label: { Image(systemName:"slider.horizontal.3") }
                        .accessibilityLabel("日报设置")
                }
            }
            .sheet(isPresented:$showingControls) { ReportControls().privateWhenInactive() }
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
            .task(id: ticket) {
                guard let ticket else { snapshot = DailyPage(); loaded = nil; return }
                guard ticket != loaded else { return }
                do {
                    let result = try await store.library.daily(date)
                    guard !Task.isCancelled, request == ticket else { return }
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
                    Text("北京时间").font(.caption2).foregroundStyle(.secondary)
                }
            }.buttonStyle(.plain).accessibilityHint("选择消息日期")
            Spacer()
            Button { day -= 1 } label: { Image(systemName:"chevron.right").frame(width:44,height:44) }
                .disabled(day <= 0).accessibilityLabel("后一天")
        }.buttonStyle(.borderless)
    }
    private func overview(_ apps: [Channel], _ items: [Entry]) -> some View {
        let people = apps.flatMap(\.people)
        let complete = people.filter { snapshot.readings[$0.first.reportID] != nil }.count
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
            if let filter { Button("已筛选\(filter) · 显示全部应用") { self.filter = nil }.font(.footnote) }
            if store.model == nil {
                Button { showingControls = true } label: {
                    Label("开启每日 AI 解读",systemImage:"sparkles").font(.subheadline.weight(.medium))
                }
            } else {
                HStack(spacing:8) {
                    if store.analyzing != nil { ProgressView().controlSize(.small) }
                    else { Image(systemName:"sparkles").foregroundStyle(.tint) }
                    Text(complete > 0 ? "已解读 \(complete) 位" : "仅显示消息原文").foregroundStyle(.secondary)
                    Spacer()
                    if store.data.versionCount > 0 {
                        NavigationLink("解读历史") { ReadingHistory() }.foregroundStyle(.tint)
                    }
                }.font(.subheadline)
            }
        } footer: {
            if complete > 0 {
                Text("情绪占比只描述语气。需求和想法是 AI 推测，百分比表示模型的把握程度，并非心理测量。")
                    .font(.caption)
            }
        }
    }
}

private struct ReportControls: View {
    @EnvironmentObject private var store: LocalStore
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("模型", value: store.model?.model ?? "未配置")
                    if let model = store.model { LabeledContent("发送至", value: model.endpoint) }
                    NavigationLink { ModelEditor() } label: { Label("AI 模型配置",systemImage:"sparkles") }
                } footer: {
                    Text("仅当你选中发送者、预览并确认后才会发送一次。新消息不会自动触发解读。")
                }
                Section {
                    NavigationLink { SourceSettingsView() } label: { Label("通知来源",systemImage:"square.stack.3d.up") }
                    if store.data.versionCount > 0 {
                        NavigationLink { ReadingHistory() } label: { Label("解读历史",systemImage:"clock.arrow.circlepath") }
                    }
                } footer: {
                    Text("支持 QQ、微信和抖音。每人每天最多取 48 条正文片段，超出时按时间均匀抽取。不另附应用名、标题或发送者字段。正文仍可能含私人信息。")
                }
                Section {
                    Text("模型给出的百分比是对措辞和意图的估计，不是心理测量。依据不足时只展示摘要。")
                    Text("解读按发送者调用模型，更新或重试可能产生额外费用。成功后另存一版，关闭模型不删除已有解读。")
                }.font(.footnote).foregroundStyle(.secondary)
            }
            .navigationTitle("日报设置").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}

private struct DailyGroup: View {
    @EnvironmentObject private var store: LocalStore
    let group: Conversation
    let saved: SavedReading?
    let versionCount: Int
    @State private var preview: Preview?
    struct Preview: Identifiable {
        let id = UUID()
        let input: ReadingInput
        let model: ModelChoice
    }
    private var key: String { group.first.reportID }
    private var busy: Bool { store.analyzing == key }
    var body: some View {
        let first = group.first
        let input = store.model != nil || saved != nil ? ReadingInput(group.entries) : nil
        let remaining = input.flatMap { saved?.remaining(in: $0) }
        Section {
            VStack(alignment:.leading,spacing:13) {
                HStack(alignment:.firstTextBaseline,spacing:9) {
                    SourceBadge(app: first.app)
                    Text(verbatim: first.sender).font(.headline).textSelection(.enabled)
                    Spacer(minLength:1)
                    Text("\(group.entries.count) 条").font(.subheadline.weight(.medium)).foregroundStyle(.secondary).fixedSize()
                }
                if let saved {
                    if let count = remaining, count > 0 {
                        Label("另有 \(count) 条新消息未纳入本次解读", systemImage: "text.bubble").font(.footnote).foregroundStyle(.secondary)
                    }
                    ReadingBody(saved: saved)
                } else {
                    let excerpts = LocalDigest.excerpts(group.entries)
                    if excerpts.isEmpty {
                        Label("敏感内容已过滤", systemImage: "eye.slash").font(.subheadline).foregroundStyle(.secondary)
                    }
                    VStack(alignment:.leading,spacing:7) {
                        ForEach(excerpts) { quote in
                            Text(verbatim: quote.text).font(.subheadline).textSelection(.enabled)
                        }
                        if store.model == nil && ["QQ", "微信", "抖音"].contains(first.app) {
                            Text("未开启本应用的日报解读").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if store.failure?.group == key, let failure = store.failure {
                    Text(failure.message + (saved == nil ? "" : " 已保留上次解读。"))
                        .font(.footnote).foregroundStyle(.orange)
                }
                if let model = store.model, ["QQ", "微信", "抖音"].contains(first.app) {
                    if busy {
                        HStack {
                            ProgressView(); Text(saved == nil ? "正在解读…" : "正在生成新版，以上是上次解读").font(.footnote)
                            Spacer(); Button("取消") { store.cancel() }.buttonStyle(.borderless)
                        }
                    } else if let input, saved == nil || (remaining ?? 0) > 0 {
                        Button { preview = Preview(input: input, model: model) } label: {
                            Label(saved == nil ? "预览并解读" : "预览并生成新版", systemImage: "sparkles")
                        }.buttonStyle(.borderless).font(.subheadline.weight(.medium)).disabled(store.analyzing != nil)
                    } else if input == nil {
                        Text("仅整理原文 · 无符合条件的聊天片段").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.padding(.vertical,7).listRowSeparator(.hidden,edges:.top)
            if versionCount > 0 {
                NavigationLink { ReadingTimeline(key: key) } label: {
                    HStack {
                        Label("解读历史", systemImage: "clock.arrow.circlepath").foregroundStyle(.tint)
                        Spacer()
                        Text("\(versionCount) 版").foregroundStyle(.secondary).monospacedDigit()
                    }.font(.subheadline)
                }
            }
            NavigationLink {
                DayMessages(key: key)
            } label: {
                HStack {
                    Text("查看当天消息").foregroundStyle(.tint); Spacer()
                    Text("最近 " + InboxDay.format(first.date, "HH:mm")).monospacedDigit().foregroundStyle(.secondary)
                }.font(.footnote)
            }
        }.sheet(item: $preview) { value in
            SendPreview(input: value.input, model: value.model).privateWhenInactive()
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
                            tints[i % tints.count].frame(width:proxy.size.width * CGFloat(e.percent) / 100)
                        }
                    }.clipShape(Capsule())
                }.frame(height:6).accessibilityHidden(true)
            }.font(.subheadline)
        } else { Text("情绪线索不足").font(.footnote).foregroundStyle(.secondary) }
        if let need = a.need { inference("可能的需求",need) }
        if let thought = a.thought { inference("可能的想法",thought) }
        if a.need == nil && a.thought == nil {
            Text("没有足够依据判断意图").font(.footnote).foregroundStyle(.secondary)
        }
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
        OnDemand(key, read: { try await $0.detail(key, includeVersions: false) }) { snapshot in
            let items = snapshot.entries.reversed()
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
                      footer: { Text("按时间排列，点开可查看原文。这里也包含未参与 AI 解读的通知。") }
                } else { Text("这一天没有通知。").foregroundStyle(.secondary) }
            }
            .navigationTitle(items.first?.sender ?? "当天消息").navigationBarTitleDisplayMode(.inline)
            .refreshable { await store.load() }
        }
    }
}

private struct SendPreview: View {
    @EnvironmentObject private var store: LocalStore
    @Environment(\.dismiss) private var dismiss
    let input: ReadingInput
    let model: ModelChoice
    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("发送至", value: model.endpoint)
                    LabeledContent("模型", value: model.model)
                } footer: {
                    Text("只发送下方正文片段和固定解读要求，不另附应用名或发送者。片段本身可能含个人信息，服务商可能保存并计费。")
                }
                Section {
                    ForEach(input.lines.indices, id: \.self) { i in Text(verbatim: input.lines[i]).textSelection(.enabled) }
                } header: { Text("\(input.app) · \(input.sender) · \(input.lines.count) 条" + (input.shortened ? "（有节选）" : "")) }
                Section {
                    Button("确认发送并解读一次") { store.send(input, to: model); dismiss() }
                        .disabled(store.analyzing != nil || store.model != model)
                } footer: { Text("取消不会联网。验证成功后另存一版，过去的解读仍可查看。") }
            }.navigationTitle("核对发送内容").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
    }
}

// Only report identifiers cross navigation boundaries. On every redraw the
// selected version is resolved again, so revoked material cannot linger here.
struct ReadingHistory: View {
    @EnvironmentObject private var store: LocalStore
    @State private var rows: [ReportPreview] = []
    @State private var loaded: UUID?
    @State private var busy = false
    private func load(_ revision: UUID, after: ReportPreview? = nil) async {
        busy = true
        defer { if revision == store.data.revision { busy = false } }
        do {
            let page = try await store.library.reports(after: after)
            guard !Task.isCancelled, revision == store.data.revision else { return }
            if after == nil { rows = page } else { rows.append(contentsOf: page) }
            loaded = revision
        } catch { store.issue = LocalStore.message(error) }
    }
    var body: some View {
        let revision = store.data.revision
        List {
            if loaded != revision { ProgressView() }
            else if rows.isEmpty {
                ContentUnavailableView("暂无解读", systemImage: "clock.arrow.circlepath")
            } else {
                Section {
                    ForEach(rows) { row in
                        let report = row.report
                        let first = row.first
                        NavigationLink { ReadingTimeline(key: report.group) } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                HStack {
                                    SourceBadge(app: first.app)
                                    Text(verbatim: first.sender).font(.headline).lineLimit(1)
                                    Spacer()
                                    Text("\(row.count) 版")
                                        .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                                }
                                Text(verbatim: report.result.summary).font(.subheadline).lineLimit(2)
                                Text(InboxDay.format(InboxDay.start(report.day), "yyyy年M月d日") + " 的消息 · 最近解读 " + InboxDay.format(report.created, "M月d日 HH:mm"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }.padding(.vertical, 4)
                        }
                    }
                    if rows.count < store.data.reports, let last = rows.last {
                        Button("加载更多解读") { Task { await load(revision, after: last) } }.disabled(busy)
                    }
                } header: { Text("\(store.data.reports) 组 · 共 \(store.data.versionCount) 版") }
                  footer: { Text("按消息日期与分组保存。查看历史不会联网，移除模型配置后也能阅读。") }
            }
        }.navigationTitle("解读历史")
        .task(id: revision) { if loaded != revision { await load(revision) } }
    }
}

private struct ReadingTimeline: View {
    @EnvironmentObject private var store: LocalStore
    let key: String
    @State private var selection: String?

    var body: some View {
        OnDemand(key, read: { try await $0.detail(key) }) { snapshot in
            let versions = snapshot.history[key] ?? []
            let entries = snapshot.entries
            let input = ReadingInput(entries)
            let selected = versions.firstIndex { $0.id == selection } ?? 0
            List {
                if let first = entries.first, !versions.isEmpty {
                    let reading = versions[selected]
                    Section {
                        HStack {
                            SourceBadge(app: first.app)
                            Text(verbatim: first.sender).font(.headline)
                            Spacer()
                            Text(InboxDay.format(InboxDay.start(first.day), "yyyy年M月d日")).foregroundStyle(.secondary)
                        }
                        HStack {
                            Button { selection = versions[selected + 1].id } label: {
                                Label("上一版", systemImage: "chevron.left")
                            }.disabled(selected + 1 == versions.count)
                            Spacer()
                            Text("第 \(versions.count - selected) / \(versions.count) 版").font(.subheadline.monospacedDigit().weight(.semibold))
                            Spacer()
                            Button { selection = versions[selected - 1].id } label: {
                                HStack(spacing: 4) { Text("下一版"); Image(systemName: "chevron.right") }
                            }.disabled(selected == 0)
                        }.buttonStyle(.borderless)
                        VStack(alignment: .leading, spacing: 12) {
                            ReadingBody(saved: reading)
                        }.padding(.vertical, 5)
                        if let count = input.flatMap({ reading.remaining(in: $0) }), count > 0 {
                            Label("本版之后新增 \(count) 条可解读消息", systemImage: "text.bubble")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    Section {
                        LabeledContent("生成时间", value: InboxDay.format(reading.created, "yyyy年M月d日 HH:mm:ss"))
                        if let model = reading.model { LabeledContent("模型", value: model) }
                        LabeledContent("可解读范围", value: "\(reading.basis.count) 条")
                        LabeledContent("实际发送", value: "\(reading.included) 条" + (reading.shortened ? "（有节选）" : ""))
                        if selected + 1 < versions.count {
                            let delta = reading.basis.count - versions[selected + 1].basis.count
                            LabeledContent("比上一版新增", value: "\(delta) 条")
                        }
                        NavigationLink { ReadingSources(key: key, version: reading.id) } label: {
                            Text("查看本版范围内的原文")
                        }
                    } header: { Text("本版依据") }
                      footer: { Text("数量按符合筛选规则的消息计算。这里只查看本机记录，不会发起新的解读。") }
                    if versions.count > 1 {
                        Section("切换版本") {
                            ForEach(Array(versions.enumerated()), id: \.element.id) { index, item in
                                Button {
                                    selection = item.id
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: index == selected ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(index == selected ? Color.accentColor : Color.secondary)
                                        VStack(alignment: .leading, spacing: 5) {
                                            Text("第 \(versions.count - index) 版" + (index == 0 ? " · 最新" : "") + " · " + InboxDay.format(item.created, "yyyy年M月d日 HH:mm:ss"))
                                                .font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                                            Text(verbatim: item.result.summary).lineLimit(2).font(.footnote).foregroundStyle(.secondary)
                                        }
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                } else {
                    ContentUnavailableView("解读已移除", systemImage: "clock.arrow.circlepath", description: Text("来源可能已删除或过期。"))
                }
            }.navigationTitle("解读历史").navigationBarTitleDisplayMode(.inline)
            .onAppear { if selection == nil { selection = versions.first?.id } }
        }
    }
}

private struct ReadingSources: View {
    @EnvironmentObject private var store: LocalStore
    let key, version: String
    var body: some View {
        OnDemand(key, read: { try await $0.detail(key) }) { snapshot in
            List {
                if let saved = snapshot.history[key]?.first(where: { $0.id == version }) {
                    let ids = Set(saved.basis)
                    let rows = snapshot.entries.filter { ids.contains($0.id) }
                    Section {
                        ForEach(rows) { row in
                            NavigationLink { EntryDetail(id: row.id) } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(InboxDay.format(row.date, "HH:mm:ss")).font(.caption).foregroundStyle(.secondary)
                                    Text(verbatim: row.body).lineLimit(3)
                                }
                            }
                        }
                    } header: { Text("共 \(rows.count) 条 · 实际发送 \(saved.included) 条") }
                      footer: { Text("这里显示本版生成时符合条件的原文。实际提交的片段可能经过抽样或截短。") }
                } else {
                    ContentUnavailableView("该版本已移除", systemImage: "doc")
                }
            }.navigationTitle("本版消息").navigationBarTitleDisplayMode(.inline)
        }
    }
}
