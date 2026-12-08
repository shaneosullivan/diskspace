#include "facets.h"

#include <algorithm>
#include <initializer_list>

#include "file_kind.h"

namespace diskscan {
namespace {

constexpr uint8_t kNone = 0xFF;

/// Folder names are compared exactly on Linux, as they are on the Mac. Windows
/// file systems do not tell `Temp` from `temp`, so there they are not either.
#ifdef _WIN32
constexpr bool kFoldDirectoryCase = true;
#else
constexpr bool kFoldDirectoryCase = false;
#endif

inline NameChar lower(NameChar c) {
    return (c >= NameChar('A') && c <= NameChar('Z')) ? NameChar(c + 32) : c;
}

/// A small read-only map from names to a byte, looked up without allocating: a
/// hash of the name picks a bucket and the characters themselves are compared to
/// confirm, so a collision can never give a wrong answer.
///
/// Keys are ASCII. A name is whatever the platform stores - UTF-16 on Windows,
/// bytes on Linux - and is compared unit by unit, so a name with anything
/// outside ASCII in it simply matches nothing.
class NameTable {
public:
    struct Pair {
        const char* key;
        uint8_t value;
    };

    NameTable(std::initializer_list<Pair> pairs, bool foldCase) : foldCase_(foldCase) {
        size_t buckets = 16;
        while (buckets < pairs.size() * 4) buckets <<= 1;
        mask_ = buckets - 1;
        heads_.assign(buckets, -1);
        for (const Pair& pair : pairs) {
            Entry entry;
            for (const char* c = pair.key; *c; ++c) {
                entry.key.push_back(foldCase ? lower(NameChar(*c)) : NameChar(*c));
            }
            entry.value = pair.value;
            maxLength_ = (std::max)(maxLength_, entry.key.size());
            // Where a key appears twice the later one wins, exactly as it does
            // in Headroom's dictionary build: `ts` is Source Code, not Video.
            bool replaced = false;
            for (Entry& existing : entries_) {
                if (existing.key == entry.key) {
                    existing.value = entry.value;
                    replaced = true;
                    break;
                }
            }
            if (replaced) continue;
            const size_t bucket = size_t(hash(entry.key.data(), entry.key.size(), false)) & mask_;
            entry.next = heads_[bucket];
            heads_[bucket] = int(entries_.size());
            entries_.push_back(std::move(entry));
        }
    }

    inline bool lookup(const NameChar* p, size_t n, uint8_t* value) const {
        if (n == 0 || n > maxLength_) return false;
        for (int i = heads_[size_t(hash(p, n, foldCase_)) & mask_]; i >= 0; i = entries_[size_t(i)].next) {
            const Entry& entry = entries_[size_t(i)];
            if (entry.key.size() != n) continue;
            size_t k = 0;
            while (k < n && entry.key[k] == (foldCase_ ? lower(p[k]) : p[k])) ++k;
            if (k == n) {
                *value = entry.value;
                return true;
            }
        }
        return false;
    }

    size_t maxLength() const { return maxLength_; }

private:
    struct Entry {
        NameString key;
        uint8_t value = 0;
        int next = -1;
    };

    /// FNV-1a, optionally over the ASCII-lowercased characters.
    static inline uint64_t hash(const NameChar* p, size_t n, bool fold) {
        uint64_t h = 0xcbf29ce484222325ull;
        for (size_t i = 0; i < n; ++i) {
            h ^= uint64_t(uint32_t(fold ? lower(p[i]) : p[i]));
            h *= 0x100000001b3ull;
        }
        return h;
    }

    bool foldCase_;
    size_t mask_ = 0;
    size_t maxLength_ = 0;
    std::vector<int> heads_;
    std::vector<Entry> entries_;
};

constexpr uint8_t cat(FileCategory c) { return uint8_t(c); }

struct Tables {
    /// Extension (no dot) to category. Order matters where an extension is
    /// listed twice: the later one wins.
    NameTable extensions;
    /// Directory names that force a category on everything beneath them.
    NameTable directories;
    /// Folders that build tools write, by exact name.
    NameTable buildOutputs;
    /// What SwiftPM fetches into `.build`.
    NameTable swiftPMFetched;
    /// Directory extensions macOS treats as a single item.
    NameTable packageExtensions;

    Tables()
        : extensions(
              {
#define DS_EXT(c, e) {e, cat(FileCategory::c)}
                  // Images
                  DS_EXT(Images, "jpg"), DS_EXT(Images, "jpeg"), DS_EXT(Images, "png"),
                  DS_EXT(Images, "gif"), DS_EXT(Images, "heic"), DS_EXT(Images, "heif"),
                  DS_EXT(Images, "tiff"), DS_EXT(Images, "tif"), DS_EXT(Images, "bmp"),
                  DS_EXT(Images, "webp"), DS_EXT(Images, "svg"), DS_EXT(Images, "cr2"),
                  DS_EXT(Images, "nef"), DS_EXT(Images, "arw"), DS_EXT(Images, "dng"),
                  DS_EXT(Images, "psd"), DS_EXT(Images, "ai"), DS_EXT(Images, "sketch"),
                  DS_EXT(Images, "icns"),
                  // Video
                  DS_EXT(Video, "mp4"), DS_EXT(Video, "mov"), DS_EXT(Video, "m4v"),
                  DS_EXT(Video, "mkv"), DS_EXT(Video, "avi"), DS_EXT(Video, "wmv"),
                  DS_EXT(Video, "webm"), DS_EXT(Video, "flv"), DS_EXT(Video, "mpg"),
                  DS_EXT(Video, "mpeg"), DS_EXT(Video, "hevc"), DS_EXT(Video, "ts"),
                  // Audio
                  DS_EXT(Audio, "mp3"), DS_EXT(Audio, "aac"), DS_EXT(Audio, "m4a"),
                  DS_EXT(Audio, "wav"), DS_EXT(Audio, "flac"), DS_EXT(Audio, "aiff"),
                  DS_EXT(Audio, "aif"), DS_EXT(Audio, "ogg"), DS_EXT(Audio, "wma"),
                  DS_EXT(Audio, "opus"),
                  // Documents
                  DS_EXT(Documents, "pdf"), DS_EXT(Documents, "doc"), DS_EXT(Documents, "docx"),
                  DS_EXT(Documents, "xls"), DS_EXT(Documents, "xlsx"), DS_EXT(Documents, "ppt"),
                  DS_EXT(Documents, "pptx"), DS_EXT(Documents, "pages"),
                  DS_EXT(Documents, "numbers"), DS_EXT(Documents, "key"), DS_EXT(Documents, "txt"),
                  DS_EXT(Documents, "rtf"), DS_EXT(Documents, "md"), DS_EXT(Documents, "csv"),
                  DS_EXT(Documents, "epub"), DS_EXT(Documents, "odt"), DS_EXT(Documents, "ods"),
                  DS_EXT(Documents, "odp"),
                  // Archives
                  DS_EXT(Archives, "zip"), DS_EXT(Archives, "tar"), DS_EXT(Archives, "gz"),
                  DS_EXT(Archives, "tgz"), DS_EXT(Archives, "bz2"), DS_EXT(Archives, "xz"),
                  DS_EXT(Archives, "7z"), DS_EXT(Archives, "rar"), DS_EXT(Archives, "lz4"),
                  DS_EXT(Archives, "zst"), DS_EXT(Archives, "jar"), DS_EXT(Archives, "war"),
                  DS_EXT(Archives, "nupkg"), DS_EXT(Archives, "whl"), DS_EXT(Archives, "gem"),
                  DS_EXT(Archives, "crate"),
                  // Source code
                  DS_EXT(Code, "swift"), DS_EXT(Code, "m"), DS_EXT(Code, "mm"), DS_EXT(Code, "h"),
                  DS_EXT(Code, "c"), DS_EXT(Code, "cc"), DS_EXT(Code, "cpp"), DS_EXT(Code, "hpp"),
                  DS_EXT(Code, "cs"), DS_EXT(Code, "java"), DS_EXT(Code, "kt"),
                  DS_EXT(Code, "kts"), DS_EXT(Code, "go"), DS_EXT(Code, "rs"), DS_EXT(Code, "py"),
                  DS_EXT(Code, "rb"), DS_EXT(Code, "js"), DS_EXT(Code, "jsx"), DS_EXT(Code, "ts"),
                  DS_EXT(Code, "tsx"), DS_EXT(Code, "mjs"), DS_EXT(Code, "cjs"),
                  DS_EXT(Code, "json"), DS_EXT(Code, "yaml"), DS_EXT(Code, "yml"),
                  DS_EXT(Code, "toml"), DS_EXT(Code, "xml"), DS_EXT(Code, "html"),
                  DS_EXT(Code, "css"), DS_EXT(Code, "scss"), DS_EXT(Code, "sh"),
                  DS_EXT(Code, "zsh"), DS_EXT(Code, "sql"), DS_EXT(Code, "proto"),
                  DS_EXT(Code, "graphql"), DS_EXT(Code, "tf"), DS_EXT(Code, "dart"),
                  DS_EXT(Code, "php"), DS_EXT(Code, "lua"), DS_EXT(Code, "r"),
                  DS_EXT(Code, "scala"), DS_EXT(Code, "ex"), DS_EXT(Code, "exs"),
                  DS_EXT(Code, "hs"),
                  // Applications
                  DS_EXT(Apps, "app"), DS_EXT(Apps, "bundle"), DS_EXT(Apps, "pkg"),
                  DS_EXT(Apps, "ipa"), DS_EXT(Apps, "apk"), DS_EXT(Apps, "exe"),
                  DS_EXT(Apps, "msi"), DS_EXT(Apps, "dylib"), DS_EXT(Apps, "so"),
                  DS_EXT(Apps, "framework"), DS_EXT(Apps, "xcframework"),
                  // Logs
                  DS_EXT(Logs, "log"), DS_EXT(Logs, "crash"), DS_EXT(Logs, "diag"),
                  DS_EXT(Logs, "ips"), DS_EXT(Logs, "trace"),
                  // Disk images
                  DS_EXT(DiskImages, "dmg"), DS_EXT(DiskImages, "iso"), DS_EXT(DiskImages, "img"),
                  DS_EXT(DiskImages, "raw"), DS_EXT(DiskImages, "sparseimage"),
                  DS_EXT(DiskImages, "sparsebundle"), DS_EXT(DiskImages, "vhd"),
                  DS_EXT(DiskImages, "vhdx"), DS_EXT(DiskImages, "vdi"),
                  DS_EXT(DiskImages, "vmdk"), DS_EXT(DiskImages, "qcow2"),
                  // Virtual machines
                  DS_EXT(VirtualMachines, "vmwarevm"), DS_EXT(VirtualMachines, "pvm"),
                  DS_EXT(VirtualMachines, "utm"), DS_EXT(VirtualMachines, "vbox"),
                  // Databases
                  DS_EXT(Databases, "db"), DS_EXT(Databases, "sqlite"),
                  DS_EXT(Databases, "sqlite3"), DS_EXT(Databases, "vscdb"),
                  DS_EXT(Databases, "realm"), DS_EXT(Databases, "mdb"), DS_EXT(Databases, "ldb"),
                  DS_EXT(Databases, "sst"), DS_EXT(Databases, "db-wal"),
                  DS_EXT(Databases, "db-shm"), DS_EXT(Databases, "sqlite-wal"),
                  DS_EXT(Databases, "duckdb"), DS_EXT(Databases, "parquet"),
                  // AI models
                  DS_EXT(AiModels, "gguf"), DS_EXT(AiModels, "ggml"),
                  DS_EXT(AiModels, "safetensors"), DS_EXT(AiModels, "ckpt"),
                  DS_EXT(AiModels, "pt"), DS_EXT(AiModels, "pth"), DS_EXT(AiModels, "onnx"),
                  DS_EXT(AiModels, "mlmodel"), DS_EXT(AiModels, "mlmodelc"),
                  DS_EXT(AiModels, "mlpackage"), DS_EXT(AiModels, "tflite"),
                  DS_EXT(AiModels, "npz"),
                  // Build outputs: files that only ever come out of a compiler.
                  // Kept to extensions with no other common meaning: `.obj` is
                  // also a 3D model, `.d` a D source file, `.pdb` a protein
                  // structure, `.map` a hundred things.
                  DS_EXT(BuildOutputs, "o"), DS_EXT(BuildOutputs, "lo"),
                  DS_EXT(BuildOutputs, "gch"), DS_EXT(BuildOutputs, "pch"),
                  DS_EXT(BuildOutputs, "pyc"), DS_EXT(BuildOutputs, "pyo"),
                  DS_EXT(BuildOutputs, "class"), DS_EXT(BuildOutputs, "tsbuildinfo"),
                  DS_EXT(BuildOutputs, "beam"), DS_EXT(BuildOutputs, "hi"),
                  DS_EXT(BuildOutputs, "dyn_hi"), DS_EXT(BuildOutputs, "dyn_o"),
                  DS_EXT(BuildOutputs, "rlib"), DS_EXT(BuildOutputs, "rmeta"),
                  DS_EXT(BuildOutputs, "swiftmodule"), DS_EXT(BuildOutputs, "swiftdoc"),
                  DS_EXT(BuildOutputs, "swiftsourceinfo"),
#undef DS_EXT
              },
              true),
          directories(
              {
#define DS_DIR(c, e) {e, cat(FileCategory::c)}
                  DS_DIR(Packages, "node_modules"), DS_DIR(Packages, ".pnpm-store"),
                  DS_DIR(Packages, ".npm"), DS_DIR(Packages, ".yarn"), DS_DIR(Packages, ".cargo"),
                  DS_DIR(Packages, ".gradle"), DS_DIR(Packages, ".m2"), DS_DIR(Packages, ".nuget"),
                  DS_DIR(Packages, "Pods"),
                  // Headroom also lists SwiftPM's `.build` and Rust/Maven's
                  // `target` here. They are what the user's own build writes, so
                  // they are Build Outputs; inside a dependency they still count
                  // as that dependency.
                  DS_DIR(Packages, ".swiftpm"), DS_DIR(Packages, "vendor"),
                  DS_DIR(Packages, "site-packages"), DS_DIR(Packages, ".venv"),
                  DS_DIR(Packages, "venv"), DS_DIR(Packages, ".conda"), DS_DIR(Packages, ".gem"),
                  // Headroom lists DerivedData here; it is Xcode's build folder,
                  // so it is Build Outputs instead.
                  DS_DIR(Caches, "Caches"), DS_DIR(Caches, ".cache"), DS_DIR(Caches, "cache"),
                  DS_DIR(Caches, "CachedData"), DS_DIR(Caches, "Cache"), DS_DIR(Caches, "tmp"),
                  DS_DIR(Caches, "temp"), DS_DIR(Caches, ".Trash"),
                  DS_DIR(Logs, "Logs"), DS_DIR(Logs, "logs"), DS_DIR(Logs, "DiagnosticReports"),
                  DS_DIR(Logs, "CrashReporter"),
                  DS_DIR(VirtualMachines, "Virtual Machines.localized"),
                  DS_DIR(VirtualMachines, "Parallels"),
                  DS_DIR(Apps, "Applications"),
                  DS_DIR(VirtualMachines, "com.docker.docker"),
                  DS_DIR(VirtualMachines, "Virtual Machines"), DS_DIR(VirtualMachines, ".vmware"),
                  DS_DIR(AiModels, ".ollama"), DS_DIR(AiModels, "huggingface"),
                  DS_DIR(AiModels, ".lmstudio"),
#undef DS_DIR
              },
              kFoldDirectoryCase),
          // Each is the output or build state of a tool, not something a person
          // keeps. Left out on purpose because they mean too many other things:
          // `bin` (every `~/bin`), `obj`, `out`, `public`, `lib`, `Library`,
          // `coverage`. Gradle's `.gradle` stays in Dependencies: `~/.gradle` is
          // mostly downloaded libraries.
          buildOutputs(
              {
                  // General
                  {"build", 1}, {"dist", 1},
                  // Rust (Cargo), Maven, sbt
                  {"target", 1},
                  // SwiftPM
                  {".build", 1},
                  // Apple
                  {"DerivedData", 1},
                  // JavaScript / TypeScript frameworks and bundlers
                  {".next", 1}, {".nuxt", 1}, {".output", 1}, {".svelte-kit", 1}, {".turbo", 1},
                  {".parcel-cache", 1}, {".angular", 1}, {".docusaurus", 1},
                  {"storybook-static", 1}, {".vite", 1},
                  // Python
                  {"__pycache__", 1},
                  // Elixir
                  {"_build", 1},
                  // Haskell
                  {"dist-newstyle", 1}, {".stack-work", 1},
                  // Dart / Flutter
                  {".dart_tool", 1},
                  // Android native builds
                  {".cxx", 1}, {".externalNativeBuild", 1},
                  // Zig
                  {"zig-out", 1}, {"zig-cache", 1}, {".zig-cache", 1},
                  // Bazel
                  {"bazel-out", 1}, {"bazel-bin", 1}, {"bazel-testlogs", 1},
                  // CMake
                  {"CMakeFiles", 1},
                  // Static sites (Jekyll, Eleventy)
                  {"_site", 1},
                  // Test coverage reports
                  {"htmlcov", 1}, {".nyc_output", 1},
              },
              kFoldDirectoryCase),
          swiftPMFetched({{"checkouts", 1}, {"repositories", 1}, {"artifacts", 1}},
                         kFoldDirectoryCase),
          packageExtensions(
              {
                  {"app", 1}, {"framework", 1}, {"bundle", 1}, {"kext", 1}, {"appex", 1},
                  {"xcarchive", 1}, {"plugin", 1}, {"prefpane", 1}, {"qlgenerator", 1},
                  {"component", 1}, {"mdimporter", 1}, {"photoslibrary", 1},
                  {"musiclibrary", 1}, {"tvlibrary", 1}, {"sparsebundle", 1}, {"logicx", 1},
                  {"band", 1}, {"rtfd", 1}, {"pages", 1}, {"numbers", 1}, {"key", 1},
                  {"xcodeproj", 1}, {"xcworkspace", 1}, {"playground", 1}, {"download", 1},
              },
              true) {}
};

const Tables& tables() {
    static const Tables instance;
    return instance;
}

inline NameChar foldedDirectoryChar(NameChar c) { return kFoldDirectoryCase ? lower(c) : c; }

/// `name` starts with `prefix` and has something after it.
inline bool hasPrefix(const NameChar* name, size_t length, const char* prefix, size_t prefixLength) {
    if (length <= prefixLength) return false;
    for (size_t i = 0; i < prefixLength; ++i) {
        if (foldedDirectoryChar(name[i]) != foldedDirectoryChar(NameChar(prefix[i]))) return false;
    }
    return true;
}

/// `name` ends with `suffix` and has something before it.
inline bool hasSuffix(const NameChar* name, size_t length, const char* suffix, size_t suffixLength) {
    if (length <= suffixLength) return false;
    const size_t offset = length - suffixLength;
    for (size_t i = 0; i < suffixLength; ++i) {
        if (foldedDirectoryChar(name[offset + i]) != foldedDirectoryChar(NameChar(suffix[i]))) {
            return false;
        }
    }
    return true;
}

/// Where the extension starts, or 0 when the name has none: whatever follows
/// the last dot, unless that dot is the first or last character. A dot further
/// back than `reach` characters is not looked for.
inline size_t extensionStart(const NameChar* name, size_t length, size_t reach) {
    if (length < 2) return 0;
    size_t dot = length - 1;
    const size_t limit = length > reach ? length - reach : 0;
    while (dot > limit && name[dot] != NameChar('.')) --dot;
    if (name[dot] != NameChar('.') || dot == 0 || dot >= length - 1) return 0;
    return dot + 1;
}

}  // namespace

const NameChar* fileCategoryTitle(FileCategory category) {
    switch (category) {
        case FileCategory::Images: return DS_T("Images");
        case FileCategory::Video: return DS_T("Video");
        case FileCategory::Audio: return DS_T("Audio");
        case FileCategory::Documents: return DS_T("Documents");
        case FileCategory::Archives: return DS_T("Archives");
        case FileCategory::Code: return DS_T("Source Code");
        case FileCategory::Apps: return DS_T("Applications");
        case FileCategory::Packages: return DS_T("Dependencies");
        case FileCategory::BuildOutputs: return DS_T("Build Outputs");
        case FileCategory::Caches: return DS_T("Caches");
        case FileCategory::Logs: return DS_T("Logs");
        case FileCategory::DiskImages: return DS_T("Disk Images");
        case FileCategory::VirtualMachines: return DS_T("Virtual Machines");
        case FileCategory::AiModels: return DS_T("AI Models");
        case FileCategory::Databases: return DS_T("Databases");
        default: return DS_T("Other");
    }
}

uint32_t fileCategoryColour(FileCategory category) {
    // The same muted palette Headroom uses, so the categories read the same way
    // here as there and as on the Mac. Build Outputs is not one of Headroom's:
    // an olive that stays clear of the amber beside it and the sage of Source
    // Code.
    switch (category) {
        case FileCategory::Images: return 0xCC859E;
        case FileCategory::Video: return 0x9E80C2;
        case FileCategory::Audio: return 0x7A80C7;
        case FileCategory::Documents: return 0x6B99CC;
        case FileCategory::Archives: return 0xA88A6B;
        case FileCategory::Code: return 0x7AAD85;
        case FileCategory::Apps: return 0x66A8B8;
        case FileCategory::Packages: return 0xD69E66;
        case FileCategory::BuildOutputs: return 0x9EA357;
        case FileCategory::Caches: return 0xCC7A70;
        case FileCategory::Logs: return 0x999EA8;
        case FileCategory::DiskImages: return 0x709EA8;
        case FileCategory::VirtualMachines: return 0x85B3A3;
        case FileCategory::AiModels: return 0xD1B86B;
        case FileCategory::Databases: return 0x9475B3;
        default: return 0x8C8F99;
    }
}

namespace Facets {

FileCategory categoryForFile(const NameChar* name, size_t length) {
    const Tables& t = tables();
    // No key is longer than the table's longest, so a dot further back than
    // that cannot start a matching extension.
    const size_t start = extensionStart(name, length, t.extensions.maxLength() + 2);
    uint8_t value;
    if (start == 0 || !t.extensions.lookup(name + start, length - start, &value)) {
        return FileCategory::Other;
    }
    return FileCategory(value);
}

bool categoryForDirectory(const NameChar* name, size_t length, FileCategory* out) {
    uint8_t value;
    if (!tables().directories.lookup(name, length, &value)) return false;
    *out = FileCategory(value);
    return true;
}

bool isBuildOutputDirectory(const NameChar* name, size_t length) {
    if (length == 0) return false;
    uint8_t value;
    if (tables().buildOutputs.lookup(name, length, &value)) return true;
    // CLion's `cmake-build-<config>`, Python's `<package>.egg-info` and the
    // `.dSYM` debug-symbol bundles compilers write beside a binary.
    return hasPrefix(name, length, "cmake-build-", 12) || hasSuffix(name, length, ".egg-info", 9) ||
           hasSuffix(name, length, ".dSYM", 5);
}

bool isFetchedDependencyDirectory(const NameChar* name, size_t length, const NameChar* parentName,
                                  size_t parentLength) {
    static const char kBuild[] = ".build";
    if (length == 0 || parentLength != 6) return false;
    for (size_t i = 0; i < 6; ++i) {
        if (foldedDirectoryChar(parentName[i]) != NameChar(kBuild[i])) return false;
    }
    uint8_t value;
    return tables().swiftPMFetched.lookup(name, length, &value);
}

bool isPackageDirectory(const NameChar* name, size_t length) {
    const size_t start = extensionStart(name, length, 16);
    uint8_t value;
    return start != 0 && tables().packageExtensions.lookup(name + start, length - start, &value);
}

}  // namespace Facets

// MARK: - The index

size_t CategoryIndex::update() {
    const size_t n = arena_.count();
    const size_t start = categories_.size();
    if (n <= start) return start;
    // resize rather than reserve-and-append: growth is geometric this way, where
    // reserving exactly what each tick needs would copy the whole array on
    // every one of them.
    categories_.resize(n);
    forced_.resize(n);
    uint8_t* categories = categories_.data();
    uint8_t* forced = forced_.data();

    const uint8_t apps = cat(FileCategory::Apps);
    const uint8_t buildOutputs = cat(FileCategory::BuildOutputs);
    const uint8_t packages = cat(FileCategory::Packages);
    const uint8_t other = cat(FileCategory::Other);

    for (size_t i = start; i < n; ++i) {
        const uint8_t flags = arena_.flags[i];
        const bool isDir = (flags & NodeFlags::IsDir) != 0;
        const size_t length = arena_.nameSize(i);
        const NameChar* name = arena_.nameData(i);
        const size_t parent = i == 0 ? 0 : size_t(uint32_t(arena_.parent[i]));

        uint8_t own = kNone;
        bool yields = false;
        if (isDir && length > 0) {
            FileCategory named;
            if (Facets::isPackageDirectory(name, length)) {
                own = apps;
            } else if (Facets::categoryForDirectory(name, length, &named)) {
                own = cat(named);
            } else if (i > 0 && Facets::isFetchedDependencyDirectory(
                                    name, length, arena_.nameData(parent), arena_.nameSize(parent))) {
                own = packages;
            } else if (Facets::isBuildOutputDirectory(name, length)) {
                own = buildOutputs;
                yields = true;
            }
        }

        // Parents sit at lower indexes, so the parent is already classified.
        // (A parent index at or past this one would mean the arena broke that
        // promise; treated as nothing inherited rather than read out of order.)
        const uint8_t inherited = (i == 0 || parent >= i) ? kNone : forced[parent];

        // The nearest deciding folder wins, with two exceptions for build
        // output, both about keeping it apart from Dependencies:
        //
        // A build-output name gives way to anything decided above it. `build`
        // and `dist` are everywhere inside packages, and `node_modules/x/dist`
        // is a dependency, not something this project built.
        //
        // Under build output, only a Dependencies folder takes over. A build
        // folder's own `cache`, `tmp` and `logs`, and the `.app` it produced,
        // are all things the build made: `.next/dev/cache` belongs with `.next`.
        uint8_t f;
        if (inherited == buildOutputs) {
            f = own == packages ? packages : buildOutputs;
        } else if (own != kNone && !(yields && inherited != kNone)) {
            f = own;
        } else {
            f = inherited;
        }
        forced[i] = f;

        uint8_t category;
        if (f != kNone) {
            category = f;
        } else if (isDir) {
            category = other;
        } else {
            category = cat(Facets::categoryForFile(name, length));
        }
        categories[i] = category;

        if (!isDir && (flags & NodeFlags::IsRemoved) == 0) {
            sums_[Allocated][category] += arena_.allocated[i];
            sums_[Logical][category] += arena_.logical[i];
            sums_[LastMonth][category] += arena_.addedLastMonth[i];
            sums_[LastSixMonths][category] += arena_.addedLastSixMonths[i];
            sums_[SinceLastScan][category] += arena_.addedSinceLastScan[i];
            fileCounts_[category] += 1;
        }
    }
    return n;
}

std::vector<CategoryTotal> CategoryIndex::runningTotals(SizeMetric metric, bool useLogical) const {
    Figure figure = Allocated;
    switch (metric) {
        case SizeMetric::AddedLastMonth: figure = LastMonth; break;
        case SizeMetric::AddedLastSixMonths: figure = LastSixMonths; break;
        case SizeMetric::AddedSinceLastScan: figure = SinceLastScan; break;
        default: figure = useLogical ? Logical : Allocated; break;
    }
    std::vector<CategoryTotal> out;
    for (int c = 0; c < kFileCategoryCount; ++c) {
        if (fileCounts_[c] > 0) out.push_back({FileCategory(c), sums_[figure][c], fileCounts_[c]});
    }
    return out;
}

// MARK: - The pass

namespace Facets {
namespace {

/// The figure to attribute to one leaf, matching what the treemap draws it at.
inline int64_t leafSize(const NodeArena& arena, size_t i, SizeMetric metric, bool useLogical) {
    if (useLogical && metric == SizeMetric::Total) return arena.logical[i];
    return arena.size(metric, i);
}

}  // namespace

Pass pass(const NodeArena& arena, CategoryIndex* index, bool wantTotals,
          const FacetSelection& selection, SizeMetric metric, bool useLogical, bool appendOnly) {
    const bool filtering = !selection.empty();
    const bool byKind = filtering && selection.type == FacetSelection::Type::Kinds;
    const bool needsCategories = wantTotals || (filtering && !byKind);

    Pass result;
    result.hasTotals = wantTotals;
    result.hasSizes = filtering;
    if (needsCategories && (!index || &index->arena() != &arena)) return result;

    // One count for the whole pass. Everything below is sized and clipped by it.
    const size_t n = needsCategories ? index->update() : arena.count();
    if (n == 0) return result;

    if (wantTotals && appendOnly && !filtering) {
        result.totals = index->runningTotals(metric, useLogical);
        return result;
    }

    const uint8_t* categories = needsCategories ? index->categories().data() : nullptr;
    int64_t catBytes[kFileCategoryCount] = {};
    int64_t catCounts[kFileCategoryCount] = {};

    // Which kinds are wanted, as a table indexed by kind id.
    std::vector<uint8_t> wantedKinds;
    if (byKind) {
        wantedKinds.assign(size_t((std::max)(int(FileKind::count()), 1)), 0);
        for (int16_t kind : selection.kinds) {
            if (kind >= 0 && size_t(kind) < wantedKinds.size()) wantedKinds[size_t(kind)] = 1;
        }
    }
    const uint32_t wantedCategories = selection.categories;
    auto matches = [&](size_t i) {
        if (byKind) {
            const int16_t kind = arena.kind[i];
            return kind >= 0 && size_t(kind) < wantedKinds.size() && wantedKinds[size_t(kind)] != 0;
        }
        return ((wantedCategories >> categories[i]) & 1u) != 0;
    };

    if (filtering) result.sizes.assign(n, 0);
    int64_t* sizes = filtering ? result.sizes.data() : nullptr;

    // Depth-first, keeping the stack of folders being walked and where each is
    // up to. A folder's figure is folded into its parent when it is popped, so
    // it is complete by then.
    struct Frame {
        size_t node, next, end;
    };
    std::vector<Frame> stack;
    auto push = [&](size_t dir) {
        const size_t start = size_t(uint32_t(arena.childStart[dir]));
        const size_t count = size_t(uint32_t(arena.childCount[dir]));
        if (count == 0 || start >= n) {
            stack.push_back({dir, 0, 0});
        } else {
            stack.push_back({dir, start, (std::min)(start + count, n)});
        }
    };

    if (arena.isDirectory(0)) {
        push(0);
    } else if ((arena.flags[0] & NodeFlags::IsRemoved) == 0) {
        // A scan of a single file: the root is the only leaf there is.
        const int64_t bytes = leafSize(arena, 0, metric, useLogical);
        if (wantTotals) {
            catBytes[categories[0]] += bytes;
            catCounts[categories[0]] += 1;
        }
        if (filtering && matches(0)) sizes[0] = bytes;
    }

    while (!stack.empty()) {
        Frame& top = stack.back();
        if (top.next >= top.end) {
            const size_t done = top.node;
            stack.pop_back();
            if (filtering && !stack.empty()) sizes[stack.back().node] += sizes[done];
            continue;
        }
        const size_t c = top.next++;
        const uint8_t flags = arena.flags[c];
        if ((flags & NodeFlags::IsRemoved) != 0) continue;
        if ((flags & NodeFlags::IsDir) != 0) {
            push(c);  // invalidates `top`, which is not used again this turn
            continue;
        }
        const int64_t bytes = leafSize(arena, c, metric, useLogical);
        if (wantTotals) {
            catBytes[categories[c]] += bytes;
            catCounts[categories[c]] += 1;
        }
        if (filtering && matches(c)) {
            sizes[c] = bytes;
            sizes[top.node] += bytes;
        }
    }

    if (wantTotals) {
        for (int c = 0; c < kFileCategoryCount; ++c) {
            if (catCounts[c] > 0) result.totals.push_back({FileCategory(c), catBytes[c], catCounts[c]});
        }
    }
    return result;
}

}  // namespace Facets
}  // namespace diskscan
