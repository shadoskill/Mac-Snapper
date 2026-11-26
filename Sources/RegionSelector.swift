import AppKit
import ScreenCaptureKit

/// The region the user picked.
struct RegionSelection {
    let screen: NSScreen
    /// Screen-local points, bottom-left origin (AppKit).
    let rect: CGRect
    /// The same region in `image` pixels, top-left origin.
    let pixelRect: CGRect
    /// Frozen capture of the whole screen taken when the selector opened.
    let image: CGImage?
    /// Image pixels per point.
    let scale: CGFloat
}

private struct PixelRect {
    var x0, y0, x1, y1: Int // top-left origin, x1/y1 exclusive
    var width: Int { x1 - x0 }
    var height: Int { y1 - y0 }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}

// MARK: - Region selector

/// Full-screen region picker drawn over a frozen capture of every display.
///
/// - Drag to select; Shift highlights the window under the cursor (click/Return to take it).
/// - Arrow keys move the cursor one pixel (Option: 10), Space/Return sets a corner, then finishes.
/// - A loupe follows the cursor; scroll to zoom, M toggles it.
/// - If another app (usually a game) pins or re-centres the cursor, the selector notices and
///   drives its own cursor from raw mouse deltas instead.
@MainActor
final class RegionSelector {
    enum Mode { case screenshot, record }

    private final class Display {
        let screen: NSScreen
        let frame: CGRect
        let image: CGImage?
        let scale: CGFloat
        let pixelWidth: Int
        let pixelHeight: Int
        var window: SelectorWindow?
        var view: SelectionView?

        init(screen: NSScreen, image: CGImage?) {
            self.screen = screen
            frame = screen.frame
            self.image = image
            if let image, frame.width > 0 {
                scale = CGFloat(image.width) / frame.width
            } else {
                scale = screen.backingScaleFactor
            }
            pixelWidth = image?.width ?? Int((frame.width * scale).rounded())
            pixelHeight = image?.height ?? Int((frame.height * scale).rounded())
        }

        /// Pixel containing a global point, clamped to this display.
        func pixel(at p: CGPoint) -> (x: Int, y: Int) {
            let x = Int(floor((p.x - frame.minX) * scale))
            let y = Int(floor((frame.maxY - p.y) * scale))
            return (min(max(x, 0), pixelWidth - 1), min(max(y, 0), pixelHeight - 1))
        }

        /// Global point at the centre of a pixel.
        func center(ofPixel x: Int, _ y: Int) -> CGPoint {
            CGPoint(x: frame.minX + (CGFloat(x) + 0.5) / scale, y: frame.maxY - (CGFloat(y) + 0.5) / scale)
        }

        /// Pixel rect → view-local points (bottom-left origin).
        func localRect(_ r: PixelRect) -> CGRect {
            CGRect(x: CGFloat(r.x0) / scale, y: frame.height - CGFloat(r.y1) / scale,
                   width: CGFloat(r.width) / scale, height: CGFloat(r.height) / scale)
        }

        /// Global AppKit rect → pixel rect on this display.
        func pixelRect(global r: CGRect) -> PixelRect? {
            let c = r.intersection(frame)
            guard !c.isNull, c.width >= 1, c.height >= 1 else { return nil }
            return PixelRect(x0: Int(((c.minX - frame.minX) * scale).rounded()),
                             y0: Int(((frame.maxY - c.maxY) * scale).rounded()),
                             x1: Int(((c.maxX - frame.minX) * scale).rounded()),
                             y1: Int(((frame.maxY - c.minY) * scale).rounded()))
        }
    }

    private let mode: Mode
    private let completion: (RegionSelection?) -> Void
    private var displays: [Display] = []
    private var windowRects: [CGRect] = [] // global AppKit coords, front to back
    private var done = false
    private var cursorHidden = false

    // Cursor tracking
    private var cursor = CGPoint.zero      // our cursor, global AppKit coords
    private var lastMouse = CGPoint.zero   // last real cursor position seen
    private var mismatches = 0
    private var decoupled = false          // following raw deltas because the real cursor is pinned

    // Selection state
    private var anchor: (display: Int, x: Int, y: Int)?
    private var dragging = false
    private var windowClick = false
    private var shift = false

    // Loupe
    private var magnifierOn = UserDefaults.standard.object(forKey: "magnifierEnabled") as? Bool ?? true
    private var zoom: CGFloat = {
        let z = UserDefaults.standard.double(forKey: "magnifierZoom")
        return z > 0 ? CGFloat(z) : 10
    }()

    init(mode: Mode, completion: @escaping (RegionSelection?) -> Void) {
        self.mode = mode
        self.completion = completion
    }

    func begin() {
        // Undo a game's mouse capture so the real cursor can move again.
        CGAssociateMouseAndMouseCursorPosition(1)
        windowRects = Self.visibleWindowRects()
        Task {
            let images = await Self.captureDisplays()
            guard !done else { return }
            present(images)
        }
    }

    private func present(_ images: [CGDirectDisplayID: CGImage]) {
        if mode == .screenshot && images.isEmpty {
            done = true
            HistoryStore.shared.flash("Couldn't capture the screen. Check Screen Recording permission for Snapper.")
            completion(nil)
            return
        }
        let hint = hintText()
        for screen in NSScreen.screens {
            let d = Display(screen: screen, image: screen.displayID.flatMap { images[$0] })
            let w = SelectorWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.handler = self
            // Shielding level sits above games that capture the display.
            w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = false
            w.isReleasedWhenClosed = false
            w.acceptsMouseMovedEvents = true
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let v = SelectionView(frame: CGRect(origin: .zero, size: screen.frame.size), image: d.image,
                                  backingScale: screen.backingScaleFactor, hint: hint)
            w.contentView = v
            w.setFrame(screen.frame, display: false)
            d.window = w
            d.view = v
            displays.append(d)
        }
        cursor = NSEvent.mouseLocation
        lastMouse = cursor
        shift = NSEvent.modifierFlags.contains(.shift)
        refresh()
        displays.forEach { $0.window?.orderFrontRegardless() }
        NSApp.activate(ignoringOtherApps: true)
        (displays.first { $0.frame.contains(cursor) } ?? displays.first)?.window?.makeKey()
        NSCursor.hide()
        cursorHidden = true
    }

    private func hintText() -> NSAttributedString {
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        center.lineSpacing = 3
        let s = NSMutableAttributedString(
            string: mode == .record ? "Drag to select a region to record\n" : "Drag to select a region to capture\n",
            attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .semibold),
                         .foregroundColor: NSColor.white, .paragraphStyle: center])
        s.append(NSAttributedString(
            string: "⇧ Shift: pick window  ·  ←↑↓→ move 1px (⌥ 10px)  ·  Space: set corner  ·  Scroll: zoom  ·  M: magnifier  ·  Esc: cancel",
            attributes: [.font: NSFont.systemFont(ofSize: 12),
                         .foregroundColor: NSColor.white.withAlphaComponent(0.8), .paragraphStyle: center]))
        return s
    }

    // MARK: Events

    /// Called by every selector window for every event. Returns true when consumed.
    fileprivate func handle(_ e: NSEvent) -> Bool {
        guard !done else { return true }
        switch e.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            track(e)
        case .leftMouseDown:
            e.window?.makeKey()
            if shift && anchor == nil {
                windowClick = true
            } else {
                setAnchor()
                dragging = true
            }
        case .leftMouseUp:
            if windowClick {
                windowClick = false
                if let h = highlight() { finish(h) }
            } else if dragging {
                dragging = false
                commit()
            }
        case .rightMouseDown:
            finish(nil)
        case .scrollWheel:
            zoom(by: e)
        case .flagsChanged:
            shift = e.modifierFlags.contains(.shift)
        case .keyDown:
            key(e)
        case .keyUp, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            return true
        default:
            return false
        }
        if !done { refresh() }
        return true
    }

    private func track(_ e: NSEvent) {
        let abs = e.window.map { $0.convertPoint(toScreen: e.locationInWindow) } ?? NSEvent.mouseLocation
        let delta = CGPoint(x: e.deltaX, y: -e.deltaY)
        let dlen = hypot(delta.x, delta.y)
        if !decoupled && dlen >= 2 {
            // The real cursor should move by roughly the event delta. If it repeatedly doesn't
            // (pinned or warped back by another app), switch to following deltas ourselves.
            let err = hypot(abs.x - lastMouse.x - delta.x, abs.y - lastMouse.y - delta.y)
            if err > max(2, dlen * 0.6) && !nearScreenEdge(abs) {
                mismatches += 1
                if mismatches >= 4 { decoupled = true }
            } else {
                mismatches = 0
            }
        }
        cursor = decoupled ? clampToScreens(CGPoint(x: cursor.x + delta.x, y: cursor.y + delta.y)) : abs
        lastMouse = abs
    }

    private func key(_ e: NSEvent) {
        switch e.keyCode {
        case 53: // Esc
            finish(nil)
        case 36, 76, 49: // Return, Enter, Space
            guard !e.isARepeat else { return }
            if shift && anchor == nil, let h = highlight() {
                finish(h)
            } else if anchor == nil {
                setAnchor()
            } else if !dragging {
                commit()
            }
        case 123: nudge(-1, 0, e)
        case 124: nudge(1, 0, e)
        case 125: nudge(0, 1, e)
        case 126: nudge(0, -1, e)
        default:
            if e.charactersIgnoringModifiers?.lowercased() == "m" {
                magnifierOn.toggle()
                UserDefaults.standard.set(magnifierOn, forKey: "magnifierEnabled")
            }
        }
    }

    private func nudge(_ dx: Int, _ dy: Int, _ e: NSEvent) {
        let step = e.modifierFlags.contains(.option) ? 10 : 1
        let i = anchor?.display ?? displayIndex(at: cursor)
        let d = displays[i]
        let p = d.pixel(at: cursor)
        let target = d.center(ofPixel: p.x + dx * step, p.y + dy * step)
        cursor = anchor != nil ? clamp(target, to: d.frame) : clampToScreens(target)
        if !decoupled { warp(to: cursor) }
    }

    private func zoom(by e: NSEvent) {
        let steps = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY / 8 : e.scrollingDeltaY
        guard steps != 0 else { return }
        zoom = min(max(zoom * pow(1.15, steps), 2), 48)
        UserDefaults.standard.set(Double(zoom), forKey: "magnifierZoom")
        if !magnifierOn {
            magnifierOn = true
            UserDefaults.standard.set(true, forKey: "magnifierEnabled")
        }
    }

    private func warp(to p: CGPoint) {
        guard let primary = NSScreen.screens.first else { return }
        CGWarpMouseCursorPosition(CGPoint(x: p.x, y: primary.frame.maxY - p.y))
        CGAssociateMouseAndMouseCursorPosition(1) // also clears the post-warp input freeze
        lastMouse = p
    }

    // MARK: Selection

    private func setAnchor() {
        let i = displayIndex(at: cursor)
        let p = displays[i].pixel(at: cursor)
        anchor = (i, p.x, p.y)
    }

    private func selection() -> (Int, PixelRect)? {
        guard let anchor else { return nil }
        let c = displays[anchor.display].pixel(at: cursor)
        return (anchor.display, PixelRect(x0: min(anchor.x, c.x), y0: min(anchor.y, c.y),
                                          x1: max(anchor.x, c.x) + 1, y1: max(anchor.y, c.y) + 1))
    }

    /// Window under the cursor (or the whole display over the desktop).
    private func highlight() -> (Int, PixelRect)? {
        let i = displayIndex(at: cursor)
        let d = displays[i]
        let rect = windowRects.first { $0.contains(cursor) } ?? d.frame
        return d.pixelRect(global: rect).map { (i, $0) }
    }

    private func commit() {
        guard let (i, r) = selection() else { return }
        let minSize = mode == .record ? 16 : 3
        if r.width >= minSize && r.height >= minSize {
            finish((i, r))
        } else {
            anchor = nil // a click, not a drag: start over
        }
    }

    private func finish(_ sel: (Int, PixelRect)?) {
        guard !done else { return }
        done = true
        if cursorHidden { NSCursor.unhide(); cursorHidden = false }
        for d in displays {
            d.window?.handler = nil
            d.window?.orderOut(nil)
        }
        let result = sel.map { i, r -> RegionSelection in
            let d = displays[i]
            return RegionSelection(screen: d.screen, rect: d.localRect(r),
                                   pixelRect: CGRect(x: r.x0, y: r.y0, width: r.width, height: r.height),
                                   image: d.image, scale: d.scale)
        }
        displays = []
        completion(result)
    }

    private func refresh() {
        let sel = selection()
        let hl = (shift && anchor == nil) ? highlight() : nil
        let sizeRect = sel ?? hl
        let ci = displayIndex(at: cursor)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, d) in displays.enumerated() {
            guard let v = d.view else { continue }
            let p = d.pixel(at: cursor)
            let c = d.center(ofPixel: p.x, p.y)
            v.update(selection: sel.flatMap { $0.0 == i ? d.localRect($0.1) : nil },
                     highlight: hl.flatMap { $0.0 == i ? d.localRect($0.1) : nil },
                     sizeText: sizeRect.flatMap { $0.0 == i ? "\($0.1.width) × \($0.1.height)" : nil },
                     cursor: i == ci ? CGPoint(x: c.x - d.frame.minX, y: c.y - d.frame.minY) : nil,
                     pixel: p, magnifier: magnifierOn, zoom: zoom,
                     showHint: anchor == nil && !shift)
        }
        CATransaction.commit()
    }

    // MARK: Geometry helpers

    private func displayIndex(at p: CGPoint) -> Int {
        if let i = displays.firstIndex(where: { $0.frame.contains(p) }) { return i }
        var best = 0, bestDist = CGFloat.infinity
        for (i, d) in displays.enumerated() {
            let q = clamp(p, to: d.frame)
            let dist = hypot(q.x - p.x, q.y - p.y)
            if dist < bestDist { best = i; bestDist = dist }
        }
        return best
    }

    private func clamp(_ p: CGPoint, to f: CGRect) -> CGPoint {
        CGPoint(x: min(max(p.x, f.minX), f.maxX - 0.01), y: min(max(p.y, f.minY + 0.01), f.maxY))
    }

    private func clampToScreens(_ p: CGPoint) -> CGPoint {
        if displays.contains(where: { $0.frame.contains(p) }) || displays.isEmpty { return p }
        return clamp(p, to: displays[displayIndex(at: p)].frame)
    }

    private func nearScreenEdge(_ p: CGPoint) -> Bool {
        NSScreen.screens.contains { s in
            let f = s.frame.insetBy(dx: -1, dy: -1)
            guard f.contains(p) else { return false }
            return p.x - f.minX < 3 || f.maxX - p.x < 3 || p.y - f.minY < 3 || f.maxY - p.y < 3
        }
    }

    // MARK: Snapshot of the screen

    private static func captureDisplays() async -> [CGDirectDisplayID: CGImage] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        else { return [:] }
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        var out: [CGDirectDisplayID: CGImage] = [:]
        for display in content.displays {
            guard let screen = NSScreen.screens.first(where: { $0.displayID == display.displayID }) else { continue }
            let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
            let cfg = SCStreamConfiguration()
            let scale = screen.backingScaleFactor
            cfg.width = Int(screen.frame.width * scale)
            cfg.height = Int(screen.frame.height * scale)
            cfg.showsCursor = false
            cfg.captureResolution = .best
            if let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) {
                out[display.displayID] = img
            }
        }
        return out
    }

    /// Normal app windows on screen, front to back, in global AppKit coordinates.
    private static func visibleWindowRects() -> [CGRect] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]],
              let primary = NSScreen.screens.first else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        return list.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  (info[kCGWindowOwnerPID as String] as? Int).map({ pid_t($0) }) != me,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  r.width >= 40, r.height >= 40 else { return nil }
            return CGRect(x: r.minX, y: primary.frame.maxY - r.maxY, width: r.width, height: r.height)
        }
    }
}

// MARK: - Windows & views

private final class SelectorWindow: NSWindow {
    weak var handler: RegionSelector?
    override var canBecomeKey: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if let handler, handler.handle(event) { return }
        super.sendEvent(event)
    }
}

private final class SelectionView: NSView {
    private let host = NSView()
    private let backdrop = CALayer()
    private let dim = CAShapeLayer()
    private let windowHighlight = CAShapeLayer()
    private let outline = CAShapeLayer()
    private let sizeBadge = BadgeView()
    private let hintBadge = BadgeView()
    private let magnifier: MagnifierView
    private let crosshair = CrosshairView()

    init(frame: CGRect, image: CGImage?, backingScale: CGFloat, hint: NSAttributedString) {
        magnifier = MagnifierView(image: image)
        super.init(frame: frame)
        wantsLayer = true

        host.frame = bounds
        host.wantsLayer = true
        addSubview(host)
        let root = host.layer!

        backdrop.frame = bounds
        backdrop.contents = image
        backdrop.contentsGravity = .resize

        dim.frame = bounds
        dim.fillRule = .evenOdd
        dim.fillColor = NSColor.black.withAlphaComponent(0.4).cgColor

        windowHighlight.frame = bounds
        windowHighlight.fillColor = NSColor.systemBlue.withAlphaComponent(0.15).cgColor
        windowHighlight.strokeColor = NSColor.systemBlue.cgColor
        windowHighlight.lineWidth = 2

        outline.frame = bounds
        outline.fillColor = nil
        outline.strokeColor = NSColor.white.cgColor
        outline.lineWidth = 1

        for l in [backdrop, dim, windowHighlight, outline] {
            l.contentsScale = backingScale
            root.addSublayer(l)
        }

        hintBadge.set(hint)
        hintBadge.setFrameOrigin(CGPoint(x: (bounds.width - hintBadge.frame.width) / 2,
                                         y: bounds.maxY - hintBadge.frame.height - 70))
        addSubview(hintBadge)
        addSubview(sizeBadge)
        addSubview(magnifier)
        addSubview(crosshair)
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(selection: CGRect?, highlight: CGRect?, sizeText: String?, cursor: CGPoint?,
                pixel: (x: Int, y: Int), magnifier on: Bool, zoom: CGFloat, showHint: Bool) {
        let path = CGMutablePath()
        path.addRect(bounds)
        if let hole = selection ?? highlight { path.addRect(hole) }
        dim.path = path
        outline.path = selection.map { CGPath(rect: $0.insetBy(dx: -0.5, dy: -0.5), transform: nil) }
        windowHighlight.path = highlight.map { CGPath(rect: $0.insetBy(dx: 1, dy: 1), transform: nil) }

        if let r = selection ?? highlight, let sizeText {
            sizeBadge.set(NSAttributedString(string: sizeText, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white,
            ]))
            let s = sizeBadge.frame.size
            var o = CGPoint(x: r.minX, y: r.minY - s.height - 6)
            if o.y < 4 { o = CGPoint(x: r.minX + 6, y: r.minY + 6) }
            o.x = min(max(o.x, 4), bounds.maxX - s.width - 4)
            sizeBadge.setFrameOrigin(o)
            sizeBadge.isHidden = false
        } else {
            sizeBadge.isHidden = true
        }

        hintBadge.isHidden = !showHint

        if let cursor {
            crosshair.isHidden = false
            crosshair.place(at: cursor)
            magnifier.isHidden = !on
            if on {
                magnifier.configure(pixel: pixel, zoom: zoom)
                magnifier.place(at: cursor, within: bounds)
            }
        } else {
            crosshair.isHidden = true
            magnifier.isHidden = true
        }
    }
}

private final class BadgeView: NSView {
    private var text = NSAttributedString()

    func set(_ t: NSAttributedString) {
        guard t != text else { return }
        text = t
        let b = t.boundingRect(with: CGSize(width: 4000, height: 4000), options: [.usesLineFragmentOrigin])
        setFrameSize(CGSize(width: ceil(b.width) + 20, height: ceil(b.height) + 10))
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        text.draw(with: bounds.insetBy(dx: 10, dy: 5), options: [.usesLineFragmentOrigin])
    }
}

/// Crosshair drawn at the cursor (the real cursor is hidden while selecting).
private final class CrosshairView: NSView {
    init() { super.init(frame: CGRect(x: 0, y: 0, width: 30, height: 30)) }

    required init?(coder: NSCoder) { fatalError() }

    func place(at p: CGPoint) {
        setFrameOrigin(CGPoint(x: p.x - bounds.midX, y: p.y - bounds.midY))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        for (color, width) in [(NSColor.black.withAlphaComponent(0.6), CGFloat(3)), (NSColor.white, CGFloat(1))] {
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(width)
            for (a, b) in [(-12.0, -3.0), (3.0, 12.0)] {
                ctx.move(to: CGPoint(x: c.x + a, y: c.y)); ctx.addLine(to: CGPoint(x: c.x + b, y: c.y))
                ctx.move(to: CGPoint(x: c.x, y: c.y + a)); ctx.addLine(to: CGPoint(x: c.x, y: c.y + b))
            }
            ctx.strokePath()
        }
    }
}

/// Circular loupe sitting up-left of the cursor (cursor at its bottom-right), showing the frozen screen's pixels.
private final class MagnifierView: NSView {
    private static let diameter: CGFloat = 140
    private static let pad: CGFloat = 4
    private static let infoHeight: CGFloat = 22
    /// Space between the cursor and the loupe, clear of the crosshair arms.
    private static let gap: CGFloat = 14

    private let image: CGImage?
    private var pixel = (x: 0, y: 0)
    private var zoom: CGFloat = 10

    init(image: CGImage?) {
        self.image = image
        let w = Self.diameter + Self.pad * 2
        super.init(frame: CGRect(x: 0, y: 0, width: w, height: w + Self.infoHeight + 6))
    }

    required init?(coder: NSCoder) { fatalError() }

    private var circleCenter: CGPoint {
        CGPoint(x: bounds.midX, y: bounds.maxY - Self.pad - Self.diameter / 2)
    }

    /// Puts the loupe above and left of the cursor; flips to the other side near the screen's left/top edge.
    func place(at p: CGPoint, within area: CGRect) {
        let s = frame.size, g = Self.gap
        var o = CGPoint(x: p.x - g - s.width, y: p.y + g)
        if o.x < area.minX { o.x = p.x + g }
        if o.y + s.height > area.maxY { o.y = p.y - g - s.height }
        setFrameOrigin(o)
    }

    func configure(pixel p: (x: Int, y: Int), zoom z: CGFloat) {
        guard p != pixel || z != zoom else { return }
        pixel = p
        zoom = z
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let c = circleCenter
        guard let image else { return }

        let d = Self.diameter
        let circle = CGRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d)
        let px = CGFloat(pixel.x), py = CGFloat(pixel.y)

        ctx.saveGState()
        ctx.addEllipse(in: circle)
        ctx.clip()
        ctx.setFillColor(NSColor(white: 0.12, alpha: 1).cgColor)
        ctx.fill(circle)

        // Pixels around the cursor, nearest-neighbour scaled.
        let half = Int(ceil(d / zoom / 2)) + 1
        let src = CGRect(x: pixel.x - half, y: pixel.y - half, width: half * 2 + 1, height: half * 2 + 1)
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        if !src.isNull, let crop = image.cropping(to: src) {
            ctx.interpolationQuality = .none
            let top = c.y + (py + 0.5 - src.minY) * zoom
            ctx.draw(crop, in: CGRect(x: c.x + (src.minX - px - 0.5) * zoom, y: top - src.height * zoom,
                                      width: src.width * zoom, height: src.height * zoom))
        }

        // Pixel grid.
        if zoom >= 6 {
            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.2).cgColor)
            ctx.setLineWidth(0.5)
            for k in -(half + 1)...(half + 1) {
                let x = c.x - zoom / 2 + CGFloat(k) * zoom
                let y = c.y - zoom / 2 + CGFloat(k) * zoom
                ctx.move(to: CGPoint(x: x, y: circle.minY)); ctx.addLine(to: CGPoint(x: x, y: circle.maxY))
                ctx.move(to: CGPoint(x: circle.minX, y: y)); ctx.addLine(to: CGPoint(x: circle.maxX, y: y))
            }
            ctx.strokePath()
        }

        // Row/column guides and the target pixel.
        ctx.setFillColor(NSColor.systemBlue.withAlphaComponent(0.14).cgColor)
        ctx.fill(CGRect(x: c.x - zoom / 2, y: circle.minY, width: zoom, height: d))
        ctx.fill(CGRect(x: circle.minX, y: c.y - zoom / 2, width: d, height: zoom))
        let box = CGRect(x: c.x - zoom / 2, y: c.y - zoom / 2, width: zoom, height: zoom)
        ctx.setStrokeColor(NSColor.black.cgColor)
        ctx.setLineWidth(1)
        ctx.stroke(box.insetBy(dx: -1.5, dy: -1.5))
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.stroke(box.insetBy(dx: -0.5, dy: -0.5))
        ctx.restoreGState()

        // Ring.
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.45).cgColor)
        ctx.setLineWidth(1)
        ctx.strokeEllipse(in: circle.insetBy(dx: -2.5, dy: -2.5))
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(2)
        ctx.strokeEllipse(in: circle.insetBy(dx: -1, dy: -1))

        drawInfo(ctx, below: circle)
    }

    private func drawInfo(_ ctx: CGContext, below circle: CGRect) {
        var text = "\(pixel.x), \(pixel.y)"
        var swatch: NSColor?
        if let (color, hex) = pixelColor() {
            text += "   \(hex)"
            swatch = color
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let swatchW: CGFloat = swatch == nil ? 0 : 16
        let w = size.width + swatchW + 14
        let bg = CGRect(x: circle.midX - w / 2, y: circle.minY - Self.infoHeight - 6, width: w, height: Self.infoHeight)
        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 5, yRadius: 5).fill()
        if let swatch {
            let s = CGRect(x: bg.minX + 7, y: bg.midY - 5, width: 10, height: 10)
            swatch.setFill()
            s.fill()
            NSColor.white.withAlphaComponent(0.7).setStroke()
            NSBezierPath(rect: s.insetBy(dx: -0.5, dy: -0.5)).stroke()
        }
        (text as NSString).draw(at: CGPoint(x: bg.minX + 7 + swatchW, y: bg.midY - size.height / 2), withAttributes: attrs)
    }

    private func pixelColor() -> (NSColor, String)? {
        guard let image, let one = image.cropping(to: CGRect(x: pixel.x, y: pixel.y, width: 1, height: 1)),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var px: [UInt8] = [0, 0, 0, 0]
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.draw(one, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard ok else { return nil }
        let color = NSColor(srgbRed: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)
        return (color, String(format: "#%02X%02X%02X", px[0], px[1], px[2]))
    }
}
