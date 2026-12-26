import Foundation
import Observation
import TuckCore

/// The downloadable naming models (ModelCatalog.json): which are on this Mac, which one is in use, and the download.
/// The models live in ~/Library/Application Support/Tuck/Models/<id>.
@MainActor @Observable
final class ModelStore {
    enum Download: Equatable {
        case running(ModelDownloader.Progress)
        case failed(DownloadError)
    }

    /// Shown by the views in the app's language.
    enum DownloadError: Equatable {
        case notEnoughSpace(needed: Int64, available: Int64)
        case server(Int)
        case damaged
        case other(String)
    }

    /// nil if the app's catalog is missing or unreadable (a broken build).
    let catalog: ModelCatalog?
    let root: URL
    private(set) var installed: Set<String> = []
    /// The model in use (UserDefaults "Model").
    private(set) var selectedID: String?
    /// The download of one model at a time.
    private(set) var download: (id: String, state: Download)?

    /// Called when the model in use changed (the app loads it).
    @ObservationIgnored var onSelect: (() -> Void)?
    @ObservationIgnored private var downloader: ModelDownloader?
    @ObservationIgnored private var downloadTask: Task<Void, Never>?

    init() {
        catalog = Bundle.main.url(forResource: "ModelCatalog", withExtension: "json").flatMap {
            try? ModelCatalog.load(from: $0)
        }
        // "ModelsFolder" (development): somewhere else than Application Support
        root = UserDefaults.standard.string(forKey: "ModelsFolder").flatMap { $0.isEmpty ? nil : $0 }
            .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            ?? URL.applicationSupportDirectory.appending(path: "Tuck/Models", directoryHint: .isDirectory)
        selectedID = UserDefaults.standard.string(forKey: "Model").flatMap { $0.isEmpty ? nil : $0 }
        refresh()
    }

    var models: [ModelCatalog.Model] { catalog?.models ?? [] }

    /// Where the files are downloaded from: the catalog's source, or "ModelSource" (development: a local server).
    var source: String? {
        UserDefaults.standard.string(forKey: "ModelSource").flatMap { $0.isEmpty ? nil : $0 } ?? catalog?.source
    }

    var canDownload: Bool { source != nil && catalog != nil }

    /// The model this Mac is suited for: the accurate one from 16 GB of memory, the fast one below.
    var recommendedKind: ModelCatalog.Model.Kind {
        ProcessInfo.processInfo.physicalMemory >= 15 << 30 ? .accurate : .fast
    }

    var recommended: ModelCatalog.Model? { models.first { $0.kind == recommendedKind } ?? models.first }

    func folder(_ id: String) -> URL { root.appending(path: id, directoryHint: .isDirectory) }

    /// The folder of the model in use, if it is on this Mac.
    var selectedFolder: URL? {
        guard let id = selectedID, installed.contains(id) else { return nil }
        return folder(id)
    }

    /// Looks for the catalog's models on disk; with nothing chosen yet, an installed one is taken.
    func refresh() {
        installed = Set(models.filter { ModelDownloader.isComplete($0, at: folder($0.id)) }.map(\.id))
        if selectedFolder == nil, let first = models.first(where: { installed.contains($0.id) }) {
            setSelected(first.id)
        }
    }

    func select(_ model: ModelCatalog.Model) {
        guard installed.contains(model.id), selectedID != model.id else { return }
        setSelected(model.id)
        onSelect?()
    }

    private func setSelected(_ id: String?) {
        selectedID = id
        UserDefaults.standard.set(id, forKey: "Model")
    }

    func isDownloading(_ model: ModelCatalog.Model) -> Bool {
        if case .running = download?.state, download?.id == model.id { return true }
        return false
    }

    var isDownloadingAny: Bool {
        if case .running = download?.state { return true }
        return false
    }

    /// Downloads the model and starts using it.
    func startDownload(_ model: ModelCatalog.Model) {
        guard let source, !isDownloadingAny else { return }
        let downloader = ModelDownloader()
        self.downloader = downloader
        download = (model.id, .running(.init(phase: .downloading, bytes: 0, total: model.totalSize)))
        let root = root
        let report: @Sendable (ModelDownloader.Progress) -> Void = { [weak self] p in
            Task { @MainActor [weak self] in self?.progressed(p, of: model.id) }
        }
        downloadTask = Task { [weak self] in
            do {
                _ = try await downloader.download(model, source: source, into: root, progress: report)
                guard let self else { return }
                self.download = nil
                self.installed.insert(model.id)
                self.setSelected(model.id)
                self.onSelect?()
            } catch ModelDownloader.Failure.cancelled {
                self?.download = nil
            } catch {
                self?.download = (model.id, .failed(Self.downloadError(error)))
            }
            self?.downloader = nil
        }
    }

    private func progressed(_ p: ModelDownloader.Progress, of id: String) {
        guard download?.id == id, case .running = download?.state else { return }  // stopped or failed meanwhile
        download = (id, .running(p))
    }

    func cancelDownload() {
        downloader?.cancel()
    }

    /// Deletes a downloaded model. If it was in use, another installed one takes over, or the app has none.
    func delete(_ model: ModelCatalog.Model) {
        try? FileManager.default.removeItem(at: folder(model.id))
        try? FileManager.default.removeItem(at: root.appending(path: model.id + ".partial", directoryHint: .isDirectory))
        installed.remove(model.id)
        if selectedID == model.id {
            setSelected(nil)
            refresh()  // another installed model, if any
            onSelect?()
        }
    }

    private static func downloadError(_ error: Error) -> DownloadError {
        switch error as? ModelDownloader.Failure {
        case .notEnoughSpace(let needed, let available): .notEnoughSpace(needed: needed, available: available)
        case .server(let status, _): .server(status)
        case .checksumMismatch: .damaged
        case .cancelled, nil: .other(error.localizedDescription)
        }
    }
}
