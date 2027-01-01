import SwiftUI

// Whole styles: colours, font, shapes, textures and menu, changed together.

struct Feel: Identifiable {
    var id: String { look.name }
    let about: String
    let look: Look
    var mode = "auto", menu = "bar", names = true

    private static func make(_ n: String, _ about: String, light l: [UInt32], dark d: [UInt32], mode: String = "auto", menu: String = "bar", names: Bool = true, _ f: (inout Look) -> Void) -> Feel {
        var k = Look()
        k.name = n
        k.light = Palette(accent: l[0], canvas: l[1], mine: l[2], theirs: l[3], bar: l[4])
        k.dark = Palette(accent: d[0], canvas: d[1], mine: d[2], theirs: d[3], bar: d[4])
        f(&k)
        return Feel(about: about, look: k, mode: mode, menu: menu, names: names)
    }

    // Each is held to a few quiet choices. Nothing glows, blinks or pretends to be an object.
    static let all: [Feel] = [
        Feel(about: "Clean and friendly", look: Look()),
        make("Minimalist", "Only what matters", light: [0x1A1A1A, 0xFFFFFF, 0xEFEFEF, 0xFFFFFF, 0xFFFFFF], dark: [0xF0F0F0, 0x000000, 0x242424, 0x000000, 0x000000], names: false) {
            $0.font = "Helvetica Neue"; $0.shape = "round"; $0.corner = 14; $0.dividers = false; $0.tone = "gray"; $0.gap = 3; $0.listLines = 1
        },
        make("Futuristic", "Graphite and cool light", light: [0x1B6A85, 0xF0F3F5, 0xD2E5EC, 0xFFFFFF, 0xFAFBFC], dark: [0x8FD6EE, 0x0A0C10, 0x1D3946, 0x161A21, 0x0D1015], mode: "dark", menu: "floating") {
            $0.font = "Avenir Next"; $0.shape = "cut"; $0.corner = 8; $0.avatars = "rounded"; $0.gap = 3; $0.dividers = false
            $0.wallpaper = Wallpaper(kind: "gradient", strength: 0.12)
        },
        make("Paper and ink", "Like a well-printed book", light: [0x6E3B2A, 0xF4ECDC, 0xE7DAC0, 0xFCF8EF, 0xF8F2E6], dark: [0xD8B384, 0x17130E, 0x41361F, 0x28221A, 0x1D1812]) {
            $0.font = "Iowan Old Style"; $0.shape = "round"; $0.corner = 7; $0.outline = true; $0.gap = 4; $0.spread = true
            $0.wallpaper = Wallpaper(kind: "paper", strength: 0.4)
        },
        make("Editorial", "Black, white and a serif", light: [0xA8281E, 0xFFFFFF, 0x161616, 0xF2F1EE, 0xFFFFFF], dark: [0xFF9384, 0x0E0E0E, 0xF1EFEA, 0x1F1F1F, 0x121212]) {
            $0.font = "serif"; $0.shape = "round"; $0.corner = 4; $0.avatars = "square"; $0.tone = "gray"; $0.gap = 4
        },
        make("Soft", "Round, calm and airy", light: [0x4A668D, 0xF1F0EF, 0xD8E2EF, 0xFFFFFF, 0xFAF9F8], dark: [0xA9C1E4, 0x14161A, 0x34455C, 0x23272E, 0x191C21], menu: "floating") {
            $0.font = "rounded"; $0.shape = "round"; $0.corner = 20; $0.shadow = true; $0.cards = true; $0.dividers = false; $0.gap = 4
        },
        make("Mono", "Plain, dark and exact", light: [0x3C6B4B, 0xF6F6F4, 0xDDE7DF, 0xFFFFFF, 0xFBFBFA], dark: [0x9CC9A8, 0x101112, 0x2C3A32, 0x1D1F20, 0x141516], mode: "dark", names: false) {
            $0.font = "mono"; $0.shape = "round"; $0.corner = 5; $0.avatars = "rounded"; $0.gap = 3; $0.dividers = false
        },
    ]
}

/// What a style replaced, so one tap brings it back.
struct Before: Codable, Equatable { var look: Look, mode: String, menu: String, names: Bool }

extension Style {
    func wear(_ f: Feel) {
        var p = prefs
        if p.before == nil { p.before = Before(look: look, mode: p.mode, menu: p.menuStyle, names: p.menuLabels) }
        p.mode = f.mode; p.menuStyle = f.menu; p.menuLabels = f.names
        var l = f.look // sizes chosen for your eyes and hands stay
        l.textScale = look.textScale; l.fontPlace = look.fontPlace; l.margin = look.margin; l.oneSide = look.oneSide; l.bigEmoji = look.bigEmoji; l.groupAvatars = look.groupAvatars; l.listAvatar = look.listAvatar; l.bigTitles = look.bigTitles
        prefs = p
        look = l
    }
    func undress() {
        guard let b = prefs.before else { return }
        var p = prefs
        p.mode = b.mode; p.menuStyle = b.menu; p.menuLabels = b.names; p.before = nil
        prefs = p
        look = b.look
    }
}

struct FeelsView: View {
    @ObservedObject private var style = Style.shared
    @Environment(\.colorScheme) var scheme
    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible())], spacing: 20) { ForEach(Feel.all) { card($0) } }.padding(16)
            VStack(spacing: 14) {
                if style.prefs.before != nil { Button("Undo, back to how it was") { Haptic.pick(); style.undress() }.font(.headline) }
                Text("A style changes everything at once. You can still adjust any part of it under Look and themes, Font and Bottom menu.").font(.footnote).foregroundStyle(Theme.faint).multilineTextAlignment(.center)
            }.padding(.horizontal, 24).padding(.bottom, 30)
        }
        .background(Backdrop(Theme.canvas)).toolbarBackground(Theme.canvas, for: .navigationBar).navigationTitle("Styles").navigationBarTitleDisplayMode(.inline).tint(Theme.accent)
    }

    private func card(_ f: Feel) -> some View {
        let on = style.look.name == f.look.name, dark = f.mode == "dark" || f.mode == "auto" && scheme == .dark
        return Button { Haptic.pick(); style.wear(f) } label: {
            VStack(spacing: 8) {
                FeelPicture(f: f, dark: dark).frame(height: 214).clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(on ? Theme.accent : Theme.faint.opacity(0.3), lineWidth: on ? 3 : 1))
                VStack(spacing: 2) {
                    HStack(spacing: 5) { if on { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent) }; Text(f.look.name) }.font(Fonts.sample(f.look.font, 16).weight(.semibold)).fontDesign(nil)
                    Text(f.about).font(.caption).foregroundStyle(Theme.faint).lineLimit(2, reservesSpace: true)
                }.multilineTextAlignment(.center)
            }
        }.buttonStyle(.press).accessibilityElement(children: .ignore).accessibilityLabel("\(f.look.name). \(f.about)").accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}

/// A small drawing of a chat in a style, whatever the current one is.
struct FeelPicture: View {
    let f: Feel
    let dark: Bool
    private var p: Palette { dark ? f.look.dark : f.look.light }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Plate(kind: f.look.avatars).fill(Color(hex: p.accent).opacity(0.35)).frame(width: 18, height: 18)
                Text("Maya").font(Fonts.sample(f.look.font, 12).weight(.semibold)).fontDesign(nil).foregroundStyle(plain(p.bar))
                Spacer()
                Image(systemName: "phone").font(.system(size: 10)).foregroundStyle(Color(hex: p.accent))
            }.padding(.horizontal, 10).frame(height: 32).background(Color(hex: p.bar))
            VStack(spacing: 7) {
                bubble("Dinner at 7?", false); bubble("Yes! See you", true); bubble("Bring cake 🍰", false)
                Spacer(minLength: 0)
            }.padding(10).frame(maxWidth: .infinity, maxHeight: .infinity).background(WallpaperView(w: f.look.wallpaper, palette: p))
            foot
        }
    }
    private var foot: some View {
        let up = f.menu == "floating", soft = plain(p.bar).opacity(0.25), on = Color(hex: p.accent)
        let dots = HStack { dot(on); dot(soft); dot(soft) }.padding(.vertical, 9)
        return dots.background(Color(hex: up ? p.theirs : p.bar), in: RoundedRectangle(cornerRadius: up ? 12 : 0))
            .padding(.horizontal, up ? 14 : 0).padding(.bottom, up ? 8 : 0).background(Color(hex: up ? p.canvas : p.bar))
    }
    private func dot(_ c: Color) -> some View { Capsule().fill(c).frame(width: 20, height: 5).frame(maxWidth: .infinity) }
    private func plain(_ v: UInt32) -> Color { Color(hex: Theme.isDark(v) ? 0xFFFFFF : 0x111111) }
    private func bubble(_ t: String, _ mine: Bool) -> some View {
        let words = Text(t).font(Fonts.sample(f.look.font, 11)).fontDesign(nil).foregroundStyle(plain(mine ? p.mine : p.theirs)).lineLimit(1)
        return words.padding(.horizontal, 8).padding(.vertical, 6).background { back(mine) }.frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }
    @ViewBuilder private func back(_ mine: Bool) -> some View {
        let fill = mine ? p.mine : p.theirs, c: CGFloat = f.look.corner * 0.7
        let s = Corners(big: c, small: f.look.shape == "joined" ? 3 : c, mine: mine, first: true, last: true, kind: f.look.shape)
        s.fill(Color(hex: fill))
        if f.look.outline { s.stroke(plain(fill).opacity(0.25), lineWidth: 0.7) }
    }
}

// MARK: shapes

/// The outline of profile photos: a circle or a square.
struct Plate: Shape {
    let kind: String
    func path(in r: CGRect) -> Path {
        switch kind {
        case "rounded": return Path(roundedRect: r, cornerRadius: r.width * 0.28)
        case "square": return Path(roundedRect: r, cornerRadius: r.width * 0.08)
        default: return Path(ellipseIn: r)
        }
    }
}

/// Buttons and text boxes, shaped to go with the bubbles.
struct Pill: Shape {
    let look: Look
    var most: CGFloat = 100
    func path(in r: CGRect) -> Path {
        switch look.shape {
        case "cut": return Corners.cut(r, min(7, r.height / 4))
        default: return Path(roundedRect: r, cornerRadius: min(look.corner < 9 ? look.corner / 2 : most, r.height / 2), style: .continuous)
        }
    }
}

extension Corners {
    /// Two opposite corners sliced off.
    static func cut(_ r: CGRect, _ c: CGFloat, flip: Bool = false) -> Path {
        let c = min(c, min(r.width, r.height) / 2)
        return Path { p in
            if flip {
                p.move(to: CGPoint(x: r.minX, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX - c, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX, y: r.minY + c))
                p.addLine(to: CGPoint(x: r.maxX, y: r.maxY)); p.addLine(to: CGPoint(x: r.minX + c, y: r.maxY)); p.addLine(to: CGPoint(x: r.minX, y: r.maxY - c))
            } else {
                p.move(to: CGPoint(x: r.minX + c, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - c))
                p.addLine(to: CGPoint(x: r.maxX - c, y: r.maxY)); p.addLine(to: CGPoint(x: r.minX, y: r.maxY)); p.addLine(to: CGPoint(x: r.minX, y: r.minY + c))
            }
            p.closeSubpath()
        }
    }
}

/// Old photos and plain ones, for styles that ask for them.
struct Tone: ViewModifier {
    let kind: String
    func body(content: Content) -> some View {
        switch kind {
        case "sepia": content.grayscale(0.75).colorMultiply(Color(hex: 0xF3DDB3))
        case "gray": content.grayscale(1)
        default: content
        }
    }
}

// MARK: textures

/// A page's background: a flat colour, with the wallpaper's texture over it in styles that spread it everywhere.
struct Backdrop: View {
    let color: Color
    @ObservedObject private var style = Style.shared
    init(_ c: Color) { color = c }
    var body: some View {
        ZStack { color; if style.look.spread, style.look.wallpaper.kind != "photo" { WallpaperView(w: style.look.wallpaper, clear: true).opacity(0.6) } }.ignoresSafeArea()
    }
}

/// Repeatable random numbers, so the paper never changes between draws.
struct Dice { // small and fast; nothing secret depends on it
    var s: UInt32
    mutating func roll(_ a: Double, _ b: Double) -> Double { s ^= s << 13; s ^= s >> 17; s ^= s << 5; return a + (b - a) * Double(s) / Double(UInt32.max) }
}

/// The faint grain of good paper: flecks you only notice up close.
enum Grain {
    static func draw(_ c: GraphicsContext, _ s: CGSize, _ ink: Color) {
        var d = Dice(s: 2_463_534_242)
        for _ in 0..<Int(s.width * s.height / 260) {
            let r = d.roll(0.4, 1.1)
            c.fill(Path(ellipseIn: CGRect(x: d.roll(0, s.width), y: d.roll(0, s.height), width: r, height: r)), with: .color(ink.opacity(d.roll(0.08, 0.32))))
        }
    }
}
