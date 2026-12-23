import AppKit
import Carbon.HIToolbox
import SwiftUI

final class PickerModel: ObservableObject {
    @Published var entries: [WindowCandidate] = []
    @Published var query = "" {
        didSet { selection = filtered.first?.id }
    }
    @Published var selection: CGWindowID?

    var filtered: [WindowCandidate] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return entries.filter { entry in
            let text = entry.appName + " " + entry.title
            return terms.allSatisfy { text.localizedStandardContains(String($0)) }
        }
    }

    var selectedWindow: WindowCandidate? {
        filtered.first(where: { $0.id == selection })
    }

    func move(_ step: Int) {
        let visible = filtered
        guard !visible.isEmpty else { return }
        guard let index = visible.firstIndex(where: { $0.id == selection }) else {
            selection = step < 0 ? visible.last?.id : visible.first?.id
            return
        }
        let offset = (index + step) % visible.count
        selection = visible[(offset + visible.count) % visible.count].id
    }
}

final class PickerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

struct PickerView: View {
    @ObservedObject var model: PickerModel
    @ObservedObject var previews: PreviewCache
    @FocusState private var searchFocused: Bool
    var choose: (WindowCandidate) -> Void

    private let columns = [GridItem(.adaptive(minimum: 160, maximum: 210), spacing: 12)]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Rechercher une fenêtre", text: $model.query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .font(.title3)
                Text("Échap pour fermer").font(.caption).foregroundStyle(.secondary)
            }
            .padding(16)

            Divider()
            if model.filtered.isEmpty {
                ContentUnavailableView(
                    model.query.isEmpty ? "Aucune fenêtre ouverte" : "Aucune fenêtre trouvée",
                    systemImage: "macwindow"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(model.filtered) { entry in
                                Button { choose(entry) } label: { tile(entry) }
                                    .buttonStyle(.plain)
                                    .id(entry.id)
                            }
                        }
                        .padding(16)
                    }
                    .onChange(of: model.selection) { _, selected in
                        guard let selected else { return }
                        reader.scrollTo(selected)
                    }
                    .onAppear {
                        if let selected = model.selection { reader.scrollTo(selected) }
                    }
                }
            }
        }
        .background(.regularMaterial)
        .onAppear { searchFocused = true }
    }

    private func tile(_ entry: WindowCandidate) -> some View {
        let selected = model.selection == entry.id
        return VStack(alignment: .leading, spacing: 6) {
            PickerThumbnail(preview: previews.images[entry.id], icon: entry.icon)

            Text(entry.title.isEmpty ? entry.appName : entry.title)
                .font(.callout.weight(.medium)).lineLimit(1)
            if !entry.title.isEmpty {
                Text(entry.appName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? Color.accentColor.opacity(0.18) : Color.clear, in: .rect(cornerRadius: 9))
        .overlay {
            if selected { RoundedRectangle(cornerRadius: 9).strokeBorder(Color.accentColor, lineWidth: 2) }
        }
        .contentShape(.rect)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct PickerThumbnail: View {
    let preview: CGImage?
    let icon: NSImage?

    private let height: CGFloat = 92
    private let iconRatio: CGFloat = 0.30

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(.quaternary)
            if let preview {
                GeometryReader { geometry in
                    let scale = min(geometry.size.width / CGFloat(preview.width),
                                    geometry.size.height / CGFloat(preview.height))
                    let width = CGFloat(preview.width) * scale
                    let height = CGFloat(preview.height) * scale
                    let iconSize = height * iconRatio
                    Image(decorative: preview, scale: 1)
                        .resizable()
                        .frame(width: width, height: height)
                        .clipShape(.rect(cornerRadius: 5))
                        .overlay(alignment: .bottomLeading) {
                            if let icon {
                                Image(nsImage: icon)
                                    .resizable().scaledToFit()
                                    .frame(width: iconSize, height: iconSize)
                                    .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                                    .offset(x: -iconSize / 2, y: iconSize / 2)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if let icon {
                Image(nsImage: icon).resizable().scaledToFit().frame(width: 48, height: 48)
            } else {
                Image(systemName: "macwindow").font(.title).foregroundStyle(.secondary)
            }
        }
        .frame(height: height)
        // Keep the part outside of the thumbnail inside the tile, clear of its title.
        .padding(.leading, height * iconRatio / 2)
        .padding(.bottom, height * iconRatio / 2)
        .accessibilityHidden(true)
    }
}

@MainActor
final class Picker {
    private let model = PickerModel()
    private let previews = PreviewCache()
    private var panel: PickerPanel?
    private var keyMonitor: Any?
    private var session = UUID()
    private var recentWindows: [CGWindowID] = []
    var onChoose: ((WindowCandidate) -> Void)?
    var onClose: (() -> Void)?

    var isVisible: Bool { panel?.isVisible == true }

    func switchToNextWindow(in pid: pid_t, includePreviews: Bool) {
        let currentID = WindowInventory.onScreen().first(where: { $0.pid == pid })?.id
        let candidates = inventory(frontID: currentID).filter { $0.pid == pid }
        let capturedIDs = includePreviews ? Set(previews.images.keys) : []
        if let next = candidates.first(where: { $0.id != currentID && $0.isKnownWindow(capturedIDs: capturedIDs) }) {
            choose(next)
            return
        }

        guard candidates.contains(where: { $0.id != currentID }), AXIsProcessTrusted() else { return }
        // A window on another Space can require AX confirmation before it is selectable.
        let currentSession = session
        let frontIDs = currentID.map { [pid: $0] } ?? [:]
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let confirmed = WindowInventory.confirmedWindows(candidates, capturedIDs: capturedIDs, frontIDs: frontIDs)
            guard let next = confirmed.first(where: { $0.id != currentID }) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.session == currentSession,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                self.choose(next)
            }
        }
    }

    func open(scope: pid_t?, step: Int?, includePreviews: Bool) {
        close()
        let currentSession = UUID()
        session = currentSession
        // The onscreen list is ordered from front to back, unlike the full Quartz inventory.
        let frontIDs = Dictionary(WindowInventory.onScreen().map { ($0.pid, $0.id) },
                                  uniquingKeysWith: { first, _ in first })
        let frontPID = scope ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
        let all = inventory(frontID: frontPID.flatMap { frontIDs[$0] })
        let capturedIDs = includePreviews ? Set(previews.images.keys) : []
        let candidates = all.filter { scope == nil || $0.pid == scope }
        let windows = candidates.filter { $0.isKnownWindow(capturedIDs: capturedIDs) }
        model.query = ""
        model.entries = windows
        model.selection = windows.first?.id
        if let step { model.move(step) }

        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let width = min(750, visible.width - 32)
        let height = min(445, visible.height - 32)
        let rect = NSRect(x: visible.midX - width / 2, y: visible.midY - height / 2, width: width, height: height)
        let panel = PickerPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
        panel.contentView = NSHostingView(rootView: PickerView(model: model, previews: previews, choose: choose))
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .transient, .ignoresCycle]
        self.panel = panel
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            guard event.type == .keyDown else {
                if event.window !== self.panel { self.close() }
                return event
            }
            switch Int(event.keyCode) {
            case kVK_Escape: self.close()
            case kVK_Return, kVK_ANSI_KeypadEnter: self.commit()
            case kVK_LeftArrow: self.model.move(-1)
            case kVK_RightArrow: self.model.move(1)
            case kVK_UpArrow: self.model.move(-max(1, Int((width - 20) / 172)))
            case kVK_DownArrow: self.model.move(max(1, Int((width - 20) / 172)))
            default: return event
            }
            return nil
        }
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()

        if includePreviews { previews.refresh(all.filter { $0.isKnownWindow(capturedIDs: capturedIDs) }) }
        if AXIsProcessTrusted(), candidates.contains(where: { $0.title.isEmpty }) {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let confirmed = WindowInventory.confirmedWindows(candidates, capturedIDs: capturedIDs, frontIDs: frontIDs)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.session == currentSession else { return }
                    self.model.entries = confirmed
                    if self.model.selectedWindow == nil { self.model.selection = self.model.filtered.first?.id }
                }
            }
        }
    }

    func refreshPreviews() {
        let capturedIDs = Set(previews.images.keys)
        previews.refresh(inventory().filter { $0.isKnownWindow(capturedIDs: capturedIDs) })
    }

    func clearPreviews() { previews.clear() }

    func move(by step: Int) { model.move(step) }

    func commit() {
        if let target = model.selectedWindow { choose(target) } else { close() }
    }

    func close() {
        let wasOpen = panel != nil
        session = UUID()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        panel?.orderOut(nil)
        panel = nil
        if wasOpen { onClose?() }
    }

    private func choose(_ window: WindowCandidate) {
        close()
        recentWindows.removeAll { $0 == window.id }
        recentWindows.insert(window.id, at: 0)
        if recentWindows.count > 80 { recentWindows.removeLast() }
        onChoose?(window)
    }

    private func inventory(frontID: CGWindowID? = nil) -> [WindowCandidate] {
        let inventory = WindowInventory.snapshot()
        let order = Dictionary(uniqueKeysWithValues: recentWindows.enumerated().map { ($0.element, $0.offset) })
        return inventory.enumerated().sorted { first, second in
            let lhs = first.element
            let rhs = second.element
            if (lhs.id == frontID) != (rhs.id == frontID) { return lhs.id == frontID }
            let lhsRecency = order[lhs.id] ?? Int.max
            let rhsRecency = order[rhs.id] ?? Int.max
            if lhsRecency != rhsRecency { return lhsRecency < rhsRecency }
            if lhs.onScreen != rhs.onScreen { return lhs.onScreen }
            return first.offset < second.offset
        }.map(\.element)
    }
}
