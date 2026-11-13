import AppKit
import Combine

/// One floating, non-activating panel per camera.
@MainActor
final class Popups {
    static let shared = Popups()
    private var open: [String: Popup] = [:]
    private var bag = Set<AnyCancellable>()

    init() {
        Settings.shared.$muted.sink { [weak self] m in self?.open.values.forEach { $0.setMuted(m) } }.store(in: &bag)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.open.values.forEach { $0.clampToScreen() } }.store(in: &bag)
    }

    func show(_ cam: Camera, autoClose: TimeInterval) {
        if let p = open[cam.id] { p.rearm(autoClose); return }
        guard let url = cam.stream else { return }
        let p = Popup(cam: cam, url: url, index: open.count) { [weak self] in self?.open[cam.id] = nil }
        open[cam.id] = p
        p.rearm(autoClose)
    }
}

/// Reports the mouse entering/leaving the window so the chrome can fade in and out.
private final class HoverView: NSView {
    var onHover: ((Bool) -> Void)?
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with e: NSEvent) { onHover?(true) }
    override func mouseExited(with e: NSEvent) { onHover?(false) }
}

/// Video-first window: the picture fills the panel; traffic lights, name and mute button overlay it and fade out
/// unless the mouse is over the window (or something needs attention: connecting, reconnecting, errors).
@MainActor
private final class Popup: NSObject, NSWindowDelegate {
    static let barHeight: CGFloat = 28
    let panel: NSPanel
    let cam: Camera
    let url: URL
    let view = VideoView(frame: .zero)
    let container = HoverView(frame: NSRect(x: 0, y: 0, width: 480, height: 270))
    let bar = NSView()
    let label = NSTextField(labelWithString: "")
    let muteButton = NSButton()
    var player: StreamPlayer?
    var timer: Timer?
    var hideTimer: Timer?
    var hovered = false
    var needsAttention = true
    var closed = false
    let t0 = Date()
    let onClose: () -> Void
    var frameKey: String { "frame.\(cam.id)" }

    init(cam: Camera, url: URL, index: Int, onClose: @escaping () -> Void) {
        self.cam = cam
        self.url = url
        self.onClose = onClose
        panel = NSPanel(contentRect: container.frame,
                        styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        super.init()
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isMovableByWindowBackground = true
        panel.contentView = container
        panel.setFrame(NSRect(x: 0, y: 0, width: 480, height: 270), display: false)
        applyAspect(NSSize(width: 16, height: 9), keepSize: true)
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self

        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)

        let h = Self.barHeight
        bar.frame = NSRect(x: 0, y: container.bounds.height - h, width: container.bounds.width, height: h)
        bar.autoresizingMask = [.width, .minYMargin]
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor
        label.frame = NSRect(x: 76, y: (h - 17) / 2, width: bar.bounds.width - 76 - 44, height: 17)
        label.autoresizingMask = [.width]
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingTail
        muteButton.frame = NSRect(x: bar.bounds.width - 36, y: (h - 22) / 2, width: 28, height: 22)
        muteButton.autoresizingMask = [.minXMargin]
        muteButton.isBordered = false
        muteButton.contentTintColor = .white
        muteButton.target = self
        muteButton.action = #selector(toggleMute)
        bar.addSubview(label)
        bar.addSubview(muteButton)
        container.addSubview(bar)
        container.onHover = { [weak self] on in
            guard let self else { return }
            self.hovered = on
            self.updateChrome()
        }
        updateMuteIcon()
        setStatus("connecting...")

        if let saved = UserDefaults.standard.string(forKey: frameKey) {
            var f = NSRectFromString(saved)
            f.size.height = f.width * aspect.height / aspect.width  // saved before the real aspect was known
            panel.setFrame(Self.clamp(f), display: false)
        } else if let v = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            let f = panel.frame
            panel.setFrameOrigin(NSPoint(x: v.maxX - f.width - 16, y: v.maxY - f.height - 16 - CGFloat(index) * (f.height + 16)))
            panel.setFrame(Self.clamp(panel.frame), display: false)
        }
        panel.orderFrontRegardless()
        connect()
    }

    /// nil = playing normally; otherwise a short status shown next to the name, with the chrome kept visible.
    func setStatus(_ status: String?) {
        let text = status.map { "\(cam.name) - \($0)" } ?? cam.name
        label.stringValue = text
        panel.title = text
        needsAttention = status != nil
        hideTimer?.invalidate()
        if status == nil {
            hideTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateChrome() }
            }
        }
        updateChrome(animated: false)
        if let s = status, s != "connecting..." { log(text) }
    }

    func updateChrome(animated: Bool = true) {
        let visible = hovered || needsAttention || (hideTimer?.isValid ?? false)
        let alpha: CGFloat = visible ? 1 : 0
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { panel.standardWindowButton($0) }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = animated ? 0.2 : 0
            bar.animator().alphaValue = alpha
            buttons.forEach { $0.animator().alphaValue = alpha }
        }
    }

    var aspect = NSSize(width: 16, height: 9)

    /// Window aspect = video aspect, so the picture fills the window with no letterboxing. The panel has
    /// fullSizeContentView, so frame size == content size and the frame-based `aspectRatio` is the right knob.
    func applyAspect(_ s: NSSize, keepSize: Bool = false) {
        aspect = s
        panel.aspectRatio = s
        panel.minSize = NSSize(width: 240, height: 240 * s.height / s.width)
        guard !keepSize else { return }
        var f = panel.frame
        let h = f.width * s.height / s.width
        f.origin.y += f.height - h  // keep the top edge
        f.size.height = h
        panel.setFrame(Self.clamp(f), display: true)
    }

    func connect() {
        guard !closed else { return }
        let p = StreamPlayer(url: url, view: view, muted: Settings.shared.muted)
        player = p
        p.onSize = { [weak self] size in
            guard let self, abs(size.width / size.height - self.aspect.width / self.aspect.height) > 0.01 else { return }
            self.applyAspect(size)
            log("\(self.cam.name): video \(Int(size.width))x\(Int(size.height))")
        }
        p.onFirstFrame = { [weak self] in
            guard let self else { return }
            self.setStatus(nil)
            log("\(self.cam.name): first frame after \(Int(Date().timeIntervalSince(self.t0) * 1000)) ms")
        }
        p.onClose = { [weak self, weak p] err in
            DispatchQueue.main.async {
                guard let self, self.player === p, !self.closed else { return }
                self.setStatus("reconnecting...")
                log("\(self.cam.name): closed \(err.map { "\($0)" } ?? "")")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.connect() }
            }
        }
        Task {
            do { try await p.start() }
            catch {
                guard self.player === p, !self.closed else { return }
                self.setStatus(error.localizedDescription)
                p.stop()
                try? await Task.sleep(for: .seconds(3))
                if self.player === p, !self.closed { self.connect() }
            }
        }
    }

    @objc func toggleMute() { Settings.shared.muted.toggle() }

    func setMuted(_ m: Bool) {
        player?.muted = m
        updateMuteIcon()
    }

    func updateMuteIcon() {
        let m = Settings.shared.muted
        muteButton.image = NSImage(systemSymbolName: m ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                   accessibilityDescription: m ? "Unmute" : "Mute")
        muteButton.toolTip = m ? "Unmute" : "Mute"
    }

    func rearm(_ seconds: TimeInterval) {
        timer?.invalidate()
        guard seconds > 0 else { return }
        timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.panel.close() }
        }
    }

    /// Keep the frame fully inside the visible area of the screen it overlaps most.
    static func clamp(_ f: NSRect) -> NSRect {
        func overlap(_ s: NSScreen) -> CGFloat { let i = s.visibleFrame.intersection(f); return i.isNull ? 0 : i.width * i.height }
        guard let v = (NSScreen.screens.max { overlap($0) < overlap($1) } ?? NSScreen.main)?.visibleFrame else { return f }
        var r = f
        r.size.width = min(r.width, v.width)
        r.size.height = min(r.height, v.height)
        r.origin.x = min(max(r.minX, v.minX), v.maxX - r.width)
        r.origin.y = min(max(r.minY, v.minY), v.maxY - r.height)
        return r
    }

    func clampToScreen() { panel.setFrame(Self.clamp(panel.frame), display: true) }

    func save() { UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: frameKey) }
    func windowDidMove(_ n: Notification) { save() }
    func windowDidEndLiveResize(_ n: Notification) { save() }

    func windowWillClose(_ n: Notification) {
        closed = true
        timer?.invalidate()
        hideTimer?.invalidate()
        player?.stop()
        player = nil
        onClose()
    }
}
