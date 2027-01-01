import SwiftUI

/// The colours of one theme in one mode, as 0xRRGGBB.
struct Palette: Codable, Equatable {
    var accent: UInt32, canvas: UInt32, mine: UInt32, theirs: UInt32, bar: UInt32
    var mineText: UInt32?, theirsText: UInt32?
}

struct Wallpaper: Codable, Equatable {
    var kind = "plain"      // plain, gradient, dots, grid, waves, doodles, paper, photo
    var strength = 0.5
    var photo: String?      // file in the wallpapers folder
    var blur = 0.0
    var fade = 0.2
}

/// How the app looks. Everything here can be shared as a theme.
struct Look: Codable, Equatable {
    var name = "Relay"
    var light = Palette(accent: 0x0F7A5A, canvas: 0xF2EFE8, mine: 0xD8F1E1, theirs: 0xFFFFFF, bar: 0xFBFAF7)
    var dark = Palette(accent: 0x45BE95, canvas: 0x0F1211, mine: 0x15463A, theirs: 0x222726, bar: 0x161A19)
    var mix: Mix?           // set when one colour was chosen for everything
    var wallpaper = Wallpaper()
    var font = "system"     // system, rounded, serif, mono, or a font family
    var fontPlace = "all"   // all, or chat for messages only
    var weight = "regular"  // regular, medium, semibold
    var shade = false       // a soft gradient in bubbles
    var shadow = false
    var cards = false       // the chat list as separate cards
    var tone = ""           // profile photos: "", sepia or gray
    var spread = false      // the wallpaper's texture behind lists too
    var bigTitles = false
    var textScale = 1.0
    var shape = "joined"    // joined, round, tail, cut
    var corner = 17.0
    var gap = 2.0           // between bubbles in a run
    var margin = 52.0       // kept free beside a bubble
    var outline = false
    var oneSide = false     // your messages on the left too
    var bigEmoji = true
    var groupAvatars = false
    var avatars = "circle"  // circle, rounded, square
    var listAvatar = 52.0
    var listLines = 2
    var dividers = true

    /// Shared themes come from other people, so keep every value usable.
    func sane() -> Look {
        var l = self
        func fix(_ v: Double, _ r: ClosedRange<Double>) -> Double { v.isFinite ? min(max(v, r.lowerBound), r.upperBound) : r.lowerBound }
        l.mix = mix?.sane(); l.name = String(name.prefix(30)); l.font = String(font.prefix(60))
        l.textScale = fix(textScale, 0.8...1.5); l.corner = fix(corner, 0...24); l.gap = fix(gap, 1...10); l.margin = fix(margin, 16...110); l.listAvatar = fix(listAvatar, 32...64)
        l.listLines = min(max(listLines, 0), 2)
        l.wallpaper.strength = fix(wallpaper.strength, 0...1); l.wallpaper.blur = fix(wallpaper.blur, 0...30); l.wallpaper.fade = fix(wallpaper.fade, 0...0.9)
        return l
    }

    /// Takes the theme's character, but keeps sizes and list layout as they are.
    func applying(_ t: Look) -> Look {
        var l = self
        l.name = t.name; l.light = t.light; l.dark = t.dark; l.mix = t.mix; l.wallpaper = t.wallpaper; l.font = t.font; l.shade = t.shade; l.tone = t.tone; l.spread = t.spread; l.weight = t.weight; l.shape = t.shape; l.corner = t.corner; l.outline = t.outline
        return l
    }

    var code: String {
        var l = self
        if l.wallpaper.kind == "photo" { l.wallpaper = Wallpaper() } // photos stay on this phone
        l.wallpaper.photo = nil
        return "relay-theme:" + ((try? JSONEncoder().encode(l))?.base64EncodedString() ?? "")
    }

    init() {}
    init?(code: String) {
        let s = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count < 20000, s.hasPrefix("relay-theme:"), let d = Data(base64Encoded: String(s.dropFirst(12))), let l = Saved.read(Look(), d) else { return nil }
        self = l.sane()
        wallpaper.photo = nil
        if wallpaper.kind == "photo" { wallpaper.kind = "plain" }
    }

    static let presets: [Look] = {
        func make(_ n: String, _ l: [UInt32], _ d: [UInt32], _ f: (inout Look) -> Void = { _ in }) -> Look {
            var k = Look()
            k.name = n
            k.light = Palette(accent: l[0], canvas: l[1], mine: l[2], theirs: l[3], bar: l[4])
            k.dark = Palette(accent: d[0], canvas: d[1], mine: d[2], theirs: d[3], bar: d[4])
            f(&k)
            return k
        }
        return [
            Look(),
            make("Classic", [0x008069, 0xEFEAE2, 0xD9FDD3, 0xFFFFFF, 0xFFFFFF], [0x21C063, 0x0B141A, 0x144D37, 0x1F2C33, 0x111B21]) { $0.wallpaper = Wallpaper(kind: "doodles", strength: 0.4); $0.shape = "tail"; $0.corner = 10 },
            make("Bluebird", [0x0A6FE8, 0xFFFFFF, 0x0A6FE8, 0xE9E9EB, 0xF9F9F9], [0x4DA3FF, 0x000000, 0x0B62CC, 0x26262A, 0x121214]) { $0.shape = "tail"; $0.corner = 18 },
            make("Midnight", [0x4650B8, 0xEEF0F7, 0xDDE1FA, 0xFFFFFF, 0xF9FAFD], [0x9AAAFF, 0x000000, 0x2A3474, 0x17181F, 0x000000]),
            make("Ocean", [0x0B6E8F, 0xE6F1F4, 0xC5E7F0, 0xFFFFFF, 0xF6FBFC], [0x4CC3E6, 0x07161D, 0x0F4A5E, 0x142A34, 0x0B1E27]) { $0.wallpaper = Wallpaper(kind: "waves", strength: 0.5) },
            make("Rose", [0xB83262, 0xF9EDF0, 0xFAD3DF, 0xFFFFFF, 0xFFF8FA], [0xF58BAE, 0x1A0F13, 0x642540, 0x2C1D23, 0x21141A]) { $0.wallpaper = Wallpaper(kind: "gradient", strength: 0.4); $0.shape = "round"; $0.corner = 20 },
            make("Grape", [0x6B46C1, 0xF1EDFA, 0xDFD3FA, 0xFFFFFF, 0xFAF8FE], [0xB79CFF, 0x120E1C, 0x43307A, 0x231C33, 0x191426]),
            make("Sunset", [0xB84A18, 0xFBEEE3, 0xFFD9BF, 0xFFFFFF, 0xFFF9F4], [0xFF9D66, 0x1B110B, 0x6A3416, 0x2D2019, 0x22160F]) { $0.wallpaper = Wallpaper(kind: "gradient", strength: 0.6); $0.font = "rounded" },
            make("Forest", [0x3D6B1F, 0xEEF2E4, 0xD5E8BE, 0xFFFFFF, 0xF9FBF4], [0xA5D16F, 0x10150B, 0x35521D, 0x20281A, 0x171E11]) { $0.wallpaper = Wallpaper(kind: "dots", strength: 0.5) },
            make("Paper", [0x865417, 0xF5EEDD, 0xEADBB8, 0xFFFBF0, 0xFBF6E9], [0xDDB36B, 0x17130C, 0x4F3C1B, 0x28221A, 0x1E1911]) { $0.wallpaper = Wallpaper(kind: "grid", strength: 0.35); $0.font = "serif"; $0.corner = 8 },
            make("Ink", [0x1A1A1A, 0xF2F2F2, 0x1F1F1F, 0xFFFFFF, 0xFAFAFA], [0xF2F2F2, 0x000000, 0xE8E8E8, 0x1E1E1E, 0x0C0C0C]) { $0.shape = "round"; $0.corner = 6; $0.outline = true },
            make("Mint", [0x00756B, 0xEAF7F3, 0xBFEBDD, 0xFFFFFF, 0xF7FCFA], [0x5EDCC0, 0x08140F, 0x0E5145, 0x182A24, 0x0E1C17]) { $0.font = "Avenir Next"; $0.shade = true },
            make("Mocha", [0x7A4A2B, 0xF3EBE4, 0xE3CDBB, 0xFFFBF7, 0xFBF6F1], [0xE0AF88, 0x15100D, 0x523624, 0x29201B, 0x1D1612]) { $0.font = "Georgia"; $0.corner = 14 },
        ]
    }()
}

/// Your own list of chats, shown beside All and Unread.
struct Folder: Codable, Equatable, Identifiable {
    var id = UUID().uuidString
    var name: String
    var chats: [String] = []
}

/// Text you send often, typed as "/" and its short name.
struct Snippet: Codable, Equatable, Identifiable { var id = UUID().uuidString; var key: String; var text: String }

/// How the app behaves, and choices that belong to this phone only.
struct Prefs: Codable, Equatable {
    var mode = "auto"               // auto, light, dark
    var clock = "auto"              // auto, 12, 24
    var swipeRight = ["read", "pin"]
    var swipeLeft = ["archive", "mute"]
    var swipeReply = true
    var doubleTap = "❤️"            // an emoji, "reply", or "" for nothing
    var quick = ["👍", "❤️", "😂", "😮", "😢", "🙏"]
    var returnSends = false
    var stickerButton = true
    var cameraButton = true
    var statusTab = true
    var callButton = true
    var communityTab = true
    var callsTab = true
    var broadcasts: [Broadcast] = []
    var trusted: Set<String> = []   // strangers you said are fine
    var strangers = true            // warn about them
    var arrivals: [Arrival] = []
    var watchMac = true             // say so when the Mac stops answering
    var snippets: [Snippet] = []
    var notes: [String: String] = [:]
    var startTab = 0
    var filters = ["All", "Unread", "Groups"]
    var archivedRow = true
    var folders: [Folder] = []
    var haptics = true
    var photos = "good"      // small, good or best
    var loading = "always"   // photos: always, wifi or tap
    var photoSide: Int { ["small": 1600, "best": 4096][photos] ?? 2560 }
    var hideRead = false
    var hideTyping = false
    var hideOnline = false
    var nicknames: [String: String] = [:]
    var touches: [String: Touch] = [:]
    var menu: [Int] = []            // the bottom menu, see Tab
    var menuIcons: [String: String] = [:]
    var menuNames: [String: String] = [:]
    var menuStyle = "bar"           // bar or floating
    var menuLabels = true
    var widgetWords = false // messages in widgets, not just names
    var menuBadges = true
    var searchBar = true            // always above the chats
    var wallpapers: [String: Wallpaper] = [:]
    var saved: [Look] = []
    var before: Before?             // what the last style replaced
}

/// Settings as JSON. Anything missing, e.g. after an update, gets its default.
enum Saved {
    static func read<T: Codable>(_ base: T, _ d: Data?) -> T? {
        guard let d, let e = try? JSONEncoder().encode(base), let a = try? JSONSerialization.jsonObject(with: e), let b = try? JSONSerialization.jsonObject(with: d), b is [String: Any],
              let m = try? JSONSerialization.data(withJSONObject: merge(a, b)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: m)
    }
    private static func merge(_ a: Any, _ b: Any) -> Any {
        guard let a = a as? [String: Any], let b = b as? [String: Any] else { return b }
        return a.merging(b) { merge($0, $1) }
    }
}

@MainActor
final class Style: ObservableObject {
    static let shared = Style()
    @Published var look: Look { didSet { if look != oldValue { changed() } } }
    @Published var prefs: Prefs { didSet { if prefs != oldValue { changed() } } }
    private(set) var version = 0
    private var pending: Task<Void, Never>?
    let folder: URL

    private init() {
        let d = UserDefaults.standard
        look = Saved.read(Look(), d.data(forKey: "look")) ?? Look()
        prefs = Saved.read(Prefs(), d.data(forKey: "prefs")) ?? Prefs()
        folder = (ProcessInfo.processInfo.environment["RELAY_HOME"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Relay")).appendingPathComponent("wallpapers")
        Theme.use(look)
        Theme.tints = prefs.touches.compactMapValues(\.color)
        Clock.use(prefs.clock)
    }

    private var face: [String] = []
    private func changed() {
        version += 1
        Theme.use(look)
        Theme.tints = prefs.touches.compactMapValues(\.color)
        Clock.use(prefs.clock)
        let f = [look.font, look.fontPlace, look.weight]
        if f != face { face = f; DispatchQueue.main.async { Theme.bars(live: true) } } // walks every view, so not for each step of a colour slider
        AppModel.shared.objectWillChange.send() // nearly every view watches the app model
        Glances.touch()
        pending?.cancel()
        pending = Task { try? await Task.sleep(nanoseconds: 300_000_000); if !Task.isCancelled { save() } }
    }

    func save() {
        pending?.cancel()
        UserDefaults.standard.set(try? JSONEncoder().encode(look), forKey: "look")
        UserDefaults.standard.set(try? JSONEncoder().encode(prefs), forKey: "prefs")
    }

    /// Forgets everything tied to particular people, when disconnecting.
    func forgetChats() {
        prefs.nicknames = [:]; prefs.touches = [:]; prefs.wallpapers = [:]; prefs.notes = [:]
        for i in prefs.folders.indices { prefs.folders[i].chats = [] }
        prune()
        save()
    }

    func wallpaper(_ chat: String) -> Wallpaper { prefs.wallpapers[chat] ?? look.wallpaper }

    // MARK: wallpaper photos

    private let images = NSCache<NSString, UIImage>()

    func photo(_ name: String) -> UIImage? {
        if let i = images.object(forKey: name as NSString) { return i }
        guard let i = UIImage(contentsOfFile: folder.appendingPathComponent(name).path)?.preparingForDisplay() else { return nil }
        images.setObject(i, forKey: name as NSString)
        return i
    }

    func add(photo d: Data, side: Int = 2400) async -> String? {
        let dir = folder, name = UUID().uuidString + ".jpg"
        let ok = await Task.detached(priority: .userInitiated) { () -> Bool in
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard let s = CGImageSourceCreateWithData(d as CFData, nil),
                  let c = CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: side] as [CFString: Any] as CFDictionary) else { return false }
            return (try? UIImage(cgImage: c).jpegData(compressionQuality: 0.85)?.write(to: dir.appendingPathComponent(name))) != nil
        }.value
        return ok ? name : nil
    }

    /// Deletes photos no wallpaper uses any more.
    func prune() {
        let used = Set(([look.wallpaper] + (prefs.before.map { [$0.look.wallpaper] } ?? []) + prefs.saved.map(\.wallpaper) + prefs.wallpapers.values).compactMap(\.photo) + prefs.touches.values.compactMap(\.photo))
        for f in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !used.contains(f) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(f)) }
    }
}

@MainActor
enum Haptic {
    static func tap(_ s: UIImpactFeedbackGenerator.FeedbackStyle) { if Style.shared.prefs.haptics { UIImpactFeedbackGenerator(style: s).impactOccurred() } }
    static func pick() { if Style.shared.prefs.haptics { UISelectionFeedbackGenerator().selectionChanged() } }
}

/// Fills the space behind a chat. Patterns are drawn from the theme's own
/// colours, so they suit both light and dark.
struct WallpaperView: View {
    let w: Wallpaper
    var palette: Palette?   // someone else's colours, for pictures of a style
    var clear = false       // only the texture, without the colour behind it
    private var paint: Color { palette.map { Color(hex: $0.accent) } ?? Theme.accent }
    @ObservedObject private var style = Style.shared
    private static let symbols = ["heart", "star", "music.note", "leaf", "camera", "cup.and.saucer", "moon", "paperplane", "gift", "bicycle", "sun.max", "pawprint", "book", "umbrella", "balloon", "airplane"]

    var body: some View {
        ZStack {
            if !clear { palette.map { Color(hex: $0.canvas) } ?? Theme.canvas }
            switch w.kind {
            case "gradient": LinearGradient(colors: [paint.opacity(0.08 + 0.42 * w.strength), (palette.map { Color(hex: $0.mine) } ?? Theme.mine).opacity(0.35 * w.strength), .clear], startPoint: .topLeading, endPoint: .bottomTrailing)
            case "photo":
                if let n = w.photo, let i = style.photo(n) {
                    GeometryReader { g in Image(uiImage: i).resizable().scaledToFill().frame(width: g.size.width, height: g.size.height).blur(radius: w.blur, opaque: true).clipped() }
                    Theme.canvas.opacity(w.fade)
                }
            case "plain": EmptyView()
            case "paper": Canvas(rendersAsynchronously: false) { c, s in Grain.draw(c, s, paint) }.opacity(0.15 + 0.85 * w.strength).drawingGroup()
            default: Canvas(rendersAsynchronously: false) { c, s in draw(c, s) }.opacity(0.06 + 0.3 * w.strength)
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }

    private func draw(_ c: GraphicsContext, _ s: CGSize) {
        let ink = GraphicsContext.Shading.color(paint)
        switch w.kind {
        case "dots":
            var p = Path()
            for (n, y) in stride(from: 8.0, to: s.height, by: 18).enumerated() { for x in stride(from: n % 2 == 0 ? 8.0 : 17, to: s.width, by: 18) { p.addEllipse(in: CGRect(x: x, y: y, width: 3, height: 3)) } }
            c.fill(p, with: ink)
        case "grid":
            var p = Path()
            for x in stride(from: 0.0, to: s.width, by: 24) { p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: s.height)) }
            for y in stride(from: 0.0, to: s.height, by: 24) { p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: s.width, y: y)) }
            c.stroke(p, with: ink, lineWidth: 0.7)
        case "waves":
            var p = Path()
            for y in stride(from: 0.0, to: s.height + 20, by: 22) {
                p.move(to: CGPoint(x: 0, y: y))
                for x in stride(from: 0.0, through: s.width + 6, by: 6) { p.addLine(to: CGPoint(x: x, y: y + 6 * sin(x / 26 + y / 60))) }
            }
            c.stroke(p, with: ink, lineWidth: 1.2)
        default:
            for (r, y) in stride(from: 22.0, to: s.height + 30, by: 50).enumerated() {
                for (n, x) in stride(from: r % 2 == 0 ? 22.0 : 48, to: s.width + 30, by: 52).enumerated() {
                    var i = c.resolve(Image(systemName: Self.symbols[(r * 5 + n * 3) % Self.symbols.count]))
                    i.shading = ink
                    var t = c
                    t.translateBy(x: x, y: y)
                    t.rotate(by: .degrees(Double((r * 37 + n * 53) % 50) - 25))
                    t.draw(i, at: .zero)
                }
            }
        }
    }
}
