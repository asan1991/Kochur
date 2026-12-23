import AppKit
import HistoryKit
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @Bindable var settings: AppSettings
    let updates: Updates
    let watcher: ClipWatcher
    let openHistory: () -> Void
    @State private var startsAtLogin = SMAppService.mainApp.status == .enabled
    @State private var isPermitted = DragCatcher.isPermitted

    var body: some View {
        Form {
            Section("Окно") {
                Picker("Размер", selection: $settings.windowSize) {
                    ForEach(AppSettings.WindowSize.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                LabeledContent("Видимость после копирования") {
                    HStack {
                        Slider(value: $settings.idleOpacity, in: 0.2...1).frame(width: 150).labelsHidden()
                        Text("\(Int((settings.idleOpacity * 100).rounded())) %").monospacedDigit().frame(width: 46, alignment: .trailing)
                    }
                }
                Toggle("Поверх всех окон", isOn: $settings.isOnTop)
            }
            Section("Копирование") {
                Toggle("Копировать по ⌘V в Finder", isOn: $settings.interceptsPaste)
                Toggle("Забирать файлы, перетащенные мышкой", isOn: $settings.interceptsDrag)
                if settings.interceptsDrag {
                    if isPermitted {
                        Text("Разрешение «Универсальный доступ» есть.").font(.callout).foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Нужно разрешение «Универсальный доступ»: без него macOS не покажет программе, куда вы бросаете файлы. Пока его нет, перетаскивание выполняет Finder.")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            Button("Открыть настройки macOS") {
                                DragCatcher.askPermission()
                                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                            }
                        }
                    }
                }
            }
            Section("Когда копирование закончилось") {
                Toggle("Показывать уведомление", isOn: $settings.notifies)
                Toggle("Со звуком", isOn: $settings.playsSound).disabled(!settings.notifies)
            }
            Section("Буфер обмена") {
                Toggle("Вести историю буфера обмена", isOn: $settings.keepsClipboard)
                if settings.keepsClipboard {
                    AccessNote(watcher: watcher)
                    LabeledContent("Открыть историю") { KeyRecorder(combo: $settings.clipboardKey) }
                    Picker("Показывать", selection: $settings.clipboardAsIcons) {
                        Text("Списком").tag(false)
                        Text("Значками").tag(true)
                    }
                    .pickerStyle(.segmented)
                    Picker("Хранить", selection: $settings.clipboardRetention) { ForEach(Retention.allCases) { Text($0.title).tag($0) } }
                    DisclosureGroup("Не сохранять из программ (\(settings.excludedApps.count))") {
                        ForEach(settings.excludedApps, id: \.self) { id in
                            LabeledContent(Self.appName(id)) { Button("Убрать") { settings.excludedApps.removeAll { $0 == id } } }
                        }
                        Button("Добавить программу…", action: addApp)
                    }
                    Text("История зашифрована, и открыть её можно только на этом Mac. Пароль, который программа не пометила как секретный, распознать нельзя: перед его копированием запись можно приостановить. Если выключить историю, собранное сотрётся.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Section("История копирования") {
                Picker("Хранить", selection: $settings.operationRetention) {
                    ForEach(Retention.allCases.filter { $0 != .hour }) { Text($0.title).tag($0) }
                }
                Button("Открыть историю", action: openHistory)
            }
            Section("Программа") {
                Toggle("Значок в строке меню", isOn: $settings.showsMenuIcon)
                Toggle("Запускать вместе с Mac", isOn: Binding(get: { startsAtLogin }, set: { setLogin($0) }))
            }
            Section("Обновления") {
                Toggle("Обновлять автоматически", isOn: $settings.updatesAutomatically)
                LabeledContent("Версия \(Updates.version.description)") {
                    Button("Проверить обновления") { Task { await updates.check() } }.disabled(updates.isWorking)
                }
                if !updates.status.isEmpty { Text(updates.status).font(.callout).foregroundStyle(.secondary) }
            }
            Section {
                Button("Made by asan_djantaliev") {
                    NSWorkspace.shared.open(URL(string: "https://github.com/asan1991?tab=repositories")!)
                }
                .buttonStyle(.link)
                .frame(maxWidth: .infinity)
                .help("Открыть страницу на GitHub")
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 720)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Человек мог вернуться из настроек macOS, где дал разрешение.
            isPermitted = DragCatcher.isPermitted
            startsAtLogin = SMAppService.mainApp.status == .enabled
            watcher.refreshAccess()
            settings.onChange()
        }
    }

    private static func appName(_ id: String) -> String {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return id }
        return FileManager.default.displayName(atPath: app.path)
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.prompt = "Добавить"
        guard panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier, !settings.excludedApps.contains(id) else { return }
        settings.excludedApps.append(id)
    }

    private func setLogin(_ isOn: Bool) {
        do {
            if isOn { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSAlert(error: error).runModal()
        }
        startsAtLogin = SMAppService.mainApp.status == .enabled
    }
}
