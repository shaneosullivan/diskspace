#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

#include "name_string.h"
#include "node_arena.h"

namespace diskscan {

/// Storage categories, matching the "Buckets" breakdown in the Headroom disk
/// analyzer, plus Build Outputs. A port of the Mac app's Facets.swift, which is
/// the source of truth: the same tables, the same rules, the same order.
///
/// A file's category is decided first by any *forcing* directory above it - a
/// `node_modules` tree is all Dependencies, a `Caches` tree all Caches, an `.app`
/// bundle all Applications - and only otherwise by its own extension. The nearest
/// forcing ancestor wins, so a `Caches` folder inside `node_modules` is Caches.
///
/// Build Outputs is what compilers and bundlers leave behind (`dist`,
/// `__pycache__`, `DerivedData`, `.o` files). Its folder names are common enough
/// to turn up inside packages too, so a build-output folder only counts where
/// nothing above it has already decided - `node_modules/x/dist` stays
/// Dependencies - and within one, only a Dependencies folder takes over: a
/// `cache` or `.app` inside build output is still build output.
enum class FileCategory : uint8_t {
    Images,
    Video,
    Audio,
    Documents,
    Archives,
    Code,
    Apps,
    Packages,
    BuildOutputs,
    Caches,
    Logs,
    DiskImages,
    VirtualMachines,
    AiModels,
    Databases,
    Other,
};
inline constexpr int kFileCategoryCount = 16;

/// "Images", "Source Code", "Dependencies" and so on.
const NameChar* fileCategoryTitle(FileCategory category);
/// 0x00RRGGBB. The same muted palette the Mac app and Headroom use.
uint32_t fileCategoryColour(FileCategory category);

namespace Facets {

/// The category a file's own extension puts it in, when no ancestor forces one.
///
/// The extension is whatever follows the last dot, or nothing when that dot is
/// the first or last character (`.bashrc`, `foo.`). Matched without regard to
/// ASCII case. Allocates nothing.
FileCategory categoryForFile(const NameChar* name, size_t length);

/// The category a directory forces on its subtree, if its name is one that does.
/// False when it forces nothing. A package bundle is handled separately: see
/// `isPackageDirectory`.
///
/// Compared exactly on Linux, as on the Mac. On Windows the comparison ignores
/// ASCII case, because the file system does: `Temp`, `TEMP` and `temp` are one
/// name there, and the folder that matters most - `AppData\Local\Temp` - is
/// spelled with a capital.
bool categoryForDirectory(const NameChar* name, size_t length, FileCategory* out);

/// Whether a folder name marks build output: an exact name (`build`, `dist`,
/// `target`, `.next`, ...), or one of a family - `cmake-build-<config>`,
/// `<package>.egg-info`, `<binary>.dSYM`.
bool isBuildOutputDirectory(const NameChar* name, size_t length);

/// Whether a folder holds dependencies a build tool fetched into its own build
/// folder: `checkouts`, `repositories` and `artifacts` directly under SwiftPM's
/// `.build`. Recognised only there; the names are ordinary words anywhere else.
bool isFetchedDependencyDirectory(const NameChar* name, size_t length,
                                  const NameChar* parentName, size_t parentLength);

/// Whether a directory name carries a macOS package extension (`.app`,
/// `.framework`, ...). Such a folder forces Applications. Rare off a Mac, but a
/// copied or mounted Mac tree is an ordinary thing to scan.
bool isPackageDirectory(const NameChar* name, size_t length);

}  // namespace Facets

/// Bytes and file count for one category.
struct CategoryTotal {
    FileCategory category;
    int64_t bytes;
    int64_t count;
};

/// Each node's category, worked out once per scan.
///
/// A scan only ever appends: a node keeps its name, its parent and whether it is
/// a folder from the moment it is published, and a folder refresh writes fresh
/// nodes rather than reusing old ones. So the categories already decided stay
/// right, and `update` only classifies what has been published since it last
/// ran - a refresh tick costs the new nodes, not the whole tree again. Parents
/// always sit at a lower index than their children (both scan backends see to
/// that), so one ascending pass has every parent's answer before its children
/// ask for it.
///
/// Not thread-safe: one owner calls `update`, which reads the arena concurrently
/// with the scan exactly as the window's other readers do.
class CategoryIndex {
public:
    explicit CategoryIndex(const NodeArena& arena) : arena_(arena) {}

    const NodeArena& arena() const { return arena_; }
    /// Category per node, for every node classified so far.
    const std::vector<uint8_t>& categories() const { return categories_; }
    size_t count() const { return categories_.size(); }

    /// Classifies every node published since the last call, and returns how many
    /// nodes are classified now. Callers index by node up to that count only.
    size_t update();

    /// Running totals per category over every file classified so far.
    ///
    /// A file's figures are written once, before it is published, and never
    /// change, so adding them as each file is classified gives the same totals
    /// as walking the tree - for the cost of the new files alone, where a walk
    /// costs the whole tree every time.
    ///
    /// Exact only while the tree has only ever been added to. A folder refresh
    /// or a delete takes entries out without this index hearing of it, and from
    /// then on the totals have to come from a walk: see `Facets::pass`.
    std::vector<CategoryTotal> runningTotals(SizeMetric metric, bool useLogical) const;

private:
    enum Figure { Allocated, Logical, LastMonth, LastSixMonths, SinceLastScan, kFigureCount };

    const NodeArena& arena_;
    std::vector<uint8_t> categories_;
    /// The category forced on each node from above, or kNone.
    std::vector<uint8_t> forced_;
    int64_t sums_[kFigureCount][kFileCategoryCount] = {};
    int64_t fileCounts_[kFileCategoryCount] = {};
};

/// What the left pane can filter on: nothing, a set of file kinds, or a set of
/// categories.
struct FacetSelection {
    // Not `None`: Xlib defines that as a macro.
    enum class Type { Nothing, Kinds, Categories };
    Type type = Type::Nothing;
    /// Kind ids, sorted, when `type` is Kinds.
    std::vector<int16_t> kinds;
    /// One bit per FileCategory, when `type` is Categories.
    uint32_t categories = 0;

    /// An empty selection is no filter, not a filter that matches nothing.
    bool empty() const {
        return type == Type::Nothing || (type == Type::Kinds && kinds.empty()) ||
               (type == Type::Categories && categories == 0);
    }
    bool operator==(const FacetSelection& other) const {
        if (empty() || other.empty()) return empty() == other.empty();
        return type == other.type && kinds == other.kinds && categories == other.categories;
    }
    bool operator!=(const FacetSelection& other) const { return !(*this == other); }
};

namespace Facets {

/// The result of one pass.
struct Pass {
    /// Bytes and file count per category that has any files, when asked for.
    bool hasTotals = false;
    std::vector<CategoryTotal> totals;
    /// Per-node sizes counting only the selected files, when a selection was
    /// given: a folder's figure is the total of the matching files beneath it.
    /// Sized by the node count the pass worked from.
    bool hasSizes = false;
    std::vector<int64_t> sizes;
};

/// Category totals, filtered sizes, or both.
///
/// When a walk is needed it goes down from the root through each folder's
/// children rather than across every slot in the arena, because the arena holds
/// nodes that are no longer in the tree: a folder refresh orphans the old
/// children without marking them, and their parent links still point at live
/// folders, so a flat pass would count a refreshed folder's contents twice.
/// Removed subtrees are skipped too.
///
/// Everything is bounded by one node count, taken once. A live scan keeps
/// publishing, so a child range is clipped to that count rather than to whatever
/// has been published by the time it is reached.
///
/// `appendOnly` says nothing has ever been taken out of this tree - no folder
/// refreshed, nothing deleted - which is true for the whole of a first scan.
/// Then the category totals are the index's running ones and, unless sizes are
/// wanted too, there is no walk at all.
///
/// `index` may be null only when neither totals nor a category selection is
/// asked for.
Pass pass(const NodeArena& arena, CategoryIndex* index, bool wantTotals,
          const FacetSelection& selection, SizeMetric metric, bool useLogical,
          bool appendOnly = false);

}  // namespace Facets
}  // namespace diskscan
