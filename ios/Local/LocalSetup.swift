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
    @Environment(\.openURL) private var openURL
    @State private var launching = false
    @State private var launchFailed = false
    private static let editor = URL(string: "shortcuts://open-shortcut?name=\(InboxTrial.shortcut)")!

    private static let shareURL = URL(string: "https://www.icloud.com/shortcuts/5f3424a05c90479bb994a03b237719f1")!

    var body: some View {
        ScrollViewReader { proxy in
            steps.onChange(of: store.finishingSetup, initial: true) { _, finishing in
                if firstRun && finishing { proxy.scrollTo("authorize", anchor: .center) }
            }
        }
    }

    private var steps: some View {
        List {
            Section {
                Link(destination: Self.shareURL) {
                    Text("添加「知更鸟-聆听」快捷指令")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("setup.addShortcut")
            } header: { Text("1 · 添加快捷指令") }
              footer: { Text("请只启用一条收集指令。") }

            Section("2 · 选择要收集通知的 App") {
                VStack(alignment: .leading, spacing: 12) {
                    Link("打开「知更鸟-聆听」编辑页", destination: Self.editor)
                        .accessibilityIdentifier("setup.editShortcut")
                    Text("点「App」选择应用，点「+」可继续添加。")
                    Image("NotificationTrigger")
                        .resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel("示例：点通知条件中黄色方框内的 App")
                    Text("点蓝色箭头，打开「自动化」。")
                    Image("AutomationEnabled")
                        .resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel("示例：点通知条件旁的蓝色箭头，展开后打开「自动化」开关")
                }
                .buttonStyle(.borderless)
            }

            Section("3 · 授权文件访问") {
                Text("若系统询问是否允许「知更鸟-聆听」输出 1 个文本项目，点「允许一次」。")
                Button {
                    launching = true
                    launchFailed = false
                    Task { await authorize() }
                } label: {
                    Text(launching ? "正在打开…" : "授权文件访问")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .disabled(launching || !store.ready)
                .accessibilityIdentifier("setup.authorize")
                .id("authorize")

                if launchFailed {
                    Text("无法打开快捷指令。请确认已添加「知更鸟-聆听」，再试一次。")
                } else if let trial = store.data.intake.pendingTrial, !launching {
                    Text(trial.interrupted ? "试写未完成，请再点「授权文件访问」。" : "尚未确认试写。请确认保存位置是 notify-bird-inbox，再点「授权文件访问」。")
                } else if !firstRun, let verified = store.data.intake.verifiedAt {
                    Label("上次试写成功：\(InboxDay.format(verified, "M月d日 HH:mm"))", systemImage: "checkmark.circle")
                } else {
                    Text("试写成功后会自动进入「分组」。试写不代表自动化已开启。")
                }
                if store.scanError || (store.lastImport?.failed ?? 0) > 0 {
                    NavigationLink("收集遇到问题，查看原因") { CollectionIssues() }
                }
            }

            Section("遇到问题？") {
                NavigationLink("手动配置") { ManualCaptureGuide() }
            }
        }
        .refreshable { await store.load() }
        .navigationTitle("配置快捷指令").navigationBarTitleDisplayMode(.inline)
    }

    @MainActor private func authorize() async {
        do {
            let request = try await store.library.beginInboxTrial()
            await store.load(scan: false)
            guard store.ready else { launching = false; return }
            openURL(request.runURL) { accepted in
                launchFailed = !accepted
                launching = false
            }
        } catch {
            launching = false
            store.issue = LocalStore.message(error)
        }
    }
}

struct SetupSuccess: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false
    let onFinish: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.16).ignoresSafeArea()
            VStack(spacing: 14) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 58, weight: .medium))
                    .foregroundStyle(.green).accessibilityHidden(true)
                Text("配置成功").font(.title3.bold())
                    .accessibilityIdentifier("setup.success")
            }
            .padding(.horizontal, 42).padding(.vertical, 28)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 26))
            .shadow(color: .black.opacity(0.12), radius: 18, y: 6)
            .scaleEffect(visible || reduceMotion ? 1 : 0.82)
        }
        .opacity(visible ? 1 : 0)
        .task(id: phase) {
            guard phase == .active else { return }
            do {
                // Let the guide settle after the system switches back from Shortcuts.
                if !visible {
                    try await Task.sleep(for: .milliseconds(250))
                    withAnimation(reduceMotion ? nil : .spring(duration: 0.36, bounce: 0.24)) {
                        visible = true
                    }
                    AccessibilityNotification.Announcement("配置成功").post()
                }
                try await Task.sleep(for: .milliseconds(1500))
                onFinish()
            } catch {
                // On interruption, wait for the foreground task to resume the transition.
                return
            }
        }
    }
}
