import AppKit
import CopyCore
import HistoryKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let queue = CopyQueue()
    private let settings = AppSettings()
    private let paste = FinderPaste()
    private let drag = DragCatcher()
    private let notifier = Notifier()
    private let updates = Updates()
    private let hotKey = HotKey()
    private let watcher: ClipWatcher
    private let operations: OperationStore
    private var clipPanel: ClipPanel?
    private var historyWindow: NSWindow?
    private var cleaning: Timer?
    private var status: StatusWindow?
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var isUpdating = false

    override init() {
        // У проверочных сборок другое имя, поэтому их данные лежат отдельно.
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "io.github.asan1991.kochur")
        let settings = settings
        watcher = ClipWatcher(store: ClipStore(
            vault: Vault(folder: support.appendingPathComponent("Clipboard")), retention: settings.keepsClipboard ? settings.clipboardRetention : .untilQuit))
        operations = OperationStore(vault: Vault(folder: support.appendingPathComponent("Operations")), retention: settings.operationRetention)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        makeMainMenu()
        status = StatusWindow(queue: queue, settings: settings, content: StatusView(
            queue: queue, settings: settings, drop: { [weak self] in self?.chooseDestination(for: $0, kind: .copy) },
            openSettings: { [weak self] in self?.openSettings() }, openHistory: { [weak self] in self?.openHistory() }))
        clipPanel = ClipPanel(
            watcher: watcher, settings: settings, openWindow: { [weak self] in self?.status?.show(activate: true) },
            openSettings: { [weak self] in self?.openSettings() })
        hotKey.onPress = { [weak self] in self?.clipPanel?.toggle(under: nil) }
        queue.onRows = { [weak self] rows in self?.remember(rows) }
        // Срок хранения истекает и тогда, когда ничего не копируют.
        cleaning = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.watcher.store.purge()
                self?.operations.purge()
            }
        }
        cleaning?.tolerance = 10
        refreshIcon()
        queue.onStart = { [weak self] in self?.status?.show(activate: false) }
        queue.onFinish = { [weak self] report in
            guard let self, settings.notifies else { return }
            notifier.show(report, sound: settings.playsSound)
        }
        queue.onConflict = { conflict in
            // Рабочий поток ждёт ответа, окно при этом живёт.
            DispatchQueue.main.sync { MainActor.assumeIsolated { ConflictQuestion.ask(conflict) } }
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

    private func remember(_ rows: [QueueRow]) {
        let now = Date()
        operations.add(rows.map {
            Operation(date: now, isMove: $0.kind == .move, name: $0.name, source: $0.path, destination: $0.destination, result: $0.result, isGood: $0.state == .done, isSame: $0.isSame)
        })
    }

    /// После обновления macOS помнит прежние сведения о программе, в том числе версию без иконки.
    /// Поэтому новая версия один раз просит прочитать их заново: иначе в уведомлениях остаётся пустой значок.
    private func refreshIcon() {
        let version = Updates.version.description
        guard UserDefaults.standard.string(forKey: "registeredVersion") != version else { return }
        UserDefaults.standard.set(version, forKey: "registeredVersion")
        LSRegisterURL(Bundle.main.bundleURL as CFURL, true)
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

    /// Ставит задание в очередь. Занятые имена задание сверит само и спросит, только если содержимое разное.
    private func add(_ kind: JobKind, _ files: [URL], to folder: URL) { queue.add(kind, files, to: folder) }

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
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(
                settings: settings, updates: updates, watcher: watcher, openHistory: { [weak self] in self?.openHistory() })))
            window.title = "Настройки Kochur"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func openHistory() {
        if historyWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: OperationsView(store: operations)))
            window.title = "История копирования"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 580, height: 440))
            window.isReleasedWhenClosed = false
            window.center()
            historyWindow = window
        }
        NSApp.activate()
        historyWindow?.makeKeyAndOrderFront(nil)
    }

    private func applySettings() {
        operations.retention = settings.operationRetention
        watcher.excluded = settings.excludedApps
        watcher.run(settings.keepsClipboard)
        if settings.keepsClipboard {
            watcher.store.retention = settings.clipboardRetention
        } else {
            // Историю выключили: уже собранное стирается.
            clipPanel?.close()
            watcher.store.clear()
            watcher.store.retention = .untilQuit
        }
        hotKey.set(settings.keepsClipboard ? settings.clipboardKey : nil)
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
        item.button?.target = self
        item.button?.action = #selector(clickIcon)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        return item
    }

    /// Левый щелчок открывает историю буфера обмена, правый – меню.
    @objc private func clickIcon() {
        let event = NSApp.currentEvent
        let isRight = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        guard isRight || !settings.keepsClipboard, let statusItem else {
            clipPanel?.toggle(under: statusItem?.button)
            return
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        // Меню закрылось: следующий левый щелчок снова откроет историю.
        statusItem.menu = nil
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
        if settings.keepsClipboard {
            add("История буфера обмена", #selector(showClips))
            add(watcher.isPaused ? "Продолжить запись буфера" : "Приостановить запись буфера", #selector(toggleClips))
        }
        add("История копирования", #selector(showHistory))
        menu.addItem(.separator())
        add("Настройки…", #selector(showSettings))
        add("Проверить обновления", #selector(checkUpdates))
        menu.addItem(.separator())
        add("Выйти", #selector(quit))
    }

    @objc private func showClips() { clipPanel?.toggle(under: statusItem?.button) }
    @objc private func toggleClips() { watcher.isPaused.toggle() }
    @objc private func showHistory() { openHistory() }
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
