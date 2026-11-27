import AVFoundation
import SwiftUI

/// Strip-audio and re-encode helpers for recorded videos. AVFoundation only — no ffmpeg needed.
enum VideoTools {
    struct ToolError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    struct Preset: Identifiable, Hashable {
        let id: String
        let label: String
        let codec: AVVideoCodecType
        /// Output fits inside this box (either orientation); nil keeps the original resolution.
        let maxSize: CGSize?
        /// Bits per pixel per frame (at an assumed 30 fps) — screen content compresses very well.
        let bpp: Double
        /// Appended to the file name, e.g. "-hevc-1080p".
        let suffix: String
    }

    static let presets: [Preset] = [
        Preset(id: "hevc", label: "HEVC — Original Size", codec: .hevc, maxSize: nil, bpp: 0.05, suffix: "-hevc"),
        Preset(id: "hevc1080", label: "HEVC — 1080p", codec: .hevc, maxSize: CGSize(width: 1920, height: 1080),
               bpp: 0.05, suffix: "-hevc-1080p"),
        Preset(id: "hevc720", label: "HEVC — 720p", codec: .hevc, maxSize: CGSize(width: 1280, height: 720),
               bpp: 0.06, suffix: "-hevc-720p"),
        Preset(id: "h264_1080", label: "H.264 — 1080p (most compatible)", codec: .h264,
               maxSize: CGSize(width: 1920, height: 1080), bpp: 0.08, suffix: "-1080p"),
        Preset(id: "h264_720", label: "H.264 — 720p (most compatible)", codec: .h264,
               maxSize: CGSize(width: 1280, height: 720), bpp: 0.09, suffix: "-720p"),
    ]

    static func hasAudio(_ url: URL) async -> Bool {
        let tracks = try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
        return !(tracks ?? []).isEmpty
    }

    /// Copies the video track as-is (no re-encode), dropping all audio.
    static func stripAudio(src: URL, dst: URL) async throws {
        let asset = AVURLAsset(url: src)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ToolError(message: "No video track found")
        }
        let (range, transform) = try await track.load(.timeRange, .preferredTransform)
        let comp = AVMutableComposition()
        guard let out = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ToolError(message: "Couldn't set up the export")
        }
        try out.insertTimeRange(range, of: track, at: .zero)
        out.preferredTransform = transform
        guard let export = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else {
            throw ToolError(message: "Couldn't set up the export")
        }
        try await export.export(to: dst, as: .mp4)
    }

    /// Re-encodes the video with `preset`; audio is passed through unless `keepAudio` is false.
    static func transcode(src: URL, dst: URL, preset: Preset, keepAudio: Bool,
                          progress: @escaping @Sendable (Double) -> Void) async throws {
        let asset = AVURLAsset(url: src)
        let duration = try await asset.load(.duration).seconds
        guard let vTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw ToolError(message: "No video track found")
        }
        let aTrack = keepAudio ? try await asset.loadTracks(withMediaType: .audio).first : nil
        let (natural, transform, sourceRate) = try await vTrack.load(.naturalSize, .preferredTransform, .estimatedDataRate)

        // Output size: fit inside the preset box (matching orientation), never upscale, even dimensions.
        var scale = 1.0
        if let box = preset.maxSize {
            let long = max(natural.width, natural.height), short = min(natural.width, natural.height)
            scale = min(1, box.width / long, box.height / short)
        }
        let w = max(2, Int((natural.width * scale).rounded()) & ~1)
        let h = max(2, Int((natural.height * scale).rounded()) & ~1)

        // Bitrate from the pixel budget, capped below the source's (scaled) rate so the file actually shrinks.
        var bitrate = Double(w * h) * 30 * preset.bpp
        if sourceRate > 0 {
            let areaRatio = Double(w * h) / Double(natural.width * natural.height)
            bitrate = min(bitrate, Double(sourceRate) * areaRatio * 0.7)
        }
        bitrate = max(bitrate, 400_000)

        let reader = try AVAssetReader(asset: asset)
        let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        vOut.alwaysCopiesSampleData = false
        reader.add(vOut)

        try? FileManager.default.removeItem(at: dst)
        let writer = try AVAssetWriter(outputURL: dst, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true // moov atom up front: plays while streaming from Zipline

        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: Int(bitrate),
            AVVideoMaxKeyFrameIntervalDurationKey: 2,
            AVVideoAllowFrameReorderingKey: true,
        ]
        if preset.codec == .h264 { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: preset.codec,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill,
            AVVideoCompressionPropertiesKey: compression,
        ])
        vIn.expectsMediaDataInRealTime = false
        vIn.transform = transform
        writer.add(vIn)

        var audioPair: (AVAssetReaderTrackOutput, AVAssetWriterInput)?
        if let aTrack {
            let hint = try await aTrack.load(.formatDescriptions).first
            let aOut = AVAssetReaderTrackOutput(track: aTrack, outputSettings: nil) // passthrough
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
            aIn.expectsMediaDataInRealTime = false
            if reader.canAdd(aOut), writer.canAdd(aIn) {
                reader.add(aOut)
                writer.add(aIn)
                audioPair = (aOut, aIn)
            }
        }

        guard reader.startReading() else { throw reader.error ?? ToolError(message: "Couldn't read the video") }
        guard writer.startWriting() else { throw writer.error ?? ToolError(message: "Couldn't write the video") }
        writer.startSession(atSourceTime: .zero)

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await pump(vOut, into: vIn, label: "snapper.transcode.video") { t in
                    if duration > 0 { progress(min(1, t.seconds / duration)) }
                }
            }
            if let (aOut, aIn) = audioPair {
                group.addTask { await pump(aOut, into: aIn, label: "snapper.transcode.audio", onSample: nil) }
            }
        }

        if reader.status == .failed {
            writer.cancelWriting()
            throw reader.error ?? ToolError(message: "Reading the video failed")
        }
        await writer.finishWriting()
        if writer.status != .completed {
            throw writer.error ?? ToolError(message: "Writing the video failed")
        }
    }

    private static func pump(_ output: AVAssetReaderOutput, into input: AVAssetWriterInput, label: String,
                             onSample: ((CMTime) -> Void)?) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            var done = false
            input.requestMediaDataWhenReady(on: DispatchQueue(label: label)) {
                guard !done else { return }
                while input.isReadyForMoreMediaData {
                    guard let buffer = output.copyNextSampleBuffer(), input.append(buffer) else {
                        input.markAsFinished()
                        done = true
                        cont.resume()
                        return
                    }
                    onSample?(CMSampleBufferGetPresentationTimeStamp(buffer))
                }
            }
        }
    }

    /// "clip.mp4" + "-hevc" → "clip-hevc.mp4" in the same folder, numbered if taken.
    static func siblingURL(for src: URL, suffix: String) -> URL {
        let dir = src.deletingLastPathComponent()
        let stem = src.deletingPathExtension().lastPathComponent + suffix
        var url = dir.appendingPathComponent("\(stem).mp4")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(stem)-\(n).mp4")
            n += 1
        }
        return url
    }
}

// MARK: - History integration

extension HistoryStore {
    func stripAudio(_ item: CaptureItem) {
        let src = item.fileURL
        guard begin(item) else { return }
        status = "Removing audio…"
        Task {
            defer { processing.remove(item.id) }
            guard await VideoTools.hasAudio(src) else {
                flash("This video has no audio track")
                return
            }
            let dst = VideoTools.siblingURL(for: src, suffix: "-noaudio")
            do {
                try await VideoTools.stripAudio(src: src, dst: dst)
                addDerived(from: item, url: dst, verb: "Audio removed")
            } catch {
                try? FileManager.default.removeItem(at: dst)
                flash("Couldn't remove audio: \(error.localizedDescription)")
            }
        }
    }

    func compress(_ item: CaptureItem, preset: VideoTools.Preset, keepAudio: Bool) {
        let src = item.fileURL
        guard begin(item) else { return }
        status = "Converting to \(preset.label)…"
        Task {
            defer { processing.remove(item.id) }
            let dst = VideoTools.siblingURL(for: src, suffix: preset.suffix + (keepAudio ? "" : "-noaudio"))
            do {
                try await VideoTools.transcode(src: src, dst: dst, preset: preset, keepAudio: keepAudio) { p in
                    Task { @MainActor in
                        guard HistoryStore.shared.processing.contains(item.id) else { return }
                        HistoryStore.shared.status = "Converting to \(preset.label)… \(Int(p * 100))%"
                    }
                }
                addDerived(from: item, url: dst, verb: "Converted")
            } catch {
                try? FileManager.default.removeItem(at: dst)
                flash("Conversion failed: \(error.localizedDescription)")
            }
        }
    }

    private func begin(_ item: CaptureItem) -> Bool {
        guard item.kind == .video, !processing.contains(item.id) else { return false }
        guard item.isAvailable else {
            flash("File not available — is its drive connected?")
            return false
        }
        processing.insert(item.id)
        return true
    }

    /// Adds the new file next to its source in the history; the original is kept.
    private func addDerived(from item: CaptureItem, url: URL, verb: String) {
        let new = CaptureItem(id: UUID(), fileName: url.lastPathComponent, kind: .video, date: item.date,
                              uploadedURL: nil, path: url.path)
        insert(new, before: item.id)
        let fmt = { (n: Int64) in ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        flash("\(verb): \(fmt(item.fileSize)) → \(fmt(new.fileSize))")
    }
}

/// Right-click submenu items for videos.
struct VideoMenuItems: View {
    let item: CaptureItem
    @ObservedObject private var store = HistoryStore.shared
    @AppStorage("compressStripsAudio") private var stripAudioToo = false

    var body: some View {
        let busy = store.processing.contains(item.id)
        Button("Remove Audio") { store.stripAudio(item) }
            .disabled(busy)
        Menu("Compress / Convert") {
            ForEach(VideoTools.presets) { preset in
                Button(preset.label) { store.compress(item, preset: preset, keepAudio: !stripAudioToo) }
            }
            Divider()
            Toggle("Also Remove Audio", isOn: $stripAudioToo)
        }
        .disabled(busy)
    }
}
