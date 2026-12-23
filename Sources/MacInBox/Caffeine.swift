import Foundation

enum CaffeineDuration: Int, CaseIterable, Identifiable, Sendable {
    case indefinite = 0
    case minutes15 = 900
    case minutes30 = 1800
    case hour1 = 3600
    case hours2 = 7200
    case hours4 = 14400
    case hours8 = 28800

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .indefinite: return "Indéfiniment"
        case .minutes15: return "15 minutes"
        case .minutes30: return "30 minutes"
        case .hour1: return "1 heure"
        case .hours2: return "2 heures"
        case .hours4: return "4 heures"
        case .hours8: return "8 heures"
        }
    }

    var shortLabel: String {
        switch self {
        case .indefinite: return "indéfini"
        case .minutes15: return "15 min"
        case .minutes30: return "30 min"
        case .hour1: return "1 h"
        case .hours2: return "2 h"
        case .hours4: return "4 h"
        case .hours8: return "8 h"
        }
    }
}

@MainActor
final class Caffeine: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var activeDuration: CaffeineDuration?
    private(set) var keepDisplayAwake = true
    private var endDate: Date?
    private var process: Process?
    private var sessionID = UUID()
    var onStateChange: (() -> Void)?

    var processIdentifier: Int32? {
        process?.isRunning == true ? process?.processIdentifier : nil
    }

    nonisolated static func arguments(
        keepDisplayAwake: Bool,
        timeoutSeconds: Int?,
        watchedPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> [String] {
        var args = keepDisplayAwake ? ["-d", "-i"] : ["-i"]
        if let timeoutSeconds, timeoutSeconds > 0 {
            args.append(contentsOf: ["-t", String(timeoutSeconds)])
        }
        args.append(contentsOf: ["-w", String(watchedPID)])
        return args
    }

    nonisolated static func formatRemaining(_ seconds: TimeInterval) -> String {
        let total = max(1, Int(ceil(seconds)))
        if total < 60 {
            return "\(total) s"
        }
        let totalMinutes = Int(ceil(Double(total) / 60.0))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours == 0 { return "\(minutes) min" }
        if minutes == 0 { return "\(hours) h" }
        return "\(hours) h \(String(format: "%02d", minutes))"
    }

    var remainingTimeLabel: String? {
        guard isActive, let endDate else { return nil }
        return Self.formatRemaining(max(1, endDate.timeIntervalSinceNow))
    }

    var statusLabel: String {
        guard isActive else { return "Inactif" }
        return remainingTimeLabel.map { "Actif (\($0))" } ?? "Actif (indéfini)"
    }

    @discardableResult
    func start(duration: CaffeineDuration, keepDisplayAwake: Bool) -> Bool {
        start(
            seconds: duration == .indefinite ? nil : duration.rawValue,
            duration: duration,
            keepDisplayAwake: keepDisplayAwake
        )
    }

    @discardableResult
    func start(seconds: Int?, duration: CaffeineDuration? = nil, keepDisplayAwake: Bool) -> Bool {
        terminateCurrentProcess()

        let newProcess = Process()
        newProcess.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        newProcess.arguments = Self.arguments(keepDisplayAwake: keepDisplayAwake, timeoutSeconds: seconds)
        newProcess.standardInput = FileHandle.nullDevice
        newProcess.standardOutput = FileHandle.nullDevice
        newProcess.standardError = FileHandle.nullDevice

        let token = UUID()
        sessionID = token
        newProcess.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.sessionID == token else { return }
                self.clearStateAndNotify()
            }
        }

        do {
            try newProcess.run()
        } catch {
            clearStateAndNotify()
            return false
        }

        process = newProcess
        self.keepDisplayAwake = keepDisplayAwake
        activeDuration = duration
        if let seconds, seconds > 0 {
            endDate = Date().addingTimeInterval(TimeInterval(seconds))
        } else {
            endDate = nil
        }
        isActive = true
        onStateChange?()
        return true
    }

    func stop() {
        guard isActive || process != nil else { return }
        terminateCurrentProcess()
        clearStateAndNotify()
    }

    @discardableResult
    func toggle(defaultDuration: CaffeineDuration, keepDisplayAwake: Bool) -> Bool {
        if isActive {
            stop()
            return true
        }
        return start(duration: defaultDuration, keepDisplayAwake: keepDisplayAwake)
    }

    func updateKeepDisplayAwake(_ keepDisplayAwake: Bool) {
        guard isActive, self.keepDisplayAwake != keepDisplayAwake else { return }
        if let endDate {
            let remaining = Int(ceil(endDate.timeIntervalSinceNow))
            if remaining <= 0 {
                stop()
                return
            }
            _ = start(seconds: remaining, duration: activeDuration, keepDisplayAwake: keepDisplayAwake)
            self.endDate = endDate
        } else {
            _ = start(seconds: nil, duration: activeDuration, keepDisplayAwake: keepDisplayAwake)
        }
    }

    func refreshAfterWake() {
        guard isActive else { return }
        if let endDate, Date() >= endDate {
            stop()
            return
        }
        if process?.isRunning != true {
            stop()
        }
    }

    private func terminateCurrentProcess() {
        sessionID = UUID()
        let existing = process
        process = nil
        existing?.terminationHandler = nil
        if let existing, existing.isRunning {
            existing.terminate()
        }
    }

    private func clearStateAndNotify() {
        process = nil
        isActive = false
        activeDuration = nil
        endDate = nil
        onStateChange?()
    }
}
