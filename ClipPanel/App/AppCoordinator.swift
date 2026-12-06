//
//  AppCoordinator.swift
//  ClipPanel
//

import AppKit
import Observation
import OSLog

/// Wires the pieces together and owns them for the lifetime of the process.
/// M5 adds the encrypted pin store; M6 fills in the rest of Settings.
@Observable
final class AppCoordinator {
    let store = HistoryStore()
    let permissions: PermissionsModel

    private let hotKeys = HotKeyManager()
    private let panicHotKey = HotKeyManager()
    private let authenticator: any Authenticating
    /// Set when the screen locks while the Touch ID gate is on; cleared by a successful check.
    private(set) var panelNeedsAuthentication = false
    private let pasteboard: any PasteboardSource & PasteboardWriting
    private let monitor: ClipboardMonitor
    private let paster: PasteInjector
    private let panel: PanelController
    private let selection = PanelSelection()

    /// Owns every decision about when the keychain is touched (PLAN.md Item 8).
    let pinPersistence: PinPersistence
    /// Checks for and installs updates, only ever when the user asks.
    let updates: UpdateController
    @ObservationIgnored
    private var expiryTimer: Timer?
    /// How long after pasting a guarded entry the clipboard gets cleared, if it still holds what
    /// we wrote. Matches the convention password managers established.
    static let guardedClearDelay: Duration = .seconds(60)
    @ObservationIgnored
    private lazy var lockObserver = ScreenLockObserver { [weak self] in
        self?.handleScreenLock()
    }
    /// True when pins are being saved, or will be the moment one exists. False means pins made now
    /// live in memory only, and the user is told rather than left to discover it after a restart.
    var pinsPersist: Bool {
        pinPersistence.state == .active || pinPersistence.state == .waitingForFirstPin
    }

    /// Saved pins exist but need the user's keychain approval before they can be read.
    var pinsLocked: Bool { pinPersistence.state == .locked }

    private(set) var panelShortcut = AppPreferences.loadShortcut()

    /// True when the shortcut could not be claimed, usually because another app owns it.
    /// The menu bar item stays the way in.
    private(set) var hotKeyUnavailable = false

    // @ObservationIgnored because the Observable macro cannot transform a lazy property, and these
    // are windows rather than state anything observes. Both are built on first show, which is
    // always after start(), so they see the final hot key registration result.
    @ObservationIgnored
    private lazy var onboardingWindow: HostedWindowController<OnboardingView> = {
        let permissions = self.permissions
        let shortcut = self.panelShortcut
        return HostedWindowController(title: "Welcome to ClipPanel") { [weak self] in
            OnboardingView(permissions: permissions, shortcut: shortcut) {
                self?.finishOnboarding()
            }
        }
    }()

    @ObservationIgnored
    private lazy var settingsWindow: HostedWindowController<SettingsView> = {
        // Takes the coordinator rather than a snapshot, so every tab reflects live state: a shortcut
        // the user just rebound, a permission they just granted, a setting they just changed.
        HostedWindowController(title: "ClipPanel Settings") { [weak self] in
            SettingsView(coordinator: self)
        }
    }()

    init(
        pasteboard: any PasteboardSource & PasteboardWriting = SystemPasteboard(),
        keystrokes: any KeystrokeSending = SystemKeystrokeSender(),
        authenticator: any Authenticating = SystemAuthenticator(),
        pinKeys: any PinKeyProviding = SystemPinKeys(),
        pinsFileURL: @escaping () throws -> URL = { try PinStore.defaultFileURL() },
        updates: UpdateController? = nil
    ) {
        self.pasteboard = pasteboard
        self.authenticator = authenticator
        self.pinPersistence = PinPersistence(keys: pinKeys, fileURL: pinsFileURL)
        self.updates = updates ?? UpdateController(
            fetcher: ScriptUpdateFetcher(),
            installer: BundleUpdateInstaller(),
            currentVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0",
            bundleIdentifier: Bundle.main.bundleIdentifier ?? "com.baraahijazi.ClipPanel"
        )

        // Built through locals rather than self, so each piece can capture the one before it while
        // self is still being initialised.
        let store = self.store
        let selection = self.selection

        let permissions = PermissionsModel(readPasteboardAccess: { pasteboard.access })
        self.permissions = permissions

        store.settings = AppPreferences.loadCaptureSettings()
        store.showSourceAppCaptions = AppPreferences.showSourceAppCaptions

        let monitor = ClipboardMonitor(
            source: pasteboard,
            currentSettings: { store.settings }
        )
        self.monitor = monitor

        let paster = PasteInjector(
            writer: pasteboard,
            keystrokes: keystrokes,
            didWrite: { monitor.markOwnPaste() }
        )
        self.paster = paster

        self.panel = PanelController(
            store: store,
            selection: selection,
            currentAccess: { pasteboard.access },
            paste: { item, plainTextOnly, targetApp in
                // Captures locals rather than self: this closure is built before init finishes.
                await pasteThenTidy(
                    item,
                    plainTextOnly: plainTextOnly,
                    into: targetApp,
                    settings: store.settings,
                    paster: paster,
                    pasteboard: pasteboard,
                    monitor: monitor
                )
            }
        )
    }

    func start(presentOnboarding: Bool = true, persistPins: Bool = true) {
        // Skipped by the self test, which must never reach the real keychain or the real pins file.
        if persistPins {
            store.restore(pinned: pinPersistence.start())
        }
        store.onPinnedItemsChanged = { [pinPersistence] pinned in
            pinPersistence.pinnedItemsChanged(pinned)
        }

        monitor.onCapture = { [weak self] item in
            guard let self else { return }
            store.record(item)
            panel.refreshSizeIfVisible()
            permissions.refresh()
        }
        monitor.onSkip = { [weak self] _ in
            self?.permissions.refresh()
        }
        monitor.start()
        permissions.refresh()

        let registered = registerHotKey(panelShortcut)

        if registered {
            Log.app.info("ClipPanel ready")
        } else {
            Log.app.error("Hot key unavailable; panel reachable from the menu bar only")
        }
        if permissions.pasteboardAccess == .denied {
            Log.app.error("Pasteboard access denied; capture is inert until the user allows it")
        }

        refreshLockObserver()

        // Heal the login item on every launch (see LoginItem.reassert for the field failure this
        // answers). Deliberately gated on the system reporting ENABLED: that is exactly the broken
        // state (record enabled, recorded binary hash stale after an update), and it means a user
        // who disabled ClipPanel in System Settings directly is never fought. Also migrates the
        // intent preference for toggles made before it existed.
        if LoginItem.isEnabled {
            AppPreferences.launchAtLoginDesired = true
            LoginItem.reassert()
        }
        startExpiryTimer()
        registerPanicHotKeyIfEnabled()

        if presentOnboarding, !AppPreferences.hasCompletedOnboarding {
            onboardingWindow.show()
        }
    }

    func stop() {
        monitor.stop()
        hotKeys.unregister()
        panicHotKey.unregister()
        lockObserver.stop()
        expiryTimer?.invalidate()
        expiryTimer = nil
    }

    /// Guarded entries expire on a clock, not only when something else happens to poke the store,
    /// so the sweep needs its own timer. Thirty seconds is far finer than the five-minute default
    /// lifetime it enforces.
    private func startExpiryTimer() {
        guard expiryTimer == nil else { return }
        let timer = Timer(timeInterval: 30, repeats: true) { _ in
            MainActor.assumeIsolated {
                AppCoordinator.sharedExpirySweep?()
            }
        }
        Self.sharedExpirySweep = { [weak self] in self?.sweepExpiredEntries() }
        RunLoop.main.add(timer, forMode: .common)
        expiryTimer = timer
    }

    /// Timer callbacks are not actor-aware; this indirection keeps the closure main-actor bound.
    @MainActor private static var sharedExpirySweep: (() -> Void)?

    func sweepExpiredEntries() {
        if store.sweepExpired() > 0 {
            panel.refreshSizeIfVisible()
        }
    }

    /// What actually happens when the screen locks. Internal so a test can drive it without
    /// faking a distributed notification.
    ///
    /// clearUnpinned, NOT removeEverything: the Settings toggle promises "Pinned entries are
    /// kept", and for one release the code disagreed, wiping pins and their encrypted file at
    /// every lock. removeEverything stays reserved for an explicit forget-everything action,
    /// where destroying pins is the point.
    func handleScreenLock() {
        if AppPreferences.clearOnScreenLock {
            store.clearUnpinned()
        }
        if AppPreferences.requireAuthAfterLock {
            panelNeedsAuthentication = true
        }
        hidePanel()
    }

    // MARK: - Settings

    var captureSettings: CaptureSettings {
        get { store.settings }
        set {
            store.settings = newValue
            AppPreferences.save(newValue)
            // A smaller history has to take effect immediately rather than at the next capture.
            store.enforceLimit()
            panel.refreshSizeIfVisible()
        }
    }

    // MARK: - Menu bar menu (PLAN.md Item 7)

    /// How many recent entries the menu lists; 0 hides the section. Stored here so the menu, which
    /// SwiftUI rebuilds on every open, observes it.
    var recentEntriesInMenu: Int = AppPreferences.recentEntriesInMenu {
        didSet { AppPreferences.recentEntriesInMenu = recentEntriesInMenu }
    }

    var recentEntriesForMenu: [ClipItem] {
        MenuEntryFormatter.recentEntries(from: store.items, limit: recentEntriesInMenu)
    }

    func menuLabel(for item: ClipItem) -> MenuEntryLabel {
        MenuEntryFormatter.label(for: item, guarded: store.settings.isGuarded(item))
    }

    /// Pastes an entry picked from the menu bar menu, through the same path as the panel.
    ///
    /// A status item menu does not activate this app, so whatever is frontmost when the item is
    /// chosen is still the app the user was working in, which is the paste target.
    func pasteFromMenu(_ item: ClipItem) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let target = NSWorkspace.shared.frontmostApplication.flatMap {
            $0.processIdentifier == ownPID ? nil : $0
        }
        Task { [store, paster, pasteboard, monitor] in
            let outcome = await pasteThenTidy(
                item,
                plainTextOnly: false,
                into: target,
                settings: store.settings,
                paster: paster,
                pasteboard: pasteboard,
                monitor: monitor
            )
            if case .failed = outcome {
                NSSound.beep()
            }
        }
    }

    var showSourceAppCaptions: Bool {
        get { store.showSourceAppCaptions }
        set {
            store.showSourceAppCaptions = newValue
            AppPreferences.showSourceAppCaptions = newValue
            panel.refreshSizeIfVisible()
        }
    }

    var clearOnScreenLock: Bool {
        get { AppPreferences.clearOnScreenLock }
        set {
            AppPreferences.clearOnScreenLock = newValue
            refreshLockObserver()
        }
    }

    /// The observer runs when any lock-reactive feature is on; the actions gate themselves.
    private func refreshLockObserver() {
        if AppPreferences.clearOnScreenLock || AppPreferences.requireAuthAfterLock {
            lockObserver.start()
        } else {
            lockObserver.stop()
        }
    }

    var requireAuthAfterLock: Bool {
        get { AppPreferences.requireAuthAfterLock }
        set {
            AppPreferences.requireAuthAfterLock = newValue
            if !newValue { panelNeedsAuthentication = false }
            refreshLockObserver()
        }
    }

    var panicWipeHotKeyEnabled: Bool {
        get { AppPreferences.panicWipeHotKeyEnabled }
        set {
            AppPreferences.panicWipeHotKeyEnabled = newValue
            registerPanicHotKeyIfEnabled()
        }
    }

    /// Everything unpinned, gone, now. Bound to the menu item and, when enabled, ⌃⌥⌘⌫.
    func panicWipe() {
        store.clearUnpinned()
        hidePanel()
        Log.app.info("Panic wipe")
    }

    private func registerPanicHotKeyIfEnabled() {
        if AppPreferences.panicWipeHotKeyEnabled {
            _ = panicHotKey.register(shortcut: .panicDefault) { [weak self] in
                self?.panicWipe()
            }
        } else {
            panicHotKey.unregister()
        }
    }

    var launchAtLogin: Bool {
        get { LoginItem.isEnabled }
        set {
            AppPreferences.launchAtLoginDesired = newValue
            LoginItem.setEnabled(newValue)
        }
    }

    var launchAtLoginNeedsApproval: Bool { LoginItem.needsApproval }

    func exclude(bundleID: String) {
        var settings = captureSettings
        settings.excludedBundleIDs.insert(bundleID)
        captureSettings = settings
    }

    func stopExcluding(bundleID: String) {
        var settings = captureSettings
        settings.excludedBundleIDs.remove(bundleID)
        captureSettings = settings
    }

    /// Rebinds the panel shortcut, keeping the old one if the new combination is already taken.
    @discardableResult
    func updateShortcut(_ shortcut: GlobalShortcut) -> Bool {
        let previous = panelShortcut
        guard registerHotKey(shortcut) else {
            Log.app.error("Could not claim the new shortcut; keeping the previous one")
            registerHotKey(previous)
            return false
        }
        panelShortcut = shortcut
        AppPreferences.save(shortcut)
        return true
    }

    func resetShortcut() {
        AppPreferences.resetShortcut()
        updateShortcut(.panelDefault)
    }

    @discardableResult
    private func registerHotKey(_ shortcut: GlobalShortcut) -> Bool {
        let registered = hotKeys.register(shortcut: shortcut) { [weak self] in
            self?.togglePanel()
        }
        hotKeyUnavailable = !registered
        return registered
    }

    /// Test access to the guarded-clear decision, without the minute of waiting.
    func clearClipboardIfUnchangedForTesting(since changeCount: Int) {
        clearClipboardIfUnchanged(since: changeCount, pasteboard: pasteboard, monitor: monitor)
    }

    /// Asks macOS for the pins key, which may raise the keychain dialog. Called only from an
    /// explicit Unlock button, never at launch. Returns false if the pins are still locked.
    @discardableResult
    func unlockPins() -> Bool {
        guard let saved = pinPersistence.unlock() else { return false }
        store.restore(pinned: saved)
        // Anything pinned while locked was held in memory only; save the merged set.
        pinPersistence.pinnedItemsChanged(store.items.filter(\.isPinned))
        panel.refreshSizeIfVisible()
        return true
    }

    /// Discards the locked pins file and starts over with whatever is pinned right now. The caller
    /// confirms with the user first; the old pins cannot be recovered afterwards.
    func discardLockedPins() {
        pinPersistence.startFresh()
        pinPersistence.pinnedItemsChanged(store.items.filter(\.isPinned))
    }

    // MARK: - Panel

    func togglePanel() {
        if panel.isVisible {
            panel.hide()
            return
        }
        showPanel()
    }

    func showPanel() {
        // Cheap, and the only reliable way to notice a permission change: macOS never calls back.
        permissions.refresh()
        store.sweepExpired()

        guard AppPreferences.requireAuthAfterLock, panelNeedsAuthentication else {
            panel.show()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            if await authenticator.authenticate(reason: "unlock your clipboard history") {
                panelNeedsAuthentication = false
                panel.show()
            }
        }
    }

    func hidePanel() {
        panel.hide()
    }

    var panelIsVisible: Bool { panel.isVisible }
    var panelDiagnostics: PanelController.Diagnostics { panel.diagnostics }
    var panelSelectedID: ClipItem.ID? { selection.selectedID }
    var panelQuery: String { selection.query }
    var panelVisibleCount: Int { panel.visibleItems.count }

    /// Drives the panel's keyboard model without a real key event, for the debug self test.
    @discardableResult
    func sendPanelKeyCommand(_ command: PanelKeyCommand) -> Bool {
        panel.handle(command)
    }

    // MARK: - Windows

    // MARK: - Updates

    /// The menu's "Check for Updates...". This click is the only thing in the app that leads to a
    /// network connection.
    func checkForUpdates() {
        Task {
            await updates.check()
            presentUpdateResult()
        }
    }

    private func presentUpdateResult() {
        let alert = NSAlert()
        switch updates.state {
        case .upToDate:
            alert.messageText = "ClipPanel is up to date"
            alert.informativeText = "You have version \(updates.currentVersion), the latest."
        case .available(let manifest):
            alert.messageText = "ClipPanel \(manifest.version) is available"
            alert.informativeText = "You have \(updates.currentVersion). The update is downloaded from GitHub, checked against the developer's signature, and installed, then ClipPanel reopens. macOS may ask you to allow Accessibility again afterwards."
            alert.addButton(withTitle: "Install and Relaunch")
            alert.addButton(withTitle: "Later")
        case .failed(let error):
            alert.messageText = "Could not update"
            alert.informativeText = error.userMessage
            alert.alertStyle = .warning
        case .idle, .checking, .installing, .installed:
            return
        }

        // An accessory app has to come forward itself, or the alert opens behind everything.
        NSApp.activate()
        let response = alert.runModal()

        if case .available = updates.state, response == .alertFirstButtonReturn {
            Task {
                // On success this relaunches the app and never returns here.
                await updates.installAvailable()
                presentUpdateResult()
            }
        }
    }

    /// The tab Settings shows; observed by SettingsView so a caller can pick it before opening.
    var settingsTab: SettingsTab = .general

    /// Opens Settings, optionally on a specific tab (the menu's status rows go straight to the tab
    /// that fixes what they report).
    func showSettings(tab: SettingsTab? = nil) {
        if let tab { settingsTab = tab }
        permissions.refresh()
        settingsWindow.show()
    }

    func showOnboarding() {
        onboardingWindow.show()
    }

    private func finishOnboarding() {
        AppPreferences.hasCompletedOnboarding = true
        onboardingWindow.close()
    }

    // MARK: - Capture controls

    var isPaused: Bool { store.settings.isPaused }
    var pasteboardAccess: PasteboardAccess { permissions.pasteboardAccess }
    /// False means copy-only mode, which works, just with one extra keystroke from the user.
    var canPasteAutomatically: Bool { permissions.accessibilityGranted }
    var monitorIsRunning: Bool { monitor.isRunning }

    func togglePause() {
        store.settings.isPaused.toggle()
        Log.app.info("Capture \(self.store.settings.isPaused ? "paused" : "resumed", privacy: .public)")
    }

    func clearHistory() {
        store.clearUnpinned()
        panel.refreshSizeIfVisible()
    }
}

/// A minute after pasting a guarded entry, the clipboard gets taken back off the system pasteboard,
/// exactly as password managers do with their own copies (REVIEW.md part 2). This is the decision
/// half: it fires only if the clipboard still holds what we wrote. A newer copy, from anywhere,
/// cancels the cleanup by definition, which the change counter tells us for free.
/// The one paste path, shared by the panel and the menu bar menu so they cannot drift: paste, then,
/// for a guarded entry with the cleanup setting on, schedule the clipboard clear.
private func pasteThenTidy(
    _ item: ClipItem,
    plainTextOnly: Bool,
    into targetApp: NSRunningApplication?,
    settings: CaptureSettings,
    paster: PasteInjector,
    pasteboard: any PasteboardSource & PasteboardWriting,
    monitor: ClipboardMonitor
) async -> PasteOutcome {
    let outcome = await paster.paste(item, plainTextOnly: plainTextOnly, into: targetApp)
    if case .failed = outcome {
        // Nothing was written, so there is nothing to clean up.
    } else if settings.isGuarded(item), settings.clearClipboardAfterPastingGuarded {
        let countAtPaste = pasteboard.changeCount
        Task {
            try? await Task.sleep(for: AppCoordinator.guardedClearDelay)
            clearClipboardIfUnchanged(since: countAtPaste, pasteboard: pasteboard, monitor: monitor)
        }
    }
    return outcome
}

private func clearClipboardIfUnchanged(
    since changeCount: Int,
    pasteboard: any PasteboardSource & PasteboardWriting,
    monitor: ClipboardMonitor
) {
    guard pasteboard.changeCount == changeCount else { return }
    pasteboard.write([])
    monitor.markOwnPaste()
    Log.paste.info("Cleared the clipboard after a guarded paste")
}
