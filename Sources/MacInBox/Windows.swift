import AppKit
import ApplicationServices
import Darwin
import ScreenCaptureKit

struct WindowCandidate: Identifiable {
    let id: CGWindowID
    let pid: pid_t
    let appName: String
    var title: String
    let bounds: CGRect
    let onScreen: Bool
    var icon: NSImage?

    func isKnownWindow(capturedIDs: Set<CGWindowID>) -> Bool {
        onScreen || !title.isEmpty || capturedIDs.contains(id)
    }
}

enum WindowInventory {
    static func snapshot() -> [WindowCandidate] { snapshot(options: .optionAll) }

    static func onScreen() -> [WindowCandidate] { snapshot(options: .optionOnScreenOnly) }

    private static func snapshot(options: CGWindowListOption) -> [WindowCandidate] {
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
        }
        let byPID = Dictionary(apps.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = CGWindowListCopyWindowInfo(options.union(.excludeDesktopElements), kCGNullWindowID) as? [[String: Any]] ?? []
        var seenIDs: Set<CGWindowID> = []
        return rows.compactMap { info in
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let app = byPID[pid],
                  let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let dictionary = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
                  bounds.width >= 100, bounds.height >= 70 else { return nil }

            let title = (info[kCGWindowName as String] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let onScreen = options.contains(.optionOnScreenOnly) ||
                (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            guard alpha > 0 || !title.isEmpty || app.isHidden, seenIDs.insert(id).inserted else { return nil }
            return WindowCandidate(id: id, pid: pid, appName: app.localizedName ?? "Application",
                                   title: title, bounds: bounds, onScreen: onScreen, icon: app.icon)
        }
    }

    struct AccessibleWindow {
        let title: String
        let bounds: CGRect?
        var isFocused = false
        var id: CGWindowID?
    }

    // macOS exposes this bridge in HIServices without a public SDK declaration.
    // Keep it optional so the title and geometry matching still works without it.
    private typealias AXWindowIDFunction = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> Int32
    private static let resolveWindowID: AXWindowIDFunction? = {
        guard let symbol = dlsym(dlopen(nil, RTLD_LAZY), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: AXWindowIDFunction.self)
    }()

    static func confirmedWindows(_ windows: [WindowCandidate], capturedIDs: Set<CGWindowID>,
                                 frontIDs: [pid_t: CGWindowID]) -> [WindowCandidate] {
        let groups = Dictionary(grouping: windows, by: \.pid)
        let confirmed = groups.flatMap { pid, group in
            guard group.contains(where: { $0.title.isEmpty }) else { return group }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.25)
            let accessible = describeWindows(of: app).map(\.description)
            return reconcile(group, with: accessible, capturedIDs: capturedIDs, frontID: frontIDs[pid])
        }
        let byID = Dictionary(uniqueKeysWithValues: confirmed.map { ($0.id, $0) })
        return windows.compactMap { byID[$0.id] }
    }

    /// Reconcile one app at a time. Quartz can report companion surfaces with
    /// the same bounds as a real window. Each AX window can confirm only one tile.
    static func reconcile(_ windows: [WindowCandidate], with accessible: [AccessibleWindow],
                          capturedIDs: Set<CGWindowID>, frontID: CGWindowID? = nil) -> [WindowCandidate] {
        var remaining = accessible
        var matches: [CGWindowID: String] = [:]
        let known = windows.filter { $0.isKnownWindow(capturedIDs: capturedIDs) }
        let others = windows.filter { !$0.isKnownWindow(capturedIDs: capturedIDs) }

        for window in windows {
            if let index = remaining.firstIndex(where: { $0.id == window.id }) {
                matches[window.id] = remaining.remove(at: index).title
            }
        }
        remaining.removeAll { $0.id != nil }

        if let front = known.first(where: { $0.id == frontID && matches[$0.id] == nil }),
           let index = remaining.firstIndex(where: { $0.isFocused && close($0.bounds, to: front.bounds) }) {
            matches[front.id] = remaining.remove(at: index).title
        }

        for window in known where matches[window.id] == nil && !window.title.isEmpty {
            if let index = unique(remaining.indices.filter {
                sameTitle(remaining[$0].title, window.title, appName: window.appName) &&
                    close(remaining[$0].bounds, to: window.bounds)
            }) {
                matches[window.id] = remaining.remove(at: index).title
            }
        }
        for window in known + others where matches[window.id] == nil {
            if let index = unique(remaining.indices.filter {
                close(remaining[$0].bounds, to: window.bounds) &&
                    (window.title.isEmpty || remaining[$0].title.isEmpty)
            }) {
                matches[window.id] = remaining.remove(at: index).title
            }
        }

        return windows.compactMap { window in
            guard let title = matches[window.id] else {
                return window.isKnownWindow(capturedIDs: capturedIDs) ? window : nil
            }
            var confirmed = window
            if confirmed.title.isEmpty { confirmed.title = title }
            return confirmed
        }
    }

    static func focus(_ window: WindowCandidate, completion: @escaping (Bool) -> Void) {
        guard let app = NSRunningApplication(processIdentifier: window.pid), !app.isTerminated else {
            completion(false)
            return
        }
        let currentWindow = app.isActive ? onScreen().first { $0.pid == window.pid } : nil
        if app.isHidden { app.unhide() }
        let mayYield = NSApp.isActive
        if mayYield { NSApp.yieldActivation(to: app) }

        DispatchQueue.global(qos: .userInitiated).async {
            let axApp = AXUIElementCreateApplication(window.pid)
            AXUIElementSetMessagingTimeout(axApp, 0.45)
            let windows = describeWindows(of: axApp)
            let index = matchingWindow(window, among: windows.map(\.description), currentWindow: currentWindow)
            var menuWindow = window
            if let index, !windows[index].description.title.isEmpty {
                menuWindow.title = windows[index].description.title
            }

            // Chrome's Window menu makes the chosen window key, including when
            // multiple maximized windows occupy exactly the same rectangle.
            var triedMenu = currentWindow != nil || !window.onScreen
            var selected = triedMenu && selectThroughMenu(menuWindow, app: axApp)
            if !selected, let index {
                let target = windows[index].element
                if (attribute(kAXMinimizedAttribute, on: target) as? NSNumber)?.boolValue == true {
                    AXUIElementSetAttributeValue(target, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                }
                AXUIElementSetAttributeValue(target, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementSetAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, target)
                selected = AXUIElementPerformAction(target, kAXRaiseAction as CFString) == .success
            }

            if !selected && !triedMenu {
                triedMenu = true
                selected = selectThroughMenu(menuWindow, app: axApp)
            }
            guard selected else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            let canRetryMenu = !triedMenu
            let targetWindow = menuWindow
            DispatchQueue.main.async {
                // Reactivating an app that is already active can restore its prior key window.
                if !app.isActive { app.activate(options: []) }
                confirmFocus(window, attempt: 0) { focused in
                    if focused || !canRetryMenu {
                        completion(focused)
                    } else {
                        retryThroughMenu(targetWindow, completion: completion)
                    }
                }
            }
        }
    }

    static func matchingWindow(_ window: WindowCandidate, among accessible: [AccessibleWindow],
                               currentWindow: WindowCandidate?) -> Int? {
        if let exactID = accessible.firstIndex(where: { $0.id == window.id }) { return exactID }
        let sharesCurrentBounds = currentWindow.map {
            $0.id != window.id && close($0.bounds, to: window.bounds)
        } ?? false
        let anchored = sharesCurrentBounds && accessible.contains {
            $0.isFocused && close($0.bounds, to: window.bounds)
        }
        let candidates = accessible.indices.filter {
            accessible[$0].id == nil && (!anchored || !accessible[$0].isFocused)
        }
        let geometryMatches = candidates.filter { close(accessible[$0].bounds, to: window.bounds) }
        let titleMatches = candidates.filter { sameTitle(accessible[$0].title, window.title, appName: window.appName) }
        let exact = geometryMatches.filter { titleMatches.contains($0) }
        if anchored, let other = unique(geometryMatches) { return other }
        let untitled = geometryMatches.filter { window.title.isEmpty || accessible[$0].title.isEmpty }
        return unique(exact) ?? unique(titleMatches) ?? unique(untitled)
    }

    private static func describeWindows(of app: AXUIElement) -> [(element: AXUIElement, description: AccessibleWindow)] {
        let focused = attribute(kAXFocusedWindowAttribute, on: app)
        var windows = elements(under: app, attribute: kAXWindowsAttribute).map { element in
            let isFocused = focused.map { CFEqual(element, $0) } ?? false
            var id = kCGNullWindowID
            let resolved = resolveWindowID?(element, &id) == 0 && id != kCGNullWindowID
            let description = AccessibleWindow(title: title(of: element), bounds: bounds(of: element),
                                               isFocused: isFocused, id: resolved ? id : nil)
            return (element: element, description: description)
        }
        if !windows.contains(where: { $0.description.isFocused }),
           let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() {
            let focusedWindow = focused as! AXUIElement
            let focusedTitle = title(of: focusedWindow)
            if !focusedTitle.isEmpty, let focusedBounds = bounds(of: focusedWindow),
               let index = unique(windows.indices.filter {
                   windows[$0].description.title == focusedTitle && close(windows[$0].description.bounds, to: focusedBounds)
               }) {
                windows[index].description.isFocused = true
            }
        }
        return windows
    }

    private static func confirmFocus(_ window: WindowCandidate, attempt: Int, completion: @escaping (Bool) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0.20 : 0.32)) {
            let frontApp = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let frontWindow = onScreen().first(where: { $0.pid == window.pid })?.id
            if frontApp == window.pid && frontWindow == window.id {
                completion(true)
            } else if attempt < 2 {
                confirmFocus(window, attempt: attempt + 1, completion: completion)
            } else {
                completion(false)
            }
        }
    }

    private static func retryThroughMenu(_ window: WindowCandidate, completion: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let app = AXUIElementCreateApplication(window.pid)
            AXUIElementSetMessagingTimeout(app, 0.30)
            let selected = selectThroughMenu(window, app: app)
            DispatchQueue.main.async {
                if selected { confirmFocus(window, attempt: 0, completion: completion) }
                else { completion(false) }
            }
        }
    }

    private static func selectThroughMenu(_ window: WindowCandidate, app: AXUIElement) -> Bool {
        guard !window.title.isEmpty,
              let value = attribute(kAXMenuBarAttribute, on: app),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
        let bar = value as! AXUIElement
        let windowMenuTitles: Set<String> = ["Window", "Fenêtre", "Fenster", "Ventana", "Finestra",
                                             "Janela", "Venster", "ウインドウ", "窗口", "視窗", "윈도우"]
        let items = elements(under: bar, attribute: kAXChildrenAttribute)
        let windowMenuItems = items.filter { windowMenuTitles.contains(title(of: $0)) }
        let menus = windowMenuItems.flatMap { elements(under: $0, attribute: kAXChildrenAttribute) }
        let entries = menus.flatMap { elements(under: $0, attribute: kAXChildrenAttribute) }
        let windowEntries = entries.filter {
            (attribute(kAXIdentifierAttribute, on: $0) as? String) == "makeKeyAndOrderFront:"
        }
        let candidates = windowEntries.isEmpty ? entries : windowEntries
        let titles = candidates.map { title(of: $0) }
        guard let index = matchingMenuItem(titles, title: window.title, appName: window.appName) else { return false }
        let item = candidates[index]
        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }

    static func matchingMenuItem(_ titles: [String], title: String, appName: String) -> Int? {
        if let exact = unique(titles.indices.filter({ titles[$0] == title })) { return exact }
        return unique(titles.indices.filter { sameTitle(titles[$0], title, appName: appName) })
    }

    private static func sameTitle(_ first: String, _ second: String, appName: String) -> Bool {
        let first = windowLabel(first, appName: appName)
        let second = windowLabel(second, appName: appName)
        return !first.isEmpty && first == second
    }

    private static func windowLabel(_ title: String, appName: String) -> String {
        let separators = [" - ", " – ", " — "]
        for separator in separators {
            if let range = title.range(of: separator + appName, options: [.backwards, .caseInsensitive]) {
                let suffix = title[range.upperBound...]
                if suffix.isEmpty || separators.contains(where: { suffix.hasPrefix($0) }) {
                    return title[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func unique<T>(_ items: [T]) -> T? {
        items.count == 1 ? items.first : nil
    }

    private static func attribute(_ name: String, on element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func elements(under element: AXUIElement, attribute name: String) -> [AXUIElement] {
        attribute(name, on: element) as? [AXUIElement] ?? []
    }

    private static func title(of element: AXUIElement) -> String {
        attribute(kAXTitleAttribute, on: element) as? String ?? ""
    }

    private static func bounds(of element: AXUIElement) -> CGRect? {
        guard let position = attribute(kAXPositionAttribute, on: element),
              let size = attribute(kAXSizeAttribute, on: element),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
        return CGRect(origin: point, size: dimensions)
    }

    private static func close(_ first: CGRect?, to second: CGRect) -> Bool {
        guard let first else { return false }
        return abs(first.minX - second.minX) <= 3 && abs(first.minY - second.minY) <= 3 &&
            abs(first.width - second.width) <= 3 && abs(first.height - second.height) <= 3
    }
}

@MainActor
final class PreviewCache: ObservableObject {
    @Published private(set) var images: [CGWindowID: CGImage] = [:]
    private var captureTask: Task<Void, Never>?
    private var pendingWindows: [WindowCandidate]?
    private static let limit = 36

    func clear() {
        captureTask?.cancel()
        captureTask = nil
        pendingWindows = nil
        images.removeAll()
    }

    func refresh(_ windows: [WindowCandidate]) {
        guard CGPreflightScreenCaptureAccess() else { clear(); return }
        pendingWindows = windows
        guard captureTask == nil else { return }

        captureTask = Task {
            while !Task.isCancelled, let windows = pendingWindows {
                pendingWindows = nil
                let retained = Set(windows.prefix(Self.limit).map(\.id))
                images = images.filter { retained.contains($0.key) }
                await capture(windows)
            }
            if !Task.isCancelled { captureTask = nil }
        }
    }

    private func capture(_ windows: [WindowCandidate]) async {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              !Task.isCancelled else { return }
        let byID = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        for item in windows.prefix(Self.limit) where item.onScreen {
            guard !Task.isCancelled else { return }
            guard let window = byID[item.id] else { continue }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let config = SCStreamConfiguration()
            config.width = 320
            config.height = max(1, min(320, Int(320 * window.frame.height / max(1, window.frame.width))))
            config.showsCursor = false
            if let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
               !Task.isCancelled {
                images[item.id] = image
            }
        }
    }
}
