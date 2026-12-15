import SwiftUI
import LocalAuthentication

@MainActor
final class InboxSecurity: ObservableObject {
    private static let key = "useDeviceOwnerAuthentication"
    @Published private(set) var enabled: Bool
    @Published private(set) var locked: Bool
    @Published private(set) var busy = false
    @Published var error: String?
    private var active: LAContext?
    init() {
        let value = UserDefaults.standard.bool(forKey: Self.key)
        enabled = value; locked = value
    }
    func lockIfNeeded() {
        active?.invalidate(); active = nil; busy = false
        locked = enabled
    }
    func verify(setting: Bool? = nil) async {
        guard !busy else { return }
        let context = LAContext()
        context.localizedCancelTitle = "取消"
        active = context; error = nil; busy = true
        defer { if active === context { active = nil; busy = false } }
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            error = "无法验证机主身份。请先在系统设置中启用设备密码。"; return
        }
        do {
            let reason = setting == nil ? "解锁知更鸟" : "确认更改知更鸟的应用锁"
            let success = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            guard active === context, success else { return }
            if let setting {
                UserDefaults.standard.set(setting, forKey: Self.key)
                enabled = setting
            }
            locked = false
        } catch { if active === context { self.error = "验证未完成，请重试。" } }
    }
}

struct UnlockInbox: View {
    @EnvironmentObject private var lock: InboxSecurity
    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "lock.shield.fill").font(.system(size: 46)).foregroundStyle(.tint)
            Text("知更鸟已锁定").font(.title3.bold())
            Button("验证身份并打开") { Task { await lock.verify() } }
                .buttonStyle(.borderedProminent).disabled(lock.busy)
            if let error = lock.error { Text(error).font(.footnote).foregroundStyle(.secondary) }
        }.padding()
    }
}

struct PrivacyControls: View {
    @EnvironmentObject private var lock: InboxSecurity
    var body: some View {
        Section {
            Toggle("Face ID 或设备密码解锁", isOn: Binding(get: { lock.enabled }, set: { requested in
                Task { await lock.verify(setting: requested) }
            })).disabled(lock.busy)
            if let error = lock.error { Text(error).font(.footnote).foregroundStyle(.secondary) }
        } header: { Text("应用锁") }
          footer: { Text("切到后台后锁定知更鸟界面，不会阻止快捷指令写入。暂存目录仍能在「文件」中访问。") }
    }
}

@MainActor private enum ShortcutKit {
    static let name = "知更鸟收集"
    static func export() throws {
        guard let bundle = Bundle.main.url(forResource: "Collection", withExtension: "shortcut") else { throw LocalIssue.storage }
        let folder = try LocalVault.folder(URL.documentsDirectory.appendingPathComponent("时间戳模板", isDirectory: true))
        let target = folder.appendingPathComponent(name + ".shortcut")
        let data = try Data(contentsOf: bundle)
        if FileManager.default.fileExists(atPath: target.path) {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: target.path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.size] as? NSNumber)?.intValue == data.count,
                  try Data(contentsOf: target) == data else { throw LocalIssue.conflict }
        } else { try data.write(to: target, options: .withoutOverwriting) }
    }
    static func open(test: String? = nil) async -> Bool {
        var components = URLComponents()
        components.scheme = "shortcuts"; components.host = test == nil ? "open-shortcut" : "run-shortcut"
        var items = [URLQueryItem(name: "name", value: name)]
        if let test { items += [URLQueryItem(name: "input", value: "text"), URLQueryItem(name: "text", value: test)] }
        components.queryItems = items
        guard let url = components.url else { return false }
        return await UIApplication.shared.open(url)
    }
}

struct CaptureTextFields: View {
    let manual: Bool
    var includeSender = false
    @State private var format = CaptureText()
    @State private var copied = false
    var body: some View {
        let template = includeSender ? format.senderTemplate : format.template(manual: manual)
        Toggle("从本次通知读取应用名称", isOn: $format.dynamic)
        if !format.dynamic {
            TextField("仅监听的应用名称", text: $format.fixed).autocorrectionDisabled()
            Text("固定名称只适用于单个应用。多应用共用这条自动化时，所有通知都会被标成这个名称。")
                .font(.footnote).foregroundStyle(.orange)
        }
        if !includeSender { Toggle("分别读取标题和正文", isOn: $format.separate) }
        Text(verbatim: template).font(.body.monospaced()).textSelection(.enabled)
        Button(copied ? "已复制，请替换方括号占位符" : "复制文本模板") {
            UIPasteboard.general.setItems([["public.utf8-plain-text": template]],
                options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(180)])
            copied = true
        }.disabled(!format.valid).onChange(of: template) { _,_ in copied = false }
        if format.dynamic {
            Text("第一行用本次通知的来源应用名称变量，不能写死应用名。若没有这个属性，请为每个应用单独建自动化。")
        }
        if includeSender {
            Text("从同一条通知依次选 App、标题、发件人、正文，末行只写 #。标题或发件人没有值时保留空行，正文可多行。")
        } else {
            Text(format.separate ? "把标题和正文分别替换为同一条通知的对应属性。若系统只提供整条通知，可关闭分别读取。" : "第二行插入本次通知变量。整条通知可能无法准确区分发送者和正文。")
            if manual { Text("保留末尾的结束标记，单独占一行。") }
        }
    }
}

struct CaptureGuide: View {
    @EnvironmentObject private var store: LocalStore
    @State private var error: String?
    @State private var exported = false
    @State private var testing = false
    private var log: IntakeLog { store.data.intake }
    var body: some View {
        List {
            Section {
                NavigationLink { IntakeDiagnostics() } label: {
                    Label("已手动搭好？直接验收", systemImage: "checklist")
                }
                Text("已用 App、标题、发件人、正文和末行 #？文件名以 notify-bird- 开头，保存到「待导入」即可，无需再运行模板。")
                    .font(.subheadline).foregroundStyle(.secondary)
                NavigationLink("手动搭建与文件名格式") { ManualCaptureGuide() }
            }
            Section {
                Label("还没搭建？使用本机模板", systemImage: "bolt.circle.fill").font(.headline)
                Text("这个模板以毫秒时间戳加随机数命名文件，只用苹果系统动作，不启动知更鸟。无需填写网址、账号或密钥。文件暂存期间为明文，请排除敏感来源。")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Section {
                Button {
                    do { try ShortcutKit.export(); exported = true; error = nil }
                    catch { self.error = "无法放置模板。请确认「时间戳模板」中没有其他同名文件，且设备有足够空间。" }
                } label: {
                    Label(exported ? "已放到「知更鸟 / 时间戳模板」" : "把快捷指令模板放到「文件」", systemImage: exported ? "checkmark.circle.fill" : "square.and.arrow.down")
                }
                Text("打开系统「文件」→ 浏览 → 我的 iPhone → 知更鸟 → 时间戳模板，轻点「知更鸟收集.shortcut」并添加。已添加过可跳过。")
                Text("在快捷指令列表点模板右上角的 …，展开最后的「保存文件」。关闭询问存储位置，点蓝色文件夹改为下方目录，并关闭覆盖。")
                Label("我的 iPhone / 知更鸟 / 待导入", systemImage: "folder.fill").font(.subheadline.weight(.medium)).foregroundStyle(.tint)
                Button("打开已添加的模板") { Task { if !(await ShortcutKit.open()) { error = "请先在系统「文件」中添加快捷指令。" } } }
                if let error { Text(error).font(.footnote).foregroundStyle(.orange) }
            } header: { Text("1 · 添加模板，指定本机目录") }
              footer: { Text("快捷指令需要你亲自授权目录，不能选择 iCloud 云盘。不要单独点模板的播放按钮，它需要传入文字。") }
            Section {
                Button { sendTest() } label: { Label("运行一条无隐私的测试", systemImage: "play.fill") }.disabled(testing || !store.ready)
                if let verified = log.setupVerified {
                    Label("已收到测试文件 · " + InboxDay.format(verified, "M月d日 HH:mm:ss"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else if log.setupStarted != nil {
                    Text("尚未收到对应文件。请确认模板名未改、最后一步指向本机目录，首次运行已允许存储。完成后回到知更鸟。")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button("重试模板验证") { Task { await store.load() } }
                }
            } header: { Text("2 · 运行模板测试") }
              footer: { Text("只传入随机测试文字。通过表示保存与导入可用，不代表通知自动化已启用。") }
            Section {
                Text("在「快捷指令 → 自动化 → ＋ → 收到通知」选择测试来源和「立即运行」。若系统没有通知触发器或不提供文本，无法用此方式读取。")
                Text("动作一 · 文本").font(.headline)
                CaptureTextFields(manual: false)
                Text("动作二 · 运行快捷指令").font(.headline)
                Text("选择「知更鸟收集」，展开动作，将输入选为动作一的「文本」。不需要再加文件名、结束标记或存储动作。")
                Button("打开快捷指令") { if let url = URL(string: "shortcuts://") { UIApplication.shared.open(url) } }
            } header: { Text("3 · 创建个人自动化") }
              footer: { Text("请勿同时使用两个采集方法。若原来的网络上报动作仍开启，它会继续上传通知。") }
            Section {
                NavigationLink { IntakeDiagnostics() } label: { Label("收集诊断与验收", systemImage: "checklist") }
            } header: { Text("4 · 验证真实通知") }
              footer: { Text("先验收 3 条，再分别验证锁屏与划掉知更鸟。不显示正文时，请检查来源应用和系统通知设置。") }
        }.navigationTitle("配置快捷指令").navigationBarTitleDisplayMode(.inline)
    }
    private func sendTest() {
        let token = SetupSample.random()
        testing = true; error = nil
        Task {
            defer { testing = false }
            do {
                try await LocalLibrary.shared.startSetup(token)
                await store.load(scan: false)
                if !(await ShortcutKit.open(test: SetupSample.input(token))) { error = "无法打开快捷指令，请先添加模板。" }
            } catch { self.error = LocalStore.message(error) }
        }
    }
}
