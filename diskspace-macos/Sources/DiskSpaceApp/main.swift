import AppKit
import DiskScanCore

// MARK: - List cells

/// A cell that is only a colour swatch, kept reachable so the colour can be
/// changed without rebuilding the cell.
final class SwatchCellView: NSTableCellView {
    let swatch = NSView()
}

/// A row of the file list: a swatch and a name. Remembers what it is showing, so
/// a refresh that changes nothing costs nothing.
final class NameCellView: NSTableCellView {
    let swatch = NSView()
    var shown: (node: Int32, flags: UInt8, colour: UInt32, fontSize: CGFloat)?
}

// MARK: - File tree column

final class TreeController: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private weak var outlineView: NSOutlineView?
    private let palette: KindPalette
    var session: ScanSession?
    var onSelect: ((Int32) -> Void)?
    /// Fired whenever the visible row set changes, so a pinned column can follow.
    var onRowsChanged: (() -> Void)?

    /// Children sorted by size, cached per node and invalidated by generation so a
    /// live scan does not resort the whole tree on every refresh.
    private var sortedCache: [Int32: [Int32]] = [:]
    private var cacheGeneration = -1
    private var cacheMetric: SizeMetric = .total
    private var didExpandRoot = false
    /// Per-node sizes for the active file-type/category filter, or nil for none.
    /// When set, rows that hold none of the selected content drop out and the rest
    /// are sized and sorted by the matching bytes beneath them.
    var filteredSizes: [Int64]? {
        didSet { sortedCache.removeAll(keepingCapacity: true) }
    }
    /// True while a refresh is putting the previous selection back, so the
    /// change is not mistaken for the user picking a row.
    private var isRestoringSelection = false
    /// Set from settings; rows redraw at the smaller size on the next refresh.
    var smallFont = false

    init(outlineView: NSOutlineView, palette: KindPalette) {
        self.outlineView = outlineView
        self.palette = palette
        super.init()
        outlineView.dataSource = self
        outlineView.delegate = self
        // Command-click adds a row, shift-click extends a range. AppKit does both
        // once this is on; what it does not do is stop a shift range at the
        // folder it started in, which is what the delegate method below is for.
        outlineView.allowsMultipleSelection = true
    }

    func refresh() {
        guard let outlineView, let session else { return }
        if cacheGeneration != session.generation || cacheMetric != session.metric {
            sortedCache.removeAll(keepingCapacity: true)
            cacheGeneration = session.generation
            cacheMetric = session.metric
        }

        // A reload throws away every row on screen and builds it again. During a
        // scan this runs ten times a second, and almost every time the rows are
        // the ones already there: the same entries in the same order, only their
        // sizes moving, which the pinned column shows. So look first, and reload
        // only when what is on screen is no longer what the tree says.
        if didExpandRoot, rowsMatchModel() {
            refreshVisibleCells()
            onRowsChanged?()
            return
        }

        // What was selected, and where the topmost selected row was sitting.
        // Both are read before the reload, while the old geometry still stands.
        let selected = selectedNodes()
        let anchor = selected.first
        let anchorOffset = anchor.flatMap(offsetFromTop)

        // Preserves expansion because items compare equal by node index.
        outlineView.reloadData()

        // Open the root as soon as it exists, so the first thing the user sees is
        // the top-level breakdown rather than a single collapsed row.
        if !didExpandRoot, let arena = session.arena, arena.count > 0 {
            outlineView.expandItem(NSNumber(value: Int32(0)))
            didExpandRoot = true
        }

        restore(selected, anchor: anchor, offset: anchorOffset)
        onRowsChanged?()
    }

    /// How far the row for `node` sits below the top of the visible area, or nil
    /// when it is not on screen to begin with.
    ///
    /// Nil matters as much as the number: it is what stops the list dragging a
    /// selection back after the user has deliberately scrolled away from it.
    /// Only a row that was on screen has a place worth keeping.
    private func offsetFromTop(of node: Int32) -> CGFloat? {
        guard let outlineView, let clip = outlineView.enclosingScrollView?.contentView
        else { return nil }
        let row = outlineView.row(forItem: NSNumber(value: node))
        guard row >= 0 else { return nil }
        let rect = outlineView.rect(ofRow: row)
        guard rect.height > 0, rect.intersects(clip.bounds) else { return nil }
        return rect.minY - clip.bounds.minY
    }

    /// Puts the selection back after a reload, and keeps it where it was on
    /// screen.
    ///
    /// A live scan re-sorts every folder ten times a second as the totals come
    /// in, so a row does not stay at one index for long: reloading by index
    /// alone drops the selection, and even where it survives, the row it names
    /// slides up or down the list and out of the window. Someone drilling into a
    /// large folder would click a row and find it gone before they could open
    /// it.
    ///
    /// So the rows are found again by node, and if the topmost one has left the
    /// visible area the list scrolls to put it back the same distance below the
    /// top edge — as close to that as the ends of the list allow. A row that is
    /// still visible is left exactly where it is: scrolling underneath someone
    /// who can already see what they picked is its own kind of unhelpful.
    private func restore(_ nodes: [Int32], anchor: Int32?, offset: CGFloat?) {
        guard let outlineView, !nodes.isEmpty else { return }

        var rows = IndexSet()
        for node in nodes {
            let row = outlineView.row(forItem: NSNumber(value: node))
            if row >= 0 { rows.insert(row) }
        }
        guard !rows.isEmpty else { return }

        if rows != outlineView.selectedRowIndexes {
            // Nothing the user did, so nothing downstream should treat it as a
            // fresh pick and go rearranging the map around it.
            isRestoringSelection = true
            outlineView.selectRowIndexes(rows, byExtendingSelection: false)
            isRestoringSelection = false
        }

        guard let anchor, let offset,
            let clip = outlineView.enclosingScrollView?.contentView
        else { return }
        let row = outlineView.row(forItem: NSNumber(value: anchor))
        guard row >= 0 else { return }
        let rect = outlineView.rect(ofRow: row)
        guard rect.height > 0 else { return }

        let visible = clip.bounds
        if rect.minY >= visible.minY && rect.maxY <= visible.maxY { return }

        let maxY = max(0, outlineView.bounds.height - visible.height)
        let y = max(0, min(rect.minY - offset, maxY))
        clip.scroll(to: CGPoint(x: visible.origin.x, y: y))
        outlineView.enclosingScrollView?.reflectScrolledClipView(clip)
    }

    /// Called when a new scan begins, so the next root expands again.
    func resetExpansion() {
        didExpandRoot = false
        sortedCache.removeAll(keepingCapacity: true)
    }

    /// Collapses everything back to the root row. The next refresh re-expands the
    /// root, so the user lands on the top-level breakdown for the new figure
    /// rather than on branches chosen for the previous one.
    func collapseToRoot() {
        outlineView?.collapseItem(nil, collapseChildren: true)
        didExpandRoot = false
    }

    private func children(of node: Int32) -> [Int32] {
        if let cached = sortedCache[node] { return cached }
        guard let arena = session?.arena, Int(node) < arena.count else { return [] }
        let range = arena.children(of: Int(node))
        let metric = session?.metric ?? .total
        // Deleted, or waiting in the pending list. Either way it is gone as far
        // as this outline is concerned; undoing puts the row straight back.
        var kids = range.map { Int32($0) }.filter {
            arena.flags[Int($0)] & NodeFlags.isRemoved == 0
        }
        if let filter = filteredSizes {
            // A filter hides whatever holds none of the selected content, and
            // orders what is left by how much of it each row holds.
            kids = kids.filter { Int($0) < filter.count && filter[Int($0)] > 0 }
            kids.sort { filter[Int($0)] > filter[Int($1)] }
        } else {
            kids.sort { arena.size(metric, Int($0)) > arena.size(metric, Int($1)) }
        }
        sortedCache[node] = kids
        return kids
    }

    /// Something was removed or put back, so the cached child lists no longer say
    /// what is on screen. The scan generation has not moved - the arena is the
    /// same one - so `refresh` alone would keep serving the old rows.
    func invalidateRows() {
        sortedCache.removeAll(keepingCapacity: true)
    }

    private func node(from item: Any?) -> Int32 {
        (item as? NSNumber)?.int32Value ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let arena = session?.arena, arena.count > 0 else { return 0 }
        if item == nil { return 1 }  // the root row
        return children(of: node(from: item)).count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil { return NSNumber(value: Int32(0)) }
        let kids = children(of: node(from: item))
        return NSNumber(value: index < kids.count ? kids[index] : 0)
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let arena = session?.arena else { return false }
        let n = node(from: item)
        guard Int(n) < arena.count else { return false }
        // Through `children(of:)` so a filter that empties a folder also stops it
        // offering a disclosure triangle onto nothing.
        return arena.isDirectory(Int(n)) && !children(of: n).isEmpty
    }

    /// Whether the rows on screen are exactly the rows the tree now calls for:
    /// the same entry on every row, each with the same disclosure triangle, and
    /// the same children under everything that is open.
    private func rowsMatchModel() -> Bool {
        guard let outlineView, let arena = session?.arena, arena.count > 0,
            outlineView.numberOfRows > 0
        else { return false }
        var row = 0
        // Open folders still to be checked, deepest last; each with its children
        // as the tree orders them now and how far down them the walk has got.
        var open: [(children: [Int32], next: Int)] = [([0], 0)]
        while let top = open.last {
            guard top.next < top.children.count else {
                open.removeLast()
                continue
            }
            open[open.count - 1].next += 1
            let expected = top.children[top.next]
            guard row < outlineView.numberOfRows, let item = outlineView.item(atRow: row),
                node(from: item) == expected
            else { return false }
            row += 1
            if outlineView.isExpandable(item) != self.outlineView(outlineView, isItemExpandable: item)
            {
                return false
            }
            if outlineView.isItemExpanded(item) {
                open.append((children(of: expected), 0))
            }
        }
        return row == outlineView.numberOfRows
    }

    /// Brings the rows on screen up to date where they stand, for a refresh that
    /// found nothing to reload.
    private func refreshVisibleCells() {
        guard let outlineView, let arena = session?.arena else { return }
        let visible = outlineView.rows(in: outlineView.visibleRect)
        guard visible.length > 0 else { return }
        for row in visible.location..<(visible.location + visible.length) {
            guard let item = outlineView.item(atRow: row),
                let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false)
                    as? NameCellView
            else { continue }
            let n = Int(node(from: item))
            if n < arena.count { show(n, in: cell, arena: arena) }
        }
    }

    /// Fills in a row's swatch and name, unless it is already showing them.
    private func show(_ n: Int, in cell: NameCellView, arena: NodeArena) {
        let fontSize = Preferences.shared.fontSize(small: smallFont)
        let colour = palette.colour(forKind: arena.kind[n])
        let flags = arena.flags[n]
        if let shown = cell.shown, shown.node == Int32(n), shown.flags == flags,
            shown.colour == colour, shown.fontSize == fontSize
        {
            return
        }
        cell.shown = (Int32(n), flags, colour, fontSize)
        cell.swatch.layer?.backgroundColor = palette.nsColor(forKind: arena.kind[n]).cgColor
        guard let text = cell.textField else { return }
        text.font = .systemFont(ofSize: fontSize)
        let name = n == 0 ? (session?.rootPath ?? "/") : arena.name(n)
        // A sync provider's folder, or a file inside one, can honestly
        // weigh nothing. A row reading 0 bytes with no explanation looks
        // like a bug in the program rather than a fact about the disk.
        var note: String?
        if flags & NodeFlags.isCloudUnread != 0 {
            // Whether it was opened is recorded rather than guessed from
            // having no children: a folder that was walked and really is
            // empty is a different thing. Any folder can carry this, not
            // only a provider's root — skipping part way through leaves the
            // root already walked and its subfolders unread, and those were
            // showing 0 bytes with nothing to explain them.
            note = "cloud storage · not scanned"
        } else if flags & NodeFlags.isCloudRoot != 0 {
            note = "cloud storage"
        } else if flags & NodeFlags.isCloudPlaceholder != 0 {
            note = "online only"
        }
        if let note {
            text.attributedStringValue = nameWithNote(name, note, size: fontSize)
        } else {
            text.stringValue = name
        }
    }

    func outlineView(
        _ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any
    ) -> NSView? {
        guard let arena = session?.arena, tableColumn?.identifier.rawValue == "name" else {
            return nil
        }
        let n = Int(node(from: item))
        guard n < arena.count else { return nil }

        let cell = NameCellView()
        let text = NSTextField(labelWithString: "")
        text.lineBreakMode = .byTruncatingTail
        text.translatesAutoresizingMaskIntoConstraints = false
        let swatch = cell.swatch
        swatch.wantsLayer = true
        swatch.layer?.cornerRadius = 2
        swatch.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(swatch)
        cell.addSubview(text)
        cell.textField = text
        NSLayoutConstraint.activate([
            swatch.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            swatch.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            swatch.widthAnchor.constraint(equalToConstant: 10),
            swatch.heightAnchor.constraint(equalToConstant: 10),
            text.leadingAnchor.constraint(equalTo: swatch.trailingAnchor, constant: 5),
            text.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        show(n, in: cell, arena: arena)
        return cell
    }

    /// A row's name followed by a quieter aside, in one label.
    private func nameWithNote(_ name: String, _ note: String, size: CGFloat) -> NSAttributedString {
        let line = NSMutableAttributedString(
            string: name,
            attributes: [
                .font: NSFont.systemFont(ofSize: size),
                .foregroundColor: NSColor.labelColor,
            ])
        line.append(
            NSAttributedString(
                string: "   \(note)",
                attributes: [
                    .font: NSFont.systemFont(ofSize: max(9, size - 1)),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]))
        return line
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isRestoringSelection else { return }
        guard let outlineView, outlineView.selectedRow >= 0,
            let item = outlineView.item(atRow: outlineView.selectedRow)
        else { return }
        onSelect?(node(from: item))
        onRowsChanged?()
    }

    /// Expands the path to `node` and selects it, so treemap clicks drive the tree.
    func reveal(_ target: Int32) {
        guard let outlineView, let arena = session?.arena else { return }
        var chain: [Int32] = []
        var cur = Int(target)
        while cur > 0 {
            chain.append(Int32(cur))
            cur = Int(arena.parent[cur])
        }
        chain.append(0)
        for n in chain.reversed().dropLast() {
            outlineView.expandItem(NSNumber(value: n))
        }
        let row = outlineView.row(forItem: NSNumber(value: target))
        guard row >= 0 else { return }
        outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        centreRow(row)
    }

    /// Scrolls so `row` sits as close to the middle of the list as the content
    /// allows.
    ///
    /// `scrollRowToVisible` moves the minimum distance, which leaves a row clicked
    /// from the map pinned to the very bottom edge — visible, but with none of the
    /// surrounding folders that give it context.
    private func centreRow(_ row: Int) {
        guard let outlineView, let clip = outlineView.enclosingScrollView?.contentView else {
            return
        }
        let rowRect = outlineView.rect(ofRow: row)
        guard rowRect.height > 0 else { return }

        let viewport = clip.bounds.height
        var y = rowRect.midY - viewport / 2
        let maxY = max(0, outlineView.bounds.height - viewport)
        y = max(0, min(y, maxY))

        clip.scroll(to: CGPoint(x: clip.bounds.origin.x, y: y))
        outlineView.enclosingScrollView?.reflectScrolledClipView(clip)
        onRowsChanged?()
    }

    func selectedNode() -> Int32? {
        guard let outlineView, outlineView.selectedRow >= 0,
            let item = outlineView.item(atRow: outlineView.selectedRow)
        else { return nil }
        return node(from: item)
    }

    /// Every selected row. Actions that can work on several - deleting, most
    /// obviously - use this rather than `selectedNode`.
    func selectedNodes() -> [Int32] {
        guard let outlineView else { return [] }
        return outlineView.selectedRowIndexes.compactMap { row in
            outlineView.item(atRow: row).map { node(from: $0) }
        }
    }

    /// Keeps a shift-extended range inside the folder it began in.
    ///
    /// AppKit would happily take every row between the two clicked, which in an
    /// outline means sweeping up whatever subtree happened to be expanded in
    /// between. The user cannot see what would relate those rows to the two they
    /// picked, so the range is filtered down to the rows that sit beside the
    /// anchor: same parent, same level.
    ///
    /// Only when shift is actually down. A command-click is a deliberate pick of
    /// one particular row and may reach anywhere.
    func outlineView(
        _ outlineView: NSOutlineView, selectionIndexesForProposedSelection proposed: IndexSet
    ) -> IndexSet {
        guard NSApp.currentEvent?.modifierFlags.contains(.shift) == true,
            proposed.count > 1,
            let arena = session?.arena
        else { return proposed }

        // The anchor is whichever end of the range was already selected.
        let existing = outlineView.selectedRowIndexes
        let anchorRow = proposed.first(where: { existing.contains($0) }) ?? proposed.first
        guard let anchorRow,
            let anchorItem = outlineView.item(atRow: anchorRow)
        else { return proposed }

        let anchor = node(from: anchorItem)
        guard anchor > 0 else { return proposed }
        let parent = arena.parent[Int(anchor)]

        return proposed.filteredIndexSet { row in
            guard let item = outlineView.item(atRow: row) else { return false }
            let candidate = node(from: item)
            // Never the scan root: its parent is itself, so a comparison by
            // parent alone reads it as a sibling of everything at the top level.
            if candidate <= 0 { return false }
            return arena.parent[Int(candidate)] == parent
        }
    }
}

// MARK: - Main window

final class MainWindowController: NSObject, TreemapViewDelegate, NSMenuItemValidation,
    AppCommands, NSMenuDelegate, NSTextViewDelegate
{
    private let window: NSWindow
    private let session = ScanSession()
    /// Deletes waiting out their ten seconds. Empty except while the pane is up.
    private let pendingDeletes = PendingDeletes()
    private var pendingTimer: Timer?
    private let palette = KindPalette()

    private let kindTable = FacetTableView()
    private let treePane = TreePaneView()
    private var kindPane: NSView!
    private var outlineView: FileOutlineView { treePane.outlineView }
    private let treemapView = TreemapView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let cloudBanner = NSView()
    private let cloudBannerLabel = NSTextField(labelWithString: "")
    private var cloudBannerHeight: NSLayoutConstraint!

    private let zoomOutButton = NSButton()
    private let stopButton = NSButton()
    private let refreshButton = NSButton()
    private let openButton = NSButton()
    private let metricPopUp = NSPopUpButton()
    /// Above the left pane: lists the scan by file type or by category.
    private let facetPopUp = NSPopUpButton()
    /// Per-node sizes for what is picked in the left pane, or nil when nothing
    /// is. Shared by the size column, the inspectors and the map.
    private var filteredSizes: [Int64]?
    /// Works out category totals and filtered sizes off the main thread.
    private let facetEngine = FacetEngine()

    private var kindController: FacetTableController!
    private var treeController: TreeController!
    private var welcomeView: WelcomeView!
    private var pendingView: PendingDeletesView!
    /// Which of these is active decides whether the pane has room. Held so the
    /// pane can appear and go without rebuilding the layout.
    private var splitTrailingToContent: NSLayoutConstraint!
    private var splitTrailingToPending: NSLayoutConstraint!
    /// AppKit's about panel, kept so a late update check can redraw it — but
    /// only while it is still on screen.
    private weak var aboutPanel: NSWindow?
    /// The About panel's credits, held so the copy link can report back on
    /// itself for a moment.
    private weak var aboutText: NSTextView?

    /// Stands for "copy the upgrade command" rather than for anywhere to go.
    /// Nothing outside the app ever sees it.
    private static let copyCommandURL = URL(string: "x-diskspace:copy-upgrade-command")!
    private var splitView: NSSplitView!
    private let tooltipView = TooltipView()
    /// Scan generation whose treemap has already been dumped for diagnostics.
    private var dumpedGeneration = -1
    /// Tracks the panel's visibility so reopening can be told from other setting
    /// changes, which must not disturb a width the user has chosen.
    private var kindPaneWasVisible = true

    /// Initial width of the folder pane. The map is what the eye reads first, so
    /// the list starts narrow enough to leave the map the larger share; the
    /// divider is the user's from then on.
    private static let treePaneInitialWidth: CGFloat = 360

    /// Height of the toolbar strip above the panes.
    private static let toolbarHeight: CGFloat = 42
    /// The window opens at this and stays there. Resizing on the first scan
    /// meant the app moved under the user at the moment they were reading it.
    private static let defaultSize = NSSize(width: 1400, height: 900)

    override init() {
        window = NSWindow(
            contentRect: NSRect(
                x: 0, y: 0, width: Self.defaultSize.width, height: Self.defaultSize.height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        super.init()
        window.title = "Disk Space"
        window.center()
        buildUI()
        // Paced only while a scan is running. The same callback reports the end
        // of a scan, a folder refresh and a delete, and those must redraw at
        // once: treated as one more tick, the last redraw was dropped whenever
        // the map had drawn within its pacing interval — up to a second on a
        // large tree — and the map was left showing the tree as it had been.
        session.onRefresh = { [weak self] in
            guard let self else { return }
            self.refresh(live: self.session.isScanning)
        }
        MainMenu.install(target: self)
        NotificationCenter.default.addObserver(
            self, selector: #selector(preferencesChanged),
            name: Preferences.didChange, object: nil)
        DebugLog.announce()
        treemapView.onRendered = { [weak self] image, options in
            PerfReport.shared?.treemapDrawn()
            guard let self, !self.session.isScanning, let arena = self.session.arena else {
                return
            }
            // Once only per completed scan: the dump is large.
            guard self.dumpedGeneration != self.session.generation else { return }
            self.dumpedGeneration = self.session.generation
            DebugLog.dumpTreemap(
                image, arena: arena, palette: self.palette, options: options,
                rootPath: self.session.rootPath)
        }
        SelectionListPanelController.shared.onChoose = { [weak self] node in
            self?.treeController.reveal(node)
            self?.treemapView.highlightedNode = node
        }
        applyPreferences()
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        PerfReport.shared?.windowShown()
        // Asked once at launch. The answer is cached, so opening About later
        // costs nothing and shows the same thing.
        UpdateCheck.check { [weak self] available in
            guard let self, let available, self.welcomeView != nil else { return }
            self.welcomeView.showUpdate(available)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(appBecameActive),
            name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func appBecameActive() {
        guard welcomeView != nil, !welcomeView.isHidden else { return }
        welcomeView.refreshAccessState()
    }

    func scan(path: String) {
        // A new scan replaces the arena the pending tokens point into, so they
        // have to be decided before it starts rather than quietly dropped.
        guard settlePendingBefore({ [weak self] in self?.scan(path: path) }) else { return }
        pendingDeletes.clear()
        AccessGuide.shared.close()

        InformationPanelController.shared.clear()
        SelectionListPanelController.shared.clear()
        window.title = "Disk Space — \(path)"
        welcomeView.isHidden = true
        splitView.isHidden = false
        treemapView.setArena(nil)
        treemapView.highlightedNode = nil
        treemapView.resetLivePacing()
        // The picks belonged to the last tree; carrying them over would open the
        // new scan already filtered, with nothing on screen saying why.
        kindController.clearSelection()
        kindController.clearCategoryTotals()
        facetEngine.reset()
        filteredSizes = nil
        treeController.filteredSizes = nil
        treemapView.filteredSizes = nil
        treeController.resetExpansion()
        stopButton.isEnabled = true
        stopButton.title = "Stop"
        session.start(path: path)
        treemapView.setArena(session.arena)
        refresh()
    }

    // MARK: UI construction

    private func buildUI() {
        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.translatesAutoresizingMaskIntoConstraints = false
        split.addArrangedSubview(makeKindPane())
        split.addArrangedSubview(makeTreePane())
        split.addArrangedSubview(makeTreemapPane())
        // When the window changes size the map should take up the difference.
        // Left to share it out, the split view squeezed this pane below what its
        // columns need, and the last of them dropped out of sight.
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        splitView = split
        // The divider can be dragged shut without the setting changing, so the
        // button follows the pane's real width.
        NotificationCenter.default.addObserver(
            self, selector: #selector(splitViewResized(_:)),
            name: NSSplitView.didResizeSubviewsNotification, object: split)

        welcomeView = WelcomeView(
            onPick: { [weak self] path in self?.scan(path: path) },
            onBrowse: { [weak self] in self?.chooseTarget() })

        let toolbar = makeToolbar()
        pendingView = PendingDeletesView()
        pendingView.model = pendingDeletes
        pendingView.isHidden = true
        pendingView.onDeleteNow = { [weak self] in self?.confirmDeleteNow() }

        let banner = makeCloudBanner()

        let content = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(toolbar)
        content.addSubview(banner)
        content.addSubview(split)
        content.addSubview(pendingView)
        content.addSubview(welcomeView)
        // Last, so it sits above the panes and is never clipped by one.
        content.addSubview(tooltipView)
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: content.topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: Self.toolbarHeight),

            banner.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            banner.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: content.trailingAnchor),

            split.topAnchor.constraint(equalTo: banner.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            split.bottomAnchor.constraint(equalTo: content.bottomAnchor),

            pendingView.topAnchor.constraint(equalTo: banner.bottomAnchor),
            pendingView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            pendingView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            pendingView.widthAnchor.constraint(
                equalToConstant: PendingDeletesView.paneWidth),
            // Up against the title bar rather than under the toolbar strip: the
            // toolbar has nothing in it while the chooser is up — its controls
            // all act on a scan — so leaving a blank band above the update
            // notice only pushed it away from the window's edge.
            welcomeView.topAnchor.constraint(equalTo: content.topAnchor),
            welcomeView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            welcomeView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            welcomeView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        // The pane takes the right-hand edge while it has anything in it, and the
        // split gives up that width. Two constraints rather than one that changes,
        // because swapping which is active is the whole of the animation.
        splitTrailingToContent = split.trailingAnchor.constraint(
            equalTo: content.trailingAnchor)
        splitTrailingToPending = split.trailingAnchor.constraint(
            equalTo: pendingView.leadingAnchor)
        splitTrailingToContent.isActive = true

        preparePendingDeletes()

        // Nothing scanned yet: the three panes would be empty, so offer choices instead.
        split.isHidden = true
        window.contentView = content
        installTitlebarIcon()

        DispatchQueue.main.async { [weak self] in self?.layoutPanes() }
    }

    /// Places both dividers: the file-kind pane at exactly the width its columns
    /// need, and the folder pane at its starting width, leaving the rest to the
    /// map.
    ///
    /// This has to run again after the window grows for scanning. A split view
    /// shares new width out among all three panes, which leaves the kind pane
    /// wider than it was but its columns wider still, so the last one clips.
    private func layoutPanes() {
        let kindWidth = kindPaneDefaultWidth
        splitView.setPosition(kindWidth, ofDividerAt: 0)
        splitView.setPosition(kindWidth + Self.treePaneInitialWidth, ofDividerAt: 1)
    }

    /// Puts the app icon at the leading edge of the title bar.
    ///
    /// macOS shows an icon there only for document windows, via the proxy icon.
    /// This app has no document, so the icon goes in a titlebar accessory instead.
    private func installTitlebarIcon() {
        guard let icon = Assets.appIcon else { return }
        let imageView = NSImageView(image: icon)
        imageView.imageScaling = .scaleProportionallyDown
        imageView.translatesAutoresizingMaskIntoConstraints = false

        let holder = NSView()
        holder.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalToConstant: 18),
            imageView.heightAnchor.constraint(equalToConstant: 18),
            imageView.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 6),
            imageView.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -2),
            imageView.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
            holder.heightAnchor.constraint(equalToConstant: 22),
        ])

        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = holder
        accessory.layoutAttribute = .leading
        window.addTitlebarAccessoryViewController(accessory)
    }

    /// The offer to stop waiting on a sync provider, shown under the toolbar
    /// while a scan is stuck in one.
    ///
    /// It appears only when the scan can see the problem happening — a worker
    /// parked in a provider's folder for seconds — and only when the app was not
    /// already told to skip them. Collapsed to nothing the rest of the time, so
    /// it costs no room and no attention.
    private func makeCloudBanner() -> NSView {
        let bar = cloudBanner
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor

        cloudBannerLabel.font = .systemFont(ofSize: 11)
        cloudBannerLabel.textColor = .secondaryLabelColor
        cloudBannerLabel.lineBreakMode = .byTruncatingMiddle
        cloudBannerLabel.translatesAutoresizingMaskIntoConstraints = false

        let skip = NSButton(
            title: "Skip them", target: self, action: #selector(skipCloudFoldersNow))
        skip.bezelStyle = .rounded
        skip.controlSize = .small
        skip.translatesAutoresizingMaskIntoConstraints = false

        let dismiss = NSButton(
            title: "Keep waiting", target: self, action: #selector(dismissCloudOffer))
        dismiss.isBordered = false
        dismiss.contentTintColor = .secondaryLabelColor
        dismiss.font = .systemFont(ofSize: 11)
        dismiss.translatesAutoresizingMaskIntoConstraints = false

        let rule = NSBox()
        rule.boxType = .separator
        rule.translatesAutoresizingMaskIntoConstraints = false

        bar.addSubview(cloudBannerLabel)
        bar.addSubview(skip)
        bar.addSubview(dismiss)
        bar.addSubview(rule)
        cloudBannerHeight = bar.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            cloudBannerHeight,
            cloudBannerLabel.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            cloudBannerLabel.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            skip.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            skip.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            dismiss.trailingAnchor.constraint(equalTo: skip.leadingAnchor, constant: -8),
            dismiss.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            cloudBannerLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: dismiss.leadingAnchor, constant: -10),
            rule.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            rule.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
        ])
        bar.isHidden = true
        return bar
    }

    /// Shows the offer while a scan is waiting on a provider's folder, and takes
    /// it away the moment that stops being true.
    private func updateCloudBanner() {
        let offer =
            session.isScanning && session.isStalledInCloudFolder
            && !session.didOfferCloudSkip && !session.cloudOfferDismissed
        if offer {
            let folder = (session.currentPath as NSString?)?.lastPathComponent
            let what =
                folder.map { "Waiting on “\($0)”, which is stored online." }
                ?? "Waiting on a folder stored online."
            cloudBannerLabel.stringValue =
                what + " Its contents may have to be fetched before they can be measured."
        }
        setCloudBanner(visible: offer)
    }

    @objc private func skipCloudFoldersNow() {
        session.skipCloudFoldersForThisScan()
        setCloudBanner(visible: false)
    }

    @objc private func dismissCloudOffer() {
        session.cloudOfferDismissed = true
        setCloudBanner(visible: false)
    }

    private func setCloudBanner(visible: Bool) {
        guard cloudBanner.isHidden == visible else { return }
        cloudBanner.isHidden = !visible
        cloudBannerHeight.constant = visible ? 30 : 0
    }

    private func makeToolbar() -> NSView {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false

        openButton.title = "Open…"
        openButton.target = self
        openButton.action = #selector(showWelcome)
        openButton.bezelStyle = .rounded
        openButton.translatesAutoresizingMaskIntoConstraints = false
        // Both of these act on a scan, so they have nothing to offer the chooser
        // — which starts on screen, hence hidden from the outset.
        openButton.isHidden = true
        metricPopUp.isHidden = true

        metricPopUp.translatesAutoresizingMaskIntoConstraints = false
        metricPopUp.target = self
        metricPopUp.action = #selector(metricChanged)
        for m in SizeMetric.allCases { metricPopUp.addItem(withTitle: m.title) }
        metricPopUp.selectItem(at: SizeMetric.total.rawValue)

        // Zooming in happens by double-clicking a block or from the View menu, so
        // only the way back out needs a button.
        //
        // The glyph is drawn at a fixed 14pt with a space before the label, and
        // the button is given a width beyond what its content needs, so the icon
        // and text sit in the middle with even margins rather than filling the
        // bezel edge to edge.
        zoomOutButton.image = Assets.sized(Assets.zoomOut, 14)
        zoomOutButton.imagePosition = .imageLeading
        zoomOutButton.imageScaling = .scaleNone
        zoomOutButton.attributedTitle = NSAttributedString(
            string: "  Zoom Out",
            attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .regular)])
        zoomOutButton.bezelStyle = .texturedRounded
        zoomOutButton.controlSize = .large
        zoomOutButton.target = self
        zoomOutButton.action = #selector(zoomOutButtonPressed)
        zoomOutButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            zoomOutButton.heightAnchor.constraint(equalToConstant: 32),
            zoomOutButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 124),
        ])
        zoomOutButton.isHidden = true
        zoomOutButton.translatesAutoresizingMaskIntoConstraints = false

        stopButton.title = "Stop"
        stopButton.bezelStyle = .rounded
        stopButton.target = self
        stopButton.action = #selector(stopScan)
        stopButton.toolTip = "Stop scanning and keep what has been found so far"
        stopButton.isHidden = true
        stopButton.translatesAutoresizingMaskIntoConstraints = false

        refreshButton.title = "Refresh"
        refreshButton.bezelStyle = .rounded
        refreshButton.target = self
        refreshButton.action = #selector(refreshEverything)
        refreshButton.toolTip = "Scan the whole tree again"
        refreshButton.isHidden = true
        refreshButton.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        bar.addSubview(openButton)
        bar.addSubview(metricPopUp)
        bar.addSubview(statusLabel)
        bar.addSubview(stopButton)
        bar.addSubview(zoomOutButton)
        bar.addSubview(refreshButton)
        NSLayoutConstraint.activate([
            openButton.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10),
            openButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            metricPopUp.leadingAnchor.constraint(equalTo: openButton.trailingAnchor, constant: 10),
            metricPopUp.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            metricPopUp.widthAnchor.constraint(equalToConstant: 210),
            statusLabel.leadingAnchor.constraint(equalTo: metricPopUp.trailingAnchor, constant: 14),
            statusLabel.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            refreshButton.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
            refreshButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            stopButton.trailingAnchor.constraint(
                equalTo: refreshButton.leadingAnchor, constant: -8),
            stopButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            zoomOutButton.trailingAnchor.constraint(
                equalTo: stopButton.leadingAnchor, constant: -8),
            zoomOutButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            statusLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: zoomOutButton.leadingAnchor, constant: -10),
        ])
        return bar
    }

    private func makeKindPane() -> NSView {
        kindTable.usesAlternatingRowBackgroundColors = true
        kindTable.rowHeight = 18
        kindTable.allowsColumnResizing = true

        let colour = NSTableColumn(identifier: .init("colour"))
        colour.title = ""
        colour.width = 18
        colour.minWidth = 18
        colour.maxWidth = 18
        kindTable.addTableColumn(colour)

        let kind = NSTableColumn(identifier: .init("kind"))
        kind.title = Facet.initial.columnTitle
        // Wide enough for the longest category name ("Virtual Machines") as well
        // as the file-type names.
        kind.width = 150
        kind.minWidth = 150
        kind.sortDescriptorPrototype = NSSortDescriptor(key: "kind", ascending: true)
        kindTable.addTableColumn(kind)

        let size = NSTableColumn(identifier: .init("size"))
        size.title = "Size"
        size.width = 72
        size.minWidth = 72
        size.sortDescriptorPrototype = NSSortDescriptor(key: "size", ascending: false)
        kindTable.addTableColumn(size)

        let files = NSTableColumn(identifier: .init("files"))
        files.title = "File count"
        files.width = 78
        files.minWidth = 78
        files.sortDescriptorPrototype = NSSortDescriptor(key: "files", ascending: false)
        kindTable.addTableColumn(files)

        kindTable.sortDescriptors = [NSSortDescriptor(key: "size", ascending: false)]
        kindController = FacetTableController(tableView: kindTable, palette: palette)
        kindController.session = session
        kindController.onSelectionChanged = { [weak self] _ in
            self?.requestFacets(paced: false)
        }
        facetEngine.onResult = { [weak self] request, pass in
            self?.applyFacetPass(request, pass)
        }
        let scroll = scrollWrapping(kindTable)

        // Chooses what the table lists. Above the table rather than in the
        // toolbar, because it belongs to this pane and goes when the pane does.
        facetPopUp.removeAllItems()
        for facet in [Facet.fileTypes, .categories] {
            facetPopUp.addItem(withTitle: facet.title)
            facetPopUp.lastItem?.tag = facet.rawValue
        }
        facetPopUp.selectItem(withTag: Facet.initial.rawValue)
        facetPopUp.controlSize = .small
        facetPopUp.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        facetPopUp.target = self
        facetPopUp.action = #selector(facetChanged(_:))
        facetPopUp.toolTip = "List the scan by file type or by storage category"
        facetPopUp.translatesAutoresizingMaskIntoConstraints = false

        let pane = NSView()
        pane.translatesAutoresizingMaskIntoConstraints = false
        pane.addSubview(facetPopUp)
        pane.addSubview(scroll)
        NSLayoutConstraint.activate([
            facetPopUp.topAnchor.constraint(equalTo: pane.topAnchor, constant: 6),
            facetPopUp.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 6),
            facetPopUp.trailingAnchor.constraint(
                lessThanOrEqualTo: pane.trailingAnchor, constant: -6),
            scroll.topAnchor.constraint(equalTo: facetPopUp.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
        ])
        kindPane = pane
        return pane
    }

    @objc private func facetChanged(_ sender: NSPopUpButton) {
        let facet = Facet(rawValue: sender.selectedTag()) ?? .fileTypes
        // Clears the selection, which reports back through requestFacets; that
        // also asks for the category totals when switching to Categories.
        kindController.setFacet(facet)
    }

    /// Asks the background engine for whatever the left pane needs now: the
    /// category totals while Categories is showing, and per-node sizes while
    /// anything is picked.
    ///
    /// `paced` is for the refresh tick, which arrives ten times a second during a
    /// scan; a user's pick or a switch of view is answered at once. Clearing the
    /// selection needs no pass at all, so the filter comes off immediately.
    private func requestFacets(paced: Bool) {
        let selection = kindController.selection
        if selection == nil, filteredSizes != nil { setFilteredSizes(nil) }
        let wantTotals = kindController.facet == .categories
        guard let arena = session.arena, wantTotals || selection != nil else { return }
        facetEngine.submit(
            FacetEngine.Request(
                arena: arena, totals: wantTotals, selection: selection, metric: session.metric,
                useLogical: !Preferences.shared.showPhysicalFileSize,
                appendOnly: session.treeIsAppendOnly),
            paced: paced && session.isScanning)
    }

    /// Takes a finished pass, if it still describes what is on screen.
    private func applyFacetPass(_ request: FacetEngine.Request, _ pass: Facets.Pass) {
        // A pass for a scan that has been replaced, or for a different size
        // figure, would put the wrong numbers up; a newer request is on its way.
        guard request.arena === session.arena, request.metric == session.metric,
            request.useLogical == !Preferences.shared.showPhysicalFileSize
        else { return }
        if let totals = pass.totals, kindController.facet == .categories {
            kindController.setCategoryTotals(totals)
            PerfReport.shared?.categoryTotalsShown()
        }
        if let sizes = pass.sizes, request.selection == kindController.selection {
            setFilteredSizes(sizes)
        }
    }

    /// Puts a filter (or none) on the size column, the tree and the map.
    private func setFilteredSizes(_ sizes: [Int64]?) {
        filteredSizes = sizes
        treeController.filteredSizes = sizes
        treeController.refresh()
        treePane.reloadPinnedColumn()
        treemapView.filteredSizes = sizes
        if session.isScanning { treemapView.liveRefresh() } else { treemapView.refresh() }
    }

    private func makeTreePane() -> NSView {
        let name = NSTableColumn(identifier: .init("name"))
        let header = InsetHeaderCell(textCell: "Name")
        header.alignment = .left
        header.font = NSFont.systemFont(ofSize: 11)
        // Both header buttons share this row: they start at 5pt and occupy
        // 16 + 6 + 16pt, ending at 43pt. The title sits 8pt past that.
        header.leadingInset = 51
        name.headerCell = header
        name.title = "Name"
        name.width = 320
        name.minWidth = 120
        outlineView.addTableColumn(name)

        // Same command as the context menu, and disabled in the same conditions:
        // moveToTrash checks for a scan of its own.
        outlineView.onDeleteKey = { [weak self] in self?.moveToTrash() }

        treePane.collapseButton.target = self
        treePane.collapseButton.action = #selector(collapseAll)
        treePane.sidePanelButton.target = self
        treePane.sidePanelButton.action = #selector(toggleSidePanel)
        outlineView.outlineTableColumn = name

        treePane.sizeTextForRow = { [weak self] row in
            guard let self, let arena = self.session.arena,
                let item = self.outlineView.item(atRow: row) as? NSNumber
            else { return "" }
            let node = Int(item.int32Value)
            guard node < arena.count else { return "" }
            return Format.bytes(self.displaySize(arena, node))
        }
        treePane.nameTextForRow = { [weak self] row in
            guard let self, let arena = self.session.arena,
                let item = self.outlineView.item(atRow: row) as? NSNumber
            else { return "" }
            let node = Int(item.int32Value)
            guard node < arena.count else { return "" }
            return node == 0 ? self.session.rootPath : arena.name(node)
        }

        treeController = TreeController(outlineView: outlineView, palette: palette)
        treeController.onRowsChanged = { [weak self] in self?.treePane.reloadPinnedColumn() }
        treeController.session = session
        treeController.onSelect = { [weak self] node in
            guard let self else { return }
            // Walking down the list walks the highlight into smaller parts of the
            // same rectangle, which is what keeps the map usable as a fixed frame
            // of reference.
            self.treemapView.highlightedNode = node
            self.updateInspectors(for: node)
        }

        // Built when it opens rather than once, because what belongs in it
        // depends on how many rows are selected by then. Titled so that
        // menuNeedsUpdate can tell it from the other menu this class serves.
        let menu = NSMenu(title: "Tree Row")
        menu.delegate = self
        outlineView.menu = menu

        return treePane
    }

    private func makeTreemapPane() -> NSView {
        treemapView.delegate = self
        treemapView.translatesAutoresizingMaskIntoConstraints = false
        return treemapView
    }

    private func scrollWrapping(_ view: NSView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = view
        scroll.translatesAutoresizingMaskIntoConstraints = false
        return scroll
    }

    // MARK: Refresh

    /// `live` marks the periodic tick during a scan, which lets the treemap pace
    /// itself. Everything else — settings, metric changes, scan completion — must
    /// redraw at once.
    private func refresh(live: Bool = false) {
        updateMetricAvailability()
        if !palette.useConsistentColours, let scanner = session.scanner {
            palette.setRanking(
                scanner.kindTotals(metric: session.metric)
                    .sorted { $0.bytes > $1.bytes }.map(\.kind))
        }
        kindController.refresh()
        // Off the main thread; the results arrive through applyFacetPass.
        requestFacets(paced: true)
        treeController.refresh()
        if live { treemapView.liveRefresh() } else { treemapView.refresh() }
        zoomOutButton.isHidden = !treemapView.canZoomOut
        stopButton.isHidden = !session.isScanning
        updateCloudBanner()
        // These belong to the results, so they appear with them and never on the
        // chooser.
        let onChooser = splitView.isHidden
        refreshButton.isHidden = onChooser
        openButton.isHidden = onChooser
        metricPopUp.isHidden = onChooser
        refreshButton.isEnabled = !session.isScanning

        guard let arena = session.arena, arena.count > 0 else {
            statusLabel.stringValue = session.isScanning ? "Starting scan…" : ""
            return
        }
        // What is still in the tree, not every slot ever allocated: a deleted
        // folder keeps its slot so the delete can be undone, and counting those
        // made the folder count go up when something was deleted.
        let nodes = session.scanner.map { Int($0.liveNodeCount) } ?? arena.count
        if let perf = PerfReport.shared, !splitView.isHidden {
            if arena.count > 1 { perf.firstResults() }
            if !session.isScanning { perf.scanCompleted(entries: nodes) }
        }
        let files = Int(arena.fileCount[0])
        let bytes = arena.allocated[0]
        let counts =
            "\(Format.count(files)) files · \(Format.count(nodes - files)) folders · \(Format.bytes(bytes))"
        if session.isScanning {
            var line = "Scanning… \(counts) · \(String(format: "%.1fs", session.elapsed))"
            // Cloud-backed folders block for seconds at a time. Saying which one
            // turns a frozen count into an explanation.
            if let path = session.currentPath, !path.isEmpty {
                let name = (path as NSString).lastPathComponent
                line += session.isStalled ? "  —  waiting on \(name)" : "  —  \(name)"
            }
            statusLabel.stringValue = line
        } else {
            let headline = session.wasStopped ? "Scan stopped" : "Scan complete"
            var line = "\(headline) · \(counts) · \(String(format: "%.1fs", session.elapsed))"
            // A total that is missing a tree has to say so, or it is simply
            // wrong and nothing on screen admits it.
            if session.unreadCloudFolders > 0 {
                let n = session.unreadCloudFolders
                // "not counted" rather than "left unread": each one stands for
                // a whole subtree missing from the totals, not a row.
                line +=
                    "  —  contents of \(n) online \(n == 1 ? "folder" : "folders") not counted"
            }
            if session.metric != .total {
                line += "  —  \(session.metric.title): \(Format.bytes(arena.size(session.metric, 0)))"
            }
            statusLabel.stringValue = line
        }
    }

    // MARK: Actions

    /// Returns to the chooser rather than straight to the file panel, so the
    /// quick picks are on offer again and not just "some other folder". The
    /// window keeps whatever size it has: it was sized for a treemap, and the
    /// chooser centres itself in however much room it is given.
    @objc func showWelcome() {
        guard welcomeView.isHidden else { return }
        // Going back to the chooser throws the scan away, and the undo tokens
        // point into it.
        guard settlePendingBefore({ [weak self] in self?.showWelcome() }) else { return }
        // Nothing leads back to the results from here, so a scan still running
        // would be publishing into views no one can reach.
        session.cancel()
        treemapView.setArena(nil)
        treemapView.highlightedNode = nil
        InformationPanelController.shared.clear()
        SelectionListPanelController.shared.clear()
        window.title = "Disk Space"
        splitView.isHidden = true
        welcomeView.isHidden = false
        welcomeView.refreshAccessState()
        refresh()
    }

    /// The standard about panel, filled in properly.
    ///
    /// AppKit's default shows the name, version and copyright and nothing else.
    /// The credits field takes an attributed string, and the panel renders it in
    /// a text view, so links in it are live.
    @objc func showAbout(_ sender: Any?) {
        presentAbout(update: UpdateCheck.cachedResult)
        // Asked on every open rather than at launch, so it is the user's own
        // action that reaches the network, and never a background one.
        UpdateCheck.check { [weak self] available in
            guard let self, let available else { return }
            // Only redraw a panel the user still has open.
            guard self.aboutPanel?.isVisible == true else { return }
            self.presentAbout(update: available)
        }
    }

    /// The standard about panel, filled in properly.
    ///
    /// AppKit's default shows the name, version and copyright and nothing else.
    /// The credits field takes an attributed string, and the panel renders it in
    /// a text view, so links in it are live.
    private func presentAbout(update: UpdateCheck.Available?) {
        let body = NSMutableAttributedString()
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.labelColor,
        ]
        let centred = NSMutableParagraphStyle()
        centred.alignment = .center
        centred.lineSpacing = 2
        var paragraph = base
        paragraph[.paragraphStyle] = centred

        body.append(
            NSAttributedString(
                string: "Find out where your disk space went. Scans a folder or a "
                    + "whole volume in parallel and shows the results as they arrive, "
                    + "with a treemap of every file and four measures of size — "
                    + "including what has only appeared recently.\n\n",
                attributes: paragraph))

        if let update {
            var notice = paragraph
            notice[.font] = NSFont.systemFont(ofSize: 11, weight: .semibold)
            body.append(
                NSAttributedString(
                    string: "Version \(update.version) is available. ",
                    attributes: notice))
            if InstallSource.isHomebrew {
                // Brew owns this copy; a disk image would overwrite it behind
                // brew's back. The panel takes attributed text and no controls,
                // so the command is spelled out here — the copy button for it is
                // on the welcome screen's banner.
                body.append(NSAttributedString(string: "Run ", attributes: notice))
                var code = notice
                code[.font] = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
                body.append(
                    NSAttributedString(
                        string: InstallSource.upgradeCommand, attributes: code))
                body.append(NSAttributedString(string: "  ", attributes: notice))
                body.append(
                    link("Copy", Self.copyCommandURL.absoluteString, base: notice))
            } else {
                body.append(
                    link("Download it", update.downloads.absoluteString, base: notice))
            }
            body.append(NSAttributedString(string: "\n\n", attributes: paragraph))
        }

        body.append(NSAttributedString(string: "Built by ", attributes: paragraph))
        body.append(link("Chofter Apps", "https://www.chofter.com", base: paragraph))
        body.append(NSAttributedString(string: "\n", attributes: paragraph))
        body.append(link("diskspace.io", "https://diskspace.io", base: paragraph))

        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Disk Space",
            .credits: body,
        ])
        NSApp.activate(ignoringOtherApps: true)
        aboutPanel = NSApp.keyWindow
        // The panel is Apple's and holds only text, so the copy control has to
        // be a link. Taking the text view's delegate is what keeps the click
        // inside the app rather than handing a made-up url to the system.
        aboutText = aboutPanel?.contentView.flatMap(firstTextView)
        aboutText?.delegate = self
    }

    private func link(
        _ text: String, _ url: String, base: [NSAttributedString.Key: Any]
    ) -> NSAttributedString {
        var attributes = base
        attributes[.link] = URL(string: url)!
        return NSAttributedString(string: text, attributes: attributes)
    }

    func textView(
        _ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int
    ) -> Bool {
        let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
        // Every other link in the panel is a real address, and saying so hands
        // it back to AppKit to open in the usual way.
        guard url == Self.copyCommandURL else { return false }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(InstallSource.upgradeCommand, forType: .string)
        // A copy that gives no sign of having happened reads as a dud.
        setCopyLink(to: "Copied")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.setCopyLink(to: "Copy")
        }
        return true
    }

    /// Rewrites the copy link's words in place, keeping it a link.
    private func setCopyLink(to title: String) {
        guard let storage = aboutText?.textStorage else { return }
        var target: NSRange?
        storage.enumerateAttribute(
            .link, in: NSRange(location: 0, length: storage.length)
        ) { value, range, stop in
            if (value as? URL) == Self.copyCommandURL {
                target = range
                stop.pointee = true
            }
        }
        guard let target else { return }
        let attributes = storage.attributes(at: target.location, effectiveRange: nil)
        storage.replaceCharacters(
            in: target, with: NSAttributedString(string: title, attributes: attributes))
    }

    /// The first text view anywhere under `view`. The About panel's layout is
    /// Apple's, so the credits are found rather than assumed to be in one place.
    private func firstTextView(in view: NSView) -> NSTextView? {
        if let text = view as? NSTextView { return text }
        for sub in view.subviews {
            if let found = firstTextView(in: sub) { return found }
        }
        return nil
    }

    /// Scans the right-clicked folder again, and only that folder.
    ///
    /// Everything recorded under it is thrown away first, so a folder whose
    /// contents have been deleted since the scan drops to zero instead of
    /// keeping figures that no longer describe anything.
    @objc func refreshFolder() {
        guard !session.isScanning, let node = treeController.selectedNode(),
            let arena = session.arena, arena.isDirectory(Int(node))
        else { return }
        treemapView.highlightedNode = nil
        treeController.resetExpansion()
        session.refresh(node: node)
        refresh()
    }

    /// Scans the whole tree again from the top.
    @objc func refreshEverything() {
        guard !session.isScanning, !session.rootPath.isEmpty else { return }
        scan(path: session.rootPath)
    }

    /// Ends the walk where it stands. What has been found stays on screen and
    /// stays usable — a partial answer is often the answer.
    @objc func stopScan() {
        session.stop()
        stopButton.isEnabled = false
        stopButton.title = "Stopping…"
    }

    @objc func chooseTarget() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a folder or volume to scan"
        // A disk-space tool has to be able to reach the folders that actually fill
        // up. ~/Library carries the hidden flag, and dot-directories like .gradle
        // and .npm are some of the largest things in a home folder — the panel
        // hides all of them by default.
        panel.showsHiddenFiles = true
        // Bundles are directories worth measuring, not opaque single items.
        panel.treatsFilePackagesAsDirectories = true
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory())
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.scan(path: url.path)
        }
    }

    @objc private func metricChanged() {
        guard let m = SizeMetric(rawValue: metricPopUp.indexOfSelectedItem) else { return }
        session.metric = m
        treemapView.metric = m
        // Both views start over: a drill-down that made sense for total size is
        // rarely where the recently-added bytes are.
        treemapView.resetZoom()
        treemapView.highlightedNode = nil
        treeController.collapseToRoot()
        // The size column header names whichever figure is on show, so a screenshot
        // of the window is never ambiguous about what it is measuring.
        outlineView.tableColumns.first(where: { $0.identifier.rawValue == "size" })?.title =
            m == .total ? "Size" : m.title
        refresh()
    }

    /// "Added Since Last Scan" is meaningless without a baseline; say so rather
    /// than silently showing zeros.
    private func updateMetricAvailability() {
        let hasBaseline = session.sinceLastScanBaseline != nil
        if let item = metricPopUp.item(at: SizeMetric.addedSinceLastScan.rawValue) {
            item.isEnabled = hasBaseline
            item.title = hasBaseline
                ? SizeMetric.addedSinceLastScan.title
                : SizeMetric.addedSinceLastScan.title + " (no previous scan)"
        }
    }

    @objc private func zoomOutButtonPressed() { treemapView.zoomOut() }

    /// Whether the file-kind panel is actually on screen. Not the same as the
    /// setting: the divider can be dragged shut, which leaves the pane present but
    /// zero points wide.
    private var isKindPaneVisible: Bool {
        guard let kindPane, !kindPane.isHidden else { return false }
        return kindPane.frame.width > 1
    }

    /// Width the file-kind panel needs to show every column in full.
    ///
    /// Computed from the columns rather than fixed, so it stays correct if a
    /// column is resized or the small-font setting changes the layout.
    private var kindPaneRequiredWidth: CGFloat {
        let columns = kindTable.tableColumns
        guard !columns.isEmpty else { return 300 }
        let content = columns.reduce(0) { $0 + $1.width }
        let spacing = kindTable.intercellSpacing.width * CGFloat(columns.count - 1)
        // Allowance for the scroller and the table's edge insets.
        return ceil(content + spacing + 26)
    }

    /// Width the pane opens at: exactly what the columns need, so every column
    /// shows in full and none is padded out. The divider is the user's to move
    /// from there.
    ///
    /// Taken from the columns' minimum widths, not their current ones. The table
    /// stretches its last column to fill whatever room the pane has, so measuring
    /// the current widths reads back whatever width the pane already had.
    private var kindPaneDefaultWidth: CGFloat {
        let columns = kindTable.tableColumns
        guard !columns.isEmpty else { return 600 }
        let content = columns.reduce(0) { $0 + $1.minWidth }
        let spacing = kindTable.intercellSpacing.width * CGFloat(columns.count - 1)
        return ceil(content + spacing + 26)
    }

    private func updateSidePanelButton() {
        let visible = isKindPaneVisible
        treePane.sidePanelButton.image = visible ? Assets.sideHide : Assets.sideShow
        treePane.sidePanelButton.toolTip = visible ? "Hide file kinds" : "Show file kinds"
    }

    @objc private func toggleSidePanel(_ sender: Any?) {
        if isKindPaneVisible {
            Preferences.shared.showFileKindStatistics = false
        } else if Preferences.shared.showFileKindStatistics {
            // Present but dragged shut, so the setting is already on and changing
            // it would notify nothing. Restore the width directly.
            splitView.setPosition(kindPaneDefaultWidth, ofDividerAt: 0)
            updateSidePanelButton()
        } else {
            // applyPreferences reopens it at the width its columns need.
            Preferences.shared.showFileKindStatistics = true
        }
    }

    @objc private func splitViewResized(_ note: Notification) {
        updateSidePanelButton()
    }

    /// Returns the tree to how it looked when the scan finished: everything shut
    /// except the root.
    @objc private func collapseAll(_ sender: Any?) {
        treeController.collapseToRoot()
        treeController.refresh()
        treePane.reloadPinnedColumn()
    }

    @objc private func zoomInToSelection() {
        guard let node = treeController.selectedNode(), let arena = session.arena,
            arena.isDirectory(Int(node))
        else { return }
        treemapView.zoom(toNode: node)
    }

    @objc private func zoomTreemapHere() {
        guard let node = treeController.selectedNode() else { return }
        treemapView.zoom(toNode: node)
    }

    @objc private func revealInFinder() {
        guard let node = treeController.selectedNode(), let arena = session.arena else { return }
        NSWorkspace.shared.activateFileViewerSelecting([
            URL(fileURLWithPath: arena.path(Int(node)))
        ])
    }

    @objc private func copyPath() {
        guard let node = treeController.selectedNode(), let arena = session.arena else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(arena.path(Int(node)), forType: .string)
    }

    @objc private func moveToTrash() {
        guard let arena = session.arena, let scanner = session.scanner else { return }

        // Everything selected, not just the row that was last touched.
        //
        // Shallowest first, so that when a folder and something inside it are
        // both selected the folder is the one that gets queued: the model
        // refuses the other as already going, and deleting the folder deletes it
        // anyway.
        let targets = treeController.selectedNodes()
            .filter { $0 > 0 }
            .sorted { a, b in
                func depth(_ start: Int32) -> Int {
                    var n = start
                    var d = 0
                    while n > 0 {
                        n = arena.parent[Int(n)]
                        d += 1
                    }
                    return d
                }
                let da = depth(a), db = depth(b)
                return da == db ? a < b : da < db
            }
        guard !targets.isEmpty else { return }

        // No confirmation, and nothing deleted yet. Each entry goes into the
        // pending pane with ten seconds and a button on it, which answers "are
        // you sure" better than a dialog that appears before anything has
        // happened.
        pendingDeletes.scanner = scanner
        for node in targets {
            let path = arena.path(Int(node))
            pendingDeletes.add(
                node: node, url: URL(fileURLWithPath: path),
                name: (path as NSString).lastPathComponent,
                bytes: displaySize(arena, Int(node)))
        }
        treemapView.highlightedNode = nil
        updateInspectors(for: targets[0])
    }

    /// Wire the pending list up to the Trash and to the views. Called once.
    private func preparePendingDeletes() {
        pendingDeletes.deleter = { url in
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        pendingDeletes.onChanged = { [weak self] in
            guard let self else { return }
            // The pane may have just appeared or gone, which changes the layout,
            // and the figures moved, so everything that draws them is stale.
            let showing = !self.pendingDeletes.isEmpty
            self.pendingView.isHidden = !showing
            self.splitTrailingToContent.isActive = !showing
            self.splitTrailingToPending.isActive = showing
            self.pendingView.refresh()
            // Before the refresh: the rows themselves changed, not just their
            // figures, and the cached child lists still hold what was removed.
            self.treeController.invalidateRows()
            self.refresh()

            // The countdown needs a clock, and only while there is something to
            // count.
            if showing, self.pendingTimer == nil {
                self.pendingTimer = Timer.scheduledTimer(
                    withTimeInterval: 0.1, repeats: true
                ) { [weak self] _ in
                    guard let self else { return }
                    if self.pendingDeletes.tick(0.1) { self.pendingView.refresh() }
                }
            } else if !showing {
                self.pendingTimer?.invalidate()
                self.pendingTimer = nil
            }
        }
        pendingDeletes.onFailed = { [weak self] url, reason in
            // It is back in the figures by the time this runs, which is why the
            // wording says it is still there rather than that it failed to go.
            let alert = NSAlert()
            alert.messageText = "Could not move it to the Trash"
            alert.informativeText =
                "\(url.path) - \(reason). It is still where it was."
            alert.alertStyle = .warning
            guard let self else { return }
            alert.beginSheetModal(for: self.window)
        }
    }

    /// "Delete Now" in the pane: everything goes, without the rest of the
    /// countdown, once it has been confirmed.
    private func confirmDeleteNow() {
        let count = pendingDeletes.count
        let alert = NSAlert()
        alert.messageText = "Delete now?"
        alert.informativeText =
            "\(count == 1 ? "1 item" : "\(count) items") will go to the Trash straight away, "
            + "without the rest of the countdown. This cannot be undone from here."
        alert.addButton(withTitle: "Delete Them")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        if alert.runModal() == .alertFirstButtonReturn { pendingDeletes.flushAll() }
    }

    /// Asked as the application is quitting. True when there is nothing waiting,
    /// or when the question has been answered one way or the other.
    func settlePendingBeforeQuitting() -> Bool {
        if pendingDeletes.isEmpty { return true }
        var decided = false
        _ = settlePendingBefore { decided = true }
        return decided
    }

    /// Ask what to do about the pending deletes before `proceed` throws the scan
    /// away. False when the question was asked and the caller should stop.
    @discardableResult
    private func settlePendingBefore(_ proceed: @escaping () -> Void) -> Bool {
        if pendingDeletes.isEmpty { return true }

        // The clocks stop while the question is up. One of the answers is "put
        // them all back", and a file that deleted itself while somebody was
        // reading the question would make that answer a lie.
        pendingDeletes.pause()

        let count = pendingDeletes.count
        let alert = NSAlert()
        alert.messageText = "Pending deletes"
        alert.informativeText =
            "\(count == 1 ? "1 item is" : "\(count) items are") waiting to be deleted. "
            + "Leaving this scan deletes them immediately."
        alert.addButton(withTitle: "Delete Them")
        alert.addButton(withTitle: "Put Them Back")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            pendingDeletes.flushAll()
        case .alertSecondButtonReturn:
            pendingDeletes.undoAll()
        default:
            pendingDeletes.resume()
            return false
        }
        pendingDeletes.resume()
        proceed()
        return false
    }

    /// What `--perf-report` does to a finished scan, each timed from the action
    /// until the app is idle again. Ordinary things a user does, through the same
    /// views and methods their clicks reach. A change that adds something a user
    /// can do to a scan should add it here, or it goes unmeasured.
    ///
    /// The list is run several times and the quickest of each kept, so every
    /// action has to mean the same thing on each pass: the unnamed first entry
    /// puts back what the previous pass changed, and the rows picked move down
    /// one so that selecting is never re-selecting.
    func perfInteractions(pass: Int) -> [(key: String, action: () -> Void)] {
        var list: [(key: String, action: () -> Void)] = []
        if pass > 0 {
            list.append(("", { [self] in
                kindTable.deselectAll(nil)
                outlineView.deselectAll(nil)
                if outlineView.numberOfRows > 1 {
                    outlineView.collapseItem(outlineView.item(atRow: 1))
                }
            }))
        }
        return list + [
            ("resize_redraw_ms", { [self] in
                // Smaller, then back, then smaller: the same amount of map to
                // redraw each time.
                let sign: CGFloat = pass % 2 == 0 ? -1 : 1
                var frame = window.frame
                frame.size.width += sign * 160
                frame.size.height += sign * 100
                window.setFrame(frame, display: true)
            }),
            // Row 0 is the scanned folder; row 1 is the biggest thing in it.
            ("expand_folder_ms", { [self] in
                guard outlineView.numberOfRows > 1 else { return }
                outlineView.expandItem(outlineView.item(atRow: 1))
            }),
            ("select_row_ms", { [self] in
                guard outlineView.numberOfRows > 1 else { return }
                outlineView.selectRowIndexes(
                    IndexSet(integer: min(2 + pass, outlineView.numberOfRows - 1)),
                    byExtendingSelection: false)
            }),
            ("zoom_in_ms", { [self] in
                guard outlineView.numberOfRows > 1,
                    let item = outlineView.item(atRow: 1) as? NSNumber
                else { return }
                treemapView.zoom(toNode: item.int32Value)
            }),
            ("zoom_out_ms", { [self] in treemapView.zoomOut() }),
            ("select_left_row_ms", { [self] in
                guard kindTable.numberOfRows > 0 else { return }
                kindTable.selectRowIndexes(
                    IndexSet(integer: min(pass, kindTable.numberOfRows - 1)),
                    byExtendingSelection: false)
            }),
        ]
    }

    /// The size to show, honouring the physical/logical setting. Only the total has
    /// both forms; the recency figures are accumulated from occupied space alone.
    func displaySize(_ arena: NodeArena, _ node: Int) -> Int64 {
        // Under a filter every figure on screen counts only the selected content,
        // so a folder's size agrees with the block it is drawn as.
        if let filteredSizes {
            return node >= 0 && node < filteredSizes.count ? filteredSizes[node] : 0
        }
        if !Preferences.shared.showPhysicalFileSize, session.metric == .total {
            return arena.logical[node]
        }
        return arena.size(session.metric, node)
    }

    /// Pushes the current selection to the Information and Selection panels.
    private func updateInspectors(for node: Int32) {
        guard let arena = session.arena, node >= 0, Int(node) < arena.count else { return }
        DebugLog.dumpSelection(
            node: node, arena: arena, image: treemapView.currentImage, palette: palette,
            metric: session.metric, displaySize: displaySize(arena, Int(node)))
        InformationPanelController.shared.update(
            arena: arena, node: Int(node),
            sizeText: Format.bytes(displaySize(arena, Int(node))))
        SelectionListPanelController.shared.update(arena: arena, node: node) { index in
            Format.bytes(self.displaySize(arena, index))
        }
    }

    // MARK: - Menu commands

    func showPreferences(_ sender: Any?) { PreferencesWindowController.shared.show() }
    func openFolder(_ sender: Any?) { showWelcome() }
    func zoomIn(_ sender: Any?) { zoomInToSelection() }
    func zoomOut(_ sender: Any?) { treemapView.zoomOut() }

    func zoomOutTo(_ sender: Any?) {
        guard let item = sender as? NSMenuItem else { return }
        // Pop back to the chosen level, then let the normal zoom-out animation run
        // for the final step so the motion still reads as leaving a folder.
        let target = Int32(item.tag)
        while treemapView.canZoomOut, treemapView.zoomedNode != target {
            treemapView.zoomOut()
        }
    }

    func selectParentFolder(_ sender: Any?) {
        guard let arena = session.arena, let node = treeController.selectedNode(), node != 0
        else { return }
        let parent = arena.parent[Int(node)]
        treeController.reveal(parent)
        treemapView.highlightedNode = parent
    }

    func toggleFreeSpace(_ sender: Any?) {
        Preferences.shared.showFreeSpace.toggle()
    }
    func toggleOtherSpace(_ sender: Any?) {
        Preferences.shared.showOtherSpace.toggle()
    }
    func togglePackageContents(_ sender: Any?) {
        Preferences.shared.showPackageContents.toggle()
    }
    func toggleLogicalSize(_ sender: Any?) {
        // The menu offers the logical size, the setting stores the physical one.
        Preferences.shared.showPhysicalFileSize.toggle()
    }
    func toggleSplitHorizontally(_ sender: Any?) {
        Preferences.shared.splitHorizontally.toggle()
    }
    func toggleKindStatistics(_ sender: Any?) {
        Preferences.shared.showFileKindStatistics.toggle()
    }
    func toggleSelectionList(_ sender: Any?) {
        Preferences.shared.showSelectionList.toggle()
    }

    /// Fills the "Zoom Out To" submenu from the current zoom stack.
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu.title == "Tree Row" {
            menu.removeAllItems()

            // With several rows selected, only the one command that means
            // anything for several is offered. Copying a path, revealing a file
            // or zooming the map all take exactly one target, and a menu full of
            // items that would quietly act on whichever row happened to be last
            // is worse than a short menu.
            let selected = treeController.selectedNodes().filter { $0 > 0 }
            if selected.count > 1 {
                let item = NSMenuItem(
                    title: "Move \(selected.count) Items to Trash…",
                    action: #selector(moveToTrash), keyEquivalent: "")
                item.target = self
                menu.addItem(item)
                return
            }

            for (title, action) in [
                ("Reveal in Finder", #selector(revealInFinder)),
                ("Copy Path", #selector(copyPath)),
                ("Zoom Treemap Here", #selector(zoomTreemapHere)),
                ("Refresh", #selector(refreshFolder)),
            ] {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            }
            menu.addItem(.separator())
            let trash = NSMenuItem(
                title: "Move to Trash…", action: #selector(moveToTrash), keyEquivalent: "")
            trash.target = self
            menu.addItem(trash)
            return
        }
        guard menu.title == "Zoom Out To" else { return }
        menu.removeAllItems()
        guard let arena = session.arena else { return }
        let stack = treemapView.zoomStack
        guard stack.count > 1 else {
            let empty = NSMenuItem(title: "Not Zoomed In", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        for entry in stack.dropLast() {
            let index = Int(entry.node)
            guard index < arena.count else { continue }
            let name = index == 0 ? session.rootPath : arena.name(index)
            let item = NSMenuItem(
                title: name, action: #selector(zoomOutTo(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(entry.node)
            menu.addItem(item)
        }
    }

    // MARK: - Preferences

    @objc private func preferencesChanged() { applyPreferences() }

    private func applyPreferences() {
        let p = Preferences.shared

        splitView.isVertical = !p.splitHorizontally
        kindPane.isHidden = !p.showFileKindStatistics
        // Reopening restores a width that fits every column, rather than whatever
        // it happened to be when it was closed.
        if p.showFileKindStatistics, !kindPaneWasVisible {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.splitView.setPosition(self.kindPaneDefaultWidth, ofDividerAt: 0)
                self.updateSidePanelButton()
            }
        }
        kindPaneWasVisible = p.showFileKindStatistics
        updateSidePanelButton()

        palette.useConsistentColours = p.consistentKindColours
        treemapView.animatesZoom = p.animatedZooming

        var options = TreemapOptions()
        options.useLogicalSize = !p.showPhysicalFileSize
        options.expandPackages = p.showPackageContents
        options.extraBlocks = extraBlocks()
        treemapView.renderOptions = options

        kindController.smallFont = p.smallFontKindStatistics
        treeController.smallFont = p.smallFontFilesView

        if p.showSelectionList { SelectionListPanelController.shared.show() } else {
            SelectionListPanelController.shared.hide()
        }
        // The information panel has no way in any more, so it stays shut. A value
        // left over from when the View menu could open it would otherwise bring
        // it back on the next preference change of any kind.
        InformationPanelController.shared.hide()

        refresh()
    }

    /// The free-space and other-space blocks, when enabled and meaningful.
    private func extraBlocks() -> [ExtraBlock] {
        let p = Preferences.shared
        guard session.volumeCapacity > 0, let arena = session.arena, arena.count > 0 else {
            return []
        }
        var blocks: [ExtraBlock] = []
        if p.showFreeSpace, session.volumeFree > 0 {
            blocks.append(
                ExtraBlock(
                    id: -2, label: "Free space", bytes: session.volumeFree,
                    colour: 0xFF3C_4450))
        }
        // Meaningless when the whole drive is on screen: there is nothing else.
        if p.showOtherSpace, !session.scanningWholeVolume {
            let used = session.volumeCapacity - session.volumeFree
            let other = used - arena.allocated[0]
            if other > 0 {
                blocks.append(
                    ExtraBlock(id: -3, label: "Other space", bytes: other, colour: 0xFF5A_5252))
            }
        }
        return blocks
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let p = Preferences.shared
        switch menuItem.action {
        case #selector(toggleFreeSpace(_:)):
            menuItem.state = p.showFreeSpace ? .on : .off
            return session.volumeCapacity > 0
        case #selector(toggleOtherSpace(_:)):
            menuItem.state = p.showOtherSpace ? .on : .off
            return session.volumeCapacity > 0 && !session.scanningWholeVolume
        case #selector(togglePackageContents(_:)):
            menuItem.state = p.showPackageContents ? .on : .off
            return true
        case #selector(toggleLogicalSize(_:)):
            menuItem.state = p.showPhysicalFileSize ? .off : .on
            return true
        case #selector(toggleSplitHorizontally(_:)):
            menuItem.state = p.splitHorizontally ? .on : .off
            return true
        case #selector(toggleKindStatistics(_:)):
            menuItem.state = p.showFileKindStatistics ? .on : .off
            return true
        case #selector(toggleSelectionList(_:)):
            menuItem.state = p.showSelectionList ? .on : .off
            return true
        case #selector(zoomIn(_:)):
            return treeController.selectedNode().map { node in
                session.arena?.isDirectory(Int(node)) ?? false
            } ?? false
        case #selector(zoomOut(_:)):
            return treemapView.canZoomOut
        case #selector(selectParentFolder(_:)):
            return (treeController.selectedNode() ?? 0) != 0
        case #selector(revealInFinder), #selector(copyPath), #selector(zoomTreemapHere):
            return treeController.selectedNode() != nil
        case #selector(moveToTrash):
            // Removing an entry rewrites the totals, which only one thing may do
            // at a time.
            return !session.isScanning && treeController.selectedNode() != nil
        case #selector(refreshFolder):
            // Only folders, and only when nothing else is already walking the
            // disk — two writers into one arena is exactly what this design
            // does not allow.
            guard !session.isScanning, let node = treeController.selectedNode(),
                let arena = session.arena
            else { return false }
            return arena.isDirectory(Int(node))
        case #selector(refreshEverything):
            return !session.isScanning && !session.rootPath.isEmpty
        default:
            return true
        }
    }

    // MARK: TreemapViewDelegate

    func treemapView(_ view: TreemapView, didSelect node: Int32) {
        treeController.reveal(node)
        view.highlightedNode = node
    }

    func treemapView(_ view: TreemapView, didZoomTo node: Int32) {
        zoomOutButton.isHidden = !view.canZoomOut
    }

    func treemapView(
        _ view: TreemapView, showTooltip content: (title: String, detail: String)?,
        at windowPoint: CGPoint
    ) {
        guard let content, let container = window.contentView else {
            tooltipView.hide()
            return
        }
        tooltipView.show(
            title: content.title, detail: content.detail, near: windowPoint, in: container)
    }
}

// MARK: - Application

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: MainWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // AppKit adds "Show Tab Bar" and "Show All Tabs" to the View menu for any
        // app that permits window tabbing. This app shows one scan per window and
        // has no use for tabs, so the commands only add clutter.
        NSWindow.allowsAutomaticWindowTabbing = false
        // `--perf-report <path>` is taken out here, so what is left is the folder
        // to scan, if one was given.
        let launchArguments = PerfReport.configure(
            arguments: Array(CommandLine.arguments.dropFirst()))
        if PerfReport.shared != nil, launchArguments.isEmpty {
            // Nothing would ever be scanned, and whoever launched this is waiting
            // on a report that would never be written.
            FileHandle.standardError.write(
                Data("usage: DiskSpaceApp <folder to scan> --perf-report <output file>\n".utf8))
            exit(2)
        }
        let c = MainWindowController()
        controller = c
        c.show()
        PerfReport.shared?.interactions = { [weak c] pass in c?.perfInteractions(pass: pass) ?? [] }
        if let path = launchArguments.first {
            c.scan(path: (path as NSString).expandingTildeInPath)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        MenuBarStatus.clear()
    }

    /// Quitting throws the scan away, and with it any undo that had not been
    /// decided. Refused until the question is answered, which is the only way to
    /// keep files that are still on their countdown.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller else { return .terminateNow }
        return controller.settlePendingBeforeQuitting() ? .terminateNow : .terminateCancel
    }
}

/// Headless rendering path, so the treemap engine can be verified without a
/// window server: `DiskSpaceApp --render <path> <out.png>`.
func renderHeadless(path: String, output: String) {
    var opts = ScanOptions()
    opts.workers = 4
    let scanner = TreeScanner(options: opts)
    let r = scanner.scan(root: path)
    let arena = r.arena
    print("scanned \(Format.count(arena.count)) nodes, \(Format.bytes(arena.allocated[0]))")

    let width = ProcessInfo.processInfo.environment["W"].flatMap(Int.init) ?? 1400
    let height = ProcessInfo.processInfo.environment["H"].flatMap(Int.init) ?? 1000
    let palette = KindPalette()
    let ps = ProcessInfo.processInfo.environment["PS"].flatMap(Double.init) ?? 1
    var baseOptions = TreemapOptions()
    baseOptions.pixelScale = ps
    var rendered = Treemap.render(
        arena: arena, root: 0, width: width, height: height, palette: palette,
        options: baseOptions)
    for m in SizeMetric.allCases {
        let started = Date()
        var options = baseOptions
        options.metric = m
        let img = Treemap.render(
            arena: arena, root: 0, width: width, height: height, palette: palette,
            options: options)
        let ms = Date().timeIntervalSince(started) * 1000
        print(String(format: "  %-26@ %11@  %6@ cells  %5.1f ms", m.title as NSString,
                     Format.bytes(arena.size(m, 0)) as NSString,
                     Format.count(img.cells.count) as NSString, ms))
        if m == .total { rendered = img }
    }

    // Confirm the ID buffer agrees with the geometry it was built from.
    // What is actually on screen, by pixel area — the only measure that matches
    // what the eye sees.
    var areaByReason: [String: Int] = [:]
    var dirLeafArea = 0
    for cell in rendered.cells where cell.isLeaf {
        let a = max(0, Int(cell.rect.width.rounded())) * max(0, Int(cell.rect.height.rounded()))
        areaByReason[cell.leafReason.rawValue, default: 0] += a
        if arena.isDirectory(Int(cell.node)) { dirLeafArea += a }
    }
    let totalPixels = width * height
    print("\nleaf pixel area by reason (of \(Format.count(totalPixels)) px):")
    for (reason, area) in areaByReason.sorted(by: { $0.value > $1.value }) {
        print(String(format: "  %-16@ %8@ px  %5.1f%%", reason as NSString,
                     Format.count(area) as NSString, Double(area) / Double(totalPixels) * 100))
    }
    print(String(format: "  drawn as a folder block: %.1f%% of pixels",
                 Double(dirLeafArea) / Double(totalPixels) * 100))
    let uncovered = rendered.ids.reduce(0) { $1 < 0 ? $0 + 1 : $0 }
    print(String(format: "  background showing through: %@ px (%.1f%%)",
                 Format.count(uncovered) as NSString,
                 Double(uncovered) / Double(totalPixels) * 100))

    // What the biggest blocks on screen actually are, and what the hover logic
    // would call them.
    let biggest = rendered.cells.enumerated()
        .filter { $0.element.isLeaf }
        .sorted { ($0.element.rect.width * $0.element.rect.height)
            > ($1.element.rect.width * $1.element.rect.height) }
        .prefix(8)
    print("\nlargest blocks on screen:")
    for (_, cell) in biggest {
        let n = Int(cell.node)
        let area = Int(cell.rect.width * cell.rect.height)
        let kindName = FileKind.names[Int(arena.kind[n])]
        let kindOfBlock = arena.isDirectory(n) ? "DIR" : "file"
        let pooled = cell.aggregatedCount > 0 ? " pooled=\(cell.aggregatedCount)" : ""
        print("  \(area) px  \(kindOfBlock)  [\(kindName)]  \(Format.bytes(arena.size(.total, n)))\(pooled)")
        print("      \(arena.path(n))")
        // Walk the ancestor chain with each one's drawn rectangle.
        var chain: [String] = []
        var cur = arena.isDirectory(n) ? n : Int(arena.parent[n])
        var hops = 0
        while cur > 0, hops < 6 {
            let r = rendered.directoryRects[Int32(cur)]
            let a = r.map { Int($0.width * $0.height) } ?? -1
            chain.append("\(arena.name(cur))(\(a)px)")
            cur = Int(arena.parent[cur])
            hops += 1
        }
        print("      ancestors: \(chain.joined(separator: " < "))")
    }

    // How stable is the resolved block across a large uniform-looking region?
    // Sample a grid and count how many distinct blocks each big cell's neighbourhood
    // resolves to.
    if let biggestCell = rendered.cells.enumerated().filter({ $0.element.isLeaf })
        .max(by: { ($0.element.rect.width * $0.element.rect.height)
            < ($1.element.rect.width * $1.element.rect.height) })
    {
        let r = biggestCell.element.rect
        print("\nstability sweep across the largest block's rect (\(Int(r.width))x\(Int(r.height))):")
        var seenCells = Set<Int32>()
        var seenParents = Set<Int>()
        var step = 0
        while step < 40 {
            let fx = r.minX + r.width * Double(step) / 40.0
            let fy = r.minY + r.height * 0.5
            let id = rendered.cellIndex(atX: Int(fx), y: Int(fy))
            if id >= 0 {
                seenCells.insert(id)
                let n = Int(rendered.cells[Int(id)].node)
                seenParents.insert(arena.isDirectory(n) ? n : Int(arena.parent[n]))
            }
            step += 1
        }
        print("  distinct cells across that span: \(seenCells.count)")
        print("  distinct enclosing folders:      \(seenParents.count)")
        for p in seenParents.prefix(6) { print("    \(arena.path(p))") }
    }

    // Trace a node by name: what the list would colour it, where the map puts it,
    // and what is actually drawn at that spot.
    if let needle = ProcessInfo.processInfo.environment["TRACE"] {
        print("\ntrace '\(needle)':")
        var found = 0
        for i in 1..<arena.count where found < 3 {
            let name = arena.name(i)
            guard name.contains(needle) else { continue }
            found += 1
            let kind = arena.kind[i]
            print("  node \(i) '\(name)'")
            print("    kind \(kind) = \(FileKind.names[Int(kind)])  dir=\(arena.isDirectory(i))")
            guard let r = rendered.directoryRects[Int32(i)] else {
                print("    NO RECT in directoryRects")
                continue
            }
            print(String(format: "    rect x %.1f..%.1f y %.1f..%.1f (%.0f px)",
                         r.minX, r.maxX, r.minY, r.maxY, r.width * r.height))
            let cx = Int(r.midX), cy = Int(r.midY)
            let id = rendered.cellIndex(atX: cx, y: cy)
            if id < 0 { print("    id buffer at centre: none"); continue }
            let painted = rendered.cells[Int(id)]
            let pn = Int(painted.node)
            print("    id buffer at centre -> cell \(id), node \(pn) '\(pn >= 0 ? arena.name(pn) : "extra")'")
            if pn >= 0 {
                print("    that node's kind = \(FileKind.names[Int(arena.kind[pn])])")
            }
            if pn != i { print("    *** MISMATCH: highlight rect does not contain this node ***") }
            // Write a magnified crop around the rect so the neighbourhood can be
            // inspected rather than inferred.
            if let img = rendered.image {
                let pad = 90.0
                let crop = CGRect(
                    x: max(0, r.minX - pad), y: max(0, r.minY - pad),
                    width: min(Double(width) - max(0, r.minX - pad), r.width + pad * 2),
                    height: min(Double(height) - max(0, r.minY - pad), r.height + pad * 2))
                if let piece = img.cropping(to: crop) {
                    let scale = 6
                    let w = piece.width * scale, h = piece.height * scale
                    if let ctx = CGContext(
                        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)
                    {
                        ctx.interpolationQuality = .none
                        ctx.draw(piece, in: CGRect(x: 0, y: 0, width: w, height: h))
                        // Mark where the highlight would be drawn.
                        ctx.setStrokeColor(NSColor.systemYellow.cgColor)
                        ctx.setLineWidth(3)
                        ctx.stroke(
                            CGRect(
                                x: (r.minX - crop.minX) * Double(scale),
                                y: (r.minY - crop.minY) * Double(scale),
                                width: r.width * Double(scale), height: r.height * Double(scale)))
                        if let out = ctx.makeImage() {
                            let rep = NSBitmapImageRep(cgImage: out)
                            if let png = rep.representation(using: .png, properties: [:]) {
                                try? png.write(to: URL(fileURLWithPath: "/tmp/crop.png"))
                                print("    wrote /tmp/crop.png")
                            }
                        }
                    }
                }
            }

            // What the list swatch would use, versus what the map actually painted.
            let expected = palette.colour(forKind: arena.kind[i])
            print(String(format: "    list swatch colour  #%06X", expected & 0xFFFFFF))
            if let img = rendered.image, let raw = img.dataProvider?.data as Data? {
                let off = cy * img.bytesPerRow + cx * 4
                if off + 3 < raw.count {
                    print(String(format: "    painted at centre   #%02X%02X%02X",
                                 raw[off + 2], raw[off + 1], raw[off]))
                }
            }
        }
        if found == 0 { print("  no match") }
    }

    // Every top-level child rect, and whether they tile the map without gaps.
    print("\ntop-level layout:")
    var covered = 0.0
    var rects: [(String, CGRect)] = []
    for k in arena.children(of: 0) {
        guard let r = rendered.directoryRects[Int32(k)] else { continue }
        rects.append((arena.name(k), r))
        covered += r.width * r.height
    }
    for (name, r) in rects.sorted(by: { $0.1.minX < $1.1.minX }) {
        print(String(format: "  %-24@ x %6.1f..%6.1f  y %6.1f..%6.1f", name as NSString,
                     r.minX, r.maxX, r.minY, r.maxY))
    }
    print(String(format: "  children cover %.3f%% of the map", covered / Double(width * height) * 100))

    // Is there a drawn border exactly on a top-level folder's edge?
    if let img = rendered.image, let raw = img.dataProvider?.data as Data? {
        let bpr = img.bytesPerRow
        func lum(_ x: Int, _ y: Int) -> Double {
            let off = y * bpr + x * 4
            guard off + 3 < raw.count else { return -1 }
            return 0.2126 * Double(raw[off + 2]) + 0.7152 * Double(raw[off + 1])
                + 0.0722 * Double(raw[off])
        }
        for k in arena.children(of: 0)
            .sorted(by: { arena.size(.total, $0) > arena.size(.total, $1) }).prefix(3)
        {
            guard let r = rendered.directoryRects[Int32(k)] else { continue }
            let edgeX = Int(r.maxX.rounded()) - 1
            let midY = Int(r.midY)
            var profile: [String] = []
            for d in -4...4 {
                let v = lum(edgeX + d, midY)
                profile.append(v < 0 ? "--" : String(format: "%.0f", v))
            }
            print("  \(arena.name(k)) rect x \(Int(r.minX))..\(Int(r.maxX)) y \(Int(r.minY))..\(Int(r.maxY))  right-edge profile [\(profile.joined(separator: " "))]")
        }
    }

    // Does the rectangle we would highlight actually contain that folder's content?
    print("\nhighlight rect vs what is drawn inside it:")
    func isDescendant(_ node: Int, of ancestor: Int) -> Bool {
        var cur = node
        var hops = 0
        while cur > 0, hops < 512 {
            if cur == ancestor { return true }
            cur = Int(arena.parent[cur])
            hops += 1
        }
        return cur == ancestor
    }
    let kids = arena.children(of: 0)
        .sorted { arena.size(.total, $0) > arena.size(.total, $1) }.prefix(5)
    for k in kids {
        guard let r = rendered.directoryRects[Int32(k)] else { continue }
        var inside = 0
        var outside = 0
        for i in 0..<12 {
            for j in 0..<12 {
                let sx = Int(r.minX + r.width * (Double(i) + 0.5) / 12)
                let sy = Int(r.minY + r.height * (Double(j) + 0.5) / 12)
                let id = rendered.cellIndex(atX: sx, y: sy)
                guard id >= 0 else { continue }
                if isDescendant(Int(rendered.cells[Int(id)].node), of: k) { inside += 1 }
                else { outside += 1 }
            }
        }
        print(String(format: "  %-22@ %5.1f%% of map   samples inside %3d  FOREIGN %3d",
                     arena.name(k) as NSString,
                     r.width * r.height / Double(width * height) * 100, inside, outside))
    }
    // Walk down a vertical line and report where intensity jumps, which is what a
    // visible border looks like.
    if let px = rendered.image, let data = px.dataProvider?.data as Data? {
        let bpr = px.bytesPerRow
        let x = width / 4
        var previous = -1.0
        var jumps: [(Int, Double)] = []
        for y in 1..<height {
            let off = y * bpr + x * 4
            guard off + 3 < data.count else { break }
            let b = Double(data[off]), g = Double(data[off + 1]), r = Double(data[off + 2])
            let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
            if previous >= 0 {
                let delta = abs(lum - previous)
                if delta > 12 { jumps.append((y, delta)) }
            }
            previous = lum
        }
        print("  vertical scan at x=\(x): \(jumps.count) intensity steps > 12/255")
        for (y, d) in jumps.prefix(12) { print(String(format: "     y=%4d  step %.0f", y, d)) }
    }

    var probes = 0, unresolved = 0, mismatches = 0
    for (index, cell) in rendered.cells.enumerated() where cell.isLeaf {
        let cx = Int(cell.rect.midX), cy = Int(cell.rect.midY)
        guard cx < width, cy < height, cell.rect.width >= 1, cell.rect.height >= 1 else { continue }
        probes += 1
        let id = rendered.cellIndex(atX: cx, y: cy)
        if id < 0 { unresolved += 1 } else if Int(id) != index { mismatches += 1 }
    }
    print("id-buffer: \(Format.count(probes)) probes, \(unresolved) unresolved, \(mismatches) resolving to the wrong cell")

    guard let image = rendered.image else { print("no image"); exit(1) }
    let rep = NSBitmapImageRep(cgImage: image)
    guard let png = rep.representation(using: .png, properties: [:]) else {
        print("png encode failed"); exit(1)
    }
    try? png.write(to: URL(fileURLWithPath: output))
    print("wrote \(output)")
}

/// Prints exactly what the welcome screen will offer, so the list can be checked
/// without a window server.
func dumpSuggestions() {
    print("Full Disk Access: \(FullDiskAccess.isGranted ? "granted" : "NOT granted — banner shown")")
    print("\nVolumes:")
    for v in SuggestionSource.volumes() {
        let cap = v.capacity.map {
            "  \(Format.bytes($0.total - $0.free)) used of \(Format.bytes($0.total))"
        } ?? ""
        print("  • \(v.title)  [\(v.subtitle)]  \(v.path)\(cap)")
    }
    print("\nFolders:")
    for f in SuggestionSource.folders() {
        print("  • \(f.title)  [\(f.subtitle)]  \(f.path)")
    }
}

let rawArgs = Array(CommandLine.arguments.dropFirst())
if rawArgs.contains(FullDiskAccess.checkArgument) {
    exit(FullDiskAccess.isGranted ? 0 : 1)
}
if rawArgs.contains("--suggestions") {
    dumpSuggestions()
    exit(0)
}
if let i = rawArgs.firstIndex(of: "--render"), i + 2 < rawArgs.count {
    renderHeadless(
        path: (rawArgs[i + 1] as NSString).expandingTildeInPath, output: rawArgs[i + 2])
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.activate(ignoringOtherApps: true)
app.run()
