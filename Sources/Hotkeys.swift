import AppKit
import Carbon
import SwiftUI

enum HotkeyAction: String, CaseIterable, Identifiable {
    case screenshot, record

    var id: String { rawValue }
    var hotKeyID: UInt32 { self == .screenshot ? 1 : 2 }

    var title: String {
        switch self {
        case .screenshot: return "Screenshot"
        case .record: return "Start / stop recording"
        }
    }

    var defaultShortcut: Shortcut {
        switch self {
        case .screenshot: return Shortcut(keyCode: UInt32(kVK_ANSI_S), modifiers: [.control, .option], key: "S")
        case .record: return Shortcut(keyCode: UInt32(kVK_ANSI_R), modifiers: [.control, .option], key: "R")
        }
    }

    @MainActor func perform() {
        switch self {
        case .screenshot: CaptureController.shared.takeScreenshot()
        case .record: CaptureController.shared.toggleRecording()
        }
    }
}

struct Shortcut: Codable, Equatable {
    var keyCode: UInt32
    var modifierRaw: UInt
    var key: String

    init(keyCode: UInt32, modifiers: NSEvent.ModifierFlags, key: String) {
        self.keyCode = keyCode
        self.modifierRaw = modifiers.intersection([.command, .control, .option, .shift]).rawValue
        self.key = key
    }

    var modifiers: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifierRaw) }

    var display: String {
        var s = ""
        if modifiers.contains(.control) { s += "⌃" }
        if modifiers.contains(.option) { s += "⌥" }
        if modifiers.contains(.shift) { s += "⇧" }
        if modifiers.contains(.command) { s += "⌘" }
        return s + key
    }

    var carbonModifiers: UInt32 {
        var m = 0
        if modifiers.contains(.command) { m |= cmdKey }
        if modifiers.contains(.control) { m |= controlKey }
        if modifiers.contains(.option) { m |= optionKey }
        if modifiers.contains(.shift) { m |= shiftKey }
        return UInt32(m)
    }

    /// For showing the shortcut next to menu items (single-character keys only).
    var swiftUI: KeyboardShortcut? {
        guard key.count == 1, let c = key.lowercased().first else { return nil }
        var m: SwiftUI.EventModifiers = []
        if modifiers.contains(.command) { m.insert(.command) }
        if modifiers.contains(.control) { m.insert(.control) }
        if modifiers.contains(.option) { m.insert(.option) }
        if modifiers.contains(.shift) { m.insert(.shift) }
        return KeyboardShortcut(KeyEquivalent(c), modifiers: m)
    }

    var isFunctionKey: Bool { Self.functionKeys[keyCode] != nil }

    private static let functionKeys: [UInt32: String] = [
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15",
    ]
    private static let specialKeys: [UInt32: String] = [
        49: "Space", 36: "↩", 48: "⇥", 51: "⌫", 117: "⌦", 53: "⎋",
        123: "←", 124: "→", 125: "↓", 126: "↑", 115: "↖", 119: "↘", 116: "⇞", 121: "⇟",
    ]

    init?(event: NSEvent) {
        let code = UInt32(event.keyCode)
        let name: String
        if let f = Self.functionKeys[code] ?? Self.specialKeys[code] {
            name = f
        } else if let chars = event.characters(byApplyingModifiers: []), !chars.isEmpty {
            name = chars.uppercased()
        } else {
            return nil
        }
        self.init(keyCode: code, modifiers: event.modifierFlags, key: name)
    }
}

/// Global hotkeys via Carbon (works without Accessibility permission), persisted in UserDefaults.
@MainActor
final class HotkeyManager: ObservableObject {
    static let shared = HotkeyManager()

    @Published private(set) var shortcuts: [HotkeyAction: Shortcut] = [:]
    /// Actions whose shortcut couldn't be registered (usually taken by another app).
    @Published private(set) var failed: Set<HotkeyAction> = []

    private var refs: [HotkeyAction: EventHotKeyRef] = [:]
    private var handlerInstalled = false

    private init() {
        for action in HotkeyAction.allCases {
            let key = "hotkey.\(action.rawValue)"
            if let data = UserDefaults.standard.data(forKey: key) {
                // Empty data means the user cleared it.
                shortcuts[action] = try? JSONDecoder().decode(Shortcut.self, from: data)
            } else {
                shortcuts[action] = action.defaultShortcut
            }
        }
    }

    func start() {
        installHandler()
        registerAll()
    }

    func set(_ shortcut: Shortcut?, for action: HotkeyAction) {
        // One shortcut can only belong to one action.
        if let shortcut {
            for other in HotkeyAction.allCases where other != action && shortcuts[other] == shortcut {
                shortcuts[other] = nil
                persist(other)
            }
        }
        shortcuts[action] = shortcut
        persist(action)
        registerAll()
    }

    func resetToDefaults() {
        for action in HotkeyAction.allCases {
            shortcuts[action] = action.defaultShortcut
            UserDefaults.standard.removeObject(forKey: "hotkey.\(action.rawValue)")
        }
        registerAll()
    }

    /// Temporarily drop all hotkeys (while recording a new one, so the old combo doesn't fire).
    func suspend() { unregisterAll() }
    func resume() { registerAll() }

    private func persist(_ action: HotkeyAction) {
        let data = shortcuts[action].flatMap { try? JSONEncoder().encode($0) } ?? Data()
        UserDefaults.standard.set(data, forKey: "hotkey.\(action.rawValue)")
    }

    private func unregisterAll() {
        refs.values.forEach { UnregisterEventHotKey($0) }
        refs = [:]
    }

    private func registerAll() {
        unregisterAll()
        var failures: Set<HotkeyAction> = []
        for action in HotkeyAction.allCases {
            guard let s = shortcuts[action] else { continue }
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(s.keyCode, s.carbonModifiers,
                                             EventHotKeyID(signature: OSType(0x534E_4150), id: action.hotKeyID),
                                             GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref { refs[action] = ref } else { failures.insert(action) }
        }
        failed = failures
    }

    private func installHandler() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            if let action = HotkeyAction.allCases.first(where: { $0.hotKeyID == hk.id }) {
                Task { @MainActor in action.perform() }
            }
            return noErr
        }, 1, &spec, nil, nil)
    }
}

/// Captures the next key combo pressed while the Settings window is focused.
@MainActor
final class ShortcutRecorder: ObservableObject {
    @Published private(set) var recording: HotkeyAction?
    private var monitor: Any?

    func toggle(_ action: HotkeyAction) {
        if recording == action { stop() } else { start(action) }
    }

    func start(_ action: HotkeyAction) {
        stop()
        recording = action
        HotkeyManager.shared.suspend()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handle(event)
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording != nil {
            recording = nil
            HotkeyManager.shared.resume()
        }
    }

    private func handle(_ event: NSEvent) {
        guard let action = recording else { return }
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if mods.isEmpty && event.keyCode == 53 { stop(); return } // Esc cancels
        if mods.isEmpty && (event.keyCode == 51 || event.keyCode == 117) { // Delete clears
            HotkeyManager.shared.set(nil, for: action)
            stop()
            return
        }
        guard let shortcut = Shortcut(event: event),
              shortcut.isFunctionKey || !mods.subtracting(.shift).isEmpty else {
            NSSound.beep() // needs ⌘, ⌃ or ⌥ (F-keys are fine alone)
            return
        }
        HotkeyManager.shared.set(shortcut, for: action)
        stop()
    }
}

struct ShortcutsSection: View {
    @ObservedObject private var hotkeys = HotkeyManager.shared
    @StateObject private var recorder = ShortcutRecorder()

    var body: some View {
        Section {
            ForEach(HotkeyAction.allCases) { action in
                LabeledContent(action.title) {
                    HStack(spacing: 6) {
                        if hotkeys.failed.contains(action) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.yellow)
                                .help("This shortcut is already in use by another app or by macOS")
                        }
                        Button {
                            recorder.toggle(action)
                        } label: {
                            Text(recorder.recording == action ? "Press shortcut…" : (hotkeys.shortcuts[action]?.display ?? "None"))
                                .font(.body.monospaced())
                                .frame(minWidth: 110)
                        }
                        Button {
                            hotkeys.set(nil, for: action)
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("Clear shortcut")
                        .opacity(hotkeys.shortcuts[action] == nil ? 0 : 1)
                    }
                }
            }
            HStack {
                Text("Click a shortcut, then press the new keys. Esc cancels, Delete clears.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset") {
                    recorder.stop()
                    hotkeys.resetToDefaults()
                }
                .controlSize(.small)
            }
        } header: {
            Text("Shortcuts")
        }
        .onDisappear { recorder.stop() }
    }
}
