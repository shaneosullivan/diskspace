import XCTest

@testable import DiskScanCore

/// The category classification and the filtered-size overlay the left pane
/// drives, over real walks of throwaway trees.
final class FacetTests: XCTestCase {

    func testExtensionDecidesWhenNothingAboveForcesACategory() {
        XCTAssertEqual(FileCategory.forFile(named: "photo.JPG"), .images)
        XCTAssertEqual(FileCategory.forFile(named: "model.safetensors"), .aiModels)
        XCTAssertEqual(FileCategory.forFile(named: "store.sqlite-wal"), .databases)
        // In two of Headroom's lists; the later one wins there, and here.
        XCTAssertEqual(FileCategory.forFile(named: "index.ts"), .code)
        XCTAssertEqual(FileCategory.forFile(named: "README"), .other)
        XCTAssertEqual(FileCategory.forFile(named: "notes.unknownext"), .other)
    }

    /// A forcing directory covers its whole subtree whatever the files are, and
    /// the nearest forcing ancestor wins over one further up.
    func testForcingDirectoriesCoverTheirSubtree() throws {
        let root = try TemporaryTree.make([
            "photo.jpg": "12",
            "project/node_modules/lib/index.js": "1234",
            "project/node_modules/.cache/blob.bin": "123456",
            "project/src/main.swift": "123",
            "Tool.app/Contents/Info.plist": "12345",
        ])
        defer { TemporaryTree.remove(root) }
        let arena = scan(root).arena

        let eff = Facets.effectiveCategories(arena)
        func category(of name: String) -> FileCategory? {
            node(named: name, in: arena).map { FileCategory(rawValue: Int(eff[$0]))! }
        }
        XCTAssertEqual(category(of: "photo.jpg"), .images)
        XCTAssertEqual(category(of: "index.js"), .packages, "inside node_modules")
        XCTAssertEqual(category(of: "blob.bin"), .caches, ".cache is nearer than node_modules")
        XCTAssertEqual(category(of: "main.swift"), .code)
        XCTAssertEqual(category(of: "Info.plist"), .apps, "inside an .app bundle")

        let totals = Facets.categoryTotals(arena, metric: .total, useLogical: true)
        let bytes = Dictionary(uniqueKeysWithValues: totals.map { ($0.category, $0.bytes) })
        XCTAssertEqual(bytes[.images], 2)
        XCTAssertEqual(bytes[.packages], 4)
        XCTAssertEqual(bytes[.caches], 6)
        XCTAssertEqual(bytes[.code], 3)
        XCTAssertEqual(bytes[.apps], 5)
    }

    /// Filtered sizes count only the selected leaves, and every folder's figure
    /// is the total of what matches beneath it.
    func testFilteredSizesRollUpOnlyMatchingFiles() throws {
        let root = try TemporaryTree.make([
            "a/one.jpg": "12345",
            "a/two.txt": "1234567890",
            "b/c/three.jpg": "123",
            "b/four.txt": "1",
        ])
        defer { TemporaryTree.remove(root) }
        let arena = scan(root).arena

        let sizes = Facets.filteredSizes(
            arena, categories: [.images], metric: .total, useLogical: true)
        XCTAssertEqual(sizes.count, arena.count)
        XCTAssertEqual(sizes[0], 8, "5 + 3 bytes of images")
        XCTAssertEqual(sizes[node(named: "a", in: arena)!], 5)
        XCTAssertEqual(sizes[node(named: "c", in: arena)!], 3)
        XCTAssertEqual(sizes[node(named: "two.txt", in: arena)!], 0)

        let both = Facets.filteredSizes(
            arena, categories: [.images, .documents], metric: .total, useLogical: true)
        XCTAssertEqual(both[0], 19, "every file is one or the other")

        // The file-type facet filters by kind id instead, to the same effect.
        let jpeg = arena.kind[node(named: "one.jpg", in: arena)!]
        let byKind = Facets.filteredSizes(
            arena, kinds: [jpeg], metric: .total, useLogical: true)
        XCTAssertEqual(byKind[0], 8)

        XCTAssertTrue(
            Facets.filteredSizes(arena, kinds: [], metric: .total, useLogical: true).isEmpty,
            "an empty selection is no filter, not a filter that matches nothing")
    }

    /// The window recomputes these ten times a second while a scan is still
    /// publishing nodes. Each call has to work from one node count throughout:
    /// reading it twice let the tree grow between passes, and the second pass
    /// indexed past the end of the first one's array. With bounds checks off in a
    /// release build that was a segfault; here it would be a trap.
    func testFilteringWhileTheScanIsStillRunning() throws {
        var entries: [String: String] = [:]
        for d in 0..<40 {
            for f in 0..<60 {
                let name = ["a.jpg", "b.swift", "c.txt", "d.log"][f % 4]
                entries["dir\(d)/node_modules/pkg\(f)/\(f)\(name)"] = "x"
                entries["dir\(d)/src/\(f)\(name)"] = "xy"
            }
        }
        let root = try TemporaryTree.make(entries)
        defer { TemporaryTree.remove(root) }

        var options = ScanOptions()
        options.workers = 4
        let scanner = TreeScanner(options: options)
        let arena = scanner.arena
        let finished = DispatchSemaphore(value: 0)
        var result: ScanResult?
        Thread {
            result = scanner.scan(root: root.path)
            finished.signal()
        }.start()

        var passes = 0
        while finished.wait(timeout: .now()) == .timedOut {
            _ = Facets.categoryTotals(arena, metric: .total, useLogical: true)
            let sizes = Facets.filteredSizes(
                arena, categories: [.packages, .images], metric: .total, useLogical: true)
            XCTAssertLessThanOrEqual(sizes.count, arena.count)
            passes += 1
        }
        XCTAssertGreaterThan(passes, 0, "never overlapped the scan, so proved nothing")
        let arenaAfter = try XCTUnwrap(result).arena
        // And once it has settled, the figures are complete: 2,400 files of one
        // byte under node_modules.
        let done = Facets.filteredSizes(
            arenaAfter, categories: [.packages], metric: .total, useLogical: true)
        XCTAssertEqual(done[0], 2400)
    }

    /// Refreshing a folder orphans its old children in the arena without marking
    /// them, and they keep their parent links. A pass that walked every slot
    /// counted them as well as the fresh copies, so a refreshed folder's files
    /// came out twice.
    func testARefreshedFolderIsNotCountedTwice() throws {
        let root = try TemporaryTree.make([
            "photos/a.jpg": "12345",
            "photos/b.jpg": "123",
            "notes.txt": "1",
        ])
        defer { TemporaryTree.remove(root) }
        var options = ScanOptions()
        options.workers = 4
        let scanner = TreeScanner(options: options)
        let arena = scanner.scan(root: root.path).arena
        let photos = try XCTUnwrap(node(named: "photos", in: arena))

        // One more file, then refresh just that folder.
        try Data("12".utf8).write(to: root.appendingPathComponent("photos/c.jpg"))
        _ = scanner.rescan(node: Int32(photos))

        let index = CategoryIndex(arena: arena)
        let pass = Facets.pass(
            arena, index: index, totals: true, selection: .categories([.images]),
            metric: .total, useLogical: true)
        let images = pass.totals?.first { $0.category == .images }
        XCTAssertEqual(images?.bytes, 10, "5 + 3 + 2, each file once")
        XCTAssertEqual(images?.count, 3)
        XCTAssertEqual(pass.sizes?[0], 10)
        XCTAssertEqual(pass.sizes?[photos], 10)
    }

    /// The index is kept for the whole scan and only classifies what is new, so
    /// one that has kept up with a live scan must end up agreeing exactly with one
    /// built from scratch on the finished tree.
    func testAnIndexKeptAcrossALiveScanMatchesAFreshOne() throws {
        var entries: [String: String] = [:]
        for d in 0..<30 {
            for f in 0..<50 {
                entries["d\(d)/node_modules/p/\(f).js"] = "x"
                entries["d\(d)/Caches/\(f).bin"] = "x"
                entries["d\(d)/\(f).PNG"] = "x"
            }
        }
        let root = try TemporaryTree.make(entries)
        defer { TemporaryTree.remove(root) }
        var options = ScanOptions()
        options.workers = 4
        let scanner = TreeScanner(options: options)
        let live = CategoryIndex(arena: scanner.arena)
        let finished = DispatchSemaphore(value: 0)
        Thread {
            _ = scanner.scan(root: root.path)
            finished.signal()
        }.start()
        var updates = 0
        while finished.wait(timeout: .now()) == .timedOut {
            live.update()
            updates += 1
        }
        live.update()
        XCTAssertGreaterThan(updates, 0)
        XCTAssertEqual(live.categories, Facets.effectiveCategories(scanner.arena))
    }

    func testByteClassificationMatchesPathExtension() {
        // Edge cases checked against NSString.pathExtension.
        XCTAssertEqual(FileCategory.forFile(named: ".jpg"), .other, "a leading dot is no extension")
        XCTAssertEqual(FileCategory.forFile(named: "photo."), .other)
        XCTAssertEqual(FileCategory.forFile(named: "a..png"), .images)
        XCTAssertEqual(FileCategory.forFile(named: "my file.Jpeg"), .images)
        XCTAssertEqual(FileCategory.forFile(named: "disk.sparsebundle"), .diskImages)
        XCTAssertEqual(FileCategory.forFile(named: "archive.tar.gz"), .archives)
    }

    /// On a tree that has only been added to, the index's running totals stand
    /// in for a walk. They have to say exactly what the walk says, for every
    /// figure the window can show — including a hard-linked file, which the
    /// scanner counts once.
    func testRunningTotalsEqualAWalk() throws {
        let root = try TemporaryTree.make([
            "a/one.jpg": "12345",
            "a/node_modules/lib/index.js": "1234567",
            "b/Caches/blob.bin": "123",
            "b/dist/app.js": "12",
            "b/notes.txt": "1",
            "Tool.app/Contents/Info.plist": "123456",
        ])
        defer { TemporaryTree.remove(root) }
        try FileManager.default.linkItem(
            at: root.appendingPathComponent("a/one.jpg"),
            to: root.appendingPathComponent("b/same.jpg"))

        // Kept up to date through a live scan, as the app's is.
        var options = ScanOptions()
        options.workers = 4
        let scanner = TreeScanner(options: options)
        let index = CategoryIndex(arena: scanner.arena)
        let finished = DispatchSemaphore(value: 0)
        Thread {
            _ = scanner.scan(root: root.path)
            finished.signal()
        }.start()
        while finished.wait(timeout: .now()) == .timedOut { index.update() }

        let arena = scanner.arena
        for metric in SizeMetric.allCases {
            for logical in [false, true] {
                let running = Facets.pass(
                    arena, index: index, totals: true, selection: nil, metric: metric,
                    useLogical: logical, appendOnly: true
                ).totals ?? []
                let walked = Facets.pass(
                    arena, index: CategoryIndex(arena: arena), totals: true, selection: nil,
                    metric: metric, useLogical: logical
                ).totals ?? []
                XCTAssertFalse(walked.isEmpty)
                XCTAssertEqual(running.map(\.category), walked.map(\.category))
                XCTAssertEqual(running.map(\.bytes), walked.map(\.bytes), "\(metric) logical \(logical)")
                XCTAssertEqual(running.map(\.count), walked.map(\.count))
            }
        }
    }

    // MARK: - Build outputs

    /// One example from each family of tool the category is meant to catch.
    func testBuildOutputsAcrossLanguages() throws {
        let root = try TemporaryTree.make([
            "web/dist/app.js": "1",
            "web/.next/server/page.js": "1",
            "py/pkg/__pycache__/mod.cpython-312.pyc": "1",
            "py/mypkg.egg-info/PKG-INFO": "1",
            "ios/DerivedData/Build/Products/App": "1",
            "ex/_build/dev/lib/app.beam": "1",
            "hs/dist-newstyle/packagedb/ghc-9.8/pkg.conf": "1",
            "flutter/.dart_tool/package_config.json": "1",
            "cpp/cmake-build-debug/main": "1",
            "cpp/CMakeFiles/main.dir/main.cpp.o": "1",
            "zig/zig-out/bin/app": "1",
            "java/build/classes/Main.class": "1",
            "loose/stray.o": "1",
            "loose/Stale.class": "1",
        ])
        defer { TemporaryTree.remove(root) }
        let arena = scan(root).arena
        let eff = Facets.effectiveCategories(arena)
        for name in [
            "app.js", "page.js", "mod.cpython-312.pyc", "PKG-INFO", "App", "app.beam",
            "pkg.conf", "package_config.json", "main", "main.cpp.o", "app", "Main.class",
            "stray.o", "Stale.class",
        ] {
            let n = try XCTUnwrap(node(named: name, in: arena), name)
            XCTAssertEqual(FileCategory(rawValue: Int(eff[n])), .buildOutputs, name)
        }
    }

    /// A dependency's own `dist` or `build` folder is part of the dependency.
    /// Build Outputs must never take files that belong to Dependencies.
    func testBuildOutputFoldersInsideDependenciesStayDependencies() throws {
        let root = try TemporaryTree.make([
            "app/node_modules/react/dist/react.js": "1",
            "app/node_modules/esbuild/build/out.js": "1",
            "app/vendor/lib/build/thing.o": "1",
            "app/.venv/lib/site-packages/foo/__pycache__/x.pyc": "1",
            // The other way round: a dependency folder inside build output is
            // nearer, so it still wins.
            "app/dist/node_modules/inlined/index.js": "1",
            // A dependency's own build folders are the dependency's.
            "app/node_modules/native-addon/build/Release/addon.node": "1",
            "rust/vendor/somecrate/target/debug/libsome.rlib": "1",
            // SwiftPM fetches packages into its build folder; those are
            // dependencies, not something this project compiled.
            "swift/.build/checkouts/swift-argument-parser/Package.swift": "1",
            "swift/.build/repositories/swift-argument-parser-1a2b/HEAD": "1",
            "swift/.build/artifacts/sentry/Sentry.xcframework/Info.plist": "1",
        ])
        defer { TemporaryTree.remove(root) }
        let arena = scan(root).arena
        let eff = Facets.effectiveCategories(arena)
        for name in [
            "react.js", "out.js", "thing.o", "x.pyc", "index.js", "addon.node", "libsome.rlib",
            "Package.swift", "HEAD", "Info.plist",
        ] {
            let n = try XCTUnwrap(node(named: name, in: arena), name)
            XCTAssertEqual(FileCategory(rawValue: Int(eff[n])), .packages, name)
        }
    }

    /// `target` and `.build` are what the user's own build writes. Headroom files
    /// them under Dependencies; here they are Build Outputs, except for what
    /// SwiftPM fetched into `.build`.
    func testTargetAndSwiftPMBuildAreBuildOutputs() throws {
        let root = try TemporaryTree.make([
            "rust/target/debug/rustbin": "1",
            "rust/target/debug/deps/libserde.rlib": "1",
            "java/target/classes/Main.class": "1",
            "swift/.build/arm64-apple-macosx/debug/App": "1",
            "swift/.build/checkouts/dep/Sources/dep.swift": "1",
            // `checkouts` anywhere else is just a folder.
            "notes/checkouts/list.txt": "1",
        ])
        defer { TemporaryTree.remove(root) }
        let arena = scan(root).arena
        let eff = Facets.effectiveCategories(arena)
        func category(_ name: String) throws -> FileCategory? {
            FileCategory(rawValue: Int(eff[try XCTUnwrap(node(named: name, in: arena), name)]))
        }
        XCTAssertEqual(try category("rustbin"), .buildOutputs)
        XCTAssertEqual(try category("libserde.rlib"), .buildOutputs, "crates the user compiled")
        XCTAssertEqual(try category("Main.class"), .buildOutputs)
        XCTAssertEqual(try category("App"), .buildOutputs)
        XCTAssertEqual(try category("dep.swift"), .packages, "fetched by SwiftPM")
        XCTAssertEqual(try category("list.txt"), .documents)
    }

    /// Inside build output, the build's own caches, logs and products are still
    /// build output: only a Dependencies folder takes over there.
    func testEverythingUnderABuildFolderStaysBuildOutputExceptDependencies() throws {
        let root = try TemporaryTree.make([
            "site/.next/dev/cache/webpack/pack.gz": "1",
            "app/DerivedData/App/Logs/Build/log.xcactivitylog": "1",
            "app/DerivedData/App/Build/Products/Release/App.app/Contents/Info.plist": "1",
            "hs/dist-newstyle/cache/plan.json": "1",
            "web/dist/node_modules/bundled/index.js": "1",
        ])
        defer { TemporaryTree.remove(root) }
        let arena = scan(root).arena
        let eff = Facets.effectiveCategories(arena)
        func category(_ name: String) throws -> FileCategory? {
            FileCategory(rawValue: Int(eff[try XCTUnwrap(node(named: name, in: arena), name)]))
        }
        XCTAssertEqual(try category("pack.gz"), .buildOutputs, "a cache inside .next")
        XCTAssertEqual(try category("log.xcactivitylog"), .buildOutputs, "Logs inside DerivedData")
        XCTAssertEqual(try category("Info.plist"), .buildOutputs, "an app the build produced")
        XCTAssertEqual(try category("plan.json"), .buildOutputs)
        XCTAssertEqual(try category("index.js"), .packages, "dependencies still win")
    }

    /// Likewise inside anything else already decided: a `build` folder in a cache
    /// or an app bundle is that cache or that app.
    func testBuildOutputFoldersYieldToOtherForcedCategories() throws {
        let root = try TemporaryTree.make([
            "Caches/tool/build/blob": "1",
            "Tool.app/Contents/Resources/dist/x.js": "1",
        ])
        defer { TemporaryTree.remove(root) }
        let arena = scan(root).arena
        let eff = Facets.effectiveCategories(arena)
        XCTAssertEqual(
            FileCategory(rawValue: Int(eff[try XCTUnwrap(node(named: "blob", in: arena))])),
            .caches)
        XCTAssertEqual(
            FileCategory(rawValue: Int(eff[try XCTUnwrap(node(named: "x.js", in: arena))])),
            .apps)
    }

    func testBuildOutputNamesThatAreTooCommonAreLeftAlone() {
        for name in ["bin", "obj", "out", "lib", "public", "Library", "coverage", "src"] {
            XCTAssertFalse(FileCategory.isBuildOutputDirectory(named: name), name)
        }
        XCTAssertTrue(FileCategory.isBuildOutputDirectory(named: "cmake-build-release"))
        XCTAssertTrue(FileCategory.isBuildOutputDirectory(named: "App.app.dSYM"))
        XCTAssertFalse(FileCategory.isBuildOutputDirectory(named: "cmake-build-"))
        XCTAssertFalse(FileCategory.isBuildOutputDirectory(named: ".egg-info"))
        // A 3D model and a D source file are not object files.
        XCTAssertEqual(FileCategory.forFile(named: "teapot.obj"), .other)
        XCTAssertEqual(FileCategory.forFile(named: "main.d"), .other)
    }

    // MARK: - Helpers

    private func scan(_ root: URL) -> ScanResult {
        var options = ScanOptions()
        options.workers = 4
        return TreeScanner(options: options).scan(root: root.path)
    }

    private func node(named name: String, in arena: NodeArena) -> Int? {
        (0..<arena.count).first { arena.name($0) == name }
    }
}
