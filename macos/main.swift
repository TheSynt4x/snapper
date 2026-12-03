// Snapper for macOS — port of the Quickshell screenshot (linux/shell.qml) and recorder (linux/record.qml).
// Menu bar app.
//
// Screenshot (⌘⇧2 / tap Right Option): freeze the screen, drag a region, draw on it.
//   Ctrl+C or Enter copies, Ctrl+S saves to ~/Pictures/Screenshots and copies, Esc or right click cancels.
// Recorder (⌃⌘⇧2 / Ctrl + tap Right Option): drag a region or Ctrl+A for the whole screen, 3-2-1, record.
//   Region recordings keep the rest dimmed with a time/stop/delete pill; whole-screen ones show nothing.
//   The same key stops it. Saved as WebM to ~/Movies/Recordings and put on the clipboard to paste-attach.

import AppKit
import AVFoundation
import Carbon.HIToolbox
import ScreenCaptureKit
import ServiceManagement
import UserNotifications

// MARK: - Config & theme

extension NSColor {
    convenience init(hex: String) {
        let v = UInt32(hex.dropFirst(), radix: 16) ?? 0
        self.init(srgbRed: CGFloat(v >> 16 & 0xff) / 255, green: CGFloat(v >> 8 & 0xff) / 255, blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }
}

enum Config {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let shotDir = home.appendingPathComponent("Pictures/Screenshots")
    static let movieDir = home.appendingPathComponent("Movies/Recordings")
    static let shotKey = UInt32(kVK_ANSI_2), shotMods = UInt32(cmdKey | shiftKey)
    static let recordKey = UInt32(kVK_ANSI_2), recordMods = UInt32(controlKey | cmdKey | shiftKey)
    static let swatches = ["#ff3b30", "#ff9500", "#ffcc00", "#34c759", "#0a84ff", "#bf5af2", "#ffffff", "#000000"].map(NSColor.init(hex:))
    static var ffmpeg: String? {
        ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f.string(from: Date())
    }
}

enum Theme {
    static let bar = NSColor(hex: "#1c1c1e")
    static let line = NSColor(hex: "#3a3a3c")
    static let accent = NSColor(hex: "#0a84ff")
    static let shade = NSColor.black.withAlphaComponent(0.45)
}

// MARK: - Global hotkey (Carbon, no Accessibility permission needed)

final class HotKey {
    private static var handlers: [UInt32: () -> Void] = [:]
    private static var installed = false
    private var ref: EventHotKeyRef?

    init(keyCode: UInt32, modifiers: UInt32, id: UInt32, handler: @escaping () -> Void) {
        HotKey.handlers[id] = handler
        if !HotKey.installed {
            HotKey.installed = true
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var hk = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
                DispatchQueue.main.async { HotKey.handlers[hk.id]?() }
                return noErr
            }, 1, &spec, nil, nil)
        }
        RegisterEventHotKey(keyCode, modifiers, EventHotKeyID(signature: OSType(0x534E_5052), id: id),
                            GetApplicationEventTarget(), 0, &ref)
    }
}

// MARK: - Small on-screen message (fallback when notifications are off, and "Encoding…")

enum Toast {
    private static var window: NSWindow?

    static func show(_ text: String, seconds: Double = 2) {
        window?.orderOut(nil)
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13)
        label.textColor = .white
        label.sizeToFit()
        let size = NSSize(width: label.frame.width + 28, height: label.frame.height + 16)
        let bg = rounded(NSView(frame: NSRect(origin: .zero, size: size)), Theme.bar, radius: 8, border: Theme.line)
        label.frame.origin = NSPoint(x: 14, y: 8)
        bg.addSubview(label)
        let vf = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let w = NSWindow(contentRect: NSRect(x: vf.midX - size.width / 2, y: vf.minY + 80, width: size.width, height: size.height),
                         styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.level = .statusBar
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        w.contentView = bg
        w.orderFrontRegardless()
        window = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { hide(w) }
    }

    static func hide(_ w: NSWindow? = nil) {
        if w == nil || window === w { window?.orderOut(nil); window = nil }
    }
}

@discardableResult
func rounded<V: NSView>(_ v: V, _ color: NSColor, radius: CGFloat, border: NSColor? = nil) -> V {
    v.wantsLayer = true
    v.layer?.backgroundColor = color.cgColor
    v.layer?.cornerRadius = radius
    if let border { v.layer?.borderColor = border.cgColor; v.layer?.borderWidth = 1 }
    return v
}

// MARK: - Notifications (thumbnail; recordings get Open / Show in folder)

final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    private static var allowed = false

    static func setup() {
        let c = UNUserNotificationCenter.current()
        c.delegate = shared
        c.setNotificationCategories([UNNotificationCategory(
            identifier: "recording",
            actions: [UNNotificationAction(identifier: "open", title: "Open"),
                      UNNotificationAction(identifier: "folder", title: "Show in folder")],
            intentIdentifiers: [])])
        c.requestAuthorization(options: [.alert, .sound]) { ok, _ in allowed = ok }
    }

    static func post(_ title: String, _ body: String = "", image: CGImage? = nil, file: URL? = nil, actions: Bool = false) {
        guard allowed else { Toast.show(body.isEmpty ? title : "\(title) — \(body)", seconds: 3); return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if actions { content.categoryIdentifier = "recording" }
        if let file { content.userInfo["file"] = file.path }
        if let image, let png = Output.png(image) {
            // the attachment file is moved into the notification store, so it gets its own copy
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            if (try? png.write(to: tmp)) != nil, let a = try? UNNotificationAttachment(identifier: "thumb", url: tmp) {
                content.attachments = [a]
            }
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let path = response.notification.request.content.userInfo["file"] as? String
        let action = response.actionIdentifier
        DispatchQueue.main.async {
            guard let path, FileManager.default.fileExists(atPath: path) else { return }
            let url = URL(fileURLWithPath: path)
            if action == "folder" { NSWorkspace.shared.activateFileViewerSelecting([url]) } else { NSWorkspace.shared.open(url) }
        }
        done()
    }
}

// MARK: - Screenshot output

enum Output {
    static func png(_ img: CGImage) -> Data? { NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) }

    private static func clipboard(_ img: CGImage, _ data: Data) {
        let pb = NSPasteboard.general
        pb.declareTypes([.png, .tiff], owner: nil)
        pb.setData(data, forType: .png)
        if let tiff = NSBitmapImageRep(cgImage: img).tiffRepresentation { pb.setData(tiff, forType: .tiff) }
    }

    /// Ctrl+C / Enter: clipboard only. Ctrl+S: also keep a file in ~/Pictures/Screenshots.
    static func finish(_ img: CGImage, save: Bool) {
        guard let data = png(img) else { return }
        clipboard(img, data)
        let fm = FileManager.default
        let path = save ? Config.shotDir.appendingPathComponent(Config.stamp() + ".png")
                        : fm.temporaryDirectory.appendingPathComponent("screenshot-\(Int(Date().timeIntervalSince1970)).png")
        try? fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? data.write(to: path)) != nil else { Toast.show("Could not write \(path.path)", seconds: 3); return }
        if save { Notifier.post("Screenshot saved", "\(path.lastPathComponent) · copied to clipboard", image: img, file: path) }
        else { Notifier.post("Screenshot copied", image: img, file: path) }
    }
}

// MARK: - Shapes

enum Tool: String, CaseIterable {
    case pen, line, arrow, rect, ellipse, marker, text

    var icon: String {
        switch self {
        case .pen: return "pencil"
        case .line: return "line.diagonal"
        case .arrow: return "arrow.up.right"
        case .rect: return "square"
        case .ellipse: return "circle"
        case .marker: return "highlighter"
        case .text: return "textformat"
        }
    }
    var tip: String { self == .rect ? "Rectangle" : rawValue.capitalized }
    var key: String { String(rawValue.prefix(1)) }
}

struct Shape {
    var tool: Tool
    var color: NSColor
    var size: CGFloat
    var points: [CGPoint]          // pen/marker: the stroke; others: [start, end]; text: [top-left]
    var text = ""

    static func font(_ size: CGFloat) -> NSFont { .boldSystemFont(ofSize: size * 4 + 12) }

    var box: CGRect {
        guard let a = points.first, let b = points.last else { return .zero }
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    func draw() {
        let path = NSBezierPath()
        path.lineWidth = size
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        color.set()
        switch tool {
        case .pen, .marker:
            guard let first = points.first else { return }
            path.move(to: first)
            points.dropFirst().forEach { path.line(to: $0) }
            if points.count == 1 { path.line(to: CGPoint(x: first.x + 0.1, y: first.y)) }
            if tool == .marker {
                path.lineWidth = size * 5 + 6
                path.lineCapStyle = .square
                color.withAlphaComponent(0.4).set()
            }
            path.stroke()
        case .line:
            path.move(to: points[0]); path.line(to: points[1]); path.stroke()
        case .arrow:
            let a = points[0], b = points[1]
            let ang = atan2(b.y - a.y, b.x - a.x)
            let head = min(hypot(b.x - a.x, b.y - a.y), size * 4 + 10)
            path.move(to: a)
            path.line(to: CGPoint(x: b.x - head * 0.8 * cos(ang), y: b.y - head * 0.8 * sin(ang)))
            path.stroke()
            let tip = NSBezierPath()
            tip.move(to: b)
            tip.line(to: CGPoint(x: b.x - head * cos(ang - 0.45), y: b.y - head * sin(ang - 0.45)))
            tip.line(to: CGPoint(x: b.x - head * cos(ang + 0.45), y: b.y - head * sin(ang + 0.45)))
            tip.close()
            tip.fill()
        case .rect:
            let p = NSBezierPath(rect: box); p.lineWidth = size; p.lineJoinStyle = .round; p.stroke()
        case .ellipse:
            let p = NSBezierPath(ovalIn: box); p.lineWidth = size; p.stroke()
        case .text:
            let s = NSAttributedString(string: text, attributes: [.font: Shape.font(size), .foregroundColor: color])
            s.draw(at: CGPoint(x: points[0].x, y: points[0].y - s.size().height))
        }
    }
}

/// Drawing settings shared by every screen's overlay, reset for each capture.
enum Pen {
    static var tool: Tool?
    static var color = Config.swatches[0]
    static var size: CGFloat = 3
    static func reset() { tool = nil; color = Config.swatches[0]; size = 3 }
}

// MARK: - Toolbar pieces (dark bars, 32pt buttons, blue when active, tooltip on hover)

class HoverButton: NSButton {
    var tip = ""
    var tipBeside = false
    var onHover: ((HoverButton, Bool) -> Void)?
    var hovering = false

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self))
        super.updateTrackingAreas()
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true; onHover?(self, true) }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true; onHover?(self, false) }
    override func cursorUpdate(with event: NSEvent) { NSCursor.pointingHand.set() }
}

final class IconButton: HoverButton {
    var symbol = ""
    var active = false { didSet { needsDisplay = true } }
    var round = false   // recorder pill buttons are circles

    override func draw(_ dirtyRect: NSRect) {
        let fill: NSColor? = active ? Theme.accent : hovering ? Theme.line : nil
        if let fill {
            fill.setFill()
            let r = round ? bounds.height / 2 : 6
            NSBezierPath(roundedRect: bounds, xRadius: r, yRadius: r).fill()
        }
        let cfg = NSImage.SymbolConfiguration(pointSize: round ? 14 : 16, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        guard let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?.withSymbolConfiguration(cfg) else { return }
        let s = img.size
        img.draw(in: CGRect(x: (bounds.width - s.width) / 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height))
    }
}

final class SwatchButton: HoverButton {
    var color = NSColor.red
    var selected = false { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        let r = CGRect(x: bounds.midX - 8, y: bounds.midY - 8, width: 16, height: 16)
        let p = NSBezierPath(ovalIn: r.insetBy(dx: selected ? 1 : 0.5, dy: selected ? 1 : 0.5))
        color.setFill()
        p.fill()
        (selected ? NSColor.white : NSColor(hex: "#5a5a5e")).setStroke()
        p.lineWidth = selected ? 2 : 1
        p.stroke()
    }
}

/// Lays views out in a row or column with 2pt gaps inside a dark rounded bar.
func bar(_ items: [NSView], vertical: Bool) -> NSView {
    let pad: CGFloat = 4, gap: CGFloat = 2
    let long = items.reduce(0) { $0 + (vertical ? $1.frame.height : $1.frame.width) } + gap * CGFloat(items.count - 1)
    let short = items.map { vertical ? $0.frame.width : $0.frame.height }.max() ?? 0
    let v = rounded(NSView(frame: CGRect(x: 0, y: 0, width: (vertical ? short : long) + pad * 2,
                                         height: (vertical ? long : short) + pad * 2)), Theme.bar, radius: 8)
    var off: CGFloat = 0
    for item in items {
        if vertical {   // top to bottom
            off += item.frame.height
            item.frame.origin = CGPoint(x: pad + (short - item.frame.width) / 2, y: v.frame.height - pad - off)
            off += gap
        } else {
            item.frame.origin = CGPoint(x: pad + off, y: pad + (short - item.frame.height) / 2)
            off += item.frame.width + gap
        }
        v.addSubview(item)
    }
    return v
}

func separator(vertical: Bool) -> NSView {
    rounded(NSView(frame: CGRect(x: 0, y: 0, width: vertical ? 32 : 1, height: vertical ? 1 : 32)), Theme.line, radius: 0)
}

/// Black tooltip beside (vertical bars) or above (horizontal bars) a button.
final class Tooltip {
    private let box: NSView
    private let label = NSTextField(labelWithString: "")
    private weak var owner: HoverButton?

    init(in host: NSView) {
        box = rounded(NSView(), .black, radius: 5, border: Theme.line)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .white
        box.addSubview(label)
        box.isHidden = true
        host.addSubview(box)
    }

    func hover(_ b: HoverButton, _ on: Bool) {
        guard on else { if owner === b { hide() }; return }
        guard let host = box.superview else { return }
        label.stringValue = b.tip
        label.sizeToFit()
        box.frame.size = CGSize(width: label.frame.width + 14, height: label.frame.height + 8)
        label.frame.origin = CGPoint(x: 7, y: 4)
        let f = b.convert(b.bounds, to: host), W = host.bounds.width, H = host.bounds.height
        if b.tipBeside {
            box.frame.origin = CGPoint(x: f.maxX + 8 + box.frame.width <= W ? f.maxX + 8 : f.minX - 8 - box.frame.width,
                                       y: f.midY - box.frame.height / 2)
        } else {
            box.frame.origin = CGPoint(x: min(max(f.midX - box.frame.width / 2, 0), W - box.frame.width),
                                       y: f.maxY + 8 + box.frame.height <= H ? f.maxY + 8 : f.minY - 8 - box.frame.height)
        }
        box.isHidden = false
        host.addSubview(box)   // keep on top
        owner = b
    }

    func hide() { box.isHidden = true; owner = nil }
}

// MARK: - Overlay (screenshot editor, and the region picker for recordings)

final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

struct Edges { var l = false, r = false, t = false, b = false }

private enum Drag {
    case none, select(CGPoint), move(CGPoint, CGRect), resize(Edges, CGRect), draw
}

final class OverlayView: NSView, NSTextFieldDelegate {
    weak var session: CaptureSession?
    let image: CGImage?                 // frozen screen; nil while picking a region to record (live screen)
    var recordMode: Bool { image == nil }

    var sel: CGRect?
    var shapes: [Shape] = []
    private var current: Shape?
    private var drag = Drag.none
    private var dragging: Bool { if case .none = drag { return false }; return true }
    private var textField: NSTextField?
    private var toolsBar: NSView?, actionsBar: NSView?
    private var toolButtons: [Tool: IconButton] = [:]
    private var swatchButtons: [SwatchButton] = []
    private lazy var tooltip = Tooltip(in: self)

    init(frame: CGRect, image: CGImage?) {
        self.image = image
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var scale: CGFloat { image.map { CGFloat($0.width) / bounds.width } ?? 1 }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        if let image, let ctx = NSGraphicsContext.current?.cgContext {
            ctx.interpolationQuality = .high
            ctx.draw(image, in: bounds)
        }
        shapes.forEach { $0.draw() }
        current?.draw()

        let dim = NSBezierPath(rect: bounds)
        if let sel { dim.append(NSBezierPath(rect: sel)) }
        dim.windingRule = .evenOdd
        Theme.shade.setFill()
        dim.fill()

        if let sel {
            let border = NSBezierPath(rect: sel.insetBy(dx: -0.5, dy: -0.5))
            border.lineWidth = 1
            NSColor.white.setStroke()
            border.stroke()
            if !recordMode { drawSize(sel) }
        } else if recordMode {
            let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.white]
            let t = "Drag a region to record  ·  Ctrl+A whole screen  ·  Esc cancel" as NSString
            let sz = t.size(withAttributes: a)
            let r = CGRect(x: bounds.midX - sz.width / 2 - 12, y: bounds.maxY - 48 - sz.height - 14, width: sz.width + 24, height: sz.height + 14)
            NSColor.black.withAlphaComponent(0.75).setFill()
            NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8).fill()
            t.draw(at: CGPoint(x: r.minX + 12, y: r.minY + 7), withAttributes: a)
        }
    }

    /// "W × H" readout above the selection, or just inside it when there is no room.
    private func drawSize(_ sel: CGRect) {
        let s = "\(Int(sel.width.rounded())) × \(Int(sel.height.rounded()))" as NSString
        let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.white]
        let sz = s.size(withAttributes: a)
        let box = CGSize(width: sz.width + 12, height: sz.height + 6)
        let y = sel.maxY + 4 + box.height <= bounds.maxY ? sel.maxY + 4 : sel.maxY - 4 - box.height
        let r = CGRect(origin: CGPoint(x: sel.minX, y: y), size: box)
        NSColor.black.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).fill()
        s.draw(at: CGPoint(x: r.minX + 6, y: r.minY + 3), withAttributes: a)
    }

    // MARK: Final image

    func render() -> CGImage? {
        guard let image, let sel = sel?.integral.intersection(bounds), !sel.isEmpty else { return nil }
        let s = scale
        let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: Int(sel.width * s), height: Int(sel.height * s), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.scaleBy(x: s, y: s)
        ctx.translateBy(x: -sel.minX, y: -sel.minY)
        ctx.draw(image, in: bounds)
        let prev = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        shapes.forEach { $0.draw() }
        NSGraphicsContext.current = prev
        return ctx.makeImage()
    }

    // MARK: Selection geometry

    private func inSel(_ p: CGPoint) -> Bool { sel?.contains(p) ?? false }

    private func edges(at p: CGPoint) -> Edges? {
        guard let s = sel else { return nil }
        let g: CGFloat = 8
        guard s.insetBy(dx: -g, dy: -g).contains(p) else { return nil }
        let e = Edges(l: abs(p.x - s.minX) <= g, r: abs(p.x - s.maxX) <= g, t: abs(p.y - s.maxY) <= g, b: abs(p.y - s.minY) <= g)
        return e.l || e.r || e.t || e.b ? e : nil
    }

    private func rect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        let x1 = max(0, min(a.x, b.x)), y1 = max(0, min(a.y, b.y))
        return CGRect(x: x1, y: y1, width: min(bounds.width, max(a.x, b.x)) - x1, height: min(bounds.height, max(a.y, b.y)) - y1)
    }

    // MARK: Mouse

    private func updateCursor(_ p: CGPoint) {
        if !recordMode, Pen.tool == nil, let e = edges(at: p) {
            let pos: NSCursor.FrameResizePosition =
                e.t ? (e.l ? .topLeft : e.r ? .topRight : .top) : e.b ? (e.l ? .bottomLeft : e.r ? .bottomRight : .bottom) : e.l ? .left : .right
            NSCursor.frameResize(position: pos, directions: .all).set()
        } else if !recordMode, Pen.tool == nil, inSel(p) {
            NSCursor.openHand.set()
        } else if !recordMode, Pen.tool == .text, inSel(p) {
            NSCursor.iBeam.set()
        } else {
            NSCursor.crosshair.set()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if hitTest(p) === self { updateCursor(p) }
    }

    override func rightMouseDown(with event: NSEvent) { session?.end() }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if recordMode {
            sel = CGRect(origin: p, size: .zero)
            drag = .select(p)
            needsDisplay = true
            return
        }
        if Pen.tool == .text, inSel(p) {
            startText(at: p)
        } else if let t = Pen.tool, inSel(p) {
            commitText()
            current = Shape(tool: t, color: Pen.color, size: Pen.size, points: t == .pen || t == .marker ? [p] : [p, p])
            drag = .draw
        } else if Pen.tool == nil, let e = edges(at: p), let s = sel {
            commitText()
            drag = .resize(e, s)
        } else if Pen.tool == nil, inSel(p), let s = sel {
            commitText()
            drag = .move(p, s)
            NSCursor.closedHand.set()
        } else {
            // a new selection drops the old drawings with it
            commitText()
            session?.selectionBegan(in: self)
            shapes = []
            sel = CGRect(origin: p, size: .zero)
            drag = .select(p)
        }
        refresh()
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        switch drag {
        case .none: return
        case .select(let start):
            sel = rect(start, p)
        case .move(let start, let s):
            let dx = max(-s.minX, min(bounds.width - s.maxX, p.x - start.x))
            let dy = max(-s.minY, min(bounds.height - s.maxY, p.y - start.y))
            sel = s.offsetBy(dx: dx, dy: dy)
        case .resize(let e, let s):
            sel = rect(CGPoint(x: e.l ? p.x : s.minX, y: e.b ? p.y : s.minY), CGPoint(x: e.r ? p.x : s.maxX, y: e.t ? p.y : s.maxY))
        case .draw:
            guard var c = current else { return }
            if c.tool == .pen || c.tool == .marker { c.points.append(p) } else { c.points[1] = p }
            current = c
        }
        refresh()
    }

    override func mouseUp(with event: NSEvent) {
        if recordMode {
            drag = .none
            if let s = sel, s.width >= 8, s.height >= 8 { session?.record(from: self, region: s) }
            else { sel = nil; needsDisplay = true }
            return
        }
        if case .draw = drag, let c = current { shapes.append(c) }
        if case .select = drag, let s = sel, s.width < 3 || s.height < 3 { sel = nil }
        current = nil
        drag = .none
        refresh()
        updateCursor(convert(event.locationInWindow, from: nil))
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.scrollingDeltaY != 0 else { return }
        Pen.size = min(max(Pen.size + (event.scrollingDeltaY > 0 ? 1 : -1), 1), 30)
        if let f = textField { f.font = Shape.font(Pen.size); fitText(f) }
    }

    func clearSelection() {
        commitText()
        sel = nil
        shapes = []
        refresh()
    }

    // MARK: Keyboard (Karabiner turns physical Ctrl+C/S/Z/A into ⌘, so accept both)

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let ctrl = mods.contains(.command) || mods.contains(.control)
        let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if event.keyCode == UInt16(kVK_Escape) { session?.end(); return }
        if recordMode {
            if ctrl && ch == "a" { session?.record(from: self, region: nil) }
            return
        }
        if event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter) || (ctrl && ch == "c") {
            session?.finish(save: false)
        } else if ctrl && ch == "s" {
            session?.finish(save: true)
        } else if ctrl && ch == "z" {
            undo()
        } else if mods.isEmpty, let t = Tool.allCases.first(where: { $0.key == ch }) {
            setTool(t)
        } else {
            super.keyDown(with: event)
        }
    }

    /// While a text box has the keyboard, keyDown never reaches us: let Ctrl/⌘+C and +S still copy or save.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard textField != nil, event.type == .keyDown,
              !event.modifierFlags.intersection([.command, .control]).isEmpty else { return super.performKeyEquivalent(with: event) }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c": session?.finish(save: false); return true
        case "s": session?.finish(save: true); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }

    @objc func undo() {
        guard !shapes.isEmpty else { return }
        shapes.removeLast()
        needsDisplay = true
    }

    private func setTool(_ t: Tool) {
        commitText()
        Pen.tool = Pen.tool == t ? nil : t
        session?.refreshAll()
    }

    // MARK: Text tool — Enter or clicking elsewhere keeps the text, Esc drops it

    private func startText(at p: CGPoint) {
        commitText()
        let f = NSTextField(string: "")
        f.font = Shape.font(Pen.size)
        f.textColor = Pen.color
        f.isBordered = false
        f.drawsBackground = false
        f.focusRingType = .none
        f.delegate = self
        f.wantsLayer = true
        f.layer?.borderColor = NSColor.white.withAlphaComponent(0.7).cgColor
        f.layer?.borderWidth = 1
        f.layer?.cornerRadius = 3
        f.sizeToFit()
        f.frame = CGRect(x: p.x, y: p.y - f.frame.height / 2, width: 60, height: f.frame.height)
        addSubview(f)
        window?.makeFirstResponder(f)
        textField = f
    }

    private func fitText(_ f: NSTextField) {
        let w = NSAttributedString(string: f.stringValue, attributes: [.font: f.font!]).size().width + 8
        f.frame.size.width = max(60, w)
    }

    func controlTextDidChange(_ obj: Notification) { if let f = textField { fitText(f) } }

    private func commitText() {
        guard let f = textField else { return }
        textField = nil
        if !f.stringValue.trimmingCharacters(in: .whitespaces).isEmpty {
            let h = NSAttributedString(string: "Xg", attributes: [.font: f.font!]).size().height
            let top = CGPoint(x: f.frame.minX + 2, y: f.frame.midY + h / 2)
            shapes.append(Shape(tool: .text, color: Pen.color, size: Pen.size, points: [top], text: f.stringValue))
        }
        f.removeFromSuperview()
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    private func cancelText() {
        textField?.removeFromSuperview()
        textField = nil
        window?.makeFirstResponder(self)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) { commitText(); return true }
        if sel == #selector(NSResponder.cancelOperation(_:)) { cancelText(); return true }
        return false
    }

    func finishPrep() { commitText(); if sel == nil { sel = bounds } }

    // MARK: Toolbars — tools to the right of the selection, colors + actions below it

    private func iconButton(_ symbol: String, _ tip: String, beside: Bool, _ action: Selector) -> IconButton {
        let b = IconButton(frame: CGRect(x: 0, y: 0, width: 32, height: 32))
        b.symbol = symbol
        b.tip = tip
        b.tipBeside = beside
        b.title = ""
        b.isBordered = false
        b.target = self
        b.action = action
        b.onHover = { [weak self] b, on in self?.tooltip.hover(b, on) }
        return b
    }

    private func buildBars() {
        var col: [NSView] = Tool.allCases.enumerated().map { i, t in
            let b = iconButton(t.icon, "\(t.tip)  \(t.key.uppercased())", beside: true, #selector(toolClicked(_:)))
            b.tag = i
            toolButtons[t] = b
            return b
        }
        col.append(separator(vertical: true))
        col.append(iconButton("arrow.uturn.backward", "Undo  Ctrl+Z", beside: true, #selector(undo)))
        toolsBar = bar(col, vertical: true)

        var row: [NSView] = Config.swatches.enumerated().map { i, c in
            let b = SwatchButton(frame: CGRect(x: 0, y: 0, width: 24, height: 32))
            b.color = c
            b.tag = i
            b.title = ""
            b.isBordered = false
            b.target = self
            b.action = #selector(swatchClicked(_:))
            swatchButtons.append(b)
            return b
        }
        row.append(separator(vertical: false))
        row.append(iconButton("doc.on.doc", "Copy  Ctrl+C / Enter", beside: false, #selector(copyClicked)))
        row.append(iconButton("square.and.arrow.down", "Save and copy  Ctrl+S", beside: false, #selector(saveClicked)))
        row.append(iconButton("xmark", "Close  Esc", beside: false, #selector(closeClicked)))
        actionsBar = bar(row, vertical: false)
        addSubview(toolsBar!)
        addSubview(actionsBar!)
    }

    func refresh() {
        needsDisplay = true
        guard !recordMode else { return }
        guard let s = sel, !dragging else {
            toolsBar?.isHidden = true
            actionsBar?.isHidden = true
            tooltip.hide()
            return
        }
        if toolsBar == nil { buildBars() }
        guard let tb = toolsBar, let ab = actionsBar else { return }
        tb.isHidden = false
        ab.isHidden = false
        toolButtons.forEach { $0.value.active = $0.key == Pen.tool }
        swatchButtons.forEach { $0.selected = $0.color == Pen.color }

        let W = bounds.width, H = bounds.height, tw = tb.frame.width, th = tb.frame.height
        let tx = s.maxX + 8 + tw <= W ? s.maxX + 8 : s.minX - 8 - tw >= 0 ? s.minX - 8 - tw : s.maxX - tw - 8
        tb.frame.origin = CGPoint(x: tx, y: min(max(s.maxY - th, 0), H - th))   // top-aligned with the selection

        let aw = ab.frame.width, ah = ab.frame.height
        let ay = s.minY - 8 - ah >= 0 ? s.minY - 8 - ah : s.maxY + 8 + ah <= H ? s.maxY + 8 : s.minY + 8
        ab.frame.origin = CGPoint(x: min(max(s.maxX - aw, 0), W - aw), y: ay)
    }

    @objc private func toolClicked(_ b: NSButton) { setTool(Tool.allCases[b.tag]) }
    @objc private func swatchClicked(_ b: NSButton) {
        Pen.color = Config.swatches[b.tag]
        textField?.textColor = Pen.color
        session?.refreshAll()
    }
    @objc private func copyClicked() { session?.finish(save: false) }
    @objc private func saveClicked() { session?.finish(save: true) }
    @objc private func closeClicked() { session?.end() }
}

// MARK: - Capture session (one overlay window per screen)

final class CaptureSession {
    static var current: CaptureSession?
    private var windows: [OverlayWindow] = []
    private var views: [OverlayView] = []

    static func start(record: Bool = false) {
        guard current == nil, Recorder.current == nil else { return }
        let s = CaptureSession()
        current = s
        Pen.reset()
        if record { s.present(NSScreen.screens.map { ($0, nil) }); return }
        Task { @MainActor in
            do {
                s.present(try await captureScreens())
            } catch {
                current = nil
                Toast.show("Capture failed — allow Snapper under Screen Recording", seconds: 4)
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
            }
        }
    }

    private static func captureScreens() async throws -> [(NSScreen, CGImage?)] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        var out: [(NSScreen, CGImage?)] = []
        for screen in NSScreen.screens {
            guard let id = screen.displayID, let display = content.displays.first(where: { $0.displayID == id }) else { continue }
            let cfg = SCStreamConfiguration()
            cfg.width = Int(screen.frame.width * screen.backingScaleFactor)
            cfg.height = Int(screen.frame.height * screen.backingScaleFactor)
            cfg.showsCursor = false
            cfg.captureResolution = .best
            let img = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg)
            out.append((screen, img))
        }
        return out
    }

    private func present(_ shots: [(NSScreen, CGImage?)]) {
        let mouse = NSEvent.mouseLocation
        var key: OverlayWindow?
        for (screen, img) in shots {
            let f = screen.frame
            let w = OverlayWindow(contentRect: f, styleMask: .borderless, backing: .buffered, defer: false)
            w.setFrame(f, display: false)
            w.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 1)
            w.isOpaque = img != nil
            w.backgroundColor = img == nil ? .clear : .black
            w.hasShadow = false
            w.isReleasedWhenClosed = false
            w.acceptsMouseMovedEvents = true
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let v = OverlayView(frame: CGRect(origin: .zero, size: f.size), image: img)
            v.session = self
            w.contentView = v
            w.makeFirstResponder(v)
            w.orderFrontRegardless()
            windows.append(w)
            views.append(v)
            if f.contains(mouse) { key = w }
        }
        guard !windows.isEmpty else { CaptureSession.current = nil; return }
        NSApp.activate(ignoringOtherApps: true)
        (key ?? windows[0]).makeKey()
        NSCursor.crosshair.set()

        if CommandLine.arguments.contains("--demo"), let v = views.first, !v.recordMode {   // visual check: preset selection
            let b = v.bounds
            v.sel = CGRect(x: b.midX - 360, y: b.midY - 200, width: 720, height: 400)
            v.shapes = [Shape(tool: .arrow, color: Config.swatches[0], size: 3, points: [CGPoint(x: b.midX - 250, y: b.midY - 120), CGPoint(x: b.midX - 60, y: b.midY + 40)]),
                        Shape(tool: .rect, color: Config.swatches[0], size: 3, points: [CGPoint(x: b.midX + 20, y: b.midY - 40), CGPoint(x: b.midX + 280, y: b.midY + 120)])]
            Pen.tool = .arrow
            v.refresh()
        }
    }

    func selectionBegan(in view: OverlayView) {
        views.filter { $0 !== view }.forEach { $0.clearSelection() }
        view.window?.makeKey()
    }

    func refreshAll() { views.forEach { $0.refresh() } }

    /// Copy (and with save, also keep a file). No selection means the whole screen with keyboard focus.
    func finish(save: Bool) {
        guard let v = views.first(where: { $0.sel != nil }) ?? views.first(where: { $0.window?.isKeyWindow == true }) ?? views.first
        else { return }
        v.finishPrep()
        guard let img = v.render() else { return }
        end()
        Output.finish(img, save: save)
    }

    /// Region picked for recording; nil region = that whole screen.
    func record(from view: OverlayView, region: CGRect?) {
        guard let screen = view.window?.screen else { end(); return }
        end()
        Recorder.begin(screen: screen, region: region)
    }

    func end() {
        windows.forEach { $0.orderOut(nil) }
        windows = []
        views = []
        CaptureSession.current = nil
        NSCursor.arrow.set()
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }
}

// MARK: - Recorder

/// Dims everything but the region (0.45 during the countdown, 0.35 while recording), white border just
/// outside it, and the 3-2-1 box. Click-through, and our own windows are left out of the video.
final class RecordOverlayView: NSView {
    let region: CGRect
    let full: Bool
    var countdown = 0 { didSet { needsDisplay = true } }

    init(frame: CGRect, region: CGRect, full: Bool) {
        self.region = region
        self.full = full
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        if !full {
            let dim = NSBezierPath(rect: bounds)
            dim.append(NSBezierPath(rect: region))
            dim.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(countdown > 0 ? 0.45 : 0.35).setFill()
            dim.fill()
            let border = NSBezierPath(rect: region.insetBy(dx: -0.5, dy: -0.5))
            NSColor.white.setStroke()
            border.lineWidth = 1
            border.stroke()
        }
        guard countdown > 0 else { return }
        let num = NSAttributedString(string: "\(countdown)", attributes: [.font: NSFont.boldSystemFont(ofSize: 80), .foregroundColor: NSColor.white])
        let sub = NSAttributedString(string: (full ? "Recording the whole screen" : "Recording this region") + "  ·  Ctrl+PrtScr stops it",
                                     attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.white])
        let w = max(num.size().width, sub.size().width) + 48, h = num.size().height + sub.size().height + 4 + 32
        let box = CGRect(x: min(max(region.midX - w / 2, 8), bounds.width - w - 8),
                         y: min(max(region.midY - h / 2, 8), bounds.height - h - 8), width: w, height: h)
        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: box, xRadius: 16, yRadius: 16).fill()
        sub.draw(at: CGPoint(x: box.midX - sub.size().width / 2, y: box.minY + 16))
        num.draw(at: CGPoint(x: box.midX - num.size().width / 2, y: box.minY + 16 + sub.size().height + 4))
    }
}

final class Recorder: NSObject, SCStreamDelegate, SCStreamOutput, SCRecordingOutputDelegate {
    static var current: Recorder?
    static var onChange: (() -> Void)?

    private let screen: NSScreen
    private let region: CGRect          // in screen-local points
    private let full: Bool
    private(set) var recording = false
    private(set) var seconds = 0
    private var ticker: Timer?
    private var overlay: NSWindow?
    private var overlayView: RecordOverlayView?
    private var pill: NSPanel?
    private var timeLabel: NSTextField?
    private var stream: SCStream?
    private let name = Config.stamp()
    private lazy var raw = Config.movieDir.appendingPathComponent(".\(name).mp4")
    private var finished = false
    private var stopping = false
    private var discard = false

    var elapsed: String { String(format: "%d:%02d", seconds / 60, seconds % 60) }

    private init(screen: NSScreen, region: CGRect?) {
        self.screen = screen
        // even sizes keep the 4:2:0 video happy
        let r = (region ?? CGRect(origin: .zero, size: screen.frame.size)).integral
        self.region = CGRect(x: r.minX, y: r.minY, width: floor(r.width / 2) * 2, height: floor(r.height / 2) * 2)
        self.full = region == nil
    }

    static func begin(screen: NSScreen, region: CGRect?) {
        guard current == nil else { return }
        let r = Recorder(screen: screen, region: region)
        current = r
        r.showOverlay()
        r.overlayView?.countdown = 3
        r.ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak r] _ in r?.tick() }
        onChange?()
    }

    private func tick() {
        guard let ov = overlayView else { return }
        if ov.countdown > 0 {
            ov.countdown -= 1
            if ov.countdown == 0 { start() }
        } else if recording {
            seconds += 1
            timeLabel?.stringValue = elapsed
            Recorder.onChange?()
        }
    }

    private func showOverlay() {
        let f = screen.frame
        let w = NSWindow(contentRect: f, styleMask: .borderless, backing: .buffered, defer: false)
        w.setFrame(f, display: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.level = .statusBar
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let v = RecordOverlayView(frame: CGRect(origin: .zero, size: f.size), region: region, full: full)
        w.contentView = v
        w.orderFrontRegardless()
        overlay = w
        overlayView = v
    }

    private func start() {
        Task { @MainActor in
            do {
                try await startCapture()
                recording = true
                if full { overlay?.orderOut(nil) } else { overlayView?.needsDisplay = true; showPill() }
                Recorder.onChange?()
            } catch {
                teardown()
                Recorder.current = nil
                Recorder.onChange?()
                Notifier.post("Recording failed", error.localizedDescription)
            }
        }
    }

    private func startCapture() async throws {
        try FileManager.default.createDirectory(at: Config.movieDir, withIntermediateDirectories: true)
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let id = screen.displayID, let display = content.displays.first(where: { $0.displayID == id }) else {
            throw NSError(domain: "Snapper", code: 1, userInfo: [NSLocalizedDescriptionKey: "display not found"])
        }
        // leave our own windows (dimming, pill, menu bar timer) out of the video
        let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let cfg = SCStreamConfiguration()
        let s = screen.backingScaleFactor
        if !full {   // sourceRect is top-left based
            cfg.sourceRect = CGRect(x: region.minX, y: screen.frame.height - region.maxY, width: region.width, height: region.height)
        }
        cfg.width = Int(region.width * s) & ~1
        cfg.height = Int(region.height * s) & ~1
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.showsCursor = true
        cfg.queueDepth = 6

        let stream = SCStream(filter: SCContentFilter(display: display, excludingApplications: me, exceptingWindows: []),
                              configuration: cfg, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "snapper.frames"))
        let rc = SCRecordingOutputConfiguration()
        rc.outputURL = raw
        rc.outputFileType = .mp4
        rc.videoCodecType = .h264
        try stream.addRecordingOutput(SCRecordingOutput(configuration: rc, delegate: self))
        try await stream.startCapture()
        self.stream = stream
    }

    /// Time and controls: below the region, else above, else inside. Only this takes clicks.
    private func showPill() {
        let f = screen.frame
        let dot = rounded(NSView(frame: CGRect(x: 0, y: 0, width: 10, height: 10)), NSColor(hex: "#ff3b30"), radius: 5)
        let blink = CABasicAnimation(keyPath: "opacity")
        blink.fromValue = 1
        blink.toValue = 0.3
        blink.duration = 0.7
        blink.autoreverses = true
        blink.repeatCount = .infinity
        dot.layer?.add(blink, forKey: "blink")

        let time = NSTextField(labelWithString: "00:00")
        time.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        time.textColor = .white
        time.sizeToFit()
        time.stringValue = elapsed
        timeLabel = time

        func pillButton(_ symbol: String, _ action: Selector) -> IconButton {
            let b = IconButton(frame: CGRect(x: 0, y: 0, width: 28, height: 28))
            b.symbol = symbol
            b.round = true
            b.title = ""
            b.isBordered = false
            b.target = self
            b.action = action
            return b
        }
        let items: [NSView] = [dot, time, pillButton("stop.fill", #selector(stopClicked)), pillButton("trash", #selector(deleteClicked))]
        let h: CGFloat = 40
        let w = items.reduce(0) { $0 + $1.frame.width } + 8 * CGFloat(items.count - 1) + 20
        let bg = rounded(NSView(frame: CGRect(x: 0, y: 0, width: w, height: h)), Theme.bar, radius: h / 2, border: Theme.line)
        var x: CGFloat = 10
        for v in items {
            v.frame.origin = CGPoint(x: x, y: (h - v.frame.height) / 2)
            bg.addSubview(v)
            x += v.frame.width + 8
        }
        let px = min(max(region.maxX - w, 8), f.width - w - 8)
        let py = region.minY - 10 - h >= 0 ? region.minY - 10 - h : region.maxY + 10 + h <= f.height ? region.maxY + 10 : region.minY + 12
        let p = NSPanel(contentRect: CGRect(x: f.minX + px, y: f.minY + py, width: w, height: h),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.contentView = bg
        p.orderFrontRegardless()
        pill = p
    }

    @objc private func stopClicked() { stop() }
    @objc private func deleteClicked() { stop(discard: true) }

    private func teardown() {
        ticker?.invalidate()
        ticker = nil
        overlay?.orderOut(nil)
        pill?.orderOut(nil)
        overlay = nil
        pill = nil
    }

    /// Before recording has started (countdown) this just cancels.
    func stop(discard: Bool = false) {
        guard !stopping else { return }
        stopping = true
        self.discard = discard
        teardown()
        guard recording, let stream else {
            Recorder.current = nil
            Recorder.onChange?()
            return
        }
        Task { @MainActor in
            try? await stream.stopCapture()
            for _ in 0..<50 where !finished { try? await Task.sleep(nanoseconds: 100_000_000) }
            Recorder.current = nil
            Recorder.onChange?()
            await deliver()
        }
    }

    /// mp4 from the capture → WebM (VP9, same settings as the wf-recorder version) → clipboard as a file → notification.
    @MainActor private func deliver() async {
        let fm = FileManager.default
        if discard {
            try? fm.removeItem(at: raw)
            Notifier.post("Recording deleted")
            return
        }
        guard (try? raw.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 > 0 else {
            Notifier.post("Recording failed", "Nothing was written to \(raw.path)")
            return
        }
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: raw))
        gen.maximumSize = CGSize(width: 640, height: 640)
        let thumb = try? await gen.image(at: .zero).image
        var out = Config.movieDir.appendingPathComponent(name + ".mp4")
        if let ffmpeg = Config.ffmpeg {
            let webm = Config.movieDir.appendingPathComponent(name + ".webm")
            Toast.show("Encoding WebM…", seconds: 3600)
            let src = raw
            let ok: Bool = await withCheckedContinuation { cont in
                DispatchQueue.global().async {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: ffmpeg)
                    p.arguments = ["-y", "-v", "error", "-i", src.path, "-c:v", "libvpx-vp9", "-pix_fmt", "yuv420p",
                                   "-deadline", "realtime", "-cpu-used", "8", "-crf", "24", "-b:v", "0", "-row-mt", "1", "-an", webm.path]
                    p.standardOutput = FileHandle.nullDevice
                    p.standardError = FileHandle.nullDevice
                    do { try p.run(); p.waitUntilExit(); cont.resume(returning: p.terminationStatus == 0) }
                    catch { cont.resume(returning: false) }
                }
            }
            Toast.hide()
            if ok { try? fm.removeItem(at: raw); out = webm }
        }
        if out.pathExtension == "mp4" { try? fm.moveItem(at: raw, to: out) }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([out as NSURL])
        Notifier.post("Recording saved (\(elapsed))", "\(out.lastPathComponent) · copied, paste to attach",
                      image: thumb, file: out, actions: true)
    }

    // frames go to the recording output; this only keeps ScreenCaptureKit from complaining
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {}

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.stop() }   // e.g. stopped from the system's screen-recording menu
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        DispatchQueue.main.async { self.finished = true }
    }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        DispatchQueue.main.async { self.finished = true }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var recordItem: NSMenuItem!
    private var hotKeys: [HotKey] = []

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        let shot = NSMenuItem(title: "Screenshot", action: #selector(screenshotMenu), keyEquivalent: "2")
        shot.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(shot)
        recordItem = NSMenuItem(title: "Record Screen", action: #selector(recordMenu), keyEquivalent: "2")
        recordItem.keyEquivalentModifierMask = [.control, .command, .shift]
        menu.addItem(recordItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Open Screenshots Folder", action: #selector(openShots), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Open Recordings Folder", action: #selector(openMovies), keyEquivalent: ""))
        menu.addItem(.separator())
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin(_:)), keyEquivalent: "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Snapper", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.items.forEach { if $0.action != #selector(NSApplication.terminate(_:)) { $0.target = self } }
        statusItem.menu = menu

        hotKeys = [
            HotKey(keyCode: Config.shotKey, modifiers: Config.shotMods, id: 1) { CaptureSession.start() },
            HotKey(keyCode: Config.recordKey, modifiers: Config.recordMods, id: 2) { AppDelegate.toggleRecording() },
        ]
        Recorder.onChange = { [weak self] in self?.updateStatus() }
        updateStatus()
        Notifier.setup()
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        if CommandLine.arguments.contains("--demo") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { CaptureSession.start() }
        }
    }

    /// The record key starts the picker, cancels it, or stops a running recording.
    static func toggleRecording() {
        if let r = Recorder.current { r.stop() }
        else if let s = CaptureSession.current { s.end() }
        else { CaptureSession.start(record: true) }
    }

    private func updateStatus() {
        guard let button = statusItem.button else { return }
        if let r = Recorder.current {
            button.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Recording")
            button.contentTintColor = .systemRed
            button.title = r.recording ? " " + r.elapsed : ""
            button.imagePosition = .imageLeading
            recordItem.title = r.recording ? "Stop Recording (\(r.elapsed))" : "Cancel Recording"
        } else {
            button.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "Snapper")
            button.contentTintColor = nil
            button.title = ""
            button.imagePosition = .imageOnly
            recordItem.title = "Record Screen"
        }
    }

    // let the menu close before the overlay appears
    @objc func screenshotMenu() { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { CaptureSession.start() } }
    @objc func recordMenu() { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { AppDelegate.toggleRecording() } }

    @objc func openShots() { open(Config.shotDir) }
    @objc func openMovies() { open(Config.movieDir) }
    private func open(_ dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc func toggleLogin(_ item: NSMenuItem) {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { Toast.show("Login item: \(error.localizedDescription)", seconds: 3) }
        item.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
