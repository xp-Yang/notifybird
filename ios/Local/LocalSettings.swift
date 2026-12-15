import SwiftUI

struct LocalSettings: View {
    @EnvironmentObject private var store: LocalStore
    @AppStorage("theme") private var theme = "system"
    @State private var clearing = false
    var body: some View {
        NavigationStack {
            Form {
                Section("向导") {
                    NavigationLink { CaptureGuide() } label: { Label("配置快捷指令", systemImage: "bolt.circle") }
                }
                Section("AI") {
                    NavigationLink { ModelEditor() } label: {
                        Label("AI 模型配置", systemImage: "sparkles")
                    }
                    NavigationLink { UsageView() } label: { Label("AI 调用统计", systemImage: "chart.bar") }
                }
                Section("外观") {
                    Picker(selection: $theme) {
                        Text("跟随系统").tag("system"); Text("浅色").tag("light"); Text("深色").tag("dark")
                    } label: { Label("主题", systemImage: "circle.lefthalf.filled") }
                }
                PrivacyControls()
                Section("存储与隐私") {
                    LabeledContent {
                        Text("\(store.data.total) 条")
                    } label: { Label("本机通知", systemImage: "bell") }
                    LabeledContent {
                        Text("\(store.data.reports) 份")
                    } label: { Label("已解读", systemImage: "doc.text") }
                    RetentionPicker()
                    NavigationLink { IntakeDiagnostics() } label: {
                        Label("诊断", systemImage: "waveform.path.ecg")
                    }
                }
                Section {
                    Button(role: .destructive) { clearing = true } label: {
                        Label("清空本机收件箱与配置", systemImage: "trash")
                    }
                }
            }
            .contentMargins(.top, 8, for: .scrollContent)
            .navigationTitle("设置").navigationBarTitleDisplayMode(.inline)
            .alert("清空本机收件箱与配置？", isPresented: $clearing) {
                Button("永久删除", role: .destructive) { Task { await store.clear() } }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将删除当前收件箱的通知、解读、统计、模型配置和待处理的通知。请先关闭快捷指令自动化，以免再次写入。不会删除其他应用的数据。")
            }
        }
    }
}

private struct RetentionPicker: View {
    @EnvironmentObject private var store: LocalStore
    @State private var pending: RetentionChange?
    @State private var saving = false

    var body: some View {
        Picker(selection: Binding(get: { store.data.retention }, set: { policy in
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
        } label: { Label("保留期限", systemImage: "clock") }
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

struct ManualCaptureGuide: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Image("ManualShortcut")
                    .resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .accessibilityLabel("快捷指令示例：收到通知时，用文本分行写入 App、标题、发件人、正文和井号。文件名为 notify-bird-应用-发件人-当前日期.txt，保存到 notify-bird-inbox。")
                VStack(alignment: .leading, spacing: 12) {
                    Text("按图新建快捷指令，命名为「知更鸟-聆听」。")
                    Text("在顶部选择需要收集通知的 App，打开「自动化」。")
                    Text("「当前日期」变量的日期格式选择「自定义」，填写：MMddHHmmssSSS。")
                    Text("将文件保存到「我的 iPhone → 知更鸟 → notify-bird-inbox」。")
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 24))
                Link(destination: URL(string: "shortcuts://")!) {
                    Text("打开快捷指令")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("setup.openShortcuts")
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("手动配置").navigationBarTitleDisplayMode(.inline)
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
