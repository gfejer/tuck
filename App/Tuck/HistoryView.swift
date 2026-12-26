import SwiftUI
import TuckCore

/// The history window's content, in the app's language.
struct HistoryRoot: View {
    let model: AppModel

    var body: some View {
        HistoryView(model: model)
            .environment(\.locale, model.locale)
    }
}

/// Every rename in the local history, newest first, with a filter.
struct HistoryView: View {
    let model: AppModel
    @State private var filter = ""

    private var shown: [RenameRecord] {
        let f = Naming.fold(filter.trimmingCharacters(in: .whitespaces))
        guard !f.isEmpty else { return model.renames }
        return model.renames.filter {
            Naming.fold($0.newName).contains(f) || Naming.fold($0.originalName).contains(f)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("Filter", text: $filter)
                    .textFieldStyle(.roundedBorder)
                Text("\(model.renames.count) renames")
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Button("Clear") { model.clearActivity() }
                    .disabled(model.renames.isEmpty)
                    .help("Clears the list and the rename history. The files stay as they are.")
            }
            if model.renames.isEmpty {
                Spacer()
                Text("No renames yet.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                Spacer()
            } else {
                List(shown) { r in
                    RenameRow(record: r, showsDate: true, onUndo: { model.undo(r) }, onRemove: { model.remove(r) })
                }
                .listStyle(.inset)
            }
        }
        .padding(12)
        .frame(minWidth: 460, idealWidth: 560, minHeight: 300, idealHeight: 480)
    }
}
