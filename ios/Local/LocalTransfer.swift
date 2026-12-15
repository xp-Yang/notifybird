import Foundation
import CryptoKit

// One-off paired-device transfer. No remote reader, login, private key or
// import button in the app. Only explicit launch arguments arm the receiver.
struct ArchiveNotice: Codable {
    let id: String
    let time_ms: Int64
    let app, title, subtitle, body, sender: String

    func local(now: Date) throws -> Entry {
        let date = Date(timeIntervalSince1970: Double(time_ms) / 1000)
        guard id.utf8.count == 64, !id.matches("[^a-f0-9]"), time_ms > 0,
              date <= now.addingTimeInterval(60), sender.unicodeScalars.count <= 512,
              !sender.contains("\0"), subtitle.unicodeScalars.count <= 2048 else { throw LocalIssue.invalid }
        let parts = [subtitle.trimmed, body.trimmed].filter { !$0.isEmpty }
        let text = parts.isEmpty ? (title.trimmed.isEmpty ? "［无正文］" : title) : parts.joined(separator: "\n")
        let item = try Entry.make(app: app, title: title, body: text, source: .archive,
                                  date: date, id: "v1-" + ("notifybird.archive.v1:" + id).digest)
        if item.hidden { return item }
        if Entry.sensitive(sender) {
            return try Entry.make(app: app, title: "", body: "［敏感内容已过滤］", source: .archive, date: date, id: item.id)
        }
        return Entry(id: item.id, date: date, source: .archive, app: item.app, title: item.title,
                     body: item.body, sender: sender.trimmed.isEmpty ? item.sender : sender.trimmed,
                     kind: item.kind, hidden: false)
    }
}

struct ArchiveReceipt: Codable {
    let digest: String
    let before, inserted, matched, deleted, after, versions: Int
}

enum ArchiveTransfer {
    typealias PrivateKey = Curve25519.KeyAgreement.PrivateKey
    static let capacity = 16 * 1024 * 1024
    static func fingerprint(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private static func key(_ own: PrivateKey, _ peer: Data) throws -> SymmetricKey {
        let other = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer)
        let secret = try own.sharedSecretFromKeyAgreement(with: other)
        return secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data("notifybird.v1.transfer".utf8),
                                             sharedInfo: Data("archive-notices-only".utf8), outputByteCount: 32)
    }
    static func seal(_ json: Data, sender: PrivateKey, recipient: Data) throws -> Data {
        guard json.count <= capacity - 60,
              let box = try AES.GCM.seal(json, using: key(sender, recipient)).combined else { throw LocalIssue.tooLarge }
        return sender.publicKey.rawRepresentation + box
    }
    static func decode(_ packet: Data, recipient: PrivateKey, expected: String, now: Date) throws -> [Entry] {
        let sender = packet.prefix(32)
        guard packet.count <= capacity, packet.count > 60, fingerprint(sender) == expected else { throw LocalIssue.invalid }
        let box = try AES.GCM.SealedBox(combined: packet.dropFirst(32))
        let json = try AES.GCM.open(box, using: key(recipient, sender))
        let notices = try JSONDecoder().decode([ArchiveNotice].self, from: json)
        guard !notices.isEmpty, notices.count <= 20_000,
              Set(notices.map(\.id)).count == notices.count else { throw LocalIssue.invalid }
        return try notices.map { try $0.local(now: now) }
    }
}

#if os(iOS)
extension LocalLibrary {
    // Only under private, backup-excluded Application Support. The sender's
    // ephemeral public key is pinned by the launch argument, never by the file.
    func receiveArchive(_ pin: String) async throws {
        guard pin.utf8.count == 64, !pin.matches("[^a-f0-9]") else { throw LocalIssue.invalid }
        let root = try LocalVault.folder(URL.applicationSupportDirectory.appendingPathComponent("LocalInbox", isDirectory: true))
        func file(_ suffix: String) -> URL { root.appendingPathComponent("transfer-" + pin + suffix) }
        let pub = file(".pub"), packet = file(".box"), receipt = file(".receipt")
        let fm = FileManager.default
        guard !fm.fileExists(atPath: receipt.path), !fm.fileExists(atPath: pub.path) else { return }
        let recipient = ArchiveTransfer.PrivateKey()
        try recipient.publicKey.rawRepresentation.write(to: pub, options: [.atomic, .completeFileProtection])
        defer { try? fm.removeItem(at: pub); try? fm.removeItem(at: packet) }
        for _ in 0..<360 {
            try await Task.sleep(for: .milliseconds(350))
            guard fm.fileExists(atPath: packet.path) else { continue }
            // URL.resourceValues can cache the first, partial file size for
            // the entire session. Stat afresh each time and bound the read.
            let attributes = try fm.attributesOfItem(atPath: packet.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.intValue,
                  size <= ArchiveTransfer.capacity else { throw LocalIssue.invalid }
            guard size > 60 else { continue }
            let handle = try FileHandle(forReadingFrom: packet)
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount: size + 1), data.count == size else { continue }
            // Incomplete copies have no valid authentication tag. Retry until
            // the transfer finishes without committing a partial batch.
            let rows: [Entry]
            do { rows = try ArchiveTransfer.decode(data, recipient: recipient, expected: pin, now: .now) }
            catch is CryptoKitError { continue }
            try Task.checkCancellation()
            let result = try importArchive(rows, digest: ArchiveTransfer.fingerprint(data))
            try JSONEncoder().encode(result).write(to: receipt, options: [.atomic, .completeFileProtection])
            return
        }
        throw LocalIssue.storage
    }
}
#endif
