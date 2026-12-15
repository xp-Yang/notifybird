import SwiftUI

struct IntakeDiagnostics: View {
    @EnvironmentObject private var store: LocalStore
    private var log: IntakeLog { store.data.intake }
    private func stamp(_ date: Date) -> String { InboxDay.format(date, "M月d日 HH:mm:ss") }

    var body: some View {
        List {
            Section("收集情况 · 北京时间") {
                LabeledContent("今日已处理消息", value: "\(log.processed) 条")
                if let latest = store.data.latest {
                    LabeledContent("最近消息", value: latest.app)
                    LabeledContent("消息时间", value: stamp(latest.date))
                    if latest.genericPreview {
                        Text("只收到消息提示。想查看正文，请开启来源应用的通知预览。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            selfCheck
        }
        .navigationTitle("诊断").navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.load() }
    }

    private var selfCheck: some View {
        Section {
            switch store.checkStatus {
            case .idle:
                checkButton("运行 100 条自检")
            case .running:
                HStack { ProgressView(); Text("正在检查 100 条测试消息…") }
            case .passed(let date):
                Label("自检成功 · 100/100 条", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green).font(.headline)
                Text(stamp(date)).font(.caption).foregroundStyle(.secondary)
                checkButton("重新自检")
            case .failed(let reason):
                Label("自检失败", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.headline)
                Text(reason).font(.subheadline)
                checkButton("重试自检")
            }
        } header: { Text("本机自检") }
          footer: { Text("只检查本机处理消息的能力，不测试通知自动化。测试消息不会出现在收件箱里。") }
    }
    private func checkButton(_ title: String) -> some View {
        Button(title) { Task { await store.checkSamples() } }.disabled(!store.ready)
    }
}

// Available from the first-run guide or inbox only when collection has a problem.
struct CollectionIssues: View {
    @EnvironmentObject private var store: LocalStore
    @State private var selected: LocalDrop.Problem?
    private var pending: [LocalDrop.Problem] { store.lastImport?.problems ?? [] }
    var body: some View {
        List {
            if store.scanError {
                Text("请解锁设备，检查剩余空间后重试。")
            } else if pending.isEmpty {
                Label("目前没有收集问题", systemImage: "checkmark.circle")
            } else {
                ForEach(pending) { problem in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(problem.reason.reason)
                        if problem.removable {
                            Button("查看并删除…", role: .destructive) { selected = problem }
                                .font(.footnote).buttonStyle(.borderless)
                        }
                    }
                }
            }
            if store.scanError || !pending.isEmpty {
                Button("重试") { Task { await store.load() } }
            }
        }
        .navigationTitle("收集问题").navigationBarTitleDisplayMode(.inline)
        .alert("永久删除这个暂存文件？", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }), presenting: selected) { file in
            Button("删除文件", role: .destructive) { Task { await store.discard(file) } }
            Button("取消", role: .cancel) {}
        } message: { file in Text("\(file.name)\n可能有尚未收集的通知，请先在「文件」中核实。不会删除已保存的消息。") }
    }
}
