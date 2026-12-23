import AppKit
import HistoryKit
import Observation

/// Следит за буфером обмена. macOS не сообщает об изменениях, поэтому дважды в секунду сверяется один счётчик;
/// само содержимое читается, только когда счётчик изменился.
@MainActor
@Observable
final class ClipWatcher {
    enum Access { case allowed, notAsked, asks, denied }

    let store: ClipStore
    private(set) var access = Access.allowed
    var isPaused = false { didSet { lastCount = board.changeCount } }
    /// Программы, из которых ничего не сохраняется.
    @ObservationIgnored var excluded: [String] = []

    @ObservationIgnored private let board: NSPasteboard
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var lastCount: Int
    @ObservationIgnored private var observer: NSObjectProtocol?
    /// Программа впереди и та, что была до неё: скопировать могли за миг до переключения.
    @ObservationIgnored private var apps: (now: String?, before: String?, changed: Date) = (nil, nil, .distantPast)

    private nonisolated static let files = "files", png = NSPasteboard.PasteboardType.png.rawValue
    private static let texts: [NSPasteboard.PasteboardType] = [.string, .rtf, .html]

    init(store: ClipStore, board: NSPasteboard = .general) {
        self.store = store
        self.board = board
        // То, что скопировано до запуска, не берём: неизвестно, откуда оно.
        lastCount = board.changeCount
        apps.now = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.check()
                self.apps = (NSWorkspace.shared.frontmostApplication?.bundleIdentifier, self.apps.now, Date())
            }
        }
        refreshAccess()
    }

    func run(_ isOn: Bool) {
        guard isOn != (timer != nil) else { return }
        timer?.invalidate()
        timer = nil
        guard isOn else { return }
        lastCount = board.changeCount
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.check() } }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func refreshAccess() {
        guard #available(macOS 15.4, *) else { return }
        let new: Access
        switch board.accessBehavior {
        case .alwaysAllow: new = .allowed
        case .default: new = board == .general ? .notAsked : .allowed
        case .ask: new = .asks
        case .alwaysDeny: new = .denied
        @unknown default: new = .asks
        }
        if new != access { access = new }
    }

    /// Человек сам нажал кнопку: одно чтение, после которого macOS задаст вопрос и покажет программу в своих настройках.
    func askAccess() {
        _ = board.string(forType: .string)
        refreshAccess()
    }

    private func check() {
        guard timer != nil, !isPaused else { return }
        let count = board.changeCount
        guard count != lastCount else { return }
        lastCount = count
        refreshAccess()
        // Без постоянного разрешения macOS спрашивала бы человека при каждом копировании.
        guard access == .allowed else { return }
        let types = board.types?.map(\.rawValue) ?? []
        var sources = [apps.now].compactMap { $0 }
        if Date().timeIntervalSince(apps.changed) < 1.5, let before = apps.before { sources.append(before) }
        guard ClipRule.isAllowed(types: types, apps: sources, excluded: excluded) else { return }
        read()
    }

    private func read() {
        let now = Date(), paths = FinderPaste.files(on: board).map { (($0 as NSURL).filePathURL ?? $0).path }
        if !paths.isEmpty {
            // Только пути. Сами файлы в историю не попадают.
            guard let data = try? JSONEncoder().encode(paths) else { return }
            let content = [Self.files: data]
            return store.add(Clip(date: now, kind: .files, preview: paths.joined(separator: "\n"), content: content), content)
        }
        if let text = board.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var content = [NSPasteboard.PasteboardType.string.rawValue: Data(text.utf8)]
            for type in Self.texts.dropFirst() {
                // Оформление сохраняем, только если оно не раздувает запись.
                if let data = board.data(forType: type), data.count <= 1 << 20 { content[type.rawValue] = data }
            }
            return store.add(Clip(date: now, kind: Self.isLink(text) ? .link : .text, preview: text, content: content), content)
        }
        guard let image = board.data(forType: .png) ?? board.data(forType: .tiff), image.count <= 80 << 20 else { return }
        let store = store
        Task.detached(priority: .utility) {
            guard let (png, thumbnail) = Self.pack(image) else { return }
            let content = [Self.png: png]
            let clip = Clip(date: now, kind: .image, preview: "", thumbnail: thumbnail, content: content)
            await MainActor.run { store.add(clip, content) }
        }
    }

    private static func isLink(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count < 2000, !text.contains(where: \.isWhitespace), let url = URL(string: text), url.host != nil else { return false }
        return ["http", "https"].contains(url.scheme?.lowercased())
    }

    /// Картинка в PNG и её маленькая копия для списка.
    private nonisolated static func pack(_ data: Data) -> (Data, Data)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 192, kCGImageSourceCreateThumbnailWithTransform: true,
            ] as CFDictionary),
            let thumbnail = NSBitmapImageRep(cgImage: small).representation(using: .png, properties: [:])
        else { return nil }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return (data, thumbnail) }
        guard let full = CGImageSourceCreateImageAtIndex(source, 0, nil), let png = NSBitmapImageRep(cgImage: full).representation(using: .png, properties: [:]) else { return nil }
        return (png, thumbnail)
    }

    /// Возвращает запись в буфер обмена. Своё содержимое второй раз в историю не попадает.
    func put(_ clip: Clip) -> Bool {
        guard let content = store.content(of: clip.id) else { return false }
        board.clearContents()
        if let data = content[Self.files], let paths = try? JSONDecoder().decode([String].self, from: data) {
            board.writeObjects(paths.map { URL(fileURLWithPath: $0) as NSURL })
        } else {
            for (type, data) in content { board.setData(data, forType: .init(type)) }
            if let png = content[Self.png], let tiff = NSImage(data: png)?.tiffRepresentation { board.setData(tiff, forType: .tiff) }
        }
        lastCount = board.changeCount
        store.raise(clip.id)
        return true
    }
}
