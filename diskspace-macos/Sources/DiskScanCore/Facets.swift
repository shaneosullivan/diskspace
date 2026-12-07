import Foundation

/// Storage categories, matching the "Buckets" breakdown in the Headroom disk
/// analyzer: the same fifteen categories, classified by the same strategy.
///
/// A file's category is decided first by any *forcing* directory above it — a
/// `node_modules` tree is all Dependencies, a `Caches` tree all Caches, an `.app`
/// bundle all Applications — and only otherwise by its own extension. The nearest
/// forcing ancestor wins, so a `Caches` folder inside `node_modules` is Caches.
///
/// Build Outputs is this app's addition, for programmers: what compilers and
/// bundlers leave behind (`dist`, `__pycache__`, `DerivedData`, `.o` files…). Its
/// folder names are common enough to turn up inside packages too, so a
/// build-output folder only counts where nothing above it has already decided —
/// `node_modules/x/dist` stays Dependencies — and within one, only a Dependencies
/// folder takes over: a `cache` or `.app` inside build output is still build
/// output. See `isBuildOutputDirectory` and `CategoryIndex.update`.
///
/// Otherwise this mirrors Headroom's `FileCategory` (extension and directory
/// tables) and its `effectiveCategory` rule. It deliberately classifies by extension string rather
/// than by `FileKind`, because several of Headroom's categories (AI models,
/// databases, long disk-image extensions) have no `FileKind` group and some of
/// their extensions are longer than the eight bytes `FileKind` packs.
public enum FileCategory: Int, CaseIterable, Sendable {
    case images, video, audio, documents, archives, code, apps, packages, buildOutputs
    case caches, logs, diskImages, virtualMachines, aiModels, databases, other

    public var title: String {
        switch self {
        case .images: return "Images"
        case .video: return "Video"
        case .audio: return "Audio"
        case .documents: return "Documents"
        case .archives: return "Archives"
        case .code: return "Source Code"
        case .apps: return "Applications"
        case .packages: return "Dependencies"
        case .buildOutputs: return "Build Outputs"
        case .caches: return "Caches"
        case .logs: return "Logs"
        case .diskImages: return "Disk Images"
        case .virtualMachines: return "Virtual Machines"
        case .aiModels: return "AI Models"
        case .databases: return "Databases"
        case .other: return "Other"
        }
    }

    // MARK: - Classification tables

    /// Extension (lowercased, no dot) to category. Where an extension appears in
    /// more than one list the later one wins, exactly as it does in Headroom's
    /// dictionary build, so `ts` is Source Code rather than Video.
    private static let byExtension: [String: FileCategory] = {
        var m: [String: FileCategory] = [:]
        func add(_ cat: FileCategory, _ exts: [String]) { exts.forEach { m[$0] = cat } }
        add(.images, ["jpg", "jpeg", "png", "gif", "heic", "heif", "tiff", "tif", "bmp", "webp", "svg", "cr2", "nef", "arw", "dng", "psd", "ai", "sketch", "icns"])
        add(.video, ["mp4", "mov", "m4v", "mkv", "avi", "wmv", "webm", "flv", "mpg", "mpeg", "hevc", "ts"])
        add(.audio, ["mp3", "aac", "m4a", "wav", "flac", "aiff", "aif", "ogg", "wma", "opus"])
        add(.documents, ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "txt", "rtf", "md", "csv", "epub", "odt", "ods", "odp"])
        add(.archives, ["zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "lz4", "zst", "jar", "war", "nupkg", "whl", "gem", "crate"])
        add(.code, ["swift", "m", "mm", "h", "c", "cc", "cpp", "hpp", "cs", "java", "kt", "kts", "go", "rs", "py", "rb", "js", "jsx", "ts", "tsx", "mjs", "cjs", "json", "yaml", "yml", "toml", "xml", "html", "css", "scss", "sh", "zsh", "sql", "proto", "graphql", "tf", "dart", "php", "lua", "r", "scala", "ex", "exs", "hs"])
        add(.apps, ["app", "bundle", "pkg", "ipa", "apk", "exe", "msi", "dylib", "so", "framework", "xcframework"])
        add(.logs, ["log", "crash", "diag", "ips", "trace"])
        add(.diskImages, ["dmg", "iso", "img", "raw", "sparseimage", "sparsebundle", "vhd", "vhdx", "vdi", "vmdk", "qcow2"])
        add(.virtualMachines, ["vmwarevm", "pvm", "utm", "vbox"])
        add(.databases, ["db", "sqlite", "sqlite3", "vscdb", "realm", "mdb", "ldb", "sst", "db-wal", "db-shm", "sqlite-wal", "duckdb", "parquet"])
        add(.aiModels, ["gguf", "ggml", "safetensors", "ckpt", "pt", "pth", "onnx", "mlmodel", "mlmodelc", "mlpackage", "tflite", "npz"])
        // Files that only ever come out of a compiler. Kept to extensions with no
        // other common meaning: `.obj` is also a 3D model, `.d` a D source file,
        // `.pdb` a protein structure, `.map` a hundred things.
        add(.buildOutputs, [
            "o", "lo",  // C, C++, Objective-C, Swift objects; libtool objects
            "gch", "pch",  // precompiled headers
            "pyc", "pyo",  // Python bytecode
            "class",  // JVM bytecode
            "tsbuildinfo",  // TypeScript incremental build state
            "beam",  // Erlang / Elixir bytecode
            "hi", "dyn_hi", "dyn_o",  // GHC interface and object files
            "rlib", "rmeta",  // Rust compiled crates
            "swiftmodule", "swiftdoc", "swiftsourceinfo",  // Swift module outputs
        ])
        return m
    }()

    /// Directory names that force a category on everything beneath them.
    private static let byDirectoryName: [String: FileCategory] = [
        "node_modules": .packages, ".pnpm-store": .packages, ".npm": .packages, ".yarn": .packages,
        ".cargo": .packages, ".gradle": .packages, ".m2": .packages, ".nuget": .packages, "Pods": .packages,
        // Headroom also lists SwiftPM's `.build` and Rust/Maven's `target` here.
        // They are what the user's own build writes, so this app puts them under
        // Build Outputs; inside a dependency they still count as that dependency.
        ".swiftpm": .packages, "vendor": .packages,
        "site-packages": .packages, ".venv": .packages, "venv": .packages, ".conda": .packages, ".gem": .packages,
        // Headroom lists DerivedData here; it is Xcode's build folder, so this app
        // puts it under Build Outputs instead.
        "Caches": .caches, ".cache": .caches, "cache": .caches,
        "CachedData": .caches, "Cache": .caches, "tmp": .caches, "temp": .caches, ".Trash": .caches,
        "Logs": .logs, "logs": .logs, "DiagnosticReports": .logs, "CrashReporter": .logs,
        "Virtual Machines.localized": .virtualMachines, "Parallels": .virtualMachines,
        "Applications": .apps,
        "com.docker.docker": .virtualMachines, "Virtual Machines": .virtualMachines, ".vmware": .virtualMachines,
        ".ollama": .aiModels, "huggingface": .aiModels, ".lmstudio": .aiModels,
    ]

    /// Byte-keyed copies of the two tables, so a scan's worth of names can be
    /// classified without making a `String` of any of them.
    private static let extensionTable = ByteTable(
        byExtension.map { (Array($0.key.utf8), $0.value) }, foldCase: true)
    private static let directoryTable = ByteTable(
        byDirectoryName.map { (Array($0.key.utf8), $0.value) }, foldCase: false)

    /// The category a file's own extension puts it in, when no ancestor forces one.
    public static func forFile(named name: String) -> FileCategory {
        var bytes = Array(name.utf8)
        return bytes.withUnsafeMutableBufferPointer {
            forFile(nameBytes: UnsafeBufferPointer($0))
        }
    }

    /// As `forFile(named:)`, straight from a name's UTF-8 bytes.
    ///
    /// The extension is what `NSString.pathExtension` would return: whatever
    /// follows the last dot, or nothing when that dot is the first or last byte
    /// (`.bashrc`, `foo.`). Its other refusals — a space in the extension, say —
    /// need no rule here, because no key in the table contains one.
    @inline(__always)
    public static func forFile(nameBytes name: UnsafeBufferPointer<UInt8>) -> FileCategory {
        guard let base = name.baseAddress, name.count > 1 else { return .other }
        var dot = name.count - 1
        // No key is longer than sixteen bytes, so a dot further back than that
        // cannot start a matching extension.
        let limit = max(0, name.count - 18)
        while dot > limit, base[dot] != 0x2E { dot -= 1 }
        guard base[dot] == 0x2E, dot > 0, dot < name.count - 1 else { return .other }
        return extensionTable.lookup(base + dot + 1, name.count - dot - 1) ?? .other
    }

    /// The category a directory forces on its subtree, if its name is one that
    /// does. A package bundle (`.app` and friends) forces Applications; this is
    /// handled by the classifier, which has the package test to hand.
    public static func forDirectory(named name: String) -> FileCategory? {
        byDirectoryName[name]
    }

    @inline(__always)
    static func forDirectory(nameBytes name: UnsafeBufferPointer<UInt8>) -> FileCategory? {
        guard let base = name.baseAddress, name.count > 0 else { return nil }
        return directoryTable.lookup(base, name.count)
    }

    // MARK: - Build outputs

    /// Folders that build tools write, by exact name. Each is the output or build
    /// state of a tool, not something a person keeps.
    ///
    /// They count as Build Outputs only when the user's own build made them. The
    /// same names turn up inside packages (`node_modules/x/dist`,
    /// `vendor/y/target`), and there they belong to the dependency; the classifier
    /// sees to that. Gradle's `.gradle` stays in Dependencies: `~/.gradle` is
    /// mostly downloaded libraries.
    ///
    /// Left out on purpose because they mean too many other things: `bin` (every
    /// `~/bin`), `obj`, `out`, `public`, `lib`, `Library` (Unity's, but also
    /// `~/Library`), `coverage`.
    private static let buildOutputNames: [String] = [
        // General
        "build", "dist",
        // Rust (Cargo), Maven, sbt
        "target",
        // SwiftPM
        ".build",
        // Apple
        "DerivedData",
        // JavaScript / TypeScript frameworks and bundlers
        ".next", ".nuxt", ".output", ".svelte-kit", ".turbo", ".parcel-cache", ".angular",
        ".docusaurus", "storybook-static", ".vite",
        // Python
        "__pycache__",
        // Elixir
        "_build",
        // Haskell
        "dist-newstyle", ".stack-work",
        // Dart / Flutter
        ".dart_tool",
        // Android native builds
        ".cxx", ".externalNativeBuild",
        // Zig
        "zig-out", "zig-cache", ".zig-cache",
        // Bazel
        "bazel-out", "bazel-bin", "bazel-testlogs",
        // CMake
        "CMakeFiles",
        // Static sites (Jekyll, Eleventy)
        "_site",
        // Test coverage reports
        "htmlcov", ".nyc_output",
    ]
    private static let buildOutputTable = ByteTable(
        buildOutputNames.map { (Array($0.utf8), FileCategory.buildOutputs) }, foldCase: false)

    /// Whether a folder name marks build output: an exact name above, or a family
    /// of them — CLion's `cmake-build-<config>`, Python's `<package>.egg-info` and
    /// the `.dSYM` debug-symbol bundles compilers write beside a binary.
    public static func isBuildOutputDirectory(named name: String) -> Bool {
        var bytes = Array(name.utf8)
        return bytes.withUnsafeMutableBufferPointer {
            isBuildOutputDirectory(nameBytes: UnsafeBufferPointer($0))
        }
    }

    @inline(__always)
    static func isBuildOutputDirectory(nameBytes name: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let base = name.baseAddress, name.count > 0 else { return false }
        if buildOutputTable.lookup(base, name.count) != nil { return true }
        return hasPrefix(name, cmakeBuildPrefix) || hasSuffix(name, eggInfoSuffix)
            || hasSuffix(name, dSYMSuffix)
    }

    /// Inside SwiftPM's `.build`, the folders that hold the packages it fetched
    /// rather than anything it compiled: each package's source, its git clone,
    /// and downloaded binary frameworks. Recognised only directly under `.build`,
    /// because the names are ordinary words anywhere else.
    private static let swiftPMFetchedNames: [String] = ["checkouts", "repositories", "artifacts"]
    private static let swiftPMFetchedTable = ByteTable(
        swiftPMFetchedNames.map { (Array($0.utf8), true) }, foldCase: false)
    private static let swiftPMBuildName = Array(".build".utf8)

    /// Whether a folder holds dependencies a build tool fetched into its own
    /// build folder, which makes them Dependencies rather than Build Outputs.
    @inline(__always)
    static func isFetchedDependencyDirectory(
        nameBytes name: UnsafeBufferPointer<UInt8>, parentNameBytes parent: UnsafeBufferPointer<UInt8>
    ) -> Bool {
        guard let base = name.baseAddress, name.count > 0,
            parent.count == swiftPMBuildName.count
        else { return false }
        for i in 0..<parent.count where parent[i] != swiftPMBuildName[i] { return false }
        return swiftPMFetchedTable.lookup(base, name.count) != nil
    }

    private static let cmakeBuildPrefix = Array("cmake-build-".utf8)
    private static let eggInfoSuffix = Array(".egg-info".utf8)
    private static let dSYMSuffix = Array(".dSYM".utf8)

    @inline(__always)
    private static func hasPrefix(_ name: UnsafeBufferPointer<UInt8>, _ p: [UInt8]) -> Bool {
        guard name.count > p.count else { return false }
        for i in 0..<p.count where name[i] != p[i] { return false }
        return true
    }

    @inline(__always)
    private static func hasSuffix(_ name: UnsafeBufferPointer<UInt8>, _ s: [UInt8]) -> Bool {
        guard name.count > s.count else { return false }
        let offset = name.count - s.count
        for i in 0..<s.count where name[offset + i] != s[i] { return false }
        return true
    }
}

/// A small read-only map from byte strings to values, looked up without
/// allocating: a hash of the bytes picks a bucket and the bytes themselves are
/// compared to confirm, so a collision can never give a wrong answer.
struct ByteTable<Value> {
    private var buckets: [UInt64: [(key: [UInt8], value: Value)]] = [:]
    private let foldCase: Bool
    private let maxLength: Int

    init(_ pairs: [([UInt8], Value)], foldCase: Bool) {
        self.foldCase = foldCase
        var longest = 0
        for (key, value) in pairs {
            let k = foldCase ? key.map(Self.lower) : key
            buckets[Self.hash(k), default: []].append((k, value))
            longest = max(longest, k.count)
        }
        maxLength = longest
    }

    @inline(__always) private static func lower(_ b: UInt8) -> UInt8 {
        (b >= 65 && b <= 90) ? b + 32 : b
    }

    private static func hash(_ bytes: [UInt8]) -> UInt64 {
        bytes.withUnsafeBufferPointer { hash($0.baseAddress!, $0.count, fold: false) }
    }

    /// FNV-1a, optionally over the ASCII-lowercased bytes.
    @inline(__always)
    private static func hash(_ p: UnsafePointer<UInt8>, _ n: Int, fold: Bool) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for i in 0..<n {
            h ^= UInt64(fold ? lower(p[i]) : p[i])
            h = h &* 0x100_0000_01b3
        }
        return h
    }

    @inline(__always)
    func lookup(_ p: UnsafePointer<UInt8>, _ n: Int) -> Value? {
        guard n > 0, n <= maxLength,
            let bucket = buckets[Self.hash(p, n, fold: foldCase)]
        else { return nil }
        outer: for entry in bucket where entry.key.count == n {
            for i in 0..<n where entry.key[i] != (foldCase ? Self.lower(p[i]) : p[i]) {
                continue outer
            }
            return entry.value
        }
        return nil
    }
}

/// Each node's category, worked out once per scan.
///
/// A scan only ever appends: a node keeps its name, its parent and whether it is
/// a folder from the moment it is published, and a folder refresh writes fresh
/// nodes rather than reusing old ones. So the categories already decided stay
/// right, and `update` only classifies what has been published since it last ran
/// — a refresh tick costs the new nodes, not the whole tree again.
///
/// Not thread-safe: one owner calls `update`, which reads the arena concurrently
/// with the scan exactly as the window's other readers do.
public final class CategoryIndex {
    public let arena: NodeArena
    /// Category raw value per node.
    public private(set) var categories: [UInt8] = []
    /// The category forced on each node from above, or `none`.
    private var forced: [UInt8] = []
    private static let none: UInt8 = 0xFF

    /// Running totals per category over every file classified so far: a row of
    /// bytes for each figure the window can show, and the file counts.
    ///
    /// A file's figures are written once, before it is published, and never
    /// change, so adding them as each file is classified gives the same totals as
    /// walking the tree — for the cost of the new files alone, where a walk
    /// costs the whole tree every time. On a twelve-million-entry scan that was
    /// the difference between twenty-odd seconds of CPU and a fraction of one.
    ///
    /// They are exact only while the tree has only ever been added to. A folder
    /// refresh or a delete takes entries out without this index hearing of it,
    /// and from then on the totals have to come from a walk: see `Facets.pass`.
    private var sums = [[Int64]](
        repeating: [Int64](repeating: 0, count: FileCategory.allCases.count),
        count: Figure.allCases.count)
    private var fileCounts = [Int](repeating: 0, count: FileCategory.allCases.count)

    private enum Figure: Int, CaseIterable {
        case allocated, logical, lastMonth, lastSixMonths, sinceLastScan

        /// The figure `Facets.leafSize` reads for this metric and setting.
        init(metric: SizeMetric, useLogical: Bool) {
            switch metric {
            case .total: self = useLogical ? .logical : .allocated
            case .addedLastMonth: self = .lastMonth
            case .addedLastSixMonths: self = .lastSixMonths
            case .addedSinceLastScan: self = .sinceLastScan
            }
        }
    }

    /// The running totals, in the shape a walk reports them. Only for a tree
    /// that has never had anything taken out of it.
    public func runningTotals(
        metric: SizeMetric, useLogical: Bool
    ) -> [(category: FileCategory, bytes: Int64, count: Int)] {
        let row = sums[Figure(metric: metric, useLogical: useLogical).rawValue]
        return FileCategory.allCases.compactMap {
            fileCounts[$0.rawValue] > 0 ? ($0, row[$0.rawValue], fileCounts[$0.rawValue]) : nil
        }
    }

    public init(arena: NodeArena) {
        self.arena = arena
    }

    /// How many nodes have been classified.
    public var count: Int { categories.count }

    /// Classifies every node published since the last call, and returns how many
    /// nodes are classified now. Callers index by node up to that count only.
    @discardableResult
    public func update() -> Int {
        let n = arena.count
        let start = categories.count
        guard n > start else { return start }
        categories.reserveCapacity(n)
        forced.reserveCapacity(n)
        let apps = UInt8(FileCategory.apps.rawValue)
        let buildOutputs = UInt8(FileCategory.buildOutputs.rawValue)
        let packages = UInt8(FileCategory.packages.rawValue)
        let other = UInt8(FileCategory.other.rawValue)
        for i in start..<n {
            let isDir = arena.isDirectory(i)
            let name = arena.nameBytes(i)
            var own = Self.none
            var yields = false
            if isDir, let base = name.baseAddress, name.count > 0 {
                if FileKind.isPackage(name: UnsafeRawPointer(base), length: name.count) {
                    own = apps
                } else if let c = FileCategory.forDirectory(nameBytes: name) {
                    own = UInt8(c.rawValue)
                } else if i > 0,
                    FileCategory.isFetchedDependencyDirectory(
                        nameBytes: name, parentNameBytes: arena.nameBytes(Int(arena.parent[i])))
                {
                    own = packages
                } else if FileCategory.isBuildOutputDirectory(nameBytes: name) {
                    own = buildOutputs
                    yields = true
                }
            }
            // Parents sit at lower indexes, so the parent is already classified.
            let inherited = i == 0 ? Self.none : forced[Int(arena.parent[i])]
            // The nearest deciding folder wins, with two exceptions for build
            // output, both about keeping it apart from Dependencies:
            //
            // A build-output name gives way to anything decided above it. `build`
            // and `dist` are everywhere inside packages, and `node_modules/x/dist`
            // is a dependency, not something this project built.
            //
            // Under build output, only a Dependencies folder takes over. A build
            // folder's own `cache`, `tmp` and `logs`, and the `.app` it produced,
            // are all things the build made: `.next/dev/cache` belongs with
            // `.next`, and `DerivedData/.../App.app` with `DerivedData`.
            let f: UInt8
            if inherited == buildOutputs {
                f = own == packages ? packages : buildOutputs
            } else if own != Self.none, !(yields && inherited != Self.none) {
                f = own
            } else {
                f = inherited
            }
            forced.append(f)
            let category: UInt8
            if f != Self.none {
                category = f
            } else if isDir {
                category = other
            } else {
                category = UInt8(FileCategory.forFile(nameBytes: name).rawValue)
            }
            categories.append(category)
            if !isDir, arena.flags[i] & NodeFlags.isRemoved == 0 {
                let c = Int(category)
                sums[Figure.allocated.rawValue][c] += arena.allocated[i]
                sums[Figure.logical.rawValue][c] += arena.logical[i]
                sums[Figure.lastMonth.rawValue][c] += arena.addedLastMonth[i]
                sums[Figure.lastSixMonths.rawValue][c] += arena.addedLastSixMonths[i]
                sums[Figure.sinceLastScan.rawValue][c] += arena.addedSinceLastScan[i]
                fileCounts[c] += 1
            }
        }
        return n
    }
}

/// What the left pane can filter on.
public enum FacetSelection: Equatable, Sendable {
    case kinds(Set<Int16>)
    case categories(Set<FileCategory>)
}

/// The per-node facts the file-type and category panes show and filter on, from
/// one walk of the tree.
public enum Facets {
    /// The result of one pass.
    public struct Pass {
        /// Bytes and file count per category, when asked for.
        public var totals: [(category: FileCategory, bytes: Int64, count: Int)]?
        /// Per-node sizes counting only the selected files, when a selection was
        /// given: a folder's figure is the total of the matching files beneath it.
        public var sizes: [Int64]?
    }

    /// The figure to attribute to one leaf, matching what the treemap draws it at.
    @inline(__always)
    static func leafSize(_ arena: NodeArena, _ i: Int, _ metric: SizeMetric, _ useLogical: Bool)
        -> Int64
    {
        if useLogical, metric == .total { return arena.logical[i] }
        return arena.size(metric, i)
    }

    /// Category totals, filtered sizes, or both, from a single walk down from the
    /// root.
    ///
    /// Walked through each folder's children rather than across every slot in the
    /// arena, because the arena holds nodes that are no longer in the tree: a
    /// folder refresh orphans the old children without marking them, and their
    /// parent links still point at live folders, so a flat pass counted a
    /// refreshed folder's contents twice. Removed subtrees are skipped too.
    ///
    /// Everything is bounded by one node count, taken from `index` when there is
    /// one. A live scan keeps publishing, so a child range is clipped to that count
    /// rather than to whatever has been published by the time it is reached.
    ///
    /// `appendOnly` says nothing has ever been taken out of this tree — no folder
    /// refreshed, nothing deleted — which is true for the whole of a first scan.
    /// Then the category totals are the index's running ones and, unless sizes
    /// are wanted too, there is no walk at all: the pass costs only the entries
    /// published since the last one.
    public static func pass(
        _ arena: NodeArena, index: CategoryIndex?, totals wantTotals: Bool,
        selection: FacetSelection?, metric: SizeMetric, useLogical: Bool,
        appendOnly: Bool = false
    ) -> Pass {
        let needsCategories: Bool = {
            if wantTotals { return true }
            if case .categories = selection { return true }
            return false
        }()
        let n: Int
        if needsCategories {
            guard let index else {
                preconditionFailure("a category pass needs a CategoryIndex")
            }
            precondition(index.arena === arena, "index belongs to another scan")
            n = index.update()
        } else {
            n = arena.count
        }
        var result = Pass()
        guard n > 0 else {
            if wantTotals { result.totals = [] }
            if selection != nil { result.sizes = [] }
            return result
        }
        if wantTotals, appendOnly, selection == nil, let index {
            result.totals = index.runningTotals(metric: metric, useLogical: useLogical)
            return result
        }

        let categories = index?.categories ?? []
        let slots = FileCategory.allCases.count
        var catBytes = [Int64](repeating: 0, count: wantTotals ? slots : 0)
        var catCounts = [Int](repeating: 0, count: wantTotals ? slots : 0)

        var kinds = Set<Int16>()
        var wanted = [Bool](repeating: false, count: slots)
        var filtering = false
        switch selection {
        case .kinds(let k)?:
            kinds = k
            filtering = true
        case .categories(let c)?:
            for cat in c { wanted[cat.rawValue] = true }
            filtering = true
        case nil:
            break
        }
        let byKind: Bool = { if case .kinds = selection { return true } else { return false } }()
        var sizes = [Int64](repeating: 0, count: filtering ? n : 0)

        // Depth-first, keeping the stack of folders being walked and where each
        // is up to. A folder's figure is folded into its parent when it is popped,
        // so it is complete by then.
        var stack: [(node: Int32, next: Int32, end: Int32)] = []
        func range(_ dir: Int) -> (Int32, Int32) {
            let start = Int(arena.childStart[dir])
            let count = Int(arena.childCount[dir])
            guard count > 0, start < n else { return (0, 0) }
            return (Int32(start), Int32(min(start + count, n)))
        }
        if arena.isDirectory(0) {
            let (s, e) = range(0)
            stack.append((0, s, e))
        } else if arena.flags[0] & NodeFlags.isRemoved == 0 {
            // A scan of a single file: the root is the only leaf there is.
            let bytes = leafSize(arena, 0, metric, useLogical)
            if wantTotals {
                catBytes[Int(categories[0])] += bytes
                catCounts[Int(categories[0])] += 1
            }
            if filtering {
                let matches = byKind ? kinds.contains(arena.kind[0]) : wanted[Int(categories[0])]
                if matches { sizes[0] = bytes }
            }
        }
        while !stack.isEmpty {
            let top = stack.count - 1
            let child = stack[top].next
            if child >= stack[top].end {
                let done = stack.removeLast()
                if filtering, !stack.isEmpty {
                    sizes[Int(stack[stack.count - 1].node)] += sizes[Int(done.node)]
                }
                continue
            }
            stack[top].next += 1
            let c = Int(child)
            if arena.flags[c] & NodeFlags.isRemoved != 0 { continue }
            if arena.isDirectory(c) {
                let (s, e) = range(c)
                stack.append((child, s, e))
                continue
            }
            // A file.
            let bytes = leafSize(arena, c, metric, useLogical)
            if wantTotals {
                let cat = Int(categories[c])
                catBytes[cat] += bytes
                catCounts[cat] += 1
            }
            if filtering {
                let matches = byKind ? kinds.contains(arena.kind[c]) : wanted[Int(categories[c])]
                if matches {
                    sizes[c] = bytes
                    sizes[Int(stack[top].node)] += bytes
                }
            }
        }

        if wantTotals {
            result.totals = FileCategory.allCases.compactMap {
                catCounts[$0.rawValue] > 0
                    ? ($0, catBytes[$0.rawValue], catCounts[$0.rawValue]) : nil
            }
        }
        if filtering { result.sizes = sizes }
        return result
    }

    // MARK: - Conveniences

    /// Effective category per node, for a one-off look at a finished tree.
    public static func effectiveCategories(_ arena: NodeArena) -> [UInt8] {
        let index = CategoryIndex(arena: arena)
        index.update()
        return index.categories
    }

    public static func categoryTotals(
        _ arena: NodeArena, metric: SizeMetric, useLogical: Bool
    ) -> [(category: FileCategory, bytes: Int64, count: Int)] {
        pass(
            arena, index: CategoryIndex(arena: arena), totals: true, selection: nil,
            metric: metric, useLogical: useLogical
        ).totals ?? []
    }

    public static func filteredSizes(
        _ arena: NodeArena, kinds: Set<Int16>, metric: SizeMetric, useLogical: Bool
    ) -> [Int64] {
        guard !kinds.isEmpty else { return [] }
        return pass(
            arena, index: nil, totals: false, selection: .kinds(kinds), metric: metric,
            useLogical: useLogical
        ).sizes ?? []
    }

    public static func filteredSizes(
        _ arena: NodeArena, categories: Set<FileCategory>, metric: SizeMetric, useLogical: Bool
    ) -> [Int64] {
        guard !categories.isEmpty else { return [] }
        return pass(
            arena, index: CategoryIndex(arena: arena), totals: false,
            selection: .categories(categories), metric: metric, useLogical: useLogical
        ).sizes ?? []
    }
}
