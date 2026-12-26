import AppKit
import SwiftUI
import TuckCore

/// The settings page with the app's version, a button that looks for a newer one, and what it found.
struct UpdateSettings: View {
    let model: AppModel
    @Bindable var updates: UpdateChecker

    var body: some View {
        Form {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "Tuck \(VersionNumber.app)")
                        status
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if updates.state == .checking {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Button("Check for updates") { updates.check() }
                        .disabled(updates.state == .checking)
                }
                if let version = updates.newerVersion {
                    HStack {
                        Text("Tuck \(version.description) is available.")
                        Spacer()
                        Button("Open download page") { NSWorkspace.shared.open(UpdateChecker.downloadPage) }
                    }
                }
                ForEach(model.models.choices.filter(\.hasUpdate)) { ModelUpdateRow(model: model, choice: $0) }
            }
            Section {
                Toggle("Check for updates once a week", isOn: $updates.checksWeekly)
            } footer: {
                Text("To check, Tuck reads one small file on GitHub. It sends nothing about you or your files.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var status: some View {
        switch updates.state {
        case .failed(.noConnection):
            Text("Could not reach GitHub. Is this Mac online?")
        case .failed(.badAnswer):
            Text("Could not check for updates. Try again later.")
        case .done where !model.hasUpdate:
            Text("Tuck and its models are up to date.")
        case .idle, .checking, .done:
            if let date = updates.lastCheck {
                Text("Last checked: \(date.formatted(.dateTime.year().month().day().hour().minute().locale(model.locale)))")
            }
        }
    }
}

/// A newer model of a kind that is on this Mac, with a button to replace it.
struct ModelUpdateRow: View {
    let model: AppModel
    let choice: ModelCatalog.Choice

    private var store: ModelStore { model.models }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("New version of the naming model: \(Text(choice.offered.kind.title))")
                    let size = choice.offered.totalSize.formatted(.byteCount(style: .file).locale(model.locale))
                    Text("\(size) download. The current model works until the new one is ready, then it is deleted.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if !store.isDownloading(choice.offered) {
                    Button("Update") { store.startDownload(choice.offered) }
                        .disabled(!store.canDownload || store.isDownloadingAny)
                }
            }
            DownloadState(model: model, entry: choice.offered)
        }
    }
}
