import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine
import SwiftUI

@main
struct MacInBox {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppController()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settings = Preferences()
    private let caffeine = Caffeine()
    private let monitor = SystemMonitor()
    private let cleaner = Cleaner()
    private let picker = Picker()
    private let updater = AppUpdater()
    private lazy var input = InputFilter { [weak self] type, event in
        self?.handleInput(type: type, event: event) ?? false
    }
    private var statusItem: NSStatusItem?
    private var statsItem: NSMenuItem?
    private var menuIsOpen = false
    private var settingsWindow: NSWindow?
    private var changes: AnyCancellable?
    private var observers: [NSObjectProtocol] = []
    private var pollTimer: Timer?
    private var previewTimer: Timer?
    private var updateTimer: Timer?
    private var tabGesture: TabGesture?
    private var recentApps: [NSRunningApplication] = []
    private var consumeTabUp = false
    private var releasingCleanKey: UInt16?
    private var releaseTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "MacInBox"
        statusItem.button?.toolTip = "MacInBox"
        // Fixed-width digits keep the neighbouring menu bar items from shifting.
        statusItem.button?.font = .monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        self.statusItem = statusItem

        caffeine.onStateChange = { [weak self] in self?.updateStatusItem() }
        monitor.onUpdate = { [weak self] in
            self?.updateStatusItem()
            self?.resizeStatsView()
        }
        cleaner.onFinish = { [weak self] key in self?.finishCleaning(releasing: key) }
        picker.onClose = { [weak self] in self?.tabGesture = nil }
        picker.onChoose = { target in
            DispatchQueue.main.async {
                WindowInventory.focus(target) { success in
                    if !success { NSSound.beep() }
                }
            }
        }

        if ProcessInfo.processInfo.arguments.contains("--smoke-test") {
            smokeTest()
            return
        }

        changes = settings.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.refreshServices() }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        if let front = NSWorkspace.shared.frontmostApplication { remember(front) }
        observers.append(workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                               object: nil, queue: .main) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { self?.remember(app) }
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.picker.close()
                self?.refreshPreviews()
            }
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.cleaner.finish() }
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.caffeine.refreshAfterWake() }
        })
        pollTimer = schedule(every: 1) { [weak self] in self?.refreshInput() }
        previewTimer = schedule(every: 5) { [weak self] in self?.refreshPreviews() }
        updateTimer = schedule(every: 6 * 3600) { [weak self] in
            guard let self, self.settings.autoCheckUpdates, !self.cleaner.isActive else { return }
            self.updater.checkAutomaticallyIfNeeded(enabled: true)
        }
        refreshServices()
        handlePostLaunchChecks()
    }

    func applicationWillTerminate(_ notification: Notification) {
        pollTimer?.invalidate()
        previewTimer?.invalidate()
        updateTimer?.invalidate()
        releaseTimer?.invalidate()
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers.removeAll()
        cleaner.onFinish = nil
        cleaner.finish()
        caffeine.stop()
        monitor.stop()
        input.stop()
        picker.close()
        picker.clearPreviews()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        statsItem = nil
        if settings.showStats {
            addStatsItem(to: menu)
            menu.addItem(.separator())
        }
        if settings.showCaffeine {
            addCaffeineItems(to: menu)
        }
        if settings.showCleaner {
            addMenuItem("Mode nettoyage…", action: #selector(showCleaner), image: "sparkles", to: menu)
        }
        if settings.showSwitcher {
            addMenuItem("Vue des fenêtres", action: #selector(showPicker), image: "macwindow.on.rectangle", to: menu)
        }
        if settings.showCaffeine || settings.showCleaner || settings.showSwitcher { menu.addItem(.separator()) }
        addMenuItem("Réglages…", action: #selector(showSettings), key: ",", to: menu)
        if let update = updater.availableUpdate {
            addMenuItem("Mise à jour disponible (\(update.version))…", action: #selector(checkUpdatesFromMenu),
                        image: "arrow.down.circle.fill", to: menu)
        } else {
            addMenuItem("Vérifier les mises à jour…", action: #selector(checkUpdatesFromMenu), to: menu)
        }
        addMenuItem("Quitter MacInBox", action: #selector(NSApplication.terminate(_:)), key: "q", to: menu)
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
        refreshMonitor()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
        refreshMonitor()
    }

    private func addStatsItem(to menu: NSMenu) {
        let item = NSMenuItem()
        let view = NSHostingView(rootView: StatsMenuView(monitor: monitor))
        view.setFrameSize(view.fittingSize)
        item.view = view
        menu.addItem(item)
        statsItem = item
    }

    /// Rows such as the battery or the fans only appear after the first reading.
    private func resizeStatsView() {
        guard menuIsOpen, let view = statsItem?.view else { return }
        let size = view.fittingSize
        if view.frame.size != size { view.setFrameSize(size) }
    }

    /// Nothing is measured while the menu is closed and the menu bar shows no value.
    private func refreshMonitor() {
        if !settings.barMetrics.isEmpty || (menuIsOpen && settings.showStats) { monitor.start() }
        else { monitor.stop() }
        updateStatusItem()
    }

    private func addMenuItem(_ title: String, action: Selector, key: String = "", image: String? = nil, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = action == #selector(NSApplication.terminate(_:)) ? NSApp : self
        if let image { item.image = NSImage(systemSymbolName: image, accessibilityDescription: nil) }
        menu.addItem(item)
    }

    private func addCaffeineItems(to menu: NSMenu) {
        let toggleTitle: String
        let toggleImage: String
        let toggleState: NSControl.StateValue
        if caffeine.isActive {
            toggleTitle = caffeine.remainingTimeLabel.map { "Anti-veille actif (\($0))" } ?? "Anti-veille actif"
            toggleImage = "cup.and.saucer.fill"
            toggleState = .on
        } else {
            toggleTitle = settings.caffeineDuration == .indefinite
                ? "Empêcher la veille"
                : "Empêcher la veille (\(settings.caffeineDuration.shortLabel))"
            toggleImage = "cup.and.saucer"
            toggleState = .off
        }
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(toggleCaffeine), keyEquivalent: "")
        toggleItem.target = self
        toggleItem.image = NSImage(systemSymbolName: toggleImage, accessibilityDescription: nil)
        toggleItem.state = toggleState
        menu.addItem(toggleItem)

        let durationItem = NSMenuItem(title: "Empêcher la veille pendant", action: nil, keyEquivalent: "")
        durationItem.image = NSImage(systemSymbolName: "timer", accessibilityDescription: nil)
        let submenu = NSMenu()
        for duration in CaffeineDuration.allCases {
            let item = NSMenuItem(title: duration.label, action: #selector(selectCaffeineDuration(_:)), keyEquivalent: "")
            item.target = self
            item.tag = duration.rawValue
            if caffeine.isActive && caffeine.activeDuration == duration {
                item.state = .on
            }
            submenu.addItem(item)
        }
        if caffeine.isActive {
            submenu.addItem(.separator())
            let stopItem = NSMenuItem(title: "Désactiver", action: #selector(stopCaffeine), keyEquivalent: "")
            stopItem.target = self
            submenu.addItem(stopItem)
        }
        durationItem.submenu = submenu
        menu.addItem(durationItem)
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        let metrics = BarMetric.allCases.filter(settings.barMetrics.contains).compactMap { $0.text(monitor.snapshot) }
        button.title = (["MacInBox"] + metrics).joined(separator: "  ")
        if caffeine.isActive {
            let image = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: "Anti-veille actif")
            image?.isTemplate = true
            button.image = image
            button.imagePosition = .imageLeading
            button.toolTip = "MacInBox — \(caffeine.statusLabel)"
        } else {
            button.image = nil
            button.toolTip = "MacInBox"
        }
    }

    @objc private func toggleCaffeine() {
        if !caffeine.toggle(defaultDuration: settings.caffeineDuration,
                             keepDisplayAwake: settings.caffeineKeepDisplayAwake) {
            showAlert("Anti-veille indisponible", "Impossible de lancer /usr/bin/caffeinate.")
        }
    }

    @objc private func selectCaffeineDuration(_ sender: NSMenuItem) {
        guard let duration = CaffeineDuration(rawValue: sender.tag) else { return }
        if !caffeine.start(duration: duration, keepDisplayAwake: settings.caffeineKeepDisplayAwake) {
            showAlert("Anti-veille indisponible", "Impossible de lancer /usr/bin/caffeinate.")
        }
    }

    @objc private func stopCaffeine() {
        caffeine.stop()
    }

    @objc private func showCleaner() {
        guard !cleaner.isActive else { return }
        let prompt = NSAlert()
        prompt.messageText = "Mode nettoyage"
        prompt.informativeText = "L’écran devient noir pendant \(settings.cleaningDuration) secondes. Le clavier et les dispositifs de pointage sont neutralisés. Maintiens \(settings.unlock.label) pendant 3 secondes pour sortir plus tôt."
        prompt.addButton(withTitle: "Démarrer")
        prompt.addButton(withTitle: "Annuler")
        NSApp.activate()
        guard prompt.runModal() == .alertFirstButtonReturn else { return }
        // Let the confirmation click and Return key transition finish first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.startCleaning() }
    }

    private func startCleaning() {
        guard AXIsProcessTrusted() else {
            authorizeAccessibility()
            return
        }
        picker.close()
        tabGesture = nil
        finishReleasingCleanKey()
        guard input.install(pointer: true) else {
            showAlert("Mode nettoyage indisponible", "macOS a refusé le filtre d’événements. Vérifie l’Accessibilité dans les Réglages système, puis relance MacInBox.")
            return
        }
        cleaner.start(shortcut: settings.unlock, duration: TimeInterval(settings.cleaningDuration))
        if !cleaner.isActive { refreshInput() }
    }

    @objc private func showPicker() {
        guard !cleaner.isActive else { return }
        guard AXIsProcessTrusted() else {
            authorizeAccessibility()
            return
        }
        picker.open(scope: nil, step: nil, includePreviews: settings.previewsEnabled)
    }

    @objc private func showSettings() {
        if settingsWindow == nil {
            let view = SettingsView(preferences: settings, updater: updater, caffeine: caffeine,
                                    checkPermissions: refreshServices,
                                    authorizeAccessibility: authorizeAccessibility, authorizeCapture: authorizeCapture,
                                    installToApplications: installToApplications, toggleCaffeine: toggleCaffeine)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Réglages de MacInBox"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func checkUpdatesFromMenu() {
        guard !cleaner.isActive else { return }
        if let update = updater.availableUpdate {
            updater.promptToInstall(update)
        } else {
            updater.checkForUpdates(interactive: true)
        }
    }

    private func installToApplications() {
        guard !cleaner.isActive else { return }
        do {
            try updater.installCurrentBundleToApplications()
        } catch {
            showAlert("Installation impossible", error.localizedDescription)
        }
    }

    private func handlePostLaunchChecks() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: AppUpdater.hadAccessibilityKey) != nil {
            let wasTrusted = defaults.bool(forKey: AppUpdater.hadAccessibilityKey)
            defaults.removeObject(forKey: AppUpdater.hadAccessibilityKey)
            defaults.removeObject(forKey: AppUpdater.updatedFromVersionKey)
            if wasTrusted && !AXIsProcessTrusted() {
                showSettings()
            }
        } else if AppLocation.shouldPromptInstallOnLaunch() {
            let prompt = NSAlert()
            prompt.messageText = "Installer MacInBox dans Applications ?"
            prompt.informativeText = "Déplacer MacInBox dans /Applications permet d’activer le lancement au démarrage de macOS et de gérer les mises à jour depuis GitHub."
            prompt.addButton(withTitle: "Installer dans Applications")
            prompt.addButton(withTitle: "Plus tard")
            NSApp.activate()
            if prompt.runModal() == .alertFirstButtonReturn {
                installToApplications()
                return
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.settings.autoCheckUpdates, !self.cleaner.isActive else { return }
            self.updater.checkAutomaticallyIfNeeded(enabled: true)
        }
    }

    private func authorizeAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if AXIsProcessTrustedWithOptions(options) {
            refreshServices()
        } else {
            openPrivacySettings("Privacy_Accessibility")
        }
    }

    private func authorizeCapture() {
        settings.previewsEnabled = true
        if CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() {
            refreshPreviews()
        } else {
            openPrivacySettings("Privacy_ScreenCapture")
        }
    }

    private func openPrivacySettings(_ section: String) {
        let privacy = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"
        let workspace = NSWorkspace.shared
        if let page = URL(string: privacy + "?" + section), workspace.open(page) { return }
        if let generalPage = URL(string: privacy), workspace.open(generalPage) { return }
        showAlert("Ouvre les Réglages Système", "Dans Confidentialité et sécurité, sélectionne l’autorisation concernée, puis active MacInBox.")
    }

    private func showAlert(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        NSApp.activate()
        alert.runModal()
    }

    private func refreshServices() {
        caffeine.updateKeepDisplayAwake(settings.caffeineKeepDisplayAwake)
        refreshMonitor()
        refreshInput()
        if !settings.previewsEnabled { picker.clearPreviews() }
        else { refreshPreviews() }
    }

    private func finishCleaning(releasing key: UInt16?) {
        guard let key, input.isEnabled else { refreshInput(); return }
        // Keep swallowing repeats until the exit key is released. Pointer events
        // pass through as soon as the black shields are gone.
        releasingCleanKey = key
        let timer = Timer(timeInterval: 5, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.finishReleasingCleanKey() }
        }
        releaseTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func finishReleasingCleanKey() {
        guard releasingCleanKey != nil else { return }
        releasingCleanKey = nil
        releaseTimer?.invalidate()
        releaseTimer = nil
        refreshInput()
    }

    private func refreshInput() {
        if cleaner.isActive {
            if !input.isEnabled || !AXIsProcessTrusted() { cleaner.finish() }
            return
        }
        if releasingCleanKey != nil, input.isEnabled { return }
        if settings.switcherEnabled && AXIsProcessTrusted() {
            _ = input.install(pointer: false)
        } else {
            input.stop()
            if tabGesture != nil { picker.close() }
            tabGesture = nil
            consumeTabUp = false
        }
    }

    private func refreshPreviews() {
        if settings.previewsEnabled && settings.switcherEnabled && !cleaner.isActive {
            picker.refreshPreviews()
        }
    }

    private func handleInput(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            DispatchQueue.main.async { [weak self] in self?.refreshInput() }
            return false
        }
        if cleaner.isActive { return cleaner.handle(type: type, event: event) }
        if let key = releasingCleanKey,
           (type == .keyDown || type == .keyUp), event.keyCode == key {
            if type == .keyUp {
                DispatchQueue.main.async { [weak self] in self?.finishReleasingCleanKey() }
            }
            return true
        }
        guard settings.switcherEnabled else { return false }

        if type == .flagsChanged {
            let modifiers = event.shortcutModifiers
            let timestamp = event.timestamp
            DispatchQueue.main.async { [weak self] in self?.finishTabGesture(modifiers: modifiers, timestamp: timestamp) }
            return false
        }
        if type == .keyUp, event.keyCode == UInt16(kVK_Tab), consumeTabUp {
            consumeTabUp = false
            return true
        }
        guard type == .keyDown, event.keyCode == UInt16(kVK_Tab) else { return false }
        let modifiers = event.shortcutModifiers.subtracting(.shift)
        guard modifiers == .command || modifiers == .option else { return false }
        consumeTabUp = true
        let step = event.shortcutModifiers.contains(.shift) ? -1 : 1
        let timestamp = event.timestamp
        DispatchQueue.main.async { [weak self] in
            self?.pressTab(modifier: modifiers, step: step, timestamp: timestamp)
        }
        return true
    }

    private func pressTab(modifier: NSEvent.ModifierFlags, step: Int, timestamp: CGEventTimestamp) {
        guard settings.switcherEnabled, !cleaner.isActive else { return }
        if var gesture = tabGesture, gesture.modifier == modifier {
            // A second Tab means the user is cycling, even inside the initial delay.
            gesture.hasCycled = true
            tabGesture = gesture
            if !picker.isVisible { presentPicker(for: gesture) }
            picker.move(by: step)
            return
        }

        let sourcePID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard modifier != .option || sourcePID != nil else { return }
        picker.close()
        let gesture = TabGesture(modifier: modifier, startedAt: timestamp, sourcePID: sourcePID, initialStep: step)
        tabGesture = gesture
        if gesture.waitsForPicker {
            DispatchQueue.main.asyncAfter(deadline: .now() + TabGesture.pickerDelay) { [weak self] in
                guard let self, let current = self.tabGesture, current.id == gesture.id,
                      !current.hasCycled else { return }
                self.presentPicker(for: current)
            }
        } else {
            presentPicker(for: gesture)
        }
    }

    private func presentPicker(for gesture: TabGesture) {
        picker.open(scope: gesture.modifier == .option ? gesture.sourcePID : nil, step: gesture.initialStep,
                    includePreviews: settings.previewsEnabled)
    }

    private func finishTabGesture(modifiers: NSEvent.ModifierFlags, timestamp: CGEventTimestamp) {
        guard let gesture = tabGesture, !modifiers.contains(gesture.modifier) else { return }
        tabGesture = nil
        if gesture.isQuickSwitch(releasedAt: timestamp) {
            picker.close()
            if gesture.modifier == .command {
                activatePreviousApp(excluding: gesture.sourcePID)
            } else if let pid = gesture.sourcePID {
                picker.switchToNextWindow(in: pid, includePreviews: settings.previewsEnabled)
            }
        } else {
            if !picker.isVisible { presentPicker(for: gesture) }
            picker.commit()
        }
    }

    private func remember(_ app: NSRunningApplication) {
        guard app.activationPolicy == .regular else { return }
        recentApps.removeAll { $0 == app || $0.isTerminated }
        recentApps.insert(app, at: 0)
        if recentApps.count > 16 { recentApps.removeLast() }
    }

    private func activatePreviousApp(excluding sourcePID: pid_t?) {
        let previous = recentApps.first { !$0.isTerminated && $0.processIdentifier != sourcePID }
        let fallback = previous == nil ? WindowInventory.onScreen().first { $0.pid != sourcePID } : nil
        guard let target = previous ?? fallback.flatMap({ NSRunningApplication(processIdentifier: $0.pid) }) else { return }
        if NSApp.isActive { NSApp.yieldActivation(to: target) }
        if target.isHidden { target.unhide() }
        target.activate(options: [])
    }

    private func schedule(every interval: TimeInterval, action: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            Task { @MainActor in action() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func smokeTest() {
        guard let menu = statusItem?.menu, let screen = NSScreen.main else {
            print("MacInBox smoke: no GUI")
            exit(1)
        }
        menuNeedsUpdate(menu)
        let expectedVisibleItems = 3 + (settings.showStats ? 1 : 0) + (settings.showCaffeine ? 2 : 0) + (settings.showCleaner ? 1 : 0) + (settings.showSwitcher ? 1 : 0)
        guard menu.items.filter({ !$0.isSeparatorItem }).count == expectedVisibleItems else { exit(2) }
        picker.open(scope: nil, step: nil, includePreviews: false)
        guard picker.isVisible else { exit(3) }
        picker.close()
        let model = PickerModel()
        model.entries = [
            WindowCandidate(id: 1, pid: 1, appName: "Finder", title: "Dossier",
                            bounds: .zero, onScreen: true, icon: nil),
            WindowCandidate(id: 2, pid: 2, appName: "Safari", title: "Écran",
                            bounds: .zero, onScreen: false, icon: nil)
        ]
        model.selection = 1
        model.move(-5)
        guard model.selectedWindow?.id == 2 else { exit(4) }
        model.query = "safari ecran"
        guard model.filtered.map(\.id) == [2] else { exit(5) }
        smokeTestInventory()
        smokeTestTabGestures()
        smokeTestUpdater()
        smokeTestCaffeine(menu: menu)
        smokeTestStats()
        monitor.start()

        guard caffeine.start(seconds: 1, keepDisplayAwake: false) else { exit(28) }
        // Check the visible countdown without installing a system input filter.
        var countdownSteps = 0
        cleaner.onFinish = { [weak self] _ in
            guard let self, !self.caffeine.isActive, self.statusItem?.button?.image == nil else { exit(28) }
            guard countdownSteps == 6 else { exit(7) }
            // The monitor has been running since the start of the countdown.
            let stats = self.monitor.snapshot
            print("MacInBox smoke: \(stats)")
            guard let cpu = stats.cpu, (0...1).contains(cpu),
                  let memory = stats.memory, memory.used > 0, memory.used < memory.total,
                  stats.network != nil, stats.disk != nil, let free = stats.diskFree, free > 0 else { exit(30) }
            print("MacInBox smoke: menu, picker and countdown 5–1 on \(Int(screen.frame.width))×\(Int(screen.frame.height))")
            NSApp.terminate(nil)
        }
        cleaner.start(shortcut: settings.unlock, duration: 5.4)
        guard cleaner.isActive else { exit(6) }
        for (index, expected) in ["", "5", "4", "3", "2", "1"].enumerated() {
            let delay = index == 0 ? 0.1 : Double(index) - 0.25
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                let panels = NSApp.windows.filter { $0.isVisible && $0.level == .screenSaver }
                let labels = panels.compactMap { panel in
                    panel.contentView?.subviews.compactMap { $0 as? NSTextField }.first
                }
                guard panels.count == NSScreen.screens.count, labels.count == panels.count,
                      labels.allSatisfy({ $0.stringValue == expected && $0.isHidden == expected.isEmpty }) else {
                    print("MacInBox smoke: unexpected countdown at step \(index)")
                    exit(8)
                }
                countdownSteps += 1
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { exit(9) }
    }

    private func smokeTestInventory() {
        let live = CGRect(x: 0, y: 33, width: 1728, height: 1084)
        let otherSpace = CGRect(x: 120, y: 100, width: 1000, height: 720)
        let frames = [live, CGRect(x: 0, y: 617, width: 500, height: 500),
                      CGRect(x: 464, y: 275, width: 800, height: 600), live, otherSpace]
        let surfaces = frames.enumerated().map { index, frame in
            WindowCandidate(id: CGWindowID(index + 1), pid: 1, appName: "Claude",
                            title: "", bounds: frame, onScreen: index == 0, icon: nil)
        }
        let main = WindowInventory.AccessibleWindow(title: "Fenêtre principale", bounds: live)
        let secondary = WindowInventory.AccessibleWindow(title: "Autre Space", bounds: otherSpace)
        let confirmed = WindowInventory.reconcile(surfaces, with: [main, secondary], capturedIDs: [])
        guard confirmed.map(\.id) == [1, 5] else { exit(10) }
        let remembered = WindowInventory.reconcile(surfaces, with: [main], capturedIDs: [5])
        guard remembered.map(\.id) == [1, 5] else { exit(11) }

        var titled = surfaces
        titled[0].title = main.title
        titled[3].title = "Deuxième fenêtre de même taille"
        guard WindowInventory.reconcile(titled, with: [main], capturedIDs: []).map(\.id) == [1, 4] else { exit(12) }
        smokeTestChromeWindowMatching(bounds: live)

        let claude = WindowInventory.snapshot().filter { $0.appName == "Claude" }
        if !claude.isEmpty {
            let visible = claude.filter { $0.isKnownWindow(capturedIDs: []) }
            print("MacInBox smoke: Claude \(claude.count) Quartz entries → \(visible.count) initial picker tiles")
        }
        print("MacInBox smoke: window inventory regression checks passed")
    }

    private func smokeTestChromeWindowMatching(bounds: CGRect) {
        let app = "Google Chrome"
        let first = WindowCandidate(id: 1, pid: 1, appName: app, title: "", bounds: bounds, onScreen: true, icon: nil)
        let second = WindowCandidate(id: 2, pid: 1, appName: app, title: "", bounds: bounds, onScreen: true, icon: nil)
        let titleA = "Page A - Google Chrome – Perso"
        let titleB = "Page B - Google Chrome – Travail"
        var accessible = [WindowInventory.AccessibleWindow(title: titleB, bounds: bounds),
                          WindowInventory.AccessibleWindow(title: titleA, bounds: bounds, isFocused: true)]
        let windows = WindowInventory.reconcile([first, second], with: accessible, capturedIDs: [], frontID: 1)
        guard windows.map(\.title) == [titleA, titleB],
              WindowInventory.matchingWindow(second, among: accessible, currentWindow: first) == 0 else { exit(16) }

        accessible[0].isFocused = true
        accessible[1].isFocused = false
        guard WindowInventory.matchingWindow(first, among: accessible, currentWindow: second) == 1,
              WindowInventory.matchingMenuItem(["Page A", "Page B"], title: titleB, appName: app) == 1,
              WindowInventory.matchingMenuItem(["Page B", "Page B"], title: titleB, appName: app) == nil else { exit(17) }
        let third = WindowCandidate(id: 3, pid: 1, appName: app, title: "", bounds: bounds, onScreen: false, icon: nil)
        let threeWindows = [
            WindowInventory.AccessibleWindow(title: titleB, bounds: bounds, id: 2),
            WindowInventory.AccessibleWindow(title: titleA, bounds: bounds, isFocused: true, id: 1),
            WindowInventory.AccessibleWindow(title: titleA, bounds: bounds, id: 3)
        ]
        guard WindowInventory.matchingWindow(third, among: threeWindows, currentWindow: first) == 2,
              WindowInventory.reconcile([first, second, third], with: threeWindows,
                                        capturedIDs: [], frontID: 1).map(\.id) == [1, 2, 3] else { exit(18) }
        print("MacInBox smoke: overlapping Chrome windows and Window menu checks passed")
    }

    private func smokeTestTabGestures() {
        var command = TabGesture(modifier: .command, startedAt: 1_000_000_000, sourcePID: 1, initialStep: 1)
        guard command.waitsForPicker, command.isQuickSwitch(releasedAt: 1_075_000_000),
              !command.isQuickSwitch(releasedAt: 1_160_000_000) else { exit(13) }
        command.hasCycled = true
        guard !command.isQuickSwitch(releasedAt: 1_075_000_000) else { exit(14) }
        let option = TabGesture(modifier: .option, startedAt: command.startedAt, sourcePID: 1, initialStep: 1)
        guard option.waitsForPicker, option.isQuickSwitch(releasedAt: 1_075_000_000),
              !option.isQuickSwitch(releasedAt: 1_160_000_000) else { exit(15) }
        print("MacInBox smoke: quick Command-Tab, hold and Option-Tab checks passed")
    }

    private func smokeTestUpdater() {
        guard let v01 = AppVersion("0.1"),
              let v010 = AppVersion("v0.1.0"),
              let v020 = AppVersion("v0.2.0"),
              let v0100 = AppVersion("0.10.0"),
              let vPre = AppVersion("0.2.0-beta.1"),
              v01 == v010, v020 > v010, v0100 > v020, v020 > vPre,
              AppVersion("invalid") == nil, AppVersion("1.0.0-") == nil else {
            exit(19)
        }

        let userApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/MacInBox.app")
        guard AppLocation.isInApplications(URL(fileURLWithPath: "/Applications/MacInBox.app")),
              AppLocation.isInApplications(userApps),
              !AppLocation.isInApplications(URL(fileURLWithPath: "/tmp/MacInBox.app")) else {
            exit(20)
        }

        guard (try? AppUpdater.evaluateRelease(data: Data(), statusCode: 404, currentVersion: "0.1.0")) == nil else {
            exit(21)
        }

        let samePayload = Data("""
        {"tag_name":"v0.1.0","html_url":"https://github.com/Shengael/macInBox/releases/tag/v0.1.0","draft":false,"prerelease":false,"assets":[]}
        """.utf8)
        let prePayload = Data("""
        {"tag_name":"v0.2.0-beta.1","html_url":"https://github.com/Shengael/macInBox/releases/tag/v0.2.0-beta.1","draft":false,"prerelease":true,"assets":[]}
        """.utf8)
        let newerPayload = Data("""
        {"tag_name":"v0.2.0","body":"Notes","html_url":"https://github.com/Shengael/macInBox/releases/tag/v0.2.0","draft":false,"prerelease":false,"assets":[{"name":"MacInBox.zip","browser_download_url":"https://github.com/Shengael/macInBox/releases/download/v0.2.0/MacInBox.zip"}]}
        """.utf8)
        let untrustedPayload = Data("""
        {"tag_name":"v0.2.0","html_url":"https://github.com/Shengael/macInBox/releases/tag/v0.2.0","draft":false,"prerelease":false,"assets":[{"name":"MacInBox.zip","browser_download_url":"https://evil.example/MacInBox.zip"}]}
        """.utf8)
        guard (try? AppUpdater.evaluateRelease(data: samePayload, statusCode: 200, currentVersion: "0.1.0")) == nil,
              (try? AppUpdater.evaluateRelease(data: prePayload, statusCode: 200, currentVersion: "0.1.0")) == nil,
              let update = try? AppUpdater.evaluateRelease(data: newerPayload, statusCode: 200, currentVersion: "0.1.0"),
              update.version == v020, update.assetName == "MacInBox.zip" else {
            exit(22)
        }
        do {
            _ = try AppUpdater.evaluateRelease(data: untrustedPayload, statusCode: 200, currentVersion: "0.1.0")
            exit(22)
        } catch UpdaterError.untrustedDownloadHost {
            // Expected rejection for non-GitHub hosts.
        } catch {
            exit(22)
        }

        guard let info = try? BundleVerifier.signingInfo(at: Bundle.main.bundleURL),
              info.identifier == (Bundle.main.bundleIdentifier ?? "local.macinbox.app") else {
            exit(23)
        }

        guard (try? BundleVerifier.evaluateTeamTransition(currentTeamID: "TEAM1", candidateTeamID: "TEAM1")) == .valid(teamID: "TEAM1"),
              (try? BundleVerifier.evaluateTeamTransition(currentTeamID: nil, candidateTeamID: nil)) == .valid(teamID: nil),
              (try? BundleVerifier.evaluateTeamTransition(currentTeamID: nil, candidateTeamID: "TEAM1")) == .valid(teamID: "TEAM1"),
              (try? BundleVerifier.evaluateTeamTransition(currentTeamID: "TEAM1", candidateTeamID: nil)) == .requiresAdhocConfirmation(currentTeamID: "TEAM1") else {
            exit(24)
        }
        do {
            _ = try BundleVerifier.evaluateTeamTransition(currentTeamID: "TEAM1", candidateTeamID: "TEAM2")
            exit(24)
        } catch UpdaterError.teamMismatch {
            // Expected hard rejection when signing teams diverge.
        } catch {
            exit(24)
        }
        print("MacInBox smoke: updater version, release, location and signature checks passed")
    }

    private func smokeTestStats() {
        let before = ByteCounters(values: [1: (1_000, 500), 2: (9_000, 9_000)], time: 10)
        // Drive 2 restarted from zero and drive 3 was just plugged in: neither may create a spike.
        let after = ByteCounters(values: [1: (3_000, 1_500), 2: (10, 10), 3: (1_000_000, 1_000_000)], time: 12)
        guard let rate = after.rate(since: before), rate.input == 1_000, rate.output == 500,
              after.rate(since: nil) == nil, before.rate(since: after) == nil,
              SMC.decode([0x00, 0x00, 0x48, 0x42], type: "flt ") == 50,
              SMC.decode([0x32, 0x80], type: "sp78") == 50.5,
              SMC.decode([0x12, 0xC0], type: "fpe2") == 1_200,
              SMC.decode([0x32], type: "sp78") == nil,
              StatsFormat.bytes(0) == "0 o", StatsFormat.bytes(1_250_000) == "1,2 Mo",
              StatsFormat.bytes(32 * 1_073_741_824, base: 1024) == "32 Go",
              StatsFormat.percent(0.126) == "13 %", StatsFormat.duration(minutes: 65) == "1 h 05" else {
            exit(29)
        }
        print("MacInBox smoke: byte rates, sensor decoding and stats formatting checks passed")
    }

    private func smokeTestCaffeine(menu: NSMenu) {
        let pid = ProcessInfo.processInfo.processIdentifier
        guard Caffeine.arguments(keepDisplayAwake: true, timeoutSeconds: nil, watchedPID: pid) == ["-d", "-i", "-w", String(pid)],
              Caffeine.arguments(keepDisplayAwake: false, timeoutSeconds: 900, watchedPID: pid) == ["-i", "-t", "900", "-w", String(pid)] else {
            exit(25)
        }
        guard Caffeine.formatRemaining(45) == "45 s",
              Caffeine.formatRemaining(900) == "15 min",
              Caffeine.formatRemaining(3600) == "1 h",
              Caffeine.formatRemaining(5400) == "1 h 30" else {
            exit(26)
        }
        guard caffeine.start(duration: .minutes15, keepDisplayAwake: true),
              caffeine.isActive,
              let caffeinatePID = caffeine.processIdentifier,
              kill(caffeinatePID, 0) == 0,
              statusItem?.button?.image != nil else {
            exit(27)
        }
        if settings.showCaffeine {
            menuNeedsUpdate(menu)
            guard menu.items.first(where: { $0.action == #selector(toggleCaffeine) })?.state == .on else { exit(27) }
        }
        caffeine.stop()
        guard !caffeine.isActive, statusItem?.button?.image == nil else {
            exit(27)
        }
        print("MacInBox smoke: caffeine arguments, formatting, toggle and menu indicator checks passed")
    }
}
