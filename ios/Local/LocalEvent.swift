import Foundation

// Android's NotificationListenerService adapter and iOS intake target the same
// versioned envelope. Neither a remote inbox nor an API key is part of the event.
struct LocalEvent: Codable {
    let schema: Int
    let event_id: String
    let time_ms: Int64
    let app: String
    let title: String
    let body: String

    static func decode(_ data: Data) throws -> LocalEvent {
        guard data.count <= 140_000,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == ["schema", "event_id", "time_ms", "app", "title", "body"],
              let event = try? JSONDecoder().decode(LocalEvent.self, from: data) else { throw LocalIssue.tooLarge }
        return event
    }
    func entry(source: EntrySource, now: Date = .now) throws -> Entry {
        let date = Date(timeIntervalSince1970: Double(time_ms) / 1000)
        guard schema == 1, (1...96).contains(event_id.utf8.count),
              !event_id.matches(#"[^A-Za-z0-9_-]"#), time_ms > 0,
              date <= now.addingTimeInterval(60) else {
            throw LocalIssue.tooLarge
        }
        return try Entry.make(app: app, title: title, body: body, source: source, date: date,
                              id: "event-" + event_id.digest)
    }
}
