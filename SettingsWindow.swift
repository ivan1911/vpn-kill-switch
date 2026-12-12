import AppKit
import SwiftUI

/// How the app asks for the user's attention. Test harnesses replace these so a run takes no focus and shows no alert.
enum Presentation {
    static var activateApp: () -> Void = { NSApp.activate(ignoringOtherApps: true) }
    static var showSheet: (NSAlert, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void = {
        $0.beginSheetModal(for: $1, completionHandler: $2)
    }
}

private final class SettingsPaneWindow: NSWindow {
    var selectPane: ((Int) -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           let key = event.charactersIgnoringModifiers, let number = Int(key), (1...SettingsWindow.Tab.allCases.count).contains(number),
           let selectPane {
            selectPane(number - 1)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class SettingsWindow: NSWindowController, NSTabViewDelegate, NSWindowDelegate, NSToolbarDelegate {
    enum Tab: String, CaseIterable {
        case general, geoIP

        var title: String {
            switch self {
            case .general: return "General"
            case .geoIP: return "GeoIP"
            }
        }

        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .geoIP: return "globe"
            }
        }

        var toolbarIdentifier: NSToolbarItem.Identifier { NSToolbarItem.Identifier(rawValue) }
    }

    /// Fits General with three servers down to Diagnostics. People can make General taller, never narrower.
    static let defaultContentSize = NSSize(width: 620, height: 620)
    /// Also the height of GeoIP, which fits it with an error showing.
    static let minimumContentHeight: CGFloat = 424

    let exceptions: ExceptionsView
    let geoIP: GeoIPStore
    var onGeoIPChange: (() -> Void)?
    let geoIPPane = GeoIPPaneModel()
    private var databaseWasDownloading = false
    /// The content height General keeps while this app runs: the default, or what the user dragged it to.
    private var generalContentHeight = SettingsWindow.defaultContentSize.height
    private var fittingPane = false
    private let tabs = NSTabView()
    private var generalHost: NSView?
    let generalPane = GeneralPaneModel()
    private let loginItems: LoginItems
    private var loginError = ""
    private let profiles: ServerProfiles
    let profilesPane = ProfilesPaneModel()
    private var pendingProfile: ServerProfile?
    private let readConfiguration: () -> VPNConfiguration?
    private let installedClients: () -> [VPNClient]
    private var availableClients: [VPNClient] = []
    private var saved: VPNConfiguration?
    private var isSaving: Bool { pendingProfile != nil }
    private var operationBusy = false
    var onApply: ((VPNConfiguration) -> Void)?

    init(readConfiguration: @escaping () -> VPNConfiguration? = { VPNConfiguration.configured() },
         installedClients: @escaping () -> [VPNClient] = { VPNClient.allCases.filter(\.isInstalled) },
         readExceptions: (() throws -> String)? = nil,
         geoIP: GeoIPStore = GeoIPStore(),
         preferences: UserDefaults = .standard,
         loginItems: LoginItems = .mainApp) {
        self.loginItems = loginItems
        self.exceptions = ExceptionsView(read: readExceptions)
        self.geoIP = geoIP
        self.readConfiguration = readConfiguration
        self.installedClients = installedClients
        self.profiles = ServerProfiles(preferences: preferences, configuration: readConfiguration())
        let window = SettingsPaneWindow(contentRect: NSRect(origin: .zero, size: Self.defaultContentSize),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        // The panes keep their width; the window grows only taller, so a long General page needs no scrolling.
        window.contentMinSize = NSSize(width: Self.defaultContentSize.width, height: Self.minimumContentHeight)
        window.contentMaxSize = NSSize(width: Self.defaultContentSize.width, height: .greatestFiniteMagnitude)
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        window.isReleasedWhenClosed = false
        window.delegate = self
        let toolbar = NSToolbar(identifier: "VPNKillSwitch.SettingsPanes")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        window.toolbarStyle = .preference
        window.toolbar = toolbar
        window.setContentSize(Self.defaultContentSize)
        window.center()
        window.setFrameAutosaveName("VPNKillSwitch.Settings")
        // The autosaved frame keeps the position; each pane sets the height.
        fitWindow(to: .general, animate: false)
        window.selectPane = { [weak self] index in self?.select(Tab.allCases[index]) }

        tabs.tabViewType = .noTabsNoBorder
        addTab(.general, generalView())
        addTab(.geoIP, geoIPView())
        exceptions.model.onClose = { [weak self] in self?.closeExceptions() }
        geoIP.onChange = { [weak self] in
            guard let self else { return }
            if self.databaseWasDownloading && !self.geoIP.downloading {
                DebugLog.write("settings.geoip.result outcome=\(self.geoIP.message.isEmpty ? "succeeded" : "failed")")
            }
            self.databaseWasDownloading = self.geoIP.downloading
            self.geoIPPane.show(self.geoIP)
            self.onGeoIPChange?()
        }
        geoIPPane.show(geoIP)
        toolbar.selectedItemIdentifier = Tab.general.toolbarIdentifier
        window.title = Tab.general.title
        tabs.delegate = self
        tabs.translatesAutoresizingMaskIntoConstraints = false
        let content = window.contentView!
        content.addSubview(tabs)
        NSLayoutConstraint.activate([
            tabs.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            tabs.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            tabs.topAnchor.constraint(equalTo: content.topAnchor),
            tabs.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
        loadSavedConfiguration()
        refreshLoginItem()
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("Use init()") }

    func present(tab: Tab? = nil) {
        guard let window else { return }
        if !window.isVisible && !isSaving {
            loadSavedConfiguration()
        }
        // An error belongs to the attempt the user saw; reopening Settings starts from the real state alone.
        if !window.isVisible { loginError = "" }
        if let tab { select(tab) }
        if tab == .general { scrollGeneralToTop() }
        let selected = (tabs.selectedTabViewItem?.identifier as? String).flatMap(Tab.init(rawValue:))
        DebugLog.write("settings.open tab=\(selected?.rawValue ?? "unknown")")
        generalPane.refreshDiagnostics()
        refreshLoginItem()
        if window.isMiniaturized { window.deminiaturize(nil) }
        Presentation.activateApp()
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }

    /// Opens General with the Exceptions sheet over it. Every path that leads to exceptions comes here.
    func presentExceptions() {
        present(tab: .general)
        guard let window else { return }
        let sheet = exceptions.sheet
        if window.attachedSheet === sheet { return }
        // Another sheet (a server being edited) stays; its own buttons close it first.
        guard window.attachedSheet == nil else {
            DebugLog.write("settings.exceptions.skipped reason=other-sheet")
            return
        }
        exceptions.refreshIfClean()
        exceptions.fitSheet(maximumHeight: window.contentLayoutRect.height - ExceptionsPane.parentMargin)
        DebugLog.write("settings.exceptions.open")
        window.beginSheet(sheet)
    }

    private func closeExceptions() {
        guard let window, window.attachedSheet === exceptions.sheet else { return }
        DebugLog.write("settings.exceptions.close")
        window.endSheet(exceptions.sheet)
    }

    private func select(_ tab: Tab) {
        tabs.selectTabViewItem(withIdentifier: tab.rawValue)
    }

    @objc private func selectToolbarPane(_ sender: NSToolbarItem) {
        if let tab = Tab(rawValue: sender.itemIdentifier.rawValue) { select(tab) }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Tab.allCases.map(\.toolbarIdentifier)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let tab = Tab(rawValue: identifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = tab.title
        item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
        item.target = self
        item.action = #selector(selectToolbarPane)
        return item
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        guard let identifier = tabViewItem?.identifier as? String, let tab = Tab(rawValue: identifier) else { return }
        window?.toolbar?.selectedItemIdentifier = tab.toolbarIdentifier
        // A window of several panes is titled by the pane it shows, and is as tall as that pane needs.
        window?.title = tab.title
        fitWindow(to: tab, animate: window?.isVisible == true)
        if tab == .geoIP { geoIPPane.focusURLField() }
        guard window?.isVisible == true else { return }
        DebugLog.write("settings.tab selected=\(tab.rawValue)")
    }

    /// Resizes the content to the pane's height, keeping the title bar where it is.
    private func fitWindow(to tab: Tab, animate: Bool) {
        guard let window else { return }
        let height = tab == .general ? generalContentHeight : Self.minimumContentHeight
        let frame = window.frame
        var content = window.contentRect(forFrameRect: frame)
        guard content.height != height else { return }
        content.size.height = height
        let size = window.frameRect(forContentRect: content).size
        fittingPane = true
        window.setFrame(NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height),
                        display: true, animate: animate)
        fittingPane = false
    }

    func windowDidResize(_ notification: Notification) {
        guard !fittingPane, let window, tabs.selectedTabViewItem?.identifier as? String == Tab.general.rawValue else { return }
        generalContentHeight = window.contentRect(forFrameRect: window.frame).height
    }

    /// Settings keeps its width, and the zoom button is dimmed as in other Settings windows.
    func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool { false }

    func windowWillClose(_ notification: Notification) {
        DebugLog.write("settings.close")
    }

    func windowDidMiniaturize(_ notification: Notification) {
        DebugLog.write("settings.minimize")
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        DebugLog.write("settings.restore")
    }

    func setBusy(_ busy: Bool) {
        guard busy != operationBusy else { return }
        operationBusy = busy
        exceptions.setBusy(busy)
        updateControls()
    }

    func finish(_ result: Admin.Result, configuration: VPNConfiguration) {
        DebugLog.write("settings.apply.result client=\(configuration.client.rawValue) outcome=\(result.cancelled ? "cancelled" : result.ok ? "succeeded" : "failed")")
        let pending = pendingProfile
        pendingProfile = nil
        let actual = readConfiguration() ?? (result.ok ? configuration : saved)
        if result.ok, let pending, pending.matches(actual) {
            profiles.save(pending)
            message("Active server: " + pending.name)
        } else if result.ok {
            message("The applied server changed. Check the active server.", error: true)
        } else {
            message(result.cancelled ? "Switch canceled." : "Could not apply VPN settings.", error: !result.cancelled)
        }
        saved = actual
        profiles.observe(saved)
        updateControls()
    }

    func reloadIfClean() { reloadIfClean(readConfiguration()) }

    func reloadIfClean(_ configuration: VPNConfiguration?) {
        guard !isSaving, configuration != saved else { return }
        saved = configuration
        profiles.observe(saved)
        message("")
        updateControls()
    }

    func unappliedDraftServer(for client: VPNClient) -> String? {
        guard let saved, saved.client == client else { return nil }
        guard profilesPane.editsActiveEndpoint else { return nil }
        return saved.peer.label
    }

    private func loadSavedConfiguration() {
        availableClients = installedClients()
        saved = readConfiguration()
        profiles.observe(saved)
        updateControls()
    }

    private func addTab(_ id: Tab, _ view: NSView) {
        let tab = NSTabViewItem(identifier: id.rawValue)
        tab.label = id.title
        tab.view = view
        tabs.addTabViewItem(tab)
    }

    private func generalView() -> NSView {
        generalPane.onSetOpenAtLogin = { [weak self] in self?.setOpenAtLogin($0) }
        generalPane.onOpenLoginItems = { [weak self] in
            DebugLog.write("settings.login-item.open-system-settings")
            self?.loginItems.openSystemSettings()
        }
        profilesPane.onActivate = { [weak self] in self?.activate($0) }
        profilesPane.onRemove = { [weak self] in self?.remove($0) }
        profilesPane.onCommit = { [weak self] in self?.commit($0) }
        generalPane.onEditExceptions = { [weak self] in self?.presentExceptions() }
        let view = NSHostingView(rootView: GeneralPane(model: generalPane, servers: profilesPane,
                                                       exceptions: exceptions.model))
        view.sizingOptions = []
        generalHost = view
        return view
    }

    /// The server list heads General, and every "set up a server" path in the app opens General, so the page
    /// starts from its top even when the user left it scrolled down to Diagnostics.
    private func scrollGeneralToTop() {
        func scrollView(in view: NSView) -> NSScrollView? {
            view as? NSScrollView ?? view.subviews.lazy.compactMap(scrollView(in:)).first
        }
        guard let scroll = generalHost.flatMap(scrollView(in:)), let document = scroll.documentView else { return }
        let visible = scroll.contentView.bounds.height
        document.scroll(NSPoint(x: 0, y: document.isFlipped ? 0 : max(0, document.bounds.height - visible)))
    }

    /// The login item can change in System Settings while the app runs, so read it again when the user comes back.
    @objc private func appDidBecomeActive(_ notification: Notification) {
        guard window?.isVisible == true else { return }
        refreshLoginItem()
    }

    /// Shows the real login-item state. A change made elsewhere replaces an error about an earlier attempt.
    func refreshLoginItem() {
        let status = loginItems.status()
        if status != generalPane.loginStatus { loginError = "" }
        showLoginItem(status)
    }

    private func showLoginItem(_ status: LoginItemStatus) {
        generalPane.show(loginStatus: status, installed: LoginItems.isInstalled(loginItems.bundleURL()), error: loginError)
    }

    private func setOpenAtLogin(_ on: Bool) {
        let action = on ? "register" : "unregister"
        DebugLog.write("settings.login-item.select action=\(action)")
        loginError = ""
        do {
            if on {
                guard LoginItems.isInstalled(loginItems.bundleURL()) else {
                    DebugLog.write("settings.login-item.skipped reason=not-in-applications")
                    refreshLoginItem()
                    return
                }
                try loginItems.register()
            } else {
                try loginItems.unregister()
            }
        } catch let error where LoginItems.isAlreadyDone(error, registering: on) {
            DebugLog.write("settings.login-item.result action=\(action) outcome=already-done")
        } catch {
            let nsError = error as NSError
            DebugLog.write("settings.login-item.result action=\(action) outcome=failed domain=\(nsError.domain) code=\(nsError.code)")
            loginError = (on ? "Could not turn on Open at Login: " : "Could not turn off Open at Login: ")
                + nsError.localizedDescription
        }
        let status = loginItems.status()
        if loginError.isEmpty {
            DebugLog.write("settings.login-item.result action=\(action) status=\(status.rawValue)")
            if on && status == .notFound {
                loginError = "macOS could not find VPN Kill Switch to open at login."
            } else if on != (status != .notRegistered && status != .notFound) {
                loginError = on ? "Open at Login did not turn on. Try again." : "Open at Login is still on. Try again."
            }
        }
        showLoginItem(status)
    }

    private func remove(_ original: ServerProfile) {
        reloadIfClean()
        guard !isSaving, !operationBusy, !original.matches(saved) else { return }
        profiles.remove(original.id)
        message("")
        updateControls()
    }

    private func commit(_ draft: ProfileDraft) {
        guard !operationBusy, !isSaving else {
            message("Another operation is in progress. Reopen the server when it finishes.", error: true)
            return
        }
        let wasActive = draft.original?.matches(saved) == true
        reloadIfClean()
        guard let candidate = draft.value, !profiles.rows.contains(where: candidate.duplicates) else { return }
        if let original = draft.original, !profiles.rows.contains(original) || original.matches(saved) != wasActive {
            message("This server changed while it was open. Reopen it to continue.", error: true)
            return
        }
        saveProfile(candidate, editingActive: wasActive)
    }

    private func saveProfile(_ profile: ServerProfile, editingActive: Bool) {
        if editingActive && !profile.matches(saved) {
            activate(profile)
        } else {
            profiles.save(profile)
            message("Server saved.")
            updateControls()
        }
    }

    private func activate(_ profile: ServerProfile) {
        guard !operationBusy, !isSaving, let onApply, let peer = profile.fields.peer,
              !profile.matches(saved) else { return }
        pendingProfile = profile
        message("Applying " + profile.name + "…")
        updateControls()
        onApply(VPNConfiguration(client: profile.client, peer: peer, preserving: saved))
    }

    private func geoIPView() -> NSView {
        geoIPPane.onDownload = { [weak self] in self?.updateDatabase(from: $0, action: "download") }
        geoIPPane.onUpdate = { [weak self] in
            guard let self else { return }
            self.updateDatabase(from: self.geoIP.source, action: "update")
        }
        let view = NSHostingView(rootView: GeoIPPane(model: geoIPPane))
        view.sizingOptions = []
        return view
    }

    private func updateDatabase(from source: String, action: String) {
        DebugLog.write("settings.geoip.select action=\(action)")
        guard !geoIP.downloading else {
            DebugLog.write("settings.geoip.skipped reason=busy")
            return
        }
        geoIP.update(from: source)
        if !geoIP.downloading { DebugLog.write("settings.geoip.skipped reason=invalid-url") }
    }

    private func message(_ text: String, error: Bool = false) {
        profilesPane.show(message: text, isError: error)
    }

    private func updateControls() {
        let initialClient = saved?.client ?? (availableClients.count == 1 ? availableClients.first : nil)
        profilesPane.show(rows: profiles.rows, applied: saved, busy: operationBusy || isSaving, initialClient: initialClient)
    }
}

enum AboutPanel {
    static let guideURL = URL(string: "https://github.com/ivan1911/vpn-kill-switch#readme")!

    static func present() {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["VPNBuildIdentifier"] as? String ?? info["CFBundleShortVersionString"] as? String ?? "—"
        let credits = NSMutableAttributedString(
            string: "Uses the macOS firewall to block internet access outside your selected VPN. Supports Shadowrocket and Happ Plus. Protection stays on when you quit the app.\n\n",
            attributes: [.foregroundColor: NSColor.labelColor]
        )
        credits.append(NSAttributedString(string: "Open Guide", attributes: [
            .link: guideURL
        ]))
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        credits.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: credits.length))
        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: "VPN Kill Switch",
            .applicationVersion: version,
            .credits: credits
        ]
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            options[.applicationIcon] = icon
        }
        Presentation.activateApp()
        NSApp.orderFrontStandardAboutPanel(options: options)
    }
}
