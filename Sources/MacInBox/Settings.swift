import AppKit
import ApplicationServices
import Carbon.HIToolbox
import SwiftUI

struct UnlockShortcut: Equatable {
    static let initial = UnlockShortcut(keyCode: UInt16(kVK_Escape), modifiers: [.control, .option], name: "Échap")
    static let allowedModifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command]

    let keyCode: UInt16
    let modifiers: NSEvent.ModifierFlags
    let name: String

    init(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, name: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.name = name
    }

    init?(event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(Self.allowedModifiers)
        guard !modifiers.isEmpty else { return nil }
        // Power, media and modifier-only events are intentionally outside the recorder.
        let specialNames = [kVK_Escape: "Échap", kVK_Space: "Espace", kVK_Tab: "Tab",
                            kVK_Return: "↩", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
                            kVK_LeftArrow: "←", kVK_RightArrow: "→",
                            kVK_UpArrow: "↑", kVK_DownArrow: "↓"]
        let characters = event.charactersIgnoringModifiers ?? ""
        guard let name = specialNames[Int(event.keyCode)] ??
            (characters.unicodeScalars.count == 1 &&
             characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && $0.value < 0xF700 })
             ? characters.uppercased() : nil) else { return nil }
        self.init(keyCode: event.keyCode, modifiers: modifiers, name: name)
    }

    var label: String {
        [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
            .filter { modifiers.contains($0.0) }
            .map(\.1).joined() + name
    }
}

final class Preferences: ObservableObject {
    static let cleaningDurations = [30, 60, 120, 180, 300]

    @Published var cleaningDuration = 120 {
        didSet { defaults.set(cleaningDuration, forKey: "cleaningDuration") }
    }
    @Published var showStats = true { didSet { defaults.set(showStats, forKey: "showStats") } }
    @Published var barMetrics: Set<BarMetric> = [.cpu, .memory] {
        didSet { defaults.set(barMetrics.map(\.rawValue), forKey: "barMetrics") }
    }
    @Published var showCaffeine = true { didSet { defaults.set(showCaffeine, forKey: "showCaffeine") } }
    @Published var caffeineDuration: CaffeineDuration = .indefinite {
        didSet { defaults.set(caffeineDuration.rawValue, forKey: "caffeineDuration") }
    }
    @Published var caffeineKeepDisplayAwake = true {
        didSet { defaults.set(caffeineKeepDisplayAwake, forKey: "caffeineKeepDisplayAwake") }
    }
    @Published var showCleaner = true { didSet { defaults.set(showCleaner, forKey: "showCleaner") } }
    @Published var showSwitcher = true { didSet { defaults.set(showSwitcher, forKey: "showSwitcher") } }
    @Published var switcherEnabled = false { didSet { defaults.set(switcherEnabled, forKey: "switcherEnabled") } }
    @Published var previewsEnabled = false { didSet { defaults.set(previewsEnabled, forKey: "previewsEnabled") } }
    @Published var autoCheckUpdates = true { didSet { defaults.set(autoCheckUpdates, forKey: "autoCheckUpdates") } }
    @Published var unlock = UnlockShortcut.initial {
        didSet {
            defaults.set(Int(unlock.keyCode), forKey: "unlockKey")
            defaults.set(Int(unlock.modifiers.rawValue), forKey: "unlockModifiers")
            defaults.set(unlock.name, forKey: "unlockName")
        }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let storedDuration = defaults.integer(forKey: "cleaningDuration")
        if Self.cleaningDurations.contains(storedDuration) { cleaningDuration = storedDuration }
        self.showStats = defaults.object(forKey: "showStats") as? Bool ?? true
        if let stored = defaults.stringArray(forKey: "barMetrics") {
            self.barMetrics = Set(stored.compactMap(BarMetric.init))
        }
        self.showCaffeine = defaults.object(forKey: "showCaffeine") as? Bool ?? true
        if defaults.object(forKey: "caffeineDuration") != nil {
            self.caffeineDuration = CaffeineDuration(rawValue: defaults.integer(forKey: "caffeineDuration")) ?? .indefinite
        }
        self.caffeineKeepDisplayAwake = defaults.object(forKey: "caffeineKeepDisplayAwake") as? Bool ?? true
        self.showCleaner = defaults.object(forKey: "showCleaner") as? Bool ?? true
        self.showSwitcher = defaults.object(forKey: "showSwitcher") as? Bool ?? true
        self.switcherEnabled = defaults.bool(forKey: "switcherEnabled")
        self.previewsEnabled = defaults.bool(forKey: "previewsEnabled")
        self.autoCheckUpdates = defaults.object(forKey: "autoCheckUpdates") as? Bool ?? true
        if let key = defaults.object(forKey: "unlockKey") as? Int,
           let keyCode = UInt16(exactly: key),
           let modifiers = defaults.object(forKey: "unlockModifiers") as? Int,
           let flags = UInt(exactly: modifiers),
           let name = defaults.string(forKey: "unlockName") {
            self.unlock = UnlockShortcut(keyCode: keyCode, modifiers: .init(rawValue: flags), name: name)
        }
    }
}

struct SettingsView: View {
    @ObservedObject var preferences: Preferences
    @ObservedObject var updater: AppUpdater
    @ObservedObject var caffeine: Caffeine
    @State private var recorder: Any?
    @State private var recording = false
    @State private var invalidShortcut = false
    @State private var inApplications = AppLocation.isInApplications()
    @State private var loginItemState = LoginItemManager.state
    @State private var loginItemError: String?
    @State private var accessibility = AXIsProcessTrusted()
    @State private var screenCapture = CGPreflightScreenCaptureAccess()
    let checkPermissions: () -> Void
    let authorizeAccessibility: () -> Void
    let authorizeCapture: () -> Void
    let installToApplications: () -> Void
    let toggleCaffeine: () -> Void

    var body: some View {
        Form {
            Section("Application") {
                LabeledContent("Version") {
                    Text(updater.currentVersionString).foregroundStyle(.secondary)
                }
                if !inApplications {
                    LabeledContent("Emplacement") {
                        Button("Installer dans Applications…", action: installToApplications)
                    }
                    Text("Installe MacInBox dans /Applications pour activer le lancement au démarrage et simplifier les mises à jour.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Toggle("Lancer au démarrage de macOS", isOn: Binding(
                        get: { loginItemState == .enabled || loginItemState == .requiresApproval },
                        set: { enabled in
                            do {
                                try LoginItemManager.setEnabled(enabled)
                                loginItemError = nil
                            } catch {
                                loginItemError = error.localizedDescription
                            }
                            loginItemState = LoginItemManager.state
                        }
                    ))
                    if loginItemState == .requiresApproval {
                        HStack {
                            Text("Approbation requise dans les Réglages Système.")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("Ouvrir…") { LoginItemManager.openSystemSettings() }
                        }
                    }
                    if let loginItemError {
                        Text(loginItemError).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Toggle("Vérifier automatiquement les mises à jour", isOn: $preferences.autoCheckUpdates)
                LabeledContent("Mises à jour GitHub") {
                    switch updater.status {
                    case .checking:
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Vérification…").foregroundStyle(.secondary)
                        }
                    case .installing:
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Installation…").foregroundStyle(.secondary)
                        }
                    case .available(let update):
                        Button("Installer \(update.version.description)…") { updater.promptToInstall(update) }
                    default:
                        Button("Vérifier maintenant…") { updater.checkForUpdates(interactive: true) }
                    }
                }
                if updater.status == .upToDate {
                    Text("MacInBox est à jour.").font(.caption).foregroundStyle(.secondary)
                } else if case .error(let message) = updater.status {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Barre des menus") {
                Toggle("Afficher Moniteur système", isOn: $preferences.showStats)
                Toggle("Afficher Anti-veille", isOn: $preferences.showCaffeine)
                Toggle("Afficher Mode nettoyage", isOn: $preferences.showCleaner)
                Toggle("Afficher Vue des fenêtres", isOn: $preferences.showSwitcher)
            }
            Section("Moniteur système") {
                ForEach(BarMetric.allCases) { metric in
                    Toggle("\(metric.label) dans la barre", isOn: Binding(
                        get: { preferences.barMetrics.contains(metric) },
                        set: { enabled in
                            if enabled { preferences.barMetrics.insert(metric) } else { preferences.barMetrics.remove(metric) }
                        }
                    ))
                }
                Text("Les valeurs choisies restent visibles à côté de MacInBox et sont relevées toutes les 2 secondes. Sans valeur dans la barre, les mesures ne tournent que lorsque le menu est ouvert.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Anti-veille") {
                LabeledContent("État") {
                    HStack(spacing: 10) {
                        Text(caffeine.statusLabel).foregroundStyle(.secondary)
                        Button(caffeine.isActive ? "Désactiver" : "Activer", action: toggleCaffeine)
                    }
                }
                SwiftUI.Picker("Durée par défaut", selection: $preferences.caffeineDuration) {
                    ForEach(CaffeineDuration.allCases) { duration in
                        Text(duration.label).tag(duration)
                    }
                }
                Toggle("Garder aussi l’écran allumé", isOn: $preferences.caffeineKeepDisplayAwake)
                Text("Utilise caffeinate pour empêcher la veille automatique pendant une tâche longue. La veille reste libérée si MacInBox quitte.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Mode nettoyage") {
                SwiftUI.Picker("Durée", selection: $preferences.cleaningDuration) {
                    ForEach(Preferences.cleaningDurations, id: \.self) { duration in
                        Text("\(duration) secondes").tag(duration)
                    }
                }
                LabeledContent("Maintenir 3 secondes pour sortir") {
                    Button(recording ? "Appuie sur le raccourci…" : preferences.unlock.label) {
                        recording ? stopRecording() : recordShortcut()
                    }
                }
                if invalidShortcut {
                    Text("Choisis un modificateur et une touche ordinaire.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("Le clavier et les dispositifs de pointage sont neutralisés pendant la session.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Vue des fenêtres") {
                Toggle("Activer ⌘Tab et ⌥Tab", isOn: $preferences.switcherEnabled)
                Toggle("Afficher les vignettes", isOn: $preferences.previewsEnabled)
                Text("⌘Tab bref revient à l’app précédente. ⌥Tab bref passe à l’autre fenêtre de l’app active. Maintiens ⌘ ou ⌥ pour afficher les vignettes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Autorisations macOS") {
                LabeledContent("Accessibilité") {
                    if accessibility { Text("Accordée").foregroundStyle(.secondary) }
                    else { Button("Autoriser…", action: authorizeAccessibility) }
                }
                LabeledContent("Enregistrement de l’écran") {
                    if screenCapture { Text("Accordée").foregroundStyle(.secondary) }
                    else { Button("Autoriser les vignettes…", action: authorizeCapture) }
                }
                Button("Actualiser", action: refresh)
            }
        }
        .formStyle(.grouped)
        .padding(8)
        .frame(width: 520, height: 680)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in stopRecording() }
        .onDisappear(perform: stopRecording)
    }

    private func refresh() {
        inApplications = AppLocation.isInApplications()
        loginItemState = LoginItemManager.state
        accessibility = AXIsProcessTrusted()
        screenCapture = CGPreflightScreenCaptureAccess()
        checkPermissions()
    }

    private func recordShortcut() {
        recording = true
        invalidShortcut = false
        let window = NSApp.keyWindow
        recorder = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window === window else { stopRecording(); return event }
            if event.keyCode == UInt16(kVK_Escape), event.modifierFlags.intersection(UnlockShortcut.allowedModifiers).isEmpty {
                stopRecording()
            } else if let shortcut = UnlockShortcut(event: event) {
                preferences.unlock = shortcut
                stopRecording()
            } else {
                invalidShortcut = true
            }
            return nil
        }
    }

    private func stopRecording() {
        if let recorder { NSEvent.removeMonitor(recorder) }
        recorder = nil
        recording = false
    }
}
