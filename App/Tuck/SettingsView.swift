import AppKit
import ServiceManagement
import SwiftUI
import TuckCore

/// The settings window: the usual macOS layout, a toolbar with one page per tab (NSTabViewController), the window
/// fitting each page's height. (A SwiftUI TabView in a window that follows its content's size loops in AppKit's
/// layout and crashes on macOS 26.)
@MainActor
final class SettingsWindow: NSObject {
    enum Page: Int, CaseIterable {
        case general, folders, model, updates

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .folders: "folder"
            case .model: "cpu"
            case .updates: "arrow.down.circle"
            }
        }

        func title(_ bundle: Bundle) -> String {
            switch self {
            case .general: String(localized: "General", bundle: bundle)
            case .folders: String(localized: "Folders", bundle: bundle)
            case .model: String(localized: "Model", bundle: bundle)
            case .updates: String(localized: "Updates", bundle: bundle)
            }
        }
    }

    private let model: AppModel
    private var window: NSWindow?
    private var tabs: SettingsTabController?

    init(model: AppModel) {
        self.model = model
    }

    func show(page: Page? = nil) {
        let w = window ?? make()
        window = w
        if let page { tabs?.selectedTabViewItemIndex = page.rawValue }
        relabel()
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    /// Tab labels (and so the window title) in the app's language – again whenever the language changes.
    private func relabel() {
        guard let tabs else { return }
        withObservationTracking {
            for (item, page) in zip(tabs.tabViewItems, Page.allCases) {
                item.label = page.title(model.languageBundle)
                item.viewController?.title = item.label  // the tab controller passes the page's title to the window
            }
            window?.title = tabs.tabViewItems[tabs.selectedTabViewItemIndex].label
        } onChange: { [weak self] in
            Task { @MainActor in self?.relabel() }
        }
    }

    private func make() -> NSWindow {
        let tabs = SettingsTabController()
        tabs.tabStyle = .toolbar
        for page in Page.allCases {
            let host = NSHostingController(rootView: SettingsPage(model: model, page: page))
            host.sizingOptions = [.preferredContentSize]
            let item = NSTabViewItem(viewController: host)
            item.image = NSImage(systemSymbolName: page.symbol, accessibilityDescription: nil)
            tabs.addTabViewItem(item)
        }
        let w = SettingsNSWindow(contentViewController: tabs)
        w.styleMask = [.titled, .closable]
        w.toolbarStyle = .preference
        w.isReleasedWhenClosed = false
        w.opensOnActiveSpace()
        self.tabs = tabs
        w.center()
        return w
    }
}

/// AppKit times a window resize by its distance (0.2 s per 150 points): between the long Folders page and the others
/// the empty window would show for half a second. Capped.
final class SettingsNSWindow: NSWindow {
    override func animationResizeTime(_ newFrame: NSRect) -> TimeInterval {
        min(super.animationResizeTime(newFrame), 0.18)
    }
}

/// Switching pages: the old page disappears, the window takes the new page's height (top edge kept), then the new
/// page fades in. (With the default crossfade, the old page is seen squeezed or stretched while the window resizes,
/// and the two pages show through each other.) Also follows a page that grows or shrinks while shown.
final class SettingsTabController: NSTabViewController {
    private var switching = false

    override func viewDidLoad() {
        super.viewDidLoad()
        transitionOptions = []
    }

    override func tabView(_ tabView: NSTabView, willSelect tabViewItem: NSTabViewItem?) {
        if let window = view.window, window.isVisible, let size = tabViewItem?.viewController.flatMap(pageSize) {
            switching = true
            tabView.selectedTabViewItem?.viewController?.view.alphaValue = 0
            fit(size, animate: true)  // synchronous: returns when the window has its new size
        }
        super.tabView(tabView, willSelect: tabViewItem)
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        guard let vc = tabViewItem?.viewController else { return }
        if let size = pageSize(vc) { fit(size, animate: false) }  // first showing
        if switching {
            vc.view.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                vc.view.animator().alphaValue = 1
            }
        } else {
            vc.view.alphaValue = 1
        }
        switching = false
    }

    override func preferredContentSizeDidChange(for viewController: NSViewController) {
        super.preferredContentSizeDidChange(for: viewController)
        guard !switching, viewController === tabViewItems[selectedTabViewItemIndex].viewController else { return }
        fit(viewController.preferredContentSize, animate: false)
    }

    /// The page's own size (its width is fixed, its height what its content needs), even before it was shown.
    private func pageSize(_ vc: NSViewController) -> NSSize? {
        guard let host = vc as? NSHostingController<SettingsPage> else { return nil }
        let size = host.sizeThatFits(in: NSSize(width: 10_000, height: 10_000))
        return size.width > 0 && size.height > 0 ? size : nil
    }

    private func fit(_ size: NSSize, animate: Bool) {
        view.window?.setContentSizeKeepingTop(size, animate: animate)
    }
}

/// One settings page, in the app's language, at a fixed width and its own height. The Folders page scrolls: its rows
/// would be taller than the screen.
struct SettingsPage: View {
    let model: AppModel
    let page: SettingsWindow.Page

    var body: some View {
        content
            .frame(width: 520, height: page == .folders ? 600 : nil)
            .fixedSize(horizontal: false, vertical: page != .folders)
            .environment(\.locale, model.locale)
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .general: GeneralSettings(model: model)
        case .folders: FolderSettings(model: model)
        case .model: ModelSettings(model: model)
        case .updates: UpdateSettings(model: model, updates: model.updates)
        }
    }
}

struct GeneralSettings: View {
    @Bindable var model: AppModel
    @State private var openAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginNote: LocalizedStringKey?

    var body: some View {
        Form {
            Section {
                Picker("Language", selection: $model.language) {
                    Text("System").tag(AppLanguage.system)
                    ForEach(AppLanguage.choices) { Text(verbatim: $0.nativeName).tag($0) }
                }
                Toggle("Open at login", isOn: Binding(get: { openAtLogin }, set: { setOpenAtLogin($0) }))
                if let loginNote {
                    Text(loginNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("Show new suggestions automatically", isOn: $model.openOnSuggestion)
            }
            Section("Watched folder") {
                FolderRow(url: model.watchedFolder ?? model.watchedFolderSetting,
                          choose: { model.setWatchedFolder($0) }, reset: { model.setWatchedFolder(nil) })
            }
            NameTemplateSection(model: model)
        }
        .formStyle(.grouped)
        .onAppear { openAtLogin = SMAppService.mainApp.status == .enabled }
    }

    private func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginNote = SMAppService.mainApp.status == .requiresApproval
                ? "Approve Tuck in System Settings › General › Login Items." : nil
        } catch {
            loginNote = "Could not change the login item: \(error.localizedDescription)"
        }
        openAtLogin = SMAppService.mainApp.status == .enabled
    }
}

struct ModelSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            Section {
                ForEach(model.models.choices) { choice in
                    ModelRow(model: model, entry: choice.installed ?? choice.offered)
                    if choice.hasUpdate { ModelUpdateRow(model: model, choice: choice) }
                }
                if !model.models.canDownload {
                    Text("""
                        The model download is not available yet. Until then, choose the folder of a model built from \
                        the repository below.
                        """)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                modelStatus
                Picker("Keep the model in memory", selection: $model.keepModelLoaded) {
                    Text("1 minute").tag(KeepModelLoaded.oneMinute)
                    Text("5 minutes").tag(KeepModelLoaded.fiveMinutes)
                    Text("30 minutes").tag(KeepModelLoaded.thirtyMinutes)
                    Text("Always").tag(KeepModelLoaded.always)
                }
            } header: {
                Text("Naming model")
            } footer: {
                Text("The model is loaded when a document arrives and freed after the time above.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    if let url = model.modelDirectoryOverride {
                        Text(verbatim: (url.path as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    } else {
                        Text("None")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Change…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.allowsMultipleSelection = false
                        panel.directoryURL = model.modelDirectoryOverride
                        if panel.runModal() == .OK, let picked = panel.url { model.setModelDirectory(picked) }
                    }
                    Button("Remove") { model.setModelDirectory(nil) }
                        .disabled(model.modelDirectoryOverride == nil)
                }
            } header: {
                Text("Other model folder")
            } footer: {
                Text("""
                    A model folder chosen by hand, for example one built from the repository. It is used instead of \
                    the downloaded models.
                    """)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var modelStatus: some View {
        switch model.modelState {
        case .loading:
            Label("Loading the naming model…", systemImage: "hourglass")
        case .missing:
            Label("No model in use", systemImage: "exclamationmark.circle")
                .foregroundStyle(.secondary)
        case .ready(let name):
            Label {
                VStack(alignment: .leading) {
                    Text("Ready: \(name)")
                    Text(model.modelInMemory ? "In memory" : "Not in memory – loads when a download arrives")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "checkmark.circle")
            }
        case .failed(let message):
            Label {
                VStack(alignment: .leading) {
                    Text("The naming model could not be loaded.")
                    Text(verbatim: message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
            .foregroundStyle(.red)
        }
    }
}

/// A downloadable model: what it is, and download / use / delete as its state allows.
struct ModelRow: View {
    let model: AppModel
    let entry: ModelCatalog.Model
    @State private var confirmDelete = false

    private var store: ModelStore { model.models }
    private var installed: Bool { store.isInstalled(entry.id) }
    private var inUse: Bool {
        installed && model.modelDirectoryOverride == nil && store.selectedID == entry.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(entry.kind.title)
                        if entry.kind == store.recommendedKind {
                            Text("Recommended for this Mac")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    ModelFacts(model: model, entry: entry)
                }
                Spacer()
                controls
            }
            DownloadState(model: model, entry: entry)
        }
        .confirmationDialog(Text("Delete this model?"), isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { store.delete(entry) }
        } message: {
            Text("It can be downloaded again later.")
        }
    }

    @ViewBuilder private var controls: some View {
        if store.isDownloading(entry) {
            EmptyView()
        } else if installed {
            HStack(spacing: 8) {
                if inUse {
                    Label("In use", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Button("Use") { store.select(entry) }
                        .disabled(model.modelDirectoryOverride != nil)
                }
                Button {
                    confirmDelete = true
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help(Text("Delete"))
                .accessibilityLabel(Text("Delete"))
            }
        } else {
            Button(store.download?.id == entry.id ? LocalizedStringKey("Try again") : LocalizedStringKey("Download")) {
                store.startDownload(entry)
            }
                .disabled(!store.canDownload || store.isDownloadingAny)
        }
    }
}

/// The file name's parts: which ones are in and in what order, with a sample name.
struct NameTemplateSection: View {
    let model: AppModel

    var body: some View {
        Section {
            ForEach(Array(model.nameOrder.enumerated()), id: \.element) { i, part in
                HStack {
                    Toggle(isOn: Binding(get: { !model.hiddenNameParts.contains(part) },
                                         set: { model.setNamePart(part, shown: $0) })) {
                        HStack(spacing: 6) {
                            Text(part.label)
                            if part == .title {
                                Text("always included")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                    .disabled(part == .title)
                    Spacer()
                    Button { model.moveNamePart(part, by: -1) } label: { Image(systemName: "chevron.up") }
                        .buttonStyle(.borderless)
                        .disabled(i == 0)
                        .help(Text("Move up"))
                        .accessibilityLabel(Text("Move up"))
                    Button { model.moveNamePart(part, by: 1) } label: { Image(systemName: "chevron.down") }
                        .buttonStyle(.borderless)
                        .disabled(i == model.nameOrder.count - 1)
                        .help(Text("Move down"))
                        .accessibilityLabel(Text("Move down"))
                }
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Example")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(verbatim: model.exampleFileName)
                        .textSelection(.enabled)
                }
                Spacer()
                Button("Default") { model.resetNameTemplate() }
                    .disabled(model.isDefaultNameTemplate)
            }
        } header: {
            Text("File name")
        } footer: {
            Text("The date is the download date. Files already renamed keep their names.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

extension NamePart {
    var label: LocalizedStringKey {
        switch self {
        case .type: "Type"
        case .title: "Title"
        case .issuer: "Issuer"
        case .date: "Download date"
        }
    }
}

/// Sorting into folders: on/off, where the category folders are, how they are divided, and each category's folder.
struct FolderSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            Section {
                Toggle("Sort into folders", isOn: $model.sortIntoFolders)
                LabeledContent("Location") {
                    FolderRow(url: model.sortFolder,
                              choose: { model.setSortFolder($0) }, reset: { model.setSortFolder(nil) })
                }
                Picker("Inside a category", selection: $model.subfolderScheme) {
                    Text("No subfolders").tag(SubfolderScheme.none)
                    Text("By year").tag(SubfolderScheme.year)
                    Text("By issuer (experimental)").tag(SubfolderScheme.issuer)
                }
            } footer: {
                Text("""
                    When you accept a name, the document moves into its category's folder. Other files are sorted by \
                    format when you tidy up.
                    """)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Documents") {
                ForEach(DocCategory.allCases) { c in
                    SortTargetRow(model: model, target: c, detail: types(c))
                }
            }
            .disabled(!model.sortIntoFolders)
            Section("Other files") {
                ForEach(FileKind.allCases.filter { $0 != .documents }) { k in
                    SortTargetRow(model: model, target: k, detail: k.examples.joined(separator: ", "))
                }
            }
        }
        .formStyle(.grouped)
    }

    /// The category's document types in the app's language.
    private func types(_ c: DocCategory) -> String {
        c.docTypes.map { DocTypeNames.name($0, language: model.language.resolved) }
            .formatted(.list(type: .and).locale(model.locale))
    }
}

/// A document category or a kind of file: its folder and what goes there, a menu to change the folder, and an on/off
/// switch.
struct SortTargetRow<Target: SortTarget>: View {
    let model: AppModel
    let target: Target
    let detail: String

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: model.displayPath(model.folder(of: target)))
                    .lineLimit(1)
                    .truncationMode(.head)
                Text(verbatim: detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Menu {
                Button("Choose folder…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.canCreateDirectories = true
                    panel.allowsMultipleSelection = false
                    panel.directoryURL = model.sortFolder
                    if panel.runModal() == .OK, let picked = panel.url { model.setFolder(target, picked) }
                }
                Button("Default") { model.setFolder(target, nil) }
                    .disabled(!model.hasFolderOverride(target))
            } label: {
                Image(systemName: "folder")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(Text("Change the folder"))
            .disabled(!model.isEnabled(target))
            Toggle(isOn: Binding(get: { model.isEnabled(target) },
                                 set: { model.setEnabled(target, $0) })) { EmptyView() }
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .opacity(model.isEnabled(target) ? 1 : 0.6)
    }
}

/// A folder path with "Change…" (open panel) and "Default".
struct FolderRow: View {
    let url: URL
    let choose: (URL) -> Void
    let reset: () -> Void

    var body: some View {
        HStack {
            Text(verbatim: (url.path as NSString).abbreviatingWithTildeInPath)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer()
            Button("Change…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                panel.directoryURL = url
                if panel.runModal() == .OK, let picked = panel.url { choose(picked) }
            }
            Button("Default", action: reset)
        }
    }
}
