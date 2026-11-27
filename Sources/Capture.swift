import AppKit
import ImageIO
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class CaptureController: ObservableObject {
    static let shared = CaptureController()

    @Published private(set) var isRecording = false
    @Published private(set) var recordingStart: Date?

    private var selector: RegionSelector?
    private var recorder: Recorder?
    private var overlay: RecordingOverlay?
    private var pendingVideo: (name: String, url: URL)?
    private var stopping = false

    // MARK: Screenshot

    func takeScreenshot() {
        guard !isRecording, selector == nil else { return }
        selector = RegionSelector(mode: .screenshot) { [weak self] result in
            guard let self else { return }
            self.selector = nil
            guard let result, let image = result.image?.cropping(to: result.pixelRect) else { return } // cancelled
            let file = HistoryStore.newFile(ext: "png")
            guard Self.writePNG(image, to: file.url, scale: result.scale) else {
                HistoryStore.shared.flash("Couldn't save the screenshot")
                return
            }
            self.finishCapture(name: file.name, url: file.url, kind: .image)
        }
        selector?.begin()
    }

    private static func writePNG(_ image: CGImage, to url: URL, scale: CGFloat) -> Bool {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return false }
        // Tag Retina captures with their DPI so they open at their on-screen size.
        let dpi = 72 * scale
        CGImageDestinationAddImage(dest, image, [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }

    // MARK: Recording

    func toggleRecording() {
        if isRecording { stopRecording(); return }
        guard selector == nil else { return }
        selector = RegionSelector(mode: .record) { [weak self] result in
            guard let self else { return }
            self.selector = nil
            if let result { self.startRecording(screen: result.screen, localRect: result.rect) }
        }
        selector?.begin()
    }

    private func startRecording(screen: NSScreen, localRect: CGRect) {
        let file = HistoryStore.newFile(ext: "mp4")
        let rec = Recorder(url: file.url)
        rec.onUnexpectedStop = { [weak self] in Task { @MainActor in self?.stopRecording() } }
        let audio = UserDefaults.standard.bool(forKey: "recordAudio")
        Task {
            do {
                try await rec.start(screen: screen, localRect: localRect, audio: audio)
                recorder = rec
                pendingVideo = file
                let start = Date()
                recordingStart = start
                isRecording = true
                let global = localRect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
                overlay = RecordingOverlay(globalRect: global, screen: screen, start: start,
                                           onStop: { [weak self] in self?.stopRecording() },
                                           onCancel: { [weak self] in self?.cancelRecording() })
            } catch {
                HistoryStore.shared.flash("Recording failed: \(error.localizedDescription)")
            }
        }
    }

    func stopRecording() { endRecording(keep: true) }

    /// Stops recording and throws the file away instead of adding it to the history.
    func cancelRecording() { endRecording(keep: false) }

    private func endRecording(keep: Bool) {
        guard let rec = recorder, !stopping else { return }
        stopping = true
        overlay?.close()
        overlay = nil
        Task {
            do { try await rec.stop() } catch {
                if keep { HistoryStore.shared.flash("Recording error: \(error.localizedDescription)") }
            }
            recorder = nil
            isRecording = false
            recordingStart = nil
            stopping = false
            if let file = pendingVideo {
                pendingVideo = nil
                if keep {
                    finishCapture(name: file.name, url: file.url, kind: .video)
                } else {
                    try? FileManager.default.removeItem(at: file.url)
                    HistoryStore.shared.flash("Recording cancelled")
                }
            }
        }
    }

    // MARK: Common

    private func finishCapture(name: String, url: URL, kind: CaptureKind) {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        guard size > 0 else { return } // cancelled
        let item = CaptureItem(id: UUID(), fileName: name, kind: kind, date: Date(), uploadedURL: nil, path: url.path)
        let store = HistoryStore.shared
        store.add(item)
        Clipboard.copyFile(item)
        if UserDefaults.standard.bool(forKey: "autoUpload") {
            store.upload(item)
        } else {
            store.flash(kind == .image ? "Screenshot copied to clipboard" : "Recording copied to clipboard")
        }
    }
}

// MARK: - ScreenCaptureKit recorder

final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate, SCRecordingOutputDelegate {
    struct RecorderError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    let url: URL
    var onUnexpectedStop: (() -> Void)?

    private var stream: SCStream?
    private let frameQueue = DispatchQueue(label: "snapper.frames")
    private let lock = NSLock()
    private var finished = false
    private var finishError: Error?

    init(url: URL) {
        self.url = url
    }

    /// `localRect` is in the screen's own point space with a bottom-left origin (AppKit).
    func start(screen: NSScreen, localRect: CGRect, audio: Bool) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == screen.displayID }) else {
            throw RecorderError(message: "Couldn't find the display to record")
        }
        // Leave our own windows (border, stop button) out of the recording.
        let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])

        // ScreenCaptureKit wants display-local points with a top-left origin.
        let source = CGRect(x: localRect.minX, y: screen.frame.height - localRect.maxY,
                            width: localRect.width, height: localRect.height)
        let scale = screen.backingScaleFactor
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = source
        cfg.width = Int(source.width * scale) & ~1
        cfg.height = Int(source.height * scale) & ~1
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.showsCursor = true
        cfg.queueDepth = 6
        cfg.capturesAudio = audio

        let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: frameQueue)

        let rc = SCRecordingOutputConfiguration()
        rc.outputURL = url
        rc.outputFileType = .mp4
        rc.videoCodecType = .h264
        try stream.addRecordingOutput(SCRecordingOutput(configuration: rc, delegate: self))

        try await stream.startCapture()
        self.stream = stream
    }

    func stop() async throws {
        if let stream { try? await stream.stopCapture() }
        stream = nil
        // Wait for the recording output to finalize the file.
        for _ in 0..<100 {
            if isFinished { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let err = lock.withLock { finishError }
        if let err { throw err }
    }

    private var isFinished: Bool {
        lock.lock(); defer { lock.unlock() }
        return finished
    }

    private func markFinished(_ error: Error?) {
        lock.lock()
        if !finished { finished = true; finishError = error }
        lock.unlock()
    }

    // Frames are written by SCRecordingOutput; this output only keeps the stream fed.
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {}

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onUnexpectedStop?()
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        markFinished(nil)
    }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        markFinished(error)
    }
}

// MARK: - While recording: red border + stop pill

@MainActor
final class RecordingOverlay {
    private let border: NSWindow
    private let panel: NSPanel

    init(globalRect: CGRect, screen: NSScreen, start: Date,
         onStop: @escaping () -> Void, onCancel: @escaping () -> Void) {
        border = NSWindow(contentRect: globalRect.insetBy(dx: -3, dy: -3), styleMask: .borderless,
                          backing: .buffered, defer: false)
        border.isOpaque = false
        border.backgroundColor = .clear
        border.hasShadow = false
        border.ignoresMouseEvents = true
        border.level = .statusBar
        border.collectionBehavior = [.canJoinAllSpaces, .stationary]
        border.contentView = BorderView()
        border.orderFrontRegardless()

        let size = CGSize(width: 196, height: 38)
        var origin = CGPoint(x: globalRect.midX - size.width / 2, y: globalRect.minY - size.height - 10)
        if origin.y < screen.visibleFrame.minY { origin.y = globalRect.maxY + 10 }
        if origin.y + size.height > screen.visibleFrame.maxY { origin.y = globalRect.minY + 10 }
        origin.x = max(screen.frame.minX + 4, min(origin.x, screen.frame.maxX - size.width - 4))

        panel = NSPanel(contentRect: CGRect(origin: origin, size: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary]
        panel.isMovableByWindowBackground = true
        panel.contentView = NSHostingView(rootView: StopPill(start: start, onStop: onStop, onCancel: onCancel))
        panel.orderFrontRegardless()
    }

    func close() {
        border.orderOut(nil)
        panel.orderOut(nil)
    }
}

private final class BorderView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemRed.setStroke()
        let path = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        path.lineWidth = 2
        path.setLineDash([8, 4], count: 2, phase: 0)
        path.stroke()
    }
}

private struct StopPill: View {
    let start: Date
    let onStop: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(.red).frame(width: 9, height: 9)
            TimelineView(.periodic(from: start, by: 1)) { ctx in
                let s = max(0, Int(ctx.date.timeIntervalSince(start)))
                Text(String(format: "%d:%02d", s / 60, s % 60))
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
            }
            Button(action: onStop) {
                Label("Stop", systemImage: "stop.fill").font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.small)
            .help("Stop and save the recording")
            Button(action: onCancel) {
                Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Cancel — discard this recording")
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: Capsule())
    }
}
