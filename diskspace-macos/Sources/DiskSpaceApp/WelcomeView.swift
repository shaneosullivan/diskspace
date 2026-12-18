import AppKit
import DiskScanCore

/// Whether the app can read everything, and how to ask if it cannot.
enum FullDiskAccess {
    /// macOS exposes no API for "do I have Full Disk Access", so probe a path that
    /// TCC protects. Readable means access was granted.
    ///
    /// Note this reflects whichever process the check runs in: launched from a
    /// terminal, the app inherits the terminal's grant rather than its own.
    static var isGranted: Bool {
        let probes = [
            NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db",
            "/Library/Application Support/com.apple.TCC/TCC.db",
        ]
        for path in probes {
            let fd = path.withCString { open($0, O_RDONLY) }
            if fd >= 0 {
                close(fd)
                return true
            }
        }
        return false
    }

    /// Run with this, the app prints nothing and exits 0 if it has access.
    static let checkArgument = "--check-full-disk-access"

    /// What to put in the list: the app, or the bare binary when run without one.
    static var appURL: URL {
        let bundle = Bundle.main.bundleURL
        return bundle.pathExtension == "app" ? bundle : Bundle.main.executableURL ?? bundle
    }

    static var appName: String { appURL.deletingPathExtension().lastPathComponent }

    static var appImage: NSImage { NSWorkspace.shared.icon(forFile: appURL.path) }

    static func openSettings() {
        let url = URL(
            string:
                "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
        NSWorkspace.shared.open(url)
    }
}

/// A folder or volume offered on the welcome screen.
struct ScanSuggestion {
    var title: String
    var subtitle: String
    var path: String
    var icon: NSImage
    /// Capacity and free bytes, for volumes only.
    var capacity: (total: Int64, free: Int64)?
}

enum SuggestionSource {
    /// Mounted, browsable volumes, biggest first.
    static func volumes() -> [ScanSuggestion] {
        let keys: [URLResourceKey] = [
            .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeIsBrowsableKey, .volumeLocalizedFormatDescriptionKey,
            .volumeIsInternalKey, .volumeIsRootFileSystemKey,
        ]
        let urls =
            FileManager.default.mountedVolumeURLs(
                includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        var ranked: [(rank: Int, suggestion: ScanSuggestion)] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                values.volumeIsBrowsable == true,
                let total = values.volumeTotalCapacity, total > 0
            else { continue }
            let free = Int64(values.volumeAvailableCapacity ?? 0)
            let isRoot = values.volumeIsRootFileSystem ?? false
            let isInternal = values.volumeIsInternal ?? false

            // Startup disk first, then other internal disks, then anything
            // external or networked. Sorting purely by capacity would put a big
            // network share above the disk the user is actually trying to free up.
            let rank = isRoot ? 0 : (isInternal ? 1 : 2)
            var subtitle = values.volumeLocalizedFormatDescription ?? url.path
            if rank == 2 {
                subtitle += " · external or network volume, slower to scan"
            }
            ranked.append(
                (rank,
                 ScanSuggestion(
                    title: values.volumeName ?? url.lastPathComponent,
                    subtitle: subtitle,
                    path: url.path,
                    icon: NSWorkspace.shared.icon(forFile: url.path),
                    capacity: (Int64(total), free))))
        }
        return ranked
            .sorted {
                $0.rank != $1.rank
                    ? $0.rank < $1.rank
                    : ($0.suggestion.capacity?.total ?? 0) > ($1.suggestion.capacity?.total ?? 0)
            }
            .map(\.suggestion)
    }

    /// Folders that are usually where the space actually went.
    static func folders() -> [ScanSuggestion] {
        let home = NSHomeDirectory()
        let candidates: [(String, String, String)] = [
            ("Home Folder", "Everything under your user account", home),
            ("Downloads", "Often the fastest win", home + "/Downloads"),
            ("Library", "Caches, containers and application support", home + "/Library"),
            ("Developer", "Xcode archives, simulators and derived data",
             home + "/Library/Developer"),
            ("Applications", "Installed apps", "/Applications"),
        ]
        return candidates.compactMap { title, subtitle, path in
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir),
                isDir.boolValue
            else { return nil }
            return ScanSuggestion(
                title: title, subtitle: subtitle, path: path,
                icon: NSWorkspace.shared.icon(forFile: path), capacity: nil)
        }
    }
}

/// One clickable suggestion row.
final class SuggestionRow: NSView {
    private let suggestion: ScanSuggestion
    private let onPick: (String) -> Void
    private var hovered = false
    private var trackingArea: NSTrackingArea?

    init(suggestion: ScanSuggestion, onPick: @escaping (String) -> Void) {
        self.suggestion = suggestion
        self.onPick = onPick
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        translatesAutoresizingMaskIntoConstraints = false
        build()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        let iconView = NSImageView(image: suggestion.icon)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: suggestion.title)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.translatesAutoresizingMaskIntoConstraints = false

        let subtitle = NSTextField(labelWithString: suggestion.subtitle)
        subtitle.font = .systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        subtitle.lineBreakMode = .byTruncatingTail
        subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitle.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(title)
        addSubview(subtitle)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 52),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 32),
            iconView.heightAnchor.constraint(equalToConstant: 32),
            title.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            title.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
        ])

        if let capacity = suggestion.capacity {
            let used = capacity.total - capacity.free
            let detail = NSTextField(
                labelWithString:
                    "\(Format.bytes(used)) used of \(Format.bytes(capacity.total))  ·  \(Format.bytes(capacity.free)) free"
            )
            detail.font = .systemFont(ofSize: 11)
            detail.textColor = .secondaryLabelColor
            detail.lineBreakMode = .byTruncatingTail
            detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            detail.translatesAutoresizingMaskIntoConstraints = false

            let track = NSView()
            track.wantsLayer = true
            track.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
            track.layer?.cornerRadius = 3
            track.translatesAutoresizingMaskIntoConstraints = false

            let fill = NSView()
            fill.wantsLayer = true
            let fraction = max(0.01, min(1.0, Double(used) / Double(max(capacity.total, 1))))
            // Red when the volume is nearly full, which is when someone opens this app.
            fill.layer?.backgroundColor =
                (fraction > 0.9 ? NSColor.systemRed : NSColor.controlAccentColor).cgColor
            fill.layer?.cornerRadius = 3
            fill.translatesAutoresizingMaskIntoConstraints = false

            addSubview(detail)
            addSubview(track)
            track.addSubview(fill)
            subtitle.isHidden = true

            NSLayoutConstraint.activate([
                detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
                detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
                track.leadingAnchor.constraint(equalTo: title.leadingAnchor),
                track.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                track.topAnchor.constraint(equalTo: detail.bottomAnchor, constant: 5),
                track.heightAnchor.constraint(equalToConstant: 6),
                fill.leadingAnchor.constraint(equalTo: track.leadingAnchor),
                fill.topAnchor.constraint(equalTo: track.topAnchor),
                fill.bottomAnchor.constraint(equalTo: track.bottomAnchor),
                fill.widthAnchor.constraint(
                    equalTo: track.widthAnchor, multiplier: fraction),
            ])
        } else {
            subtitle.trailingAnchor.constraint(
                lessThanOrEqualTo: trailingAnchor, constant: -12).isActive = true
        }

        let click = NSClickGestureRecognizer(target: self, action: #selector(picked))
        addGestureRecognizer(click)
    }

    @objc private func picked() { onPick(suggestion.path) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = trackingArea { removeTrackingArea(t) }
        let t = NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(t)
        trackingArea = t
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        layer?.backgroundColor = NSColor.selectedContentBackgroundColor.withAlphaComponent(0.25).cgColor
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

/// Shown until a scan has been started, in place of the three empty panes.
final class WelcomeView: NSView {
    private let onPick: (String) -> Void
    private let onBrowse: () -> Void
    private let stack = NSStackView()
    private weak var contentStack: NSStackView?
    /// Set once the update check finds a newer release. Held as state because
    /// build() runs again whenever Full Disk Access is re-checked.
    private var update: UpdateCheck.Available?
    /// Held so the copy button can report back on itself for a moment.
    private weak var copyButton: NSButton?

    /// Height this view would like, so the window can open sized to its content
    /// rather than to an arbitrary default.
    var preferredContentHeight: CGFloat {
        guard let contentStack else { return 560 }
        contentStack.layoutSubtreeIfNeeded()
        return contentStack.fittingSize.height
    }

    init(onPick: @escaping (String) -> Void, onBrowse: @escaping () -> Void) {
        self.onPick = onPick
        self.onBrowse = onBrowse
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        build()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Re-evaluates Full Disk Access, so returning from System Settings updates the
    /// banner without needing a relaunch.
    func refreshAccessState() {
        build()
    }

    /// Shows the strip along the top saying a newer version exists. Called only
    /// when the check succeeded and there is something newer to point at.
    func showUpdate(_ available: UpdateCheck.Available) {
        update = available
        build()
    }

    private func build() {
        subviews.forEach { $0.removeFromSuperview() }

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 8
        content.edgeInsets = NSEdgeInsets(top: 28, left: 24, bottom: 28, right: 24)
        content.translatesAutoresizingMaskIntoConstraints = false

        let heading = NSTextField(labelWithString: "Disk Space - choose a folder to measure")
        heading.font = .systemFont(ofSize: 22, weight: .semibold)
        if let icon = Assets.appIcon {
            let iconView = NSImageView(image: icon)
            iconView.imageScaling = .scaleProportionallyDown
            iconView.translatesAutoresizingMaskIntoConstraints = false
            let row = NSStackView(views: [iconView, heading])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 12
            NSLayoutConstraint.activate([
                iconView.widthAnchor.constraint(equalToConstant: 44),
                iconView.heightAnchor.constraint(equalToConstant: 44),
            ])
            content.addArrangedSubview(row)
        } else {
            content.addArrangedSubview(heading)
        }

        let sub = NSTextField(
            labelWithString: "Scanning is incremental — results appear as they are found.")
        sub.font = .systemFont(ofSize: 12)
        sub.textColor = .secondaryLabelColor
        content.addArrangedSubview(sub)
        content.setCustomSpacing(20, after: sub)

        if !FullDiskAccess.isGranted {
            content.addArrangedSubview(makeAccessBanner())
        }

        var grids: [NSView] = []

        let volumes = SuggestionSource.volumes()
        if !volumes.isEmpty {
            content.addArrangedSubview(sectionHeader("Volumes"))
            let grid = twoColumnGrid(volumes)
            content.addArrangedSubview(grid)
            grids.append(grid)
        }

        let folders = SuggestionSource.folders()
        if !folders.isEmpty {
            content.addArrangedSubview(sectionHeader("Folders"))
            let grid = twoColumnGrid(folders)
            content.addArrangedSubview(grid)
            grids.append(grid)
        }

        let browse = NSButton(title: "Choose Another Folder…", target: self, action: #selector(browse))
        browse.bezelStyle = .rounded
        browse.translatesAutoresizingMaskIntoConstraints = false
        content.setCustomSpacing(18, after: content.arrangedSubviews.last ?? browse)
        content.addArrangedSubview(browse)

        let footer = makeFooter()
        content.setCustomSpacing(22, after: browse)
        content.addArrangedSubview(footer)

        contentStack = content

        // The stack sits inside a container that is always at least as tall as the
        // visible area, so it can be centred in it. A stack used directly as the
        // document view would sit against the bottom edge whenever it was shorter
        // than the scroll view.
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(content)

        scroll.documentView = container
        addSubview(scroll)
        // The update strip, when there is one, takes the top and the chooser
        // starts below it.
        var scrollTop = topAnchor
        if let update {
            let banner = makeUpdateBanner(update)
            addSubview(banner)
            NSLayoutConstraint.activate([
                banner.topAnchor.constraint(equalTo: topAnchor),
                banner.leadingAnchor.constraint(equalTo: leadingAnchor),
                banner.trailingAnchor.constraint(equalTo: trailingAnchor),
            ])
            scrollTop = banner.bottomAnchor
        }

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: scrollTop),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),

            container.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            container.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            container.bottomAnchor.constraint(equalTo: scroll.contentView.bottomAnchor),
            container.heightAnchor.constraint(
                greaterThanOrEqualTo: content.heightAnchor, constant: 24),

            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            content.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])

        // The grids fill the available width; each pair inside then splits it.
        for grid in grids {
            grid.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -48)
                .isActive = true
        }
    }

    /// A quiet strip: one line of text and a link, on a faintly tinted band with
    /// a hairline under it. It is news, not an alert, so it neither shouts nor
    /// takes a decision away from the user.
    private func makeUpdateBanner(_ update: UpdateCheck.Available) -> NSView {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.wantsLayer = true
        bar.layer?.backgroundColor =
            NSColor.controlAccentColor.withAlphaComponent(0.10).cgColor

        let label = NSTextField(labelWithString: update.summary)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false

        let rule = NSBox()
        rule.boxType = .separator
        rule.translatesAutoresizingMaskIntoConstraints = false

        bar.addSubview(label)
        bar.addSubview(rule)
        var constraints: [NSLayoutConstraint] = [
            bar.heightAnchor.constraint(equalToConstant: 30),
            label.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 24),
            label.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            rule.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            rule.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
        ]

        if InstallSource.isHomebrew {
            // Brew owns this copy, so a disk image is the wrong answer: taking it
            // would overwrite the app behind brew's back. Show the command that
            // does the right thing, and offer to put it on the clipboard, since
            // nobody wants to retype it from a banner.
            let command = NSTextField(labelWithString: InstallSource.upgradeCommand)
            command.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            command.translatesAutoresizingMaskIntoConstraints = false

            let copy = NSButton(
                title: "Copy", target: self, action: #selector(copyUpgradeCommand))
            copy.isBordered = false
            copy.contentTintColor = .linkColor
            copy.font = .systemFont(ofSize: 11, weight: .medium)
            copy.translatesAutoresizingMaskIntoConstraints = false
            copyButton = copy

            bar.addSubview(command)
            bar.addSubview(copy)
            constraints += [
                command.leadingAnchor.constraint(
                    equalTo: label.trailingAnchor, constant: 8),
                command.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
                copy.leadingAnchor.constraint(
                    equalTo: command.trailingAnchor, constant: 8),
                copy.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
                copy.trailingAnchor.constraint(
                    lessThanOrEqualTo: bar.trailingAnchor, constant: -24),
            ]
        } else {
            let link = NSButton(
                title: "Download", target: self, action: #selector(openDownloads))
            link.isBordered = false
            link.contentTintColor = .linkColor
            link.font = .systemFont(ofSize: 11, weight: .medium)
            link.translatesAutoresizingMaskIntoConstraints = false

            bar.addSubview(link)
            constraints += [
                link.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 8),
                link.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
                link.trailingAnchor.constraint(
                    lessThanOrEqualTo: bar.trailingAnchor, constant: -24),
            ]
        }

        NSLayoutConstraint.activate(constraints)
        return bar
    }

    @objc private func openDownloads() {
        guard let update else { return }
        NSWorkspace.shared.open(update.downloads)
    }

    /// Puts the upgrade command on the clipboard, and says so on the button
    /// itself: a copy that gives no sign of having happened reads as a dud.
    @objc private func copyUpgradeCommand() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(InstallSource.upgradeCommand, forType: .string)

        guard let button = copyButton else { return }
        button.title = "Copied"
        // Captured weakly: the banner goes as soon as a scan starts, which can
        // easily be inside this second.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak button] in
            button?.title = "Copy"
        }
    }

    /// Lays suggestions out two across.
    ///
    /// A single column left most of the window empty and pushed the folder list
    /// below the fold; paired rows use the width the window already has.
    private func twoColumnGrid(_ suggestions: [ScanSuggestion]) -> NSView {
        let column = NSStackView()
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 4
        column.translatesAutoresizingMaskIntoConstraints = false

        var index = 0
        while index < suggestions.count {
            let pair = NSStackView()
            pair.orientation = .horizontal
            pair.distribution = .fillEqually
            pair.spacing = 10
            pair.translatesAutoresizingMaskIntoConstraints = false

            pair.addArrangedSubview(
                SuggestionRow(suggestion: suggestions[index], onPick: onPick))
            if index + 1 < suggestions.count {
                pair.addArrangedSubview(
                    SuggestionRow(suggestion: suggestions[index + 1], onPick: onPick))
            } else {
                // Keeps a lone final entry the same width as the paired ones,
                // rather than letting it stretch across the whole row.
                let filler = NSView()
                filler.translatesAutoresizingMaskIntoConstraints = false
                pair.addArrangedSubview(filler)
            }

            column.addArrangedSubview(pair)
            pair.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
            index += 2
        }
        return column
    }

    /// "Built by Chofter Apps · diskspace.io", with both names as links.
    ///
    /// The same line, in the same words, as the Windows and Linux builds put
    /// under their choosers and as all three carry in About.
    ///
    /// A selectable text field rather than two buttons: AppKit follows a .link
    /// attribute on its own, including the hand cursor and the underline on
    /// hover, which is a lot of behaviour not to have to write. It has to be
    /// selectable for any of that to happen, which is why the flag is set on
    /// something that is otherwise a label.
    private func makeFooter() -> NSView {
        let line = NSMutableAttributedString()
        let plain: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        func link(_ text: String, _ url: String) -> NSAttributedString {
            var attributes = plain
            attributes[.link] = URL(string: url)!
            return NSAttributedString(string: text, attributes: attributes)
        }

        line.append(NSAttributedString(string: "Built by ", attributes: plain))
        line.append(link("Chofter Apps", "https://www.chofter.com"))
        line.append(NSAttributedString(string: "  ·  ", attributes: plain))
        line.append(link("diskspace.io", "https://diskspace.io"))

        let field = NSTextField(labelWithAttributedString: line)
        field.isSelectable = true
        field.allowsEditingTextAttributes = true
        field.translatesAutoresizingMaskIntoConstraints = false
        return field
    }

    private func sectionHeader(_ text: String) -> NSView {
        let label = NSTextField(labelWithString: text.uppercased())
        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.textColor = .tertiaryLabelColor
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        NSLayoutConstraint.activate([
            container.heightAnchor.constraint(equalToConstant: 28),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -4),
        ])
        return container
    }

    private func makeAccessBanner() -> NSView {
        let box = NSView()
        box.wantsLayer = true
        // Red rather than yellow: the totals this app exists to report will be
        // wrong until the grant is given, and a caution people read past is no
        // better than not saying it. Light enough to sit behind body text.
        box.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.16).cgColor
        box.layer?.cornerRadius = 8
        box.translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: "Some folders can’t be read")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.translatesAutoresizingMaskIntoConstraints = false

        let body = NSTextField(
            wrappingLabelWithString:
                "Without Full Disk Access, protected folders are skipped and totals will be lower than the real figure. Scanning still works.")
        body.font = .systemFont(ofSize: 11)
        body.textColor = .secondaryLabelColor
        body.translatesAutoresizingMaskIntoConstraints = false

        let button = NSButton(
            title: "Grant Full Disk Access…", target: self, action: #selector(requestAccess))
        button.bezelStyle = .rounded
        button.translatesAutoresizingMaskIntoConstraints = false

        box.addSubview(title)
        box.addSubview(body)
        box.addSubview(button)
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: box.topAnchor, constant: 12),
            title.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            body.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4),
            body.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -14),
            button.topAnchor.constraint(equalTo: body.bottomAnchor, constant: 10),
            button.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            button.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -12),
        ])
        return box
    }

    @objc private func requestAccess() {
        AccessGuide.shared.onGranted = { [weak self] in self?.refreshAccessState() }
        AccessGuide.shared.show(over: window)
    }

    @objc private func browse() { onBrowse() }
}
