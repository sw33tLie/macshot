import Foundation

// MARK: - DirectorySweeper
//
// One place that knows how to walk a directory, read modification times,
// and delete files older than a TTL that pass a caller-supplied filter.
// Every cleanup we do at launch boils down to this operation — sharing
// the implementation keeps each cleaner down to declarative config.

enum DirectorySweeper {

    /// Result of a sweep, handy for logging.
    struct Result {
        var removed: Int = 0
        var bytesFreed: UInt64 = 0
    }

    /// Walk `directory` (no recursion), and delete regular files that
    /// satisfy `shouldDelete`. When `olderThan` is non-nil, files
    /// modified more recently than `now - olderThan` are skipped so
    /// in-flight writes can't get clobbered. Returns counts for logging.
    ///
    /// - Parameters:
    ///   - directory: Directory to scan. Missing directory → empty result.
    ///   - olderThan: Age gate. Pass nil to skip the age check entirely
    ///     (e.g. when using an independent signal like "orphaned from
    ///     an index file").
    ///   - shouldDelete: Filter run on the filename (last path component
    ///     only). Return true to include the file, false to leave it.
    @discardableResult
    static func sweep(directory: URL,
                      olderThan ttl: TimeInterval?,
                      now: Date = Date(),
                      shouldDelete: (String) -> Bool) -> Result {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { return Result() }

        let cutoff: Date? = ttl.map { now.addingTimeInterval(-$0) }
        var result = Result()

        for url in contents {
            guard shouldDelete(url.lastPathComponent) else { continue }
            guard let values = try? url.resourceValues(forKeys: [
                .contentModificationDateKey, .isRegularFileKey, .fileSizeKey,
            ]) else { continue }
            guard values.isRegularFile == true else { continue }
            if let cutoff = cutoff {
                guard let modified = values.contentModificationDate,
                      modified < cutoff else { continue }
            }

            let size = UInt64(values.fileSize ?? 0)
            if (try? fm.removeItem(at: url)) != nil {
                result.removed += 1
                result.bytesFreed += size
            }
        }
        return result
    }

    /// Same idea for subdirectories, which `sweep` deliberately skips. Used for
    /// the share scratch folder, where each share gets its own directory so two
    /// files with the same name can't collide.
    @discardableResult
    static func sweepDirectories(in directory: URL,
                                 olderThan ttl: TimeInterval,
                                 shouldDelete: (String) -> Bool = { _ in true }) -> Result {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { return Result() }

        let cutoff = Date().addingTimeInterval(-ttl)
        var result = Result()

        for url in contents {
            guard shouldDelete(url.lastPathComponent) else { continue }
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey]),
                  values.isDirectory == true,
                  let modified = values.contentModificationDate,
                  modified < cutoff else { continue }

            let size = directorySize(at: url)
            if (try? fm.removeItem(at: url)) != nil {
                result.removed += 1
                result.bytesFreed += size
            }
        }
        return result
    }

    private static func directorySize(at url: URL) -> UInt64 {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsSubdirectoryDescendants])) ?? []
        return contents.reduce(0) { total, file in
            total + UInt64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }
}

// MARK: - LaunchCleaner

/// One discrete cleanup task that runs at app launch. Each implementation
/// encodes a single rule ("sweep X older than Y") and nothing else —
/// add a new cleaner by conforming, then registering in `LaunchCleanup.all`.
protocol LaunchCleaner {
    /// Short name used for debug logging.
    var name: String { get }
    /// Do the work. Expected to run quickly (I/O only) and return. The
    /// caller dispatches to a background queue, so implementations are
    /// free to block.
    func sweep() -> DirectorySweeper.Result
}

// MARK: - Registry

enum LaunchCleanup {

    /// All cleaners that should run on launch. Order doesn't matter.
    /// Adding a new leak handler is a one-line addition here plus a new
    /// `LaunchCleaner`-conforming type.
    static let all: [LaunchCleaner] = [
        TmpFileCleaner(),
        EditorSourceCleaner(),
        ScratchDirectoryCleaner(),
        LegacyClipboardBackingDirectoryCleaner(),
        LegacyClipboardTmpDirectoryCleaner(),
    ]

    /// Cleaners safe to re-run while macshot stays open for hours/days so
    /// drag/share scratch files don't pile up in the sandbox container and
    /// attract macOS CacheDelete (`0xBADDD15C`) terminations.
    static let periodic: [LaunchCleaner] = [
        TmpFileCleaner(),
        ScratchDirectoryCleaner(),
    ]

    private static let periodicTimer = PeriodicSweepTimer()

    /// Disable the default on-disk URLCache so routine network requests don't
    /// accumulate purgeable files in the sandbox container's Library/Caches.
    static func configureZeroDiskURLCache(memoryCapacity: Int = 4 * 1024 * 1024) {
        URLCache.shared.removeAllCachedResponses()
        URLCache.shared = URLCache(memoryCapacity: memoryCapacity, diskCapacity: 0)
    }

    /// Run every cleaner off the main thread. Safe to call from
    /// `applicationDidFinishLaunching`.
    static func runAll() {
        run(cleaners: all)
    }

    /// Run the long-session scratch cleaners off the main thread.
    static func runPeriodicNow() {
        run(cleaners: periodic)
    }

    /// Periodically sweep expired scratch files while macshot runs in the
    /// background. Uses a 60s leeway so timers coalesce and don't wake the CPU.
    static func schedulePeriodicSweep(interval: TimeInterval = 15 * 60) {
        periodicTimer.start(interval: interval) {
            run(cleaners: periodic)
        }
    }

    static func stopPeriodicSweep() {
        periodicTimer.stop()
    }

    private static func run(cleaners: [LaunchCleaner]) {
        DispatchQueue.global(qos: .utility).async {
            for cleaner in cleaners {
                let result = cleaner.sweep()
                #if DEBUG
                if result.removed > 0 {
                    print("[\(cleaner.name)] removed \(result.removed) files, freed \(result.bytesFreed) bytes")
                }
                #endif
            }
        }
    }
}

private final class PeriodicSweepTimer: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "macshot.cleanup.periodic", qos: .utility)
    private var timer: DispatchSourceTimer?

    func start(interval: TimeInterval, action: @escaping @Sendable () -> Void) {
        guard interval > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        timer?.cancel()
        let source = DispatchSource.makeTimerSource(queue: queue)
        let repeating = DispatchTimeInterval.seconds(max(1, Int(interval.rounded())))
        source.schedule(deadline: .now() + repeating, repeating: repeating, leeway: .seconds(60))
        source.setEventHandler(handler: action)
        source.resume()
        timer = source
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        timer?.cancel()
        timer = nil
    }
}

// MARK: - Concrete cleaners

private struct EditorSourceCleaner: LaunchCleaner {
    let name = "EditorSourceCleaner"
    func sweep() -> DirectorySweeper.Result {
        // APFS clones can share blocks with the original, so a file's logical
        // size is not a meaningful estimate of reclaimed storage here.
        DirectorySweeper.Result(removed: VideoSourceSnapshot.removeAbandonedTemporaryCopies())
    }
}

/// Sweeps macshot-owned files from `NSTemporaryDirectory()` that match
/// known stale patterns — legacy UUID-named clipboard PNGs, date-named
/// captures, microphone scratch, debug logs, upload intermediates,
/// UUID-named GIF/MP4 scratch files, and macOS sandbox quarantine stubs.
///
/// Preserves:
///   - `macshot-clipboard.png` and `macshot-clipboard-recording.*`
///     (fixed paths that are always-overwritten by design).
///
/// `Recording *` files ARE swept after the 24-hour TTL — see the rationale on
/// `stalePrefixes` below. (An older version of this comment claimed they were
/// preserved, which contradicted the code.)
///
/// 24-hour TTL so in-flight operations can't get clobbered.
private struct TmpFileCleaner: LaunchCleaner {
    let name = "TmpFileCleaner"

    /// One day — long enough to cover "copied yesterday, paste today"
    /// and short enough that abandoned temporaries don't accumulate.
    private let ttl: TimeInterval = 24 * 60 * 60

    /// Filename prefixes we know are ours. The `macshot-clipboard-`
    /// prefix here is intentional to catch the *legacy* UUID-named form
    /// from pre-fix builds; the current single-file `macshot-clipboard.png`
    /// is explicitly preserved in the filter below.
    ///
    /// "Recording " is included now that every `recordingOnStop` branch
    /// either moves the file out of tmp (editor save / finder reveal) or
    /// replaces it at a fixed path (clipboard). Any `Recording *` still
    /// in tmp after 24 hours was definitely abandoned — e.g. the user
    /// cancelled the Save panel on the finder path, or the app crashed
    /// mid-editor-session before `deleteOnClose` fired.
    private let stalePrefixes: [String] = [
        "macshot-clipboard-",
        "macshot_upload_",
        "macshot_mic_",
        "macshot_cursor_debug",
        "macshot_",
        "Recording ",
    ]

    /// Extensions that, when paired with a UUID basename, are our scratch
    /// output (GIF conversion, video re-encode, copy-with-edits export —
    /// which keeps the source container, so .mov and .m4v too).
    private let uuidScratchExtensions: Set<String> = ["gif", "mp4", "mov", "m4v"]

    func sweep() -> DirectorySweeper.Result {
        return DirectorySweeper.sweep(
            directory: FileManager.default.temporaryDirectory,
            olderThan: ttl,
            shouldDelete: isStale(name:)
        )
    }

    private func isStale(name: String) -> Bool {
        // Preserve always-overwritten fixed paths.
        if name == "macshot-clipboard.png" { return false }
        if name.hasPrefix("macshot-clipboard-recording.") { return false }

        if stalePrefixes.contains(where: { name.hasPrefix($0) }) { return true }
        if isUUIDScratchFile(name: name) { return true }
        if isSandboxQuarantineFile(name: name) { return true }
        return false
    }

    /// "<UUID>.gif" / "<UUID>.mp4" — scratch tmps from GIF conversion and
    /// video re-encode paths.
    private func isUUIDScratchFile(name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        guard uuidScratchExtensions.contains(ext) else { return false }
        let base = (name as NSString).deletingPathExtension
        return UUID(uuidString: base) != nil
    }

    /// "<UUID>.gif.sb-XXXX-YYYY" — macOS sandbox write-quarantine stubs.
    /// They only appear in our container, so always safe to clean.
    private func isSandboxQuarantineFile(name: String) -> Bool {
        guard name.contains(".sb-") else { return false }
        guard let firstDot = name.firstIndex(of: ".") else { return false }
        return UUID(uuidString: String(name[..<firstDot])) != nil
    }
}

/// Sweeps everything in `tmp/macshot-share/` older than 5 minutes.
/// That subfolder is exclusively used for drag-to-Finder and
/// share-sheet scratch files whose names follow the user-configured
/// filename template (so they can't be pattern-matched reliably). The
/// 5-minute TTL is far longer than any share/drag in practice.
private struct ScratchDirectoryCleaner: LaunchCleaner {
    let name = "ScratchDirectoryCleaner"
    private let ttl: TimeInterval = 5 * 60

    func sweep() -> DirectorySweeper.Result {
        // Each share writes into its own subfolder (see TmpScratchDirectory),
        // so both loose files from older builds and those folders need sweeping.
        var result = DirectorySweeper.sweep(
            directory: TmpScratchDirectory.url,
            olderThan: ttl,
            shouldDelete: { _ in true }
        )
        let directories = DirectorySweeper.sweepDirectories(
            in: TmpScratchDirectory.url,
            olderThan: ttl
        )
        result.removed += directories.removed
        result.bytesFreed += directories.bytesFreed
        return result
    }
}

/// Sweeps the legacy clipboard backing folder from builds that put file URLs on the pasteboard.
/// The 7-day TTL matches the old retention so clipboard history entries don't break on update.
private struct LegacyClipboardBackingDirectoryCleaner: LaunchCleaner {
    let name = "LegacyClipboardBackingDirectoryCleaner"

    func sweep() -> DirectorySweeper.Result {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return DirectorySweeper.Result()
        }
        let dir = appSupport
            .appendingPathComponent("com.sw33tlie.macshot", isDirectory: true)
            .appendingPathComponent("clipboard", isDirectory: true)
        let result = DirectorySweeper.sweep(
            directory: dir,
            olderThan: 7 * 24 * 60 * 60,
            shouldDelete: { _ in true }
        )
        if let remaining = try? FileManager.default.contentsOfDirectory(atPath: dir.path), remaining.isEmpty {
            try? FileManager.default.removeItem(at: dir)
        }
        return result
    }
}

/// Sweeps the legacy `/tmp/macshot-clipboard/` folder used by older builds.
/// Keep a 24h TTL so an update/restart does not immediately break a pasteboard
/// item copied right before the app was relaunched.
private struct LegacyClipboardTmpDirectoryCleaner: LaunchCleaner {
    let name = "LegacyClipboardTmpDirectoryCleaner"
    private let ttl: TimeInterval = 24 * 60 * 60

    func sweep() -> DirectorySweeper.Result {
        return DirectorySweeper.sweep(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("macshot-clipboard"),
            olderThan: ttl,
            shouldDelete: { _ in true }
        )
    }
}
