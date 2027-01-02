import SwiftUI
import UniformTypeIdentifiers

/// The message box. A plain text field only offers Paste when words were
/// copied; this one also takes photos, GIFs, videos and files.
struct MessageField: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    var hint: String
    var trailing: CGFloat = 13
    /// Nil where only words can go, as when editing a message.
    var onPaste: (([NSItemProvider]) -> Void)?
    static let lines: CGFloat = 7

    func makeCoordinator() -> C { C(self) }

    func makeUIView(context: Context) -> Box {
        let v = Box()
        v.delegate = context.coordinator
        v.backgroundColor = .clear
        v.textContainer.lineFragmentPadding = 0
        v.adjustsFontForContentSizeCategory = true
        v.isScrollEnabled = false
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.text = text
        return v
    }

    func updateUIView(_ v: Box, context: Context) {
        let c = context.coordinator
        c.p = self
        v.onPaste = onPaste
        v.accessibilityLabel = hint
        v.tintColor = UIColor(Theme.accent)
        v.textColor = .label
        let i = UIEdgeInsets(top: 8, left: 13, bottom: 8, right: trailing)
        if v.textContainerInset != i { v.textContainerInset = i }
        let f = Theme.field
        if v.font != f { v.font = f }
        if v.text != text { v.text = text; v.selectedRange = NSRange(location: (text as NSString).length, length: 0) }
        guard c.wanted != focused else { return } // only when the chat asks, so a keyboard the reader put away stays away
        c.wanted = focused
        DispatchQueue.main.async { if c.wanted { if !v.isFirstResponder { v.becomeFirstResponder() } } else if v.isFirstResponder { v.resignFirstResponder() } }
    }

    func sizeThatFits(_ s: ProposedViewSize, uiView v: Box, context: Context) -> CGSize? {
        guard let w = s.width, w > 0, w < 10_000 else { return nil }
        let most = ceil((v.font?.lineHeight ?? 20) * Self.lines) + v.textContainerInset.top + v.textContainerInset.bottom
        let h = ceil(v.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude)).height)
        if v.isScrollEnabled != (h > most) { v.isScrollEnabled = h > most }
        return CGSize(width: w, height: min(h, most))
    }

    final class C: NSObject, UITextViewDelegate {
        var p: MessageField, wanted = false
        init(_ p: MessageField) { self.p = p }
        func textViewDidChange(_ v: UITextView) { p.text = v.text }
        func textViewDidBeginEditing(_ v: UITextView) { wanted = true; p.focused = true }
        func textViewDidEndEditing(_ v: UITextView) { wanted = false; p.focused = false }
    }

    final class Box: UITextView {
        var onPaste: (([NSItemProvider]) -> Void)?

        /// What was copied, when it's more than words. Looking at the kinds doesn't read anything.
        private var things: [NSItemProvider] { onPaste == nil ? [] : UIPasteboard.general.itemProviders.filter(Prepare.takes) }

        override func canPerformAction(_ a: Selector, withSender s: Any?) -> Bool {
            if a == #selector(UIResponderStandardEditActions.paste(_:)), !things.isEmpty { return true }
            return super.canPerformAction(a, withSender: s)
        }

        override func paste(_ s: Any?) {
            let t = things
            // Some apps copy a picture of the words next to the words; a web page copies a picture with its address.
            let words = t.isEmpty ? nil : UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || !(words ?? "").isEmpty && URL(string: words!)?.scheme == nil { super.paste(s) } else { onPaste?(t) }
        }
    }
}

extension Prepare {
    private static let kinds: [UTType] = [.image, .movie, .audio, .archive, .compositeContent, .spreadsheet, .presentation]

    static func takes(_ p: NSItemProvider) -> Bool { kinds.contains { p.hasItemConformingToTypeIdentifier($0.identifier) } }

    /// Photos, GIFs, videos and files from the clipboard, ready to look at before sending.
    static func pasted(_ list: [NSItemProvider], _ files: Files) async -> [Draft] {
        var out: [Draft] = []
        for p in list {
            if p.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                let moving = p.hasItemConformingToTypeIdentifier(UTType.gif.identifier)
                guard let b = await data(p, moving ? .gif : .image) else { continue }
                if moving, let d = await gif(b, files) { out.append(d) } else if let d = await photo(b, files) { out.append(d) }
            } else if p.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                if let u = await file(p, .movie, files), let d = await video(u, files) { out.append(d) }
            } else if let t = kinds.first(where: { p.hasItemConformingToTypeIdentifier($0.identifier) }), let u = await file(p, t, files) {
                let k = UTType(filenameExtension: u.pathExtension)
                let name = p.suggestedName.map { $0.lowercased().hasSuffix("." + u.pathExtension.lowercased()) ? $0 : $0 + "." + u.pathExtension } ?? "File." + u.pathExtension
                out.append(Draft(kind: k?.conforms(to: .audio) ?? false ? "audio" : "document", url: u, name: name, mime: k?.preferredMIMEType ?? "application/octet-stream"))
            }
        }
        return out
    }

    private static func data(_ p: NSItemProvider, _ t: UTType) async -> Data? {
        await withCheckedContinuation { c in _ = p.loadDataRepresentation(forTypeIdentifier: t.identifier) { b, _ in c.resume(returning: b) } }
    }

    /// The file is only there until the callback ends, so it's copied.
    private static func file(_ p: NSItemProvider, _ t: UTType, _ files: Files) async -> URL? {
        await withCheckedContinuation { c in
            _ = p.loadFileRepresentation(forTypeIdentifier: t.identifier) { f, _ in
                guard let f else { return c.resume(returning: nil) }
                let u = files.newOutgoing(f.pathExtension.isEmpty ? "bin" : f.pathExtension)
                c.resume(returning: (try? FileManager.default.copyItem(at: f, to: u)) == nil ? nil : u)
            }
        }
    }
}
