// The category classification and the filtered-size overlay the left pane
// drives, over real walks of throwaway trees.
//
// A port of the Mac app's FacetTests.swift, test for test: those tests are the
// specification for the nesting rules, and this is what holds the C++ in
// core/facets.cpp to it. Everything under test is shared by the Windows and
// Linux front ends, so it builds on both:
//
//   diskspace-windows\build.cmd test        -> build\test-facets.exe
//   cmake --build <dir> --target test-facets
//
// Exits non-zero if anything failed.

#include <atomic>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <map>
#include <string>
#include <thread>
#include <vector>

#ifdef _WIN32
#include <process.h>
#define DS_GETPID _getpid
#else
#include <unistd.h>
#define DS_GETPID getpid
#endif

#include "facets.h"
#include "file_kind.h"
#include "scan_history.h"
#include "tree_scanner.h"

using namespace diskscan;
namespace fs = std::filesystem;

namespace {

int failures = 0;
int checks = 0;

void check(bool ok, const std::string& what) {
    ++checks;
    if (ok) return;
    ++failures;
    std::printf("  FAIL  %s\n", what.c_str());
}

template <typename A, typename B>
void checkEqual(const A& actual, const B& expected, const std::string& what) {
    const bool ok = int64_t(actual) == int64_t(expected);
    if (!ok) {
        check(false, what + " (got " + std::to_string(int64_t(actual)) + ", expected " +
                         std::to_string(int64_t(expected)) + ")");
    } else {
        check(true, what);
    }
}

// ---- Throwaway trees ----------------------------------------------------------

/// A folder in the temporary directory holding the given files, each with the
/// given contents. Removed when it goes out of scope.
class TemporaryTree {
public:
    explicit TemporaryTree(const std::map<std::string, std::string>& entries) {
        static int serial = 0;
        root_ = fs::temp_directory_path() /
                ("diskspace-facets-" + std::to_string(DS_GETPID()) + "-" + std::to_string(++serial));
        fs::remove_all(root_);
        fs::create_directories(root_);
        for (const auto& entry : entries) write(entry.first, entry.second);
    }
    ~TemporaryTree() {
        std::error_code ignored;
        fs::remove_all(root_, ignored);
    }

    void write(const std::string& relative, const std::string& contents) const {
        const fs::path path = root_ / fs::path(fromUtf8(relative));
        fs::create_directories(path.parent_path());
        std::ofstream(path, std::ios::binary) << contents;
    }
    fs::path path(const std::string& relative) const { return root_ / fs::path(fromUtf8(relative)); }
    NameString root() const { return root_.native(); }

private:
    fs::path root_;
};

ScanOptions testOptions() {
    ScanOptions options;
    options.workers = 4;
    // The directory walk, whatever rights the test happens to run with: the
    // trees are small folders, not volumes.
    options.backend = ScanBackend::Enum;
    return options;
}

/// Scans and then takes the root back out of the scan history, which is the
/// user's and has no business remembering a test's temporary folder.
ScanResult scanTree(TreeScanner& scanner, const TemporaryTree& tree) {
    ScanResult result = scanner.scan(tree.root());
    ScanHistory::forget(scanner.rootPath());
    return result;
}

int64_t nodeNamed(const NodeArena& arena, const std::string& name) {
    const NameString wanted = fromUtf8(name);
    for (size_t i = 0; i < arena.count(); ++i) {
        if (arena.nameSize(i) == wanted.size() &&
            NameString(arena.nameData(i), arena.nameSize(i)) == wanted) {
            return int64_t(i);
        }
    }
    return -1;
}

FileCategory fileCategory(const std::string& name) {
    const NameString n = fromUtf8(name);
    return Facets::categoryForFile(n.data(), n.size());
}

bool buildOutputDirectory(const std::string& name) {
    const NameString n = fromUtf8(name);
    return Facets::isBuildOutputDirectory(n.data(), n.size());
}

/// Effective category per node, for a one-off look at a finished tree.
std::vector<uint8_t> effectiveCategories(const NodeArena& arena) {
    CategoryIndex index(arena);
    index.update();
    return index.categories();
}

/// The category of the first node with this name, or -1 when there is none.
int categoryOf(const NodeArena& arena, const std::vector<uint8_t>& effective,
               const std::string& name) {
    const int64_t node = nodeNamed(arena, name);
    if (node < 0 || size_t(node) >= effective.size()) return -1;
    return effective[size_t(node)];
}

void checkCategory(const NodeArena& arena, const std::vector<uint8_t>& effective,
                   const std::string& name, FileCategory expected, const std::string& why = "") {
    const int got = categoryOf(arena, effective, name);
    std::string what = name + " is " + toUtf8(fileCategoryTitle(expected));
    if (!why.empty()) what += " - " + why;
    if (got < 0) {
        check(false, what + " (no such node)");
    } else if (got != int(expected)) {
        check(false, what + " (got " + toUtf8(fileCategoryTitle(FileCategory(got))) + ")");
    } else {
        check(true, what);
    }
}

FacetSelection categories(std::initializer_list<FileCategory> wanted) {
    FacetSelection selection;
    selection.type = FacetSelection::Type::Categories;
    for (FileCategory c : wanted) selection.categories |= 1u << int(c);
    return selection;
}

FacetSelection kinds(std::vector<int16_t> wanted) {
    FacetSelection selection;
    selection.type = FacetSelection::Type::Kinds;
    selection.kinds = std::move(wanted);
    return selection;
}

std::vector<CategoryTotal> categoryTotals(const NodeArena& arena, SizeMetric metric,
                                          bool useLogical) {
    CategoryIndex index(arena);
    return Facets::pass(arena, &index, true, FacetSelection(), metric, useLogical).totals;
}

std::vector<int64_t> filteredSizes(const NodeArena& arena, const FacetSelection& selection) {
    CategoryIndex index(arena);
    return Facets::pass(arena, &index, false, selection, SizeMetric::Total, true).sizes;
}

int64_t bytesOf(const std::vector<CategoryTotal>& totals, FileCategory category) {
    for (const CategoryTotal& total : totals) {
        if (total.category == category) return total.bytes;
    }
    return -1;
}

int64_t countOf(const std::vector<CategoryTotal>& totals, FileCategory category) {
    for (const CategoryTotal& total : totals) {
        if (total.category == category) return total.count;
    }
    return -1;
}

void section(const char* name) { std::printf("%s\n", name); }

// ---- The tests ----------------------------------------------------------------

void testExtensionDecidesWhenNothingAboveForcesACategory() {
    section("extension decides when nothing above forces a category");
    check(fileCategory("photo.JPG") == FileCategory::Images, "photo.JPG is an image");
    check(fileCategory("model.safetensors") == FileCategory::AiModels, "model.safetensors");
    check(fileCategory("store.sqlite-wal") == FileCategory::Databases, "store.sqlite-wal");
    // In two of Headroom's lists; the later one wins there, and here.
    check(fileCategory("index.ts") == FileCategory::Code, "index.ts is source code, not video");
    check(fileCategory("README") == FileCategory::Other, "README");
    check(fileCategory("notes.unknownext") == FileCategory::Other, "notes.unknownext");
}

/// A forcing directory covers its whole subtree whatever the files are, and the
/// nearest forcing ancestor wins over one further up.
void testForcingDirectoriesCoverTheirSubtree() {
    section("forcing directories cover their subtree");
    TemporaryTree tree({
        {"photo.jpg", "12"},
        {"project/node_modules/lib/index.js", "1234"},
        {"project/node_modules/.cache/blob.bin", "123456"},
        {"project/src/main.swift", "123"},
        {"Tool.app/Contents/Info.plist", "12345"},
    });
    TreeScanner scanner(testOptions());
    scanTree(scanner, tree);
    const NodeArena& arena = scanner.arena();

    const std::vector<uint8_t> eff = effectiveCategories(arena);
    checkCategory(arena, eff, "photo.jpg", FileCategory::Images);
    checkCategory(arena, eff, "index.js", FileCategory::Packages, "inside node_modules");
    checkCategory(arena, eff, "blob.bin", FileCategory::Caches, ".cache is nearer than node_modules");
    checkCategory(arena, eff, "main.swift", FileCategory::Code);
    checkCategory(arena, eff, "Info.plist", FileCategory::Apps, "inside an .app bundle");

    const std::vector<CategoryTotal> totals = categoryTotals(arena, SizeMetric::Total, true);
    checkEqual(bytesOf(totals, FileCategory::Images), 2, "images bytes");
    checkEqual(bytesOf(totals, FileCategory::Packages), 4, "dependencies bytes");
    checkEqual(bytesOf(totals, FileCategory::Caches), 6, "caches bytes");
    checkEqual(bytesOf(totals, FileCategory::Code), 3, "source code bytes");
    checkEqual(bytesOf(totals, FileCategory::Apps), 5, "applications bytes");
}

/// Filtered sizes count only the selected leaves, and every folder's figure is
/// the total of what matches beneath it.
void testFilteredSizesRollUpOnlyMatchingFiles() {
    section("filtered sizes roll up only matching files");
    TemporaryTree tree({
        {"a/one.jpg", "12345"},
        {"a/two.txt", "1234567890"},
        {"b/c/three.jpg", "123"},
        {"b/four.txt", "1"},
    });
    TreeScanner scanner(testOptions());
    scanTree(scanner, tree);
    const NodeArena& arena = scanner.arena();

    const std::vector<int64_t> sizes = filteredSizes(arena, categories({FileCategory::Images}));
    checkEqual(sizes.size(), arena.count(), "one figure per node");
    if (sizes.size() == arena.count()) {
        checkEqual(sizes[0], 8, "5 + 3 bytes of images at the root");
        checkEqual(sizes[size_t(nodeNamed(arena, "a"))], 5, "a holds 5 bytes of images");
        checkEqual(sizes[size_t(nodeNamed(arena, "c"))], 3, "c holds 3 bytes of images");
        checkEqual(sizes[size_t(nodeNamed(arena, "two.txt"))], 0, "a text file is not an image");
    }

    const std::vector<int64_t> both =
        filteredSizes(arena, categories({FileCategory::Images, FileCategory::Documents}));
    checkEqual(both.empty() ? -1 : both[0], 19, "every file is one or the other");

    // The file-type facet filters by kind id instead, to the same effect.
    const int16_t jpeg = arena.kind[size_t(nodeNamed(arena, "one.jpg"))];
    const std::vector<int64_t> byKind =
        Facets::pass(arena, nullptr, false, kinds({jpeg}), SizeMetric::Total, true).sizes;
    checkEqual(byKind.empty() ? -1 : byKind[0], 8, "filtering by kind id");

    const Facets::Pass none =
        Facets::pass(arena, nullptr, false, kinds({}), SizeMetric::Total, true);
    check(!none.hasSizes && none.sizes.empty(),
          "an empty selection is no filter, not a filter that matches nothing");
}

/// The window recomputes these while a scan is still publishing nodes. Each
/// call has to work from one node count throughout: reading it twice lets the
/// tree grow between passes, and the second pass then indexes past the end of
/// the first one's array.
void testFilteringWhileTheScanIsStillRunning() {
    section("filtering while the scan is still running");
    std::map<std::string, std::string> entries;
    const char* names[] = {"a.jpg", "b.swift", "c.txt", "d.log"};
    for (int d = 0; d < 40; ++d) {
        for (int f = 0; f < 60; ++f) {
            const std::string name = std::to_string(f) + names[f % 4];
            entries["dir" + std::to_string(d) + "/node_modules/pkg" + std::to_string(f) + "/" + name] = "x";
            entries["dir" + std::to_string(d) + "/src/" + name] = "xy";
        }
    }
    TemporaryTree tree(entries);

    TreeScanner scanner(testOptions());
    const NodeArena& arena = scanner.arena();
    std::atomic<bool> finished{false};
    std::thread worker([&] {
        scanTree(scanner, tree);
        finished.store(true);
    });

    int passes = 0;
    bool withinBounds = true;
    while (!finished.load()) {
        categoryTotals(arena, SizeMetric::Total, true);
        const std::vector<int64_t> sizes =
            filteredSizes(arena, categories({FileCategory::Packages, FileCategory::Images}));
        if (sizes.size() > arena.count()) withinBounds = false;
        ++passes;
    }
    worker.join();
    check(withinBounds, "no pass reported more nodes than were published");
    check(passes > 0, "overlapped the scan (otherwise this proved nothing)");
    // And once it has settled, the figures are complete: 2,400 files of one
    // byte under node_modules.
    const std::vector<int64_t> done = filteredSizes(arena, categories({FileCategory::Packages}));
    checkEqual(done.empty() ? -1 : done[0], 2400, "dependencies once the scan has settled");
}

/// Refreshing a folder orphans its old children in the arena without marking
/// them, and they keep their parent links. A pass that walked every slot would
/// count them as well as the fresh copies, so a refreshed folder's files would
/// come out twice.
void testARefreshedFolderIsNotCountedTwice() {
    section("a refreshed folder is not counted twice");
    TemporaryTree tree({
        {"photos/a.jpg", "12345"},
        {"photos/b.jpg", "123"},
        {"notes.txt", "1"},
    });
    TreeScanner scanner(testOptions());
    scanTree(scanner, tree);
    const NodeArena& arena = scanner.arena();
    check(scanner.treeIsAppendOnly(), "a first scan only ever adds to the tree");
    const int64_t photos = nodeNamed(arena, "photos");
    check(photos > 0, "found the photos folder");
    if (photos <= 0) return;

    // One more file, then refresh just that folder.
    tree.write("photos/c.jpg", "12");
    scanner.rescan(int32_t(photos));
    check(!scanner.treeIsAppendOnly(), "a refresh ends append-only");

    CategoryIndex index(arena);
    const Facets::Pass pass = Facets::pass(arena, &index, true, categories({FileCategory::Images}),
                                           SizeMetric::Total, true);
    checkEqual(bytesOf(pass.totals, FileCategory::Images), 10, "5 + 3 + 2, each file once");
    checkEqual(countOf(pass.totals, FileCategory::Images), 3, "three images");
    checkEqual(pass.sizes.empty() ? -1 : pass.sizes[0], 10, "the root's filtered size");
    checkEqual(pass.sizes.empty() ? -1 : pass.sizes[size_t(photos)], 10, "the folder's filtered size");

    // And a delete takes its file out of both figures.
    const int64_t gone = [&] {
        // The fresh copy, not the orphan: the last node of that name.
        int64_t found = -1;
        const NameString wanted = fromUtf8("a.jpg");
        for (size_t i = 0; i < arena.count(); ++i) {
            if (NameString(arena.nameData(i), arena.nameSize(i)) == wanted) found = int64_t(i);
        }
        return found;
    }();
    scanner.remove(int32_t(gone));
    const Facets::Pass after = Facets::pass(arena, &index, true, categories({FileCategory::Images}),
                                            SizeMetric::Total, true);
    checkEqual(bytesOf(after.totals, FileCategory::Images), 5, "3 + 2 once a.jpg is removed");
    checkEqual(after.sizes.empty() ? -1 : after.sizes[0], 5, "the root's filtered size after it");
}

/// The index is kept for the whole scan and only classifies what is new, so one
/// that has kept up with a live scan must end up agreeing exactly with one built
/// from scratch on the finished tree.
void testAnIndexKeptAcrossALiveScanMatchesAFreshOne() {
    section("an index kept across a live scan matches a fresh one");
    std::map<std::string, std::string> entries;
    for (int d = 0; d < 30; ++d) {
        for (int f = 0; f < 50; ++f) {
            const std::string dir = "d" + std::to_string(d);
            entries[dir + "/node_modules/p/" + std::to_string(f) + ".js"] = "x";
            entries[dir + "/Caches/" + std::to_string(f) + ".bin"] = "x";
            entries[dir + "/" + std::to_string(f) + ".PNG"] = "x";
        }
    }
    TemporaryTree tree(entries);
    TreeScanner scanner(testOptions());
    CategoryIndex live(scanner.arena());
    std::atomic<bool> finished{false};
    std::thread worker([&] {
        scanTree(scanner, tree);
        finished.store(true);
    });
    int updates = 0;
    while (!finished.load()) {
        live.update();
        ++updates;
    }
    worker.join();
    live.update();
    check(updates > 0, "overlapped the scan");
    check(live.categories() == effectiveCategories(scanner.arena()),
          "the live index agrees with a fresh one, node for node");
}

void testClassificationMatchesPathExtension() {
    section("classification matches a path extension");
    // Edge cases checked against NSString.pathExtension, as the Mac's are.
    check(fileCategory(".jpg") == FileCategory::Other, "a leading dot is no extension");
    check(fileCategory("photo.") == FileCategory::Other, "a trailing dot is no extension");
    check(fileCategory("a..png") == FileCategory::Images, "a..png");
    check(fileCategory("my file.Jpeg") == FileCategory::Images, "my file.Jpeg");
    check(fileCategory("disk.sparsebundle") == FileCategory::DiskImages, "disk.sparsebundle");
    check(fileCategory("archive.tar.gz") == FileCategory::Archives, "archive.tar.gz");
    check(fileCategory("") == FileCategory::Other, "an empty name");
    check(fileCategory("x") == FileCategory::Other, "a one-character name");
    // Outside ASCII, which on Windows is a UTF-16 unit above any key's.
    check(fileCategory("\xe5\x86\x99\xe7\x9c\x9f.jpg") == FileCategory::Images, "a Japanese name with .jpg");
    check(fileCategory("photo.j\xc3\xa9g") == FileCategory::Other, "a non-ASCII extension matches nothing");
}

/// On a tree that has only been added to, the index's running totals stand in
/// for a walk. They have to say exactly what the walk says, for every figure the
/// window can show - including a hard-linked file, which the scanner counts
/// once.
void testRunningTotalsEqualAWalk() {
    section("running totals equal a walk");
    TemporaryTree tree({
        {"a/one.jpg", "12345"},
        {"a/node_modules/lib/index.js", "1234567"},
        {"b/Caches/blob.bin", "123"},
        {"b/dist/app.js", "12"},
        {"b/notes.txt", "1"},
        {"Tool.app/Contents/Info.plist", "123456"},
    });
    std::error_code linkError;
    fs::create_hard_link(tree.path("a/one.jpg"), tree.path("b/same.jpg"), linkError);
    check(!linkError, "made a hard link");

    // Kept up to date through a live scan, as the app's is.
    TreeScanner scanner(testOptions());
    CategoryIndex index(scanner.arena());
    std::atomic<bool> finished{false};
    std::thread worker([&] {
        scanTree(scanner, tree);
        finished.store(true);
    });
    while (!finished.load()) index.update();
    worker.join();

    const NodeArena& arena = scanner.arena();
    check(scanner.treeIsAppendOnly(), "nothing was taken out of this tree");
    for (int m = 0; m < kSizeMetricCount; ++m) {
        for (int logical = 0; logical < 2; ++logical) {
            const SizeMetric metric = SizeMetric(m);
            const std::vector<CategoryTotal> running =
                Facets::pass(arena, &index, true, FacetSelection(), metric, logical != 0, true).totals;
            CategoryIndex fresh(arena);
            const std::vector<CategoryTotal> walked =
                Facets::pass(arena, &fresh, true, FacetSelection(), metric, logical != 0, false).totals;
            const std::string label =
                "metric " + std::to_string(m) + (logical ? " logical" : " allocated");
            check(!walked.empty(), label + ": the walk found something");
            bool same = running.size() == walked.size();
            for (size_t i = 0; same && i < running.size(); ++i) {
                same = running[i].category == walked[i].category &&
                       running[i].bytes == walked[i].bytes && running[i].count == walked[i].count;
            }
            check(same, label + ": running totals equal the walk");
        }
    }
}

// ---- Build outputs ------------------------------------------------------------

/// One example from each family of tool the category is meant to catch.
void testBuildOutputsAcrossLanguages() {
    section("build outputs across languages");
    TemporaryTree tree({
        {"web/dist/app.js", "1"},
        {"web/.next/server/page.js", "1"},
        {"py/pkg/__pycache__/mod.cpython-312.pyc", "1"},
        {"py/mypkg.egg-info/PKG-INFO", "1"},
        {"ios/DerivedData/Build/Products/App", "1"},
        {"ex/_build/dev/lib/app.beam", "1"},
        {"hs/dist-newstyle/packagedb/ghc-9.8/pkg.conf", "1"},
        {"flutter/.dart_tool/package_config.json", "1"},
        {"cpp/cmake-build-debug/main", "1"},
        {"cpp/CMakeFiles/main.dir/main.cpp.o", "1"},
        {"zig/zig-out/bin/zigapp", "1"},
        {"java/build/classes/Main.class", "1"},
        {"loose/stray.o", "1"},
        {"loose/Stale.class", "1"},
    });
    TreeScanner scanner(testOptions());
    scanTree(scanner, tree);
    const NodeArena& arena = scanner.arena();
    const std::vector<uint8_t> eff = effectiveCategories(arena);
    for (const char* name :
         {"app.js", "page.js", "mod.cpython-312.pyc", "PKG-INFO", "App", "app.beam", "pkg.conf",
          "package_config.json", "main", "main.cpp.o", "zigapp", "Main.class", "stray.o",
          "Stale.class"}) {
        checkCategory(arena, eff, name, FileCategory::BuildOutputs);
    }
}

/// A dependency's own `dist` or `build` folder is part of the dependency. Build
/// Outputs must never take files that belong to Dependencies.
void testBuildOutputFoldersInsideDependenciesStayDependencies() {
    section("build output folders inside dependencies stay dependencies");
    TemporaryTree tree({
        {"app/node_modules/react/dist/react.js", "1"},
        {"app/node_modules/esbuild/build/out.js", "1"},
        {"app/vendor/lib/build/thing.o", "1"},
        {"app/.venv/lib/site-packages/foo/__pycache__/x.pyc", "1"},
        // The other way round: a dependency folder inside build output is
        // nearer, so it still wins.
        {"app/dist/node_modules/inlined/index.js", "1"},
        // A dependency's own build folders are the dependency's.
        {"app/node_modules/native-addon/build/Release/addon.node", "1"},
        {"rust/vendor/somecrate/target/debug/libsome.rlib", "1"},
        // SwiftPM fetches packages into its build folder; those are
        // dependencies, not something this project compiled.
        {"swift/.build/checkouts/swift-argument-parser/Package.swift", "1"},
        {"swift/.build/repositories/swift-argument-parser-1a2b/HEAD", "1"},
        {"swift/.build/artifacts/sentry/Sentry.xcframework/Info.plist", "1"},
    });
    TreeScanner scanner(testOptions());
    scanTree(scanner, tree);
    const NodeArena& arena = scanner.arena();
    const std::vector<uint8_t> eff = effectiveCategories(arena);
    for (const char* name : {"react.js", "out.js", "thing.o", "x.pyc", "index.js", "addon.node",
                             "libsome.rlib", "Package.swift", "HEAD", "Info.plist"}) {
        checkCategory(arena, eff, name, FileCategory::Packages);
    }
}

/// `target` and `.build` are what the user's own build writes. Headroom files
/// them under Dependencies; here they are Build Outputs, except for what SwiftPM
/// fetched into `.build`.
void testTargetAndSwiftPMBuildAreBuildOutputs() {
    section("target and SwiftPM's .build are build outputs");
    TemporaryTree tree({
        {"rust/target/debug/rustbin", "1"},
        {"rust/target/debug/deps/libserde.rlib", "1"},
        {"java/target/classes/Main.class", "1"},
        {"swift/.build/arm64-apple-macosx/debug/App", "1"},
        {"swift/.build/checkouts/dep/Sources/dep.swift", "1"},
        // `checkouts` anywhere else is just a folder.
        {"notes/checkouts/list.txt", "1"},
    });
    TreeScanner scanner(testOptions());
    scanTree(scanner, tree);
    const NodeArena& arena = scanner.arena();
    const std::vector<uint8_t> eff = effectiveCategories(arena);
    checkCategory(arena, eff, "rustbin", FileCategory::BuildOutputs);
    checkCategory(arena, eff, "libserde.rlib", FileCategory::BuildOutputs, "crates the user compiled");
    checkCategory(arena, eff, "Main.class", FileCategory::BuildOutputs);
    checkCategory(arena, eff, "App", FileCategory::BuildOutputs);
    checkCategory(arena, eff, "dep.swift", FileCategory::Packages, "fetched by SwiftPM");
    checkCategory(arena, eff, "list.txt", FileCategory::Documents);
}

/// Inside build output, the build's own caches, logs and products are still
/// build output: only a Dependencies folder takes over there.
void testEverythingUnderABuildFolderStaysBuildOutputExceptDependencies() {
    section("everything under a build folder stays build output, except dependencies");
    TemporaryTree tree({
        {"site/.next/dev/cache/webpack/pack.gz", "1"},
        {"app/DerivedData/App/Logs/Build/log.xcactivitylog", "1"},
        {"app/DerivedData/App/Build/Products/Release/App.app/Contents/Info.plist", "1"},
        {"hs/dist-newstyle/cache/plan.json", "1"},
        {"web/dist/node_modules/bundled/index.js", "1"},
    });
    TreeScanner scanner(testOptions());
    scanTree(scanner, tree);
    const NodeArena& arena = scanner.arena();
    const std::vector<uint8_t> eff = effectiveCategories(arena);
    checkCategory(arena, eff, "pack.gz", FileCategory::BuildOutputs, "a cache inside .next");
    checkCategory(arena, eff, "log.xcactivitylog", FileCategory::BuildOutputs, "Logs inside DerivedData");
    checkCategory(arena, eff, "Info.plist", FileCategory::BuildOutputs, "an app the build produced");
    checkCategory(arena, eff, "plan.json", FileCategory::BuildOutputs);
    checkCategory(arena, eff, "index.js", FileCategory::Packages, "dependencies still win");
}

/// Likewise inside anything else already decided: a `build` folder in a cache or
/// an app bundle is that cache or that app.
void testBuildOutputFoldersYieldToOtherForcedCategories() {
    section("build output folders yield to other forced categories");
    TemporaryTree tree({
        {"Caches/tool/build/blob", "1"},
        {"Tool.app/Contents/Resources/dist/x.js", "1"},
    });
    TreeScanner scanner(testOptions());
    scanTree(scanner, tree);
    const NodeArena& arena = scanner.arena();
    const std::vector<uint8_t> eff = effectiveCategories(arena);
    checkCategory(arena, eff, "blob", FileCategory::Caches);
    checkCategory(arena, eff, "x.js", FileCategory::Apps);
}

void testBuildOutputNamesThatAreTooCommonAreLeftAlone() {
    section("build output names that are too common are left alone");
    for (const char* name : {"bin", "obj", "out", "lib", "public", "Library", "coverage", "src"}) {
        check(!buildOutputDirectory(name), std::string(name) + " is not build output");
    }
    check(buildOutputDirectory("cmake-build-release"), "cmake-build-release");
    check(buildOutputDirectory("App.app.dSYM"), "App.app.dSYM");
    check(!buildOutputDirectory("cmake-build-"), "cmake-build- with nothing after it");
    check(!buildOutputDirectory(".egg-info"), ".egg-info with nothing before it");
    // A 3D model and a D source file are not object files.
    check(fileCategory("teapot.obj") == FileCategory::Other, "teapot.obj");
    check(fileCategory("main.d") == FileCategory::Other, "main.d");
}

/// Folder names are matched as the platform's file system would match them:
/// exactly on Linux, without regard to case on Windows.
void testDirectoryNameCaseFollowsThePlatform() {
    section("directory name case follows the platform");
    FileCategory category = FileCategory::Other;
    const NameString temp = fromUtf8("Temp");
    const bool matched = Facets::categoryForDirectory(temp.data(), temp.size(), &category);
#ifdef _WIN32
    check(matched && category == FileCategory::Caches, "Temp is a cache folder on Windows");
    check(buildOutputDirectory("Build"), "Build is build output on Windows");
#else
    check(!matched, "Temp is not temp on a case-sensitive file system");
    check(!buildOutputDirectory("Build"), "Build is not build on a case-sensitive file system");
#endif
    const NameString lower = fromUtf8("temp");
    check(Facets::categoryForDirectory(lower.data(), lower.size(), &category) &&
              category == FileCategory::Caches,
          "temp is a cache folder everywhere");
}

/// A selection compares equal to another that filters the same way, which is
/// how a result is matched to what is picked by the time it arrives.
void testSelectionsCompare() {
    section("selections compare");
    check(FacetSelection() == kinds({}), "nothing picked is nothing picked, of either sort");
    check(FacetSelection() == categories({}), "and of the other");
    check(categories({FileCategory::Images}) == categories({FileCategory::Images}), "same categories");
    check(categories({FileCategory::Images}) != categories({FileCategory::Video}), "different ones");
    check(kinds({4}) != categories({FileCategory::Archives}), "a kind is not a category");
}

}  // namespace

int main() {
    FileKind::warmUp();
    testExtensionDecidesWhenNothingAboveForcesACategory();
    testForcingDirectoriesCoverTheirSubtree();
    testFilteredSizesRollUpOnlyMatchingFiles();
    testFilteringWhileTheScanIsStillRunning();
    testARefreshedFolderIsNotCountedTwice();
    testAnIndexKeptAcrossALiveScanMatchesAFreshOne();
    testClassificationMatchesPathExtension();
    testRunningTotalsEqualAWalk();
    testBuildOutputsAcrossLanguages();
    testBuildOutputFoldersInsideDependenciesStayDependencies();
    testTargetAndSwiftPMBuildAreBuildOutputs();
    testEverythingUnderABuildFolderStaysBuildOutputExceptDependencies();
    testBuildOutputFoldersYieldToOtherForcedCategories();
    testBuildOutputNamesThatAreTooCommonAreLeftAlone();
    testDirectoryNameCaseFollowsThePlatform();
    testSelectionsCompare();

    std::printf("\n%d checks, %d failed\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
