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
            Toggle(isOn: Binding(get: { lock.enabled }, set: { requested in
                Task { await lock.verify(setting: requested) }
            })) { Label("Face ID 或设备密码解锁", systemImage: "faceid") }
            .disabled(lock.busy)
            if let error = lock.error { Text(error).font(.footnote).foregroundStyle(.secondary) }
        } header: { Text("应用锁") }
    }
}

struct CaptureGuide: View {
    @EnvironmentObject private var store: LocalStore
    var firstRun = false
    private static let shortcut = URL(string: "https://www.icloud.com/shortcuts/dbe45f997cee449bb742e6cdbc8fd490")!
    private static let editor = URL(string: "shortcuts://open-shortcut?name=知更鸟")!

    var body: some View {
        List {
            Section {
                Link(destination: Self.shortcut) {
                    Text("添加「知更鸟」快捷指令")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("setup.addShortcut")
            } header: { Text("1 · 添加快捷指令") }
              footer: {
                if firstRun {
                    Text("首次使用需完成配置。收到第一条通知后，自动进入「分组」。")
                } else {
                    Text("在打开的页面点「添加快捷指令」。已有这条指令，无需重复添加。")
                }
            }

            Section("2 · 选择要收集通知的 App") {
                VStack(alignment: .leading, spacing: 12) {
                    Link("打开「知更鸟」编辑页", destination: Self.editor)
                        .accessibilityIdentifier("setup.editShortcut")
                    Text("点黄框标记出的「App」添加想收集通知的应用")
                    Image("NotificationTrigger")
                        .resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel("示例：点「来自」和「的通知时」之间的 App")
                    Text("点「+」可继续添加更多应用")
                    Text("添加完App后，确保「自动化」打开")
                    Image("AutomationEnabled")
                        .resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel("示例：点通知条件旁的蓝色箭头，展开后打开「自动化」开关")
                }
                .buttonStyle(.borderless)
            }

            if firstRun {
                Section("等待第一条通知") {
                    Text("让选中的应用收到一条普通通知。系统询问是否允许保存时，请点「允许」。")
                    Text("回到知更鸟即可查看。没收到？下拉刷新。")
                    if store.scanError || (store.lastImport?.failed ?? 0) > 0 {
                        NavigationLink("收集遇到问题，查看原因") { CollectionIssues() }
                    }
                }
            }

            Section("遇到问题？") {
                NavigationLink("手动配置") { ManualCaptureGuide() }
            }
        }
        .refreshable { await store.load() }
        .navigationTitle("配置快捷指令").navigationBarTitleDisplayMode(.inline)
    }
}
