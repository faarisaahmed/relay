import CoreImage.CIFilterBuiltins
import Network
import PDFKit
import SwiftUI
import Vision
import VisionKit

// MARK: search

/// Narrows a search to photos, links and so on. Works without any words too.
struct KindChips: View {
    @Binding var kind: String
    private let all: [(String, String, String)] = [("photos", "Photos", "photo"), ("videos", "Videos", "video"), ("links", "Links", "link"), ("docs", "Documents", "doc"), ("voice", "Audio", "waveform"), ("polls", "Polls and events", "chart.bar.xaxis")]
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(all, id: \.0) { k, t, i in
                    Button { withAnimation(.easeOut(duration: 0.15)) { kind = kind == k ? "" : k } } label: {
                        Label(t, systemImage: i).font(.subheadline.weight(.medium)).foregroundStyle(kind == k ? Theme.onAccent : .primary).padding(.horizontal, 12).padding(.vertical, 6).background(kind == k ? Theme.accent : Theme.chip, in: Pill(look: Style.shared.look))
                    }.buttonStyle(.plain).accessibilityAddTraits(kind == k ? .isSelected : [])
                }
            }.padding(.horizontal, 14)
        }
    }
}

extension AppModel {
    /// Gives new members a group's recent messages, each in their own chat.
    func catchUp(_ people: [String], on group: String) {
        let title = name(group)
        run { api in
            for j in people {
                let u = self.files.newOutgoing("txt")
                guard try await api.download("group/recent", ["chat": group], to: u) else { return }
                let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0
                await MainActor.run {
                    let q = SendRequest(chat: j, text: "Recent messages from " + title, kind: "document", name: title + ".txt", mime: "text/plain")
                    var m = Message(id: q.id, chat: j, sender: self.me, ts: 0, kind: "document", status: Status.pending, seq: 0)
                    m.media = Media(mime: "text/plain", size: Int64(size), file: title + ".txt")
                    self.send(q, preview: m, file: u)
                }
            }
        }
    }
}

/// The same choices as soon as the search field is tapped.
struct SearchStart: View {
    @Binding var kind: String
    @Environment(\.isSearching) private var searching
    var body: some View {
        if searching { KindChips(kind: $kind).listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)).listRowSeparator(.hidden).listRowBackground(Color.clear) }
    }
}

// MARK: privacy

/// The settings that count everywhere you use WhatsApp.
struct WhatsAppPrivacy: View {
    @EnvironmentObject var app: AppModel
    @State private var p: PrivacyInfo?
    @State private var note: String?
    private static let who: [(String, String)] = [("all", "Everyone"), ("contacts", "My contacts"), ("contact_blacklist", "My contacts except…"), ("none", "Nobody")]
    typealias Row = (String, String, [(String, String)])
    private static let onOff: [(String, String)] = [("all", "On"), ("none", "Off")]
    private static let like: [(String, String)] = [("all", "Everyone"), ("match_last_seen", "Same as last seen")]
    private static let mine: [(String, String)] = [("all", "Everyone"), ("contacts", "My contacts")]
    private static let folk: [(String, String)] = [("all", "Everyone"), ("known", "People I know")]
    private static let rows: [Row] = [
        ("last", "Last seen", who), ("online", "Online", like), ("profile", "Profile photo", who), ("status", "About", who),
        ("groupadd", "Who can add me to groups", who), ("messages", "Who can message me", mine), ("calladd", "Whose calls ring", folk), ("readreceipts", "Read receipts", onOff),
    ]
    var body: some View {
        Section {
            if p == nil && note == nil { ProgressView() }
            if let p {
                ForEach(Self.rows, id: \.0) { key, title, choices in
                    let now = p.settings[key] ?? ""
                    // A list of exceptions is made in WhatsApp, so it can be kept here but not chosen.
                    let known = choices.contains { $0.0 == now }, shown = choices.filter { $0.0 != "contact_blacklist" || now == "contact_blacklist" }
                    Picker(title, selection: Binding(get: { now }, set: { set(key, $0) })) {
                        ForEach(shown, id: \.0) { Text($0.1).tag($0.0) }
                        if !known { Text("Unknown").tag(now) }
                    }
                }
            }
        } header: { Text("On all your devices").font(.footnote) } footer: { Text(note ?? "Calls from people you don't know still show up in Calls.").font(.footnote).foregroundStyle(note == nil ? Theme.faint : .red) }
            .task { do { p = try await app.api?.get("privacy") } catch is CancellationError {} catch { note = error.localizedDescription } }
        if let p {
            Section { Menu("Disappearing messages in new chats") { ForEach([(0, "Off"), (86400, "24 hours"), (604800, "7 days"), (7776000, "90 days")], id: \.0) { s, t in Button(t) { app.run { try await $0.act("privacy", ["action": "timer", "value": .i(Int64(s))]) }; app.toast = "New chats: " + t.lowercased() } } } }
            Section("Blocked") {
                if p.blocked.isEmpty { Text("Nobody").foregroundStyle(Theme.faint) }
                ForEach(p.blocked, id: \.self) { j in HStack { Avatar(jid: j, size: 34); Text(app.name(j)); Spacer(); Button("Unblock") { app.run { try await $0.act("block", ["chat": .s(j), "on": false]) }; self.p?.blocked.removeAll { $0 == j } }.buttonStyle(.borderless) } }
            }
        }
    }
    private func set(_ k: String, _ v: String) {
        let old = p?.settings[k]
        p?.settings[k] = v
        note = nil
        Task { do { try await app.api?.act("privacy", ["action": .s(k), "text": .s(v)]) } catch { p?.settings[k] = old; note = error.localizedDescription } }
    }
}

// MARK: contact code

struct MyCode: View {
    @EnvironmentObject var app: AppModel
    @State private var link: String?
    @State private var asking = false
    static func draw(_ s: String) -> UIImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(s.utf8)
        guard let o = f.outputImage?.transformed(by: .init(scaleX: 12, y: 12)), let c = CIContext().createCGImage(o, from: o.extent) else { return nil }
        return UIImage(cgImage: c)
    }
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Avatar(jid: app.me, size: 84)
                Text(app.state?.name ?? "").font(.title2.weight(.semibold))
                Group { if let link, let i = Self.draw(link) { Image(uiImage: i).interpolation(.none).resizable().accessibilityLabel("Your contact code") } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) } }
                    .frame(width: 230, height: 230).padding(16).background(.white, in: RoundedRectangle(cornerRadius: 22))
                Text("Anyone who scans this can message you.").font(.subheadline).foregroundStyle(Theme.faint)
                if let link, let u = URL(string: link) { ShareLink(item: u) { Label("Share link", systemImage: "square.and.arrow.up") }.buttonStyle(.borderedProminent).foregroundStyle(Theme.onAccent) }
                Button("Make a new code", role: .destructive) { asking = true }.font(.subheadline)
            }.padding(30).frame(maxWidth: .infinity)
        }.background(Theme.canvas.ignoresSafeArea()).tint(Theme.accent).navigationTitle("My contact code").navigationBarTitleDisplayMode(.inline)
            .task { await load(false) }
            .confirmationDialog("The old code stops working.", isPresented: $asking, titleVisibility: .visible) { Button("Make a new code", role: .destructive) { Task { await load(true) } } }
    }
    private func load(_ fresh: Bool) async {
        do { let r: [String: String]? = try await app.api?.get("contactlink", fresh ? ["new": "1"] : [:]); link = r?["link"] } catch { app.toast = error.localizedDescription }
    }
}

// MARK: sending

/// The system's document camera; makes one PDF of all pages.
struct DocScanner: UIViewControllerRepresentable {
    static var works: Bool { VNDocumentCameraViewController.isSupported }
    let done: (URL?) -> Void
    @Environment(\.dismiss) var dismiss
    func makeCoordinator() -> C { C(self) }
    func makeUIViewController(context: Context) -> VNDocumentCameraViewController { let v = VNDocumentCameraViewController(); v.delegate = context.coordinator; return v }
    func updateUIViewController(_ v: VNDocumentCameraViewController, context: Context) {}
    final class C: NSObject, VNDocumentCameraViewControllerDelegate {
        let p: DocScanner
        init(_ p: DocScanner) { self.p = p }
        func documentCameraViewController(_ c: VNDocumentCameraViewController, didFinishWith s: VNDocumentCameraScan) {
            p.done(DocScanner.pdf((0..<s.pageCount).map { s.imageOfPage(at: $0) }))
            p.dismiss()
        }
        func documentCameraViewControllerDidCancel(_ c: VNDocumentCameraViewController) { p.dismiss() }
        func documentCameraViewController(_ c: VNDocumentCameraViewController, didFailWithError e: Error) { p.dismiss() }
    }
    static func pdf(_ pages: [UIImage]) -> URL? {
        let d = PDFDocument()
        for i in pages {
            // Camera pages are huge; this keeps text sharp at a tenth of the size.
            let small = i.preparingThumbnail(of: CGSize(width: 1700, height: 1700 * i.size.height / max(i.size.width, 1))) ?? i
            if let j = small.jpegData(compressionQuality: 0.7), let k = UIImage(data: j), let page = PDFPage(image: k) { d.insert(page, at: d.pageCount) }
        }
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("Scan \(Date().formatted(.iso8601.year().month().day())).pdf")
        return d.pageCount > 0 && d.write(to: u) ? u : nil
    }
}

/// Lifts the subject out of a photo for a sticker, where iOS can.
enum Cutout {
    static func lift(_ b: Data) async -> Data {
        #if canImport(ImagePlayground) || swift(>=5.9)
        if #available(iOS 17, *) {
            return await Task.detached(priority: .userInitiated) {
                let h = VNImageRequestHandler(data: b), r = VNGenerateForegroundInstanceMaskRequest()
                guard (try? h.perform([r])) != nil, let o = r.results?.first, !o.allInstances.isEmpty, let p = try? o.generateMaskedImage(ofInstances: o.allInstances, from: h, croppedToInstancesExtent: true) else { return b }
                let i = CIImage(cvPixelBuffer: p)
                guard let c = CIContext().createCGImage(i, from: i.extent), let png = UIImage(cgImage: c).pngData() else { return b }
                return png
            }.value
        }
        #endif
        return b
    }
}

/// Whether photos should wait for a tap, going by the setting and the connection.
@MainActor
final class Saver {
    static let shared = Saver()
    private let m = NWPathMonitor()
    private var costly = false
    private init() {
        m.pathUpdateHandler = { p in let c = p.isExpensive || p.isConstrained; Task { @MainActor in Saver.shared.costly = c } }
        m.start(queue: .global(qos: .utility))
    }
    var holdsBack: Bool { switch Style.shared.prefs.loading { case "tap": return true; case "wifi": return costly; default: return false } }
}
