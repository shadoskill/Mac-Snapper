import AppKit
import Foundation

enum CaptureKind: String, Codable {
    case image, video
}

struct CaptureItem: Identifiable, Codable, Equatable {
    let id: UUID
    let fileName: String
    let kind: CaptureKind
    let date: Date
    var uploadedURL: String?
    /// Zipline file id (v4 servers only); used to delete the upload from the server.
    var uploadedID: String? = nil
    /// Full path of the file; older entries without it live in the default folder.
    var path: String? = nil

    var fileURL: URL {
        path.map { URL(fileURLWithPath: $0) } ?? HistoryStore.defaultCapturesDir.appendingPathComponent(fileName)
    }

    /// False when the file can't be reached right now (e.g. its network drive isn't connected).
    var isAvailable: Bool { FileManager.default.fileExists(atPath: fileURL.path) }

    /// True only when the file is really gone: its folder is reachable but the file isn't in it.
    /// If the folder itself is missing, the drive is probably just offline, so keep the entry.
    var isDeleted: Bool {
        let fm = FileManager.default
        return !fm.fileExists(atPath: fileURL.path)
            && fm.fileExists(atPath: fileURL.deletingLastPathComponent().path)
    }

    var fileSize: Int64 {
        (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int64) ?? 0
    }
}

@MainActor
final class HistoryStore: ObservableObject {
    static let shared = HistoryStore()

    nonisolated static let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Snapper", isDirectory: true)
    nonisolated static let defaultCapturesDir = baseDir.appendingPathComponent("Captures", isDirectory: true)

    /// Where new captures are saved (Settings → Save captures to).
    nonisolated static var capturesDir: URL {
        if let custom = UserDefaults.standard.string(forKey: "saveFolder"), !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return defaultCapturesDir
    }
    private static let historyFile = baseDir.appendingPathComponent("history.json")

    @Published private(set) var items: [CaptureItem] = []
    @Published var uploading: Set<UUID> = []
    /// Videos currently being stripped / converted.
    @Published var processing: Set<UUID> = []
    @Published var status: String?
    /// Bumped when a drive mounts/unmounts so rows re-check availability and reload thumbnails.
    @Published private(set) var volumeGeneration = 0

    private init() {
        try? FileManager.default.createDirectory(at: Self.defaultCapturesDir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: Self.historyFile),
           let decoded = try? JSONDecoder().decode([CaptureItem].self, from: data) {
            // Don't drop entries on an offline drive (e.g. a network share not yet mounted after login).
            items = decoded.filter { !$0.isDeleted }
        }
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { HistoryStore.shared.volumeGeneration += 1 }
            }
        }
    }

    /// New captures go into a month subfolder ("2026-10") and are named "2026-10-31-1793462400.png".
    nonisolated static func newFile(ext: String) -> (name: String, url: URL) {
        let now = Date()
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM"
        let dir = capturesDir.appendingPathComponent(f.string(from: now), isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        f.dateFormat = "yyyy-MM-dd"
        let stem = "\(f.string(from: now))-\(Int(now.timeIntervalSince1970))"
        var name = "\(stem).\(ext)"
        var n = 2
        while FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) {
            name = "\(stem)-\(n).\(ext)"
            n += 1
        }
        return (name, dir.appendingPathComponent(name))
    }

    func add(_ item: CaptureItem) {
        items.insert(item, at: 0)
        save()
    }

    /// Inserts `item` just above the entry with `id` (or at the top if it's gone).
    func insert(_ item: CaptureItem, before id: UUID) {
        items.insert(item, at: items.firstIndex { $0.id == id } ?? 0)
        save()
    }

    func delete(_ item: CaptureItem) {
        let fm = FileManager.default
        let url = item.fileURL
        if fm.fileExists(atPath: url.path) {
            do {
                try fm.trashItem(at: url, resultingItemURL: nil)
            } catch {
                // Network shares (SMB/NFS) usually have no Trash: offer a permanent delete like Finder does.
                let alert = NSAlert()
                alert.messageText = "Delete \u{201C}\(item.fileName)\u{201D} permanently?"
                alert.informativeText = "This location doesn't support the Trash, so the file can't be recovered."
                alert.alertStyle = .warning
                alert.addButton(withTitle: "Delete")
                alert.addButton(withTitle: "Cancel")
                alert.buttons[0].hasDestructiveAction = true
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                do {
                    try fm.removeItem(at: url)
                } catch {
                    flash("Couldn't delete file: \(error.localizedDescription)")
                    return
                }
            }
        }
        items.removeAll { $0.id == item.id }
        save()
        deleteFromZipline(item)
    }

    /// Removes the item's upload from Zipline too (Settings → "Also delete from Zipline").
    private func deleteFromZipline(_ item: CaptureItem) {
        guard let url = item.uploadedURL else { return }
        let d = UserDefaults.standard
        guard d.object(forKey: "deleteFromZipline") as? Bool ?? true else { return }
        let server = d.string(forKey: "ziplineURL")?.trimmingCharacters(in: .whitespaces) ?? ""
        let token = d.string(forKey: "ziplineToken")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !server.isEmpty, !token.isEmpty else {
            flash("Deleted locally — no Zipline server/token set, so the upload was kept.")
            return
        }
        Task {
            do {
                switch try await Zipline.delete(id: item.uploadedID, url: url, server: server, token: token) {
                case .deleted: flash("Deleted locally and from Zipline")
                case .notFound: flash("Deleted locally — file was already gone from Zipline")
                }
            } catch {
                flash("Deleted locally, but Zipline delete failed: \(error.localizedDescription)")
            }
        }
    }

    func setUploaded(_ id: UUID, url: String, serverID: String?) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].uploadedURL = url
        items[i].uploadedID = serverID
        save()
    }

    func flash(_ message: String) {
        status = message
        let current = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            if self?.status == current { self?.status = nil }
        }
    }

    func upload(_ item: CaptureItem) {
        let d = UserDefaults.standard
        let server = d.string(forKey: "ziplineURL")?.trimmingCharacters(in: .whitespaces) ?? ""
        let token = d.string(forKey: "ziplineToken")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !server.isEmpty, !token.isEmpty else {
            flash("Set your Zipline server and token in Settings first.")
            return
        }
        guard !uploading.contains(item.id) else { return }
        uploading.insert(item.id)
        Task {
            defer { uploading.remove(item.id) }
            do {
                let uploaded = try await Zipline.upload(file: item.fileURL, server: server, token: token)
                setUploaded(item.id, url: uploaded.url, serverID: uploaded.id)
                Clipboard.copyString(uploaded.url)
                NSSound(named: "Glass")?.play()
                flash("Uploaded — URL copied to clipboard")
            } catch {
                flash("Upload failed: \(error.localizedDescription)")
            }
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: Self.historyFile, options: .atomic)
        }
    }
}

enum Clipboard {
    /// Puts the file on the clipboard; images also go on as PNG/TIFF data so they paste into image editors.
    static func copyFile(_ item: CaptureItem) {
        let pb = NSPasteboard.general
        pb.clearContents()
        let entry = NSPasteboardItem()
        entry.setString(item.fileURL.absoluteString, forType: .fileURL)
        if item.kind == .image, let data = try? Data(contentsOf: item.fileURL) {
            entry.setData(data, forType: .png)
            if let tiff = NSImage(data: data)?.tiffRepresentation {
                entry.setData(tiff, forType: .tiff)
            }
        }
        pb.writeObjects([entry])
    }

    static func copyString(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
    }
}
