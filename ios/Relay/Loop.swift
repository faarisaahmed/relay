import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// A GIF, which WhatsApp sends as a short silent video: plays by itself, over and over.
struct Loop: UIViewRepresentable {
    let url: URL
    var fill = true
    /// People can ask iOS not to start videos by themselves.
    static var allowed: Bool { UIAccessibility.isVideoAutoplayEnabled }
    func makeUIView(context: Context) -> Screen { let v = Screen(); v.show(url, fill: fill); return v }
    func updateUIView(_ v: Screen, context: Context) { v.show(url, fill: fill) }
    static func dismantleUIView(_ v: Screen, coordinator: ()) { v.stop() }
    /// Takes whatever room it's given, not the size of the video.
    @available(iOS 16.0, *)
    func sizeThatFits(_ p: ProposedViewSize, uiView: Screen, context: Context) -> CGSize? { p.replacingUnspecifiedDimensions() }

    final class Screen: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        private var screen: AVPlayerLayer { layer as! AVPlayerLayer }
        private var url: URL?
        private var player: AVQueuePlayer?
        private var looper: AVPlayerLooper?
        private var making: Task<Void, Never>?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            NotificationCenter.default.addObserver(self, selector: #selector(turn), name: UIApplication.didBecomeActiveNotification, object: nil)
        }
        required init?(coder: NSCoder) { nil }

        func show(_ u: URL, fill: Bool) {
            screen.videoGravity = fill ? .resizeAspectFill : .resizeAspect
            guard u != url else { return }
            stop()
            url = u
            making = Task { [weak self] in
                guard let item = await Self.silent(u), !Task.isCancelled, let self else { return }
                let p = AVQueuePlayer()
                p.isMuted = true
                p.preventsDisplaySleepDuringVideoPlayback = false
                p.allowsExternalPlayback = false
                looper = AVPlayerLooper(player: p, templateItem: item)
                player = p
                screen.player = p
                turn()
            }
        }

        /// Only the picture. Even a muted soundtrack would stop the music someone is playing.
        private static func silent(_ u: URL) async -> AVPlayerItem? {
            let a = AVURLAsset(url: u), c = AVMutableComposition()
            guard let t = try? await a.loadTracks(withMediaType: .video).first, let (r, x) = try? await t.load(.timeRange, .preferredTransform),
                  let to = c.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid), (try? to.insertTimeRange(r, of: t, at: .zero)) != nil else { return nil }
            to.preferredTransform = x
            return AVPlayerItem(asset: c)
        }

        /// Plays only while it can be seen.
        @objc private func turn() { if window != nil { player?.play() } else { player?.pause() } }
        override func didMoveToWindow() { super.didMoveToWindow(); turn() }

        func stop() {
            making?.cancel()
            looper?.disableLooping()
            player?.pause()
            screen.player = nil
            (making, looper, player, url) = (nil, nil, nil, nil)
        }
    }
}

extension Prepare {
    /// A moving GIF as the short video WhatsApp wants, or nil if it's a still one.
    static func gif(_ b: Data, _ files: Files) async -> Draft? {
        guard let s = CGImageSourceCreateWithData(b as CFData, nil), (CGImageSourceGetType(s) as String?).flatMap(UTType.init)?.conforms(to: .gif) ?? false, CGImageSourceGetCount(s) > 1 else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> Draft? in
            guard let first = CGImageSourceCreateImageAtIndex(s, 0, nil) else { return nil }
            let k = min(1, 720 / CGFloat(max(first.width, first.height)))
            let w = max(2, Int(CGFloat(first.width) * k) / 2 * 2), h = max(2, Int(CGFloat(first.height) * k) / 2 * 2)
            let u = files.newOutgoing("mp4")
            guard let out = try? AVAssetWriter(outputURL: u, fileType: .mp4) else { return nil }
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h])
            let pen = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
            out.add(input)
            out.shouldOptimizeForNetworkUse = true
            guard out.startWriting() else { return nil }
            out.startSession(atSourceTime: .zero)
            var time = 0.0
            for i in 0..<CGImageSourceGetCount(s) where time < 60 {
                while !input.isReadyForMoreMediaData { if out.status != .writing { return nil }; try? await Task.sleep(nanoseconds: 3_000_000) }
                let drawn: Bool = autoreleasepool {
                    var made: CVPixelBuffer?
                    guard let c = CGImageSourceCreateImageAtIndex(s, i, nil), let pool = pen.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let p = made else { return false }
                    CVPixelBufferLockBaseAddress(p, [])
                    defer { CVPixelBufferUnlockBaseAddress(p, []) }
                    guard let g = CGContext(data: CVPixelBufferGetBaseAddress(p), width: w, height: h, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(p), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
                    g.setFillColor(UIColor.white.cgColor) // see-through GIFs have no see-through video
                    g.fill(CGRect(x: 0, y: 0, width: w, height: h))
                    g.draw(c, in: CGRect(x: 0, y: 0, width: w, height: h))
                    return pen.append(p, withPresentationTime: CMTime(seconds: time, preferredTimescale: 600))
                }
                guard drawn else { continue }
                let d = ((CGImageSourceCopyPropertiesAtIndex(s, i, nil) as? [CFString: Any])?[kCGImagePropertyGIFDictionary] as? [CFString: Any])?[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? 0.1
                time += d < 0.011 ? 0.1 : d // browsers treat "as fast as possible" the same way
            }
            input.markAsFinished()
            out.endSession(atSourceTime: CMTime(seconds: time, preferredTimescale: 600))
            await out.finishWriting()
            guard out.status == .completed else { try? FileManager.default.removeItem(at: u); return nil }
            return Draft(kind: "gif", url: u, name: "gif.mp4", mime: "video/mp4", size: CGSize(width: w, height: h), seconds: max(1, Int(time.rounded())), thumb: UIImage(cgImage: first))
        }.value
    }
}
