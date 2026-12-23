import AppKit
import Carbon.HIToolbox

final class InputFilter {
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var includesPointer = false
    private let handler: (CGEventType, CGEvent) -> Bool

    init(handler: @escaping (CGEventType, CGEvent) -> Bool) {
        self.handler = handler
    }

    var isEnabled: Bool {
        guard let port else { return false }
        return CGEvent.tapIsEnabled(tap: port)
    }

    func install(pointer: Bool) -> Bool {
        if isEnabled, pointer == includesPointer { return true }
        stop()

        var types: [UInt32] = [.keyDown, .keyUp, .flagsChanged].map { (type: CGEventType) in type.rawValue }
        if pointer {
            let pointerTypes: [CGEventType] = [
                .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                .otherMouseDown, .otherMouseUp, .mouseMoved, .leftMouseDragged,
                .rightMouseDragged, .otherMouseDragged, .scrollWheel,
                .tabletPointer, .tabletProximity
            ]
            let appKitTypes: [NSEvent.EventType] = [
                .systemDefined, .gesture, .magnify, .swipe, .rotate,
                .beginGesture, .endGesture, .smartMagnify, .pressure
            ]
            types += pointerTypes.map(\.rawValue) + appKitTypes.map { UInt32($0.rawValue) }
        }
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1) }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let filter = Unmanaged<InputFilter>.fromOpaque(context).takeUnretainedValue()
                return filter.handler(type, event) ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else { return false }

        self.port = port
        self.source = source
        includesPointer = pointer
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return isEnabled
    }

    func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let port { CFMachPortInvalidate(port) }
        source = nil
        port = nil
    }

    deinit { stop() }
}

extension CGEvent {
    var keyCode: UInt16 {
        UInt16(truncatingIfNeeded: getIntegerValueField(.keyboardEventKeycode))
    }

    var isKeyRepeat: Bool { getIntegerValueField(.keyboardEventAutorepeat) != 0 }

    var shortcutModifiers: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: UInt(flags.rawValue)).intersection(UnlockShortcut.allowedModifiers)
    }
}

struct TabGesture {
    static let pickerDelay: TimeInterval = 0.16
    let id = UUID()
    let modifier: NSEvent.ModifierFlags
    let startedAt: CGEventTimestamp
    let sourcePID: pid_t?
    let initialStep: Int
    var hasCycled = false

    var waitsForPicker: Bool { initialStep > 0 }

    func isQuickSwitch(releasedAt: CGEventTimestamp) -> Bool {
        guard waitsForPicker, !hasCycled, releasedAt >= startedAt else { return false }
        return Double(releasedAt - startedAt) / 1_000_000_000 < Self.pickerDelay
    }
}

final class Cleaner {
    var isActive: Bool { endTime != nil }
    private var shortcut = UnlockShortcut.initial
    private var endTime: TimeInterval?
    private var countdownTimer: Timer?
    private var countdownText = ""
    private var hold: Timer?
    private var shields: [(panel: NSPanel, countdown: NSTextField)] = []
    private var screenObserver: NSObjectProtocol?
    private var powerActivity: NSObjectProtocol?
    var onFinish: ((UInt16?) -> Void)?

    func start(shortcut: UnlockShortcut, duration: TimeInterval) {
        guard !isActive else { return }
        self.shortcut = shortcut
        showShields()
        powerActivity = ProcessInfo.processInfo.beginActivity(options: .idleDisplaySleepDisabled, reason: "Mode nettoyage MacInBox")
        endTime = ProcessInfo.processInfo.systemUptime + duration
        updateCountdown()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in self?.showShields() }
    }

    func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .flagsChanged && event.shortcutModifiers != shortcut.modifiers {
            cancelHold()
        }
        if type == .keyUp && event.keyCode == shortcut.keyCode {
            cancelHold()
        }
        if type == .keyDown && !event.isKeyRepeat {
            cancelHold()
            if event.keyCode == shortcut.keyCode && event.shortcutModifiers == shortcut.modifiers {
                let key = shortcut.keyCode
                hold = schedule(after: 3) { [weak self] in self?.finish(releasing: key) }
            }
        }
        if type.rawValue == UInt32(NSEvent.EventType.systemDefined.rawValue) {
            // Keep unrelated system notifications such as sleep events intact.
            return NSEvent(cgEvent: event)?.subtype.rawValue == 8
        }
        return true
    }

    func finish(releasing key: UInt16? = nil) {
        guard isActive else { return }
        endTime = nil
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdownText = ""
        cancelHold()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        shields.forEach { $0.panel.orderOut(nil) }
        shields.removeAll()
        if let powerActivity { ProcessInfo.processInfo.endActivity(powerActivity) }
        powerActivity = nil
        onFinish?(key)
    }

    private func cancelHold() {
        hold?.invalidate()
        hold = nil
    }

    private func updateCountdown() {
        guard let endTime else { return }
        let remaining = endTime - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { finish(); return }

        let seconds = Int(ceil(remaining))
        countdownText = seconds <= 5 ? String(seconds) : ""
        for (_, label) in shields {
            label.stringValue = countdownText
            label.isHidden = countdownText.isEmpty
        }

        // Recalculate from the deadline so a delayed update cannot extend the session.
        let nextBoundary = Double(seconds <= 5 ? seconds - 1 : 5)
        countdownTimer = schedule(after: remaining - nextBoundary) { [weak self] in
            self?.updateCountdown()
        }
    }

    private func showShields() {
        let next = NSScreen.screens.map { screen in
            let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.backgroundColor = .black
            panel.isOpaque = true
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .stationary, .ignoresCycle]

            let content = NSView()
            let countdown = NSTextField(labelWithString: countdownText)
            countdown.font = .monospacedDigitSystemFont(ofSize: min(168, screen.frame.height * 0.24), weight: .bold)
            countdown.textColor = .white
            countdown.isHidden = countdownText.isEmpty
            countdown.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(countdown)
            NSLayoutConstraint.activate([
                countdown.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                countdown.centerYAnchor.constraint(equalTo: content.centerYAnchor)
            ])
            panel.contentView = content
            panel.orderFrontRegardless()
            return (panel, countdown)
        }
        shields.forEach { $0.panel.orderOut(nil) }
        shields = next
    }

    private func schedule(after interval: TimeInterval, action: @escaping () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: false) { _ in action() }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }
}
