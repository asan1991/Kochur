import AppKit
import Carbon.HIToolbox
import HistoryKit
import SwiftUI

/// Окно истории буфера обмена. Прежняя программа остаётся активной, поэтому запись можно вставить прямо в неё.
@MainActor
final class ClipPanel: NSObject, NSWindowDelegate {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    let window: NSPanel
    let model: ClipModel
    private var keys: Any?
    private var closed = Date.distantPast

    init(watcher: ClipWatcher, settings: AppSettings, openWindow: @escaping () -> Void, openSettings: @escaping () -> Void) {
        model = ClipModel(watcher: watcher, settings: settings)
        window = Panel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 480), styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: true)
        super.init()
        window.title = "История буфера обмена"
        window.isReleasedWhenClosed = false
        window.level = .popUpMenu
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isMovableByWindowBackground = true
        window.appearance = NSAppearance(named: .darkAqua)
        // Содержимое не попадает на снимки, в запись и показ экрана.
        window.sharingType = .none
        window.delegate = self
        model.close = { [weak self] in self?.close() }
        window.contentView = NSHostingView(rootView: ClipView(
            model: model, openWindow: { [weak self] in self?.close(); openWindow() }, openSettings: { [weak self] in self?.close(); openSettings() }))
        keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.window.isKeyWindow == true && self?.model.press(event) == true } ? nil : event
        }
    }

    /// `button` – значок в строке меню. Без него окно появляется посередине экрана с курсором.
    func toggle(under button: NSView?) {
        // Щелчок по значку сначала закрывает окно, потому что оно теряет фокус. Второй раз не открываем.
        if window.isVisible || Date().timeIntervalSince(closed) < 0.25 { return close() }
        let mouse = NSEvent.mouseLocation, size = window.frame.size
        let screen = button?.window?.screen ?? NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        var origin = CGPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2)
        if let button, let bar = button.window {
            let place = bar.convertToScreen(button.convert(button.bounds, to: nil))
            origin = CGPoint(x: place.midX - size.width / 2, y: area.maxY - size.height - 4)
        }
        origin.x = min(max(origin.x, area.minX + 8), area.maxX - size.width - 8)
        window.setFrameOrigin(origin)
        model.open()
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        guard window.isVisible else { return }
        closed = Date()
        window.orderOut(nil)
        model.query = ""
    }

    func windowDidResignKey(_ notification: Notification) { close() }
}

@MainActor
@Observable
final class ClipModel {
    let watcher: ClipWatcher
    let settings: AppSettings
    var query = "" { didSet { if query != oldValue { selected = found.first?.id } } }
    var selected: UUID?
    private(set) var hint = ""
    /// Меняется при каждом открытии: поле поиска снова получает фокус.
    private(set) var opened = 0
    @ObservationIgnored var close: () -> Void = {}
    static let columns = 3

    init(watcher: ClipWatcher, settings: AppSettings) {
        self.watcher = watcher
        self.settings = settings
    }

    /// Закреплённые сверху, потом новые.
    var found: [Clip] {
        let words = query.split(separator: " ")
        let all = watcher.store.clips.filter { clip in words.allSatisfy { clip.preview.localizedCaseInsensitiveContains($0) } }
        return all.filter(\.isPinned) + all.filter { !$0.isPinned }
    }

    func open() {
        watcher.refreshAccess()
        watcher.store.purge()
        hint = ""
        query = ""
        selected = found.first?.id
        opened += 1
    }

    /// Кладёт запись в буфер и вставляет её в прежнюю программу, если разрешение для этого уже есть.
    func choose(_ clip: Clip) {
        guard watcher.put(clip) else {
            hint = "Эту запись прочитать не удалось"
            return
        }
        // Нового разрешения ради этого не просим. В поле пароля сами не вставляем.
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else {
            hint = "Готово, нажмите ⌘V"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in if self?.hint.isEmpty == false { self?.close() } }
            return
        }
        close()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            for isDown in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: isDown)
                event?.flags = .maskCommand
                event?.post(tap: .cgSessionEventTap)
            }
        }
    }

    func press(_ event: NSEvent) -> Bool {
        let list = found, place = list.firstIndex { $0.id == selected }
        let isGrid = settings.clipboardAsIcons
        func move(_ step: Int) -> Bool {
            guard !list.isEmpty else { return true }
            selected = list[min(max((place ?? 0) + (place == nil ? 0 : step), 0), list.count - 1)].id
            return true
        }
        switch Int(event.keyCode) {
        case kVK_Escape: close()
        case kVK_Return, kVK_ANSI_KeypadEnter: if let place { choose(list[place]) }
        case kVK_DownArrow: return move(isGrid ? Self.columns : 1)
        case kVK_UpArrow: return move(isGrid ? -Self.columns : -1)
        case kVK_LeftArrow where isGrid && query.isEmpty: return move(-1)
        case kVK_RightArrow where isGrid && query.isEmpty: return move(1)
        case kVK_Delete where event.modifierFlags.contains(.command): if let place { remove(list[place]) }
        default: return false
        }
        return true
    }

    func remove(_ clip: Clip) {
        let list = found, place = list.firstIndex(of: clip) ?? 0
        watcher.store.remove(clip.id)
        let left = found
        selected = left.isEmpty ? nil : left[min(place, left.count - 1)].id
    }
}

struct ClipView: View {
    @Bindable var model: ClipModel
    let openWindow: () -> Void
    let openSettings: () -> Void
    @FocusState private var isSearching: Bool
    @State private var isClearing = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Поиск", text: $model.query).textFieldStyle(.plain).focused($isSearching)
            }
            .padding(.horizontal, 10).frame(height: 30)
            .background(.white.opacity(0.08), in: .rect(cornerRadius: 8))
            .padding(10)
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        .frame(width: 380, height: 480)
        .background(Palette.window.opacity(0.92))
        .clipShape(.rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.14)))
        .tint(Palette.teal)
        .environment(\.colorScheme, .dark)
        .onChange(of: model.opened, initial: true) {
            isSearching = true
            isClearing = false
        }
    }

    @ViewBuilder private var content: some View {
        let clips = model.found
        if model.watcher.access != .allowed && model.watcher.store.clips.isEmpty {
            AccessNote(watcher: model.watcher).padding(20)
        } else if clips.isEmpty {
            Text(model.query.isEmpty ? "Здесь появится то, что вы копируете" : "Ничего не нашлось").foregroundStyle(.secondary)
        } else {
            ScrollViewReader { scroll in
                ScrollView {
                    if model.settings.clipboardAsIcons {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: ClipModel.columns), spacing: 8) {
                            ForEach(clips) { ClipTile(model: model, clip: $0) }
                        }
                        .padding(.horizontal, 10)
                    } else {
                        LazyVStack(spacing: 2) { ForEach(clips) { ClipRow(model: model, clip: $0) } }.padding(.horizontal, 8)
                    }
                }
                .onChange(of: model.selected) { _, id in if let id { scroll.scrollTo(id) } }
            }
        }
    }

    private var footer: some View {
        let store = model.watcher.store
        return VStack(spacing: 6) {
            if !model.hint.isEmpty {
                Text(model.hint).font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.teal)
            } else if store.isMemoryOnly {
                Text("Ключ недоступен: история только в памяти, на диск не пишется").font(.system(size: 10.5)).foregroundStyle(.orange)
            }
            if isClearing {
                HStack {
                    Text("Стереть всю историю?").font(.system(size: 12))
                    Spacer()
                    Button("Отмена") { isClearing = false }.buttonStyle(PlainButton(isMain: false))
                    Button("Стереть") {
                        store.clear()
                        isClearing = false
                    }
                    .buttonStyle(PlainButton(isMain: true))
                }
            } else {
                HStack(spacing: 14) {
                    IconButton("macwindow", "Открыть окно Kochur", action: openWindow)
                    IconButton(
                        model.watcher.isPaused ? "play.fill" : "pause.fill", model.watcher.isPaused ? "Продолжить запись истории" : "Приостановить запись истории",
                        tint: model.watcher.isPaused ? Palette.paused : nil) { model.watcher.isPaused.toggle() }
                    IconButton(model.settings.clipboardAsIcons ? "list.bullet" : "square.grid.2x2", model.settings.clipboardAsIcons ? "Показать списком" : "Показать значками") {
                        model.settings.clipboardAsIcons.toggle()
                    }
                    IconButton("gearshape", "Настройки", action: openSettings)
                    if model.watcher.isPaused { Text("На паузе").font(.system(size: 11)).fixedSize().foregroundStyle(Palette.paused) }
                    Spacer()
                    Button("Очистить всё") { isClearing = true }.buttonStyle(PlainButton(isMain: false)).fixedSize().disabled(store.clips.isEmpty)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.white.opacity(0.05))
    }
}

struct IconButton: View {
    let symbol: String
    let label: String
    var size: CGFloat = 13
    var tint: Color?
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    init(_ symbol: String, _ label: String, size: CGFloat = 13, tint: Color? = nil, action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.size = size
        self.tint = tint
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size)).frame(minWidth: size * 1.4, minHeight: size * 1.4).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary)).opacity(isEnabled ? 1 : 0.35)
        .accessibilityLabel(label).help(label)
    }
}

private struct ClipIcon: View {
    let clip: Clip
    let size: CGFloat

    var body: some View {
        if let data = clip.thumbnail, let image = NSImage(data: data) {
            Image(nsImage: image).resizable().scaledToFit().frame(width: size, height: size).clipShape(.rect(cornerRadius: 4))
        } else if clip.kind == .files {
            FileIcon(path: String(clip.preview.prefix { $0 != "\n" }), size: size)
        } else {
            Image(systemName: clip.kind == .link ? "link" : "text.alignleft").font(.system(size: size * 0.5)).foregroundStyle(.secondary)
                .frame(width: size, height: size).background(.white.opacity(0.07), in: .rect(cornerRadius: 6))
        }
    }
}

extension Clip {
    var title: String {
        switch kind {
        case .image: return "Картинка, \(Format.bytes(Int64(bytes)))"
        case .files:
            let paths = preview.split(separator: "\n")
            let name = (String(paths.first ?? "") as NSString).lastPathComponent
            return paths.count > 1 ? "\(name) и ещё \(paths.count - 1)" : name
        case .text, .link: return String(preview.prefix(300)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

extension Format {
    private static let moment: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()
    /// «сегодня, 14:05».
    static func moment(_ date: Date) -> String { moment.string(from: date) }
}

private struct ClipRow: View {
    let model: ClipModel
    let clip: Clip
    @State private var isInside = false

    var body: some View {
        let isSelected = model.selected == clip.id
        HStack(spacing: 8) {
            ClipIcon(clip: clip, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(clip.title).font(.system(size: 12.5)).lineLimit(2)
                Text(Format.moment(clip.date)).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if isInside || isSelected || clip.isPinned {
                IconButton(clip.isPinned ? "pin.fill" : "pin", clip.isPinned ? "Открепить" : "Закрепить", size: 12, tint: clip.isPinned ? Palette.teal : nil) { model.watcher.store.togglePin(clip.id) }
            }
            if isInside || isSelected { IconButton("trash", "Удалить запись", size: 12) { model.remove(clip) } }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(isSelected ? .white.opacity(0.13) : isInside ? .white.opacity(0.06) : .clear, in: .rect(cornerRadius: 8))
        .contentShape(.rect)
        .onTapGesture { model.choose(clip) }
        .onHover { isInside = $0 }
        .accessibilityElement(children: .contain).accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction { model.choose(clip) }
    }
}

private struct ClipTile: View {
    let model: ClipModel
    let clip: Clip
    @State private var isInside = false

    var body: some View {
        let isSelected = model.selected == clip.id
        VStack(spacing: 4) {
            if clip.kind == .text || clip.kind == .link {
                Text(clip.title).font(.system(size: 9.5)).lineLimit(5).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(6).background(.white.opacity(0.07), in: .rect(cornerRadius: 6))
            } else {
                ClipIcon(clip: clip, size: clip.kind == .image ? 74 : 50).frame(maxHeight: .infinity)
                if clip.kind == .files { Text(clip.title).font(.system(size: 10)).lineLimit(1).truncationMode(.middle) }
            }
            Text(Format.moment(clip.date)).font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
        }
        .padding(6).frame(height: 112).frame(maxWidth: .infinity)
        .background(isSelected ? .white.opacity(0.13) : isInside ? .white.opacity(0.06) : .clear, in: .rect(cornerRadius: 8))
        .overlay(alignment: .topTrailing) {
            if isInside || clip.isPinned {
                HStack(spacing: 0) {
                    IconButton(clip.isPinned ? "pin.fill" : "pin", clip.isPinned ? "Открепить" : "Закрепить", size: 11, tint: clip.isPinned ? Palette.teal : nil) { model.watcher.store.togglePin(clip.id) }
                    if isInside { IconButton("trash", "Удалить запись", size: 11) { model.remove(clip) } }
                }
                .padding(2).background(Palette.window, in: .capsule).padding(4)
            }
        }
        .contentShape(.rect)
        .onTapGesture { model.choose(clip) }
        .onHover { isInside = $0 }
        .help(String(clip.preview.prefix(300)))
        .accessibilityElement(children: .contain).accessibilityAction { model.choose(clip) }
    }
}

/// macOS сама решает, каким программам можно читать буфер обмена. Здесь видно, что она решила.
struct AccessNote: View {
    let watcher: ClipWatcher

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if watcher.access != .allowed {
                Button(watcher.access == .notAsked ? "Попросить доступ" : "Открыть настройки macOS") {
                    if watcher.access == .notAsked { watcher.askAccess() }
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Pasteboard")!)
                }
            }
        }
    }

    private var text: String {
        switch watcher.access {
        case .allowed: return "Доступ к буферу обмена есть."
        case .notAsked: return "macOS ещё не разрешила Kochur читать буфер обмена, поэтому история не ведётся. После вопроса macOS откройте раздел «Буфер обмена» и выберите для Kochur постоянный доступ."
        case .asks: return "macOS спрашивала бы вас при каждом копировании, поэтому история не ведётся. Выберите для Kochur постоянный доступ в разделе «Буфер обмена»."
        case .denied: return "Доступ к буферу обмена для Kochur запрещён, поэтому история не ведётся. Разрешить его можно в разделе «Буфер обмена»."
        }
    }
}
