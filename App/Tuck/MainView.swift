import SwiftUI
import TuckCore

/// The popover's content, in the app's language (the environment locale drives the String Catalog lookup).
struct RootView: View {
    let model: AppModel

    var body: some View {
        MainView(model: model)
            .environment(\.locale, model.locale)
    }
}

struct MainView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let tip = model.menuBarTip {
                Label {
                    Group {
                        switch tip {
                        case .livesHere:
                            Text("Tuck lives here in the menu bar. When a document arrives, its suggestion shows up here.")
                        case .iconHidden:
                            Text("""
                                macOS is hiding Tuck's icon, probably because the menu bar is full. Open Tuck again to get \
                                back here.
                                """)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "menubar.arrow.up.rectangle")
                        .foregroundStyle(.tint)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }
            statusLine
            if model.hasUpdate {
                Button { model.openUpdates?() } label: {
                    Label("Update available…", systemImage: "arrow.down.circle")
                }
                .buttonStyle(.borderless)
            }
            ForEach(model.processing, id: \.self) { name in
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Processing \(name)")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
            }
            if let s = model.queue.first {
                SuggestionEditor(model: model, suggestion: s, remaining: model.queue.count - 1,
                                 onRename: { model.accept(s, stem: $0) }, onSkip: { model.skip(s) })
                    .id(s.id)  // fresh text field state for each suggestion
            }
            Divider()
            if model.activity.isEmpty {
                Text("New downloads will appear here.")
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    Text("Recent")
                        .font(.headline)
                    Spacer()
                    if !model.renames.isEmpty {
                        Button("History…") { model.openHistory?() }
                            .buttonStyle(.borderless)
                    }
                    Button("Clear") { model.clearActivity() }
                        .buttonStyle(.borderless)
                        .help("Clears the list and the rename history. The files stay as they are.")
                }
                ForEach(model.activity.prefix(AppModel.popoverItems)) { a in
                    ActivityRow(activity: a, onUndo: { model.undo(a) }, onRemove: { model.removeActivity(a) })
                }
            }
            Divider()
            // Labels too long for the popover's width fall back to icons: first the gear (it speaks for itself), then
            // the files button.
            ViewThatFits(in: .horizontal) {
                footer(iconOnlySettings: false, iconOnlyFiles: false)
                footer(iconOnlySettings: true, iconOnlyFiles: false)
                footer(iconOnlySettings: true, iconOnlyFiles: true)
            }
        }
        .padding(14)
        .frame(width: 400)
    }

    private func footer(iconOnlySettings: Bool, iconOnlyFiles: Bool) -> some View {
        HStack {
            Button {
                model.openSettings?()
            } label: {
                FooterLabel(title: "Settings…", systemImage: "gearshape", iconOnly: iconOnlySettings)
            }
            .buttonStyle(.borderless)
            .help(iconOnlySettings ? Text("Settings…") : Text(verbatim: ""))
            Button {
                model.chooseFiles?()
            } label: {
                FooterLabel(title: "Choose files…", systemImage: "doc.on.doc", iconOnly: iconOnlyFiles)
            }
            .buttonStyle(.borderless)
            .help("Rename several files at once. You can also drop files on the menu-bar icon, or use Finder › Services › Rename with Tuck.")
            Spacer()
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
                .fixedSize()
        }
    }

    @ViewBuilder private var statusLine: some View {
        switch model.status {
        case .loading:
            Label("Loading the naming model…", systemImage: "hourglass")
        case .ready:
            HStack {
                Label("Watching \(model.watchedFolder?.lastPathComponent ?? "")", systemImage: "eye")
                Spacer()
                Button("Tidy up…") { model.tidyUp() }
                    .buttonStyle(.borderless)
                    .disabled(model.isTidying)
                    .help("Lists the files lying loose in the folder, each with its proposed folder. Nothing moves until you confirm.")
            }
        case .needsModel:
            HStack {
                if let d = model.models.download, case .running(let p) = d.state {
                    Label("Downloading the naming model… \(p.fraction.formatted(.percent.precision(.fractionLength(0)).locale(model.locale)))",
                          systemImage: "arrow.down.circle")
                } else {
                    Label("No naming model yet", systemImage: "arrow.down.circle")
                }
                Spacer()
                Button("Download…") { model.openWelcome?() }
                    .buttonStyle(.borderless)
            }
        case .failed(let error):
            Label(error.text, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red)
        }
    }
}

struct SuggestionEditor: View {
    let model: AppModel
    let suggestion: Suggestion
    let remaining: Int
    let onRename: (String) -> Void
    let onSkip: () -> Void
    @State private var stem: String

    init(model: AppModel, suggestion: Suggestion, remaining: Int, onRename: @escaping (String) -> Void,
         onSkip: @escaping () -> Void) {
        self.model = model
        self.suggestion = suggestion
        self.remaining = remaining
        self.onRename = onRename
        self.onSkip = onSkip
        _stem = State(initialValue: suggestion.proposedStem)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(verbatim: suggestion.file.lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } icon: {
                Image(systemName: "arrow.down.doc")
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fileActions(suggestion.file)
            HStack(spacing: 2) {
                TextField("File name", text: $stem, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1 ... 3)
                    .onSubmit { onRename(stem) }
                if !suggestion.ext.isEmpty {
                    Text(verbatim: ".\(suggestion.ext)")
                        .foregroundStyle(.secondary)
                }
            }
            DestinationPicker(model: model, suggestion: suggestion) { model.setDestination($0, for: suggestion.id) }
            HStack {
                if remaining > 0 {
                    Text("\(remaining) more waiting")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Skip", action: onSkip)
                    .keyboardShortcut(.cancelAction)
                Button("Rename") { onRename(stem) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct ActivityRow: View {
    let activity: Activity
    let onUndo: () -> Void
    let onRemove: () -> Void

    var body: some View {
        if let r = activity.record {
            RenameRow(record: r, onUndo: onUndo, onRemove: onRemove)
        } else {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: activity.fileName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    detail
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fileActions(activity.currentFile)
                RemoveButton(action: onRemove)
            }
        }
    }

    @ViewBuilder private var detail: some View {
        switch activity.kind {
        case .renamed:
            EmptyView()
        case .skipped:
            Text("Skipped")
        case .leftAlone:
            Text("Not a document – left as it is")
        case .unreadable:
            Text("Can't tell what it is – left as it is")
        case .waitsForTidying:
            Text("Sorted when you tidy up")
        case .failed(let error):
            Text(error.text)
                .foregroundStyle(.red)
        }
    }
}

/// A rename: the current name on top, the other one below (struck through once undone), undo and remove buttons.
struct RenameRow: View {
    let record: RenameRecord
    var showsDate = false
    let onUndo: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: record.undone ? record.originalName : record.newName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    if showsDate {
                        Text(record.date, format: .dateTime.year().month().day().hour().minute())
                    }
                    if record.undone || record.newName != record.originalName {  // not for a file that only moved
                        Text(verbatim: record.undone ? record.newName : record.originalName)
                            .strikethrough(record.undone)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let folder = record.newFolder, !record.undone {
                        Label {
                            Text(verbatim: Self.shortFolder(folder))
                        } icon: {
                            Image(systemName: "folder")
                        }
                        .labelStyle(.titleAndIcon)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .help(Text(verbatim: (folder as NSString).abbreviatingWithTildeInPath))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fileActions(record.currentURL)
            if !record.undone {
                Button(action: onUndo) {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(.borderless)
                .help(Text("Undo"))
                .accessibilityLabel(Text("Undo"))
            }
            RemoveButton(action: onRemove)
        }
    }

    /// The last two folders of a path: "Invoices › MVM".
    static func shortFolder(_ path: String) -> String {
        URL(fileURLWithPath: path).pathComponents.suffix(2).joined(separator: " › ")
    }
}

/// Where the file goes: its folder (a menu to pick another category, keep it in place, or choose any folder).
struct DestinationPicker: View {
    let model: AppModel
    let suggestion: Suggestion
    let set: (URL?) -> Void

    var body: some View {
        Menu {
            Button("Keep in its folder") { set(nil) }
            Divider()
            if suggestion.kind == .documents {
                ForEach(DocCategory.allCases) { c in
                    Button {
                        set(model.destination(for: suggestion.prediction ?? NamingPrediction(docType: "other"), in: c,
                                              downloadDate: suggestion.downloadDate, file: suggestion.file))
                    } label: {
                        Text(verbatim: model.title(of: c))
                    }
                }
            } else {
                ForEach(FileKind.allCases.filter { $0 != .documents }) { k in
                    Button {
                        set(model.folder(of: k, base: model.sortBase(for: suggestion.file)))
                    } label: {
                        Text(verbatim: model.title(of: k))
                    }
                }
            }
            Divider()
            Button("Choose folder…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.canCreateDirectories = true
                panel.allowsMultipleSelection = false
                panel.directoryURL = suggestion.destination ?? model.sortFolder
                NSApp.activate(ignoringOtherApps: true)
                if panel.runModal() == .OK, let picked = panel.url { set(picked) }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: suggestion.destination == nil ? "folder" : "folder.fill")
                if let d = suggestion.destination {
                    Text(verbatim: model.displayPath(d))
                        .lineLimit(1)
                        .truncationMode(.head)
                } else {
                    Text("Stays in its folder")
                }
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(.secondary)
        .help(Text(verbatim: (suggestion.destination ?? suggestion.file.deletingLastPathComponent()).path))
    }
}

extension View {
    /// The row stands for a file: a double click opens it, the context menu opens it or shows it in Finder.
    func fileActions(_ url: URL?) -> some View {
        modifier(FileActions(url: url))
    }
}

private struct FileActions: ViewModifier {
    let url: URL?

    func body(content: Content) -> some View {
        if let url {
            content
                .contentShape(Rectangle())  // the empty part of the row counts too
                .onTapGesture(count: 2) { Self.open(url) }
                .contextMenu {
                    Button("Open") { Self.open(url) }
                    Button("Show in Finder") { Self.reveal(url) }
                }
        } else {
            content
        }
    }

    /// With its default app; a beep if it is gone (moved or deleted since).
    static func open(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return NSSound.beep() }
        NSWorkspace.shared.open(url)
    }

    static func reveal(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return NSSound.beep() }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

struct RemoveButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.tertiary)
        }
        .buttonStyle(.borderless)
        .help(Text("Remove from the list"))
        .accessibilityLabel(Text("Remove from the list"))
    }
}

/// A popover footer button's label: one line, or the icon alone when space is short.
private struct FooterLabel: View {
    let title: LocalizedStringKey
    let systemImage: String
    let iconOnly: Bool

    var body: some View {
        if iconOnly {
            Label(title, systemImage: systemImage).labelStyle(.iconOnly)
        } else {
            Label(title, systemImage: systemImage).lineLimit(1).fixedSize()
        }
    }
}
