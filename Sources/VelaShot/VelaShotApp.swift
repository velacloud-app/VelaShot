import AppKit
import Darwin
import Foundation
import SwiftUI
import VelaShotCore

/// Pure AppKit entry point avoiding SwiftUI `MenuBarExtra(.window)` macOS 15–27 state-desync bugs
/// where clicking the status item silently stops opening the popover after overlay/policy transitions.
@main
@MainActor
enum VelaShotMain {
    private static var retainedDelegate: VelaShotAppDelegate?

    static func main() {
        let app = NSApplication.shared
        let delegate = VelaShotAppDelegate()
        retainedDelegate = delegate
        app.delegate = delegate
        app.run()
    }
}

private struct SettingsWindowHostView: View {
    @ObservedObject var coordinator: AppCoordinator
    let delegate: VelaShotAppDelegate

    var body: some View {
        SettingsWindowView()
            .id(coordinator.config.languageOverride ?? "system")
            .environmentObject(coordinator)
            .environmentObject(coordinator.permissionManager)
            .environmentObject(coordinator.pinManager)
            .environmentObject(coordinator.updateManager)
            .preferredColorScheme(VelaShotTheme.preferredColorScheme(for: coordinator.config.appearanceMode))
            .onAppear {
                delegate.syncSettingsWindowTitle()
            }
            .onChange(of: coordinator.config.languageOverride) { _, _ in
                delegate.syncSettingsWindowTitle()
            }
    }
}

private struct MenuBarPopoverHostView: View {
    @ObservedObject var coordinator: AppCoordinator
    let delegate: VelaShotAppDelegate

    var body: some View {
        MenuBarPopoverView(
            openSettings: { tab in
                delegate.showSettingsWindow(tab: tab)
            },
            openOperationGuide: {
                delegate.showOperationGuide(stepID: nil)
            },
            openUpdateSettings: { triggerCheck in
                delegate.showSettingsWindow(tab: .updates)
                if triggerCheck {
                    coordinator.updateManager.checkForUpdates(userInitiated: true)
                }
            },
            quitApp: {
                NSApp.terminate(nil)
            },
            onDismiss: {
                delegate.closeStatusPopover()
            }
        )
        .id(coordinator.config.languageOverride ?? "system")
        .environmentObject(coordinator)
        .environmentObject(coordinator.permissionManager)
        .environmentObject(coordinator.pinManager)
        .environmentObject(coordinator.updateManager)
        .preferredColorScheme(VelaShotTheme.preferredColorScheme(for: coordinator.config.appearanceMode))
    }
}

@MainActor
final class VelaShotAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate, ObservableObject {
    /// Active app delegate reference for direct teardown fallbacks.
    static weak var shared: VelaShotAppDelegate?

    @Published private(set) var coordinator: AppCoordinator?

    private let singleInstanceLock = SingleInstanceLock()
    private var statusItem: NSStatusItem?
    private var statusPopover: NSPopover?
    private var popoverHostingController: NSHostingController<MenuBarPopoverHostView>?
    private var lastPopoverCloseUptime: TimeInterval = 0
    private nonisolated(unsafe) var popoverGlobalClickMonitor: Any?
    private nonisolated(unsafe) var popoverLocalKeyMonitor: Any?

    private var settingsWindow: NSWindow?
    private var helpGuideMenuItem: NSMenuItem?
    private var hasCenteredSettingsWindow = false
    private var distributedObserver: NSObjectProtocol?
    private var windowCloseObserver: NSObjectProtocol?
    private var guideObserver: NSObjectProtocol?
    private var hasCompletedTeardown = false

    override init() {
        super.init()
        Self.shared = self
    }

    deinit {
        if let monitor = popoverGlobalClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = popoverLocalKeyMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.shared = self

        // Acquire the single-instance lock BEFORE instantiating AppCoordinator, loading config,
        // registering global hotkeys, installing the status item, or scheduling updater work.
        switch singleInstanceLock.acquire() {
        case .acquired:
            break
        case .alreadyRunning:
            DistributedNotificationCenter.default().postNotificationName(
                VelaShotInstanceNotification.activate,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            NSApp.terminate(nil)
            return
        case .failed(let errCode):
            let message = "VelaShot: unable to acquire single-instance lock (errno=\(errCode)); exiting.\n"
            fputs(message, stderr)
            NSApp.terminate(nil)
            return
        }

        NSApp.setActivationPolicy(.accessory)
        installStandardMainMenuIfNeeded()

        let newCoordinator = AppCoordinator()
        newCoordinator.onRequestShowSettings = { [weak self] tab in
            self?.showSettingsWindow(tab: tab)
        }
        newCoordinator.onRequestShowOperationGuide = { [weak self] stepID in
            self?.showOperationGuide(stepID: stepID)
        }
        newCoordinator.onEditorWindowDidOpen = { [weak self] in
            self?.closeStatusPopover()
            self?.syncActivationPolicy(forceRegular: true)
        }
        self.coordinator = newCoordinator

        guideObserver = NotificationCenter.default.addObserver(
            forName: .velaShotShowOperationGuide,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let stepID = notification.object as? String
            Task { @MainActor [weak self] in
                self?.showOperationGuide(stepID: stepID)
            }
        }

        installStatusItem()

        distributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: VelaShotInstanceNotification.activate,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.showSettingsWindow(tab: nil)
            }
        }

        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let isRegularWindow: Bool = MainActor.assumeIsolated {
                guard let closingWindow = notification.object as? NSWindow,
                      !(closingWindow is NSPanel),
                      closingWindow.styleMask.contains(.titled),
                      closingWindow.level == .normal else {
                    return false
                }
                return true
            }
            guard isRegularWindow else { return }
            DispatchQueue.main.async { [weak self] in
                self?.syncActivationPolicy()
            }
        }

        newCoordinator.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        performDirectTerminationTeardown()
    }

    /// Idempotent clean teardown invoked either by `applicationWillTerminate(_:)` or directly by
    /// `UpdateManager` if AppKit aborts `NSApp.terminate(nil)` during self-update relaunch.
    func performDirectTerminationTeardown() {
        guard !hasCompletedTeardown else { return }
        hasCompletedTeardown = true

        closeStatusPopover()
        removePopoverEventMonitors()
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
        statusPopover?.delegate = nil
        statusPopover?.contentViewController = nil
        statusPopover = nil
        popoverHostingController = nil

        if let observer = distributedObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            distributedObserver = nil
        }
        if let observer = windowCloseObserver {
            NotificationCenter.default.removeObserver(observer)
            windowCloseObserver = nil
        }
        if let observer = guideObserver {
            NotificationCenter.default.removeObserver(observer)
            guideObserver = nil
        }

        if let window = settingsWindow {
            window.delegate = nil
            window.orderOut(nil)
            window.close()
            settingsWindow = nil
        }

        coordinator?.performDirectTerminationTeardown()
        singleInstanceLock.release()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let coordinator else { return }
        for url in urls {
            coordinator.handleIncomingURL(url)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettingsWindow(tab: nil)
        return true
    }

    // MARK: - Native NSStatusItem + NSPopover (100% Reliable Click Handling)

    private func installStatusItem() {
        if let existing = statusItem {
            NSStatusBar.system.removeStatusItem(existing)
            statusItem = nil
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.isVisible = true
        if let button = item.button {
            button.image = velaShotMenuBarIcon()
            button.imagePosition = .imageOnly
            button.toolTip = "VelaShot"
            button.setAccessibilityLabel("VelaShot")
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
        statusItem = item
    }

    @objc private func handleStatusItemClick(_ sender: AnyObject?) {
        guard let button = statusItem?.button else { return }

        if let event = NSApp.currentEvent {
            let isRightClick = event.type == .rightMouseDown
                || event.type == .rightMouseUp
                || event.modifierFlags.contains(.control)
            if isRightClick {
                closeStatusPopover()
                showStatusContextMenu(from: button)
                return
            }
        }

        toggleStatusPopover(from: button)
    }

    private func toggleStatusPopover(from button: NSStatusBarButton) {
        if let popover = statusPopover, popover.isShown {
            closeStatusPopover()
            return
        }
        // Prevent transient auto-close on mouseDown from immediately bouncing back open.
        if (ProcessInfo.processInfo.systemUptime - lastPopoverCloseUptime) < 0.22 {
            return
        }
        showStatusPopover(from: button)
    }

    private func showStatusPopover(from button: NSStatusBarButton) {
        guard let coordinator else { return }

        let popover = ensureStatusPopover(for: coordinator)
        applyAppearance(coordinator.config.appearanceMode, to: popover)

        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp.activate(ignoringOtherApps: true)

        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        installPopoverEventMonitors()
    }

    func closeStatusPopover() {
        removePopoverEventMonitors()
        if let popover = statusPopover, popover.isShown {
            popover.performClose(nil)
        }
    }

    private func ensureStatusPopover(for coordinator: AppCoordinator) -> NSPopover {
        if let existing = statusPopover {
            return existing
        }

        let hostView = MenuBarPopoverHostView(coordinator: coordinator, delegate: self)
        let hostingController = NSHostingController(rootView: hostView)
        hostingController.sizingOptions = [.preferredContentSize]
        popoverHostingController = hostingController

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        popover.contentViewController = hostingController
        statusPopover = popover
        return popover
    }

    private func applyAppearance(_ mode: AppAppearanceMode, to popover: NSPopover) {
        switch mode {
        case .system:
            popover.appearance = nil
        case .light:
            popover.appearance = NSAppearance(named: .aqua)
        case .dark:
            popover.appearance = NSAppearance(named: .darkAqua)
        }
    }

    private func installPopoverEventMonitors() {
        removePopoverEventMonitors()

        popoverGlobalClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let popover = self.statusPopover, popover.isShown else { return }
                let mouseLoc = NSEvent.mouseLocation
                if let popoverFrame = popover.contentViewController?.view.window?.frame,
                   popoverFrame.contains(mouseLoc) {
                    return
                }
                if let buttonWindowFrame = self.statusItem?.button?.window?.frame,
                   buttonWindowFrame.contains(mouseLoc) {
                    return
                }
                self.closeStatusPopover()
            }
        }

        popoverLocalKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event } // Escape
            let consumed: Bool = MainActor.assumeIsolated {
                guard let self,
                      let popover = self.statusPopover,
                      popover.isShown,
                      let popWin = popover.contentViewController?.view.window,
                      event.windowNumber == popWin.windowNumber else {
                    return false
                }
                // Respect active text input (e.g. inline New Group field with marked IME text).
                if let tv = popWin.firstResponder as? NSTextView, tv.hasMarkedText() {
                    return false
                }
                self.closeStatusPopover()
                return true
            }
            return consumed ? nil : event
        }
    }

    private func removePopoverEventMonitors() {
        if let monitor = popoverGlobalClickMonitor {
            NSEvent.removeMonitor(monitor)
            popoverGlobalClickMonitor = nil
        }
        if let monitor = popoverLocalKeyMonitor {
            NSEvent.removeMonitor(monitor)
            popoverLocalKeyMonitor = nil
        }
    }

    func popoverDidClose(_ notification: Notification) {
        lastPopoverCloseUptime = ProcessInfo.processInfo.systemUptime
        removePopoverEventMonitors()
    }

    // MARK: - Right-Click Quick Context Menu

    private func showStatusContextMenu(from button: NSStatusBarButton) {
        guard let coordinator else { return }
        let lang = coordinator.config.languageOverride
        let menu = NSMenu()

        let areaItem = NSMenuItem(
            title: L10n.tr("menu.capture_area", languageOverride: lang),
            action: #selector(handleQuickAreaCapture),
            keyEquivalent: ""
        )
        areaItem.target = self
        menu.addItem(areaItem)

        let scrollItem = NSMenuItem(
            title: L10n.tr("menu.capture_scroll", languageOverride: lang),
            action: #selector(handleQuickScrollCapture),
            keyEquivalent: ""
        )
        scrollItem.target = self
        menu.addItem(scrollItem)

        let ocrItem = NSMenuItem(
            title: L10n.tr("menu.capture_ocr", languageOverride: lang),
            action: #selector(handleQuickOCRCapture),
            keyEquivalent: ""
        )
        ocrItem.target = self
        menu.addItem(ocrItem)

        let pinItem = NSMenuItem(
            title: L10n.tr("menu.pin_clipboard", languageOverride: lang),
            action: #selector(handleQuickPinClipboard),
            keyEquivalent: ""
        )
        pinItem.target = self
        menu.addItem(pinItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: L10n.tr("menu.settings", languageOverride: lang),
            action: #selector(handleOpenSettingsMenuItem),
            keyEquivalent: ","
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        let guideItem = NSMenuItem(
            title: L10n.tr("menu.operation_guide", languageOverride: lang),
            action: #selector(handleOpenOperationGuideMenuItem),
            keyEquivalent: ""
        )
        guideItem.target = self
        menu.addItem(guideItem)

        let quitItem = NSMenuItem(
            title: L10n.tr("menu.quit", languageOverride: lang),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        menu.addItem(quitItem)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    @objc private func handleQuickAreaCapture() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.coordinator?.startAreaCapture()
        }
    }

    @objc private func handleQuickScrollCapture() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.coordinator?.startScrollingCapture()
        }
    }

    @objc private func handleQuickOCRCapture() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.coordinator?.startOCRCapture()
        }
    }

    @objc private func handleQuickPinClipboard() {
        coordinator?.pinClipboard()
    }

    @objc private func handleOpenSettingsMenuItem() {
        showSettingsWindow(tab: .general)
    }

    @objc private func handleOpenOperationGuideMenuItem() {
        showOperationGuide(stepID: nil)
    }

    // MARK: - Delegate-Owned Lazy Settings Window

    private func ensureSettingsWindow(for coordinator: AppCoordinator) -> NSWindow {
        if let existing = settingsWindow {
            return existing
        }

        let hostView = SettingsWindowHostView(coordinator: coordinator, delegate: self)
        let hostingController = NSHostingController(rootView: hostView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = hostingController
        window.setContentSize(NSSize(width: 820, height: 620))
        window.minSize = NSSize(width: 720, height: 500)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = L10n.tr(
            "app.preferences_title",
            languageOverride: coordinator.config.languageOverride
        )

        settingsWindow = window
        return window
    }

    func syncSettingsWindowTitle() {
        guard let coordinator else { return }
        let lang = coordinator.config.languageOverride
        settingsWindow?.title = L10n.tr(
            "app.preferences_title",
            languageOverride: lang
        )
        helpGuideMenuItem?.title = L10n.tr(
            "menu.operation_guide",
            languageOverride: lang
        )
    }

    func showOperationGuide(stepID: String?) {
        guard let coordinator else { return }
        let targetIndex = stepID.flatMap { VelaShotOperationGuide.stepIndex(forID: $0) } ?? 0
        let targetPage = VelaShotOperationGuide.steps[VelaShotOperationGuide.clampedIndex(targetIndex)].page
        let targetTab = SettingsTab(rawValue: targetPage) ?? .general
        coordinator.pendingGuideRequest = OperationGuideLaunchRequest(stepID: stepID)
        showSettingsWindow(tab: targetTab)
    }

    func showSettingsWindow(tab: SettingsTab?) {
        guard let coordinator else { return }
        closeStatusPopover()
        if let tab {
            coordinator.selectedSettingsTab = tab
        }

        let window = ensureSettingsWindow(for: coordinator)
        syncSettingsWindowTitle()
        syncActivationPolicy(forceRegular: true)

        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        if !hasCenteredSettingsWindow {
            window.center()
            hasCenteredSettingsWindow = true
        }
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === settingsWindow else { return true }
        sender.orderOut(nil)
        syncActivationPolicy()
        return false
    }

    // MARK: - Centralized Activation Policy & Edit Menu

    /// Keeps `.regular` activation policy while either the Settings window or an Editor window
    /// is visible (or miniaturized), returning to `.accessory` only when all regular windows close.
    func syncActivationPolicy(forceRegular: Bool = false) {
        let settingsVisible = settingsWindow.map { $0.isVisible || $0.isMiniaturized } ?? false
        let editorOrOtherRegularWindowVisible = NSApp.windows.contains { window in
            guard window !== settingsWindow else { return false }
            guard !(window is NSPanel) else { return false }
            guard window.styleMask.contains(.titled), window.level == .normal else { return false }
            return window.isVisible || window.isMiniaturized
        }

        let desiredPolicy: NSApplication.ActivationPolicy =
            (forceRegular || settingsVisible || editorOrOtherRegularWindowVisible)
            ? .regular
            : .accessory

        if NSApp.activationPolicy() != desiredPolicy {
            NSApp.setActivationPolicy(desiredPolicy)
        }
    }

    /// Installs a minimal standard MainMenu (`Settings`, `Quit`, and `Edit` with Undo/Redo/Cut/Copy/Paste/Select All)
    /// so inline text fields in the Capture Overlay, Editor, and Settings always support standard
    /// macOS clipboard and editing shortcuts in an `LSUIElement` app.
    private func installStandardMainMenuIfNeeded() {
        let mainMenu = NSApp.mainMenu ?? NSMenu(title: "MainMenu")
        if NSApp.mainMenu == nil {
            NSApp.mainMenu = mainMenu
        }

        if mainMenu.items.isEmpty {
            let appMenuItem = NSMenuItem()
            let appMenu = NSMenu(title: "VelaShot")
            let settingsItem = NSMenuItem(
                title: "Settings…",
                action: #selector(handleOpenSettingsMenuItem),
                keyEquivalent: ","
            )
            settingsItem.target = self
            appMenu.addItem(settingsItem)
            appMenu.addItem(.separator())
            appMenu.addItem(
                withTitle: "Quit VelaShot",
                action: #selector(NSApplication.terminate(_:)),
                keyEquivalent: "q"
            )
            appMenuItem.submenu = appMenu
            mainMenu.addItem(appMenuItem)
        }

        let hasEditMenu = mainMenu.items.contains { item in
            item.submenu?.items.contains(where: { $0.action == #selector(NSText.paste(_:)) }) == true
        }
        guard !hasEditMenu else { return }

        let editMenuItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let helpMenuItem = NSMenuItem(title: "Help", action: nil, keyEquivalent: "")
        let helpMenu = NSMenu(title: "Help")
        let guideMenuItem = NSMenuItem(
            title: L10n.tr("menu.operation_guide", languageOverride: coordinator?.config.languageOverride),
            action: #selector(handleOpenOperationGuideMenuItem),
            keyEquivalent: "?"
        )
        guideMenuItem.keyEquivalentModifierMask = [.command]
        guideMenuItem.target = self
        helpGuideMenuItem = guideMenuItem
        helpMenu.addItem(guideMenuItem)
        helpMenuItem.submenu = helpMenu
        mainMenu.addItem(helpMenuItem)
    }
}
