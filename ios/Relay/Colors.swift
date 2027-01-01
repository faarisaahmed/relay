import SwiftUI

// One colour in, a whole matching set out, plus the page where you pick it.
// Works in OKLCH, where equal steps look equal to the eye in every hue.

/// A colour as lightness (0 to 1), how vivid it is for that lightness (0 to 1) and hue (0 to 360).
struct Shade: Equatable {
    var light: Double, vivid: Double, hue: Double

    init(_ l: Double, _ v: Double, _ h: Double) { light = l; vivid = v; hue = h }
    init(_ hex: UInt32) {
        func lin(_ s: UInt32) -> Double { let c = Double(hex >> s & 255) / 255; return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let r = lin(16), g = lin(8), b = lin(0)
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b), m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b), s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        let x = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s, y = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        light = min(max(0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s, 0), 1)
        let h = atan2(y, x) * 180 / .pi, c = (x * x + y * y).squareRoot()
        hue = h < 0 ? h + 360 : h
        let top = Self.most(light, hue)
        vivid = c < 0.002 || top < 0.002 ? 0 : min(c / top, 1)
    }

    var hex: UInt32 { Self.at(light, vivid * Self.most(light, hue), hue) }

    private static func linear(_ l: Double, _ c: Double, _ h: Double) -> (Double, Double, Double) {
        let a = c * cos(h * .pi / 180), b = c * sin(h * .pi / 180)
        let x = pow(l + 0.3963377774 * a + 0.2158037573 * b, 3), y = pow(l - 0.1055613458 * a - 0.0638541728 * b, 3), z = pow(l - 0.0894841775 * a - 1.2914855480 * b, 3)
        return (4.0767416621 * x - 3.3077115913 * y + 0.2309699292 * z, -1.2684380046 * x + 2.6097574011 * y - 0.3413193965 * z, -0.0041960863 * x - 0.7034186147 * y + 1.7076147010 * z)
    }
    /// The strongest colour a screen can show at this lightness and hue.
    static func most(_ l: Double, _ h: Double) -> Double {
        var lo = 0.0, hi = 0.4
        for _ in 0..<14 {
            let c = (lo + hi) / 2, (r, g, b) = linear(l, c, h)
            if min(r, g, b) >= -0.0005 && max(r, g, b) <= 1.0005 { lo = c } else { hi = c }
        }
        return lo
    }
    /// A colour with this much chroma, or as much of it as a screen can show.
    static func at(_ l: Double, _ c: Double, _ h: Double) -> UInt32 {
        let (r, g, b) = linear(l, min(c, most(l, h)), h)
        func f(_ v: Double) -> UInt32 { let x = min(max(v, 0), 1); return UInt32(((x <= 0.0031308 ? x * 12.92 : 1.055 * pow(x, 1 / 2.4) - 0.055) * 255).rounded()) }
        return f(r) << 16 | f(g) << 8 | f(b)
    }
}

/// What a palette is made from when you choose one colour for everything.
struct Mix: Codable, Equatable {
    var hue = 165.0
    var vivid = 0.6     // grey to as strong as it gets
    var bold = 0.0      // your bubbles: pale to solid
    var tint = 0.3      // how much of the colour reaches the backgrounds
    var kept: [String] = [] // colours you set by hand, like "mine-dark", which stay

    enum Role: String, CaseIterable { case accent, mine, theirs, canvas, bar
        var path: WritableKeyPath<Palette, UInt32> { switch self { case .accent: return \.accent; case .mine: return \.mine; case .theirs: return \.theirs; case .canvas: return \.canvas; case .bar: return \.bar } }
        var title: String { switch self { case .accent: return "Buttons and badges"; case .mine: return "Your bubbles"; case .theirs: return "Their bubbles"; case .canvas: return "Chat background"; case .bar: return "Lists and bars" } }
        func key(_ dark: Bool) -> String { rawValue + (dark ? "-dark" : "-light") }
    }

    static let presets: [(name: String, hue: Double, vivid: Double)] = [
        ("Green", 160, 0.6), ("Teal", 190, 0.65), ("Sky", 232, 0.65), ("Blue", 259, 0.7), ("Indigo", 279, 0.6), ("Purple", 302, 0.6),
        ("Pink", 350, 0.65), ("Red", 24, 0.7), ("Orange", 48, 0.75), ("Amber", 80, 0.75), ("Lime", 128, 0.65), ("Graphite", 255, 0.06),
    ]

    func colour(_ r: Role, dark: Bool) -> UInt32 {
        let t = tint * min(vivid * 2, 1) // no tint from a grey
        switch (r, dark) {
        case (.accent, false): // as light as it can be while white text on it stays easy to read
            var l = 0.62
            while l > 0.3, Theme.contrast(Shade.at(l, 0.25 * vivid, hue), 0xFFFFFF) < 4.8 { l -= 0.01 }
            return Shade.at(l, 0.25 * vivid, hue)
        case (.accent, true): return Shade.at(0.79, 0.21 * vivid, hue)
        case (.mine, false): return soft(Shade.at(0.935, 0.07 * vivid + 0.006, hue), colour(.accent, dark: false))
        case (.mine, true): return soft(Shade.at(0.37, 0.11 * vivid, hue), Shade.at(0.5, 0.25 * vivid, hue))
        case (.theirs, false): return 0xFFFFFF
        case (.theirs, true): return Shade.at(0.265 + 0.01 * t, 0.006 + 0.026 * t, hue)
        case (.canvas, false): return Shade.at(0.962 - 0.022 * t, 0.003 + 0.034 * t, hue)
        case (.canvas, true): return Shade.at(0.172 + 0.012 * t, 0.003 + 0.022 * t, hue)
        case (.bar, false): return Shade.at(0.988 - 0.008 * t, 0.001 + 0.012 * t, hue)
        case (.bar, true): return Shade.at(0.208 + 0.012 * t, 0.004 + 0.024 * t, hue)
        }
    }
    /// From the pale bubble to the solid one, through colours in between.
    private func soft(_ a: UInt32, _ b: UInt32) -> UInt32 {
        let x = Shade(a), y = Shade(b), k = bold
        func c(_ s: Shade) -> Double { s.vivid * Shade.most(s.light, s.hue) }
        return Shade.at(x.light + (y.light - x.light) * k, c(x) + (c(y) - c(x)) * k, hue)
    }

    func sane() -> Mix {
        func fix(_ v: Double, _ top: Double) -> Double { v.isFinite ? min(max(v, 0), top) : 0 }
        var m = self
        m.hue = fix(hue, 360); m.vivid = fix(vivid, 1); m.bold = fix(bold, 1); m.tint = fix(tint, 1)
        m.kept = Array(kept.filter { k in Role.allCases.contains { $0.key(true) == k || $0.key(false) == k } }.prefix(10))
        return m
    }

    /// The closest mix to a look made some other way, so the sliders start in the right place.
    static func near(_ l: Look) -> Mix {
        let a = Shade(l.light.accent), b = Shade(l.light.mine), c = Shade(l.light.canvas)
        return Mix(hue: a.hue, vivid: min(a.vivid * Shade.most(a.light, a.hue) / 0.25, 1), bold: b.light < 0.75 ? 1 : 0, tint: min(c.vivid * Shade.most(c.light, c.hue) / 0.037, 1))
    }
}

extension Look {
    /// Colours everything from one mix, except what you set by hand.
    mutating func colour(_ m: Mix) {
        mix = m
        for r in Mix.Role.allCases {
            if !m.kept.contains(r.key(false)) { light[keyPath: r.path] = m.colour(r, dark: false) }
            if !m.kept.contains(r.key(true)) { dark[keyPath: r.path] = m.colour(r, dark: true) }
        }
        if !m.kept.contains("mine-light") { light.mineText = nil }
        if !m.kept.contains("mine-dark") { dark.mineText = nil }
    }
    mutating func set(_ r: Mix.Role, dark d: Bool, _ v: UInt32) {
        if d { dark[keyPath: r.path] = v } else { light[keyPath: r.path] = v }
        if mix != nil, !(mix?.kept.contains(r.key(d)) ?? true) { mix?.kept.append(r.key(d)) }
    }
}

/// A slider whose track shows what you would get.
struct ColourSlider: View {
    let title: String
    @Binding var v: Double
    let range: ClosedRange<Double>
    let track: [Color]
    @State private var held = false
    private let size: CGFloat = 28

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.subheadline)
            GeometryReader { g in
                let run = max(g.size.width - size, 1), at = (v - range.lowerBound) / (range.upperBound - range.lowerBound)
                ZStack(alignment: .leading) {
                    Capsule().fill(LinearGradient(colors: track, startPoint: .leading, endPoint: .trailing)).frame(height: 18).overlay(Capsule().stroke(Theme.faint.opacity(0.25), lineWidth: 0.5)).padding(.horizontal, (size - 18) / 2)
                    Circle().fill(.white).frame(width: size, height: size).shadow(color: .black.opacity(0.28), radius: 3, y: 1)
                        .overlay(Circle().fill(here(at)).padding(4)).scaleEffect(held ? 1.12 : 1).offset(x: run * min(max(at, 0), 1))
                }
                .frame(height: size).contentShape(Rectangle().inset(by: -6))
                .gesture(DragGesture(minimumDistance: 0).onChanged { d in
                    if !held { withAnimation(.easeOut(duration: 0.12)) { held = true }; Haptic.pick() }
                    let n = range.lowerBound + min(max((d.location.x - size / 2) / run, 0), 1) * (range.upperBound - range.lowerBound)
                    if n != v { v = n }
                }.onEnded { _ in withAnimation(.easeOut(duration: 0.2)) { held = false } })
            }.frame(height: size)
        }
        .padding(.vertical, 3)
        .accessibilityRepresentation { Slider(value: $v, in: range) { Text(title) } }
    }
    private func here(_ t: Double) -> Color {
        guard track.count > 1 else { return .clear }
        let x = min(max(t, 0), 1) * Double(track.count - 1), i = min(Int(x), track.count - 2)
        return Color(hex: Theme.mix(track[i].hex, track[i + 1].hex, x - Double(i)))
    }
    static func steps(_ n: Int = 12, _ f: (Double) -> UInt32) -> [Color] { (0...n).map { Color(hex: f(Double($0) / Double(n))) } }
}

/// A dot to tap for a colour.
struct Swatch: View {
    let fill: Color
    var second: Color?
    var on = false
    var body: some View {
        ZStack {
            Circle().fill(fill)
            if let second { Circle().fill(second).mask(alignment: .trailing) { GeometryReader { g in Rectangle().frame(width: g.size.width / 2).offset(x: g.size.width / 2) } } }
        }
        .overlay(Circle().stroke(Theme.faint.opacity(0.3), lineWidth: 0.5)).padding(4)
        .overlay(Circle().stroke(Theme.accent, lineWidth: on ? 2.5 : 0)).frame(width: 46, height: 46)
    }
}

struct ColoursView: View {
    @ObservedObject private var style = Style.shared
    @Environment(\.colorScheme) var scheme
    @State private var dark: Bool?

    private var mix: Mix { style.look.mix ?? .near(style.look) }
    private func part(_ k: WritableKeyPath<Mix, Double>) -> Binding<Double> {
        Binding(get: { mix[keyPath: k] }, set: { var m = mix; m[keyPath: k] = $0; style.look.colour(m) })
    }

    var body: some View {
        let d = dark ?? (scheme == .dark), p = d ? style.look.dark : style.look.light, m = mix
        LookPage(title: "Colors", scheme: d ? .dark : .light) {
            Section {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 6), spacing: 10) {
                    ForEach(Mix.presets, id: \.name) { c in
                        let on = style.look.mix.map { abs($0.hue - c.hue) < 0.5 && abs($0.vivid - c.vivid) < 0.005 } ?? false
                        let x = Mix(hue: c.hue, vivid: c.vivid)
                        Button { pick(c.hue, c.vivid) } label: {
                            VStack(spacing: 3) { Swatch(fill: Color(hex: x.colour(.accent, dark: d)), second: Color(hex: x.colour(.mine, dark: d)), on: on); Text(c.name).font(.caption2.weight(on ? .semibold : .regular)).lineLimit(1).minimumScaleFactor(0.7) }
                        }.buttonStyle(.press).accessibilityLabel(c.name).accessibilityAddTraits(on ? .isSelected : [])
                    }
                }.padding(.vertical, 4)
            } header: { Text("One color for everything") } footer: { Text("Buttons, bubbles and backgrounds each get a shade that fits, in light and dark.").font(.footnote) }
            Section {
                ColourSlider(title: "Color", v: part(\.hue), range: 0...360, track: ColourSlider.steps(24) { Shade.at(d ? 0.75 : 0.62, 0.15, $0 * 360) })
                ColourSlider(title: "Vibrancy", v: part(\.vivid), range: 0...1, track: ColourSlider.steps { Mix(hue: m.hue, vivid: $0).colour(.accent, dark: d) })
                ColourSlider(title: "Your bubbles, pale to solid", v: part(\.bold), range: 0...1, track: ColourSlider.steps { Mix(hue: m.hue, vivid: m.vivid, bold: $0).colour(.mine, dark: d) })
                ColourSlider(title: "Background tint", v: part(\.tint), range: 0...1, track: ColourSlider.steps { Mix(hue: m.hue, vivid: m.vivid, tint: $0).colour(.canvas, dark: d) })
            } header: { Text("Fine-tune it") }
            Section {
                Picker("Mode", selection: Binding(get: { d }, set: { dark = $0 })) { Text("Light").tag(false); Text("Dark").tag(true) }.pickerStyle(.segmented)
                ForEach(Mix.Role.allCases, id: \.self) { r in
                    NavigationLink { OneColour(role: r, dark: d) } label: {
                        HStack { Text(r.title); Spacer(); Circle().fill(Color(hex: p[keyPath: r.path])).overlay(Circle().stroke(Theme.faint.opacity(0.35), lineWidth: 0.5)).frame(width: 26, height: 26) }
                    }
                }
                if let k = style.look.mix?.kept, !k.isEmpty { Button("Match everything to one color again") { var m = mix; m.kept = []; Haptic.pick(); withAnimation(.easeOut(duration: 0.2)) { style.look.colour(m) } } }
            } header: { Text("One at a time") } footer: {
                if Theme.isDark(p.bar) != d || Theme.isDark(p.canvas) != d { Text("The background or bars are a \(d ? "light color in dark" : "dark color in light") mode, so some text will be hard to read.").font(.footnote) }
                else if Theme.contrast(p.accent, p.bar) < 2.5 { Text("The button color is close to the bar color, so buttons will be hard to see.").font(.footnote) }
                else { Text("Light and dark mode each have their own. Colors you set here stay when you change the ones above.").font(.footnote) }
            }
            Section("Text in bubbles") { text("Your text", \.mineText, d); text("Their text", \.theirsText, d) }
        }
    }

    private func pick(_ h: Double, _ v: Double) {
        var m = mix
        if style.look.mix == nil { m = Mix(bold: m.bold) }
        m.hue = h; m.vivid = v; m.kept = []
        Haptic.pick()
        withAnimation(.easeOut(duration: 0.2)) { style.look.colour(m) }
    }

    @ViewBuilder private func text(_ t: String, _ k: WritableKeyPath<Palette, UInt32?>, _ d: Bool) -> some View {
        let now = (d ? style.look.dark : style.look.light)[keyPath: k]
        let set = { (v: UInt32?) in if d { style.look.dark[keyPath: k] = v } else { style.look.light[keyPath: k] = v } }
        Toggle(t + ": automatic", isOn: Binding(get: { now == nil }, set: { set($0 ? nil : d ? 0xFFFFFF : 0x111111) }))
        if let now { ColorPicker(t, selection: Binding(get: { Color(hex: now) }, set: { set($0.hex) }), supportsOpacity: false) }
    }
}

/// Picks a single colour: swatches first, then sliders, then anything at all.
struct OneColour: View {
    let role: Mix.Role
    let dark: Bool
    @ObservedObject private var style = Style.shared
    @State private var s = Shade(0.5, 0.5, 0) // kept here, since grey has no hue to remember

    private var now: UInt32 { (dark ? style.look.dark : style.look.light)[keyPath: role.path] }
    /// Ready-made shades that suit this place.
    private var ready: [(String, [UInt32])] {
        func all(_ f: (Mix) -> Mix) -> [UInt32] { Mix.presets.map { f(Mix(hue: $0.hue, vivid: $0.vivid, tint: 1)).colour(role, dark: dark) } }
        switch role {
        case .accent: return [("Shades", all { $0 })]
        case .mine: return [("Pale", all { $0 }), ("Medium", all { var m = $0; m.bold = 0.5; return m }), ("Solid", all { var m = $0; m.bold = 1; return m })]
        case .theirs: return [("Plain", dark ? [0x000000, 0x17181A, 0x202224, 0x2A2C2F, 0x36393D, 0x44484D] : [0xFFFFFF, 0xF7F7F5, 0xF0F0F0, 0xE9E9EB, 0xFBF6E9, 0xE2E5E9]), ("Tinted", Mix.presets.map { Shade.at(dark ? 0.3 : 0.94, (dark ? 0.06 : 0.045) * min($0.vivid * 2, 1), $0.hue) })]
        case .canvas, .bar: return [("Plain", dark ? [0x000000, 0x0B0C0D, 0x121314, 0x1A1B1D, 0x222427, 0x2C2F33] : [0xFFFFFF, 0xFAFAFA, 0xF4F4F2, 0xEDEDED, 0xF5EEDD, 0xE4E7EB]), ("Tinted", all { $0 })]
        }
    }

    var body: some View {
        LookPage(title: role.title, scheme: dark ? .dark : .light) {
            ForEach(ready, id: \.0) { t, l in
                Section(t) {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 6), spacing: 6) {
                        ForEach(Array(l.enumerated()), id: \.offset) { i, c in
                            Button { Haptic.pick(); s = Shade(c); put(c) } label: { Swatch(fill: Color(hex: c), on: c == now) }.buttonStyle(.press).accessibilityLabel(l.count == 12 ? Mix.presets[i].name : "Shade \(i + 1)").accessibilityAddTraits(c == now ? .isSelected : [])
                        }
                    }.padding(.vertical, 2)
                }
            }
            Section("Your own") {
                ColourSlider(title: "Color", v: part(\.hue), range: 0...360, track: ColourSlider.steps(24) { Shade.at(0.68, 0.14, $0 * 360) })
                ColourSlider(title: "Vibrancy", v: part(\.vivid), range: 0...1, track: ColourSlider.steps { Shade(s.light, $0, s.hue).hex })
                ColourSlider(title: "Brightness", v: part(\.light), range: 0...1, track: ColourSlider.steps { Shade($0, s.vivid, s.hue).hex })
                ColorPicker("Any color", selection: Binding(get: { Color(hex: now) }, set: { s = Shade($0.hex); put($0.hex) }), supportsOpacity: false)
            }
        }
        .onAppear { s = Shade(now) }
    }
    private func part(_ k: WritableKeyPath<Shade, Double>) -> Binding<Double> { Binding(get: { s[keyPath: k] }, set: { s[keyPath: k] = $0; put(s.hex) }) }
    private func put(_ v: UInt32) { if v != now { style.look.set(role, dark: dark, v) } }
}
