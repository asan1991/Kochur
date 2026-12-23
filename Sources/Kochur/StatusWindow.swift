import AppKit
import CopyCore
import SwiftUI

/// Кнопки срабатывают с первого щелчка, даже когда впереди Finder.
private final class ContentView: NSHostingView<StatusView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Главное окно: всегда сверху, прилипает к краям, растёт вниз вместе с очередью и бледнеет после копирования.
@MainActor
final class StatusWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let queue: CopyQueue
    private let settings: AppSettings
    private var isInside = false
    /// Копирование закончилось, и окно может стать прозрачным.
    private var isResting = false
    private var isMoving = false
    private var keys: Any?

    init(queue: CopyQueue, settings: AppSettings, content: StatusView) {
        self.queue = queue
        self.settings = settings
        let size = Layout.size(rows: 1, scale: settings.windowSize.rawValue)
        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.title = "Kochur"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        // С пустой панелью инструментов кнопки окна отступают от угла.
        window.toolbar = NSToolbar()
        window.toolbarStyle = .unifiedCompact
        window.appearance = NSAppearance(named: .darkAqua)
        window.isOpaque = false
        window.backgroundColor = .clear
        let host = ContentView(rootView: content)
        // Размером окна управляет этот класс, а не содержимое.
        host.sizingOptions = []
        host.safeAreaRegions = []
        window.contentView = host
        host.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        window.setContentSize(size)
        window.center()
        window.setFrameAutosaveName("status")
        window.delegate = self
        keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.press(event) == true } ? nil : event
        }
        applySettings()
        watchRows()
    }

    func show(activate: Bool) {
        if activate {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFrontRegardless()
        }
        rest(false)
    }

    func applySettings() {
        window.level = settings.isOnTop ? .floating : .normal
        window.collectionBehavior = settings.isOnTop ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.moveToActiveSpace]
        resize()
        fade()
    }

    // MARK: Прозрачность

    /// `true` после копирования: если курсор не над окном, оно станет прозрачным.
    func rest(_ value: Bool) {
        isResting = value
        isInside = window.frame.contains(NSEvent.mouseLocation)
        fade()
    }

    @objc func mouseEntered(with event: NSEvent) { isInside = true; fade() }
    @objc func mouseExited(with event: NSEvent) { isInside = false; fade() }

    private func fade() {
        let target = isResting && !isInside ? settings.idleOpacity : 1
        guard abs(window.alphaValue - target) > 0.001 else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            window.animator().alphaValue = target
        }
    }

    // MARK: Место и размер

    private var area: CGRect? { (window.screen ?? NSScreen.main)?.visibleFrame }

    private func watchRows() {
        withObservationTracking { _ = queue.rows.count } onChange: { [weak self] in
            DispatchQueue.main.async {
                self?.resize()
                self?.watchRows()
            }
        }
    }

    private func resize() {
        guard let area else { return }
        let scale = settings.windowSize.rawValue
        let frame = Placement.resize(
            window.frame, to: Layout.size(rows: queue.rows.count, scale: scale),
            minimum: Layout.size(rows: 1, scale: scale).height, in: area)
        if frame != window.frame { move(to: frame, animate: window.isVisible) }
    }

    private func move(to frame: CGRect, animate: Bool) {
        isMoving = true
        window.setFrame(frame, display: true, animate: animate)
        isMoving = false
    }

    func windowDidMove(_ notification: Notification) {
        guard !isMoving else { return }
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(snapWhenReleased), object: nil)
        perform(#selector(snapWhenReleased), with: nil, afterDelay: 0.12, inModes: [.common])
    }

    /// Прилипание срабатывает, когда человек отпустил окно.
    @objc private func snapWhenReleased() {
        if NSEvent.pressedMouseButtons & 1 != 0 {
            perform(#selector(snapWhenReleased), with: nil, afterDelay: 0.12, inModes: [.common])
            return
        }
        guard let area else { return }
        let frame = Placement.snap(window.frame, in: area)
        if frame != window.frame { move(to: frame, animate: true) }
    }

    /// Клавиши macOS для окон: fn+control+стрелки и fn+control+C. Размер у этого окна свой, поэтому меняется только место.
    private func press(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.control, .function, .command, .option, .shift])
        guard window.isKeyWindow, flags == [.control, .function], let area else { return false }
        let edge: Placement.Edge
        switch event.keyCode {
        case 123, 115: edge = .left
        case 124, 119: edge = .right
        case 126, 116: edge = .top
        case 125, 121: edge = .bottom
        case 8: edge = .center
        default: return false
        }
        move(to: Placement.move(window.frame, to: edge, in: area), animate: true)
        return true
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        queue.isWatched = window.occlusionState.contains(.visible)
    }
}
