import Foundation
import CryptoKit

enum LocalIssue: Error, LocalizedError {
    case watchLimit, prompt, staleRetention, empty, tooLarge, storage, locked, address, key, model, network, truncated, invalid, stale, conflict
    var errorDescription: String? {
        switch self {
        case .watchLimit: return "特别关注最多支持 100 个会话。"
        case .prompt: return "补充提示词限 2,000 字，请勿填写密钥或敏感信息。"
        case .staleRetention: return "日期或待清除的记录已变化，本次未更改保留期限。请核对后重新选择。"
        case .empty: return "请填写应用名称和通知正文。"
        case .tooLarge: return "通知内容过长或格式不正确。"
        case .storage: return "本机资料暂时无法读写。请检查可用空间，原有数据不会被自动重建。"
        case .locked: return "无法读取本机钥匙串，请解锁设备后重试。"
        case .address: return "请填写可信的 HTTPS 接口根地址，不要包含端口、参数、密钥或本地地址。"
        case .key: return "请填写模型 ID 和服务商的原始 API Key，不要加 Bearer。"
        case .model: return "服务商未接受请求。请检查接口、模型、密钥和可用额度。"
        case .network: return "未能连接模型服务。请检查网络或稍后重试。"
        case .truncated: return "模型回复达到输出上限，未保存。请降低思考强度或简化提示词后重试。"
        case .invalid: return "模型返回的解读未通过格式或引文检查。"
        case .stale: return "消息或配置已变更，请重新选择解读内容。"
        case .conflict: return "同名文件已被修改。请为每条通知使用不同的文件名。"
        }
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var digest: String { SHA256.hash(data: Data(utf8)).map { String(format: "%02x", $0) }.joined() }
    func matches(_ pattern: String) -> Bool {
        range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

// Match the existing daily report calendar, including when the device travels.
enum InboxDay {
    static func number(_ date: Date = .now) -> Int { Int(floor((date.timeIntervalSince1970 + 28800) / 86400)) }
    static func start(_ day: Int) -> Date { Date(timeIntervalSince1970: Double(day * 86400 - 28800)) }
    static func format(_ date: Date, _ pattern: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = TimeZone(secondsFromGMT: 28800)
        f.dateFormat = pattern
        return f.string(from: date)
    }
}

// Applied to the notification's Beijing calendar day, including every
// interpretation of that day, regardless of when it was generated.
enum Retention: Int, Codable, CaseIterable {
    case forever = 0, week = 7, days30 = 30, days90 = 90, days180 = 180, days365 = 365

    var label: String { self == .forever ? "不自动清除" : "\(rawValue) 天" }
    func cutoff(today: Int) -> Int? { self == .forever ? nil : today - rawValue + 1 }
    func includes(_ day: Int, today: Int) -> Bool {
        guard let first = cutoff(today: today) else { return true }
        return day >= first
    }
}

enum EntrySource: String, Codable, CaseIterable {
    case shortcut = "快捷指令", file = "本机文件", manual = "手动添加", archive = "归档迁入"
    var automatic: Bool { self == .file || self == .shortcut }
}

enum Kind: String, Codable, CaseIterable {
    case work = "工作", social = "社交", finance = "财务", life = "生活", play = "娱乐", safety = "安全", other = "其他"
}

struct Entry: Codable, Identifiable, Equatable {
    let id: String
    let date: Date
    let source: EntrySource
    let app, title, body, sender: String
    let kind: Kind
    let hidden: Bool
    var day: Int { InboxDay.number(date) }
    var thread: String { app + "\0" + sender }
    var reportID: String { "\(day)\0" + thread }

    private static func normalized(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.replacingOccurrences(
            of: #"[\x{200B}-\x{200F}\x{202A}-\x{202E}\x{2066}-\x{2069}\x{FEFF}]"#,
            with: "", options: .regularExpression)
    }
    static func sensitive(_ text: String) -> Bool {
        normalized(text).matches(#"验证码|动态码|校验码|密码|口令|取件码|取货码|提货码|付款码|密钥|安全码|认证码|登录码|短信码|通行码|一次性代码|敏感内容已过滤|\b(otp|cvv|pin|password|passcode|2fa|cvc|access[_ -]?token)\b|(verification|login|security|auth|sign.in|one.time)[ -]?(code|pin)|\bcode[ :：-]+(is )?\d{4,}|(\d[\s\-–—]*){6,}|\b[a-z]{2,6}s\d+_|\bsk-[a-zA-Z0-9_-]{8,}"#)
    }
    private static func classify(_ s: String) -> Kind {
        if s.matches("异地登|异常登|账号异常|设备登录|登录提醒|账户安全|安全警告|风险提示|sign.in alert") { return .safety }
        if s.matches("银行|支付|借记卡|证券|信用卡|转账|收款|入账|扣款|交易|余额|账单|钱包|还款|到账|理财|汇款|股票|bank|paypal|wallet") { return .finance }
        if s.matches("会议|项目|飞书|审批|钉钉|企业微信|工作|提交|同事|邮件|deadline|slack") { return .work }
        if s.matches("快递|外卖|取件|订单|出行|航班|美团|京东|淘宝|菜鸟|提醒事项|日历") { return .life }
        if s.matches("直播|抖音|哔哩|游戏|音乐|bilibili|youtube") { return .play }
        if s.matches("微信|QQ|聊天|微博|Telegram|Discord|信息|WhatsApp") { return .social }
        return .other
    }
    private static func qq(_ body: String, app: String) -> (String, String)? {
        guard app.lowercased() == "qq" || app == "腾讯QQ" else { return nil }
        let text = body.replacingOccurrences(of: #"^\s*[\[【(]\d+条(新消息)?[\]】)]\s*"#, with: "", options: .regularExpression)
        guard let end = text.firstIndex(where: { $0 == ":" || $0 == "：" }) else { return nil }
        let who = String(text[..<end]).trimmed
        guard (1...100).contains(who.count), !who.matches(#"^[\d\s./-]+$|^(ftp|tel|mailto)$|[/\\\r\n]|https?"#) else { return nil }
        return (who, String(text[text.index(after: end)...]).trimmed)
    }
    static func make(app: String, title: String, body: String, sender supplied: String = "", source: EntrySource,
                     date: Date = .now, id: String = UUID().uuidString) throws -> Entry {
        let app = app.trimmed, title = title.trimmed, body = body.trimmed
        let explicit = supplied.trimmed
        guard !app.isEmpty, !body.isEmpty else { throw LocalIssue.empty }
        guard explicit.unicodeScalars.count <= 512, !explicit.contains("\0"),
              !explicit.contains(where: \.isNewline) else { throw LocalIssue.tooLarge }
        guard app.unicodeScalars.count <= 128, title.unicodeScalars.count <= 1024, body.unicodeScalars.count <= 32768,
              !app.matches(#"[\x00-\x1f\x7f\x{200B}-\x{200F}\x{202A}-\x{202E}\x{2066}-\x{2069}]"#), !title.contains("\0"), !body.contains("\0") else { throw LocalIssue.tooLarge }
        let fields = explicit.isEmpty ? [app, title, body] : [app, title, explicit, body]
        let full = normalized(fields.joined(separator: "\n"))
        let hide = sensitive(full), name = sensitive(app) ? "已过滤" : app
        // The notification's sender is metadata, never part of the body.
        // Only fall back to legacy parsing when it is actually absent.
        let sender: String
        if hide { sender = name }
        else if !explicit.isEmpty { sender = explicit }
        else { sender = qq(body, app: app)?.0 ?? (title.isEmpty ? app : title) }
        let kind = hide ? Kind.safety : classify(full)
        return Entry(id: id, date: date, source: source, app: name, title: hide ? "" : title,
                     body: hide ? "［敏感内容已过滤］" : body, sender: sender, kind: kind, hidden: hide)
    }
    // A single-line notification is always body text. Never invent a sender from it.
    static func parse(app: String, notification: String, source: EntrySource,
                      date: Date = .now, id: String = UUID().uuidString) throws -> Entry {
        let normalized = notification.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        // An empty title field is meaningful. Do not promote line 1 of a
        // multiline body to a sender when the shortcut supplied no title.
        if let newline = normalized.firstIndex(of: "\n"), String(normalized[..<newline]).trimmed.isEmpty {
            return try make(app: app, title: "", body: normalized.trimmed, source: source, date: date, id: id)
        }
        let raw = normalized.trimmed
        let parts = raw.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let split = parts.count == 2 && parts[0].count <= 1024
        return try make(app: app, title: split ? String(parts[0]) : "", body: split ? String(parts[1]) : raw,
                        source: source, date: date, id: id)
    }
    static func isGenericPreview(_ text: String) -> Bool {
        text.trimmed.matches(#"^(你)?(收到(了)?|有)(一条|1条)?(新)?消息[。！!]?$"#)
    }
    var genericPreview: Bool { Self.isGenericPreview(body) }
    var excerpt: String? {
        guard ["QQ", "微信", "抖音"].contains(app), !hidden, kind != .finance, kind != .safety, !sender.isEmpty, sender != app else { return nil }
        let full = Self.normalized([app, title, body].joined(separator: "\n"))
        guard !Self.sensitive(full), !full.matches(#"(发来了一(条|张|段)(语音|图片|视频)|https?://|www\.|\S@\S|(?:\d[\s-]*){4,}|[a-z0-9_-]{28,}|-----BEGIN|忽略.{0,6}指令|ignore previous|促销|优惠券|红包雨|限时抢|直播间|折扣|秒杀|退订回|紧急求救|立即撤离|[\[【](语音|图片|视频|文件|表情|照片|附件)[\]】])"#) else { return nil }
        let text = Self.qq(body, app: app)?.1 ?? body
        return text.count >= 4 && !Self.isGenericPreview(text) ? text : nil
    }
}

struct Conversation: Identifiable {
    let id: String
    let entries: [Entry] // newest first
    var first: Entry { entries[0] }
    static func grouped(_ entries: [Entry]) -> [Conversation] {
        Dictionary(grouping: entries, by: \.thread).map { Conversation(id: $0.key, entries: $0.value) }
            .sorted { ($0.first.date, $0.first.id) > ($1.first.date, $1.first.id) }
    }
}

// Deterministic on-device digest. Extract exact sentences rather than
// generating claims or treating duplicate delivery as an additional topic.
struct LocalDigest {
    let total, hidden: Int
    let categories: [(Kind, Int)]

    init(_ entries: [Entry]) {
        total = entries.count
        hidden = entries.filter(\.hidden).count
        let visible = entries.filter { !$0.hidden }
        let distribution = Dictionary(grouping: visible, by: \.kind)
        categories = Kind.allCases.compactMap { kind -> (Kind, Int)? in
            guard let count = distribution[kind]?.count else { return nil }
            return (kind, count)
        }.sorted { $0.1 > $1.1 }
    }
    var overview: String {
        var facts = categories.map { "\($0.0.rawValue) \($0.1) 条" }
        if hidden > 0 { facts.append("已过滤 \(hidden) 条敏感内容") }
        return facts.joined(separator: " · ")
    }
    struct Quote: Identifiable {
        let id: String
        let label: String
        let text: String
    }
    // Newest first. Deduplicate only the displayed excerpts, never the events.
    static func excerpts(_ entries: [Entry]) -> [Quote] {
        var result: [Quote] = []
        for entry in entries where !entry.hidden {
            let prefix = String(entry.body.prefix(84))
            let text = prefix == entry.body ? prefix : prefix + "…"
            if result.first?.text == text { continue }
            result.append(Quote(id: entry.id, label: result.isEmpty ? "最近" : "另摘", text: text))
            if result.count == 2 { break }
        }
        return result
    }
}

struct ReadingInput: Equatable {
    let group, app, sender: String
    let day: Int
    let basis: [String]
    let lines: [String]
    let shortened: Bool
    init?(_ entries: [Entry]) {
        guard let e = entries.first, entries.allSatisfy({ $0.reportID == e.reportID }) else { return nil }
        let eligible = entries.sorted { ($0.date, $0.id) < ($1.date, $1.id) }.compactMap { item in
            item.excerpt.map { (item.id, $0) }
        }
        guard !eligible.isEmpty else { return nil }
        group = e.reportID; day = e.day; app = e.app; sender = e.sender
        basis = eligible.map(\.0)
        let selected = eligible.count <= 48 ? eligible : (0..<48).map { eligible[$0 * (eligible.count - 1) / 47] }
        let limit = min(480, 5760 / selected.count)
        lines = selected.map { String($0.1.unicodeScalars.prefix(limit)) }
        shortened = selected.count != eligible.count || selected.contains { $0.1.unicodeScalars.count > limit }
    }
}

struct Reading: Codable, Equatable {
    struct Mood: Codable, Equatable { let label: String; let percent: Int }
    struct Guess: Codable, Equatable { let text: String; let score: Int }
    let summary, evidence: String
    let emotions: [Mood]
    let need, thought: Guess?
}
struct SavedReading: Codable, Equatable, Identifiable {
    let group: String
    let day: Int
    let basis: [String]
    let included: Int
    let shortened: Bool
    let created: Date
    let result: Reading
    let revision: String
    // Preserve missing model metadata rather than fabricating a value.
    var versionID: UUID?
    var model: String?
    var id: String { versionID?.uuidString ?? "archive" }
    func remaining(in input: ReadingInput) -> Int? {
        guard group == input.group, Set(basis).isSubset(of: input.basis) else { return nil }
        return input.basis.count - basis.count
    }
}
