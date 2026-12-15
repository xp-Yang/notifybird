import SwiftUI

struct BatchControls: View {
    @EnvironmentObject private var store: LocalStore
    let day: Int
    let available: Bool
    let retry: Set<String>
    var body: some View {
        let job = store.batch
        let failed = job.failed(on: day).union(retry)
        Section {
            if job.running {
                HStack {
                    if !job.paused || job.current != nil { ProgressView().controlSize(.small) }
                    Text(job.paused ? (job.current == nil ? "已暂停" : "本组完成后暂停") : "正在解读")
                    Spacer()
                    if let date = job.day { Text(InboxDay.format(InboxDay.start(date), "M月d日")).foregroundStyle(.secondary) }
                }
                HStack {
                    Text("已完成 \(job.successes) · 失败 \(job.errors)").font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    if job.paused { Button("继续") { store.runner.resume() } }
                    else { Button("暂停") { store.runner.pause() } }
                    Button("取消", role: .destructive) { store.runner.stop() }.padding(.leading, 8)
                }.buttonStyle(.borderless)
            } else {
                Menu {
                    Button("解读全部符合条件的会话") { store.start(.all, day: day) }
                    Button("仅解读尚未生成的会话") { store.start(.missing, day: day) }
                    Button("仅更新有新消息的解读") { store.start(.updated, day: day) }
                    if !failed.isEmpty { Button("重试失败会话") { store.start(.selected(failed), day: day) } }
                } label: {
                    HStack {
                        Label("批量解读", systemImage: "sparkles").font(.headline)
                        Spacer(); Text(InboxDay.format(InboxDay.start(day), "M月d日")); Image(systemName: "chevron.down")
                    }.contentShape(Rectangle())
                }.disabled(!available || store.testing)
                if job.day == day, let note = job.note {
                    Text(note).font(.footnote).foregroundStyle(.secondary)
                }
            }
        } footer: {
            if let model = store.model, !job.running {
                Text("选择后直接发送到 \(model.model) · \(URL(string: model.base)?.host ?? model.base)。范围为所选日期的全部应用，不受下方筛选影响。可能收费，成功后覆盖原解读。")
            }
        }
    }
}

struct UsageView: View {
    @EnvironmentObject private var store: LocalStore
    @State private var usage: UsageSummary?
    @State private var error: String?
    private func refresh() async {
        do { usage = try await store.library.usage(); error = nil }
        catch { self.error = LocalStore.message(error) }
    }
    var body: some View {
        List {
            if let error { Text(error).foregroundStyle(.orange) }
            else if let usage {
                Section {
                    LabeledContent("发起调用", value: "\(usage.attempts) 次")
                    LabeledContent("成功", value: "\(usage.successes) 次")
                    LabeledContent("未成功或尚未完成", value: "\(usage.attempts - usage.successes) 次")
                    LabeledContent("其中连接测试", value: "\(usage.probes) 次")
                    if let last = usage.last { LabeledContent("最近调用", value: InboxDay.format(last,"M月d日 HH:mm:ss")) }
                } header: { Text("近 30 天 · 北京时间") }
                  footer: { Text("仅统计本机发起的请求，含测试和重试。失败、取消或中断的请求也可能计费。") }
                Section {
                    LabeledContent("已报告 Token", value: usage.metered > 0 ? usage.tokens.formatted() : "暂无数据")
                    LabeledContent("报告用量的成功请求", value: "\(usage.metered) 次")
                } footer: { Text("只累计成功响应中服务商返回的总用量，未报告的部分不估算。实际费用以服务商账单为准。") }
            } else { ProgressView() }
        }.navigationTitle("AI 调用统计").navigationBarTitleDisplayMode(.inline)
        .task(id: store.batch.current) { await refresh() }
        .refreshable { await refresh() }
    }
}
