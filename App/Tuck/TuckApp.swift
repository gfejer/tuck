import AppKit
import SwiftUI

@main
struct TuckApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        // The UI lives in the status item's popover and in SettingsWindowController; a scene is still required.
        Settings { EmptyView() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel?
    private var statusItem: StatusItemController?
    private var settings: SettingsWindow?
    private var history: AuxiliaryWindow?
    private var batch: AuxiliaryWindow?
    private var welcome: AuxiliaryWindow?
    private var services: ServiceProvider?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = AppModel()
        let settings = SettingsWindow(model: model)
        let history = AuxiliaryWindow(
            title: { String(localized: "Rename history", bundle: model.languageBundle) },
            sizing: .resizable(NSSize(width: 560, height: 480)),
            content: { AnyView(HistoryRoot(model: model)) })
        let batch = AuxiliaryWindow(
            title: { String(localized: "Rename files", bundle: model.languageBundle) },
            sizing: .resizable(NSSize(width: 680, height: 520)),
            content: { AnyView(BatchRoot(model: model)) },
            onClose: { [weak model] in model?.cancelBatch() })
        let item = StatusItemController(model: model, openSettings: { [weak settings] in settings?.show() },
                                        dropFiles: { [weak model] in model?.addToBatch($0) })
        // After the welcome window the popover unfolds from the icon: Tuck lives in the menu bar, it did not quit.
        let welcome = AuxiliaryWindow(
            title: { String(localized: "Welcome to Tuck", bundle: model.languageBundle) }, sizing: .fitting,
            content: { AnyView(EmptyView()) },
            onClose: { [weak item] in
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))  // the eye follows the window going away
                    item?.reveal()
                }
            })
        welcome.setContent { [weak welcome] in AnyView(WelcomeRoot(model: model, onDone: { welcome?.close() })) }
        model.onQueueChange = { [weak item] added in item?.queueChanged(added: added) }
        model.openSettings = { [weak item, weak settings] in
            item?.close()
            settings?.show()
        }
        model.openUpdates = { [weak item, weak settings] in
            item?.close()
            settings?.show(page: .updates)
        }
        model.openHistory = { [weak item, weak history] in
            item?.close()
            history?.show()
        }
        model.openBatch = { [weak item, weak batch] in
            item?.close()
            batch?.show()
        }
        model.closeBatch = { [weak batch] in batch?.close() }
        model.openWelcome = { [weak item, weak welcome] in
            item?.close()
            welcome?.show()
        }
        model.chooseFiles = { [weak item, weak model] in
            item?.close()
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = true
            panel.directoryURL = model?.watchedFolder
            panel.message = String(localized: "Choose the files to rename", bundle: model?.languageBundle ?? .main)
            NSApp.activate(ignoringOtherApps: true)
            if panel.runModal() == .OK { model?.addToBatch(panel.urls) }
        }
        // Finder › Services › Rename with Tuck (NSServices in Info.plist)
        let services = ServiceProvider { [weak model] in model?.addToBatch($0) }
        NSApp.servicesProvider = services
        NSUpdateDynamicServices()
        self.model = model
        self.settings = settings
        self.history = history
        self.batch = batch
        self.welcome = welcome
        self.services = services
        statusItem = item
        model.start()
        // first launch (or the model was deleted): the welcome window with the model download
        if model.status == .needsModel { welcome.show() }
        #if DEBUG
        // Development (to check windows without clicking): `-DebugOpenWindow settings|history|welcome` opens one;
        // `-DebugSettingsPage 1` picks the settings page, `-DebugSettingsPages 1,0,2` then switches through these
        // pages, one every 1.5 s (to watch the switching).
        let d = UserDefaults.standard
        switch d.string(forKey: "DebugOpenWindow") {
        case "settings":
            settings.show(page: SettingsWindow.Page(rawValue: d.integer(forKey: "DebugSettingsPage")))
            let pages = (d.string(forKey: "DebugSettingsPages") ?? "").split(separator: ",")
                .compactMap { Int($0).flatMap(SettingsWindow.Page.init) }
            Task { @MainActor [weak settings] in
                for page in pages {
                    try? await Task.sleep(for: .seconds(1.5))
                    settings?.show(page: page)
                }
            }
        case "history": history.show()
        case "welcome": welcome.show()
        default: break
        }
        // `-DebugLanguages hu,en` switches the language through these, one every 1.5 s (window titles must follow);
        // `-DebugCloseWelcome 2` closes the welcome window after 2 s (the popover unfolds).
        let languages = (d.string(forKey: "DebugLanguages") ?? "").split(separator: ",").compactMap {
            AppLanguage(rawValue: String($0))
        }
        let closeWelcome = d.double(forKey: "DebugCloseWelcome")
        Task { @MainActor [weak model, weak welcome] in
            if closeWelcome > 0 {
                try? await Task.sleep(for: .seconds(closeWelcome))
                welcome?.close()
            }
            for language in languages {
                try? await Task.sleep(for: .seconds(1.5))
                model?.language = language
            }
        }
        // `-DebugDownloadModel <id>` starts that model's download at launch.
        if let id = d.string(forKey: "DebugDownloadModel"), let m = model.models.models.first(where: { $0.id == id }) {
            model.models.startDownload(m)
        }
        // `-DebugTidy YES` presses "Tidy up…".
        if d.bool(forKey: "DebugTidy") { model.tidyUp() }
        // `-DebugBatch <folder>` hands that folder's files to the batch window (as the Finder service would);
        // `-DebugBatchSorting YES|NO` then flips its "Sort into folders" switch as a click would.
        if let folder = d.string(forKey: "DebugBatch") {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: URL(fileURLWithPath: (folder as NSString).expandingTildeInPath), includingPropertiesForKeys: nil))
            model.addToBatch((files ?? []).sorted { $0.path < $1.path })
            if d.object(forKey: "DebugBatchSorting") != nil { model.setBatchSorting(d.bool(forKey: "DebugBatchSorting")) }
        }
        #endif
    }

    /// Tuck was opened again while it runs (Applications folder, Spotlight): the panel unfolds. This is the way in when
    /// the menu bar is full and macOS hides the icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if model?.status == .needsModel {
            welcome?.show()
        } else {
            statusItem?.reveal()
        }
        return false
    }
}

/// The Services menu entry for files selected in Finder: they open in the batch window.
@MainActor
final class ServiceProvider: NSObject {
    private let onFiles: ([URL]) -> Void

    init(onFiles: @escaping ([URL]) -> Void) {
        self.onFiles = onFiles
    }

    /// NSMessage "renameFiles" (selector renameFiles:userData:error:).
    @objc func renameFiles(_ pboard: NSPasteboard, userData: String?,
                           error: AutoreleasingUnsafeMutablePointer<NSString?>?) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        guard let urls, !urls.isEmpty else {
            error?.pointee = "No files were passed." as NSString
            return
        }
        onFiles(urls)
    }
}

/// The menu-bar icon and the popover that opens from it. SwiftUI's MenuBarExtra cannot be opened from code, so a
/// suggestion could not unfold it; an NSStatusItem with an NSPopover can.
@MainActor
final class StatusItemController: NSObject, NSPopoverDelegate, NSWindowDelegate, NSDraggingDestination {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let model: AppModel
    private let openSettings: () -> Void
    /// Files dropped on the icon.
    private let dropFiles: ([URL]) -> Void
    /// Closes the popover on a click in another app: a menu-bar app that is not active does not see those clicks,
    /// so `.transient` alone does not close it.
    private var outsideClickMonitor: Any?
    /// Opened by a new suggestion (not by a click): closes again when no suggestion is left.
    private var openedBySuggestion = false

    init(model: AppModel, openSettings: @escaping () -> Void, dropFiles: @escaping ([URL]) -> Void) {
        self.model = model
        self.openSettings = openSettings
        self.dropFiles = dropFiles
        super.init()
        let host = NSHostingController(rootView: RootView(model: model))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        if let button = item.button {
            button.target = self
            button.action = #selector(clicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageLeading
            // Files dropped on the icon: the status item's window passes the drag to its delegate.
            button.window?.registerForDraggedTypes([.fileURL])
            button.window?.delegate = self
        }
        updateIcon()
    }

    // MARK: Dropping files on the icon
    // The status item's window forwards these to its delegate only if the Objective-C runtime sees them: hence the
    // NSDraggingDestination conformance (without it Swift does not expose the methods, and drops never arrive).

    func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let accepts = !Self.fileURLs(sender).isEmpty
        item.button?.highlight(accepts)  // shows the icon takes the files
        return accepts ? .copy : []
    }

    func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        Self.fileURLs(sender).isEmpty ? [] : .copy
    }

    func draggingExited(_ sender: (any NSDraggingInfo)?) {
        item.button?.highlight(false)
    }

    func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        item.button?.highlight(false)
        let urls = Self.fileURLs(sender)
        guard !urls.isEmpty else { return false }
        dropFiles(urls)
        return true
    }

    private static func fileURLs(_ info: any NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            as? [URL] ?? []
    }

    @objc private func clicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showMenu()
        } else if popover.isShown {
            close()
        } else {
            openedBySuggestion = false
            // A click on the icon is a clear request: activate regardless of the frontmost app (the cooperative
            // NSApp.activate() is not guaranteed to), so the popover takes keyboard input on the first click.
            NSApp.activate(ignoringOtherApps: true)
            show()
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func close() {
        if popover.isShown { popover.performClose(nil) }
    }

    /// Icons that do not fit in the menu bar are hidden by macOS; `NSStatusItem.isVisible` stays true then.
    private var isIconShown: Bool { item.button?.window?.occlusionState.contains(.visible) ?? false }

    /// Unfolds the popover with a hint that Tuck lives here (after the welcome window, or when Tuck is opened again). It
    /// also works without the icon: the popover then unfolds where the icon would be.
    func reveal() {
        guard !popover.isShown else { return }
        model.menuBarTip = isIconShown ? .livesHere : .iconHidden
        openedBySuggestion = false
        NSApp.activate(ignoringOtherApps: true)
        show()
        popover.contentViewController?.view.window?.makeKey()
    }

    func queueChanged(added: Bool) {
        updateIcon()
        if added, !popover.isShown, model.openOnSuggestion {
            // Not activated: the browser keeps the keyboard; a click into the popover activates the app.
            openedBySuggestion = true
            show()
        } else if model.queue.isEmpty, openedBySuggestion {
            close()
        }
    }

    private func show() {
        guard let button = item.button else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        button.highlight(true)  // the icon stays pressed while its popover is open, as menus do
        if outsideClickMonitor == nil {
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.close() }
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        if let m = outsideClickMonitor {
            NSEvent.removeMonitor(m)
            outsideClickMonitor = nil
        }
        openedBySuggestion = false
        item.button?.highlight(false)
        model.menuBarTip = nil
    }

    /// Right click: a small menu, attached to the item only while it is shown (a left click opens the popover).
    private func showMenu() {
        close()
        let bundle = model.languageBundle
        let menu = NSMenu()
        let settingsItem = NSMenuItem(title: String(localized: "Settings…", bundle: bundle),
                                      action: #selector(settingsChosen), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: String(localized: "Quit", bundle: bundle),
                                action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc private func settingsChosen() {
        openSettings()
    }

    private func updateIcon() {
        guard let button = item.button else { return }
        let waiting = model.queue.count
        button.image = NSImage(
            systemSymbolName: waiting > 0 ? "tray.and.arrow.down.fill" : "tray.and.arrow.down",
            accessibilityDescription: "Tuck")
        button.title = waiting > 0 ? " \(waiting)" : ""
    }
}

/// A plain NSWindow for the history and the batch (SwiftUI's Settings and Window scenes open unreliably from a
/// menu-bar-only app; the settings have their own window, SettingsWindow).
@MainActor
final class AuxiliaryWindow: NSObject, NSWindowDelegate {
    enum Sizing {
        /// The user resizes it; this is the first size.
        case resizable(NSSize)
        /// Follows its content's size (through FittingController).
        case fitting
    }

    private let title: () -> String
    private let sizing: Sizing
    private var content: () -> AnyView
    private let onClose: (() -> Void)?
    private var window: NSWindow?

    init(title: @escaping () -> String, sizing: Sizing, content: @escaping () -> AnyView,
         onClose: (() -> Void)? = nil) {
        self.title = title
        self.sizing = sizing
        self.content = content
        self.onClose = onClose
    }

    func show() {
        let firstShow = window == nil
        let w = window ?? make()
        window = w
        if firstShow { updateTitle() }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    /// The title in the app's language – again whenever the language changes (the title reads it).
    private func updateTitle() {
        withObservationTracking {
            window?.title = title()
        } onChange: { [weak self] in
            Task { @MainActor in self?.updateTitle() }
        }
    }

    func close() {
        window?.performClose(nil)
    }

    /// Content that needs the window itself (e.g. a button that closes it); before the first `show`.
    func setContent(_ content: @escaping () -> AnyView) {
        self.content = content
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }

    private func make() -> NSWindow {
        let host = NSHostingController(rootView: content())
        let w: NSWindow
        switch sizing {
        case .resizable(let size):
            host.sizingOptions = []
            w = NSWindow(contentViewController: host)
            w.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            w.setContentSize(size)
        case .fitting:
            w = NSWindow(contentViewController: FittingController(host))
            w.styleMask = [.titled, .closable]
        }
        w.isReleasedWhenClosed = false
        w.opensOnActiveSpace()
        w.delegate = self
        w.center()
        return w
    }
}

/// Hosts SwiftUI content and sizes the window to it by hand. (An NSHostingController that sizes its own window –
/// `sizingOptions` `.preferredContentSize` as the window's content – loops in AppKit's layout on macOS 26 when the
/// content's height depends on its width, e.g. wrapping text: `_postWindowNeedsUpdateConstraints`, a crash.)
final class FittingController: NSViewController {
    private let host: NSHostingController<AnyView>

    init(_ host: NSHostingController<AnyView>) {
        self.host = host
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        host.sizingOptions = [.preferredContentSize]
        let size = host.sizeThatFits(in: NSSize(width: 10_000, height: 10_000))
        view = NSView(frame: NSRect(origin: .zero, size: size))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.width, .height]
        view.addSubview(host.view)
    }

    override func preferredContentSizeDidChange(for viewController: NSViewController) {
        super.preferredContentSizeDidChange(for: viewController)
        view.window?.setContentSizeKeepingTop(viewController.preferredContentSize, animate: false)
    }
}

extension NSWindow {
    /// Shows up on the Space the user is on, also over a full-screen app. (By default AppKit switches to the Space
    /// where the window was first shown – for a menu-bar app, usually the one it was launched on.)
    func opensOnActiveSpace() {
        collectionBehavior.formUnion([.moveToActiveSpace, .fullScreenAuxiliary])
    }

    /// Resizes the content area, the top edge staying where it is.
    func setContentSizeKeepingTop(_ size: NSSize, animate: Bool) {
        guard size.width > 0, size.height > 0 else { return }
        let content = contentRect(forFrameRect: frame)
        guard abs(content.height - size.height) > 0.5 || abs(content.width - size.width) > 0.5 else { return }
        var f = frameRect(forContentRect: NSRect(origin: content.origin, size: size))
        f.origin.y = frame.maxY - f.height
        setFrame(f, display: true, animate: animate && isVisible)
    }
}
