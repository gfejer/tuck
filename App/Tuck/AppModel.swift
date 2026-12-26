import Foundation
import Observation
import SwiftUI
import TuckCore
import TuckInference

/// A file and the name (and folder) the app proposes for it.
struct Suggestion: Identifiable, Equatable {
    let id = UUID()
    /// The file (follows a category folder renamed for the language, like the folders below).
    var file: URL
    /// Size when the suggestion was made, updated when the app that has it open saves it meanwhile (a form filled in
    /// Preview after Safari opened it): the rename only goes ahead if it is unchanged.
    var size: Int64
    /// What the model read; nil for a file sorted by its format alone (`kind`).
    let prediction: NamingPrediction?
    let kind: FileKind
    /// Proposed name without extension (the user edits this); the extension stays.
    let proposedStem: String
    let ext: String
    let downloadDate: Date
    /// The folder the file is moved to (sorting into folders); nil: it stays in its folder.
    var destination: URL?
    /// The folder first proposed (`destination` follows the user's choice).
    var proposedDestination: URL?
    /// The model that named it (`tuck-model.json`).
    var model: String?

    /// A folder on its paths was renamed from `old` to `new` (category folders follow the language).
    mutating func relocate(from old: URL, to new: URL) {
        func moved(_ u: URL) -> URL { Filing.relocated(u, from: old, to: new) ?? u }
        file = moved(file)
        destination = destination.map(moved)
        proposedDestination = proposedDestination.map(moved)
    }

    /// Sorted by its format under the name it has: only the folder is of interest.
    var keepsName: Bool {
        let name = file.lastPathComponent as NSString
        return prediction == nil && proposedStem == name.deletingPathExtension && ext == name.pathExtension
    }

    /// For the rename log: what the app proposed, to compare with what the user kept.
    var proposal: RenameRecord.Proposal? {
        guard let prediction else { return nil }
        return RenameRecord.Proposal(name: ext.isEmpty ? proposedStem : "\(proposedStem).\(ext)",
                              folder: proposedDestination?.path, prediction: prediction, model: model)
    }
}

/// One of several files the user asked to rename at once (Finder service, drop on the icon, open panel).
struct BatchItem: Identifiable, Equatable {
    enum State: Equatable {
        case waiting
        case processing
        case ready
        /// Screenshot, photo or other picture.
        case leftAlone
        /// Nothing to name it by (see Activity.Kind.unreadable).
        case unreadable
        case failed(AppError)
        /// Renamed (nil: the name and folder were already right).
        case done(RenameRecord?)
    }

    let id = UUID()
    var file: URL
    var state = State.waiting
    var suggestion: Suggestion?
    /// The name being edited, without extension.
    var stem = ""
    var include = true
}

/// What happened to a file, for the list in the popover.
struct Activity: Identifiable {
    enum Kind {
        case renamed(RenameRecord)
        case skipped
        /// Screenshot, photo or other picture: the app leaves it alone by design.
        case leftAlone
        /// Nothing to name it by: no readable text, or the model found no title or issuer.
        case unreadable
        /// Not a document: it stays until the folder is tidied up.
        case waitsForTidying
        case failed(AppError)
    }

    let id = UUID()
    let fileName: String
    /// The file, where it was left (renames: see `record`); nil for an error that is not about a file.
    var file: URL? = nil
    var kind: Kind

    var record: RenameRecord? {
        if case .renamed(let r) = kind { return r }
        return nil
    }

    /// Where the file is now: the row opens it.
    var currentFile: URL? { record?.currentURL ?? file }
}

enum AppError: Error, Equatable {
    case fileChanged
    case nameTaken(String)
    case invalidName
    case unreadable
    case cannotWatch
    case modelNotLoaded(String)
    /// A file-system operation failed (moving, creating a folder, writing the history): the system's message.
    case operationFailed(String)

    /// Rendered by `Text`, so the popover's language applies.
    var text: LocalizedStringKey {
        switch self {
        case .fileChanged: "The file has changed or is gone."
        case .nameTaken(let name): "\(name) already exists."
        case .invalidName: "Invalid file name."
        case .unreadable: "Could not read the file."
        case .cannotWatch: "Cannot watch the Downloads folder."
        case .modelNotLoaded: "The naming model could not be loaded."
        case .operationFailed(let message): "Failed: \(message)"
        }
    }

    init(_ error: Error) {
        switch error as? FileRenamer.Failure {
        case .fileChanged: self = .fileChanged
        case .nameTaken(let name): self = .nameTaken(name)
        case .invalidName: self = .invalidName
        case nil: self = .operationFailed(error.localizedDescription)
        }
    }
}

/// How long the model stays in memory after its last use (its weights take ~3.4 GB; loading takes about a second).
enum KeepModelLoaded: Int, CaseIterable, Identifiable {
    case oneMinute = 60
    case fiveMinutes = 300
    case thirtyMinutes = 1800
    case always = 0

    var id: Int { rawValue }
    var duration: Duration? { self == .always ? nil : .seconds(rawValue) }
}

/// The app's language: the UI, the type names in file names and the names of new folders. Default: the system's.
/// A new language: a case here (in the order of the native names) and its translations in the four String Catalogs
/// (Localizable, DocTypes, Folders, ServicesMenu).
enum AppLanguage: String, CaseIterable, Identifiable {
    case system, de, en, es, fr, hu

    var id: String { rawValue }

    /// The languages the app is localized in.
    static let supported = allCases.filter { $0 != .system }.map(\.rawValue)

    /// The languages to choose from, after "System".
    static let choices = allCases.filter { $0 != .system }

    /// The language's name in itself, for the language pickers.
    var nativeName: String {
        switch self {
        case .system: "System"
        case .de: "Deutsch"
        case .en: "English"
        case .es: "Español"
        case .fr: "Français"
        case .hu: "Magyar"
        }
    }

    /// The concrete language: the first of the user's preferred languages that the app has, otherwise English.
    var resolved: String {
        guard self == .system else { return rawValue }
        for preferred in Locale.preferredLanguages {
            if let code = Locale(identifier: preferred).language.languageCode?.identifier,
               Self.supported.contains(code) {
                return code
            }
        }
        return "en"
    }
}

@MainActor @Observable
final class AppModel {
    enum Status: Equatable {
        case loading
        case ready
        /// No naming model on this Mac yet: it has to be downloaded.
        case needsModel
        case failed(AppError)
    }

    enum ModelState: Equatable {
        case loading
        case ready(String)
        case missing
        case failed(String)
    }

    /// The downloadable models and the one in use.
    let models: ModelStore
    /// Looks for a newer Tuck and newer models.
    let updates: UpdateChecker
    var hasUpdate: Bool { updates.newerVersion != nil || models.hasUpdate }

    private(set) var modelState = ModelState.loading
    /// The weights are in memory right now (they are loaded on demand and freed when idle).
    private(set) var modelInMemory = false
    private(set) var watcherFailed = false

    var status: Status {
        if watcherFailed { return .failed(.cannotWatch) }
        switch modelState {
        case .loading: return .loading
        case .ready: return .ready
        case .missing: return .needsModel
        case .failed(let message): return .failed(.modelNotLoaded(message))
        }
    }
    enum MenuBarTip {
        case livesHere
        /// The menu bar is full.
        case iconHidden
    }

    /// A hint at the top of the popover (after the welcome window, or when Tuck was opened again).
    var menuBarTip: MenuBarTip?
    /// Suggestions waiting for a decision, oldest first; the popover shows the first.
    private(set) var queue: [Suggestion] = []
    /// Files being read and named right now.
    private(set) var processing: [String] = []
    /// Newest first: this session's events, plus the latest renames from the history (undo works across launches).
    private(set) var activity: [Activity] = []
    /// Every rename in the local history, newest first (the history window).
    private(set) var renames: [RenameRecord] = []
    private(set) var watchedFolder: URL?
    var language: AppLanguage {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: "Language")
            // not before watching started: by then macOS has asked for access to Downloads (see startWatcher)
            if watcher != nil { renameCategoryFoldersToLanguage() }
        }
    }
    /// Unfold the popover when a suggestion arrives.
    var openOnSuggestion: Bool {
        didSet { UserDefaults.standard.set(openOnSuggestion, forKey: "OpenOnSuggestion") }
    }
    var keepModelLoaded: KeepModelLoaded {
        didSet {
            UserDefaults.standard.set(keepModelLoaded.rawValue, forKey: "KeepModelLoadedSeconds")
            let t = keepModelLoaded.duration
            if let managed { Task { await managed.setIdleTimeout(t) } }
        }
    }

    // Sorting into folders (settings)
    /// Move an accepted file into its category's folder.
    var sortIntoFolders: Bool {
        didSet { UserDefaults.standard.set(sortIntoFolders, forKey: "SortIntoFolders") }
    }
    var subfolderScheme: SubfolderScheme {
        didSet { UserDefaults.standard.set(subfolderScheme.rawValue, forKey: "Subfolders") }
    }
    /// The folder the sorted folders ("Documents", "Archives"…) are in; nil: the watched folder.
    private(set) var sortFolderSetting: URL?
    /// Kinds and document categories whose folder the user chose (`SortTarget.rawValue` → path).
    private(set) var categoryFolderOverrides: [String: String]
    /// Kinds and document categories whose files stay where they are.
    private(set) var disabledCategories: Set<String>

    /// The file name's parts in order (all of them); the hidden ones are left out. The title is always in.
    private(set) var nameOrder: [NamePart]
    private(set) var hiddenNameParts: Set<NamePart>

    /// Files to rename at once (the batch window), in the order they came.
    var batch: [BatchItem] = []
    /// Sort the batch's files into folders. It starts on (with `sortIntoFolders`) only when every file is a download
    /// (in the watched folder): files handed over from elsewhere stay where they are, unless the user switches it on –
    /// then they are sorted where they are (`sortBase`).
    private(set) var batchSorting = true
    /// The user switched `batchSorting` in this batch: files added later do not change it.
    @ObservationIgnored private var batchSortingChosen = false

    /// The watched folder is being listed for tidying up.
    private(set) var isTidying = false

    /// Called after the queue changed (`true`: a suggestion was added).
    @ObservationIgnored var onQueueChange: ((Bool) -> Void)?
    @ObservationIgnored var openSettings: (() -> Void)?
    /// The settings page with the updates.
    @ObservationIgnored var openUpdates: (() -> Void)?
    @ObservationIgnored var openHistory: (() -> Void)?
    /// The welcome window with the model download.
    @ObservationIgnored var openWelcome: (() -> Void)?
    @ObservationIgnored var openBatch: (() -> Void)?
    @ObservationIgnored var closeBatch: (() -> Void)?
    /// Asks for files with an open panel and adds them to the batch.
    @ObservationIgnored var chooseFiles: (() -> Void)?
    @ObservationIgnored private var batchTask: Task<Void, Never>?
    @ObservationIgnored private var managed: ManagedNamingModel?
    @ObservationIgnored private var watcher: DownloadWatcher?
    @ObservationIgnored private var watcherStart: Task<Void, Never>?
    @ObservationIgnored private let extractor = TextExtractor()
    @ObservationIgnored private let history = RenameHistory(
        url: URL.applicationSupportDirectory.appending(path: "Tuck/renames.jsonl"))

    /// The popover shows this many recent events (renames and the rest); the history window shows every rename.
    static let popoverItems = 6
    private static let maxActivity = 50

    init() {
        models = ModelStore()
        updates = UpdateChecker(models: models)
        language = UserDefaults.standard.string(forKey: "Language").flatMap(AppLanguage.init) ?? .system
        openOnSuggestion = UserDefaults.standard.object(forKey: "OpenOnSuggestion") as? Bool ?? true
        // integer(forKey:) also reads a "-KeepModelLoadedSeconds 60" launch argument (a string)
        keepModelLoaded = UserDefaults.standard.object(forKey: "KeepModelLoadedSeconds") == nil ? .fiveMinutes
            : KeepModelLoaded(rawValue: UserDefaults.standard.integer(forKey: "KeepModelLoadedSeconds")) ?? .fiveMinutes
        let d = UserDefaults.standard
        Self.updateFolderSettings(d)
        sortIntoFolders = d.object(forKey: "SortIntoFolders") == nil ? true : d.bool(forKey: "SortIntoFolders")
        subfolderScheme = d.string(forKey: "Subfolders").flatMap(SubfolderScheme.init) ?? .none
        sortFolderSetting = d.string(forKey: "SortFolder").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        categoryFolderOverrides = d.dictionary(forKey: "CategoryFolders") as? [String: String] ?? [:]
        disabledCategories = Set(d.stringArray(forKey: "DisabledCategories") ?? [])
        let order = (d.stringArray(forKey: "NameOrder") ?? []).compactMap(NamePart.init)
        nameOrder = Set(order) == Set(NamePart.allCases) && order.count == NamePart.allCases.count
            ? order : NamePart.defaultOrder
        hiddenNameParts = Set((d.stringArray(forKey: "HiddenNameParts") ?? []).compactMap(NamePart.init))
            .subtracting([.title])
        activity = history.records.suffix(Self.popoverItems).reversed().map {
            Activity(fileName: $0.originalName, kind: .renamed($0))
        }
        renames = history.records.reversed()
        models.onSelect = { [weak self] in self?.loadModel() }
        models.tryOut = { [weak self] in try await self?.tryOut($0) }
    }

    var locale: Locale { Locale(identifier: language.resolved) }

    /// The language's .lproj, for strings that AppKit shows (menus, window titles) – SwiftUI views use `locale`.
    var languageBundle: Bundle {
        Bundle.main.path(forResource: language.resolved, ofType: "lproj").flatMap(Bundle.init(path:)) ?? .main
    }

    // MARK: - Folders (settings)

    /// A model folder chosen by hand (Settings › Model › Other model folder, or `defaults write app.tuck.Tuck
    /// ModelDirectory <dir>`): used instead of the downloaded models, e.g. one built in the repository.
    var modelDirectoryOverride: URL? {
        guard let p = UserDefaults.standard.string(forKey: "ModelDirectory"), !p.isEmpty else { return nil }
        return URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
    }

    /// The model in use: the hand-picked folder, otherwise the downloaded model chosen in the settings. nil: none yet.
    var modelDirectory: URL? { modelDirectoryOverride ?? models.selectedFolder }

    /// Default: Downloads.
    var watchedFolderSetting: URL {
        if let p = UserDefaults.standard.string(forKey: "WatchFolder") {
            return URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
        }
        return URL.downloadsDirectory
    }

    /// nil: back to Downloads.
    func setWatchedFolder(_ url: URL?) {
        UserDefaults.standard.set(url?.path, forKey: "WatchFolder")
        startWatcher()
    }

    /// nil: back to the default location.
    func setModelDirectory(_ url: URL?) {
        UserDefaults.standard.set(url?.path, forKey: "ModelDirectory")
        loadModel()
    }

    // MARK: - File name

    /// Assembles names from the parts the user chose, in their order.
    var namer: FileNamer { FileNamer(parts: nameOrder.filter { !hiddenNameParts.contains($0) }) }

    var isDefaultNameTemplate: Bool { nameOrder == NamePart.defaultOrder && hiddenNameParts.isEmpty }

    /// Moves a part one place earlier (-1) or later (+1).
    func moveNamePart(_ part: NamePart, by offset: Int) {
        guard let i = nameOrder.firstIndex(of: part), nameOrder.indices.contains(i + offset) else { return }
        nameOrder.swapAt(i, i + offset)
        saveNameTemplate()
    }

    /// The title cannot be left out: without it most names would collide.
    func setNamePart(_ part: NamePart, shown: Bool) {
        guard part != .title else { return }
        if shown { hiddenNameParts.remove(part) } else { hiddenNameParts.insert(part) }
        saveNameTemplate()
    }

    func resetNameTemplate() {
        nameOrder = NamePart.defaultOrder
        hiddenNameParts = []
        saveNameTemplate()
    }

    private func saveNameTemplate() {
        UserDefaults.standard.set(nameOrder.map(\.rawValue), forKey: "NameOrder")
        UserDefaults.standard.set(hiddenNameParts.map(\.rawValue).sorted(), forKey: "HiddenNameParts")
    }

    /// A sample name with the current settings (for the settings' preview), in the app's language.
    var exampleFileName: String {
        let bundle = languageBundle
        let sample = NamingPrediction(docType: "invoice",
                                      title: String(localized: "Electricity", bundle: bundle,
                                                    comment: "Sample document title in the file name preview"),
                                      issuer: String(localized: "Acme Energy", bundle: bundle,
                                                     comment: "Sample issuer (a made-up company) in the file name preview"))
        return namer.fileName(for: sample, typeName: DocTypeNames.name("invoice", language: language.resolved),
                              downloadDate: Date(), originalName: "sample.pdf")
    }

    // MARK: - Sorting into folders

    /// The folder the category folders are in (default: the watched folder).
    var sortFolder: URL { sortFolderSetting ?? watchedFolder ?? watchedFolderSetting }

    /// nil: back to the watched folder.
    func setSortFolder(_ url: URL?) {
        UserDefaults.standard.set(url?.path, forKey: "SortFolder")
        sortFolderSetting = url
    }

    /// Once, for settings saved by the first versions: they had 8 document categories, some of them split since, and
    /// sorted by issuer by default – now an experiment to be chosen anew.
    private static func updateFolderSettings(_ d: UserDefaults) {
        guard d.integer(forKey: "FolderSettingsVersion") < 2 else { return }
        if let folders = d.dictionary(forKey: "CategoryFolders") as? [String: String] {
            d.set(DocCategory.migrated(folders), forKey: "CategoryFolders")
        }
        if let off = d.stringArray(forKey: "DisabledCategories") {
            let migrated = DocCategory.migrated(Dictionary(off.map { ($0, true) }, uniquingKeysWith: { a, _ in a }))
            d.set(migrated.keys.sorted(), forKey: "DisabledCategories")
        }
        if d.string(forKey: "Subfolders") == SubfolderScheme.issuer.rawValue { d.removeObject(forKey: "Subfolders") }
        d.set(2, forKey: "FolderSettingsVersion")
    }

    func isEnabled(_ t: some SortTarget) -> Bool { !disabledCategories.contains(t.rawValue) }

    func setEnabled(_ t: some SortTarget, _ on: Bool) {
        if on { disabledCategories.remove(t.rawValue) } else { disabledCategories.insert(t.rawValue) }
        UserDefaults.standard.set(disabledCategories.sorted(), forKey: "DisabledCategories")
    }

    /// nil: back to the default folder.
    func setFolder(_ t: some SortTarget, _ url: URL?) {
        categoryFolderOverrides[t.rawValue] = url?.path
        UserDefaults.standard.set(categoryFolderOverrides, forKey: "CategoryFolders")
    }

    func hasFolderOverride(_ t: some SortTarget) -> Bool { categoryFolderOverrides[t.rawValue] != nil }

    /// The folder of a kind or a document category: the one the user chose, or its name in `sortFolder` – a document
    /// category's in the Documents folder there ("Downloads/Documents/Travel"). A folder the app has sorted into under
    /// another language's name is kept, so switching the language does not start a second folder.
    /// `base`: a file sorted where it is (see `sortBase`) – the folders chosen in Settings do not apply, and document
    /// categories go right there, without a Documents folder.
    func folder(of t: some SortTarget, base: URL? = nil) -> URL {
        if base == nil, let p = categoryFolderOverrides[t.rawValue] { return URL(fileURLWithPath: p, isDirectory: true) }
        let names = folderNames(t)
        // sorting into ~/Documents: no Documents folder inside it
        if base == nil, t as? FileKind == .documents, names.contains(sortFolder.lastPathComponent) { return sortFolder }
        let parent = base ?? (t is DocCategory ? folder(of: FileKind.documents) : sortFolder)
        return Filing.categoryFolder(in: parent, names: names, isOurs: { history.hasSorted(into: $0) })
    }

    /// The folder's names, the app's language first (an existing folder under another language's name wins).
    private func folderNames(_ t: some SortTarget) -> [String] {
        let current = language.resolved
        return ([current] + AppLanguage.supported.filter { $0 != current }).map { FolderNames.name(t, language: $0) }
    }

    /// Where the folders for `file` are. nil: the sort folder with the folders chosen in Settings – for a file in the
    /// watched folder (a download) and one already in those folders. Any other file is sorted where it is: next to it,
    /// or next to the sorted folder it is in, instead of being carried off to Downloads.
    func sortBase(for file: URL) -> URL? {
        let f = file.deletingLastPathComponent()
        if isWatched(f) || FileKind.allCases.contains(where: { Filing.isInside(f, folder(of: $0)) })
            || DocCategory.allCases.contains(where: { Filing.isInside(f, folder(of: $0)) }) {
            return nil
        }
        // Not the Documents folder's name: there is none in a folder sorted in place, and ~/Documents has that name.
        let kinds = FileKind.allCases.filter { $0 != .documents }
        return Filing.localBase(for: file, categoryNames: kinds.flatMap(folderNames)
                                + DocCategory.allCases.flatMap(folderNames))
    }

    /// The sorted folders follow the language: one found under another language's name (`Study` after switching to
    /// Hungarian) is renamed (`Tanulás`), so the names do not mix and no second folder starts. Only in the sort folder,
    /// not the folders chosen in Settings, only folders the app has sorted into (a "Code" folder of the user's own keeps
    /// its name), and nothing is merged (`Filing.languageRenames`). The rename history, the
    /// waiting suggestions and the batch follow the move, so undo and renaming still find the files.
    func renameCategoryFoldersToLanguage() {
        renameFoldersToLanguage(FileKind.allCases, in: sortFolder)
        renameFoldersToLanguage(DocCategory.allCases, in: folder(of: FileKind.documents))  // under its new name
    }

    private func renameFoldersToLanguage(_ targets: [some SortTarget], in parent: URL) {
        let names = targets.filter { !hasFolderOverride($0) }.map { folderNames($0) }
        for move in Filing.languageRenames(in: parent, names: names) where history.hasSorted(into: move.from) {
            do {
                try FileManager.default.moveItem(at: move.from, to: move.to)
            } catch {
                debugLog("folder not renamed: \(move.from.lastPathComponent) → \(move.to.lastPathComponent): \(error)")
                continue
            }
            folderRenamed(from: move.from, to: move.to)
        }
    }

    private func folderRenamed(from old: URL, to new: URL) {
        do {
            try history.relocate(from: old, to: new)
        } catch {
            debugLog("rename history not updated: \(error)")
        }
        renames = history.records.reversed()
        for i in activity.indices {
            if case .renamed(let r) = activity[i].kind, let moved = r.relocated(from: old, to: new) {
                activity[i].kind = .renamed(moved)
            }
            if let f = activity[i].file { activity[i].file = Filing.relocated(f, from: old, to: new) ?? f }
        }
        for i in queue.indices { queue[i].relocate(from: old, to: new) }
        for i in batch.indices {
            batch[i].file = Filing.relocated(batch[i].file, from: old, to: new) ?? batch[i].file
            batch[i].suggestion?.relocate(from: old, to: new)
            if case .done(let r?) = batch[i].state, let moved = r.relocated(from: old, to: new) {
                batch[i].state = .done(moved)
            }
        }
    }

    /// The folder's default name in the app's language.
    func title(of t: some SortTarget) -> String { FolderNames.name(t, language: language.resolved) }

    /// Where `file` goes in document category `c`, with its issuer or year subfolder.
    func destination(for prediction: NamingPrediction, in c: DocCategory, downloadDate: Date, file: URL) -> URL {
        Filing.folder(for: prediction, in: folder(of: c, base: sortBase(for: file)), scheme: subfolderScheme,
                      downloadDate: downloadDate)
    }

    /// The default destination: nil if the file stays (sorting off, or off for this kind or category).
    func defaultDestination(for prediction: NamingPrediction?, kind: FileKind, downloadDate: Date, sorting: Bool,
                            file: URL) -> URL? {
        guard sorting, isEnabled(kind) else { return nil }
        guard kind == .documents else { return folder(of: kind, base: sortBase(for: file)) }
        let prediction = prediction ?? NamingPrediction(docType: "other")
        guard let c = DocCategory(fileName: file.lastPathComponent) ?? DocCategory(docType: prediction.docType),
              isEnabled(c) else { return nil }
        return destination(for: prediction, in: c, downloadDate: downloadDate, file: file)
    }

    /// A folder as the user reads it: "Downloads › Invoices › MVM" inside the sort folder, otherwise "~/…".
    func displayPath(_ url: URL) -> String {
        let base = sortFolder.standardizedFileURL.path
        let p = url.standardizedFileURL.path
        if p == base || p.hasPrefix(base + "/") {
            let rest = p.dropFirst(base.count).split(separator: "/").map(String.init)
            return ([FileManager.default.displayName(atPath: base)] + rest).joined(separator: " › ")
        }
        return (p as NSString).abbreviatingWithTildeInPath
    }

    // MARK: - Pipeline

    /// Watching starts at once; downloads that finish while the model loads wait for it.
    func start() {
        loadModel()
        startWatcher()
        updates.start()
    }

    /// Loads a downloaded model once, before it replaces an earlier one.
    private func tryOut(_ folder: URL) async throws {
        await managed?.unload()  // two of them at once could be too much for the memory
        let m = try ManagedNamingModel(directory: folder, idleTimeout: nil, prefillStepSize: Self.prefillStepSize)
        try await m.preload()
        await m.unload()
    }

    /// Checks the model directory (cheap: tuck-model.json); the weights load on the first download.
    private func loadModel() {
        if let old = managed { Task { await old.unload() } }
        managed = nil
        modelInMemory = false
        guard let modelDirectory else {
            modelState = .missing
            return
        }
        do {
            let m = try ManagedNamingModel(directory: modelDirectory, idleTimeout: keepModelLoaded.duration,
                                           prefillStepSize: Self.prefillStepSize)
            managed = m
            modelState = .ready(m.descriptor.name)
            Task {
                await m.setOnLoadedChange { loaded in
                    Task { @MainActor [weak self] in
                        guard self?.managed === m else { return }
                        self?.modelInMemory = loaded
                    }
                }
            }
        } catch {
            modelState = .failed(String(describing: error))
            debugLog("model not usable: \(error)")
        }
    }

    /// Tokens per prefill forward (nil: MLX's default, 512).
    static let prefillStepSize: Int? = nil

    private func startWatcher() {
        watcherStart?.cancel()
        watcher?.stop()
        watcher = nil
        watcherFailed = false
        let folder = watchedFolderSetting
        watchedFolder = folder
        let watcher = DownloadWatcher(folder: folder) { url in
            Task { @MainActor [weak self] in await self?.process(url) }
        } onModified: { url in
            Task { @MainActor [weak self] in self?.fileModified(url) }
        }
        watcherStart = Task { [weak self] in
            // Not on the main thread: the first listing of a protected folder (Downloads, Documents…) blocks until
            // the user answers macOS's access prompt, and an app with a blocked main thread "is not responding" –
            // on first launch the welcome window would not even show. A GCD thread, not the cooperative pool: the
            // wait has no upper bound.
            let started = await withCheckedContinuation { done in
                DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: watcher.start()) }
            }
            guard let self, !Task.isCancelled else {
                watcher.stop()  // another folder was chosen meanwhile
                return
            }
            watcherFailed = !started
            if started {
                self.watcher = watcher
                renameCategoryFoldersToLanguage()  // the language may have changed since the last launch
            }
        }
    }

    /// A finished download: its suggestion goes to the popover's queue.
    private func process(_ url: URL) async {
        let name = url.lastPathComponent
        processing.append(name)
        defer { processing.removeAll { $0 == name } }
        // Only a document (or a picture, which may be a photographed one) is worth interrupting for; the rest waits for
        // tidying up: an installer or an archive is usually opened right after the download.
        if let kind = FileKind(url: url), !Self.isRead(kind, url) {
            log(Activity(fileName: name, file: url, kind: .waitsForTidying))
            return
        }
        guard managed != nil else { return }  // the status line shows why
        switch await proposeByContent(url, sorting: sortIntoFolders) {
        case .suggestion(var s):
            s.size = FileRenamer.fileSize(url) ?? s.size  // saved while it was being named
            queue.append(s)
            onQueueChange?(true)
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "DebugAutoAccept") { accept(s, stem: s.proposedStem) }
            #endif
        case .leftAlone:
            log(Activity(fileName: name, file: url, kind: .leftAlone))
        case .unreadable:
            log(Activity(fileName: name, file: url, kind: .unreadable))
        case .failed(let e):
            log(Activity(fileName: name, file: url, kind: .failed(e)))
        case .gone:
            break
        }
    }

    /// A known file in the watched folder was saved (e.g. by the app that opened it): a suggestion waiting for it
    /// keeps its name, with the new size.
    private func fileModified(_ url: URL) {
        guard let size = FileRenamer.fileSize(url) else { return }
        for i in queue.indices where queue[i].file.standardizedFileURL == url.standardizedFileURL {
            queue[i].size = size
        }
        for i in batch.indices where batch[i].suggestion?.file.standardizedFileURL == url.standardizedFileURL {
            batch[i].suggestion?.size = size
        }
    }

    private enum Proposal {
        case suggestion(Suggestion)
        case leftAlone
        case unreadable
        case failed(AppError)
        /// The file disappeared before it was read.
        case gone
    }

    /// The model reads documents and pictures. An e-book is named by its own title page.
    private static func isRead(_ kind: FileKind, _ url: URL) -> Bool {
        (kind == .documents && DocCategory(fileName: url.lastPathComponent) == nil) || kind == .images
    }

    /// Names one file of the batch. What the model does not read or cannot name is sorted by its format.
    private func proposeForBatch(_ url: URL, sorting: Bool) async -> Proposal {
        guard let kind = FileKind(url: url) else { return .unreadable }
        guard Self.isRead(kind, url) else { return await proposeByFormat(url, kind: kind, sorting: sorting) }
        let proposal = await proposeByContent(url, sorting: sorting)
        switch proposal {
        case .leftAlone, .unreadable: return await proposeByFormat(url, kind: kind, sorting: sorting)
        case .suggestion, .failed, .gone: return proposal
        }
    }

    /// The folder of the file's kind and, if the file carries a better name than its own (`EmbeddedName`), that name.
    private func proposeByFormat(_ url: URL, kind: FileKind, sorting: Bool) async -> Proposal {
        guard let size = FileRenamer.fileSize(url) else { return .gone }
        let (embedded, date) = await Task.detached(priority: .userInitiated) {
            (EmbeddedName.stem(for: url), FileMetadata(url: url).downloadDate ?? Date())
        }.value
        let destination = defaultDestination(for: nil, kind: kind, downloadDate: date, sorting: sorting, file: url)
        let name = url.lastPathComponent as NSString
        return .suggestion(Suggestion(file: url, size: size, prediction: nil, kind: kind,
                                      proposedStem: embedded ?? name.deletingPathExtension, ext: name.pathExtension,
                                      downloadDate: date, destination: destination, proposedDestination: destination))
    }

    /// Reads the file and has the model name it.
    private func proposeByContent(_ url: URL, sorting: Bool) async -> Proposal {
        let name = url.lastPathComponent
        guard let managed else { return .failed(.modelNotLoaded("")) }
        guard let size = FileRenamer.fileSize(url) else { return .gone }
        let metadata = FileMetadata(url: url)
        // only files whose content can be read
        guard let extracted = await extractor.extract(url), extracted.isReadable else { return .unreadable }
        let result: NamingResult
        do {
            result = try await managed.name(NamingInput(metadata: metadata, extracted: extracted))
        } catch {
            debugLog("naming failed: \(name): \(error)")
            if await !managed.isLoaded, self.managed === managed {
                modelState = .failed(String(describing: error))  // the weights could not be loaded
            }
            return .failed(.unreadable)
        }
        guard !NamingContract.shared.skipDocTypes.contains(result.prediction.docType) else { return .leftAlone }
        guard result.prediction.isInformative else { return .unreadable }
        let date = metadata.downloadDate ?? Date()
        let typeName = DocTypeNames.name(result.prediction.docType, language: language.resolved)
        let stem = namer.stem(for: result.prediction, typeName: typeName, downloadDate: date)
        // a photographed invoice is a document, whatever its format
        let destination = defaultDestination(for: result.prediction, kind: .documents, downloadDate: date,
                                             sorting: sorting, file: url)
        debugLog("suggestion: \(name) → \(stem) [\(destination.map(displayPath) ?? "in place")] "
                 + "(\(Int(result.milliseconds)) ms)")
        return .suggestion(Suggestion(file: url, size: size, prediction: result.prediction, kind: .documents,
                                      proposedStem: stem, ext: FileNamer.fileExtension(of: name), downloadDate: date,
                                      destination: destination, proposedDestination: destination,
                                      model: managed.descriptor.name))
    }

    // MARK: - Decisions

    func accept(_ s: Suggestion, stem: String) {
        guard !FileNamer.clean(stem).isEmpty else { return }
        let original = s.file.lastPathComponent
        switch perform(s, stem: stem) {
        case .success(let record?): log(Activity(fileName: original, kind: .renamed(record)))
        case .success(nil): break
        case .failure(let e): log(Activity(fileName: original, file: s.file, kind: .failed(e)))
        }
        remove(s)
    }

    /// Renames (and moves) the suggestion's file and records it for undo. nil: the name and folder were already right.
    private func perform(_ s: Suggestion, stem: String) -> Result<RenameRecord?, AppError> {
        let clean = FileNamer.clean(stem)
        guard !clean.isEmpty else { return .failure(.invalidName) }
        let original = s.file.lastPathComponent as NSString
        let newName = stem == original.deletingPathExtension && s.ext == original.pathExtension ? original as String
            : s.ext.isEmpty ? clean : "\(clean).\(s.ext)"
        let folder = s.file.deletingLastPathComponent()
        let target = s.destination.flatMap { FileRenamer.isSameFolder($0, folder) ? nil : $0 }
        do {
            guard let name = try FileRenamer.plan(s.file, to: newName, in: target) else { return .success(nil) }
            if isWatched(target ?? folder) {
                watcher?.markHandled(name: name, size: s.size)  // the rename is not a new download
            }
            let renamed = try FileRenamer.rename(s.file, to: name, in: target, expectedSize: s.size)
            let record = RenameRecord(folder: folder.path, originalName: s.file.lastPathComponent,
                                      newName: renamed.lastPathComponent, newFolder: target?.path, size: s.size,
                                      proposal: s.proposal)
            try history.append(record)
            renames.insert(record, at: 0)
            return .success(record)
        } catch {
            return .failure(AppError(error))
        }
    }

    private func isWatched(_ folder: URL) -> Bool {
        guard let watchedFolder else { return false }
        return FileRenamer.isSameFolder(folder, watchedFolder)
    }

    func skip(_ s: Suggestion) {
        log(Activity(fileName: s.file.lastPathComponent, file: s.file, kind: .skipped))
        remove(s)
    }

    /// The popover's suggestion goes to another folder (nil: it stays in its folder).
    func setDestination(_ url: URL?, for id: Suggestion.ID) {
        guard let i = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[i].destination = url
    }

    func undo(_ a: Activity) {
        if case .renamed(let r) = a.kind { undo(r) }
    }

    func undo(_ r: RenameRecord) {
        guard !r.undone else { return }
        do {
            if isWatched(URL(fileURLWithPath: r.folder)) {  // it may have been saved since (undo allows that)
                watcher?.markHandled(name: r.originalName, size: FileRenamer.fileSize(r.renamedURL) ?? r.size)
            }
            try history.undo(r)
            var done = r
            done.undone = true
            replace(done)
        } catch {
            log(Activity(fileName: r.newName, file: r.currentURL, kind: .failed(AppError(error))))
        }
    }

    /// Removes one entry; a rename is also removed from the history (it can no longer be undone).
    func removeActivity(_ a: Activity) {
        if case .renamed(let r) = a.kind {
            remove(r)
        } else {
            activity.removeAll { $0.id == a.id }
        }
    }

    /// Removes a rename from the history, the list and the history window. The file stays as it is.
    func remove(_ r: RenameRecord) {
        do {
            try history.remove(id: r.id)
            renames.removeAll { $0.id == r.id }
            activity.removeAll { $0.record?.id == r.id }
        } catch {
            log(Activity(fileName: history.url.lastPathComponent, kind: .failed(AppError(error))))
        }
    }

    /// Empties the list and deletes the local rename history (file names are personal data). The files stay.
    func clearActivity() {
        do {
            try history.clear()
            activity.removeAll()
            renames.removeAll()
        } catch {
            log(Activity(fileName: history.url.lastPathComponent, kind: .failed(AppError(error))))
        }
    }

    // MARK: - Batch

    /// Adds files to the batch window (opening it) and names them one after another. Folders, hidden files and files
    /// already in the batch are left out; a file waiting in the popover moves over to the batch.
    /// `unticked`: files the user has to tick to have them renamed or sorted. `sorting`: sorts the batch into folders,
    /// whatever the settings say.
    func addToBatch(_ urls: [URL], unticked: Set<URL> = [], sorting: Bool = false) {
        if batch.isEmpty { batchSortingChosen = false }
        if sorting { setBatchSorting(true) }
        var known = Set(batch.map { $0.file.standardizedFileURL.path })
        var added: [URL] = []
        for u in urls.map(\.standardizedFileURL) where !u.lastPathComponent.hasPrefix(".") {
            guard FileRenamer.fileSize(u) != nil, known.insert(u.path).inserted else { continue }
            added.append(u)
        }
        let inQueue = queue.count
        queue.removeAll { s in added.contains { FileRenamer.isSameFolder($0, s.file) } }
        if queue.count != inQueue { onQueueChange?(false) }
        let off = Set(unticked.map(\.standardizedFileURL))
        batch += added.map { BatchItem(file: $0, include: !off.contains($0)) }
        if !batchSortingChosen {
            let on = sortIntoFolders && batch.allSatisfy { isWatched($0.file.deletingLastPathComponent()) }
            if on != batchSorting { applyBatchSorting(on) }
        }
        openBatch?()
        runBatch()
    }

    /// Tidying up: everything lying loose in the watched folder goes to the batch window, where the user sees each
    /// name and folder before anything moves. Files of unknown origin start unticked (`Tidy.Item.isPreselected`).
    func tidyUp() {
        guard let folder = watchedFolder, !isTidying else { return }
        isTidying = true
        Task {
            let result = await withCheckedContinuation { done in  // may wait for macOS's access prompt (startWatcher)
                DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: Result { try Tidy.items(in: folder) }) }
            }
            isTidying = false
            switch result {
            case .success(let items):
                // known formats first: they need no model, so their rows are ready at once
                let ordered = items.filter { !Self.isRead($0.kind, $0.file) } + items.filter { Self.isRead($0.kind, $0.file) }
                addToBatch(ordered.map(\.file), unticked: Set(ordered.filter { !$0.isPreselected }.map(\.file)), sorting: true)
            case .failure:
                log(Activity(fileName: folder.lastPathComponent, kind: .failed(.cannotWatch)))
            }
        }
    }

    var batchPending: Int { batch.count(where: { $0.state == .waiting || $0.state == .processing }) }
    var batchReadyToRename: Int { batch.count(where: { $0.include && $0.state == .ready }) }

    /// The batch window's switch: sorting for the whole batch, kept when more files come.
    func setBatchSorting(_ on: Bool) {
        batchSortingChosen = true
        applyBatchSorting(on)
    }

    /// Every proposal still waiting for a decision gets its default folder (or stays in place).
    private func applyBatchSorting(_ on: Bool) {
        batchSorting = on
        for i in batch.indices where batch[i].state == .ready {
            guard let s = batch[i].suggestion else { continue }
            batch[i].suggestion?.destination = defaultDestination(for: s.prediction, kind: s.kind,
                                                                  downloadDate: s.downloadDate, sorting: on, file: s.file)
        }
    }

    /// Renames the checked, named files of the batch; the rows show what happened.
    func applyBatch() {
        for i in batch.indices where batch[i].include && batch[i].state == .ready {
            guard let s = batch[i].suggestion else { continue }
            switch perform(s, stem: batch[i].stem) {
            case .success(let record):
                batch[i].state = .done(record)
                if let record { log(Activity(fileName: s.file.lastPathComponent, kind: .renamed(record))) }
            case .failure(let e):
                batch[i].state = .failed(e)
            }
        }
    }

    /// Stops naming and empties the batch (the window was closed). Renamed files stay renamed.
    func cancelBatch() {
        batchTask?.cancel()
        batchTask = nil
        batch.removeAll()
    }

    private func runBatch() {
        guard batchTask == nil else { return }
        batchTask = Task { [weak self] in
            while !Task.isCancelled, let self, let i = self.batch.firstIndex(where: { $0.state == .waiting }) {
                let id = self.batch[i].id
                self.batch[i].state = .processing
                let sorting = self.batchSorting
                let proposal = await self.proposeForBatch(self.batch[i].file, sorting: sorting)
                guard !Task.isCancelled, let j = self.batch.firstIndex(where: { $0.id == id }) else { break }
                switch proposal {
                case .suggestion(var s):
                    if sorting != self.batchSorting {  // switched while this file was being named
                        s.destination = self.defaultDestination(for: s.prediction, kind: s.kind,
                                                                downloadDate: s.downloadDate,
                                                                sorting: self.batchSorting, file: s.file)
                    }
                    self.batch[j].suggestion = s
                    self.batch[j].stem = s.proposedStem
                    self.batch[j].state = .ready
                case .leftAlone:
                    self.batch[j].include = false
                    self.batch[j].state = .leftAlone
                case .unreadable:
                    self.batch[j].include = false
                    self.batch[j].state = .unreadable
                case .failed(let e):
                    self.batch[j].include = false
                    self.batch[j].state = .failed(e)
                case .gone:
                    self.batch[j].include = false
                    self.batch[j].state = .failed(.fileChanged)
                }
            }
            guard !Task.isCancelled else { return }
            self?.batchTask = nil
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "DebugAutoAccept") { self?.applyBatch() }
            #endif
        }
    }

    /// The same rename, updated (undone), everywhere it is shown.
    private func replace(_ r: RenameRecord) {
        if let i = renames.firstIndex(where: { $0.id == r.id }) { renames[i] = r }
        for i in activity.indices where activity[i].record?.id == r.id { activity[i].kind = .renamed(r) }
    }

    private func remove(_ s: Suggestion) {
        queue.removeAll { $0.id == s.id }
        onQueueChange?(false)
    }

    private func log(_ a: Activity) {
        activity.insert(a, at: 0)
        if activity.count > Self.maxActivity { activity.removeLast(activity.count - Self.maxActivity) }
    }
}

/// Development only: stderr of a terminal launch, never a persistent log (file names are personal data).
func debugLog(_ s: String) {
    #if DEBUG
    FileHandle.standardError.write(Data((s + "\n").utf8))
    #endif
}

/// docType display names in a given language (DocTypes.xcstrings), independent of the process's UI language.
enum DocTypeNames {
    static func name(_ docType: String, language: String) -> String {
        let bundle = Bundle.main.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)) ?? .main
        return bundle.localizedString(forKey: docType, value: nil, table: "DocTypes")
    }
}

/// Folder names of the kinds and document categories in a given language (Folders.xcstrings), independent of the
/// process's UI language.
enum FolderNames {
    static func name(_ target: some SortTarget, language: String) -> String {
        let bundle = Bundle.main.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)) ?? .main
        return bundle.localizedString(forKey: target.rawValue, value: nil, table: "Folders")
    }
}
