import AppKit
import Carbon.HIToolbox
import CopyCore
import Observation

@MainActor
enum Finder {
    enum Failure: Error { case noPermission, noFolder }

    /// Папка, в которую Finder сейчас вставил бы файлы.
    static func currentFolder() -> Result<URL, Failure> {
        let script = NSAppleScript(source: """
            tell application "Finder" to return POSIX path of (insertion location as alias)
            """)
        var error: NSDictionary?
        let result = script?.executeAndReturnError(&error)
        if let path = result?.stringValue, !path.isEmpty { return .success(URL(fileURLWithPath: path, isDirectory: true)) }
        let code = error?[NSAppleScript.errorNumber] as? Int
        return .failure(code == -1743 ? .noPermission : .noFolder)
    }

    static func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    /// Открывает папку и выделяет в ней объект, если он ещё там.
    static func open(_ folder: String, selecting path: String?) {
        if let path, exists(path) { reveal([path]) } else { NSWorkspace.shared.open(URL(fileURLWithPath: folder, isDirectory: true)) }
    }

    /// Кладёт сам файл в буфер обмена, как ⌘C в Finder.
    static func copy(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([URL(fileURLWithPath: path) as NSURL])
    }

    static func reveal(_ paths: [String]) {
        NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
    }
}

/// Ловит ⌘V и ⌥⌘V, но только пока впереди Finder и в буфере обмена лежат файлы.
/// Горячая клавиша не требует доступа к клавиатуре и «Универсального доступа».
@MainActor
@Observable
final class FinderPaste {
    @ObservationIgnored var onPaste: (JobKind, [URL]) -> Void = { _, _ in }
    var isEnabled = false { didSet { refresh() } }

    @ObservationIgnored private var hotKeys: [EventHotKeyRef] = []
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var lastCount = -1
    @ObservationIgnored private var observer: NSObjectProtocol?
    private static let signature: OSType = 0x4B4F4348 // «KOCH»

    init() {
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            var key = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &key)
            guard key.id == 1 || key.id == 2 else { return OSStatus(eventNotHandledErr) }
            let paste = Unmanaged<FinderPaste>.fromOpaque(context!).takeUnretainedValue()
            let kind: JobKind = key.id == 2 ? .move : .copy
            // Сначала отпускаем обработчик клавиш, потом работаем.
            DispatchQueue.main.async { MainActor.assumeIsolated { paste.pressed(kind) } }
            return noErr
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), nil)
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
    }

    static func files(on board: NSPasteboard) -> [URL] {
        board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    private func pressed(_ kind: JobKind) {
        let files = Self.files(on: .general).map { ($0 as NSURL).filePathURL ?? $0 }
        if !files.isEmpty { onPaste(kind, files) }
    }

    private func refresh() {
        let isFinder = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder"
        if isEnabled && isFinder {
            if timer == nil {
                timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.update() }
                }
                timer?.tolerance = 0.05
            }
            update()
        } else {
            timer?.invalidate()
            timer = nil
            lastCount = -1
            unregister()
        }
    }

    /// Смотрит только на вид содержимого. Сами файлы читаются, когда человек нажал ⌘V.
    private func update() {
        // Пока буфер не менялся, делать нечего.
        let count = NSPasteboard.general.changeCount
        if count == lastCount { return }
        lastCount = count
        let hasFiles = NSPasteboard.general.types?.contains(.fileURL) == true
        if !hasFiles { unregister() } else if hotKeys.isEmpty { register() }
    }

    private func register() {
        for (id, modifiers) in [(UInt32(1), cmdKey), (2, cmdKey | optionKey)] {
            var key: EventHotKeyRef?
            RegisterEventHotKey(UInt32(kVK_ANSI_V), UInt32(modifiers), EventHotKeyID(signature: Self.signature, id: id),
                                GetApplicationEventTarget(), 0, &key)
            if let key { hotKeys.append(key) }
        }
    }

    private func unregister() {
        hotKeys.forEach { UnregisterEventHotKey($0) }
        hotKeys = []
    }
}
