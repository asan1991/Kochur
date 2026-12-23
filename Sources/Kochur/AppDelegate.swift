import AppKit
import CopyCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let queue = CopyQueue()
    private let settings = AppSettings()
    private let paste = FinderPaste()
    private let drag = DragCatcher()
    private let notifier = Notifier()
    private let updates = Updates()
    private var status: StatusWindow?
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var isUpdating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        makeMainMenu()
        status = StatusWindow(queue: queue, settings: settings, content: StatusView(
            queue: queue, settings: settings, drop: { [weak self] in self?.chooseDestination(for: $0, kind: .copy) },
            openSettings: { [weak self] in self?.openSettings() }))
        queue.onStart = { [weak self] in self?.status?.show(activate: false) }
        queue.onFinish = { [weak self] report in
            guard let self, settings.notifies else { return }
            notifier.show(report, sound: settings.playsSound)
        }
        queue.onLateConflict = { kind, source, taken in
            // Рабочий поток ждёт ответа, окно при этом живёт.
            DispatchQueue.main.sync { MainActor.assumeIsolated { ConflictQuestion.ask(kind, source, taken.deletingLastPathComponent(), left: 1, name: taken.lastPathComponent)?.0 } }
        }
        queue.onIdle = { [weak self] in
            self?.status?.settle()
            self?.updates.installSoon()
        }
        notifier.onScreenshot = { Snapshot.save($0) }
        notifier.onOpen = { [weak self] report in
            if report.resultPaths.isEmpty { self?.status?.show(activate: true) } else { Finder.reveal(report.resultPaths) }
        }
        notifier.start()
        paste.onPaste = { [weak self] kind, files in self?.pasteFromFinder(kind, files) }
        drag.onDrop = { [weak self] kind, files, folder in self?.add(kind, files, to: folder) }
        updates.isIdle = { [weak self] in self?.queue.isBusy == false && NSApp.modalWindow == nil }
        updates.beforeRestart = { [weak self] in self?.remember() }
        NSApp.servicesProvider = self
        settings.onChange = { [weak self] in self?.applySettings() }
        applySettings()
        // При автозапуске вместе с Mac окно не нужно, а при первом запуске показываем, как пользоваться.
        if !UserDefaults.standard.bool(forKey: "wasLaunched") {
            UserDefaults.standard.set(true, forKey: "wasLaunched")
            status?.show(activate: true)
        }
        recall()
    }

    /// Перед перезапуском ради обновления запоминает итог, чтобы он не исчез с экрана.
    private func remember() {
        guard status?.window.isVisible == true else { return }
        UserDefaults.standard.set(queue.lastReport.flatMap { try? JSONEncoder().encode($0) } ?? Data(), forKey: "beforeUpdate")
    }

    private func recall() {
        guard let data = UserDefaults.standard.data(forKey: "beforeUpdate") else { return }
        UserDefaults.standard.removeObject(forKey: "beforeUpdate")
        if let report = try? JSONDecoder().decode(JobReport.self, from: data) { queue.restore(report) }
        status?.show(activate: false)
        status?.settle()
    }

    /// Программу открыли ещё раз. Если значок в строке меню выключен, это способ добраться до настроек.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        status?.show(activate: true)
        return false
    }

    /// Файлы, брошенные на значок программы.
    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        if !files.isEmpty { chooseDestination(for: files, kind: .copy) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard queue.isBusy else { return .terminateNow }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Копирование ещё идёт"
        alert.informativeText = "Если выйти, незаконченная копия удалится, а очередь очистится. Исходные файлы останутся на месте."
        alert.addButton(withTitle: "Продолжить копирование")
        alert.addButton(withTitle: "Прервать и выйти")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        queue.cancelAll { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    // MARK: Откуда приходят задания

    private func pasteFromFinder(_ kind: JobKind, _ files: [URL]) {
        switch Finder.currentFolder() {
        case .success(let folder): add(kind, files, to: folder)
        case .failure(let error): explain(error)
        }
    }

    /// Ставит задание в очередь. Если имя в папке уже занято, сначала спрашивает, что делать.
    private func add(_ kind: JobKind, _ files: [URL], to folder: URL) {
        let taken = NameConflict.find(files, in: folder)
        guard let choices = NameConflict.resolve(taken, in: folder, ask: { ConflictQuestion.ask(kind, $0, folder, left: $1) }) else { return }
        let chosen = files.filter { choices[$0] != .skip }
        if !chosen.isEmpty { queue.add(kind, chosen, to: folder, choices: choices) }
    }

    private func explain(_ error: Finder.Failure) {
        NSApp.activate()
        let alert = NSAlert()
        switch error {
        case .noPermission:
            alert.messageText = "Нужно разрешение для Finder"
            alert.informativeText = "Kochur спрашивает у Finder, какая папка открыта. Включите Finder напротив Kochur в разделе «Автоматизация», потом нажмите ⌘V ещё раз."
            alert.addButton(withTitle: "Открыть настройки")
            alert.addButton(withTitle: "Закрыть")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
            }
        case .noFolder:
            alert.messageText = "Сюда вставить нельзя"
            alert.informativeText = "Откройте в Finder обычную папку. В «Недавние» и в результаты поиска файлы скопировать нельзя."
            alert.runModal()
        }
    }

    /// Файлы бросили на окно или выбрали в меню «Службы»: осталось узнать, куда их положить.
    func chooseDestination(for files: [URL], kind: JobKind) {
        NSApp.activate()
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.message = files.count == 1 ? "Куда поместить «\(files[0].lastPathComponent)»?" : "Куда поместить объекты (\(files.count))?"
        panel.prompt = "Выбрать"
        let move = NSButton(checkboxWithTitle: "Переместить: удалить оригиналы, когда хэш-суммы совпадут", target: nil, action: nil)
        move.state = kind == .move ? .on : .off
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 40))
        move.frame = NSRect(x: 16, y: 10, width: 440, height: 20)
        box.addSubview(move)
        panel.accessoryView = box
        panel.isAccessoryViewDisclosed = true
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        add(move.state == .on ? .move : .copy, files, to: folder)
    }

    @objc func copyFiles(_ board: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let files = FinderPaste.files(on: board)
        // Службы ждут быстрого ответа, поэтому окно выбора открываем уже после него.
        if !files.isEmpty { Task { self.chooseDestination(for: files, kind: .copy) } }
    }

    @objc func moveFiles(_ board: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let files = FinderPaste.files(on: board)
        if !files.isEmpty { Task { self.chooseDestination(for: files, kind: .move) } }
    }

    // MARK: Меню и значок в строке меню

    func openSettings() {
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(settings: settings, updates: updates)))
            window.title = "Настройки Kochur"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        // Главное окно всегда сверху, поэтому настройки поднимаем на тот же уровень.
        settingsWindow?.level = settings.isOnTop ? .floating : .normal
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func applySettings() {
        status?.applySettings()
        paste.isEnabled = settings.interceptsPaste
        drag.run(settings.interceptsDrag)
        if settings.notifies { notifier.askPermission() }
        if settings.showsMenuIcon != (statusItem != nil) {
            if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
            statusItem = settings.showsMenuIcon ? makeStatusItem() : nil
        }
        if settings.updatesAutomatically != isUpdating {
            isUpdating = settings.updatesAutomatically
            updates.setAutomatic(isUpdating)
        }
    }

    private func makeStatusItem() -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Kochur")
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        return item
    }

    /// Главное меню на экране не видно, но его сочетания клавиш работают, пока окно программы впереди.
    private func makeMainMenu() {
        let main = NSMenu(), app = NSMenu(), windows = NSMenu(title: "Окно")
        app.addItem(withTitle: "Настройки…", action: #selector(showSettings), keyEquivalent: ",").target = self
        app.addItem(withTitle: "Выйти", action: #selector(quit), keyEquivalent: "q").target = self
        windows.addItem(withTitle: "Убрать в Dock", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "Закрыть", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        for menu in [app, windows] {
            let item = NSMenuItem()
            item.submenu = menu
            main.addItem(item)
        }
        NSApp.mainMenu = main
        NSApp.windowsMenu = windows
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector) {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        add("Показать окно", #selector(openWindow))
        if queue.isBusy { add(queue.isPaused ? "Продолжить" : "Пауза", #selector(togglePause)) }
        if queue.lastReport?.canSnapshot == true { add("Скриншот последней копии", #selector(snapshot)) }
        menu.addItem(.separator())
        add("Настройки…", #selector(showSettings))
        add("Проверить обновления", #selector(checkUpdates))
        menu.addItem(.separator())
        add("Выйти", #selector(quit))
    }

    @objc private func openWindow() { status?.show(activate: true) }
    @objc private func showSettings() { openSettings() }
    @objc private func togglePause() { queue.togglePause() }
    @objc private func snapshot() { if let report = queue.lastReport { Snapshot.save(report) } }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func checkUpdates() {
        openSettings()
        Task { await updates.check() }
    }
}
