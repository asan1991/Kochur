import AppKit
import ApplicationServices
import CopyCore

/// Забирает у Finder файлы, которые перетащили мышкой. Включается только человеком в настройках.
///
/// Видит нажатие и отпускание левой кнопки мыши и больше ничего: клавиатура не читается, ничего не записывается.
/// Если хоть что-то неясно, событие уходит дальше нетронутым и файлы обрабатывает сам Finder.
final class DragCatcher: @unchecked Sendable {
    /// Вызывается в главном потоке.
    var onDrop: @MainActor (JobKind, [URL], URL) -> Void = { _, _, _ in }

    private static let marker: Int64 = 0x4B4F4348
    private var tap: CFMachPort?
    private var loop: CFRunLoop?
    private var start = CGPoint.zero
    private var countAtStart = 0

    static var isPermitted: Bool { AXIsProcessTrusted() }
    static func askPermission() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }
    var isRunning: Bool { tap != nil }

    func run(_ isOn: Bool) {
        if !isOn || !Self.isPermitted { return stop() }
        if tap != nil { return }
        let mask = CGEventMask(1 << CGEventType.leftMouseDown.rawValue | 1 << CGEventType.leftMouseUp.rawValue)
        tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
            callback: { _, type, event, context in
                Unmanaged<DragCatcher>.fromOpaque(context!).takeUnretainedValue().handle(type, event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { return }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        // Свой поток, чтобы занятое окно никогда не задерживало мышь.
        let thread = Thread { [weak self] in
            self?.loop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CFRunLoopRun()
        }
        thread.name = "Перетаскивание"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func stop() {
        if let tap { CFMachPortInvalidate(tap) }
        if let loop { CFRunLoopStop(loop) }
        tap = nil
        loop = nil
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }
        if event.getIntegerValueField(.eventSourceUserData) == Self.marker { return pass }
        let board = NSPasteboard(name: .drag)
        if type == .leftMouseDown {
            start = event.location
            countAtStart = board.changeCount
            return pass
        }
        guard type == .leftMouseUp, hypot(event.location.x - start.x, event.location.y - start.y) > 6,
              board.changeCount != countAtStart, board.types?.contains(.fileURL) == true,
              let folder = FinderTarget.folder(at: event.location) else { return pass }
        let files = (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
            .map { ($0 as NSURL).filePathURL ?? $0 }
        let flags = event.flags
        guard let kind = DropRule.decide(
            files: files, folder: folder, option: flags.contains(.maskAlternate), command: flags.contains(.maskCommand),
            control: flags.contains(.maskControl)) else { return pass }
        cancelDrag(at: event.location) { [onDrop] in onDrop(kind, files, folder) }
        return nil
    }

    /// Отменяет бросок в Finder двумя способами сразу: клавишей Esc и отпусканием кнопки над строкой меню, куда бросить нельзя.
    private func cancelDrag(at point: CGPoint, then action: @escaping @MainActor () -> Void) {
        let source = CGEventSource(stateID: .privateState)
        func post(_ event: CGEvent?) {
            event?.setIntegerValueField(.eventSourceUserData, value: Self.marker)
            event?.flags = []
            event?.post(tap: .cgSessionEventTap)
        }
        var bounds = CGDisplayBounds(CGMainDisplayID())
        var display = CGDirectDisplayID(), count: UInt32 = 0
        if CGGetDisplaysWithPoint(point, 1, &display, &count) == .success, count > 0 { bounds = CGDisplayBounds(display) }
        let safe = CGPoint(x: bounds.midX, y: bounds.minY + 1)
        DispatchQueue.global(qos: .userInteractive).async {
            post(CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: true))
            post(CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: false))
            usleep(60_000)
            post(CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: safe, mouseButton: .left))
            usleep(30_000)
            post(CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: safe, mouseButton: .left))
            CGWarpMouseCursorPosition(point)
            usleep(200_000)
            DispatchQueue.main.async { MainActor.assumeIsolated { action() } }
        }
    }
}

/// Узнаёт через «Универсальный доступ», над какой папкой Finder стоит курсор.
private enum FinderTarget {
    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }

    private static func url(_ value: CFTypeRef?) -> URL? {
        if let value, CFGetTypeID(value) == CFURLGetTypeID() { return (value as! URL).isFileURL ? (value as! URL) : nil }
        if let text = value as? String, let url = URL(string: text), url.isFileURL { return url }
        return nil
    }

    static func folder(at point: CGPoint) -> URL? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &found) == .success, var element = found else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success,
              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.finder" else { return nil }

        // В этих местах без адреса самого объекта нельзя точно сказать, куда попадёт файл.
        let unclear: Set<String> = ["AXRow", "AXOutline", "AXBrowser", "AXToolbar", "AXButton", "AXTabGroup", "AXMenu", "AXMenuBar", "AXSheet"]
        for _ in 0..<12 {
            AXUIElementSetMessagingTimeout(element, 0.25)
            let role = value(element, kAXRoleAttribute) as? String ?? ""
            if role == kAXWindowRole { return url(value(element, kAXDocumentAttribute)) }
            if let item = url(value(element, kAXURLAttribute)) {
                // Над папкой – в неё. Над обычным файлом Finder кладёт рядом с ним.
                let isFolder = (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                return isFolder ? item : item.deletingLastPathComponent()
            }
            if unclear.contains(role) { return nil }
            guard let parent = value(element, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            element = parent as! AXUIElement
        }
        return nil
    }
}
