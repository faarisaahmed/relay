import SwiftUI

// The bottom menu, and how buttons and page edges behave everywhere.

// MARK: buttons

/// Answers anywhere inside its bounds, also over pictures and empty space, and
/// shows that it was touched. Apple's plain style only answers on what's drawn.
struct Press: ButtonStyle {
    var wide = false
    func makeBody(configuration c: Configuration) -> some View {
        c.label.frame(maxWidth: wide ? .infinity : nil, alignment: .leading).contentShape(Rectangle())
            .opacity(c.isPressed ? 0.5 : 1).animation(c.isPressed ? nil : .easeOut(duration: 0.28), value: c.isPressed)
    }
}
extension ButtonStyle where Self == Press {
    static var press: Press { Press() }
    /// The same for a whole line of a list.
    static var line: Press { Press(wide: true) }
}

// MARK: page edges

extension View {
    /// A page whose bars are the page's own colour, so its edges don't show until something scrolls under them.
    func ground(_ c: Color) -> some View { scrollContentBackground(.hidden).background(Backdrop(c)).toolbarBackground(c, for: .navigationBar) }
}

/// Is the keyboard up? The bottom menu would otherwise ride on top of it.
@MainActor
final class Keys: ObservableObject {
    static let shared = Keys()
    @Published private(set) var up = false
    private init() {
        let n = NotificationCenter.default
        n.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { Keys.shared.set(true) } }
        n.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { Keys.shared.set(false) } }
    }
    private func set(_ on: Bool) { withAnimation(.easeOut(duration: 0.2)) { up = on } }
}

// MARK: the menu

/// A status ring with a dot inside, drawn to match Apple's symbols in weight.
struct StatusMark: View {
    var on = false
    var size: CGFloat = 22
    var body: some View {
        ZStack {
            ForEach(0..<3, id: \.self) { i in
                Circle().trim(from: 0.045, to: 0.288).stroke(style: StrokeStyle(lineWidth: size * (on ? 0.115 : 0.085), lineCap: .round)).rotationEffect(.degrees(Double(i) * 120 - 150))
            }.padding(size * 0.08)
            if on { Circle().frame(width: size * 0.46, height: size * 0.46) } else { Circle().stroke(lineWidth: size * 0.085).frame(width: size * 0.36, height: size * 0.36) }
        }.frame(width: size, height: size)
    }
}

/// A menu icon: one of Apple's symbols, or one of ours.
struct TabIcon: View {
    let name: String
    var on = false
    var size: CGFloat = 21
    var body: some View {
        if name == "status" { StatusMark(on: on, size: size * 1.1) } else { Image(systemName: name).symbolVariant(on ? .fill : .none).font(.system(size: size, weight: .medium)) }
    }
}

/// The bottom menu. It is part of each tab's first page, so it slides away
/// with that page when something opens, and is back before you are.
struct BottomMenu: View {
    var again: (Int) -> Void = { _ in }
    var ground = Theme.bar
    @EnvironmentObject var app: AppModel
    @ObservedObject private var style = Style.shared

    var body: some View {
        if style.prefs.menuStyle == "floating" { floating } else { bar }
    }

    private var bar: some View {
        HStack(spacing: 0) { ForEach(style.prefs.tabs, id: \.self) { button($0) } }
            .padding(.horizontal, 6).padding(.top, 3).frame(maxWidth: .infinity)
            .background { ground.ignoresSafeArea(edges: .bottom) }
            .overlay(alignment: .top) { Rectangle().fill(Theme.faint.opacity(0.16)).frame(height: 0.5) }
    }

    private var floating: some View {
        HStack(spacing: 0) { ForEach(style.prefs.tabs, id: \.self) { button($0) } }
            .padding(5).background(Theme.theirs, in: Pill(look: style.look)).overlay(Pill(look: style.look).stroke(Theme.faint.opacity(0.18), lineWidth: 0.5)).shadow(color: .black.opacity(0.12), radius: 14, y: 5)
            .padding(.horizontal, style.prefs.menuLabels ? 14 : 34).padding(.bottom, 2).frame(maxWidth: 520).frame(maxWidth: .infinity)
            .background(alignment: .bottom) { // what scrolls beneath fades out instead of showing under the menu
                LinearGradient(stops: [.init(color: ground.opacity(0), location: 0), .init(color: ground.opacity(0.92), location: 0.5), .init(color: ground, location: 1)], startPoint: .top, endPoint: .bottom).padding(.top, -30).ignoresSafeArea(edges: .bottom).allowsHitTesting(false)
            }
    }

    private func button(_ t: Int) -> some View {
        let on = app.tab == t, n = app.badge(t), names = style.prefs.menuLabels, pill = style.prefs.menuStyle == "floating"
        return Button { if on { again(t) } else { Haptic.pick(); app.tab = t } } label: {
            VStack(spacing: 3) {
                TabIcon(name: style.prefs.icon(t), on: on).frame(height: 26)
                    .overlay(alignment: .topTrailing) { if n > 0 { Text(n > 99 ? "99+" : "\(n)").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.onAccent).padding(.horizontal, 4).frame(minWidth: 17, minHeight: 17).background(Theme.accent, in: Capsule()).overlay(Capsule().stroke(pill ? Theme.theirs : ground, lineWidth: 1.5)).fixedSize().offset(x: 11, y: -4) } }
                if names { Text(style.prefs.label(t)).font(.system(size: 10.5, weight: on ? .semibold : .medium)).lineLimit(1).minimumScaleFactor(0.75) }
            }
            .foregroundStyle(on ? Theme.accent : Theme.faint).frame(maxWidth: .infinity).padding(.top, pill ? 5 : 4).padding(.bottom, pill ? 6 : names ? 1 : 6)
            .background { if on && pill { Pill(look: style.look).fill(Theme.accent.opacity(0.13)) } }
        }
        .buttonStyle(.press).accessibilityLabel(style.prefs.label(t)).accessibilityValue(n > 0 ? "\(n) unread" : "").accessibilityAddTraits(on ? .isSelected : []).accessibilityIdentifier("menu-\(t)")
    }
}

extension Tab {
    /// The colour behind a tab's first page.
    @MainActor static func ground(_ t: Int) -> Color { [0, 1, 6].contains(t) && !(t == 0 && Style.shared.look.cards) ? Theme.bar : Theme.canvas }
}

private struct HoldsMenu: ViewModifier {
    let tab: Int
    let again: (Int) -> Void
    @ObservedObject private var keys = Keys.shared
    func body(content: Content) -> some View {
        content.toolbar(.hidden, for: .tabBar) // Apple's bar would leave late and come back late
            .safeAreaInset(edge: .bottom, spacing: 0) { if !keys.up { BottomMenu(again: again, ground: Tab.ground(tab)).transition(.move(edge: .bottom).combined(with: .opacity)) } }
    }
}
extension View { func menu(_ t: Int, _ again: @escaping (Int) -> Void) -> some View { modifier(HoldsMenu(tab: t, again: again)) } }
