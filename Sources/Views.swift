import AVFoundation
import ImageIO
import SwiftUI

struct ContentView: View {
    @ObservedObject private var store = HistoryStore.shared
    @ObservedObject private var hotkeys = HotkeyManager.shared
    @ObservedObject private var capture = CaptureController.shared
    @AppStorage("historyFilter") private var filter = "all"
    @AppStorage("historyLayout") private var layout = "list"
    @AppStorage("historyGridSize") private var gridSize = GridSize.medium.rawValue
    /// How many days back the history shows; 0 = everything.
    @AppStorage("historyDays") private var days = 14

    private var kindFiltered: [CaptureItem] {
        switch filter {
        case "image": return store.items.filter { $0.kind == .image }
        case "video": return store.items.filter { $0.kind == .video }
        default: return store.items
        }
    }

    private var items: [CaptureItem] {
        guard days > 0,
              let cutoff = Calendar.current.date(byAdding: .day, value: -(days - 1), to: Calendar.current.startOfDay(for: Date()))
        else { return kindFiltered }
        return kindFiltered.filter { $0.date >= cutoff }
    }

    private var hiddenCount: Int { kindFiltered.count - items.count }

    private var shortcutHint: String {
        let shot = hotkeys.shortcuts[.screenshot].map { "\($0.display) screenshot" }
        let rec = hotkeys.shortcuts[.record].map { "\($0.display) record" }
        return [shot, rec].compactMap { $0 }.joined(separator: "  ·  ")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { capture.takeScreenshot() } label: {
                    Label("Screenshot", systemImage: "camera.viewfinder")
                }
                .disabled(capture.isRecording)
                Button { capture.toggleRecording() } label: {
                    Label(capture.isRecording ? "Stop" : "Record", systemImage: capture.isRecording ? "stop.circle.fill" : "record.circle")
                        .foregroundStyle(capture.isRecording ? Color.red : Color.primary)
                }
                Spacer()
                Picker("", selection: $filter) {
                    Text("All").tag("all")
                    Text("Images").tag("image")
                    Text("Videos").tag("video")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Picker("", selection: $layout) {
                    Image(systemName: "list.bullet").help("List").tag("list")
                    Image(systemName: "square.grid.2x2").help("Grid").tag("grid")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Menu {
                    Picker("Show", selection: $days) {
                        Text("Last 7 Days").tag(7)
                        Text("Last 14 Days").tag(14)
                        Text("Last 30 Days").tag(30)
                        Text("All Time").tag(0)
                    }
                    .pickerStyle(.inline)
                    Picker("Grid Size", selection: $gridSize) {
                        ForEach(GridSize.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .menuIndicator(.hidden)
                .fixedSize()
                .help("View options")
                SettingsLink { Image(systemName: "gearshape") }
            }
            .controlSize(.large)
            .padding(12)

            Divider()

            if items.isEmpty {
                if hiddenCount > 0 {
                    ContentUnavailableView {
                        Label("Nothing in the last \(days) days", systemImage: "calendar")
                    } description: {
                        Text("\(hiddenCount) older capture\(hiddenCount == 1 ? "" : "s") hidden.")
                    } actions: {
                        Button("Show All") { days = 0 }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("No captures yet", systemImage: "photo.on.rectangle.angled",
                                           description: Text(shortcutHint))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if layout == "grid" {
                let size = GridSize(rawValue: gridSize) ?? .medium
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: size.width, maximum: size.width * 1.5), spacing: 12)],
                              spacing: 14) {
                        ForEach(items) { GridCell(item: $0, size: size) }
                    }
                    .padding(12)
                    olderFooter
                }
            } else {
                List {
                    ForEach(items) { ItemRow(item: $0) }
                    olderFooter
                }
                .listStyle(.inset)
            }

            if let status = store.status {
                Divider()
                Text(status)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }
        }
        .frame(minWidth: 620, minHeight: 360)
    }

    @ViewBuilder private var olderFooter: some View {
        if hiddenCount > 0 {
            HStack(spacing: 6) {
                Text("\(hiddenCount) older capture\(hiddenCount == 1 ? "" : "s") hidden")
                Button("Show All") { days = 0 }.buttonStyle(.link)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
    }
}

enum GridSize: String, CaseIterable, Identifiable {
    case small, medium, large
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    /// Minimum cell width; cells stretch up to 1.5x to fill the row.
    var width: CGFloat {
        switch self {
        case .small: return 120
        case .medium: return 180
        case .large: return 280
        }
    }
}

struct GridCell: View {
    let item: CaptureItem
    let size: GridSize
    @ObservedObject private var store = HistoryStore.shared
    @State private var hovering = false

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        let available = item.isAvailable
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .topTrailing) {
                Thumbnail(item: item, generation: store.volumeGeneration, fill: true)
                    .opacity(available ? 1 : 0.4)
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color.accentColor, lineWidth: 2)
                            .opacity(hovering ? 1 : 0)
                    }
                    .onTapGesture(count: 2) { NSWorkspace.shared.open(item.fileURL) }
                    .onDrag { NSItemProvider(contentsOf: item.fileURL) ?? NSItemProvider() }

                if hovering || store.uploading.contains(item.id) || store.processing.contains(item.id) {
                    ItemActions(item: item, compact: size == .small)
                        .padding(2)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                        .padding(4)
                }
            }
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 3) {
                    if !available {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .help("File not available — is its drive connected?\n\(item.fileURL.path)")
                    }
                    if item.uploadedURL != nil {
                        Image(systemName: "link").foregroundStyle(.white)
                            .help(item.uploadedURL ?? "")
                    }
                }
                .font(.caption)
                .padding(4)
                .shadow(radius: 2)
            }

            if size != .small {
                Text(item.fileName)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Text(Self.dateFormat.string(from: item.date))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help(item.fileName)
        .itemContextMenu(item)
    }
}

/// Copy / upload / Finder / delete buttons, shared by list rows and grid cells.
struct ItemActions: View {
    let item: CaptureItem
    var compact = false
    @ObservedObject private var store = HistoryStore.shared

    var body: some View {
        HStack(spacing: compact ? 0 : 4) {
            iconButton("doc.on.doc", help: "Copy \(item.kind == .image ? "image" : "video") to clipboard") {
                Clipboard.copyFile(item)
                store.flash("Copied to clipboard")
            }
            if store.uploading.contains(item.id) || store.processing.contains(item.id) {
                ProgressView().controlSize(.small).frame(width: side, height: side)
            } else if let url = item.uploadedURL {
                iconButton("link", help: "Copy URL") {
                    Clipboard.copyString(url)
                    store.flash("URL copied")
                }
            } else {
                iconButton("icloud.and.arrow.up", help: "Upload to Zipline & copy URL") { store.upload(item) }
            }
            iconButton("folder", help: "Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([item.fileURL])
            }
            iconButton("trash", help: "Delete") { store.delete(item) }
        }
    }

    private var side: CGFloat { compact ? 22 : 28 }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: side - 8, height: side - 8)
        }
        .buttonStyle(.borderless)
        .help(help)
        .frame(width: side, height: side)
    }
}

extension View {
    func itemContextMenu(_ item: CaptureItem) -> some View {
        contextMenu {
            let store = HistoryStore.shared
            Button("Open") { NSWorkspace.shared.open(item.fileURL) }
            Button("Copy \(item.kind == .image ? "Image" : "Video")") { Clipboard.copyFile(item) }
            Button(item.uploadedURL == nil ? "Upload & Copy URL" : "Upload Again") { store.upload(item) }
            if let url = item.uploadedURL { Button("Copy URL") { Clipboard.copyString(url) } }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.fileURL]) }
            if item.kind == .video {
                Divider()
                VideoMenuItems(item: item)
            }
            Divider()
            Button("Delete", role: .destructive) { store.delete(item) }
        }
    }
}

struct ItemRow: View {
    let item: CaptureItem
    @ObservedObject private var store = HistoryStore.shared

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        let available = item.isAvailable
        HStack(spacing: 12) {
            Thumbnail(item: item, generation: store.volumeGeneration)
                .opacity(available ? 1 : 0.4)
                .onTapGesture(count: 2) { NSWorkspace.shared.open(item.fileURL) }
                .onDrag { NSItemProvider(contentsOf: item.fileURL) ?? NSItemProvider() }

            VStack(alignment: .leading, spacing: 3) {
                Text(item.fileName).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                if available {
                    Text("\(Self.dateFormat.string(from: item.date))  ·  \(ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file))")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("\(Self.dateFormat.string(from: item.date))  ·  File not available — is its drive connected?")
                        .font(.caption).foregroundStyle(.orange)
                        .help(item.fileURL.path)
                }
                if let url = item.uploadedURL, let link = URL(string: url) {
                    Link(url, destination: link).font(.caption).lineLimit(1).truncationMode(.middle)
                }
            }

            Spacer(minLength: 8)

            ItemActions(item: item)
        }
        .padding(.vertical, 4)
        .itemContextMenu(item)
    }
}

final class ThumbLoader: ObservableObject {
    @Published var image: NSImage?
}

struct Thumbnail: View {
    let item: CaptureItem
    var generation = 0
    /// Grid mode: fill the available width at 16:10 instead of the fixed list size.
    var fill = false
    @StateObject private var loader = ThumbLoader()
    private var image: NSImage? { loader.image }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(.quaternary)
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            }
            if item.kind == .video {
                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.white, .black.opacity(0.5))
            }
        }
        .frame(width: fill ? nil : 112, height: fill ? nil : 70)
        .frame(maxWidth: fill ? .infinity : nil)
        .aspectRatio(fill ? 1.6 : nil, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: "\(item.id)-\(generation)") { loader.image = await ThumbCache.load(item) }
    }
}

enum ThumbCache {
    private static let cache = NSCache<NSString, NSImage>()

    static func load(_ item: CaptureItem) async -> NSImage? {
        let key = item.id.uuidString as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let url = item.fileURL
        var cg: CGImage?
        switch item.kind {
        case .image:
            if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 840,
                ]
                cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
            }
        case .video:
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 840, height: 840)
            cg = try? await gen.image(at: .zero).image
        }
        guard let cg else { return nil }
        let img = NSImage(cgImage: cg, size: .zero)
        cache.setObject(img, forKey: key)
        return img
    }
}

struct SettingsView: View {
    @AppStorage("ziplineURL") private var server = ""
    @AppStorage("ziplineToken") private var token = ""
    @AppStorage("autoUpload") private var autoUpload = false
    @AppStorage("deleteFromZipline") private var deleteFromZipline = true
    @AppStorage("recordAudio") private var recordAudio = false
    @AppStorage("saveFolder") private var saveFolder = ""

    private var folderDisplay: String {
        let path = saveFolder.isEmpty ? HistoryStore.defaultCapturesDir.path : saveFolder
        return (path as NSString).abbreviatingWithTildeInPath
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose where Snapper saves new screenshots and recordings"
        panel.directoryURL = HistoryStore.capturesDir
        if panel.runModal() == .OK, let url = panel.url {
            saveFolder = url.path
        }
    }

    var body: some View {
        Form {
            Section("Zipline") {
                TextField("Server URL", text: $server, prompt: Text("https://zipline.example.com"))
                SecureField("Token", text: $token, prompt: Text("From your Zipline user settings"))
                Toggle("Upload automatically after each capture", isOn: $autoUpload)
                Toggle("Also delete from Zipline when deleting a capture", isOn: $deleteFromZipline)
            }
            Section("Recording") {
                Toggle("Record system audio", isOn: $recordAudio)
            }
            ShortcutsSection()
            Section("Save Location") {
                LabeledContent("Save captures to") {
                    HStack(spacing: 6) {
                        Text(folderDisplay)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                            .help(folderDisplay)
                        Button("Choose…") { chooseFolder() }
                    }
                }
                HStack {
                    Button("Show in Finder") {
                        let dir = HistoryStore.capturesDir
                        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(dir)
                    }
                    Spacer()
                    if !saveFolder.isEmpty {
                        Button("Use Default") { saveFolder = "" }
                    }
                }
                Text("Saved in a folder per month, e.g. 2026-10/2026-10-31-1793462400.png. Applies to new captures; existing ones stay where they are.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct MenuContent: View {
    @ObservedObject private var capture = CaptureController.shared
    @ObservedObject private var hotkeys = HotkeyManager.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Screenshot Region") { capture.takeScreenshot() }
            .keyboardShortcut(hotkeys.shortcuts[.screenshot]?.swiftUI)
            .disabled(capture.isRecording)
        Button(capture.isRecording ? "Stop Recording" : "Record Region") { capture.toggleRecording() }
            .keyboardShortcut(hotkeys.shortcuts[.record]?.swiftUI)
        Divider()
        Button("Show History") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        SettingsLink { Text("Settings…") }
            .keyboardShortcut(",")
        Divider()
        Button("Quit Snapper") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
