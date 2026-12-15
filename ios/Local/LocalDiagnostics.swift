import SwiftUI

struct IntakeDiagnostics: View {
    @EnvironmentObject private var store: LocalStore
    @State private var selected: LocalDrop.Problem?
    @State private var testing = false
    @State private var testError: String?
    @State private var goal = 3
    @State private var endTrial = false
    @State private var detail = false
    private var log: IntakeLog { store.data.intake }
    private var pending: [LocalDrop.Problem] { store.lastImport?.problems ?? [] }
    private var status: String {
        if store.scanError || !store.ready { return "暂时无法检查" }
        if !pending.isEmpty { return "还有 \(pending.count) 个文件待处理" }
        if log.lastFile == nil && log.lastAction == nil {
            return store.data.latest != nil ? "已保留自动收集的记录" : "尚未观察到自动收集"
        }
        return "已处理已识别的暂存文件"
    }
    private func stamp(_ date: Date?) -> String {
        date.map { InboxDay.format($0, "M月d日 HH:mm:ss") } ?? "暂无记录"
    }
    var body: some View {
        List {
            Section {
                Label(status, systemImage: "tray.and.arrow.down").font(.headline)
                HStack {
                    metric(log.files, "文件导入")
                    Divider()
                    metric(log.actions, "直接存入")
                    Divider()
                    metric(pending.count, "当前异常")
                }.padding(.vertical, 6)
                if store.scanError || !pending.isEmpty {
                    Button("重试未处理文件") { Task { await store.load() } }
                }
            } header: { Text("今天的收集 · 北京时间") }
              footer: { Text("仅统计自动收集的消息，不含自检。知更鸟无法获知未触发的系统通知数量。") }
            if !pending.isEmpty || store.scanError { failures }
            if let trial = log.trial { runningTrial(trial) } else { newTrial }
            if let e = store.data.latest {
                Section("最近一次收集") {
                    LabeledContent("来源", value: e.app + " · " + e.source.rawValue)
                    LabeledContent("消息时间", value: stamp(e.date))
                    if e.hidden { Text("这条消息已被本机敏感信息规则过滤。") }
                    else if e.genericPreview { Text("只收到新消息提示，未见具体正文。请检查来源应用的通知预览设置。") }
                    else { LabeledContent("解析结果", value: e.title.isEmpty ? "仅正文" : "标题和正文") }
                }
            }
            Section("本机收集记录") {
                LabeledContent("最近检查", value: stamp(log.lastCheck))
                LabeledContent("最近文件入库", value: stamp(log.lastFile))
                LabeledContent("最近直接存入", value: stamp(log.lastAction))
                if let last = log.latestBatch {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("上次处理文件 · " + stamp(last.date)).font(.footnote).foregroundStyle(.secondary)
                        Text("新增 \(last.imported) · 重投 \(last.duplicate) · 当时异常 \(last.failed)")
                    }
                }
            }
            Section {
                if let probe = log.probe {
                    LabeledContent("上次文件自检", value: "\(probe.indices.count)/\(probe.total) 条")
                    Text(stamp(probe.date)).font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    testing = true; testError = nil
                    Task {
                        defer { testing = false }
                        do { try await store.checkSamples(100) }
                        catch { testError = LocalStore.message(error) }
                    }
                } label: {
                    if testing { ProgressView("检查中…") }
                    else { Label("运行 100 条文件自检", systemImage: "doc.on.doc") }
                }.disabled(testing || !store.ready)
                if let testError { Text(testError).foregroundStyle(.orange) }
            } header: { Text("仅检查本机文件通道") }
              footer: { Text("临时生成 100 个样本，逐一解析、加密写入、读回并清理。不写入个人消息列表，不测试系统通知触发和锁屏授权。") }
        }
        .navigationTitle("收集诊断与验收").navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.load() }
        .alert("永久删除这个暂存文件？", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }), presenting: selected) { file in
            Button("删除文件", role: .destructive) { Task { await store.discard(file) } }
            Button("取消", role: .cancel) {}
        } message: { file in Text("\(file.name)\n文件中可能有尚未入库的通知。请先在「文件」中核实。不会删除已入库消息。") }
        .alert("结束本轮验收？", isPresented: $endTrial) {
            Button("结束验收") { Task { await store.trial(nil) } }
            Button("取消", role: .cancel) {}
        } message: { Text("仅清除本轮验收标记。实际采集的消息仍保留在分组中。") }
    }
    private func metric(_ n: Int, _ title: String) -> some View {
        VStack(spacing: 5) {
            Text("\(n)").font(.title2.weight(.semibold).monospacedDigit())
            Text(title).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity)
    }
    private var failures: some View {
        Section {
            if store.scanError { Text("无法检查目录。请确认已解锁、空间足够，且「我的 iPhone / 知更鸟 / 待导入」可用。") }
            if let seconds = store.retryDelay {
                Label("前台自动重试间隔：\(seconds) 秒", systemImage: "arrow.clockwise").font(.footnote)
            }
            ForEach(pending) { problem in
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: problem.name).lineLimit(2).truncationMode(.middle).font(.subheadline.weight(.medium))
                    Text(problem.reason.reason).font(.footnote).foregroundStyle(.secondary)
                    if problem.removable {
                        Button("删除此暂存文件", role: .destructive) { selected = problem }
                            .font(.footnote).buttonStyle(.borderless)
                    }
                }.padding(.vertical, 3)
            }
        } header: { Text("未处理文件") }
          footer: { Text("不完整或暂时读写失败的文件会在前台重试。可在系统「文件」中修复后重新检查。这里只显示知更鸟命名的 TXT / JSON 文件。") }
    }
    private var newTrial: some View {
        Section {
            Picker("预期消息数", selection: $goal) {
                ForEach([3, 10, 100], id: \.self) { n in Text("\(n) 条").tag(n) }
            }
            Button("开始通知验收") { Task { await store.trial(CaptureTrial(goal: goal)) } }.disabled(!store.ready)
        } header: { Text("验收真实通知") }
          footer: { Text("关闭覆盖，建议用毫秒时间戳生成文件名。系统自动编号的文件也能导入。由另一台设备发送指定编号，不要直接点播放。进度保存在本机，划掉知更鸟后仍可回来查看。") }
    }
    @ViewBuilder private func runningTrial(_ trial: CaptureTrial) -> some View {
        let count = store.data.progress
        let missing = (1...trial.goal).filter { !count.unique.contains($0) }
        Section {
            VStack(alignment: .leading, spacing: 10) {
                Text("已找到 \(count.unique.count) / \(trial.goal) 个编号").font(.headline)
                ProgressView(value: Double(count.unique.count), total: Double(trial.goal))
                Text("文件 \(count.files) · 直接存入 \(count.direct) · 重复编号 \(count.duplicates)")
                    .font(.footnote).foregroundStyle(.secondary)
                if !missing.isEmpty {
                    Text("未找到：" + missing.map(String.init).joined(separator: "、")).font(.footnote).foregroundStyle(.orange)
                }
            }.padding(.vertical, 4)
            Text("1. 记下下面的测试文本，再从多任务划掉知更鸟。用另一台设备向选中的应用连续发送 \(trial.goal) 条消息，每条只发一行。")
            ForEach(1...min(trial.goal, 3), id: \.self) { n in
                Text(verbatim: trial.text(n)).font(.body.monospaced()).textSelection(.enabled)
            }
            if trial.goal > 3 { Text("依次递增至 " + trial.text(trial.goal)).font(.footnote) }
            Text("2. 在重新打开知更鸟前，用系统「文件」检查是否已产生对应数量的独立文件。再打开知更鸟，回到这里核对编号。")
            DisclosureGroup("怎样判断问题出在哪一步？", isExpanded: $detail) {
                Text("系统没有显示通知：检查来源权限、专注模式和网络。通知已出现但没有文件：检查自动化、变量、路径及锁屏授权。已有文件但没有编号：核对上方异常列表或原文是否被隐藏、折叠。")
                    .font(.subheadline)
            }
            Button("结束本轮验收") { endTrial = true }
        } header: { Text("通知验收 · " + stamp(trial.start)) }
          footer: { Text("仅匹配本轮标记的文件或快捷指令消息。重复按编号统计；删除对应原文将影响结果。编号齐全不代表系统会交付所有通知。") }
    }
}
