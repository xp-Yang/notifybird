import AppIntents
import Foundation

// Alternative to staging a file. No reading or querying the inbox from a shortcut.
struct SaveLocalNotice: AppIntent {
    static let title: LocalizedStringResource = "存入知更鸟"
    static let description = IntentDescription("只在这台 iPhone 保存一条通知，不联网，不调用 AI。")
    static let openAppWhenRun: Bool = false
    @Parameter(title: "应用名称") var app: String
    @Parameter(title: "通知文本") var notification: String
    static var parameterSummary: some ParameterSummary {
        Summary("将\(\.$app)的\(\.$notification)存入知更鸟")
    }
    func perform() async throws -> some IntentResult {
        do {
            let entry = try Entry.parse(app: app, notification: notification, source: .shortcut)
            try await LocalLibrary.shared.add(entry)
            await MainActor.run { NotificationCenter.default.post(name: .localNoticeSaved, object: nil) }
            return .result()
        } catch let error as LocalIssue { throw error }
        catch { throw LocalIssue.storage }
    }
}

extension Notification.Name {
    static let localNoticeSaved = Notification.Name("localNoticeSaved")
}
