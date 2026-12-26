import CoreServices
import Foundation

/// When a download is finished (checked with Safari, Chrome and Firefox): only direct
/// children of the folder, temporary names skipped, size unchanged for `stableFor` seconds, no Firefox `.part`
/// sibling. Only a file that was not there before is a download: a file already known (there when watching started,
/// reported, or put there by the app) that is rewritten – saved by the app that opened it, e.g. a form filled in
/// Preview after Safari opened it – is reported as modified, and opening it (xattr writes) is not reported at all
/// (see docs/architecture.md). Pure state – the clock and the file system are passed in, so it is testable.
public struct DownloadReadiness: Sendable {
    public enum Change: Equatable, Sendable {
        /// A new file, finished downloading.
        case downloaded(String)
        /// A known file got a new size and is stable again: not a download.
        case modified(String)
    }

    public var stableFor: TimeInterval

    struct Candidate: Sendable {
        var firstSeen: Date
        var size: Int64
        var stableSince: Date
        /// False: a known file being rewritten.
        var isNew: Bool
    }

    private var pending: [String: Candidate] = [:]
    /// Files that are not new downloads (path → size): there when watching started, reported, or put there by the
    /// app (its own renames). Events without a size change (xattr writes when opened, QuickLook) are ignored; a file
    /// that disappears is forgotten, so a later download with the same name counts as new.
    private var known: [String: Int64] = [:]

    public init(stableFor: TimeInterval = 1.5) {
        self.stableFor = stableFor
    }

    public var isIdle: Bool { pending.isEmpty }

    /// A download in progress: Chrome `.crdownload`, Safari `.download` bundle (and its content), Firefox `.part`,
    /// hidden (`.com.google.Chrome.*`) and Office lock (`~$`) files.
    public static func isTemporary(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        if name.hasPrefix(".") || name.hasPrefix("~$") { return true }
        let tempExtensions: Set<String> = ["crdownload", "download", "part", "partial", "tmp"]
        if tempExtensions.contains((name as NSString).pathExtension.lowercased()) { return true }
        return path.split(separator: "/").contains { $0.hasSuffix(".download") }
    }

    /// A file-system event on a direct child of the watched folder; `size` nil = gone or not a regular file.
    public mutating func observe(_ path: String, size: Int64?, at now: Date) {
        guard !Self.isTemporary(path) else { return }
        guard let size else {
            pending[path] = nil
            known[path] = nil
            return
        }
        if var c = pending[path] {
            if c.size != size {
                c.size = size
                c.stableSince = now
            }
            pending[path] = c
        } else if let k = known[path] {
            if k != size { pending[path] = Candidate(firstSeen: now, size: size, stableSince: now, isNew: false) }
        } else {
            pending[path] = Candidate(firstSeen: now, size: size, stableSince: now, isNew: true)
        }
    }

    /// The files that became ready (downloaded or modified); they become known.
    public mutating func tick(at now: Date, size sizeOf: (String) -> Int64?,
                              hasPartSibling: (String) -> Bool) -> [Change] {
        var ready: [Change] = []
        for (path, var c) in pending {
            guard let size = sizeOf(path) else {
                pending[path] = nil
                known[path] = nil
                continue
            }
            if size != c.size {
                c.size = size
                c.stableSince = now
                pending[path] = c
                continue
            }
            guard now.timeIntervalSince(c.stableSince) >= stableFor else { continue }
            // Firefox writes "name.part" next to a 0-byte placeholder that already has the final name
            if hasPartSibling(path) {
                c.stableSince = now
                pending[path] = c
                continue
            }
            pending[path] = nil
            known[path] = size
            ready.append(c.isNew ? .downloaded(path) : .modified(path))
        }
        return ready.sorted { $0.path < $1.path }
    }

    /// A file the app itself put into the folder (e.g. renamed in place), or one that was there when watching
    /// started – not a new download.
    public mutating func markHandled(_ path: String, size: Int64) {
        pending[path] = nil
        known[path] = size
    }
}

extension DownloadReadiness.Change {
    public var path: String {
        switch self {
        case .downloaded(let p), .modified(let p): p
        }
    }
}

/// Watches a folder (FSEvents, file-level events) and reports each finished download once; files already there when
/// it starts are not downloads.
/// Known weak spot (spike): a program that writes straight to the final name and pauses longer than `stableFor`
/// gives a false "finished" – the pipeline re-checks the size before acting.
public final class DownloadWatcher: @unchecked Sendable {
    // @unchecked: all mutable state is touched only on `queue` (FSEvents and the timer both deliver there).
    public let folder: String
    private let queue = DispatchQueue(label: "tuck.download-watcher")
    private var state: DownloadReadiness
    private var stream: FSEventStreamRef?
    private var timer: DispatchSourceTimer?
    private let onReady: @Sendable (URL) -> Void
    private let onModified: (@Sendable (URL) -> Void)?

    /// `onReady`: a finished download; `onModified`: a known file rewritten (e.g. saved by the app that opened it).
    /// Both are called on a private queue.
    public init(folder: URL, stableFor: TimeInterval = 1.5, onReady: @escaping @Sendable (URL) -> Void,
                onModified: (@Sendable (URL) -> Void)? = nil) {
        // FSEvents reports real paths (/private/tmp), Foundation's symlink resolution would shorten them (/tmp)
        let p = folder.path
        if let r = realpath(p, nil) {
            self.folder = String(cString: r)
            free(r)
        } else {
            self.folder = p
        }
        state = DownloadReadiness(stableFor: stableFor)
        self.onReady = onReady
        self.onModified = onModified
    }

    deinit {
        stopOnQueue()
    }

    /// Starts watching; false if the stream could not be created.
    @discardableResult
    public func start() -> Bool {
        queue.sync {
            guard stream == nil else { return true }
            // what is there now is not a download (listed before the stream starts: a file finishing in between
            // is missed either way, the stream only reports later events)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
                let path = folder + "/" + name
                // an empty file may be Firefox's placeholder for a download still running
                if let size = Self.fileSize(path), size > 0 { state.markHandled(path, size: size) }
            }
            var context = FSEventStreamContext(
                version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil,
                copyDescription: nil)
            let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
                guard let info else { return }
                let watcher = Unmanaged<DownloadWatcher>.fromOpaque(info).takeUnretainedValue()
                let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
                watcher.handle(list.prefix(count))
            }
            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
                    | kFSEventStreamCreateFlagNoDefer)
            guard let s = FSEventStreamCreate(
                nil, callback, &context, [folder] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                0.2, flags)
            else { return false }
            FSEventStreamSetDispatchQueue(s, queue)
            guard FSEventStreamStart(s) else {
                FSEventStreamInvalidate(s)
                FSEventStreamRelease(s)
                return false
            }
            stream = s
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 0.5, repeating: 0.5)
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
            return true
        }
    }

    public func stop() {
        queue.sync { stopOnQueue() }
    }

    private func stopOnQueue() {
        timer?.cancel()
        timer = nil
        if let s = stream {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            stream = nil
        }
    }

    /// The app is about to put a file with this name and size into the folder itself (rename, undo) – do not report
    /// it. Call before the rename: its file-system event arrives later.
    public func markHandled(name: String, size: Int64) {
        let path = folder + "/" + name
        queue.sync { state.markHandled(path, size: size) }
    }

    private func handle(_ paths: some Sequence<String>) {
        let now = Date()
        for path in paths where (path as NSString).deletingLastPathComponent == folder {
            state.observe(path, size: Self.fileSize(path), at: now)
        }
    }

    private func tick() {
        guard !state.isIdle else { return }
        let ready = state.tick(at: Date(), size: Self.fileSize,
                               hasPartSibling: { FileManager.default.fileExists(atPath: $0 + ".part") })
        for change in ready {
            switch change {
            case .downloaded(let path): onReady(URL(fileURLWithPath: path))
            case .modified(let path): onModified?(URL(fileURLWithPath: path))
            }
        }
    }

    static func fileSize(_ path: String) -> Int64? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path),
              a[.type] as? FileAttributeType == .typeRegular else { return nil }
        return (a[.size] as? NSNumber)?.int64Value
    }

    private static func realPath(_ p: String) -> String {
        guard let r = realpath(p, nil) else { return p }
        defer { free(r) }
        return String(cString: r)
    }
}
