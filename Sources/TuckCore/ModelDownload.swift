import CryptoKit
import Foundation

/// The naming models the app can download (the app's ModelCatalog.json): each file with its size and SHA-256, so a
/// download is checked byte for byte. Written by eval/tools/model_catalog.py.
public struct ModelCatalog: Codable, Sendable, Equatable {
    public struct File: Codable, Sendable, Equatable {
        public var path: String
        public var size: Int64
        public var sha256: String

        public init(path: String, size: Int64, sha256: String) {
            self.path = path
            self.size = size
            self.sha256 = sha256
        }
    }

    public struct Model: Codable, Sendable, Equatable, Identifiable {
        public enum Kind: String, Codable, Sendable {
            /// The best names (the default where memory allows).
            case accurate
            /// Smaller and quicker, for Macs with little memory; names need editing more often.
            case fast
        }

        /// The folder name, as `tuck-model.json`'s `name`.
        public var id: String
        public var kind: Kind
        /// Measured on the eval sets (train/README.md): peak memory while naming, median time per document, and the share
        /// of held-out documents whose type, title and issuer were all right.
        public var peakMemoryGB: Double
        public var msPerDocument: Int
        public var heldOutAccepted: Int
        public var files: [File]

        public var totalSize: Int64 { files.reduce(0) { $0 + $1.size } }
    }

    public static let supportedFormat = 1

    public var format: Int
    /// Where the files are: a URL template with `{id}` for the model and the file's path appended, e.g.
    /// "https://huggingface.co/<owner>/tuck-{id}/resolve/v1/" (a tag: the files the checksums were made from).
    /// nil: the models are not published.
    public var source: String?
    public var models: [Model]

    public init(format: Int = supportedFormat, source: String?, models: [Model]) {
        self.format = format
        self.source = source
        self.models = models
    }

    public static func load(from url: URL) throws -> ModelCatalog {
        try JSONDecoder().decode(ModelCatalog.self, from: Data(contentsOf: url))
    }

    /// A file's URL under `source` (a template with `{id}`).
    public static func url(of file: File, in model: Model, source: String) -> URL? {
        let base = source.replacingOccurrences(of: "{id}", with: model.id)
        let path = file.path.split(separator: "/").map {
            String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0)
        }.joined(separator: "/")
        return URL(string: (base.hasSuffix("/") ? base : base + "/") + path)
    }
}

/// Downloads a model's files into `<root>/<id>`: first into `<root>/<id>.partial` (files already there with the right
/// size and checksum are kept, so a stopped download goes on where it was), then the folder is renamed. Interrupted
/// transfers resume a few times. The only network traffic of the app: nothing about the user is sent.
public final class ModelDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    public struct Progress: Sendable, Equatable {
        public enum Phase: Sendable, Equatable { case downloading, verifying }
        public var phase: Phase
        public var bytes: Int64
        public var total: Int64

        public init(phase: Phase, bytes: Int64, total: Int64) {
            self.phase = phase
            self.bytes = bytes
            self.total = total
        }

        public var fraction: Double { total > 0 ? min(1, Double(bytes) / Double(total)) : 0 }
    }

    public enum Failure: Error, Equatable {
        case notEnoughSpace(needed: Int64, available: Int64)
        case server(status: Int, file: String)
        case checksumMismatch(file: String)
        case cancelled
    }

    private let lock = NSLock()
    private var session: URLSession!
    private var task: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<Void, Error>?
    private var destination: URL?
    private var fileFailure: Error?
    private var baseBytes: Int64 = 0
    private var total: Int64 = 0
    private var cancelled = false
    private var onProgress: (@Sendable (Progress) -> Void)?
    private var lastReport = Date.distantPast
    public var retries = 3

    public override init() {
        super.init()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }

    deinit { session.invalidateAndCancel() }

    /// Downloads and checks every file; returns `<root>/<id>`. A model already complete there is returned as is.
    public func download(_ model: ModelCatalog.Model, source: String, into root: URL,
                         progress: @escaping @Sendable (Progress) -> Void) async throws -> URL {
        let fm = FileManager.default
        let final = root.appendingPathComponent(model.id, isDirectory: true)
        let partial = root.appendingPathComponent(model.id + ".partial", isDirectory: true)
        if Self.isComplete(model, at: final) { return final }
        try fm.createDirectory(at: partial, withIntermediateDirectories: true)
        lock.withLock {
            cancelled = false
            onProgress = progress
            total = model.totalSize
            baseBytes = 0
        }

        // files kept from an earlier, stopped download
        var todo: [ModelCatalog.File] = []
        var have: Int64 = 0
        for f in model.files {
            let u = partial.appendingPathComponent(f.path)
            if Self.size(of: u) == f.size, (try? Self.sha256(of: u)) == f.sha256 { have += f.size } else { todo.append(f) }
        }
        let needed = todo.reduce(0) { $0 + $1.size }
        if let available = Self.availableSpace(at: root), available < needed + 200_000_000 {
            throw Failure.notEnoughSpace(needed: needed, available: available)
        }

        for f in todo {
            guard let url = ModelCatalog.url(of: f, in: model, source: source) else {
                throw Failure.server(status: 0, file: f.path)
            }
            let target = partial.appendingPathComponent(f.path)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: target)
            lock.withLock { baseBytes = have }
            try await fetch(url, to: target)
            guard Self.size(of: target) == f.size else { throw Failure.checksumMismatch(file: f.path) }
            have += f.size
        }

        // every file, also the kept ones: the folder is used only if all are right
        var checked: Int64 = 0
        for f in model.files {
            try checkCancelled()
            progress(Progress(phase: .verifying, bytes: checked, total: model.totalSize))
            let u = partial.appendingPathComponent(f.path)
            guard try Self.sha256(of: u) == f.sha256 else {
                try? fm.removeItem(at: u)  // downloaded again next time
                throw Failure.checksumMismatch(file: f.path)
            }
            checked += f.size
        }
        progress(Progress(phase: .verifying, bytes: model.totalSize, total: model.totalSize))
        if fm.fileExists(atPath: final.path) { try fm.removeItem(at: final) }
        try fm.moveItem(at: partial, to: final)
        return final
    }

    /// Stops the download; the files finished so far stay for the next try.
    public func cancel() {
        let t = lock.withLock { () -> URLSessionDownloadTask? in
            cancelled = true
            return task
        }
        t?.cancel()
    }

    /// All files present with the right sizes (checksums were checked when downloaded).
    public static func isComplete(_ model: ModelCatalog.Model, at folder: URL) -> Bool {
        model.files.allSatisfy { size(of: folder.appendingPathComponent($0.path)) == $0.size }
    }

    // MARK: - One file

    private func fetch(_ url: URL, to target: URL) async throws {
        var resumeData: Data?
        var attempt = 0
        while true {
            try checkCancelled()
            do {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    let t = resumeData.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: url)
                    lock.withLock {
                        continuation = c
                        destination = target
                        fileFailure = nil
                        task = t
                    }
                    t.resume()
                }
                return
            } catch {
                let ns = error as NSError
                if lock.withLock({ cancelled }) { throw Failure.cancelled }
                if error is Failure { throw error }
                attempt += 1
                guard attempt <= retries else { throw error }
                resumeData = ns.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                try await Task.sleep(for: .seconds(Double(attempt)))
            }
        }
    }

    private func checkCancelled() throws {
        if lock.withLock({ cancelled }) { throw Failure.cancelled }
    }

    /// Reported at most ten times a second (the callback comes every few kilobytes).
    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                           totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let now = Date()
        let report = lock.withLock { () -> (Progress, (@Sendable (Progress) -> Void)?)? in
            guard now.timeIntervalSince(lastReport) >= 0.1 || totalBytesWritten == totalBytesExpectedToWrite else {
                return nil
            }
            lastReport = now
            return (Progress(phase: .downloading, bytes: baseBytes + totalBytesWritten, total: total), onProgress)
        }
        if let (p, f) = report { f?(p) }
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                           didFinishDownloadingTo location: URL) {
        // the temporary file is gone after this returns: move it now
        let target = lock.withLock { destination }
        if let http = downloadTask.response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            lock.withLock { fileFailure = Failure.server(status: http.statusCode, file: target?.lastPathComponent ?? "") }
            return
        }
        guard let target else { return }
        do {
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: location, to: target)
        } catch {
            lock.withLock { fileFailure = error }
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (c, failure) = lock.withLock { () -> (CheckedContinuation<Void, Error>?, Error?) in
            let c = continuation
            continuation = nil
            self.task = nil
            return (c, fileFailure)
        }
        if let error { c?.resume(throwing: error) } else if let failure { c?.resume(throwing: failure) } else { c?.resume() }
    }

    // MARK: - Files

    static func size(of url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    /// SHA-256 of a file, read in 8 MB pieces (a model file is several GB).
    public static func sha256(of url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func availableSpace(at url: URL) -> Int64? {
        var dir = url
        while !FileManager.default.fileExists(atPath: dir.path), dir.pathComponents.count > 1 {
            dir = dir.deletingLastPathComponent()
        }
        let v = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage
    }
}
