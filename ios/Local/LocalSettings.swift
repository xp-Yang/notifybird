import SwiftUI

struct LocalSettings: View {
    @EnvironmentObject private var store: LocalStore
    @AppStorage("theme") private var theme = "system"
    @State private var clearing = false
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink { ModelEditor() } label: {
                        Label("AI 模型配置",systemImage:"sparkles")
                    }
                    NavigationLink { SourceSettingsView() } label: {
                        HStack {
                            Label("通知来源",systemImage:"antenna.radiowaves.left.and.right")
                            Spacer()
                            Text("\(store.data.apps) 个来源").foregroundStyle(.secondary).font(.subheadline)
                        }
                    }
                    NavigationLink { UsageView() } label: { Label("AI 调用统计", systemImage: "chart.bar") }
                }
                Section("外观") {
                    Picker("主题", selection: $theme) {
                        Text("跟随系统").tag("system"); Text("浅色").tag("light"); Text("深色").tag("dark")
                    }
                }
                Section("收集通知") {
                    NavigationLink { CaptureGuide() } label: { Label("本机收集指南", systemImage: "bolt.circle") }
                    NavigationLink { IntakeDiagnostics() } label: {
                        Label("收集诊断与验收", systemImage: "waveform.path.ecg")
                    }
                }
                PrivacyControls()
                Section {
                    LabeledContent("本机通知", value: "\(store.data.total) 条")
                    LabeledContent("已保存解读", value: "\(store.data.reports) 份")
                    RetentionPicker()
                } header: { Text("存储与隐私") }
                Section {
                    Button("清空本机收件箱与配置", role: .destructive) { clearing = true }
                }
            }
            .contentMargins(.top, 8, for: .scrollContent)
            .navigationTitle("设置").navigationBarTitleDisplayMode(.inline)
            .alert("清空本机收件箱与配置？", isPresented: $clearing) {
                Button("永久删除", role: .destructive) { Task { await store.clear() } }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将删除当前收件箱的通知、解读、统计、模型配置和待导入的知更鸟文件。请先关闭快捷指令自动化，以免再次写入。不会删除其他应用的数据。")
            }
        }
    }
}

private struct RetentionPicker: View {
    @EnvironmentObject private var store: LocalStore
    @State private var pending: RetentionChange?
    @State private var saving = false

    var body: some View {
        Picker("保留期限", selection: Binding(get: { store.data.retention }, set: { policy in
            guard !saving, policy != store.data.retention else { return }
            saving = true
            Task {
                defer { saving = false }
                do {
                    let change = try await store.library.preview(policy)
                    if policy == .forever { await store.applyRetention(change) }
                    else { pending = change }
                } catch { store.issue = LocalStore.message(error) }
            }
        })) {
            ForEach(Retention.allCases, id: \.self) { policy in
                Text(policy.label).tag(policy)
            }
        }
        .pickerStyle(.menu)
        .disabled(!store.ready || saving)
        .alert("仅保留最近 \(pending?.policy.rawValue ?? 0) 天？", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { change in
            Button("确认并启用", role: .destructive) { apply(change) }
            Button("取消", role: .cancel) {}
        } message: { change in
            Text("按通知日期计算（北京时间，含今天）。确认后将立即删除 \(change.entries) 条通知和 \(change.reports) 份解读，以后读取收件箱时自动清除超期记录。删除后无法恢复。")
        }
    }
    private func apply(_ change: RetentionChange) {
        saving = true
        Task {
            await store.applyRetention(change)
            saving = false
        }
    }
}

struct SourceSettingsView: View {
    @EnvironmentObject private var store: LocalStore
    var body: some View {
        OnDemand("sources", read: { try await $0.sources() }) { digest in
            let sources = digest.apps
            Form {
                Section {
                    LabeledContent("本机已保存", value: "\(store.data.total) 条")
                    NavigationLink { CaptureGuide() } label: { Label("本机收集指南",systemImage:"bolt.circle") }
                    NavigationLink { IntakeDiagnostics() } label: { Label("收集诊断与验收",systemImage:"waveform.path.ecg") }
                }
                Section {
                    if sources.isEmpty { Text("暂无已收集应用").foregroundStyle(.secondary) }
                    ForEach(sources.keys.sorted(),id:\.self) { app in
                        let source = sources[app]
                        VStack(alignment:.leading,spacing:6) {
                            HStack {
                                Text(verbatim: app).font(.headline); Spacer()
                                Text("\(source?.count ?? 0) 条").foregroundStyle(.secondary).font(.subheadline)
                            }
                            if let date = source?.date {
                                Text("最近记录  " + date.formatted(.dateTime.month().day().hour().minute().locale(Locale(identifier:"zh_CN"))))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical,4)
                    }
                } header: { Text("通知来源") }
                if !sources.isEmpty {
                    Section("类别分布") { Text(digest.overview).font(.subheadline).foregroundStyle(.secondary) }
                }
            }.navigationTitle("通知来源").navigationBarTitleDisplayMode(.inline)
            .refreshable { await store.load() }
        }
    }
}

struct ManualCaptureGuide: View {
    @EnvironmentObject private var store: LocalStore
    @State private var checking = false
    @State private var verified = false
    @State private var checkError: String?
    @State private var path = 0
    @State private var includeSender = true
    var body: some View {
        List {
            Section {
                Text("知更鸟不能扫描通知中心。在「快捷指令 → 自动化」里查看是否有“收到通知”及通知文本变量。没有该触发器时，无法自动收集其他应用的通知。")
                    .font(.subheadline)
                Picker("收集方式", selection: $path) {
                    Text("系统暂存").tag(0); Text("直接加密存入").tag(1)
                }.pickerStyle(.segmented)
            } footer: { Text("请只选一种方式，避免为同一来源重复设置自动化。先用不含隐私的信息验证。") }
            if path == 0 { fileSteps } else {
                Section("直接使用快捷指令动作") {
                    Text("在自动化里添加「存入知更鸟」。「应用名称」选择触发通知的来源应用名称。「通知文本」可传两行文本：第一行通知标题，第二行通知正文。按系统允许的方式立即运行。")
                    Text("直接加密保存，不写明文文件。此方式需要系统允许执行知更鸟动作，不适合作为强退后的唯一保障。")
                }
            }
            Section {
                Button("打开快捷指令") {
                    if let url = URL(string: "shortcuts://") { UIApplication.shared.open(url) }
                }
            } footer: { Text("应用名决定来源，发件人优先用于分组。不要把密钥或登录链接放入通知模板。") }
            Section("检查结果") {
                NavigationLink("收集诊断与验收") { IntakeDiagnostics() }
                if let o = store.lastImport {
                    Text("本次新增 \(o.imported) 条，重复 \(o.duplicate) 条，未处理 \(o.failed) 个文件。")
                }
                if let e = store.data.latest {
                    LabeledContent("最近收集", value: e.app + " · " + InboxDay.format(e.date, "M月d日 HH:mm"))
                }
            }
        }.navigationTitle("手动搭建与备选方式").navigationBarTitleDisplayMode(.inline)
    }
    @ViewBuilder private var fileSteps: some View {
        Section {
            Button {
                checking = true; verified = false; checkError = nil
                Task {
                    defer { checking = false }
                    do { try await store.checkSamples(1); verified = true }
                    catch { checkError = LocalStore.message(error) }
                }
            } label: {
                Label(verified ? "本机读写已通过" : "检查暂存目录与加密入库", systemImage: verified ? "checkmark.circle.fill" : "folder.badge.gearshape")
            }.disabled(checking)
            if let checkError { Text(checkError).foregroundStyle(.orange) }
        } header: { Text("1 · 本机自检") }
          footer: { Text("仅写入一条临时测试文件并自动清除。自检不能代替锁屏和自动化实测。") }
        Section {
            Toggle("单独读取发件人", isOn: $includeSender)
            CaptureTextFields(manual: true, includeSender: includeSender)
        } header: { Text("2 · 填写自动化模板") }
        Section {
            if includeSender {
                Text("把「文本」的名称设为 notify-bird-〔App〕-〔发件人〕-〔当前日期〕.txt，括号处插入变量。末行 # 只配合 notify-bird- 前缀使用。")
                Text("文件名是明文。也可用 notify-bird-〔毫秒时间戳〕-〔随机数〕.txt，不写姓名。应用和发件人只从文件内容读取。")
            } else {
                Text("把「文本」的名称设为 知更鸟-〔格式化后的日期〕.txt，末行保留 #知更鸟结束。")
            }
            Text("日期建议自定格式 yyyyMMddHHmmssSSS。密集通知可追加随机数，减少同名冲突。")
            Text("用系统「存储文件」写入「我的 iPhone / 知更鸟 / 待导入」，不要用 iCloud 云盘。关闭每次询问与覆盖，首次手动运行授权。")
            Text("知更鸟关闭时不需要启动 App。下次打开自动导入，成功后才删除暂存文件。未处理的文件请检查格式、时间和文件名。")
        } header: { Text("3 · 本地存储与验收") }
          footer: { Text("暂存文件是明文，导入时才加密。请排除金融、验证码等敏感来源。锁屏、权限和系统触发条件都可能影响写入。") }
    }

}

struct ModelEditor: View {
    @EnvironmentObject private var store: LocalStore
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    @State private var profiles: [ModelProfile] = []
    @State private var editing: ModelProfile?
    @State private var name = ""
    @State private var base = ""
    @State private var model = ""
    @State private var key = ""
    @State private var prompt = ""
    @State private var thinking = false
    @State private var loading = true
    @State private var busy = false
    @State private var issue: String?
    @State private var feedback: String?
    @State private var removing = false
    @State private var probe: Task<Void, Never>?
    private var canReuse: Bool { editing != nil }
    private var incomplete: Bool {
        loading || busy || base.trimmed.isEmpty || model.trimmed.isEmpty || (key.trimmed.isEmpty && !canReuse)
    }
    private var preset: ModelPreset? {
        guard let address = try? ModelCredential.normalize(base) else { return nil }
        return ModelPreset.match(base: address, model: model.trimmed)
    }
    private func fill(_ profile: ModelProfile?) {
        editing = profile
        name = profile?.name ?? ""
        base = profile?.choice.base ?? ModelPreset.deepSeek.base
        model = profile?.choice.model ?? ModelPreset.deepSeek.model
        thinking = profile?.choice.thinking ?? false
        prompt = profile?.choice.prompt ?? ""
        key = ""; feedback = nil; issue = nil
    }
    private func select(_ provider: ModelPreset?) {
        base = provider?.base ?? ""; model = provider?.model ?? ""
        thinking = false; feedback = nil; issue = nil
    }
    private var saved: some View {
        Section {
            HStack {
                Picker("已保存", selection: Binding(get: { editing?.id }, set: { id in
                    if let id { change(.select(id)) } else { fill(nil) }
                })) {
                    ForEach(profiles) { profile in Text(verbatim: profile.name).tag(Optional(profile.id)) }
                    Text("新增配置").tag(String?.none)
                }.pickerStyle(.menu)
                Button { fill(nil) } label: {
                    Image(systemName: "plus.circle.fill").font(.title2).frame(width: 40, height: 40)
                }.buttonStyle(.borderless).accessibilityLabel("新增配置").disabled(editing == nil)
            }
            LabeledContent("配置名称") {
                TextField(model.isEmpty ? "未命名" : model, text: $name)
                    .multilineTextAlignment(.trailing).accessibilityIdentifier("profile.name")
            }
        }.disabled(busy)
    }
    private var service: some View {
        Section {
            Picker("服务商", selection: Binding(get: { preset }, set: { select($0) })) {
                Text("自定义").tag(ModelPreset?.none)
                ForEach(ModelPreset.allCases, id: \.self) { option in Text(option.rawValue).tag(Optional(option)) }
            }
            LabeledContent("API 地址") {
                TextField("接口地址", text: Binding(get: { base }, set: {
                    if base != $0 { base = $0; if preset == nil { thinking = false } }
                }), axis: .vertical).keyboardType(.URL).multilineTextAlignment(.trailing)
            }
            LabeledContent("模型 ID") {
                TextField("模型 ID", text: $model, axis: .vertical).multilineTextAlignment(.trailing)
                    .onChange(of: model) { _,_ in if preset == nil { thinking = false } }
            }
            LabeledContent("API Key") {
                SecureField(canReuse ? "••••••••" : "输入密钥", text: $key)
                    .multilineTextAlignment(.trailing).keyboardType(.asciiCapable).privacySensitive()
            }
            if let preset {
                if preset == .gemini {
                    Picker("思考强度", selection: $thinking) {
                        Text("最低").tag(false); Text("中等").tag(true)
                    }
                } else { Toggle("深度思考", isOn: $thinking) }
            }
        }.disabled(busy)
    }
    var body: some View {
        Form {
            if loading { ProgressView() }
            else {
                saved
                service
                Section {
                    TextField("补充提示词", text: $prompt, axis: .vertical)
                        .lineLimit(3...8).privacySensitive().disabled(busy)
                }
                Section {
                    if let issue { Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                    if let feedback { Label(feedback, systemImage: "checkmark.circle").foregroundStyle(.green) }
                    if probe != nil {
                        HStack { ProgressView(); Text("正在测试…"); Spacer(); Button("取消") { probe?.cancel() } }
                    } else {
                        Button("测试连接") { test() }.disabled(incomplete || store.batch.running || store.testing)
                    }
                }
                if editing != nil {
                    Section { Button("删除配置", role: .destructive) { removing = true }.disabled(busy) }
                }
            }
        }
        .navigationTitle("AI 模型配置").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button { change(.save) } label: { Image(systemName: "checkmark") }
                    .accessibilityLabel("保存配置").disabled(incomplete)
            }
        }
        .scrollDismissesKeyboard(.interactively).textInputAutocapitalization(.never).autocorrectionDisabled()
        .task {
            guard loading else { return }
            do {
                profiles = try await store.library.profiles()
                fill(profiles.first); loading = false
            } catch { store.issue = LocalStore.message(error); dismiss() }
        }
        .onChange(of: [base, model, key, String(thinking)]) { _, _ in feedback = nil; issue = nil }
        .onDisappear { key = ""; probe?.cancel() }
        .onChange(of: phase) { _, value in if value == .background { key = ""; probe?.cancel() } }
        .alert("删除配置“\(editing?.name ?? "")”？", isPresented: $removing) {
            Button("删除", role: .destructive) { if let editing { change(.delete(editing.id)) } }
            Button("取消", role: .cancel) {}
        } message: {
            if let next = profiles.dropFirst().first { Text("将切换至“\(next.name)”，保留已有解读。") }
            else { Text("保留已有解读。再次解读前需要添加配置。") }
        }
    }
    private enum Change { case save, select(String), delete(String) }
    private func change(_ action: Change) {
        guard !busy else { return }
        busy = true; issue = nil; feedback = nil
        Task {
            defer { busy = false }
            do {
                switch action {
                case .save:
                    let config = try await store.library.draft(base: base, model: model, key: key, prompt: prompt,
                                                               thinking: thinking, editing: editing?.id)
                    store.runner.stop()
                    try await store.library.saveProfile(config, name: name, replacing: editing?.id)
                case .select(let id):
                    store.runner.stop()
                    try await store.library.selectProfile(id)
                case .delete(let id):
                    store.runner.stop()
                    try await store.library.deleteProfile(id)
                }
                key = ""
                await store.load(scan: false)
                profiles = try await store.library.profiles()
                fill(profiles.first)
                if case .save = action { dismiss() }
            } catch { issue = LocalStore.message(error) }
        }
    }
    private func test() {
        guard !busy, !store.testing, !store.batch.running else { return }
        busy = true; store.testing = true; issue = nil; feedback = nil
        probe = Task {
            defer { busy = false; store.testing = false; probe = nil }
            do {
                let config = try await store.library.draft(base: base, model: model, key: key, prompt: "",
                                                           thinking: thinking, editing: editing?.id)
                try Task.checkCancellation()
                try await store.library.testConnection(config)
                if !Task.isCancelled { feedback = "连接成功。" }
            } catch { if !Task.isCancelled { issue = LocalStore.message(error) } }
        }
    }
}
