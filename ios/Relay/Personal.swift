import PhotosUI
import SwiftUI

// Fonts, the bottom menu, and how each person appears.

// MARK: fonts

enum Fonts {
    /// The four system styles, then families every iPhone has.
    static let groups: [(title: String, list: [(id: String, name: String)])] = [
        ("Simple", [("system", "iPhone"), ("rounded", "Rounded"), ("Avenir Next", "Avenir"), ("Helvetica Neue", "Helvetica"), ("Futura", "Futura"), ("Gill Sans", "Gill Sans"), ("Optima", "Optima"), ("Verdana", "Verdana"), ("Trebuchet MS", "Trebuchet")]),
        ("Bookish", [("serif", "New York"), ("Iowan Old Style", "Iowan"), ("Georgia", "Georgia"), ("Charter", "Charter"), ("Palatino", "Palatino"), ("Baskerville", "Baskerville"), ("Cochin", "Cochin"), ("Didot", "Didot"), ("Rockwell", "Rockwell")]),
        ("Handwritten", [("Bradley Hand", "Handwriting"), ("Noteworthy", "Noteworthy"), ("Marker Felt", "Marker"), ("Chalkboard SE", "Chalkboard")]),
        ("Typewriter", [("mono", "Mono"), ("Menlo", "Menlo"), ("Courier New", "Courier"), ("American Typewriter", "Typewriter")]),
    ]
    static let designs: [String: Font.Design] = ["system": .default, "rounded": .rounded, "serif": .serif, "mono": .monospaced]

    /// A font's family, or nil for the system styles and anything this iPhone lacks.
    static func family(_ id: String) -> String? { designs[id] != nil || UIFont.fontNames(forFamilyName: id).isEmpty ? nil : id }
    static func title(_ id: String) -> String { groups.flatMap(\.list).first { $0.id == id }?.name ?? id }
    static func sample(_ id: String, _ size: CGFloat) -> Font { family(id).map { .custom($0, size: size) } ?? .system(size: size, design: designs[id] ?? .default) }

    static let sizes: [(Font.TextStyle, CGFloat)] = [(.largeTitle, 34), (.title, 28), (.title2, 22), (.title3, 20), (.headline, 17), (.body, 17), (.callout, 16), (.subheadline, 15), (.footnote, 13), (.caption, 12), (.caption2, 11)]
}

/// The app's text styles in the chosen font. These take the place of
/// SwiftUI's own, so `.font(.body)` anywhere follows the theme.
extension Font {
    static var largeTitle: Font { Theme.font(.largeTitle) }
    static var title: Font { Theme.font(.title) }
    static var title2: Font { Theme.font(.title2) }
    static var title3: Font { Theme.font(.title3) }
    static var headline: Font { Theme.font(.headline) }
    static var body: Font { Theme.font(.body) }
    static var callout: Font { Theme.font(.callout) }
    static var subheadline: Font { Theme.font(.subheadline) }
    static var footnote: Font { Theme.font(.footnote) }
    static var caption: Font { Theme.font(.caption) }
    static var caption2: Font { Theme.font(.caption2) }
}

struct FontView: View {
    @ObservedObject private var style = Style.shared
    @State private var more = false
    var body: some View {
        LookPage(title: "Font") {
            Section {
                Picker("Use it", selection: $style.look.fontPlace) { Text("Everywhere").tag("all"); Text("Only in messages").tag("chat") }
                LabeledSlider("Text size", $style.look.textScale, 0.8...1.5)
                Picker("Thickness", selection: $style.look.weight) { Text("Regular").tag("regular"); Text("Medium").tag("medium"); Text("Bold").tag("semibold") }.pickerStyle(.segmented)
            } footer: { Text("Text size and thickness are for messages.").font(.footnote) }
            ForEach(Fonts.groups, id: \.title) { g in
                Section(g.title) { ForEach(g.list.filter { Fonts.designs[$0.id] != nil || Fonts.family($0.id) != nil }, id: \.id) { f in row(f.id, f.name) } }
            }
            Section {
                if !Fonts.groups.flatMap(\.list).contains(where: { $0.id == style.look.font }) { row(style.look.font, style.look.font) }
                Button("All iPhone fonts") { more = true }
            }
        }.sheet(isPresented: $more) { FontPicker { style.look.font = $0 }.ignoresSafeArea() }
    }
    private func row(_ id: String, _ name: String) -> some View {
        let on = style.look.font == id
        return Button { style.look.font = id; Haptic.pick() } label: {
            HStack { Text(name).font(Fonts.sample(id, 19)).fontDesign(nil).foregroundStyle(Color.primary); Spacer(); if on { Image(systemName: "checkmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.accent) } }.contentShape(Rectangle())
        }.accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Apple's own list of every font on the iPhone.
struct FontPicker: UIViewControllerRepresentable {
    let pick: (String) -> Void
    func makeUIViewController(context: Context) -> UIFontPickerViewController { let c = UIFontPickerViewController(); c.delegate = context.coordinator; return c }
    func updateUIViewController(_ c: UIFontPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(pick) }
    final class Coordinator: NSObject, UIFontPickerViewControllerDelegate {
        let pick: (String) -> Void
        init(_ p: @escaping (String) -> Void) { pick = p }
        func fontPickerViewControllerDidPickFont(_ c: UIFontPickerViewController) {
            if let f = c.selectedFontDescriptor?.object(forKey: .family) as? String { pick(f) }
            c.dismiss(animated: true)
        }
    }
}

// MARK: bottom menu

/// The pages the bottom menu can hold, by the number each has always had.
enum Tab {
    static let all: [(id: Int, name: String, icons: [String])] = [
        (0, "Chats", ["bubble.left.and.bubble.right", "message", "text.bubble", "ellipsis.bubble", "paperplane", "house"]),
        (1, "Updates", ["circle.dashed", "sparkles", "bolt", "newspaper", "megaphone", "eye"]),
        (4, "Calls", ["phone", "video", "headphones", "waveform", "phone.circle", "mic"]),
        (3, "Communities", ["person.3", "building.2", "globe", "flag", "leaf", "person.2"]),
        (5, "Catch up", ["checklist", "tray", "bell", "sun.max", "flame", "clock"]),
        (6, "Starred", ["star", "heart", "bookmark", "pin", "crown", "tag"]),
        (2, "Settings", ["gearshape", "slider.horizontal.3", "person.crop.circle", "paintbrush", "paintpalette", "ellipsis.circle"]),
    ]
    static let most = 5
    static func info(_ id: Int) -> (id: Int, name: String, icons: [String]) { all.first { $0.id == id } ?? all[0] }

    /// Whatever was saved, always a menu that works: Chats and Settings stay, nothing twice, five at most.
    static func clean(_ l: [Int]) -> [Int] {
        var out: [Int] = []
        for i in l where all.contains(where: { $0.id == i }) && !out.contains(i) { out.append(i) }
        if !out.contains(0) { out.insert(0, at: 0) }
        if !out.contains(2) { out.append(2) }
        while out.count > most, let i = out.lastIndex(where: { $0 != 0 && $0 != 2 }) { out.remove(at: i) }
        return out
    }
}

extension Prefs {
    /// The bottom menu, in order. Settings from before it could be arranged still count.
    var tabs: [Int] { Tab.clean(menu.isEmpty ? [0] + (statusTab ? [1] : []) + (callsTab ? [4] : []) + (communityTab ? [3] : []) + [2] : menu) }
    func icon(_ t: Int) -> String { let i = Tab.info(t).icons; return menuIcons["\(t)"].flatMap { i.contains($0) ? $0 : nil } ?? i[0] }
    func label(_ t: Int) -> String { menuNames["\(t)"] ?? Tab.info(t).name }
    var firstTab: Int { tabs.contains(startTab) ? startTab : 0 }
}

extension AppModel {
    func badge(_ t: Int) -> Int {
        guard Style.shared.prefs.menuBadges else { return 0 }
        switch t {
        case 0: return list.filter { $0.hasUnread && !$0.isMuted }.count
        case 3: return communities.flatMap { groups(in: $0.jid) }.filter { $0.isNews && $0.hasUnread && !$0.isMuted }.count
        default: return 0
        }
    }
}

/// Which open pages want the bottom menu out of the way.
@MainActor
final class MenuCover: ObservableObject {
    static let shared = MenuCover()
    @Published private(set) var up: Set<UUID> = []
    func set(_ id: UUID, _ on: Bool) { if on { up.insert(id) } else { up.remove(id) } }
}

private struct HidesMenu: ViewModifier {
    @State private var id = UUID()
    func body(content: Content) -> some View {
        content.toolbar(.hidden, for: .tabBar).onAppear { MenuCover.shared.set(id, true) }.onDisappear { MenuCover.shared.set(id, false) }
    }
}
extension View { func hidesMenu() -> some View { modifier(HidesMenu()) } }

/// Section titles at their usual size in any font.
extension Section where Parent == Text, Content: View, Footer == EmptyView {
    init(_ t: LocalizedStringKey, @ViewBuilder content: () -> Content) { self.init(content: content, header: { Theme.base == nil ? Text(t) : Text(t).font(.footnote) }) }
}

/// A rounded menu that floats at the bottom, instead of Apple's bar.
struct FloatingMenu: View {
    let again: (Int) -> Void
    @EnvironmentObject var app: AppModel
    @ObservedObject private var style = Style.shared
    @Namespace private var glide
    var body: some View {
        HStack(spacing: 0) { ForEach(style.prefs.tabs, id: \.self) { button($0) } }
            .padding(5).background(Theme.theirs, in: Pill(look: style.look)).overlay(Pill(look: style.look).stroke(Theme.faint.opacity(0.22), lineWidth: 0.5)).shadow(color: .black.opacity(0.14), radius: 12, y: 4)
            .padding(.horizontal, style.prefs.menuLabels ? 14 : 34).padding(.bottom, 18).frame(maxWidth: 520).frame(maxWidth: .infinity)
            .background(alignment: .bottom) { // what scrolls beneath fades out instead of showing under the menu
                LinearGradient(stops: [.init(color: Theme.canvas.opacity(0), location: 0), .init(color: Theme.canvas.opacity(0.94), location: 0.55), .init(color: Theme.canvas, location: 1)], startPoint: .top, endPoint: .bottom).padding(.top, -26).padding(.bottom, -60).allowsHitTesting(false)
            }
    }
    private func button(_ t: Int) -> some View {
        let on = app.tab == t, n = app.badge(t)
        return Button { if on { again(t) } else { Haptic.pick(); withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { app.tab = t } } } label: {
            VStack(spacing: 3) {
                Image(systemName: style.prefs.icon(t)).symbolVariant(on ? .fill : .none).font(.system(size: 19, weight: .medium)).frame(height: 24)
                    .overlay(alignment: .topTrailing) { if n > 0 { Text(n > 99 ? "99+" : "\(n)").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.onAccent).padding(.horizontal, 4).frame(minWidth: 17, minHeight: 17).background(Theme.accent, in: Capsule()).offset(x: 11, y: -4) } }
                if style.prefs.menuLabels { Text(style.prefs.label(t)).font(.system(size: 10, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8) }
            }
            .foregroundStyle(on ? Theme.accent : Theme.faint).frame(maxWidth: .infinity).padding(.vertical, style.prefs.menuLabels ? 6 : 10)
            .background { if on { Pill(look: style.look).fill(Theme.accent.opacity(0.14)).matchedGeometryEffect(id: "on", in: glide) } }.contentShape(Capsule())
        }.buttonStyle(.plain).accessibilityLabel(style.prefs.label(t)).accessibilityValue(n > 0 ? "\(n) unread" : "").accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct MenuSettings: View {
    @ObservedObject private var style = Style.shared
    @EnvironmentObject var app: AppModel
    @State private var editing: Item?
    struct Item: Identifiable { var id: Int }
    var body: some View {
        let on = style.prefs.tabs, off = Tab.all.map(\.id).filter { !on.contains($0) }
        List { Group {
            Section {
                ForEach(on, id: \.self) { t in line(t) }
                    .onMove { style.prefs.menu = { var l = $0; l.move(fromOffsets: $1, toOffset: $2); return l }(on, $0, $1) }
                    .onDelete { i in style.prefs.menu = on.enumerated().filter { !i.contains($0.offset) }.map(\.element) }
            } header: { Text("In the menu").font(.footnote) } footer: { Text("Drag to change the order. Tap one to change its icon or name. Chats and Settings always stay.").font(.footnote) }
            if !off.isEmpty {
                Section {
                    ForEach(off, id: \.self) { t in
                        Button { withAnimation { style.prefs.menu = Tab.clean(on.dropLast(on.last == 2 ? 1 : 0) + [t] + (on.last == 2 ? [2] : [])) } } label: { HStack { icon(t); Text(style.prefs.label(t)).foregroundStyle(Color.primary); Spacer(); Image(systemName: "plus.circle.fill").foregroundStyle(.green).font(.system(size: 20)) } }
                            .disabled(on.count >= Tab.most).accessibilityLabel("Add " + style.prefs.label(t))
                    }
                } header: { Text("More").font(.footnote) } footer: { if on.count >= Tab.most { Text("The menu holds five. Remove one to add another.").font(.footnote) } }
            }
            Section("Style") {
                Picker("Style", selection: $style.prefs.menuStyle) { Text("Bar").tag("bar"); Text("Floating").tag("floating") }.pickerStyle(.segmented)
                Toggle("Show names", isOn: $style.prefs.menuLabels)
                Toggle("Show unread counts", isOn: $style.prefs.menuBadges)
                Picker("Open the app on", selection: Binding(get: { style.prefs.firstTab }, set: { style.prefs.startTab = $0 })) { ForEach(on.filter { $0 != 2 }, id: \.self) { Text(style.prefs.label($0)).tag($0) } }
            }
            Section { Button("Back to the usual menu") { let p = Prefs(); style.prefs.menu = Tab.clean([0, 1, 4, 3, 2]); style.prefs.menuIcons = p.menuIcons; style.prefs.menuNames = p.menuNames; style.prefs.menuStyle = p.menuStyle; style.prefs.menuLabels = p.menuLabels; style.prefs.menuBadges = p.menuBadges; style.prefs.startTab = 0 } }
        }.listRowBackground(Theme.theirs) }.themed().environment(\.editMode, .constant(.active))
        .navigationTitle("Bottom menu").navigationBarTitleDisplayMode(.inline).tint(Theme.accent)
        .sheet(item: $editing) { TabEditor(t: $0.id).presentationDetents([.medium]) }
    }
    private func line(_ t: Int) -> some View {
        HStack { icon(t); Text(style.prefs.label(t)); Spacer(); Image(systemName: "pencil").foregroundStyle(Theme.faint) }.contentShape(Rectangle()).onTapGesture { editing = Item(id: t) }
            .deleteDisabled(t == 0 || t == 2).accessibilityAddTraits(.isButton).accessibilityHint("Change its icon or name")
    }
    private func icon(_ t: Int) -> some View { Image(systemName: style.prefs.icon(t)).symbolVariant(.fill).foregroundStyle(Theme.accent).frame(width: 34) }
}

struct TabEditor: View {
    let t: Int
    @ObservedObject private var style = Style.shared
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            Form { Group {
                Section("Name") { TextField(Tab.info(t).name, text: Binding(get: { style.prefs.menuNames["\(t)"] ?? "" }, set: { style.prefs.menuNames["\(t)"] = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : String($0.prefix(14)) })) }
                Section("Icon") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 10) {
                        ForEach(Tab.info(t).icons, id: \.self) { i in
                            let on = style.prefs.icon(t) == i
                            Button { style.prefs.menuIcons["\(t)"] = i; Haptic.pick() } label: {
                                Image(systemName: i).symbolVariant(.fill).font(.system(size: 24)).foregroundStyle(on ? Theme.onAccent : Theme.accent).frame(maxWidth: .infinity, minHeight: 58).background(on ? Theme.accent : Theme.chip, in: RoundedRectangle(cornerRadius: 14))
                            }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
                        }
                    }.padding(.vertical, 6)
                }
            }.listRowBackground(Theme.theirs) }.themed().navigationTitle(Tab.info(t).name).navigationBarTitleDisplayMode(.inline).toolbar { Button("Done") { dismiss() } }
        }.tint(Theme.accent)
    }
}

// MARK: people

/// How someone appears on this phone. Nobody else sees any of it.
struct Touch: Codable, Equatable {
    var emoji: String?
    var color: Int?     // in Theme.people
    var photo: String?  // file in the wallpapers folder
}

extension Style {
    func touch(_ jid: String, _ f: (inout Touch) -> Void) {
        var t = prefs.touches[jid] ?? Touch()
        f(&t)
        prefs.touches[jid] = t == Touch() ? nil : t
    }
}

struct NicknamesView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject private var style = Style.shared
    @State private var q = ""
    private func shows(_ j: String) -> Bool { app.chats[j]?.isPrivate != true && (q.isEmpty || app.name(j).localizedCaseInsensitiveContains(q) || app.usual(j).localizedCaseInsensitiveContains(q)) }
    var body: some View {
        let done = Set(style.prefs.nicknames.keys).union(style.prefs.touches.keys).filter(shows).sorted { app.name($0).localizedCaseInsensitiveCompare(app.name($1)) == .orderedAscending }
        let chats = app.list.filter { !$0.isChannel && !$0.isNews && $0.jid != app.me }.map(\.jid).filter { !done.contains($0) && shows($0) }
        let rest = app.contacts.values.filter { $0.name != nil && !$0.jid.hasSuffix("@lid") && $0.jid != app.me && app.chats[$0.jid] == nil }.map(\.jid).filter { !done.contains($0) && shows($0) }.sorted { app.name($0).localizedCaseInsensitiveCompare(app.name($1)) == .orderedAscending }
        List { Group {
            if !done.isEmpty { Section("Yours") { ForEach(done, id: \.self, content: row) } }
            if !chats.isEmpty { Section("Chats") { ForEach(chats, id: \.self, content: row) } }
            if !rest.isEmpty { Section("Contacts") { ForEach(rest, id: \.self, content: row) } }
        }.listRowBackground(Theme.theirs) }.themed()
        .overlay { if done.isEmpty && chats.isEmpty && rest.isEmpty { Text("Nobody found").foregroundStyle(Theme.faint) } }
        .searchable(text: $q, placement: .navigationBarDrawer(displayMode: .always), prompt: "Name")
        .navigationTitle("Nicknames").navigationBarTitleDisplayMode(.inline).tint(Theme.accent)
    }
    private func row(_ j: String) -> some View {
        NavigationLink { PersonLook(jid: j) } label: {
            HStack(spacing: 12) {
                Avatar(jid: j, size: 42)
                VStack(alignment: .leading, spacing: 2) { Text(app.name(j)).lineLimit(1); if style.prefs.nicknames[j] != nil { Text(app.usual(j)).font(.footnote).foregroundStyle(Theme.faint).lineLimit(1) } }
            }
        }
    }
}

struct PersonLook: View {
    let jid: String
    @EnvironmentObject var app: AppModel
    @ObservedObject private var style = Style.shared
    @State private var name = ""
    @State private var choosing = false
    @State private var picked: PhotosPickerItem?
    @FocusState private var typing: Bool
    private var touch: Touch { style.prefs.touches[jid] ?? Touch() }
    var body: some View {
        Form { Group {
            Section {
                VStack(spacing: 10) {
                    Avatar(jid: jid, size: 104)
                    Text(app.name(jid)).font(.title2.weight(.bold)).foregroundStyle(touch.color == nil ? Color.primary : Theme.color(for: jid)).multilineTextAlignment(.center)
                    if app.name(jid) != app.usual(jid) { Text(app.usual(jid)).foregroundStyle(Theme.faint) }
                }.frame(maxWidth: .infinity)
            }.listRowBackground(Color.clear)
            Section {
                HStack { TextField(app.usual(jid), text: $name).focused($typing).submitLabel(.done).onSubmit { app.rename(jid, name) }; if !name.isEmpty { Button { name = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.faint) }.buttonStyle(.borderless).accessibilityLabel("Clear") } }
            } header: { Text("Nickname").font(.footnote) } footer: { Text("Only you see this, and only in Relay.").font(.footnote) }
            Section {
                HStack { Text("Emoji"); Spacer(); if touch.emoji != nil { Button("Remove") { style.touch(jid) { $0.emoji = nil } }.buttonStyle(.borderless).font(.footnote) }; Button { choosing = true } label: { if let e = touch.emoji { Text(e).font(.system(size: 26)) } else { Text("Choose") } }.buttonStyle(.borderless) }
                HStack {
                    PhotosPicker(selection: $picked, matching: .images) { Text(touch.photo == nil ? "Use your own photo" : "Choose another photo") }.buttonStyle(.borderless)
                    Spacer()
                    if touch.photo != nil { Button("Remove") { style.touch(jid) { $0.photo = nil }; style.prune() }.buttonStyle(.borderless).font(.footnote) }
                }
            }
            Section("Color") {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 12) {
                    ForEach(Theme.people.indices, id: \.self) { i in
                        Button { style.touch(jid) { $0.color = $0.color == i ? nil : i }; Haptic.pick() } label: {
                            Circle().fill(Theme.people[i]).frame(width: 36, height: 36).overlay { if touch.color == i { Image(systemName: "checkmark").font(.system(size: 15, weight: .bold)).foregroundStyle(Theme.theirs) } }
                        }.buttonStyle(.plain).accessibilityLabel("Color \(i + 1)").accessibilityAddTraits(touch.color == i ? .isSelected : [])
                    }
                }.padding(.vertical, 6)
            }
            Section { NavigationLink("Wallpaper for this chat") { WallpaperEditor(title: "Wallpaper for this chat", w: Binding(get: { style.wallpaper(jid) }, set: { style.prefs.wallpapers[jid] = $0 }), clear: { style.prefs.wallpapers[jid] = nil }) } }
            if touch != Touch() || style.prefs.nicknames[jid] != nil { Section { Button("Back to how they were", role: .destructive) { name = ""; app.rename(jid, ""); style.prefs.touches[jid] = nil; style.prune() } } }
        }.listRowBackground(Theme.theirs) }.themed()
        .navigationTitle(jid.isGroup ? "Group" : "Nickname").navigationBarTitleDisplayMode(.inline).tint(Theme.accent)
        .onAppear { name = style.prefs.nicknames[jid] ?? "" }.onChange(of: name) { app.rename(jid, $0) }
        .sheet(isPresented: $choosing) { EmojiPicker(title: "Choose") { e in style.touch(jid) { $0.emoji = e } } }
        .onChange(of: picked) { p in
            guard let p else { return }
            Task {
                if let d = try? await p.loadTransferable(type: Data.self), let n = await style.add(photo: d, side: 720) { style.touch(jid) { $0.photo = n }; style.prune() } else { app.toast = "That photo couldn't be loaded." }
                picked = nil
            }
        }
    }
}

// MARK: finishing touches

/// A page's name, large beside its buttons or in Apple's bigger style below them.
private struct Header: ViewModifier {
    let title: String
    @ObservedObject private var style = Style.shared
    func body(content: Content) -> some View {
        if style.look.bigTitles { content.navigationTitle(title).navigationBarTitleDisplayMode(.large) } else {
            content.navigationTitle(title).navigationBarTitleDisplayMode(.inline).toolbar {
                ToolbarItem(placement: .navigationBarLeading) { Text(title).font(.title.weight(.bold)).lineLimit(1).fixedSize().accessibilityAddTraits(.isHeader) }
                ToolbarItem(placement: .principal) { Text("").accessibilityHidden(true) }
            }
        }
    }
}

/// A symbol on a small tile in the theme's own colour, for lists of settings.
struct Tile: LabelStyle {
    func makeBody(configuration c: Configuration) -> some View {
        HStack(spacing: 13) {
            Back { c.icon.symbolVariant(.fill).font(.system(size: 15, weight: .medium)) }
            c.title
        }
    }
    /// Watches the style itself: a label style isn't redrawn when only the colours change.
    private struct Back<I: View>: View {
        @ObservedObject private var style = Style.shared
        @ViewBuilder let icon: () -> I
        var body: some View { icon().foregroundStyle(Theme.accent).frame(width: 30, height: 30).background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous)) }
    }
}

extension View {
    func header(_ t: String) -> some View { modifier(Header(title: t)) }
    func tile() -> some View { labelStyle(Tile()) }
}

/// Relay's two bubbles.
struct Glyph: View {
    let back: UInt32, far: UInt32, near: UInt32
    var body: some View {
        ZStack {
            Color(hex: back)
            Image(systemName: "bubble.left.fill").font(.system(size: 31)).foregroundStyle(Color(hex: far)).offset(x: -9, y: -8)
            Image(systemName: "bubble.right.fill").font(.system(size: 38)).foregroundStyle(Color(hex: back)).offset(x: 8, y: 9)
            Image(systemName: "bubble.right.fill").font(.system(size: 32)).foregroundStyle(Color(hex: near)).offset(x: 8, y: 9)
        }.frame(width: 74, height: 74)
    }
}
