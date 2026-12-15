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
                    if store.data.versionCount > 0 {
                        NavigationLink { ReadingHistory() } label: {
                            HStack {
                                Label("解读历史", systemImage: "clock.arrow.circlepath")
                                Spacer()
                                Text("\(store.data.reports) 组 · \(store.data.versionCount) 版").foregroundStyle(.secondary).font(.subheadline)
                            }
                        }
                    }
                } footer: { Text("消息直接显示原文。AI 仅用于「简报」中的日报，每次发送前需预览确认。") }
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
                    LabeledContent("已保存解读", value: "\(store.data.versionCount) 版")
                    RetentionPicker()
                } header: { Text("存储与隐私") }
                  footer: {
                    if store.data.retention == .forever {
                        Text("通知和解读加密保存在本机，不自动清除。卸载会丢失本机数据。")
                    } else {
                        Text("按通知日期保留最近 \(store.data.retention.rawValue) 个自然日（北京时间，含今天）。读取收件箱时自动删除超期通知和对应的所有解读版本。")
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
                Text(mode == .all ? "通知、解读、模型密钥和待导入目录中的知更鸟文件都会被删除。请先关闭快捷指令自动化，以免再次写入。不会删除其他应用的数据。" : "删除本机全部解读版本，保留通知原文和模型配置。")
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
            Text("按通知日期计算（北京时间，含今天）。确认后将立即删除 \(change.entries) 条通知和 \(change.versions) 版解读，以后读取收件箱时自动清除超期记录。删除后无法恢复。")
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
    @State private var copied = false
    @State private var checking = false
    @State private var verified = false
    @State private var checkError: String?
    @State private var source = "微信"
    @State private var multi = true
    @State private var path = 0
    private var sample: String { "\(multi ? "[应用名称]" : source.trimmed)\n[通知文本]\n#知更鸟结束" }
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
                    Text("在自动化里添加「存入知更鸟」。输入应用名称，并插入收到的通知文本变量。按系统允许的方式立即运行。")
                    Text("直接过滤并加密保存，不写明文文件。此方式需要系统允许执行知更鸟动作，不适合作为强退后的唯一保障。")
                }
            }
            Section {
                Button("打开快捷指令") {
                    if let url = URL(string: "shortcuts://") { UIApplication.shared.open(url) }
                }
            } footer: { Text("整条通知的第一行可作发送者，后面为正文。只有单行时按应用归组。不要把密钥或登录链接放入通知模板。") }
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
            Toggle("从本次通知读取应用名称", isOn: $multi).onChange(of: multi) { _, _ in copied = false }
            if !multi { TextField("来源应用", text: $source).onChange(of: source) { _, _ in copied = false } }
            Text(verbatim: sample).font(.body.monospaced()).textSelection(.enabled)
            Button(copied ? "已复制，请替换方括号占位符" : "复制文本模板") {
                UIPasteboard.general.setItems([["public.utf8-plain-text": sample]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(180)])
                copied = true
            }.disabled(!multi && (source.trimmed.isEmpty || source.count > 128 || source.contains("\n")))
        } header: { Text("2 · 填写自动化模板") }
          footer: { Text(multi ? "可沿用多应用触发器。添加「文本」动作，将前两行分别替换为本次通知的应用名称和通知文本变量。若没有应用名称变量，请关闭此开关并逐个来源配置。" : "每个来源各建一条自动化。第一行写实际应用名，第二行替换为本次通知的文本变量，保留最后一行。") }
        Section {
            Text("添加「格式化日期」，输入选「当前日期」，自定格式 yyyyMMddHHmmssSSS。将「文本」名称设为 知更鸟-〔格式化后的日期〕.txt，插入真实日期变量。可再追加一个随机数防止同毫秒重名。")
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
    @State private var issue: String?
    @State private var feedback: String?
    @State private var removing = false
    @State private var loaded = false
    @State private var busy = false
    private static let examples = [
        ("DeepSeek", "https://api.deepseek.com/v1", "deepseek-chat"),
        ("OpenAI", "https://api.openai.com/v1", "gpt-4.1-mini"),
        ("Google Gemini", "https://generativelanguage.googleapis.com/v1beta/openai", "gemini-2.5-flash"),
        ("通义千问", "https://dashscope.aliyuncs.com/compatible-mode/v1", "qwen-plus")
    ]
    var body: some View {
        Form {
            Section {
                if let current = store.model {
                    LabeledContent("已保存", value: current.model)
                    Text(verbatim: current.endpoint).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                } else { Label("尚未配置，AI 已关闭", systemImage: "sparkles") }
            } footer: { Text("基础功能不需要模型。只在简报中手动确认后，才从本机直连你的服务商。知更鸟不提供密钥或额度。") }
            Section {
                Picker("服务商", selection: Binding(get: {
                    Self.examples.first(where: { $0.1 == base })?.0 ?? "自定义"
                }, set: { name in
                    guard !busy else { return }
                    let preset = Self.examples.first { $0.0 == name }
                    base = preset?.1 ?? ""; model = preset?.2 ?? ""; key = ""; issue = nil; feedback = nil
                })) {
                    Text("自定义").tag("自定义")
                    ForEach(Self.examples, id: \.0) { p in Text(p.0).tag(p.0) }
                }
                VStack(alignment:.leading,spacing:6) {
                    Text("API 基础地址").font(.caption).foregroundStyle(.secondary)
                    TextField("https://api.example.com/v1", text:$base,axis:.vertical)
                        .keyboardType(.URL).onChange(of:base) { _,_ in key = ""; feedback = nil }
                }
                VStack(alignment:.leading,spacing:6) {
                    Text("模型 ID").font(.caption).foregroundStyle(.secondary)
                    TextField("填写服务商提供的模型名称",text:$model,axis:.vertical).font(.body.monospaced())
                }
                VStack(alignment:.leading,spacing:6) {
                    Text("API Key").font(.caption).foregroundStyle(.secondary)
                    SecureField("粘贴服务商密钥，不含 Bearer",text:$key)
                        .textContentType(nil).keyboardType(.asciiCapable).privacySensitive()
                }
                if let issue { Label(issue,systemImage:"exclamationmark.triangle.fill").foregroundStyle(.orange).font(.subheadline) }
                if let feedback { Label(feedback,systemImage:"checkmark.circle.fill").foregroundStyle(.green).font(.subheadline) }
                Button("仅保存到本机钥匙串") { save(remove: false) }
                    .disabled(key.trimmed.isEmpty || model.trimmed.isEmpty || base.trimmed.isEmpty || busy)
            } header: { Text("模型服务") }
              footer: { Text("请核实服务商的网址及模型 ID。使用 /chat/completions 接口。编辑后须重新输入密钥，保存不发送测试请求。") }
            if store.model != nil {
                Section {
                    Button("移除配置并关闭 AI", role: .destructive) { removing = true }.disabled(busy)
                } footer: { Text("删除密钥不会清除已有解读。可在设置中单独清除解读。") }
            }
        }.scrollDismissesKeyboard(.interactively).navigationTitle("AI 模型配置").navigationBarTitleDisplayMode(.inline)
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .onAppear { if !loaded { base = store.model?.base ?? ""; model = store.model?.model ?? ""; loaded = true } }
        .onDisappear { key = "" }
        .onChange(of: phase) { _, value in if value == .background { key = "" } }
        .alert("删除本机保存的模型配置和密钥？", isPresented: $removing) {
            Button("删除", role: .destructive) { save(remove: true) }; Button("取消", role: .cancel) {}
        }
    }
    private func save(remove: Bool) {
        busy = true; issue = nil; feedback = nil
        Task {
            defer { key = ""; busy = false }
            do {
                try await store.configure(remove ? nil : ModelCredential(base: base, model: model, key: key))
                if remove { base = ""; model = "" }
                feedback = remove ? "已移除。" : "已保存在本机，未联网。可到简报选择一位发送者预览。"
            } catch { issue = LocalStore.message(error) }
        }
    }
}
