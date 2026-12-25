import PhotosUI
import SwiftUI

/// A few messages in the current look, so every change can be seen at once.
struct LookPreview: View {
    var wallpaper: Wallpaper?
    var rows = Self.sample
    @EnvironmentObject var app: AppModel
    @ObservedObject private var style = Style.shared

    static let sample: [Row] = {
        func m(_ id: String, _ mine: Bool, _ text: String, _ status: Int = 3, _ f: (inout Message) -> Void = { _ in }) -> Message {
            var x = Message(id: "sample" + id, chat: "sample@g.us", sender: mine ? "me" : "sample@s.whatsapp.net", ts: 1_700_000_000_000, kind: "text", status: status, seq: 0)
            x.fromMe = mine; x.text = text
            f(&x)
            return x
        }
        return [
            Row(id: "a", kind: .message(m("a", false, "Are we still on for *tonight*?")), last: false, sender: "Alex", group: true),
            Row(id: "b", kind: .message(m("b", false, "I found the place: https://example.com") { $0.reactions = [Reaction(emoji: "🔥", sender: "x")] }), first: false, group: true),
            Row(id: "c", kind: .message(m("c", true, "Yes! Leaving at seven")), last: false),
            Row(id: "d", kind: .message(m("d", true, "See you there 🎉", 2)), first: false),
        ]
    }()

    var body: some View {
        VStack(spacing: 0) { ForEach(rows) { RowView(row: $0, chat: nil, open: { _ in }) } }
            .padding(.vertical, 12).frame(maxWidth: .infinity).background(WallpaperView(w: wallpaper ?? style.look.wallpaper)).clipped()
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// A settings page with the preview pinned on top.
struct LookPage<Content: View>: View {
    let title: String
    var scheme: ColorScheme?
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) var current
    var body: some View {
        Form { Group { content }.listRowBackground(Theme.theirs) }.themed()
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) { LookPreview().environment(\.colorScheme, scheme ?? current); Divider() }
            }
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline).tint(Theme.accent)
    }
}

struct LookView: View {
    @ObservedObject private var style = Style.shared
    @EnvironmentObject var app: AppModel
    @State private var naming = false
    @State private var name = ""
    @State private var resetting = false

    var body: some View {
        LookPage(title: "Look") {
            Section { NavigationLink { FeelsView() } label: { Label("Styles: change the whole feel", systemImage: "sparkles") } }
            Section {
                Picker("Appearance", selection: $style.prefs.mode) { Text("Automatic").tag("auto"); Text("Light").tag("light"); Text("Dark").tag("dark") }.pickerStyle(.segmented)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(Look.presets, id: \.name) { card($0) }
                    }.padding(.vertical, 6).padding(.horizontal, 2)
                }
            } header: { Text("Themes").font(.footnote) }
            if !style.prefs.saved.isEmpty {
                Section("Your themes") {
                    ForEach(style.prefs.saved, id: \.name) { t in
                        Button { use(t, whole: true) } label: {
                            HStack(spacing: 12) { swatches(t); Text(t.name).foregroundStyle(Color.primary); Spacer(); if style.look == t { Image(systemName: "checkmark").foregroundStyle(Theme.accent) } }
                        }
                    }.onDelete { style.prefs.saved.remove(atOffsets: $0); style.prune() }
                }
            }
            Section("Make it yours") {
                NavigationLink { ColoursView() } label: { Label("Colors", systemImage: "paintpalette") }
                NavigationLink { WallpaperEditor(title: "Wallpaper", w: $style.look.wallpaper) } label: { Label("Wallpaper", systemImage: "photo") }
                NavigationLink { FontView() } label: { LabeledContent { Text(Fonts.title(style.look.font)) } label: { Label("Font", systemImage: "textformat") } }
                NavigationLink { BubblesView() } label: { Label("Bubbles", systemImage: "bubble.left.and.bubble.right") }
                NavigationLink { IconsView() } label: { Label("App icon", systemImage: "app") }
            }
            Section {
                Button("Save as a theme") { name = Look.presets.contains { $0.name == style.look.name } ? "" : style.look.name; naming = true }
                ShareLink("Share this theme", item: style.look.code)
                Button("Paste a shared theme") {
                    if let l = Look(code: UIPasteboard.general.string ?? "") { use(l, whole: true); app.toast = "Now using \(l.name)" } else { app.toast = "Copy a theme code first. It starts with relay-theme:" }
                }
                Button("Back to the original look", role: .destructive) { resetting = true }
            } footer: { Text("A shared theme never includes photos, names or chats.").font(.footnote) }
        }
        .alert("Name this theme", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Save") {
                let n = String(name.trimmingCharacters(in: .whitespaces).prefix(30))
                guard !n.isEmpty else { return }
                style.look.name = n
                style.prefs.saved.removeAll { $0.name == n }
                style.prefs.saved.append(style.look)
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Your saved themes stay.", isPresented: $resetting, titleVisibility: .visible) { Button("Use the original look", role: .destructive) { style.look = Look() } }
    }

    private func use(_ t: Look, whole: Bool = false) {
        Haptic.pick()
        withAnimation(.easeOut(duration: 0.2)) { style.look = whole ? t : style.look.applying(t) }
    }

    private func swatches(_ t: Look) -> some View {
        HStack(spacing: -7) { ForEach([\Palette.accent, \.mine, \.canvas], id: \.self) { k in Circle().fill(Color(light: t.light[keyPath: k], dark: t.dark[keyPath: k])).frame(width: 24, height: 24).overlay(Circle().stroke(Theme.chip)) } }
    }

    private func card(_ t: Look) -> some View {
        let c = { (k: KeyPath<Palette, UInt32>) in Color(light: t.light[keyPath: k], dark: t.dark[keyPath: k]) }
        let on = style.look.name == t.name && style.look.light == t.light && style.look.dark == t.dark, r = min(t.corner, 11)
        return Button { use(t) } label: {
            VStack(spacing: 6) {
                VStack(spacing: 5) {
                    HStack { RoundedRectangle(cornerRadius: r).fill(c(\.theirs)).frame(width: 44, height: 20); Spacer(minLength: 0) }
                    HStack { Spacer(minLength: 0); RoundedRectangle(cornerRadius: r).fill(c(\.mine)).frame(width: 50, height: 20) }
                    HStack { RoundedRectangle(cornerRadius: r).fill(c(\.theirs)).frame(width: 32, height: 20); Spacer(minLength: 0); Circle().fill(c(\.accent)).frame(width: 18, height: 18) }
                }
                .padding(8).frame(width: 92, height: 92).background(c(\.canvas), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(on ? Theme.accent : Theme.chip, lineWidth: on ? 2.5 : 1))
                Text(t.name).font(.caption.weight(on ? .semibold : .regular)).foregroundStyle(on ? Theme.accent : .primary)
            }
        }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct ColoursView: View {
    @ObservedObject private var style = Style.shared
    @Environment(\.colorScheme) var scheme
    @State private var dark: Bool?

    var body: some View {
        let d = dark ?? (scheme == .dark), p = d ? style.look.dark : style.look.light
        LookPage(title: "Colors", scheme: d ? .dark : .light) {
            Section {
                Picker("Mode", selection: Binding(get: { d }, set: { dark = $0 })) { Text("Light").tag(false); Text("Dark").tag(true) }.pickerStyle(.segmented)
            } footer: { Text("Light and dark each have their own colors.").font(.footnote) }
            Section {
                row("Accent", \.accent, d); row("Your bubbles", \.mine, d); row("Their bubbles", \.theirs, d); row("Chat background", \.canvas, d); row("Lists and bars", \.bar, d)
            } footer: {
                if Theme.isDark(p.bar) != d || Theme.isDark(p.canvas) != d { Text("The background or bars are a \(d ? "light color in dark" : "dark color in light") mode, so some text will be hard to read.").font(.footnote) }
                else if Theme.contrast(p.accent, p.bar) < 2.5 { Text("The accent is close to the bar color, so buttons will be hard to see.").font(.footnote) }
            }
            Section("Text in bubbles") { text("Your text", \.mineText, d); text("Their text", \.theirsText, d) }
        }
    }

    private func binding(_ k: WritableKeyPath<Palette, UInt32>, _ d: Bool) -> Binding<Color> {
        Binding(get: { Color(hex: (d ? style.look.dark : style.look.light)[keyPath: k]) }, set: { c in if d { style.look.dark[keyPath: k] = c.hex } else { style.look.light[keyPath: k] = c.hex } })
    }
    private func row(_ t: String, _ k: WritableKeyPath<Palette, UInt32>, _ d: Bool) -> some View { ColorPicker(t, selection: binding(k, d), supportsOpacity: false) }

    @ViewBuilder private func text(_ t: String, _ k: WritableKeyPath<Palette, UInt32?>, _ d: Bool) -> some View {
        let now = (d ? style.look.dark : style.look.light)[keyPath: k]
        let set = { (v: UInt32?) in if d { style.look.dark[keyPath: k] = v } else { style.look.light[keyPath: k] = v } }
        Toggle(t + ": automatic", isOn: Binding(get: { now == nil }, set: { set($0 ? nil : d ? 0xFFFFFF : 0x111111) }))
        if let now { ColorPicker(t, selection: Binding(get: { Color(hex: now) }, set: { set($0.hex) }), supportsOpacity: false) }
    }
}

struct WallpaperEditor: View {
    let title: String
    @Binding var w: Wallpaper
    var clear: (() -> Void)?
    @EnvironmentObject var app: AppModel
    @State private var picked: PhotosPickerItem?
    @Environment(\.dismiss) var dismiss

    var body: some View {
        Form { Group {
            Section {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 12) {
                    ForEach([("plain", "Plain"), ("gradient", "Glow"), ("dots", "Dots"), ("grid", "Grid"), ("waves", "Waves"), ("doodles", "Doodles"), ("paper", "Paper")], id: \.0) { k, n in
                        Button { w.kind = k; Haptic.pick() } label: { tile(Wallpaper(kind: k, strength: w.strength), n, on: w.kind == k) }.buttonStyle(.plain)
                    }
                }.padding(.vertical, 4)
                PhotosPicker(selection: $picked, matching: .images) { Label(w.kind == "photo" ? "Choose another photo" : "Use a photo", systemImage: "photo.on.rectangle") }
            }
            if w.kind == "photo" {
                Section { LabeledSlider("Blur", $w.blur, 0...30); LabeledSlider("Fade", $w.fade, 0...0.9) }
            } else if w.kind != "plain" { Section { LabeledSlider("Strength", $w.strength, 0...1) } }
            if clear == nil && w.kind != "photo" && w.kind != "plain" { Section { Toggle("Behind lists and settings too", isOn: Binding(get: { Style.shared.look.spread }, set: { Style.shared.look.spread = $0 })) } }
            if let clear { Section { Button("Use the same wallpaper as other chats") { clear(); dismiss() } } }
        }.listRowBackground(Theme.theirs) }.themed()
        .safeAreaInset(edge: .top, spacing: 0) { VStack(spacing: 0) { LookPreview(wallpaper: w); Divider() } }
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline).tint(Theme.accent)
        .onChange(of: picked) { p in
            guard let p else { return }
            Task {
                if let d = try? await p.loadTransferable(type: Data.self), let n = await Style.shared.add(photo: d) { w.photo = n; w.kind = "photo" } else { app.toast = "That photo couldn't be loaded." }
                picked = nil
            }
        }
        .onDisappear { Style.shared.prune() }
    }

    private func tile(_ x: Wallpaper, _ n: String, on: Bool) -> some View {
        VStack(spacing: 5) {
            WallpaperView(w: x).frame(height: 82).clipShape(RoundedRectangle(cornerRadius: 12)).overlay(RoundedRectangle(cornerRadius: 12).stroke(on ? Theme.accent : Theme.chip, lineWidth: on ? 2.5 : 1))
            Text(n).font(.caption.weight(on ? .semibold : .regular))
        }.accessibilityElement(children: .ignore).accessibilityLabel(n).accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}

struct LabeledSlider: View {
    let title: String
    @Binding var v: Double
    let range: ClosedRange<Double>
    init(_ t: String, _ v: Binding<Double>, _ r: ClosedRange<Double>) { title = t; _v = v; range = r }
    var body: some View { HStack(spacing: 14) { Text(title).frame(width: 92, alignment: .leading); Slider(value: $v, in: range).accessibilityLabel(title) } }
}

struct BubblesView: View {
    @ObservedObject private var style = Style.shared
    var body: some View {
        LookPage(title: "Bubbles") {
            Section("Text") {
                Picker("Clock", selection: $style.prefs.clock) { Text("Same as iPhone").tag("auto"); Text("12-hour").tag("12"); Text("24-hour").tag("24") }
                Toggle("Show lone emoji large", isOn: $style.look.bigEmoji)
            }
            Section("Shape") {
                Picker("Shape", selection: $style.look.shape) { Text("Joined").tag("joined"); Text("Separate").tag("round"); Text("With a tail").tag("tail"); Text("Angled").tag("cut") }
                LabeledSlider("Roundness", $style.look.corner, 0...24)
                LabeledSlider("Spacing", $style.look.gap, 1...10)
                LabeledSlider("Width", Binding(get: { 126 - style.look.margin }, set: { style.look.margin = 126 - $0 }), 16...110)
                Toggle("Outline", isOn: $style.look.outline)
                Toggle("Soft gradient", isOn: $style.look.shade)
                Toggle("Shadow", isOn: $style.look.shadow)
            }
            Section("Layout") {
                Toggle("Keep all messages on the left", isOn: $style.look.oneSide)
                Toggle("Show photos beside group messages", isOn: $style.look.groupAvatars)
                Picker("Profile photo shape", selection: $style.look.avatars) { Text("Circle").tag("circle"); Text("Rounded").tag("rounded"); Text("Square").tag("square") }
                Picker("Profile photo color", selection: $style.look.tone) { Text("Normal").tag(""); Text("Old photo").tag("sepia"); Text("Black and white").tag("gray") }
            }
        }
    }
}

struct IconsView: View {
    @EnvironmentObject var app: AppModel
    @State private var now = UIApplication.shared.alternateIconName
    static let icons: [(name: String?, title: String, back: UInt32, far: UInt32, near: UInt32)] = [
        (nil, "Relay", 0x0E5C45, 0x5CCBA3, 0xF6F3EA), ("IconNight", "Night", 0x000000, 0x3D4AA8, 0xDDE1FA), ("IconPaper", "Paper", 0xF5EEDD, 0xD9B877, 0x4F3C1B),
        ("IconBlue", "Blue", 0x0A5FCB, 0x7DB8FF, 0xFFFFFF), ("IconRose", "Rose", 0xF9D7E1, 0xE57A9F, 0x7A1F41), ("IconSunset", "Sunset", 0xC2501D, 0xFFB98A, 0xFFF3E8),
        ("IconGrape", "Grape", 0x3D2A78, 0x9E82EE, 0xF1EDFA), ("IconInk", "Ink", 0xF4F4F4, 0xA8A8A8, 0x151515),
    ]
    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92))], spacing: 22) {
                ForEach(Self.icons, id: \.title) { i in
                    Button { set(i.name) } label: {
                        VStack(spacing: 7) {
                            Glyph(back: i.back, far: i.far, near: i.near).clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous).stroke(now == i.name ? Theme.accent : Theme.chip, lineWidth: now == i.name ? 3 : 1))
                            Text(i.title).font(.footnote.weight(now == i.name ? .semibold : .regular))
                        }
                    }.buttonStyle(.plain).accessibilityAddTraits(now == i.name ? .isSelected : [])
                }
            }.padding(24)
        }.background(Backdrop(Theme.canvas)).navigationTitle("App icon").navigationBarTitleDisplayMode(.inline)
    }
    private func set(_ n: String?) {
        UIApplication.shared.setAlternateIconName(n) { e in DispatchQueue.main.async { if let e { app.toast = e.localizedDescription } else { now = n } } }
    }
}

// MARK: behaviour

enum Swipe {
    static let all: [(id: String, title: String)] = [("read", "Read or unread"), ("pin", "Pin"), ("archive", "Archive"), ("mute", "Mute"), ("delete", "Delete")]
}

struct ListSettings: View {
    @ObservedObject private var style = Style.shared
    @State private var naming = false
    @State private var name = ""
    var body: some View {
        Form { Group {
            Section("Layout") {
                LabeledSlider("Photo size", $style.look.listAvatar, 32...64)
                Picker("Message preview", selection: $style.look.listLines) { Text("None").tag(0); Text("1 line").tag(1); Text("2 lines").tag(2) }
                Picker("Chats as", selection: $style.look.cards) { Text("List").tag(false); Text("Cards").tag(true) }.pickerStyle(.segmented)
                if !style.look.cards { Toggle("Lines between chats", isOn: $style.look.dividers) }
                Toggle("Always show search", isOn: $style.prefs.searchBar)
                Toggle("Extra large page titles", isOn: $style.look.bigTitles)
                Toggle("Show Archived at the top", isOn: $style.prefs.archivedRow)
            }
            Section {
                ForEach(["Unread", "Groups", "People"], id: \.self) { f in
                    Toggle(f, isOn: Binding(get: { style.prefs.filters.contains(f) }, set: { on in style.prefs.filters = ["All", "Unread", "Groups", "People"].filter { $0 == f ? on : style.prefs.filters.contains($0) } }))
                }
            } header: { Text("Filters").font(.footnote) }
            Section {
                ForEach($style.prefs.folders) { $f in NavigationLink { FolderView(folder: $f) } label: { LabeledContent(f.name, value: "\(f.chats.count)") } }
                    .onDelete { style.prefs.folders.remove(atOffsets: $0) }.onMove { style.prefs.folders.move(fromOffsets: $0, toOffset: $1) }
                Button("New list") { name = ""; naming = true }
            } header: { HStack { Text("Your lists"); Spacer(); if style.prefs.folders.count > 1 { EditButton().font(.footnote) } } } footer: { Text("Make lists like Family or Work. You can also hold a chat to add it to one.").font(.footnote) }
            Section("Swipes") {
                swipe("Swipe right", $style.prefs.swipeRight)
                swipe("Swipe left", $style.prefs.swipeLeft)
            }
        }.listRowBackground(Theme.theirs) }.themed()
        .navigationTitle("Chat list").navigationBarTitleDisplayMode(.inline).tint(Theme.accent)
        .alert("New list", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Create") { let n = name.trimmingCharacters(in: .whitespaces); if !n.isEmpty { style.prefs.folders.append(Folder(name: String(n.prefix(24)))) } }
            Button("Cancel", role: .cancel) {}
        }
    }
    @ViewBuilder private func swipe(_ t: String, _ b: Binding<[String]>) -> some View {
        ForEach(0..<2, id: \.self) { i in
            Picker(i == 0 ? t : "Second button", selection: Binding(get: { b.wrappedValue.indices.contains(i) ? b.wrappedValue[i] : "" }, set: { v in
                var l = (0..<2).map { b.wrappedValue.indices.contains($0) ? b.wrappedValue[$0] : "" }
                l[i] = v
                if l[1 - i] == v { l[1 - i] = "" }
                b.wrappedValue = l.filter { !$0.isEmpty }
            })) { Text("Nothing").tag(""); ForEach(Swipe.all, id: \.id) { Text($0.title).tag($0.id) } }
        }
    }
}

struct FolderView: View {
    @Binding var folder: Folder
    @EnvironmentObject var app: AppModel
    @State private var adding = false
    @State private var picked: [String] = []
    var body: some View {
        Form { Group {
            TextField("Name", text: $folder.name)
            Section("Chats") {
                Button("Add or remove chats") { picked = folder.chats; adding = true }
                ForEach(folder.chats, id: \.self) { j in HStack { Avatar(jid: j, size: 34); Text(app.title(j)) } }.onDelete { folder.chats.remove(atOffsets: $0) }
            }
        }.listRowBackground(Theme.theirs) }.themed()
        .navigationTitle(folder.name).navigationBarTitleDisplayMode(.inline).tint(Theme.accent)
        .sheet(isPresented: $adding) {
            NavigationStack {
                PeoplePicker(picked: $picked, chats: true).navigationTitle(folder.name).navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { adding = false } }; ToolbarItem(placement: .confirmationAction) { Button("Done") { folder.chats = picked; adding = false } } }
            }.environmentObject(app)
        }
    }
}

struct ChattingSettings: View {
    @ObservedObject private var style = Style.shared
    @State private var slot: Slot?
    struct Slot: Identifiable { var id: Int }
    var body: some View {
        Form { Group {
            Section {
                HStack { ForEach(style.prefs.quick.indices, id: \.self) { i in Button { slot = Slot(id: i) } label: { Text(style.prefs.quick[i]).font(.system(size: 30)).frame(maxWidth: .infinity) }.buttonStyle(.plain).accessibilityHint("Change this reaction") } }
            } header: { Text("Quick reactions").font(.footnote) } footer: { Text("Tap one to change it.").font(.footnote) }
            Section("Gestures") {
                Picker("Double-tap a message", selection: Binding(get: { ["", "reply"].contains(style.prefs.doubleTap) ? style.prefs.doubleTap : "emoji" }, set: { style.prefs.doubleTap = $0 == "emoji" ? "❤️" : $0 })) {
                    Text("React").tag("emoji"); Text("Reply").tag("reply"); Text("Nothing").tag("")
                }
                if !["", "reply"].contains(style.prefs.doubleTap) { Button { slot = Slot(id: -1) } label: { LabeledContent("Double-tap reaction") { Text(style.prefs.doubleTap).font(.title2) } }.foregroundStyle(Color.primary) }
                Toggle("Swipe right to reply", isOn: $style.prefs.swipeReply)
                Toggle("Vibration", isOn: $style.prefs.haptics)
            }
            Section("Message box") {
                Toggle("Return key sends", isOn: $style.prefs.returnSends)
                Toggle("Sticker button", isOn: $style.prefs.stickerButton)
                Toggle("Camera button", isOn: $style.prefs.cameraButton)
            }
            Section { NavigationLink { SnippetsView() } label: { LabeledContent("Quick replies", value: "\(style.prefs.snippets.count)") } } footer: { Text("Type / in a chat to use one.").font(.footnote) }
            Section {
                Picker("Photos and videos you send", selection: $style.prefs.photos) { Text("Smaller").tag("small"); Text("Good").tag("good"); Text("Best").tag("best") }
                Picker("Load photos by themselves", selection: $style.prefs.loading) { Text("Always").tag("always"); Text("On Wi-Fi").tag("wifi"); Text("When tapped").tag("tap") }
            } header: { Text("Quality and data").font(.footnote) } footer: { Text("Best sends photos up to 4096 pixels and video in 1080p.").font(.footnote) }
            Section("Calls") { Toggle("Show the call button in chats", isOn: $style.prefs.callButton) }
        }.listRowBackground(Theme.theirs) }.themed()
        .navigationTitle("Chatting").navigationBarTitleDisplayMode(.inline).tint(Theme.accent)
        .sheet(item: $slot) { s in EmojiPicker(title: "Choose") { e in if s.id < 0 { style.prefs.doubleTap = e } else { style.prefs.quick[s.id] = e } } }
    }
}

struct SnippetsView: View {
    @ObservedObject private var style = Style.shared
    var body: some View {
        Form { Group {
            ForEach($style.prefs.snippets) { $s in
                VStack(alignment: .leading, spacing: 6) { HStack(spacing: 2) { Text("/").foregroundStyle(Theme.accent); TextField("name", text: $s.key).textInputAutocapitalization(.never).autocorrectionDisabled().font(.body.weight(.semibold)) }; TextField("Text to insert", text: $s.text, axis: .vertical) }
            }.onDelete { style.prefs.snippets.remove(atOffsets: $0) }
            Button("New quick reply") { style.prefs.snippets.append(Snippet(key: "", text: "")) }
        }.listRowBackground(Theme.theirs) }.themed().navigationTitle("Quick replies").navigationBarTitleDisplayMode(.inline).tint(Theme.accent)
            .onDisappear { style.prefs.snippets.removeAll { $0.text.isEmpty } }
    }
}

struct PrivacySettings: View {
    @ObservedObject private var style = Style.shared
    @AppStorage("lock") private var lock = Unlock.byDefault
    @EnvironmentObject var app: AppModel
    var body: some View {
        Form { Group {
            Section { Toggle("Require Face ID", isOn: Binding(get: { lock }, set: { on in Task { if on { lock = true } else if await Unlock.ask("Turn off the lock") { lock = false } } })) } footer: { Text("Asks when you open Relay and before showing a hidden message.").font(.footnote) }
            SafetySettings()
            Section { Toggle("Warn me about strangers", isOn: $style.prefs.strangers) } footer: { Text("Shows what's known about someone new before you answer.").font(.footnote) }
            Section {
                Toggle("Send read receipts", isOn: Binding(get: { !style.prefs.hideRead }, set: { style.prefs.hideRead = !$0 }))
                Toggle("Show when I'm typing", isOn: Binding(get: { !style.prefs.hideTyping }, set: { style.prefs.hideTyping = !$0 }))
                Toggle("Show when I'm online", isOn: Binding(get: { !style.prefs.hideOnline }, set: { style.prefs.hideOnline = !$0; app.signal("online", "", on: $0) }))
            } footer: { Text("These apply to what you do in Relay. While you appear offline, WhatsApp may not show you when others are online.").font(.footnote) }
            WhatsAppPrivacy()
        }.listRowBackground(Theme.theirs) }.themed().navigationTitle("Privacy").navigationBarTitleDisplayMode(.inline).tint(Theme.accent)
    }
}
