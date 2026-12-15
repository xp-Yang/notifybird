import SwiftUI

struct LocalSettings: View {
    @EnvironmentObject private var store: LocalStore
    @AppStorage("theme") private var theme = "system"
    @State private var clearing: Erase?
    private enum Erase: String, Identifiable {
        case readings = "清除所有 AI 解读", all = "清空本机收件箱与配置"
        var id: String { rawValue }
    }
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
                } footer: { Text("长按分组可特别关注，按应用与显示名区分。AI 仅在手动发起解读或测试时联网。") }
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
                    if let date = store.lastScan, let result = store.lastImport {
                        LabeledContent("上次检查", value: InboxDay.format(date, "M月d日 HH:mm:ss"))
                        Text("新增 \(result.imported) · 重复 \(result.duplicate) · 未处理 \(result.failed)")
                            .font(.footnote).foregroundStyle(result.failed > 0 ? Color.orange : Color.secondary)
                    }
                }
                PrivacyControls()
                Section {
                    LabeledContent("本机通知", value: "\(store.data.total) 条")
                    LabeledContent("已保存解读", value: "\(store.data.versionCount) 份")
                    RetentionPicker()
                } header: { Text("存储与隐私") }
                  footer: {
                    if store.data.retention == .forever {
                        Text("通知和解读加密保存在本机，不自动清除。卸载会丢失本机数据。")
                    } else {
                        Text("按通知日期保留最近 \(store.data.retention.rawValue) 个自然日（北京时间，含今天）。读取收件箱时自动删除超期通知和对应的解读。")
                    }
                }
                Section {
                    Button(Erase.readings.rawValue, role: .destructive) { clearing = .readings }.disabled(store.data.versionCount == 0)
                    Button(Erase.all.rawValue, role: .destructive) { clearing = .all }
                } footer: { Text("知更鸟 · " + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "开发版")) }
            }.navigationTitle("设置")
            .alert(clearing?.rawValue ?? "", isPresented: Binding(get: { clearing != nil }, set: { if !$0 { clearing = nil } }), presenting: clearing) { mode in
                Button("永久删除", role: .destructive) { Task { await store.clear(all: mode == .all) } }
                Button("取消", role: .cancel) {}
            } message: { mode in
                Text(mode == .all ? "通知、解读、模型密钥和待导入目录中的知更鸟文件都会被删除。请先关闭快捷指令自动化，以免再次写入。不会删除其他应用的数据。" : "删除本机全部解读，保留通知原文和模型配置。")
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
            Text("按通知日期计算（北京时间，含今天）。确认后将立即删除 \(change.entries) 条通知和 \(change.versions) 份解读，以后读取收件箱时自动清除超期记录。删除后无法恢复。")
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
                } footer: { Text("由 iOS 通知自动化发起。要暂停采集，请在系统「快捷指令」中停用对应自动化。") }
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
                  footer: { Text("有记录不代表系统自动化始终生效，请核对最近记录。下拉刷新状态。") }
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
                    Text("直接过滤并加密保存，不写明文文件。此方式需要系统允许执行知更鸟动作，不适合作为强退后的唯一保障。")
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
          footer: { Text("暂存文件是明文，导入时才过滤。请排除金融、验证码等敏感来源。锁屏、权限和系统触发条件都可能影响写入。") }
    }

}

struct ModelEditor: View {
    @EnvironmentObject private var store: LocalStore
    @Environment(\.scenePhase) private var phase
    @State private var base = ""
    @State private var model = ""
    @State private var key = ""
    @State private var prompt = ""
    @State private var thinking = false
    @State private var probe: Task<Void, Never>?
    private var canUseSaved: Bool {
        guard let current = store.model else { return false }
        return (try? ModelCredential.normalize(base)) == current.base
    }
    private var incomplete: Bool { model.trimmed.isEmpty || base.trimmed.isEmpty || (key.trimmed.isEmpty && !canUseSaved) || busy }
    @State private var issue: String?
    @State private var feedback: String?
    @State private var removing = false
    @State private var loaded = false
    @State private var busy = false
    private var preset: ModelPreset? {
        guard let address = try? ModelCredential.normalize(base) else { return nil }
        return ModelPreset.match(base: address, model: model.trimmed)
    }
    private func select(_ choice: ModelPreset?) {
        base = choice?.base ?? ""; model = choice?.model ?? ""
        key = ""; thinking = false; issue = nil; feedback = nil
    }
    private func input(_ value: Binding<String>, address: Bool = false) -> Binding<String> {
        Binding(get: { value.wrappedValue }, set: { text in
            guard value.wrappedValue != text else { return }
            if address { key = "" }
            value.wrappedValue = text
            if preset == nil { thinking = false }
            feedback = nil; issue = nil
        })
    }
    @ViewBuilder private var thinkingOptions: some View {
        if let preset {
            Section {
                if preset == .gemini {
                    Picker("思考强度", selection: $thinking) {
                        Text("最低").tag(false); Text("中等").tag(true)
                    }
                } else {
                    Toggle("深度思考", isOn: $thinking)
                }
            } footer: {
                Text(preset == .gemini
                     ? "Gemini 不支持完全关闭思考，默认使用最低强度。中等强度可能更慢、费用更高。已启用 JSON 输出。"
                     : "默认关闭，适合日常批量解读。开启后可能更慢、消耗更多 Token。两种模式均使用 JSON 输出。")
            }
            .disabled(busy)
            .onChange(of: thinking) { _,_ in feedback = nil; issue = nil }
        }
    }
    var body: some View {
        Form {
            Section {
                if let current = store.model {
                    LabeledContent("已保存", value: current.model)
                    if let saved = current.preset {
                        LabeledContent(saved == .gemini ? "已存思考强度" : "已存深度思考", value: saved.modeLabel(thinking: current.thinking))
                    }
                    Text(verbatim: current.endpoint).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                } else { Label("尚未配置，AI 已关闭", systemImage: "sparkles") }
            } footer: { Text("基础功能不需要模型。只有主动测试、解读或重试，才会直连你的服务商。知更鸟不提供密钥或额度。") }
            Section {
                Picker("服务商", selection: Binding(get: { preset }, set: { select($0) })) {
                    Text("自定义").tag(ModelPreset?.none)
                    ForEach(ModelPreset.allCases, id: \.self) { option in
                        Text(option.rawValue).tag(Optional(option))
                    }
                }
                VStack(alignment:.leading,spacing:6) {
                    Text("API 基础地址").font(.caption).foregroundStyle(.secondary)
                    TextField("https://api.example.com/v1", text:input($base, address: true),axis:.vertical)
                        .keyboardType(.URL)
                }
                VStack(alignment:.leading,spacing:6) {
                    Text("模型 ID").font(.caption).foregroundStyle(.secondary)
                    TextField("填写服务商提供的模型名称",text:input($model),axis:.vertical).font(.body.monospaced())
                }
                VStack(alignment:.leading,spacing:6) {
                    Text("API Key").font(.caption).foregroundStyle(.secondary)
                    SecureField("粘贴服务商密钥，不含 Bearer",text:input($key))
                        .textContentType(nil).keyboardType(.asciiCapable).privacySensitive()
                }
            } header: { Text("模型服务") }
              footer: {
                Text(canUseSaved ? "地址不变时可留空沿用已保存的密钥。" : "请核实服务商地址。更换地址后需重新输入密钥。")
                if preset == nil { Text("自定义接口或模型使用服务商默认的思考模式，不附加预设专用参数。") }
            }
            .disabled(busy)
            thinkingOptions
            Section {
                TextField("例如：先概括需要回复的事项，再列出明确的时间要求。", text: input($prompt), axis: .vertical)
                    .lineLimit(3...8).privacySensitive().disabled(busy)
                Text("\(prompt.unicodeScalars.count) / 2,000").font(.caption).foregroundStyle(.secondary)
            } header: { Text("自定义补充提示词 · 可选") }
              footer: { Text("用于调整摘要风格与重点，不能更改输出格式或隐私规则。会随测试及解读发送，请勿填写私人信息。") }
            Section {
                if let issue { Label(issue,systemImage:"exclamationmark.triangle.fill").foregroundStyle(.orange).font(.subheadline) }
                if let feedback { Label(feedback,systemImage:"checkmark.circle.fill").foregroundStyle(.green).font(.subheadline) }
                if probe != nil {
                    HStack { ProgressView(); Text("正在测试…"); Spacer(); Button("取消") { probe?.cancel() } }
                } else {
                    Button("测试连接") { test() }.disabled(incomplete || store.batch.running || store.testing)
                }
                Button("保存到本机钥匙串") { save(remove: false) }.disabled(incomplete)
            } footer: { Text("测试使用当前配置、提示词和固定示例，不发送真实通知，不保存草稿，可能收费。保存不会联网，修改配置将停止当前批次。") }
            if store.model != nil {
                Section {
                    Button("移除配置并关闭 AI", role: .destructive) { removing = true }.disabled(busy)
                } footer: { Text("删除密钥不会清除已有解读。可在设置中单独清除解读。") }
            }
        }.scrollDismissesKeyboard(.interactively).navigationTitle("AI 模型配置").navigationBarTitleDisplayMode(.inline)
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .onAppear {
            if !loaded {
                if let saved = store.model {
                    base = saved.base; model = saved.model
                    prompt = saved.prompt ?? ""; thinking = saved.thinking
                } else { select(.deepSeek) }
                loaded = true
            }
        }
        .onDisappear { key = ""; probe?.cancel() }
        .onChange(of: phase) { _, value in if value == .background { key = ""; probe?.cancel() } }
        .alert("删除本机保存的模型配置和密钥？", isPresented: $removing) {
            Button("删除", role: .destructive) { save(remove: true) }; Button("取消", role: .cancel) {}
        }
    }
    private func test() {
        guard !busy, !store.testing, !store.batch.running else { return }
        busy = true; store.testing = true; issue = nil; feedback = nil
        let fields = (base,model,key,prompt,thinking)
        probe = Task {
            defer { busy = false; store.testing = false; probe = nil }
            do {
                let config = try await store.library.draft(base: fields.0, model: fields.1, key: fields.2, prompt: fields.3, thinking: fields.4)
                try Task.checkCancellation()
                try await store.library.testConnection(config)
                if !Task.isCancelled, fields == (base,model,key,prompt,thinking) { feedback = "连接成功，示例解读通过校验。" }
            } catch {
                if !Task.isCancelled { issue = LocalStore.message(error) }
            }
        }
    }
    private func save(remove: Bool) {
        busy = true; issue = nil; feedback = nil
        Task {
            defer { key = ""; busy = false }
            do {
                let config = remove ? nil : try await store.library.draft(base: base, model: model, key: key, prompt: prompt, thinking: thinking)
                try await store.configure(config)
                if remove { select(.deepSeek); prompt = "" }
                feedback = remove ? "已移除。" : "已保存在本机，未联网。可到简报发起批量解读。"
            } catch { issue = LocalStore.message(error) }
        }
    }
}
