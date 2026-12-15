import SwiftUI

struct BatchProgress: View {
    @EnvironmentObject private var store: LocalStore
    var body: some View {
        let job = store.batch
        HStack(spacing: 12) {
            if !job.paused || job.current != nil { ProgressView().controlSize(.small) }
            Text((job.paused ? "已暂停" : "解读中") + " · \(job.successes)" + (job.errors > 0 ? "，失败 \(job.errors)" : ""))
                .monospacedDigit()
            Spacer(minLength: 0)
            if job.paused { Button("继续") { store.runner.resume() } }
            else { Button("暂停") { store.runner.pause() } }
            Button("取消", role: .destructive) { store.runner.stop() }
        }.buttonStyle(.borderless).font(.subheadline)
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
                Section {
                    LabeledContent("已报告 Token", value: usage.metered > 0 ? usage.tokens.formatted() : "暂无数据")
                    LabeledContent("报告用量的成功请求", value: "\(usage.metered) 次")
                }
            } else { ProgressView() }
        }.navigationTitle("AI 调用统计").navigationBarTitleDisplayMode(.inline)
        .task(id: store.batch.current) { await refresh() }
        .refreshable { await refresh() }
    }
}
