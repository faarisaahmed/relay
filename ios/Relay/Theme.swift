import SwiftUI

private struct InkKey: EnvironmentKey { static let defaultValue: Theme.Ink? = nil }
extension EnvironmentValues { var ink: Theme.Ink? { get { self[InkKey.self] } set { self[InkKey.self] = newValue } } }

extension Color {
    init(hex v: UInt32) { self.init(.sRGB, red: Double(v >> 16 & 255) / 255, green: Double(v >> 8 & 255) / 255, blue: Double(v & 255) / 255) }

    var hex: UInt32 {
        var (r, g, b, a) = (CGFloat(0), CGFloat(0), CGFloat(0), CGFloat(0))
        UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a)
        func f(_ x: CGFloat) -> UInt32 { UInt32((min(max(x, 0), 1) * 255).rounded()) }
        return f(r) << 16 | f(g) << 8 | f(b)
    }

    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { t in
            let v = t.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        })
    }
}

/// The current theme's colours. `Style` rebuilds them when the look changes.
enum Theme {
    private(set) static var accent = Color.clear, onAccent = Color.clear, canvas = Color.clear, mine = Color.clear, theirs = Color.clear, chip = Color.clear, bar = Color.clear
    static let read = Color(light: 0x1C8ADB, dark: 0x58B6F5)
    static let faint = Color(light: 0x5F6763, dark: 0x93A09A)

    /// Colours that stay readable inside a bubble, whatever colour it is.
    struct Ink {
        var fill: Color, shade: Color // the second colour of a shaded bubble
        var dark: Bool          // is the bubble itself dark?
        var text: Color?
        var accent: Color, onAccent: Color, read: Color, faint: Color
    }
    private static var inks: [Ink] = []
    static func ink(mine: Bool, dark: Bool) -> Ink { inks[(dark ? 2 : 0) + (mine ? 1 : 0)] }

    static func use(_ l: Look) {
        func pair(_ f: (Palette) -> UInt32) -> Color { Color(light: f(l.light), dark: f(l.dark)) }
        accent = pair(\.accent); canvas = pair(\.canvas); mine = pair(\.mine); theirs = pair(\.theirs); bar = pair(\.bar)
        family = Fonts.family(l.font)
        plain = Fonts.designs[l.font] ?? .default
        everywhere = l.fontPlace != "chat"
        weight = ["medium": .medium, "semibold": .semibold][l.weight] ?? .regular
        gray = l.tone == "gray"
        bars()
        onAccent = pair { on($0.accent) }
        chip = pair { isDark($0.canvas) ? mix($0.canvas, 0xFFFFFF, 0.11) : mix($0.canvas, 0x000000, 0.06) }
        inks = [l.light, l.dark].flatMap { p in
            [(p.theirs, p.theirsText), (p.mine, p.mineText)].map { fill, text in
                let dark = isDark(fill), plain: UInt32 = text ?? (dark ? 0xFFFFFF : 0x111111)
                let own = dark ? l.dark.accent : l.light.accent
                let a = contrast(own, fill) >= 2.6 ? own : contrast(p.accent, fill) >= 2.6 ? p.accent : plain
                let read: UInt32 = dark ? 0x58B6F5 : 0x1C8ADB
                let soft: UInt32 = dark ? 0x93A09A : 0x5F6763
                let faint = text == nil && contrast(soft, fill) >= 4 ? soft : mix(fill, plain, 0.75)
                return Ink(fill: Color(hex: fill), shade: Color(hex: mix(fill, isDark(plain) ? 0xFFFFFF : 0x000000, isDark(plain) ? 0.5 : 0.24)), dark: dark, text: text.map { Color(hex: $0) }, accent: Color(hex: a), onAccent: Color(hex: on(a)), read: Color(hex: contrast(read, fill) >= 2.2 ? read : plain), faint: Color(hex: faint))
            }
        }
    }

    static func luminance(_ v: UInt32) -> Double {
        func f(_ s: UInt32) -> Double { let c = Double(v >> s & 255) / 255; return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * f(16) + 0.7152 * f(8) + 0.0722 * f(0)
    }
    static func contrast(_ a: UInt32, _ b: UInt32) -> Double { let (x, y) = (luminance(a), luminance(b)); return (max(x, y) + 0.05) / (min(x, y) + 0.05) }
    static func isDark(_ v: UInt32) -> Bool { contrast(v, 0xFFFFFF) >= 3.2 }
    static func on(_ v: UInt32) -> UInt32 { isDark(v) ? 0xFFFFFF : mix(v, 0x000000, 0.85) }
    static func mix(_ a: UInt32, _ b: UInt32, _ t: Double) -> UInt32 {
        var out: UInt32 = 0
        for s: UInt32 in [16, 8, 0] {
            let x = Double(a >> s & 255), y = Double(b >> s & 255)
            out |= UInt32((x + (y - x) * t).rounded()) << s
        }
        return out
    }

    private(set) static var weight = Font.Weight.regular
    private static var family: String?, everywhere = true, gray = false
    private static var plain = Font.Design.default
    /// Nil for a named font: even the default design would put Apple's font back.
    static var design: Font.Design? { family == nil ? plain : nil }
    static var menus: Font.Design? { !everywhere ? .default : design }
    /// For text that asks for no style of its own. Apple's lists choose best when left alone.
    static var base: Font? { everywhere && family != nil ? .body : nil }

    static func font(_ s: Font.TextStyle) -> Font {
        guard everywhere, let family else { return .system(s, design: everywhere ? plain : .default) }
        let f = Font.custom(family, size: Fonts.sizes.first { $0.0 == s }?.1 ?? 17, relativeTo: s)
        return s == .headline ? f.weight(.semibold) : f
    }
    /// For the words in a bubble, already scaled for the reader.
    static func words(_ size: CGFloat) -> Font { let f: Font = family.map { Font.custom($0, fixedSize: size) } ?? Font.system(size: size, design: plain); return weight == .regular ? f : f.weight(weight) }

    /// The message box, which is Apple's own text view.
    static var field: UIFont { UIFontMetrics(forTextStyle: .body).scaledFont(for: face(17, .regular)) }
    private static func face(_ size: CGFloat, _ w: UIFont.Weight) -> UIFont {
        let usual = UIFont.systemFont(ofSize: size, weight: w)
        guard everywhere else { return usual }
        if let family { let traits: [UIFontDescriptor.TraitKey: Any] = [.weight: w]; return UIFont(descriptor: UIFontDescriptor(fontAttributes: [.family: family, .traits: traits]), size: size) }
        let d: UIFontDescriptor.SystemDesign = plain == .rounded ? .rounded : plain == .serif ? .serif : plain == .monospaced ? .monospaced : .default
        return usual.fontDescriptor.withDesign(d).map { UIFont(descriptor: $0, size: size) } ?? usual
    }

    /// Titles and buttons in Apple's own bars.
    static func bars(live: Bool = false) {
        let title: [NSAttributedString.Key: Any] = [.font: face(17, .semibold)], large: [NSAttributedString.Key: Any] = [.font: face(33, .bold)]
        if live { // bars already on screen keep their old look unless told
            func all(_ v: UIView) -> [UINavigationBar] { (v as? UINavigationBar).map { [$0] } ?? v.subviews.flatMap(all) }
            for w in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows) { for b in all(w) {
                for a in [b.standardAppearance, b.compactAppearance, b.scrollEdgeAppearance].compactMap({ $0 }) { a.titleTextAttributes = title; a.largeTitleTextAttributes = large }
                b.titleTextAttributes = title; b.largeTitleTextAttributes = large
            } }
        }
        let b = UINavigationBar.appearance(), i = UIBarButtonItem.appearance(whenContainedInInstancesOf: [UINavigationBar.self])
        b.titleTextAttributes = title; b.largeTitleTextAttributes = large
        for s: UIControl.State in [.normal, .highlighted, .disabled] { i.setTitleTextAttributes([.font: face(17, .regular)], for: s); UITabBarItem.appearance().setTitleTextAttributes([.font: face(10, .medium)], for: s) }
    }

    static var tints: [String: Int] = [:] // colours you picked for people
    static let people: [Color] = [
        Color(light: 0xB2452F, dark: 0xF0937F), Color(light: 0x8A5A00, dark: 0xE3B457), Color(light: 0x2E7D32, dark: 0x83CF87),
        Color(light: 0x00707A, dark: 0x5CC8D3), Color(light: 0x2962B8, dark: 0x8DB4F5), Color(light: 0x6A48B8, dark: 0xB9A2F2),
        Color(light: 0xA8327A, dark: 0xEE93C8), Color(light: 0x5B6B00, dark: 0xBFD062),
        // Only ever picked by hand; the first eight are given out.
        Color(light: 0xC0204A, dark: 0xFF8AA5), Color(light: 0x1F5F8B, dark: 0x79C3F2), Color(light: 0x7A5238, dark: 0xD9B08F), Color(light: 0x4A5560, dark: 0xB4C0CC),
    ]

    /// A steady colour per person, the same on every launch.
    static func color(for jid: String) -> Color {
        if tints[jid] == nil && gray { return faint }
        if let t = tints[jid], people.indices.contains(t) { return people[t] }
        return people[Int(jid.utf8.reduce(UInt32(5381)) { $0 &* 33 &+ UInt32($1) } % 8)]
    }
}

enum Clock {
    private static func f(_ t: String) -> DateFormatter { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate(t); return f }
    private static var time = f("jmm")
    static func use(_ pref: String) { time = f(["12": "hmma", "24": "Hmm"][pref] ?? "jmm") }
    private static let weekday = f("EEEE"), short = f("dMyy"), long = f("EEEdMMMyyyy")

    static func time(_ d: Date) -> String { time.string(from: d) }

    static func day(_ d: Date) -> String {
        let c = Calendar.current
        if c.isDateInToday(d) { return "Today" }
        if c.isDateInYesterday(d) { return "Yesterday" }
        if c.isDateInTomorrow(d) { return "Tomorrow" }
        return recent(d) ? weekday.string(from: d) : long.string(from: d)
    }

    static func list(_ d: Date) -> String {
        let c = Calendar.current
        if c.isDateInToday(d) { return time(d) }
        if c.isDateInYesterday(d) { return "Yesterday" }
        return recent(d) ? weekday.string(from: d) : short.string(from: d)
    }

    static func full(_ d: Date) -> String { "\(day(d)) at \(time(d))" }

    /// The same inside a sentence.
    static func mid(_ d: Date) -> String { let s = full(d); return ["Today", "Tomorrow", "Yesterday"].contains { s.hasPrefix($0) } ? s.prefix(1).lowercased() + s.dropFirst() : s }

    private static func recent(_ d: Date) -> Bool { abs(d.timeIntervalSinceNow) < 6 * 86400 }

    static func length(_ s: Int) -> String { String(format: "%d:%02d", s / 60, s % 60) }
}

func fileSize(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

/// WhatsApp's text styling: *bold* _italic_ ~strike~ `code` ```block```, plus links and mentions.
enum Formatter {
    private final class Box { let v: AttributedString; init(_ v: AttributedString) { self.v = v } }
    private static let cache = { let c = NSCache<NSString, Box>(); c.countLimit = 800; return c }()
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue | NSTextCheckingResult.CheckingType.phoneNumber.rawValue)

    private static let marks = try! NSRegularExpression(pattern: "(?<![\\w*_~])([*_~])(?=\\S)([^*_~\\n]+?)(?<=\\S)\\1(?![\\w*_~])")
    /// One-line previews show the words without the styling marks.
    static func plain(_ s: String) -> String {
        guard s.contains(where: { "*_~".contains($0) }) else { return s }
        return marks.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$2")
    }

    static func rich(_ text: String, names: [String], key: String, accent: Color) -> AttributedString {
        let k = key as NSString
        if let b = cache.object(forKey: k) { return b.v }
        let v = build(text, names, accent)
        cache.setObject(Box(v), forKey: k)
        return v
    }

    static func build(_ text: String, _ names: [String], _ accent: Color) -> AttributedString {
        var out = AttributedString()
        for (i, part) in text.components(separatedBy: "```").enumerated() {
            let closed = i % 2 == 1 && (i + 1) < text.components(separatedBy: "```").count
            if i % 2 == 1 && closed {
                var a = AttributedString(part)
                a.font = .system(.callout, design: .monospaced)
                out += a
            } else {
                out += inline(Array((i % 2 == 1 ? "```" : "") + part), bold: false, italic: false, strike: false)
            }
        }
        let plain = String(out.characters)
        for m in detector?.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) ?? [] {
            let url = m.url ?? m.phoneNumber.flatMap { URL(string: "tel:" + $0.filter { $0.isNumber || $0 == "+" }) }
            guard let url, let r = range(m.range, plain, out) else { continue }
            out[r].link = url
            out[r].foregroundColor = accent
            out[r].underlineStyle = .single
        }
        for n in names where !n.isEmpty {
            var from = plain.startIndex
            while let f = plain.range(of: "@" + n, range: from..<plain.endIndex) {
                if let r = range(NSRange(f, in: plain), plain, out) {
                    out[r].foregroundColor = accent
                    out[r].inlinePresentationIntent = .stronglyEmphasized
                }
                from = f.upperBound
            }
        }
        return out
    }

    private static func range(_ r: NSRange, _ s: String, _ a: AttributedString) -> Range<AttributedString.Index>? {
        guard let r = Range(r, in: s) else { return nil }
        let from = a.index(a.startIndex, offsetByCharacters: s.distance(from: s.startIndex, to: r.lowerBound))
        return from..<a.index(from, offsetByCharacters: s.distance(from: r.lowerBound, to: r.upperBound))
    }

    private static func inline(_ c: [Character], bold: Bool, italic: Bool, strike: Bool) -> AttributedString {
        var out = AttributedString(), plain = ""
        func style(_ s: String) -> AttributedString {
            var a = AttributedString(s)
            var i: InlinePresentationIntent = []
            if bold { i.insert(.stronglyEmphasized) }
            if italic { i.insert(.emphasized) }
            if !i.isEmpty { a.inlinePresentationIntent = i }
            if strike { a.strikethroughStyle = .single }
            return a
        }
        func word(_ x: Character) -> Bool { x.isLetter || x.isNumber }
        var i = 0
        while i < c.count {
            let ch = c[i]
            if "*_~`".contains(ch), i + 2 < c.count, i == 0 || !word(c[i - 1]), !c[i + 1].isWhitespace, c[i + 1] != ch,
               let end = (i + 2..<c.count).first(where: { c[$0] == ch && !c[$0 - 1].isWhitespace && ($0 + 1 == c.count || !word(c[$0 + 1])) }),
               !c[i..<end].contains("\n") {
                out += style(plain); plain = ""
                let inner = Array(c[(i + 1)..<end])
                if ch == "`" {
                    var a = style(String(inner))
                    a.font = .system(.callout, design: .monospaced)
                    out += a
                } else {
                    out += inline(inner, bold: bold || ch == "*", italic: italic || ch == "_", strike: strike || ch == "~")
                }
                i = end + 1
            } else {
                plain.append(ch)
                i += 1
            }
        }
        return out + style(plain)
    }

    /// One to three emoji on their own are shown large.
    static func isBigEmoji(_ s: String) -> Bool {
        (1...3).contains(s.count) && s.allSatisfy { c in
            c.unicodeScalars.first.map { $0.properties.isEmojiPresentation || ($0.properties.isEmoji && c.unicodeScalars.count > 1 && !c.isNumber && c != "#" && c != "*") } ?? false
        }
    }
}

extension View {
    /// Gives a settings page the theme's background.
    /// The chosen font for a page: pages that slide up don't get it from the one below.
    func lettered() -> some View { font(Theme.base).fontDesign(Theme.menus) }
    func themed() -> some View { lettered().ground(Theme.canvas) }
}
