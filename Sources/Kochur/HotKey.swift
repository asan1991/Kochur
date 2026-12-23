import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Сочетание клавиш, которое работает в любой программе. Разрешений не требует и нажатий не читает.
struct KeyCombo: Equatable {
    var code: Int
    /// Модификаторы в записи Carbon.
    var modifiers: Int

    static let standard = KeyCombo(code: kVK_ANSI_V, modifiers: controlKey | optionKey | shiftKey | cmdKey)

    init(code: Int, modifiers: Int) {
        self.code = code
        self.modifiers = modifiers
    }

    /// Нужны хотя бы два модификатора: иначе можно отобрать у программ обычные ⌘C и ⌘V.
    init?(_ event: NSEvent) {
        let pairs: [(NSEvent.ModifierFlags, Int)] = [(.control, controlKey), (.option, optionKey), (.shift, shiftKey), (.command, cmdKey)]
        let held = pairs.filter { event.modifierFlags.contains($0.0) }
        guard held.count >= 2, held.contains(where: { $0.0 != .shift }), Self.names[Int(event.keyCode)] != nil else { return nil }
        self.init(code: Int(event.keyCode), modifiers: held.reduce(0) { $0 | $1.1 })
    }

    init?(text: String) {
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 2, Self.names[parts[0]] != nil else { return nil }
        self.init(code: parts[0], modifiers: parts[1])
    }
    var text: String { "\(code)-\(modifiers)" }

    var title: String {
        [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")].filter { modifiers & $0.0 != 0 }.map(\.1).joined() + (Self.names[code] ?? "?")
    }

    private static let names: [Int: String] = [
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E", kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H",
        kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L", kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P",
        kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T", kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
        kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z", kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3", kVK_ANSI_4: "4", kVK_ANSI_5: "5",
        kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9", kVK_Space: "Пробел",
    ]
}

@MainActor
final class HotKey {
    var onPress: () -> Void = {}
    private var key: EventHotKeyRef?
    private(set) var combo: KeyCombo?
    static let id: UInt32 = 10

    init() {
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            var key = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &key)
            // Чужие сочетания отдаём дальше, их ждёт вставка в Finder.
            guard key.id == HotKey.id else { return OSStatus(eventNotHandledErr) }
            let own = Unmanaged<HotKey>.fromOpaque(context!).takeUnretainedValue()
            DispatchQueue.main.async { MainActor.assumeIsolated { own.onPress() } }
            return noErr
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), nil)
    }

    func set(_ new: KeyCombo?) {
        guard new != combo else { return }
        if let key { UnregisterEventHotKey(key) }
        key = nil
        combo = new
        guard let new else { return }
        RegisterEventHotKey(UInt32(new.code), UInt32(new.modifiers), EventHotKeyID(signature: 0x4B4F4348, id: Self.id), GetApplicationEventTarget(), 0, &key)
    }
}

/// Поле настроек: показывает сочетание и записывает новое.
struct KeyRecorder: View {
    @Binding var combo: KeyCombo?
    @State private var monitor: Any?
    @State private var isWrong = false

    var body: some View {
        HStack {
            Text(monitor != nil ? (isWrong ? "Нужны два модификатора" : "Нажмите клавиши…") : combo?.title ?? "Выключено")
                .foregroundStyle(monitor == nil && combo != nil ? .primary : .secondary)
            Button(monitor == nil ? "Изменить" : "Отмена") { if monitor == nil { start() } else { stop() } }
            if monitor == nil {
                if combo != nil { Button("Выключить") { combo = nil } } else { Button("Вернуть \(KeyCombo.standard.title)") { combo = .standard } }
            }
        }
        .onDisappear(perform: stop)
    }

    private func start() {
        isWrong = false
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == UInt16(kVK_Escape) { stop() } else if let new = KeyCombo(event) {
                combo = new
                stop()
            } else { isWrong = true }
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
