import SwiftUI
import TuckCore

/// The batch window's content, in the app's language.
struct BatchRoot: View {
    let model: AppModel

    var body: some View {
        BatchView(model: model)
            .environment(\.locale, model.locale)
    }
}

/// Several files named at once: each row shows the proposal as soon as it is ready; the checked rows are renamed
/// (and moved) together.
struct BatchView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            List {
                ForEach($model.batch) { $item in
                    BatchRow(model: model, item: $item)
                }
            }
            .listStyle(.inset)
            .overlay {
                if model.batch.isEmpty { ContentUnavailableView("Nothing to tidy up", systemImage: "checkmark.circle") }
            }
            Divider()
            HStack(spacing: 10) {
                if model.batchPending > 0 {
                    ProgressView()
                        .controlSize(.small)
                }
                Text("\(model.batch.count - model.batchPending) of \(model.batch.count) done")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Toggle("Sort into folders", isOn: Binding(get: { model.batchSorting },
                                                          set: { model.setBatchSorting($0) }))
                    .help("Downloads go to the sorted folders. Files from other folders are sorted where they are.")
                Spacer()
                Button("Close") { model.closeBatch?() }
                    .keyboardShortcut(.cancelAction)
                Button("Apply to \(model.batchReadyToRename) files") { model.applyBatch() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.batchReadyToRename == 0)
            }
            .padding(12)
        }
        .frame(minWidth: 560, idealWidth: 680, minHeight: 320, idealHeight: 520)
    }
}

struct BatchRow: View {
    let model: AppModel
    @Binding var item: BatchItem

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Toggle(isOn: $item.include) { EmptyView() }
                .labelsHidden()
                .disabled(item.state != .ready)
            if let s = item.suggestion, item.state == .ready, s.keepsName {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    name
                        .layoutPriority(1)
                    Spacer(minLength: 0)
                    destination(s)
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    name
                        .foregroundStyle(.secondary)
                    content
                }
            }
        }
        .padding(.vertical, 3)
    }

    private var name: some View {
        Text(verbatim: item.file.lastPathComponent)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(Text(verbatim: (item.file.path as NSString).abbreviatingWithTildeInPath))
            .fileActions(currentFile)
    }

    private func destination(_ s: Suggestion) -> some View {
        DestinationPicker(model: model, suggestion: s) { item.suggestion?.destination = $0 }
    }

    /// Where the file is now: renamed (and moved) once done.
    private var currentFile: URL {
        if case .done(let record?) = item.state { return record.currentURL }
        return item.file
    }

    @ViewBuilder private var content: some View {
        switch item.state {
        case .waiting:
            Text("Waiting")
                .foregroundStyle(.tertiary)
        case .processing:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Reading…")
                    .foregroundStyle(.secondary)
            }
        case .ready:
            if let s = item.suggestion {
                HStack(spacing: 2) {
                    TextField("File name", text: $item.stem)
                        .textFieldStyle(.roundedBorder)
                    if !s.ext.isEmpty {
                        Text(verbatim: ".\(s.ext)")
                            .foregroundStyle(.secondary)
                    }
                }
                destination(s)
            }
        case .leftAlone:
            Text("Not a document – left as it is")
                .foregroundStyle(.secondary)
        case .unreadable:
            Text("Can't tell what it is – left as it is")
                .foregroundStyle(.secondary)
        case .failed(let error):
            Text(error.text)
                .foregroundStyle(.red)
        case .done(let record?):
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: record.newName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let folder = record.newFolder {
                        Text(verbatim: model.displayPath(URL(fileURLWithPath: folder)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
            } icon: {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            .fileActions(record.currentURL)
        case .done(nil):
            Text("Already named like this")
                .foregroundStyle(.secondary)
        }
    }
}
