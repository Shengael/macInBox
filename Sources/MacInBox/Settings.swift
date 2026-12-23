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
    @Published var showCleaner = true { didSet { defaults.set(showCleaner, forKey: "showCleaner") } }
    @Published var showSwitcher = true { didSet { defaults.set(showSwitcher, forKey: "showSwitcher") } }
    @Published var switcherEnabled = false { didSet { defaults.set(switcherEnabled, forKey: "switcherEnabled") } }
    @Published var previewsEnabled = false { didSet { defaults.set(previewsEnabled, forKey: "previewsEnabled") } }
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
        self.showCleaner = defaults.object(forKey: "showCleaner") as? Bool ?? true
        self.showSwitcher = defaults.object(forKey: "showSwitcher") as? Bool ?? true
        self.switcherEnabled = defaults.bool(forKey: "switcherEnabled")
        self.previewsEnabled = defaults.bool(forKey: "previewsEnabled")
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
    @State private var recorder: Any?
    @State private var recording = false
    @State private var invalidShortcut = false
    @State private var accessibility = AXIsProcessTrusted()
    @State private var screenCapture = CGPreflightScreenCaptureAccess()
    let checkPermissions: () -> Void
    let authorizeAccessibility: () -> Void
    let authorizeCapture: () -> Void

    var body: some View {
        Form {
            Section("Barre des menus") {
                Toggle("Afficher Mode nettoyage", isOn: $preferences.showCleaner)
                Toggle("Afficher Vue des fenêtres", isOn: $preferences.showSwitcher)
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
        .frame(width: 520, height: 565)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in stopRecording() }
        .onDisappear(perform: stopRecording)
    }

    private func refresh() {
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
