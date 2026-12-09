import AppKit
import DiskScanCore

// MARK: - File types / Categories column

/// What the left-hand pane lists: the scan's file types, or Headroom-style
/// storage categories.
enum Facet: Int {
    case fileTypes
    case categories

    /// What the pane shows when the app opens. The controller, the column heading
    /// and the dropdown all start from this, so they cannot disagree.
    static let initial: Facet = .categories

    var title: String {
        switch self {
        case .fileTypes: return "File types"
        case .categories: return "Categories"
        }
    }

    /// Heading for the name column.
    var columnTitle: String {
        switch self {
        case .fileTypes: return "Kind"
        case .categories: return "Category"
        }
    }
}

extension FileCategory {
    /// The same muted palette Headroom uses, so the categories read the same way.
    var nsColor: NSColor {
        let rgb: (Double, Double, Double)
        switch self {
        case .images: rgb = (0.80, 0.52, 0.62)
        case .video: rgb = (0.62, 0.50, 0.76)
        case .audio: rgb = (0.48, 0.50, 0.78)
        case .documents: rgb = (0.42, 0.60, 0.80)
        case .archives: rgb = (0.66, 0.54, 0.42)
        case .code: rgb = (0.48, 0.68, 0.52)
        case .apps: rgb = (0.40, 0.66, 0.72)
        case .packages: rgb = (0.84, 0.62, 0.40)
        // Not one of Headroom's: an olive that stays clear of the amber beside it
        // and the sage of Source Code.
        case .buildOutputs: rgb = (0.62, 0.64, 0.34)
        case .caches: rgb = (0.80, 0.48, 0.44)
        case .logs: rgb = (0.60, 0.62, 0.66)
        case .diskImages: rgb = (0.44, 0.62, 0.66)
        case .virtualMachines: rgb = (0.52, 0.70, 0.64)
        case .aiModels: rgb = (0.82, 0.72, 0.42)
        case .databases: rgb = (0.58, 0.46, 0.70)
        case .other: rgb = (0.55, 0.56, 0.60)
        }
        return NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
    }
}

/// The left pane's table. A row here is a filter that is on or off, so a plain
/// click on the one selected row turns it off again. NSTableView on its own
/// leaves that row selected and only lets go of it on a Command-click or a
/// click in the empty space under the rows, which a full list does not have.
///
/// With several rows selected a plain click keeps its usual meaning, narrowing
/// the selection to the row clicked, and modified clicks are left alone.
final class FacetTableView: NSTableView {
    /// A click on a row's label comes here twice. The table handles it, then
    /// offers the same event to the view under the pointer, and a label passes
    /// what it does not want back up the responder chain to the table. By then
    /// the row is selected, so the second arrival would read as a click on the
    /// selected row and undo the first.
    private var isHandlingMouseDown = false

    /// True while a click is being followed, from the press to the release. The
    /// table highlights the row on the press and only announces the selection on
    /// the release, so in between it shows a selection its controller has not
    /// heard about. A refresh landing in that gap must leave the selection be.
    private(set) var isTrackingClick = false

    override func mouseDown(with event: NSEvent) {
        guard !isHandlingMouseDown else {
            super.mouseDown(with: event)
            return
        }
        isHandlingMouseDown = true
        defer { isHandlingMouseDown = false }

        let clicked = row(at: convert(event.locationInWindow, from: nil))
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        if clicked >= 0, modifiers.isEmpty, selectedRowIndexes == IndexSet(integer: clicked) {
            window?.makeFirstResponder(self)
            deselectRow(clicked)
            return
        }
        isTrackingClick = true
        defer { isTrackingClick = false }
        super.mouseDown(with: event)
    }
}

/// Feeds the left-hand table in either facet and reports which rows are picked.
///
/// A row's `id` is a `FileKind` id in the file-type facet and a `FileCategory`
/// raw value in the category facet; the window reads it according to `facet`.
final class FacetTableController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    struct Row {
        let id: Int
        let label: String
        let colour: NSColor
        let bytes: Int64
        let count: Int
    }

    private weak var tableView: NSTableView?
    private let palette: KindPalette
    private var rows: [Row] = []
    private var sortKey = "size"
    private var ascending = false
    var session: ScanSession?
    /// Set from settings; rows redraw at the smaller size on the next refresh.
    var smallFont = false

    private(set) var facet: Facet = .initial
    /// What the user has picked, by id, kept across refreshes. A live scan re-sorts
    /// the rows several times a second, so a selection held by row index would
    /// wander onto whatever row slid into its place.
    private(set) var selectedIDs: Set<Int> = []
    /// Fired when the user changes the selection (not when a refresh restores it).
    var onSelectionChanged: ((Set<Int>) -> Void)?
    private var isRestoringSelection = false
    /// The latest category totals the background engine has delivered. The table
    /// shows these rather than working them out itself: on a large tree that takes
    /// long enough to freeze the window if done on the main thread.
    private var categoryTotals: [(category: FileCategory, bytes: Int64, count: Int)] = []

    /// What is picked, in the form the engine filters on, or nil for nothing.
    var selection: FacetSelection? {
        guard !selectedIDs.isEmpty else { return nil }
        switch facet {
        case .fileTypes: return .kinds(Set(selectedIDs.map { Int16($0) }))
        case .categories:
            return .categories(Set(selectedIDs.compactMap { FileCategory(rawValue: $0) }))
        }
    }

    func setCategoryTotals(_ totals: [(category: FileCategory, bytes: Int64, count: Int)]) {
        categoryTotals = totals
        if facet == .categories { refresh() }
    }

    /// For a fresh scan: the old totals describe a tree that is gone.
    func clearCategoryTotals() {
        categoryTotals = []
        if facet == .categories { refresh() }
    }

    init(tableView: NSTableView, palette: KindPalette) {
        self.tableView = tableView
        self.palette = palette
        super.init()
        tableView.dataSource = self
        tableView.delegate = self
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
    }

    /// Switches facet. The ids mean different things in each, so the selection
    /// goes; the caller hears about it through `onSelectionChanged`.
    func setFacet(_ facet: Facet) {
        guard facet != self.facet else { return }
        self.facet = facet
        selectedIDs = []
        tableView?.tableColumn(withIdentifier: .init("kind"))?.title = facet.columnTitle
        refresh()
        onSelectionChanged?([])
    }

    /// Drops the selection without announcing it, for a fresh scan.
    func clearSelection() {
        selectedIDs = []
        isRestoringSelection = true
        tableView?.deselectAll(nil)
        isRestoringSelection = false
    }

    func refresh() {
        let metric = session?.metric ?? .total
        let logical = !Preferences.shared.showPhysicalFileSize
        switch facet {
        case .fileTypes:
            rows = (session?.scanner?.kindTotals(metric: metric, useLogicalSize: logical) ?? [])
                .map {
                    Row(
                        id: Int($0.kind), label: FileKind.names[Int($0.kind)],
                        colour: palette.nsColor(forKind: $0.kind), bytes: $0.bytes,
                        count: $0.count)
                }
        case .categories:
            rows = categoryTotals.map {
                Row(
                    id: $0.category.rawValue, label: $0.category.title,
                    colour: $0.category.nsColor, bytes: $0.bytes, count: $0.count)
            }
        }
        applySort()
        reloadKeepingSelection()
    }

    private func applySort() {
        switch sortKey {
        case "kind":
            rows.sort { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        case "files":
            rows.sort { $0.count < $1.count }
        default:
            rows.sort { $0.bytes < $1.bytes }
        }
        if !ascending { rows.reverse() }
    }

    /// The font size the rows on screen were built at.
    private var shownFontSize: CGFloat = 0

    /// Shows the current rows, keeping what is picked.
    ///
    /// A reload throws away every row on screen and builds it again, and this
    /// runs ten times a second during a scan. A row is only a swatch and three
    /// strings, so while the number of rows stands the ones on screen are
    /// rewritten where they are; the selection is put back by id either way,
    /// since a re-sort moves the rows under it.
    private func reloadKeepingSelection() {
        guard let tableView else { return }
        let fontSize = Preferences.shared.fontSize(small: smallFont)
        if rows.count != tableView.numberOfRows || fontSize != shownFontSize {
            shownFontSize = fontSize
            tableView.reloadData()
        } else {
            let visible = tableView.rows(in: tableView.visibleRect)
            if visible.length > 0 {
                for row in visible.location..<(visible.location + visible.length)
                where row < rows.count {
                    for (index, column) in tableView.tableColumns.enumerated() {
                        guard
                            let view = tableView.view(
                                atColumn: index, row: row, makeIfNecessary: false)
                        else { continue }
                        show(rows[row], in: view, column: column.identifier.rawValue)
                    }
                }
            }
        }
        // Mid-click the table is ahead of `selectedIDs`, and putting the old
        // selection back would undo the click. The release reports the new one.
        if (tableView as? FacetTableView)?.isTrackingClick == true { return }
        var indexes = IndexSet()
        for (i, row) in rows.enumerated() where selectedIDs.contains(row.id) {
            indexes.insert(i)
        }
        guard indexes != tableView.selectedRowIndexes else { return }
        isRestoringSelection = true
        tableView.selectRowIndexes(indexes, byExtendingSelection: false)
        isRestoringSelection = false
    }

    /// Puts one row's figures into a cell that already exists.
    private func show(_ entry: Row, in view: NSView, column id: String) {
        if id == "colour" {
            (view as? SwatchCellView)?.swatch.layer?.backgroundColor = entry.colour.cgColor
            return
        }
        guard let field = (view as? NSTableCellView)?.textField else { return }
        let text: String
        switch id {
        case "kind": text = entry.label
        case "size": text = Format.bytes(entry.bytes)
        default: text = Format.count(entry.count)
        }
        // Only what has changed, so an unchanged row is not redrawn.
        if field.stringValue != text { field.stringValue = text }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(
        _ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]
    ) {
        guard let d = tableView.sortDescriptors.first, let key = d.key else { return }
        sortKey = key
        ascending = d.ascending
        applySort()
        reloadKeepingSelection()
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isRestoringSelection, let tableView else { return }
        let picked = Set(
            tableView.selectedRowIndexes.compactMap { $0 < rows.count ? rows[$0].id : nil })
        guard picked != selectedIDs else { return }
        selectedIDs = picked
        onSelectionChanged?(picked)
    }

    func tableView(
        _ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int
    ) -> NSView? {
        guard row < rows.count, let id = tableColumn?.identifier.rawValue else { return nil }
        let entry = rows[row]
        let cell = NSTableCellView()
        let text = NSTextField(labelWithString: "")
        text.font = .systemFont(ofSize: Preferences.shared.fontSize(small: smallFont))
        text.lineBreakMode = .byTruncatingTail
        text.translatesAutoresizingMaskIntoConstraints = false

        switch id {
        case "colour":
            let swatchCell = SwatchCellView()
            let swatch = swatchCell.swatch
            swatch.wantsLayer = true
            swatch.layer?.backgroundColor = entry.colour.cgColor
            swatch.layer?.cornerRadius = 2
            swatch.translatesAutoresizingMaskIntoConstraints = false
            swatchCell.addSubview(swatch)
            NSLayoutConstraint.activate([
                swatch.leadingAnchor.constraint(equalTo: swatchCell.leadingAnchor, constant: 2),
                swatch.centerYAnchor.constraint(equalTo: swatchCell.centerYAnchor),
                swatch.widthAnchor.constraint(equalToConstant: 12),
                swatch.heightAnchor.constraint(equalToConstant: 12),
            ])
            return swatchCell
        case "kind":
            text.stringValue = entry.label
        case "size":
            text.stringValue = Format.bytes(entry.bytes)
            text.alignment = .right
        default:
            text.stringValue = Format.count(entry.count)
            text.alignment = .right
        }

        cell.addSubview(text)
        cell.textField = text
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
}

// MARK: - Background facet work

/// Runs the category and filter passes off the main thread, one at a time.
///
/// On a tree of millions of entries a pass takes long enough that doing it on the
/// main thread froze the window, and during a scan it did so on every refresh.
/// Here the newest request waits while one runs and older waiting ones are
/// dropped, so the work never queues up behind itself. While a scan runs, the
/// refresh tick's requests are paced; a request made by the user goes at once.
///
/// Holds the scan's `CategoryIndex`, so each entry is classified once per scan
/// rather than once per pass. All of the index's use is on `queue`.
final class FacetEngine {
    struct Request {
        let arena: NodeArena
        let totals: Bool
        let selection: FacetSelection?
        let metric: SizeMetric
        let useLogical: Bool
        /// Nothing has been taken out of the tree, so running totals are exact.
        let appendOnly: Bool
    }

    /// Called on the main thread with each finished pass and the request it
    /// answers. The caller decides whether it still applies.
    var onResult: ((Request, Facets.Pass) -> Void)?

    /// Least time between the starts of paced passes.
    private static let pacedInterval: CFTimeInterval = 0.5

    private let queue = DispatchQueue(label: "com.chofter.diskspace.facets", qos: .userInitiated)
    // Main thread only.
    private var running = false
    private var pending: Request?
    private var pendingPaced = false
    private var lastStart: CFTimeInterval = 0
    private var wakeTimer: Timer?
    // `queue` only.
    private var index: CategoryIndex?

    /// Asks for a pass. Replaces any request still waiting.
    func submit(_ request: Request, paced: Bool) {
        pending = request
        pendingPaced = paced
        pump()
    }

    /// Drops whatever is waiting and the index, for a new scan. A pass already
    /// running finishes, and the caller ignores it because its arena is gone.
    func reset() {
        pending = nil
        wakeTimer?.invalidate()
        wakeTimer = nil
        queue.async { self.index = nil }
    }

    private func pump() {
        guard !running, let request = pending else { return }
        let now = CACurrentMediaTime()
        if pendingPaced, now - lastStart < Self.pacedInterval {
            guard wakeTimer == nil else { return }
            let t = Timer(timeInterval: Self.pacedInterval - (now - lastStart), repeats: false) {
                [weak self] _ in
                self?.wakeTimer = nil
                self?.pump()
            }
            RunLoop.main.add(t, forMode: .common)
            wakeTimer = t
            return
        }
        wakeTimer?.invalidate()
        wakeTimer = nil
        pending = nil
        running = true
        lastStart = now
        queue.async { [weak self] in
            guard let self else { return }
            let needsIndex: Bool = {
                if request.totals { return true }
                if case .categories = request.selection { return true }
                return false
            }()
            if needsIndex, self.index?.arena !== request.arena {
                self.index = CategoryIndex(arena: request.arena)
            }
            let began = CACurrentMediaTime()
            let pass = Facets.pass(
                request.arena, index: needsIndex ? self.index : nil, totals: request.totals,
                selection: request.selection, metric: request.metric,
                useLogical: request.useLogical, appendOnly: request.appendOnly)
            DebugLog.line(
                String(
                    format: "facet pass: %d nodes, totals %@, filter %@, %.0f ms",
                    request.arena.count, request.totals ? "yes" : "no",
                    request.selection == nil ? "no" : "yes",
                    (CACurrentMediaTime() - began) * 1000))
            DispatchQueue.main.async {
                self.running = false
                self.onResult?(request, pass)
                self.pump()
            }
        }
    }
}
