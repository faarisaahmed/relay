import Foundation

// These mirror the JSON the Mac sends (server/model.go).

enum Status { static let failed = -1, pending = 0, sent = 1, delivered = 2, read = 3, played = 4 }

let statusChat = "status@broadcast"

struct Message: Codable, Equatable, Identifiable {
    var id: String
    var chat: String
    var sender: String
    var fromMe: Bool?
    var ts: Int64
    var kind: String
    var text: String?
    var status: Int
    var media: Media?
    var quote: Quote?
    var reactions: [Reaction]?
    var mentions: [String]?
    var poll: Poll?
    var location: Location?
    var contacts: [ContactCard]?
    var link: LinkInfo?
    var edited: Bool?
    var revoked: Bool?
    var starred: Bool?
    var forwarded: Bool?
    var viewOnce: Bool?
    var color: UInt32?
    var post: Int?
    var views: Int?
    var counts: [String: Int]?
    var seq: Int64

    var mine: Bool { fromMe ?? false }
    var isRevoked: Bool { revoked ?? false }
    var isStarred: Bool { starred ?? false }
    var body: String { text ?? "" }
    var date: Date { Date(timeIntervalSince1970: Double(ts) / 1000) }
}

struct Media: Codable, Equatable {
    var mime: String?
    var size: Int64?
    var w: Int?
    var h: Int?
    var duration: Int?
    var file: String?
    var thumb: Data?
    var wave: Data?
    var gif: Bool?
    var animated: Bool?
}

struct Quote: Codable, Equatable {
    var id: String
    var sender: String
    var kind: String
    var text: String?
    var chat: String?
}

struct Reaction: Codable, Equatable { var emoji: String; var sender: String; var ts: Int64? }

struct Poll: Codable, Equatable {
    var name: String
    var multi: Bool?
    var options: [Option]
    struct Option: Codable, Equatable { var name: String; var voters: [String]? }
}

struct Location: Codable, Equatable {
    var lat: Double
    var lng: Double
    var name: String?
    var addr: String?
    var live: Bool?
}

struct ContactCard: Codable, Equatable { var name: String; var vcard: String }

struct LinkInfo: Codable, Equatable { var url: String; var title: String?; var desc: String?; var thumb: Data? }

struct Last: Codable, Equatable {
    var id: String
    var sender: String
    var fromMe: Bool?
    var kind: String
    var text: String?
    var file: String?
    var status: Int
    var revoked: Bool?
    var ts: Int64
}

struct Chat: Codable, Equatable, Identifiable, Hashable {
    var jid: String
    var name: String?
    var group: Bool?
    var ts: Int64
    var last: Last?
    var unread: Int?
    var markedUnread: Bool?
    var mentioned: Bool?
    var pinned: Int64?
    var mutedUntil: Int64?
    var archived: Bool?
    var ephemeral: Int?
    var readOnly: Bool?
    var readTs: Int64?
    var channel: Bool?
    var followers: Int?
    var avatar: String?
    var seq: Int64

    var id: String { jid }
    var isChannel: Bool { channel ?? false }
    var isGroup: Bool { group ?? false }
    var isPinned: Bool { (pinned ?? 0) > 0 }
    var isArchived: Bool { archived ?? false }
    var unreadCount: Int { unread ?? 0 }
    var hasUnread: Bool { unreadCount > 0 || markedUnread ?? false }
    var isMuted: Bool {
        let m = mutedUntil ?? 0
        return m == -1 || Double(m) / 1000 > Date().timeIntervalSince1970
    }
    func hash(into h: inout Hasher) { h.combine(jid) }
}

struct Contact: Codable, Equatable { var jid: String; var name: String?; var push: String?; var phone: String?; var seq: Int64 }

struct Member: Codable, Equatable, Identifiable {
    var jid: String
    var admin: Bool?
    var owner: Bool?
    var id: String { jid }
}

struct GroupInfo: Codable, Equatable {
    var jid: String
    var name: String
    var topic: String?
    var owner: String?
    var created: Int64?
    var announce: Bool?
    var locked: Bool?
    var members: [Member]?
}

struct Person: Codable { var jid: String; var about: String?; var blocked: Bool?; var groups: [String]? }
struct ReceiptInfo: Codable, Identifiable { var user: String; var delivered: Int64?; var read: Int64?; var id: String { user } }
struct ChannelInfo: Codable, Equatable { var jid: String; var name: String; var about: String?; var followers: Int?; var verified: Bool?; var admin: Bool?; var following: Bool; var link: String? }
struct Removed: Codable { var chat: String; var id: String? }

struct Delta: Codable {
    var seq: Int64
    var epoch: Int64
    var reset: Bool?
    var chats: [Chat]?
    var messages: [Message]?
    var contacts: [Contact]?
    var removed: [Removed]?
}

struct ServerState: Codable, Equatable {
    var wa: String
    var me: String?
    var name: String?
    var detail: String?
    var syncing: Int?
    var push: Bool?
    var version: String?
    var demo: Bool?
}

struct Ref: Codable, Equatable { var chat: String; var id: String }

/// An outgoing message. `id` is the real WhatsApp message id, chosen here, so
/// sending the same request twice can only ever produce one message.
struct SendRequest: Codable {
    var chat: String
    var id = SendRequest.newID()
    var text: String?
    var mentions: [String]?
    var quote: Ref?
    var forward: Ref?
    var plain: Bool?
    var link: String?
    var poll: Poll?
    var location: Location?
    var contact: ContactCard?
    var kind: String?
    var name: String?
    var mime: String?
    var color: UInt32?

    static func newID() -> String {
        "3EB0" + (0..<9).map { _ in String(format: "%02X", UInt8.random(in: 0...255)) }.joined()
    }
}

/// What the pairing QR code carries.
struct Pairing: Codable, Equatable {
    var u: [String]
    var t: String
    var f: String

    init?(link: String) {
        guard let c = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)), c.scheme == "relay", c.host == "pair",
              var s = c.queryItems?.first(where: { $0.name == "d" })?.value else { return nil }
        s = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        s += String(repeating: "=", count: (4 - s.count % 4) % 4)
        guard let d = Data(base64Encoded: s), let p = try? JSONDecoder().decode(Pairing.self, from: d), !p.u.isEmpty, p.f.count == 64 else { return nil }
        self = p
    }

    private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "relay.pairing", kSecAttrAccount as String: "mac"]

    static func load() -> Pairing? {
        if let l = ProcessInfo.processInfo.environment["RELAY_PAIR"] { return Pairing(link: l) }
        var q = query, out: CFTypeRef?
        q[kSecReturnData as String] = true
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(Pairing.self, from: d)
    }

    func save() {
        guard let d = try? JSONEncoder().encode(self) else { return }
        SecItemDelete(Self.query as CFDictionary)
        var q = Self.query
        q[kSecValueData as String] = d
        // Readable while locked, so replying from a notification works.
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    static func forget() { SecItemDelete(query as CFDictionary) }
}
