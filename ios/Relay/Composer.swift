import AVFoundation
import ContactsUI
import CoreLocation
import MapKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Something picked to send, waiting for a caption.
struct Draft: Identifiable {
    let id = UUID()
    var kind: String
    var url: URL
    var name: String
    var mime: String
    var size = CGSize.zero
    var seconds = 0
    var thumb: UIImage?
}

extension Draft {
    var media: Media {
        Media(mime: mime, size: (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init), w: Int(size.width), h: Int(size.height), duration: seconds, file: name, thumb: thumb?.preparingThumbnail(of: CGSize(width: 80, height: 80 * max(size.height, 1) / max(size.width, 1)))?.jpegData(compressionQuality: 0.5), gif: kind == "gif" ? true : nil)
    }
    /// What kind of message it makes: GIFs are videos that play by themselves.
    var shown: String { kind == "gif" ? "video" : kind }
}

struct Composer: View {
    @ObservedObject var chat: ChatModel
    @Binding var focus: Bool
    @EnvironmentObject var app: AppModel
    @StateObject private var rec = Recorder()
    @State private var text = ""
    @State private var picked: [String: String] = [:] // name typed -> person
    @State private var recording: URL?
    @State private var lastTyping = Date.distantPast
    @State private var preview: LinkInfo?
    @State private var previewURL: String?
    @State private var noPreview: Set<String> = []
    @State private var drafts: [Draft] = []
    @State private var sheet: Sheet?
    @State private var photos: [PhotosPickerItem] = []
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var busy = false
    @State private var before = 0
    @State private var timing: Timing?
    @State private var voiceOnce = false
    @State private var toAll = false
    struct Timing: Identifiable { let id = UUID(); var go: (Date) -> Void }

    enum Sheet: String, Identifiable { case camera, poll, place, contact, stickers, event, gifs, trip, scan; var id: String { rawValue } }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            if !snippets.isEmpty { snippetList } else if !suggestions.isEmpty || offersAll { mentionList }
            if let m = chat.editing { strip("Editing message", m) { chat.editing = nil; text = "" } } else if let m = chat.reply { strip(app.name(m.sender), m) { chat.reply = nil } }
            if let p = preview, chat.editing == nil { linkStrip(p) }
            if rec.active { recordBar } else { inputBar }
        }
        .background(Theme.bar.ignoresSafeArea(edges: .bottom))
        .onAppear { text = Drafts.get(chat.jid) ?? ""; if app.speakIn == chat.jid { app.speakIn = nil; record() } }
        .onDisappear { if rec.active { _ = rec.finish() }; if chat.editing == nil { Drafts.set(chat.jid, trimmed.isEmpty ? nil : text) } }
        .onChange(of: chat.editing) { m in if let m { text = app.readable(m.body, m.mentions); for j in m.mentions ?? [] { picked[bareName(j)] = j }; focus = true } }
        .onChange(of: chat.reply) { if $0 != nil { focus = true } }
        .onChange(of: text) { typed($0) }
        .photosPicker(isPresented: $showPhotos, selection: $photos, maxSelectionCount: 30, matching: .any(of: [.images, .videos]), preferredItemEncoding: .compatible)
        .onChange(of: photos) { p in if !p.isEmpty { photos = []; load(p) } }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { if case .success(let u) = $0 { add(files: u) } }
        .sheet(item: $sheet) { which in
            Group {
                switch which {
                case .camera: Camera { add(camera: $0) }.ignoresSafeArea()
                case .poll: PollMaker { p in send(SendRequest(chat: chat.jid, poll: p), kind: "poll") { $0.poll = p } }
                case .event: EventMaker { e in send(SendRequest(chat: chat.jid, event: e), kind: "event") { $0.event = e } }
                case .place: PlacePicker { l in send(SendRequest(chat: chat.jid, location: l), kind: "location") { $0.location = l } }
                case .contact: ContactPicker { c in send(SendRequest(chat: chat.jid, contact: c), kind: "contact") { $0.contacts = [c] } }.ignoresSafeArea()
                case .gifs: GifPicker { u, g in
                    var q = SendRequest(chat: chat.jid, kind: "gif", name: "gif.mp4", mime: "video/mp4")
                    q.quote = chat.reply.map { Ref(chat: $0.chat, id: $0.id) }
                    send(q, kind: "video", file: u) { $0.media = Media(mime: "video/mp4", w: g.w, h: g.h, gif: true) }
                }
                case .trip: ArrivalMaker(chat: chat.jid)
                case .scan: DocScanner { if let u = $0 { add(files: [u]) } }.ignoresSafeArea()
                case .stickers: Stickers(chat: chat.jid) { s in
                    let q = SendRequest(chat: chat.jid, forward: Ref(chat: s.chat, id: s.id), plain: true)
                    app.files.copy(s, to: chat.jid, id: q.id)
                    send(q, kind: "sticker") { $0.media = s.media }
                } make: { add(sticker: $0) }
                }
            }.environmentObject(app).tint(Theme.accent)
        }
        .fullScreenCover(isPresented: Binding(get: { !drafts.isEmpty }, set: { if !$0 { drafts = [] } })) {
            DraftView(drafts: drafts, title: app.title(chat.jid)) { list, caption in sendDrafts(list, caption) } more: { sendDrafts($0, $1, once: $2, at: $3) }.environmentObject(app)
        }
        .sheet(item: $timing) { t in TimePicker(title: "Send later", button: "Schedule", done: t.go) }
    }

    // MARK: bars

    private var hint: String { chat.jid.isThread ? "Reply" : "Message" }
    private var faces: Bool { Style.shared.prefs.stickerButton && !chat.jid.isThread }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 4) {
            if chat.jid.isThread { Color.clear.frame(width: 4, height: 1) } else { Menu {
                ControlGroup {
                    Button { showPhotos = true } label: { Label("Photos", systemImage: "photo.on.rectangle") }
                    Button { sheet = .camera } label: { Label("Camera", systemImage: "camera") }
                    Button { showFiles = true } label: { Label("File", systemImage: "doc") }
                }
                Button { sheet = .place } label: { Label("Location", systemImage: "mappin.and.ellipse") }
                Button { sheet = .poll } label: { Label("Poll", systemImage: "chart.bar.xaxis") }
                Button { sheet = .gifs } label: { Label("GIF", systemImage: "sparkles.rectangle.stack") }
                Menu {
                    Button { sheet = .contact } label: { Label("Contact", systemImage: "person.crop.circle") }
                    Button { sheet = .event } label: { Label("Event", systemImage: "calendar") }
                    if DocScanner.works { Button { sheet = .scan } label: { Label("Scan a document", systemImage: "doc.viewfinder") } }
                    if !Style.shared.prefs.stickerButton { Button { sheet = .stickers } label: { Label("Sticker", systemImage: "face.smiling") } }
                    Button { sheet = .trip } label: { Label("Tell them when I arrive", systemImage: "location.circle") }
                } label: { Label("More", systemImage: "ellipsis.circle") }
            } label: { Image(systemName: "plus").font(.title3.weight(.medium)).frame(width: 40, height: 38) }
                .accessibilityLabel("Attach").disabled(chat.editing != nil) }
            HStack(alignment: .bottom, spacing: 0) {
                MessageField(text: $text, focused: $focus, hint: hint, trailing: faces ? 2 : 13, onPaste: chat.jid.isThread || chat.editing != nil ? nil : { add(pasted: $0) })
                    .overlay(alignment: .topLeading) { if text.isEmpty { Text(hint).font(Font(Theme.field)).foregroundStyle(Theme.faint).lineLimit(1).padding(.leading, 13).padding(.top, 8).allowsHitTesting(false).accessibilityHidden(true) } }
                if faces { Button { sheet = .stickers } label: { Image(systemName: "face.smiling").font(.title3).frame(width: 38, height: 38) }.foregroundStyle(Theme.faint).accessibilityLabel("Stickers") }
            }
            .background(Theme.theirs, in: Pill(look: Style.shared.look, most: 19)).overlay(Pill(look: Style.shared.look, most: 19).stroke(Theme.chip))
            if busy { ProgressView().frame(width: 40, height: 38) } else if trimmed.isEmpty && chat.editing == nil && !chat.jid.isThread {
                if Style.shared.prefs.cameraButton { Button { sheet = .camera } label: { Image(systemName: "camera").font(.title3).frame(width: 38, height: 38) }.accessibilityLabel("Camera") }
                Button { record() } label: { Image(systemName: "mic").font(.title3).frame(width: 38, height: 38) }.accessibilityLabel("Record voice message")
            } else {
                let face = Image(systemName: chat.editing == nil ? "arrow.up" : "checkmark").font(.headline).foregroundStyle(Theme.onAccent).frame(width: 34, height: 34).background(Theme.accent, in: Circle())
                Group {
                    if chat.editing != nil || chat.jid.isThread { Button { submit() } label: { face } } else {
                        Menu { Button { timing = Timing { submit(at: $0) } } label: { Label("Send later", systemImage: "clock") } } label: { face } primaryAction: { submit() }.accessibilityHint("Hold to send later")
                    }
                }
                .padding(.horizontal, 4).padding(.bottom, 2).disabled(trimmed.isEmpty).accessibilityLabel("Send")
                .background { Button("") { submit() }.keyboardShortcut(.return, modifiers: .command).opacity(0).accessibilityHidden(true) }
            }
        }
        .tint(Theme.accent).padding(.horizontal, 6).padding(.vertical, 6)
    }

    private var recordBar: some View {
        HStack(spacing: 12) {
            Button { _ = rec.finish(); if let r = recording { try? FileManager.default.removeItem(at: r) } } label: { Image(systemName: "trash").font(.title3).frame(width: 44, height: 40) }.tint(.red).accessibilityLabel("Discard recording")
            Circle().fill(.red).frame(width: 9, height: 9)
            Text(Clock.length(rec.seconds)).monospacedDigit()
            Wave(bars: Array(repeating: 4, count: max(0, 40 - rec.levels.count)) + rec.levels, progress: 0).frame(height: 28)
            Button { voiceOnce.toggle(); Haptic.pick() } label: { Image(systemName: voiceOnce ? "1.circle.fill" : "1.circle").font(.title3).foregroundStyle(voiceOnce ? Theme.accent : Theme.faint).frame(width: 36, height: 40) }.accessibilityLabel("Can be played once").accessibilityAddTraits(voiceOnce ? .isSelected : [])
            Button { sendVoice() } label: { Image(systemName: "arrow.up").font(.headline).foregroundStyle(Theme.onAccent).frame(width: 40, height: 40).background(Theme.accent, in: Circle()) }.accessibilityLabel("Send voice message")
        }.padding(.horizontal, 8).padding(.vertical, 5)
    }

    private func strip(_ title: String, _ m: Message, close: @escaping () -> Void) -> some View {
        HStack {
            RoundedRectangle(cornerRadius: 1.5).fill(Theme.accent).frame(width: 3)
            VStack(alignment: .leading) { Text(title).font(.footnote.weight(.semibold)).foregroundStyle(Theme.accent); Text(app.summary(m)).font(.footnote).foregroundStyle(Theme.faint).lineLimit(1) }
            Spacer()
            Button(action: close) { Image(systemName: "xmark").font(.footnote.weight(.bold)).foregroundStyle(Theme.faint).frame(width: 40, height: 40) }.accessibilityLabel("Cancel")
        }.fixedSize(horizontal: false, vertical: true).padding(.leading, 14).padding(.top, 6)
    }

    private func linkStrip(_ p: LinkInfo) -> some View {
        HStack(spacing: 10) {
            if let d = p.thumb, let i = UIImage(data: d) { Image(uiImage: i).resizable().scaledToFill().frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 6)) }
            VStack(alignment: .leading) { Text(p.title ?? "").font(.footnote.weight(.semibold)).lineLimit(1); Text(p.desc ?? p.url).font(.caption).foregroundStyle(Theme.faint).lineLimit(1) }
            Spacer()
            Button { noPreview.insert(p.url); preview = nil } label: { Image(systemName: "xmark").font(.footnote.weight(.bold)).foregroundStyle(Theme.faint).frame(width: 40, height: 40) }.accessibilityLabel("Remove preview")
        }.padding(.leading, 14).padding(.top, 6)
    }

    // MARK: mentions

    private func bareName(_ j: String) -> String { let n = app.name(j); return n.hasPrefix("~") ? String(n.dropFirst()) : n }

    private var members: [Member] { chat.isGroup ? chat.members : [] }

    /// "@all" reaches everyone in the group.
    private var offersAll: Bool {
        guard chat.isGroup, !chat.jid.isThread, chat.editing == nil, let at = text.lastIndex(of: "@"), at == text.startIndex || text[text.index(before: at)].isWhitespace else { return false }
        let q = text[text.index(after: at)...].lowercased()
        return q != "all" && "all".hasPrefix(q)
    }

    private var snippets: [Snippet] {
        guard text.hasPrefix("/"), !text.contains("\n"), chat.editing == nil else { return [] }
        let q = text.dropFirst().lowercased()
        return Array(Style.shared.prefs.snippets.filter { q.isEmpty || $0.key.lowercased().hasPrefix(q) }.prefix(5))
    }

    private var snippetList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(snippets) { s in
                Button { text = s.text } label: { HStack(spacing: 10) { Text("/" + s.key).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.accent); Text(s.text).font(.subheadline).foregroundStyle(Theme.faint).lineLimit(1); Spacer() }.padding(.horizontal, 14).padding(.vertical, 8).contentShape(Rectangle()) }.buttonStyle(.press)
            }
        }.padding(.top, 4)
    }

    private var suggestions: [Member] {
        guard !members.isEmpty, let at = text.lastIndex(of: "@"), at == text.startIndex || text[text.index(before: at)].isWhitespace else { return [] }
        let q = text[text.index(after: at)...]
        guard q.count < 20, !q.contains("\n"), !picked.keys.contains(where: { q.hasPrefix($0) }) else { return [] }
        return Array(members.filter { $0.jid != app.me && (q.isEmpty || bareName($0.jid).localizedCaseInsensitiveContains(q)) }.prefix(5))
    }

    private var mentionList: some View {
        VStack(alignment: .leading, spacing: 0) {
            if offersAll {
                Button { guard let at = text.lastIndex(of: "@") else { return }; text = String(text[..<at]) + "@all "; toAll = true } label: { HStack { Image(systemName: "person.3.fill").font(.footnote).foregroundStyle(Theme.accent).frame(width: 30, height: 30).background(Theme.accent.opacity(0.14), in: Circle()); Text("all"); Text("Everyone in this group").font(.footnote).foregroundStyle(Theme.faint); Spacer() }.padding(.horizontal, 14).padding(.vertical, 6).contentShape(Rectangle()) }.buttonStyle(.press)
            }
            ForEach(suggestions) { m in
                Button {
                    guard let at = text.lastIndex(of: "@") else { return }
                    let n = bareName(m.jid)
                    picked[n] = m.jid
                    text = String(text[..<at]) + "@" + n + " "
                } label: { HStack { Avatar(jid: m.jid, size: 30); Text(app.name(m.jid)); Spacer() }.padding(.horizontal, 14).padding(.vertical, 6).contentShape(Rectangle()) }.buttonStyle(.line)
            }
        }.padding(.top, 4)
    }

    private func typed(_ t: String) {
        // The return key adds a line break to a growing field, so catch that one.
        if Style.shared.prefs.returnSends, t.count == before + 1, t.hasSuffix("\n") { before = 0; text = String(t.dropLast()); submit(); return }
        before = t.count
        if !t.isEmpty, chat.editing == nil, Date().timeIntervalSince(lastTyping) > 8 { lastTyping = Date(); app.signal("typing", chat.jid) }
        if t.contains("@"), members.isEmpty, chat.isGroup { chat.loadMembers() }
        let url = t.split(whereSeparator: \.isWhitespace).first { $0.hasPrefix("https://") || $0.hasPrefix("http://") }.map(String.init)
        guard url != previewURL else { return }
        previewURL = url
        preview = nil
        guard let url, !noPreview.contains(url), let api = app.api else { return }
        Task {
            try? await Task.sleep(nanoseconds: 500_000_000) // until the address is finished
            guard previewURL == url, let l: LinkInfo = try? await api.get("preview", ["url": url]), previewURL == url, !noPreview.contains(url) else { return }
            preview = l
        }
    }

    // MARK: sending

    private func submit(at: Date? = nil) {
        var body = trimmed, people: [String] = []
        guard !body.isEmpty else { return }
        for (n, j) in picked.sorted(by: { $0.key.count > $1.key.count }) where body.contains("@" + n) {
            body = body.replacingOccurrences(of: "@" + n, with: "@" + j.prefix { $0 != "@" })
            people.append(j)
        }
        if let m = chat.editing {
            chat.editing = nil
            text = ""
            guard body != m.body else { return }
            app.run { try await $0.act("edit", ["chat": .s(m.chat), "id": .s(m.id), "text": .s(body), "mentions": .a(people)]) }
            return
        }
        var q = SendRequest(chat: chat.jid, text: body)
        if !people.isEmpty { q.mentions = people }
        if toAll, body.range(of: "@all\\b", options: .regularExpression) != nil { q.everyone = true }
        toAll = false
        let l = preview
        q.link = l?.url
        text = ""; picked = [:]; preview = nil; previewURL = nil; lastTyping = .distantPast
        Drafts.set(chat.jid, nil)
        if let at {
            q.at = Int64(at.timeIntervalSince1970 * 1000)
            if let r = chat.reply { q.quote = Ref(chat: r.chat, id: r.id); chat.reply = nil }
            app.schedule(q) { if text.isEmpty { text = body } } // don't lose what was typed
            return
        }
        send(q, kind: "text") { $0.link = l }
    }

    private func send(_ q: SendRequest, kind: String, file: URL? = nil, _ fill: (inout Message) -> Void = { _ in }) {
        var q = q, m = Message(id: q.id, chat: q.chat, sender: app.me, ts: 0, kind: kind, status: Status.pending, seq: 0)
        if let r = chat.reply {
            q.quote = Ref(chat: r.chat, id: r.id)
            m.quote = Quote(id: r.id, sender: r.sender, kind: r.kind, text: app.summary(r))
            chat.reply = nil
        }
        fill(&m)
        app.send(q, preview: m, file: file)
    }

    private func sendDrafts(_ list: [Draft], _ caption: String, once: Bool = false, at: Date? = nil) {
        drafts = []
        for (i, d) in list.enumerated() {
            var q = SendRequest(chat: chat.jid)
            if i == 0 && !caption.isEmpty { q.text = caption }
            q.kind = d.kind; q.name = d.name; q.mime = d.mime
            if once { q.once = true }
            if let at { q.at = Int64(at.timeIntervalSince1970 * 1000) + Int64(i) }
            send(q, kind: d.shown, file: d.url) { $0.media = d.media }
        }
    }

    private func record() {
        let u = app.files.newOutgoing("m4a")
        recording = u
        Task { if let e = await rec.start(to: u) { app.toast = e } else { app.signal("typing", chat.jid, audio: true) } }
    }

    private func sendVoice() {
        let wave = rec.levels
        guard let u = recording, let s = rec.finish() else { return }
        app.signal("typing", chat.jid, on: false)
        var q = SendRequest(chat: chat.jid, kind: "voice", mime: "audio/mp4")
        if voiceOnce { q.once = true; voiceOnce = false }
        send(q, kind: "voice", file: u) { $0.media = Media(mime: "audio/mp4", duration: s, wave: Data(wave)) }
    }

    // MARK: picking

    private func load(_ items: [PhotosPickerItem]) {
        busy = true
        Task {
            let out = await Prepare.items(items, app.files)
            busy = false
            if out.count < items.count { app.toast = "Some items couldn't be loaded." }
            drafts = out
        }
    }

    private func add(camera c: Camera.Result) {
        sheet = nil
        busy = true
        Task {
            try? await Task.sleep(nanoseconds: 500_000_000) // let the camera close before the next screen opens
            switch c {
            case .photo(let i): if let b = i.jpegData(compressionQuality: 0.95), let d = await Prepare.photo(b, app.files) { drafts = [d] }
            case .video(let u): if let d = await Prepare.video(u, app.files) { drafts = [d] }
            }
            busy = false
        }
    }

    private func add(sticker b: Data) {
        guard let i = UIImage(data: b)?.preparingThumbnail(of: CGSize(width: 512, height: 512)), let png = i.pngData() else { return }
        let u = app.files.newOutgoing("png")
        guard (try? png.write(to: u)) != nil else { return }
        send(SendRequest(chat: chat.jid, kind: "sticker", mime: "image/png"), kind: "sticker", file: u) { $0.media = Media(mime: "image/png", w: 512, h: 512) }
    }

    private func add(pasted l: [NSItemProvider]) {
        busy = true
        Task {
            let out = await Prepare.pasted(l, app.files)
            busy = false
            if out.count < l.count { app.toast = out.isEmpty ? "That couldn't be pasted." : "Some items couldn't be pasted." }
            drafts = out
        }
    }

    private func add(files: [URL]) {
        var out: [Draft] = []
        for f in files {
            let scoped = f.startAccessingSecurityScopedResource()
            defer { if scoped { f.stopAccessingSecurityScopedResource() } }
            let u = app.files.newOutgoing(f.pathExtension.isEmpty ? "bin" : f.pathExtension)
            guard (try? FileManager.default.copyItem(at: f, to: u)) != nil else { app.toast = "Couldn't read \(f.lastPathComponent)."; continue }
            let t = UTType(filenameExtension: f.pathExtension)
            out.append(Draft(kind: t?.conforms(to: .audio) ?? false ? "audio" : "document", url: u, name: f.lastPathComponent, mime: t?.preferredMIMEType ?? "application/octet-stream"))
        }
        drafts = out
    }
}

struct Movie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { r in
            let u = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + r.file.pathExtension)
            try FileManager.default.copyItem(at: r.file, to: u)
            return Movie(url: u)
        }
    }
}

/// Shrinks photos and videos on the phone, so uploads are quick.
enum Prepare {
    static func items(_ items: [PhotosPickerItem], _ files: Files) async -> [Draft] {
        var out: [Draft] = []
        for i in items {
            if i.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                if let v = try? await i.loadTransferable(type: Movie.self), let d = await video(v.url, files) { out.append(d) }
            } else if let b = try? await i.loadTransferable(type: Data.self) {
                if let d = await gif(b, files) { out.append(d) } else if let d = await photo(b, files) { out.append(d) }
            }
        }
        return out
    }

    static func photo(_ b: Data, _ files: Files) async -> Draft? {
        let side = await MainActor.run { Style.shared.prefs.photoSide }
        return await Task.detached(priority: .userInitiated) {
            let u = files.newOutgoing("jpg")
            guard let s = CGImageSourceCreateWithData(b as CFData, nil),
                  let c = CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: side] as [CFString: Any] as CFDictionary) else { return nil }
            let i = UIImage(cgImage: c)
            guard let j = i.jpegData(compressionQuality: 0.82), (try? j.write(to: u)) != nil else { return nil } // also drops location data
            return Draft(kind: "image", url: u, name: "Photo.jpg", mime: "image/jpeg", size: i.size, thumb: i.preparingThumbnail(of: CGSize(width: 900, height: 900 * i.size.height / i.size.width)))
        }.value
    }

    static func video(_ from: URL, _ files: Files) async -> Draft? {
        defer { try? FileManager.default.removeItem(at: from) }
        let side = await MainActor.run { Style.shared.prefs.photoSide }
        let a = AVURLAsset(url: from), u = files.newOutgoing("mp4")
        guard let e = AVAssetExportSession(asset: a, presetName: side > 3000 ? AVAssetExportPreset1920x1080 : side < 2000 ? AVAssetExportPreset960x540 : AVAssetExportPreset1280x720) else { return nil }
        e.outputURL = u
        e.outputFileType = .mp4
        e.shouldOptimizeForNetworkUse = true
        e.metadataItemFilter = .forSharing()
        await e.export()
        guard e.status == .completed else { return nil }
        let g = AVAssetImageGenerator(asset: AVURLAsset(url: u))
        g.appliesPreferredTrackTransform = true
        g.maximumSize = CGSize(width: 900, height: 900)
        let i = try? await g.image(at: .zero).image, secs = (try? await a.load(.duration).seconds) ?? 1
        return Draft(kind: "video", url: u, name: "Video.mp4", mime: "video/mp4", size: i.map { CGSize(width: $0.width, height: $0.height) } ?? CGSize(width: 720, height: 1280), seconds: max(1, Int(secs.rounded())), thumb: i.map { UIImage(cgImage: $0) })
    }
}

struct DraftView: View {
    @State var drafts: [Draft]
    let title: String
    let send: ([Draft], String) -> Void
    var more: (([Draft], String, Bool, Date?) -> Void)?
    @State private var once = false
    @State private var timing = false
    @State private var marking: ChatView.Doc?
    @State private var caption = ""
    @State private var at = 0
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            TabView(selection: $at) {
                ForEach(Array(drafts.enumerated()), id: \.element.id) { i, d in
                    Group {
                        if d.kind == "gif" { Loop(url: d.url, fill: false).aspectRatio(d.size, contentMode: .fit) } else if let t = d.thumb { Image(uiImage: t).resizable().scaledToFit().overlay { if d.kind == "video" { Image(systemName: "play.circle.fill").font(.system(size: 54)).foregroundStyle(.white.opacity(0.9)) } } } else {
                            VStack(spacing: 12) { Image(systemName: d.kind == "audio" ? "waveform" : "doc.fill").font(.system(size: 60)).foregroundStyle(Theme.accent); Text(d.name).font(.headline).multilineTextAlignment(.center) }.padding()
                        }
                    }.tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: drafts.count > 1 ? .always : .never))
            .safeAreaInset(edge: .bottom) {
                HStack(alignment: .bottom) {
                    if more != nil, drafts.allSatisfy({ ["image", "video"].contains($0.kind) }) { Button { once.toggle(); Haptic.pick() } label: { Image(systemName: once ? "1.circle.fill" : "1.circle").font(.title2).foregroundStyle(once ? Theme.accent : Theme.faint).frame(width: 40, height: 42) }.accessibilityLabel("View once").accessibilityAddTraits(once ? .isSelected : []) }
                    TextField("Add a caption", text: $caption, axis: .vertical).lineLimit(1...5).padding(.horizontal, 14).padding(.vertical, 10).background(Theme.theirs, in: RoundedRectangle(cornerRadius: 20))
                    let words = caption.trimmingCharacters(in: .whitespacesAndNewlines), face = Image(systemName: "arrow.up").font(.headline).foregroundStyle(Theme.onAccent).frame(width: 42, height: 42).background(Theme.accent, in: Circle())
                    if let more { Menu { Button { timing = true } label: { Label("Send later", systemImage: "clock") } } label: { face } primaryAction: { more(drafts, words, once, nil) }.accessibilityLabel("Send").accessibilityHint("Hold to send later") } else { Button { send(drafts, words) } label: { face }.accessibilityLabel("Send") }
                }.padding(10).background(Theme.bar)
            }
            .fullScreenCover(item: $marking) { d in Markup(url: d.url) { Task { await redraw(d.url) } }.ignoresSafeArea() }
            .sheet(isPresented: $timing) { TimePicker(title: "Send later", button: "Schedule") { more?(drafts, caption.trimmingCharacters(in: .whitespacesAndNewlines), once, $0) } }
            .background(Theme.canvas).navigationTitle("To \(title)").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { for d in drafts { try? FileManager.default.removeItem(at: d.url) }; dismiss() } }
                if drafts.indices.contains(at), ["image", "video"].contains(drafts[at].kind) { ToolbarItem(placement: .primaryAction) { Button { marking = .init(url: drafts[at].url, title: drafts[at].name) } label: { Image(systemName: "pencil.tip.crop.circle") }.accessibilityLabel(drafts[at].kind == "video" ? "Trim" : "Draw, crop or add text") } }
                if drafts.count > 1 { ToolbarItem(placement: .primaryAction) { Button { let d = drafts.remove(at: at); at = min(at, drafts.count - 1); try? FileManager.default.removeItem(at: d.url) } label: { Image(systemName: "trash") }.accessibilityLabel("Remove this one") } }
            }
        }
    }
}

extension DraftView {
    /// Shows a photo or video as it is after editing.
    private func redraw(_ u: URL) async {
        guard let i = drafts.firstIndex(where: { $0.url == u }) else { return }
        if drafts[i].kind == "image" {
            guard let p = UIImage(contentsOfFile: u.path) else { return }
            drafts[i].size = p.size
            drafts[i].thumb = p.preparingThumbnail(of: CGSize(width: 900, height: 900 * p.size.height / max(p.size.width, 1)))
        } else {
            let a = AVURLAsset(url: u), g = AVAssetImageGenerator(asset: a)
            g.appliesPreferredTrackTransform = true
            if let c = try? await g.image(at: .zero).image { drafts[i].thumb = UIImage(cgImage: c) }
            if let s = try? await a.load(.duration).seconds { drafts[i].seconds = max(1, Int(s.rounded())) }
        }
    }
}

struct Camera: UIViewControllerRepresentable {
    enum Result { case photo(UIImage), video(URL) }
    let done: (Result) -> Void
    @Environment(\.dismiss) var dismiss
    func makeCoordinator() -> C { C(self) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let p = UIImagePickerController()
        if UIImagePickerController.isSourceTypeAvailable(.camera) { p.sourceType = .camera; p.mediaTypes = [UTType.image.identifier, UTType.movie.identifier] }
        p.videoQuality = .typeHigh
        p.delegate = context.coordinator
        return p
    }
    func updateUIViewController(_ c: UIImagePickerController, context: Context) {}
    final class C: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let p: Camera
        init(_ p: Camera) { self.p = p }
        func imagePickerControllerDidCancel(_ c: UIImagePickerController) { p.dismiss() }
        func imagePickerController(_ c: UIImagePickerController, didFinishPickingMediaWithInfo i: [UIImagePickerController.InfoKey: Any]) {
            if let u = i[.mediaURL] as? URL { p.done(.video(u)) } else if let x = i[.originalImage] as? UIImage { p.done(.photo(x)) }
        }
    }
}

struct ContactPicker: UIViewControllerRepresentable {
    let done: (ContactCard) -> Void
    func makeCoordinator() -> C { C(done) }
    func makeUIViewController(context: Context) -> CNContactPickerViewController {
        let p = CNContactPickerViewController()
        p.delegate = context.coordinator
        p.predicateForEnablingContact = NSPredicate(format: "phoneNumbers.@count > 0")
        return p
    }
    func updateUIViewController(_ c: CNContactPickerViewController, context: Context) {}
    final class C: NSObject, CNContactPickerDelegate {
        let done: (ContactCard) -> Void
        init(_ d: @escaping (ContactCard) -> Void) { done = d }
        func contactPicker(_ p: CNContactPickerViewController, didSelect c: CNContact) {
            let name = CNContactFormatter.string(from: c, style: .fullName) ?? "Contact"
            func esc(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: ";", with: "\\;").replacingOccurrences(of: ",", with: "\\,").replacingOccurrences(of: "\n", with: " ") }
            let tel = c.phoneNumbers.map { n -> String in
                let s = n.value.stringValue, d = s.filter(\.isNumber)
                return s.hasPrefix("+") ? "TEL;type=CELL;waid=\(d):\(s)" : "TEL;type=CELL:\(s)"
            }
            done(ContactCard(name: name, vcard: (["BEGIN:VCARD", "VERSION:3.0", "N:\(esc(c.familyName));\(esc(c.givenName));;;", "FN:\(esc(name))"] + tel + ["END:VCARD"]).joined(separator: "\n")))
        }
    }
}

struct PollMaker: View {
    let done: (Poll) -> Void
    @State private var name = ""
    @State private var options = ["", ""]
    @State private var multi = false
    @State private var hide = false
    @State private var ends = false
    @State private var open = false
    @State private var end = Date().addingTimeInterval(86400)
    @Environment(\.dismiss) var dismiss
    private var filled: [String] { var s: [String] = []; for o in options.map({ $0.trimmingCharacters(in: .whitespaces) }) where !o.isEmpty && !s.contains(o) { s.append(o) }; return s }
    var body: some View {
        NavigationStack {
            Form { Group {
                Section("Question") { TextField("Ask something", text: $name, axis: .vertical) }
                Section("Options") {
                    ForEach(options.indices, id: \.self) { i in TextField("Option \(i + 1)", text: $options[i]).onChange(of: options[i]) { v in if i == options.count - 1 && !v.isEmpty && options.count < 12 { options.append("") } } }
                }
                Section {
                    Toggle("Allow several answers", isOn: $multi)
                    Toggle("Others can add options", isOn: $open)
                    Toggle("Hide who voted for what", isOn: $hide)
                    Toggle("Close voting at a set time", isOn: $ends.animation())
                    if ends { DatePicker("Closes", selection: $end, in: Date()...) }
                }
            }.listRowBackground(Theme.theirs) }.themed().tint(Theme.accent)
            .navigationTitle("New poll").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Send") { done(Poll(name: name.trimmingCharacters(in: .whitespaces), multi: multi, options: filled.map { .init(name: $0) }, end: ends ? Int64(end.timeIntervalSince1970) * 1000 : nil, hide: hide, open: open ? true : nil)); dismiss() }.disabled(filled.count < 2 || name.trimmingCharacters(in: .whitespaces).isEmpty) }
            }
        }.tint(Theme.accent)
    }
}

final class Locator: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let m = CLLocationManager()
    @Published var here: CLLocation?
    @Published var denied = false
    func start() { m.delegate = self; m.desiredAccuracy = kCLLocationAccuracyBest; m.requestWhenInUseAuthorization(); m.startUpdatingLocation() }
    func locationManagerDidChangeAuthorization(_ x: CLLocationManager) { denied = x.authorizationStatus == .denied || x.authorizationStatus == .restricted; if !denied { x.startUpdatingLocation() } }
    func locationManager(_ x: CLLocationManager, didUpdateLocations l: [CLLocation]) { here = l.last }
    func locationManager(_ x: CLLocationManager, didFailWithError e: Error) {}
    deinit { m.stopUpdatingLocation() }
}

struct PlacePicker: View {
    let done: (Location) -> Void
    @StateObject private var loc = Locator()
    @Environment(\.dismiss) var dismiss
    @State private var places: [MKPlace] = []
    @State private var q = ""
    struct MKPlace: Identifiable { let id = UUID(); var l: Location }
    var body: some View {
        NavigationStack {
            List {
                Button { if let c = loc.here?.coordinate { done(Location(lat: c.latitude, lng: c.longitude)); dismiss() } } label: {
                    Label { VStack(alignment: .leading) { Text("Send your current location"); Text(loc.denied ? "Allow location for Relay in Settings" : loc.here.map { "Accurate to \(Int($0.horizontalAccuracy)) m" } ?? "Finding you…").font(.caption).foregroundStyle(Theme.faint) } } icon: { Image(systemName: "location.fill") }
                }.disabled(loc.here == nil)
                ForEach(places) { p in Button { done(p.l); dismiss() } label: { VStack(alignment: .leading) { Text(p.l.name ?? "Place").foregroundStyle(.primary); Text(p.l.addr ?? "").font(.caption).foregroundStyle(Theme.faint) } } }
            }
            .searchable(text: $q, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search for a place")
            .task(id: q) { try? await Task.sleep(nanoseconds: 350_000_000); if !Task.isCancelled { await search() } }
            .navigationTitle("Location").navigationBarTitleDisplayMode(.inline).toolbar { Button("Cancel") { dismiss() } }
        }.onAppear { loc.start() }
    }
    private func search() async {
        guard q.count > 1 else { places = []; return }
        let r = MKLocalSearch.Request()
        r.naturalLanguageQuery = q
        if let c = loc.here?.coordinate { r.region = MKCoordinateRegion(center: c, latitudinalMeters: 20000, longitudinalMeters: 20000) }
        places = ((try? await MKLocalSearch(request: r).start())?.mapItems ?? []).map { MKPlace(l: Location(lat: $0.placemark.coordinate.latitude, lng: $0.placemark.coordinate.longitude, name: $0.name, addr: $0.placemark.title)) }
    }
}

struct Stickers: View {
    let chat: String
    let pick: (Message) -> Void
    let make: (Data) -> Void
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var list: [Message]?
    @State private var photo: PhotosPickerItem?
    @State private var writing = false
    @State private var words = ""
    var body: some View {
        NavigationStack {
            ScrollView {
                if let list, list.isEmpty { Text("Stickers from your chats show up here. You can also make one from a photo.").foregroundStyle(Theme.faint).multilineTextAlignment(.center).padding(40) }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84))], spacing: 12) {
                    ForEach(list ?? []) { m in Button { pick(m); dismiss() } label: { StickerView(m: m, side: 84) }.buttonStyle(.press) }
                }.padding()
            }
            .navigationTitle("Stickers").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button { writing = true } label: { Image(systemName: "textformat") }.accessibilityLabel("Make a sticker from text") }
                ToolbarItem(placement: .primaryAction) { PhotosPicker(selection: $photo, matching: .images) { Label("Make a sticker", systemImage: "plus") } }
            }
            .onChange(of: photo) { p in Task { if let b = try? await p?.loadTransferable(type: Data.self) { make(await Cutout.lift(b)); dismiss() } } }
            .task { list = (try? await app.api?.get("stickers")) ?? [] }
            .alert("Sticker text", isPresented: $writing) { TextField("A word or two", text: $words); Button("Send") { if let b = TextSticker.draw(words, Style.shared.look.light.accent) { make(b); dismiss() } }; Button("Cancel", role: .cancel) {} }
        }.presentationDetents([.medium, .large])
    }
}
