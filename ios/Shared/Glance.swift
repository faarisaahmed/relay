import AppIntents
import SwiftUI

// What the widgets may see. The app writes it, the widgets only read it: names,
// small photos and unread counts of ordinary chats. Locked chats never get in,
// and the words of messages only if you turn that on. It stays on this phone.

struct Glance: Codable, Equatable {
    struct Item: Codable, Equatable, Identifiable {
        var id: String          // the chat
        var name: String
        var unread = 0          // -1 when only marked as unread
        var muted = false, pinned = false, group = false
        var at = Date.distantPast
        var words: String?      // the last message, if you allowed that
        var face: String?       // a picture in the faces folder
        var tint: [UInt32] = [0x5F6763, 0x93A09A] // for the letters without one, light and dark
        var waiting: Bool { unread != 0 }
        var short: String {
            let w = name.split(separator: " ")
            return group || w.count < 2 || w[0].count < 2 || w[0].hasPrefix("+") ? name : String(w[0])
        }
        var letters: String {
            let w = name.split(separator: " ").compactMap { $0.first { $0.isLetter || $0.isNumber } }
            return String(w.prefix(1) + (w.count > 1 ? w.suffix(1) : [])).uppercased()
        }
    }
    struct Paint: Codable, Equatable { var accent: UInt32 = 0x0F7A5A, back: UInt32 = 0xFBFAF7, onAccent: UInt32 = 0xFFFFFF }

    var items: [Item] = []
    var light = Paint(), dark = Paint(accent: 0x45BE95, back: 0x161A19, onAccent: 0x0A1D16)
    var shape = "circle"
    var at = Date.distantPast

    var unread: [Item] { items.filter { $0.waiting && !$0.muted } }

    // MARK: where it is kept

    static let group = Bundle.main.object(forInfoDictionaryKey: "RelayGroup") as? String ?? ""
    static let folder: URL? = {
        guard let d = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        var f = d.appendingPathComponent("glance")
        try? FileManager.default.createDirectory(at: f.appendingPathComponent("faces"), withIntermediateDirectories: true)
        var v = URLResourceValues(); v.isExcludedFromBackup = true
        try? f.setResourceValues(v)
        return f
    }()
    static func face(_ n: String) -> URL? { folder?.appendingPathComponent("faces").appendingPathComponent(n) }

    static func load() -> Glance {
        guard let f = folder?.appendingPathComponent("glance.json"), let d = try? Data(contentsOf: f) else { return Glance() }
        return (try? JSONDecoder().decode(Glance.self, from: d)) ?? Glance()
    }
    func save() {
        guard let f = Self.folder?.appendingPathComponent("glance.json"), let d = try? JSONEncoder().encode(self) else { return }
        try? d.write(to: f, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    static func erase() {
        guard let folder else { return }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("glance.json"))
        for f in (try? FileManager.default.contentsOfDirectory(at: folder.appendingPathComponent("faces"), includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: f) }
    }

    // MARK: where a tap goes

    enum Place: Equatable {
        case chat(String), tab(Int), new, starred
        var url: URL {
            var c = URLComponents(); c.scheme = "relay"
            switch self {
            case .chat(let j): c.host = "chat"; c.queryItems = [URLQueryItem(name: "id", value: j)]
            case .tab(let t): c.host = "tab"; c.queryItems = [URLQueryItem(name: "id", value: "\(t)")]
            case .new: c.host = "new"
            case .starred: c.host = "starred"
            }
            return c.url!
        }
        init?(_ u: URL) {
            guard u.scheme == "relay", let c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return nil }
            let id = c.queryItems?.first { $0.name == "id" }?.value
            switch c.host {
            case "chat": guard let id, !id.isEmpty else { return nil }; self = .chat(id)
            case "tab": guard let t = id.flatMap({ Int($0) }) else { return nil }; self = .tab(t)
            case "new": self = .new
            case "starred": self = .starred
            default: return nil
            }
        }
    }
    /// Set by the app, which is where a tap ends up.
    @MainActor static var go: ((Place) -> Void)?
}

/// Small widgets can hold buttons but not links, so their buttons run this in the app.
struct OpenPlace: AppIntent {
    static var title: LocalizedStringResource = "Open in Relay"
    static var openAppWhenRun = true
    static var isDiscoverable = false
    @Parameter(title: "Place") var place: String
    init() {}
    init(_ p: Glance.Place) { place = p.url.absoluteString }
    @MainActor func perform() async throws -> some IntentResult {
        if let u = URL(string: place), let p = Glance.Place(u) { Glance.go?(p) }
        return .result()
    }
}
