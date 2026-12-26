import Foundation
import Observation
import TuckCore

/// The downloadable naming models (`ModelCatalog`): which are on this Mac, which one is in use, and the download.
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
        /// The new version of a model could not be loaded: the old one stays.
        case unusable
        case other(String)
    }

    /// The app's own list, or a later one that came with the list of updates. nil: the app's list is missing or
    /// unreadable (a broken build).
    private(set) var catalog: ModelCatalog?
    let root: URL
    private(set) var installed: [ModelCatalog.Model] = []
    /// The model in use (UserDefaults "Model").
    private(set) var selectedID: String?
    /// The download of one model at a time.
    private(set) var download: (id: String, state: Download)?

    /// Called when the model in use changed (the app loads it).
    @ObservationIgnored var onSelect: (() -> Void)?
    /// Loads the model in a folder once; throws if it does not work on this Mac.
    @ObservationIgnored var tryOut: ((URL) async throws -> Void)?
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

    /// The accurate and the fast model: what is on offer and what is on this Mac.
    var choices: [ModelCatalog.Choice] {
        catalog?.choices(installed: installed, selected: selectedID, app: .app) ?? []
    }

    /// The models to choose from, one of each kind.
    var models: [ModelCatalog.Model] { choices.map(\.offered) }

    var hasUpdate: Bool { choices.contains(where: \.hasUpdate) }

    /// Takes over a list of models that came with the list of updates, if it is later than the present one.
    func offer(_ other: ModelCatalog) {
        guard let catalog, catalog.isReplaced(by: other) else { return }
        self.catalog = other
        refresh()
    }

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
        guard let id = selectedID, isInstalled(id) else { return nil }
        return folder(id)
    }

    func isInstalled(_ id: String) -> Bool { installed.contains { $0.id == id } }

    /// Looks for models on disk; with nothing chosen yet, an installed one is taken.
    func refresh() {
        installed = catalog?.installed(in: root) ?? []
        if selectedFolder == nil, let first = choices.lazy.compactMap(\.installed).first { setSelected(first.id) }
    }

    func select(_ model: ModelCatalog.Model) {
        guard isInstalled(model.id), selectedID != model.id else { return }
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

    /// Downloads the model and starts using it. If there is an earlier one of its kind on this Mac, that one works until
    /// the new one is ready and has been loaded once; then it is deleted (and the new one takes over if it was in use).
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
                let folder = try await downloader.download(model, source: source, into: root, progress: report)
                try await self?.finish(model, in: folder)
                self?.download = nil
            } catch ModelDownloader.Failure.cancelled {
                self?.download = nil
            } catch {
                self?.download = (model.id, .failed(Self.downloadError(error)))
            }
            self?.downloader = nil
        }
    }

    private struct Unusable: Error {}

    /// A downloaded model is put to use, in place of the earlier ones of its kind.
    private func finish(_ model: ModelCatalog.Model, in folder: URL) async throws {
        let earlier = installed.filter { $0.kind == model.kind && $0.id != model.id }
        if !earlier.isEmpty {
            do {
                try await tryOut?(folder)
            } catch {
                removeFiles(of: model.id)
                throw Unusable()
            }
        }
        refresh()
        if earlier.isEmpty || earlier.contains(where: { $0.id == selectedID }) {
            setSelected(model.id)
            onSelect?()
        }
        for m in earlier { removeFiles(of: m.id) }
        refresh()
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
        removeFiles(of: model.id)
        installed.removeAll { $0.id == model.id }
        if selectedID == model.id {
            setSelected(nil)
            refresh()  // another installed model, if any
            onSelect?()
        }
    }

    private func removeFiles(of id: String) {
        try? FileManager.default.removeItem(at: folder(id))
        try? FileManager.default.removeItem(at: root.appending(path: id + ".partial", directoryHint: .isDirectory))
    }

    private static func downloadError(_ error: Error) -> DownloadError {
        if error is Unusable { return .unusable }
        return switch error as? ModelDownloader.Failure {
        case .notEnoughSpace(let needed, let available): .notEnoughSpace(needed: needed, available: available)
        case .server(let status, _): .server(status)
        case .checksumMismatch: .damaged
        case .cancelled, nil: .other(error.localizedDescription)
        }
    }
}
