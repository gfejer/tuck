import SwiftUI
import TuckCore

extension ModelCatalog.Model.Kind {
    var title: LocalizedStringKey {
        switch self {
        case .accurate: "Accurate"
        case .fast: "Fast"
        }
    }

    var summary: LocalizedStringKey {
        switch self {
        case .accurate: "The best names. For Macs with 16 GB of memory or more."
        case .fast: "Smaller and quicker, for Macs with 8 GB of memory. Its names need editing more often."
        }
    }
}

/// "3.5 GB download · about 4.4 GB of memory while working · 0.8 s per document", in the app's language.
struct ModelFacts: View {
    let model: AppModel
    let entry: ModelCatalog.Model

    var body: some View {
        let size = entry.totalSize.formatted(.byteCount(style: .file).locale(model.locale))
        let memory = Int64(entry.peakMemoryGB * 1e9).formatted(.byteCount(style: .file).locale(model.locale))
        let seconds = (Double(entry.msPerDocument) / 1000)
            .formatted(.number.precision(.fractionLength(1)).locale(model.locale))
        Text("\(size) download · about \(memory) of memory while working · \(seconds) s per document")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A running download: a bar, how much is done, and a button to stop.
struct DownloadProgressRow: View {
    let model: AppModel
    let progress: ModelDownloader.Progress

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if progress.phase == .verifying {
                ProgressView()  // a second or two: no bar running back from full to empty
                    .progressViewStyle(.linear)
            } else {
                ProgressView(value: progress.fraction)
            }
            HStack {
                if progress.phase == .verifying {
                    Text("Checking the files…")
                } else {
                    let f = ByteCountFormatStyle(style: .file).locale(model.locale)
                    Text("\(progress.bytes.formatted(f)) of \(progress.total.formatted(f))")
                        .monospacedDigit()
                }
                Spacer()
                Button("Stop") { model.models.cancelDownload() }
                    .controlSize(.small)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

/// How the download of a model goes: nothing if there is none.
struct DownloadState: View {
    let model: AppModel
    let entry: ModelCatalog.Model

    var body: some View {
        if let d = model.models.download, d.id == entry.id {
            switch d.state {
            case .running(let progress): DownloadProgressRow(model: model, progress: progress)
            case .failed(let error): DownloadErrorText(model: model, error: error).font(.caption)
            }
        }
    }
}

struct DownloadErrorText: View {
    let model: AppModel
    let error: ModelStore.DownloadError

    var body: some View {
        Group {
            switch error {
            case .notEnoughSpace(let needed, let available):
                let f = ByteCountFormatStyle(style: .file).locale(model.locale)
                Text("Not enough disk space: \(needed.formatted(f)) needed, \(available.formatted(f)) free.")
            case .server(let status):
                Text("The server refused the download (\(status)).")
            case .damaged:
                Text("The downloaded file is damaged. Try again.")
            case .unusable:
                Text("The new model does not work on this Mac. The current one stays in use.")
            case .other(let message):
                Text("Download failed: \(message)")
            }
        }
        .foregroundStyle(.red)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The welcome window's content, in the app's language.
struct WelcomeRoot: View {
    let model: AppModel
    let onDone: () -> Void

    var body: some View {
        WelcomeView(model: model, onDone: onDone)
            .environment(\.locale, model.locale)
    }
}

/// First launch: what Tuck does, the language, and the naming model to download (the one suited to this Mac's memory
/// is preselected; the user decides).
struct WelcomeView: View {
    @Bindable var model: AppModel
    let onDone: () -> Void
    @State private var choice: String?

    private var store: ModelStore { model.models }

    private var chosen: ModelCatalog.Model? {
        // the user's pick, else the one downloading or in use, else the one suited to this Mac
        store.models.first { $0.id == (choice ?? store.download?.id ?? store.selectedID) } ?? store.recommended
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(systemName: "tray.and.arrow.down.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to Tuck")
                        .font(.title2.bold())
                    Text("Your downloads, named and filed for what they are.")
                        .foregroundStyle(.secondary)
                }
            }
            Text("""
                Tuck reads each document you download and proposes a name and a folder for it. A small language \
                model does the reading, entirely on this Mac: no file, name or web address ever leaves it.
                """)
                .fixedSize(horizontal: false, vertical: true)
            Picker("Language", selection: $model.language) {
                Text("System").tag(AppLanguage.system)
                ForEach(AppLanguage.choices) { Text(verbatim: $0.nativeName).tag($0) }
            }
            .fixedSize()
            VStack(alignment: .leading, spacing: 8) {
                Text("Naming model")
                    .font(.headline)
                ForEach(store.models) { entry in
                    ModelCard(model: model, entry: entry, selected: chosen?.id == entry.id,
                              recommended: entry.kind == store.recommendedKind) { choice = entry.id }
                        .disabled(store.isDownloadingAny || model.status == .ready)
                }
            }
            Toggle("Check for updates once a week", isOn: Bindable(model.updates).checksWeekly)
            footer
        }
        .padding(24)
        .frame(width: 540)
    }

    @ViewBuilder private var footer: some View {
        if model.status != .needsModel, model.modelDirectory != nil {
            HStack {
                Label("Ready. Tuck is watching for new downloads.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Spacer()
                Button("Done", action: onDone)
                    .keyboardShortcut(.defaultAction)
            }
        } else if let d = store.download, case .running(let progress) = d.state {
            DownloadProgressRow(model: model, progress: progress)
        } else if !store.canDownload {
            HStack(alignment: .firstTextBaseline) {
                Text("""
                    The model download is not available yet. Until then, choose the folder of a model built from \
                    the repository in Settings › Model.
                    """)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Open Settings") { model.openSettings?() }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if let d = store.download, case .failed(let error) = d.state {
                    DownloadErrorText(model: model, error: error)
                }
                HStack(alignment: .firstTextBaseline) {
                    Text("""
                        Tuck goes online only for this download and, if you allow it, to look for updates. It sends \
                        nothing about you or your files.
                        """)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Download") { if let chosen { store.startDownload(chosen) } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(chosen == nil)
                }
            }
        }
    }
}

/// A model to choose: a radio-style card with its name, what it suits, and its size, memory and speed.
struct ModelCard: View {
    let model: AppModel
    let entry: ModelCatalog.Model
    let selected: Bool
    let recommended: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(entry.kind.title)
                            .font(.headline)
                        if recommended {
                            Text("Recommended for this Mac")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.18), in: Capsule())
                        }
                    }
                    Text(entry.kind.summary)
                        .fixedSize(horizontal: false, vertical: true)
                    ModelFacts(model: model, entry: entry)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(selected ? 0.9 : 0.4)))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 1.5))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }
}
