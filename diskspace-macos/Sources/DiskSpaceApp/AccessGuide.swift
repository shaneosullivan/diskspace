import AppKit

/// Walks the user through granting Full Disk Access.
///
/// macOS has no prompt for this permission: the app has to be put in a list in
/// System Settings by hand. So a small panel parks itself beside that list with
/// the app's icon in it, ready to be dragged across, and watches for the grant.
final class AccessGuide: NSObject, NSWindowDelegate {
    static let shared = AccessGuide()

    /// Called once the running app can read protected folders.
    var onGranted: (() -> Void)?

    private enum Stage {
        case waiting
        /// Dropped on the list; macOS may still be asking for a password.
        case dropped
        /// Granted, but this process was refused earlier and still is.
        case needsRelaunch
        case granted
    }

    private var stage = Stage.waiting {
        didSet { if stage != oldValue { showStage() } }
    }
    private var panel: NSPanel?
    private var iconView: DraggableAppIcon!
    private var instruction: NSTextField!
    private var instructionBox: NSView!
    private var button: NSButton!
    private var grantedLabel: NSTextField!

    private var timer: Timer?
    private var ticks = 0
    private var childCheckRunning = false
    private var settingsFrame: NSRect?
    private var dragging = false

    private let hint = DragHint()
    private let spotlight = Spotlight()

    // MARK: Opening and closing

    func show(over window: NSWindow?) {
        if panel == nil { buildPanel() }
        guard let panel else { return }
        if !panel.isVisible {
            stage = .waiting
            showStage()
            settingsFrame = nil
            if let frame = window?.frame {
                panel.setFrameOrigin(
                    NSPoint(
                        x: frame.midX - panel.frame.width / 2,
                        y: frame.midY - panel.frame.height / 2))
            } else {
                panel.center()
            }
        }
        panel.orderFrontRegardless()
        FullDiskAccess.openSettings()
        startWatching()
    }

    func close() { panel?.close() }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        hint.stop()
        spotlight.hide()
        dragging = false
    }

    // MARK: Watching

    private func startWatching() {
        guard timer == nil else { return }
        ticks = 0
        let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in self?.tick() }
        // Common modes, so the panel keeps up while something is being tracked.
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    private func tick() {
        ticks += 1
        if !dragging { followSettings() }
        guard stage != .granted, ticks % 5 == 0 else { return }
        if FullDiskAccess.isGranted {
            finish()
        } else if stage != .needsRelaunch, ticks % 10 == 0 {
            checkFromChild()
        }
    }

    /// A refusal can stick to the process that received it, so ask a fresh one.
    /// A child counts as this app where permissions are concerned.
    private func checkFromChild() {
        guard !childCheckRunning, let executable = Bundle.main.executableURL else { return }
        childCheckRunning = true
        let process = Process()
        process.executableURL = executable
        process.arguments = [FullDiskAccess.checkArgument]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] finished in
            let granted =
                finished.terminationReason == .exit && finished.terminationStatus == 0
            DispatchQueue.main.async {
                guard let self else { return }
                self.childCheckRunning = false
                guard granted, self.timer != nil, self.stage != .granted else { return }
                if FullDiskAccess.isGranted {
                    self.finish()
                } else {
                    self.stage = .needsRelaunch
                }
            }
        }
        do { try process.run() } catch { childCheckRunning = false }
    }

    private func finish() {
        stage = .granted
        onGranted?()
        // Long enough to see the tick before the app comes back to the front.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            guard let self, self.stage == .granted, self.panel?.isVisible == true else { return }
            self.close()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // MARK: Staying beside System Settings

    private func followSettings() {
        guard let panel else { return }
        let frame = SettingsWindow.frame()
        guard frame != settingsFrame else { return }
        settingsFrame = frame
        hint.stop()
        // Only when Settings moves: a panel the user has put somewhere stays there.
        guard let frame else { return }
        panel.setFrame(
            NSRect(origin: position(beside: frame, size: panel.frame.size), size: panel.frame.size),
            display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        startHint()
    }

    /// Left of the window when there is room, else right of it, else over its
    /// sidebar, which leaves the list itself clear.
    private func position(beside frame: NSRect, size: NSSize) -> NSPoint {
        let gap: CGFloat = 12
        let screen = NSScreen.screens.max {
            $0.frame.intersection(frame).area < $1.frame.intersection(frame).area
        }
        let visible = (screen ?? NSScreen.main)?.visibleFrame ?? frame
        var x = frame.minX - size.width - gap
        if x < visible.minX {
            let right = frame.maxX + gap
            x = right + size.width <= visible.maxX ? right : visible.minX
        }
        let y = min(max(frame.maxY - size.height, visible.minY), visible.maxY - size.height)
        return NSPoint(x: x, y: y)
    }

    private func startHint() {
        guard stage == .waiting, !dragging, let panel, panel.isVisible, let settingsFrame else {
            return
        }
        let icon = iconView.convert(iconView.bounds, to: nil)
        hint.start(
            image: iconView.image, from: panel.convertToScreen(icon),
            to: SettingsWindow.listArea(of: settingsFrame), below: panel)
    }

    // MARK: Dragging

    private func dragBegan() {
        dragging = true
        hint.stop()
        // Looked up afresh: the list has to be where the light is.
        if let panel, let frame = SettingsWindow.frame() {
            spotlight.show(around: SettingsWindow.listArea(of: frame), below: panel)
        }
    }

    private func dragEnded(accepted: Bool) {
        dragging = false
        spotlight.hide()
        if accepted, stage == .waiting {
            stage = .dropped
        } else {
            startHint()
        }
    }

    // MARK: The panel

    private func showStage() {
        guard panel != nil else { return }
        let name = FullDiskAccess.appName
        let bold: String
        let rest: String
        switch stage {
        case .waiting:
            bold = "Drag the icon above into the list in System Settings."
            rest = " If \(name) is already there, just switch it on."
        case .dropped:
            bold = "Approve the change if macOS asks."
            rest = " Make sure \(name) is switched on in the list."
        case .needsRelaunch:
            bold = "Access granted."
            rest = " \(name) has to reopen before it can use it."
        case .granted:
            bold = "All set."
            rest = " \(name) can now measure everything on this Mac."
        }
        let centred = NSMutableParagraphStyle()
        centred.alignment = .center
        let text = NSMutableAttributedString(
            string: bold, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold)])
        text.append(
            NSAttributedString(string: rest, attributes: [.font: NSFont.systemFont(ofSize: 12)]))
        text.addAttributes(
            [.paragraphStyle: centred, .foregroundColor: NSColor.labelColor],
            range: NSRange(location: 0, length: text.length))
        instruction.attributedStringValue = text

        let done = stage == .granted
        instructionBox.layer?.backgroundColor =
            (done || stage == .needsRelaunch ? NSColor.systemGreen : NSColor.controlAccentColor)
            .withAlphaComponent(0.16).cgColor
        grantedLabel.isHidden = !done
        button.isHidden = done
        button.title = stage == .needsRelaunch ? "Reopen" : "Open Settings"
        iconView.canDrag = stage == .waiting || stage == .dropped
        if stage != .waiting { hint.stop() }
        NSAccessibility.post(
            element: instruction as Any, notification: .announcementRequested,
            userInfo: [.announcement: bold + rest])
    }

    @objc private func buttonPressed() {
        guard stage == .needsRelaunch else {
            FullDiskAccess.openSettings()
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(
            at: Bundle.main.bundleURL, configuration: configuration
        ) { _, error in
            // Better to stay open than to quit with nothing to take over.
            guard error == nil else { return }
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    private func buildPanel() {
        let width: CGFloat = 400
        // Non-activating, so picking up the icon leaves System Settings in front.
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 300),
            styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.title = "Full Disk Access"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        // Settings may open on another Space when the app is full screen.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self

        let background = NSVisualEffectView()
        background.material = .windowBackground
        background.state = .active

        let icon = DraggableAppIcon(image: FullDiskAccess.appImage)
        icon.onBegin = { [weak self] in self?.dragBegan() }
        icon.onEnd = { [weak self] accepted in self?.dragEnded(accepted: accepted) }
        iconView = icon

        let title = NSTextField(labelWithString: "Allow Full Disk Access")
        title.font = .systemFont(ofSize: 20, weight: .bold)

        instruction = NSTextField(wrappingLabelWithString: "")
        instruction.isSelectable = false
        instruction.translatesAutoresizingMaskIntoConstraints = false
        instructionBox = NSView()
        instructionBox.wantsLayer = true
        instructionBox.layer?.cornerRadius = 7
        instructionBox.addSubview(instruction)

        let row = makeRow()
        let stack = NSStackView(views: [icon, title, instructionBox, row])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 14
        stack.setCustomSpacing(8, after: icon)
        stack.edgeInsets = NSEdgeInsets(top: 26, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(stack)

        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 84),
            icon.heightAnchor.constraint(equalToConstant: 84),
            instruction.topAnchor.constraint(equalTo: instructionBox.topAnchor, constant: 9),
            instruction.bottomAnchor.constraint(
                equalTo: instructionBox.bottomAnchor, constant: -9),
            instruction.leadingAnchor.constraint(
                equalTo: instructionBox.leadingAnchor, constant: 12),
            instruction.trailingAnchor.constraint(
                equalTo: instructionBox.trailingAnchor, constant: -12),
            // Room for two lines at every stage, so the panel never changes size.
            instruction.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            instructionBox.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            stack.widthAnchor.constraint(equalToConstant: width),
            stack.topAnchor.constraint(equalTo: background.topAnchor),
            stack.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor),
        ])
        panel.contentView = background
        self.panel = panel
        showStage()
        background.layoutSubtreeIfNeeded()
        panel.setContentSize(background.fittingSize)
    }

    /// What the permission is for, and where it stands.
    private func makeRow() -> NSView {
        let row = NSView()
        row.wantsLayer = true
        row.layer?.cornerRadius = 8
        row.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor

        let name = NSTextField(labelWithString: "Full Disk Access")
        name.font = .systemFont(ofSize: 12, weight: .semibold)
        let why = NSTextField(
            wrappingLabelWithString: "Counts protected folders such as Mail, Messages and Photos.")
        why.isSelectable = false
        why.font = .systemFont(ofSize: 11)
        why.textColor = .secondaryLabelColor
        let text = NSStackView(views: [name, why])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2

        button = NSButton(title: "Open Settings", target: self, action: #selector(buttonPressed))
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11)
        grantedLabel = NSTextField(labelWithString: "✓ Granted")
        grantedLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        grantedLabel.textColor = .systemGreen

        let status = NSStackView(views: [button, grantedLabel])
        status.setContentHuggingPriority(.required, for: .horizontal)
        for view in [text, status] {
            view.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(view)
        }
        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: row.topAnchor, constant: 10),
            text.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -10),
            text.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 12),
            text.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -124),
            status.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
            status.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }
}

extension NSRect {
    fileprivate var area: CGFloat { isNull ? 0 : width * height }
}

// MARK: - System Settings' window

private enum SettingsWindow {
    /// Where System Settings is, in AppKit's coordinates, or nil if it has no
    /// window on screen. Window bounds need no permission to read; titles would.
    static func frame() -> NSRect? {
        let pids = Set(
            NSRunningApplication.runningApplications(
                withBundleIdentifier: "com.apple.systempreferences"
            ).map(\.processIdentifier))
        guard !pids.isEmpty,
            let windows = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]],
            let primary = NSScreen.screens.first
        else { return nil }

        var best: CGRect?
        for window in windows {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                window[kCGWindowLayer as String] as? Int == 0,
                let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                let rect = CGRect(dictionaryRepresentation: bounds),
                // Sheets and popovers are windows too.
                rect.width > 500, rect.height > 300
            else { continue }
            if rect.area > (best?.area ?? 0) { best = rect }
        }
        guard let best else { return nil }
        // Quartz measures down from the top of the primary screen, AppKit up.
        return NSRect(
            x: best.minX, y: primary.frame.maxY - best.maxY,
            width: best.width, height: best.height)
    }

    /// The part right of the sidebar and below the title, where the list is.
    static func listArea(of frame: NSRect) -> NSRect {
        let sidebar: CGFloat = 232
        let title: CGFloat = 52
        return NSRect(
            x: frame.minX + sidebar, y: frame.minY + 8,
            width: frame.width - sidebar - 8, height: frame.height - title - 8)
    }
}

// MARK: - The icon to drag

private final class DraggableAppIcon: NSView, NSDraggingSource {
    let image: NSImage
    var onBegin: (() -> Void)?
    var onEnd: ((Bool) -> Void)?
    var canDrag = true {
        didSet { window?.invalidateCursorRects(for: self) }
    }
    private var lifted = false { didSet { needsDisplay = true } }

    init(image: NSImage) {
        self.image = image
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("\(FullDiskAccess.appName) icon, drag into System Settings")
    }

    required init?(coder: NSCoder) { fatalError() }

    // The panel moves by its background, and the first click lands while another
    // app is in front; both would otherwise swallow the drag.
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        image.draw(
            in: bounds, from: .zero, operation: .sourceOver, fraction: lifted ? 0.3 : 1)
    }

    override func resetCursorRects() {
        if canDrag { addCursorRect(bounds, cursor: .openHand) }
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseDragged(with event: NSEvent) {
        guard canDrag, !lifted else { return }
        let item = NSDraggingItem(pasteboardWriter: FullDiskAccess.appURL as NSURL)
        item.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        // Never a move: a stray drop on the Finder must not relocate the app.
        context == .outsideApplication ? [.copy, .link, .generic] : []
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        lifted = true
        onBegin?()
    }

    func draggingSession(
        _ session: NSDraggingSession, endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        lifted = false
        onEnd?(operation != [])
    }
}

// MARK: - Overlays

/// A borderless window that draws over everything and takes no clicks.
private func makeOverlay(_ frame: NSRect) -> NSWindow {
    let window = NSWindow(
        contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = false
    window.ignoresMouseEvents = true
    window.isReleasedWhenClosed = false
    window.level = .floating
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    window.setAccessibilityElement(false)
    let view = NSView(frame: NSRect(origin: .zero, size: frame.size))
    view.wantsLayer = true
    window.contentView = view
    return window
}

/// A ghost of the icon that keeps showing the move to make.
private final class DragHint {
    private var window: NSWindow?

    func start(image: NSImage, from: NSRect, to area: NSRect, below panel: NSWindow) {
        stop()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let end = NSPoint(x: area.midX, y: area.maxY - min(130, area.height / 2))
        let target = NSRect(
            x: end.x - from.width / 2, y: end.y - from.height / 2,
            width: from.width, height: from.height)
        let frame = from.union(target).insetBy(dx: -8, dy: -8)
        let overlay = makeOverlay(frame)

        let ghost = CALayer()
        ghost.bounds = CGRect(origin: .zero, size: from.size)
        ghost.contents = image.layerContents(forContentsScale: overlay.backingScaleFactor)
        ghost.opacity = 0
        let a = CGPoint(x: from.midX - frame.minX, y: from.midY - frame.minY)
        let b = CGPoint(x: target.midX - frame.minX, y: target.midY - frame.minY)
        ghost.position = a
        overlay.contentView?.layer?.addSublayer(ghost)

        let move = CAKeyframeAnimation(keyPath: "position")
        move.values = [a, a, b, b].map { NSValue(point: $0) }
        move.keyTimes = [0, 0.12, 0.55, 1]
        move.timingFunctions = [.linear, .easeInEaseOut, .linear].map {
            CAMediaTimingFunction(name: $0)
        }
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 0.65, 0.65, 0, 0]
        fade.keyTimes = [0, 0.12, 0.6, 0.72, 1]
        let group = CAAnimationGroup()
        group.animations = [move, fade]
        group.duration = 2.8
        group.repeatCount = .infinity
        ghost.add(group, forKey: "hint")

        overlay.orderFrontRegardless()
        panel.orderFrontRegardless()
        window = overlay
    }

    func stop() {
        window?.close()
        window = nil
    }
}

/// Dims every screen except the place to drop the icon.
private final class Spotlight {
    private var windows: [NSWindow] = []

    func show(around area: NSRect, below panel: NSWindow) {
        hide()
        for screen in NSScreen.screens {
            let overlay = makeOverlay(screen.frame)
            let bounds = CGRect(origin: .zero, size: screen.frame.size)
            let hole = area.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
            let rounded = CGPath(
                roundedRect: hole, cornerWidth: 10, cornerHeight: 10, transform: nil)

            let path = CGMutablePath()
            path.addRect(bounds)
            path.addPath(rounded)
            let shade = CAShapeLayer()
            shade.path = path
            shade.fillRule = .evenOdd
            shade.fillColor = NSColor.black.withAlphaComponent(0.5).cgColor
            let ring = CAShapeLayer()
            ring.path = rounded
            ring.fillColor = nil
            ring.strokeColor = NSColor.white.cgColor
            ring.lineWidth = 2
            overlay.contentView?.layer?.addSublayer(shade)
            overlay.contentView?.layer?.addSublayer(ring)

            overlay.alphaValue = 0
            overlay.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                overlay.animator().alphaValue = 1
            }
            windows.append(overlay)
        }
        panel.orderFrontRegardless()
    }

    func hide() {
        windows.forEach { $0.close() }
        windows = []
    }
}
