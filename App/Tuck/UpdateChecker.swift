import Foundation
import Observation
import TuckCore

extension VersionNumber {
    /// This app's version.
    static let app = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        .flatMap { VersionNumber($0) } ?? VersionNumber("0")!
}

/// Looks for a newer Tuck and newer models: when the user asks, and once a week if the user has turned that on. It reads
/// one small file (`UpdateList`) and sends nothing. The last answer is kept: what was found is still offered after a
/// restart.
@MainActor @Observable
final class UpdateChecker {
    enum State: Equatable {
        case idle
        case checking
        case done
        case failed(Problem)
    }

    enum Problem: Equatable {
        case noConnection
        case badAnswer
    }

    /// Where the user gets a newer Tuck. Fixed here, not in the downloaded list.
    static let downloadPage = URL(string: "https://github.com/gfejer/tuck/releases/latest")!
    /// Released versions of the app keep reading this address.
    private static let list = URL(string: "https://raw.githubusercontent.com/gfejer/tuck/main/updates.json")!
    private static let saved = URL.applicationSupportDirectory.appending(path: "Tuck/updates.json")
    private static let week: TimeInterval = 7 * 24 * 3600

    private(set) var state = State.idle
    private(set) var lastCheck: Date?
    /// A newer version of the app that runs on this Mac.
    private(set) var newerVersion: VersionNumber?
    /// Off until the user turns it on.
    var checksWeekly: Bool {
        didSet { UserDefaults.standard.set(checksWeekly, forKey: "CheckForUpdates") }
    }

    @ObservationIgnored private let models: ModelStore
    @ObservationIgnored private var timer: Timer?

    init(models: ModelStore) {
        self.models = models
        checksWeekly = UserDefaults.standard.bool(forKey: "CheckForUpdates")
        lastCheck = UserDefaults.standard.object(forKey: "LastUpdateCheck") as? Date
        if let data = try? Data(contentsOf: Self.saved), let list = try? UpdateList(data: data) { use(list) }
    }

    /// The weekly check. The app runs for weeks: the date is looked at every hour, which also retries a failed check.
    func start() {
        checkIfDue()
        let timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkIfDue() }
        }
        timer.tolerance = 600
        self.timer = timer
    }

    private func checkIfDue() {
        guard checksWeekly, abs((lastCheck ?? .distantPast).timeIntervalSinceNow) >= Self.week else { return }
        check(quietly: true)
    }

    /// `quietly`: a failure is not shown, nobody asked.
    func check(quietly: Bool = false) {
        guard state != .checking else { return }
        state = .checking
        Task {
            do {
                // "UpdateSource" (development): another address
                let source = UserDefaults.standard.string(forKey: "UpdateSource").flatMap(URL.init) ?? Self.list
                let data = try await UpdateList.fetch(from: source)
                use(try UpdateList(data: data))
                try? FileManager.default.createDirectory(at: Self.saved.deletingLastPathComponent(),
                                                         withIntermediateDirectories: true)
                try? data.write(to: Self.saved, options: .atomic)
                lastCheck = Date()
                UserDefaults.standard.set(lastCheck, forKey: "LastUpdateCheck")
                state = .done
            } catch {
                debugLog("looking for updates failed: \(error)")
                state = quietly ? .idle : .failed(error is URLError ? .noConnection : .badAnswer)
            }
        }
    }

    private func use(_ list: UpdateList) {
        newerVersion = list.newerApp(than: .app, system: VersionNumber(ProcessInfo.processInfo.operatingSystemVersion))
        models.offer(list.catalog)
    }
}
