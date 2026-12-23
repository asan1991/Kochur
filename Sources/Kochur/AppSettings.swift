import Foundation
import HistoryKit
import Observation

/// Настройки программы. Хранятся там же, где у всех программ, и больше никуда не попадают.
@MainActor
@Observable
final class AppSettings {
    enum WindowSize: Double, CaseIterable, Identifiable {
        case small = 1, medium = 1.25, large = 1.5
        var id: Double { rawValue }
        var title: String { self == .small ? "Маленький" : self == .medium ? "Средний" : "Большой" }
    }

    @ObservationIgnored private let store = UserDefaults.standard
    @ObservationIgnored var onChange: () -> Void = {}

    var idleOpacity: Double { didSet { save(idleOpacity, "idleOpacity") } }
    var windowSize: WindowSize { didSet { save(windowSize.rawValue, "windowSize") } }
    var isOnTop: Bool { didSet { save(isOnTop, "isOnTop") } }
    var notifies: Bool { didSet { save(notifies, "notifies") } }
    var playsSound: Bool { didSet { save(playsSound, "playsSound") } }
    var showsMenuIcon: Bool { didSet { save(showsMenuIcon, "showsMenuIcon") } }
    var interceptsPaste: Bool { didSet { save(interceptsPaste, "interceptPaste") } }
    var interceptsDrag: Bool { didSet { save(interceptsDrag, "interceptDrag") } }
    var updatesAutomatically: Bool { didSet { save(updatesAutomatically, "updatesAutomatically") } }

    var keepsClipboard: Bool { didSet { save(keepsClipboard, "keepsClipboard") } }
    var clipboardAsIcons: Bool { didSet { save(clipboardAsIcons, "clipboardAsIcons") } }
    var clipboardRetention: Retention { didSet { save(clipboardRetention.rawValue, "clipboardRetention") } }
    var operationRetention: Retention { didSet { save(operationRetention.rawValue, "operationRetention") } }
    /// Пусто, если сочетание выключено.
    var clipboardKey: KeyCombo? { didSet { save(clipboardKey?.text ?? "", "clipboardKey") } }
    var excludedApps: [String] { didSet { save(excludedApps, "excludedApps") } }

    init() {
        store.register(defaults: [
            "idleOpacity": 0.5, "windowSize": 1.0, "isOnTop": true, "notifies": true, "playsSound": true,
            "showsMenuIcon": true, "interceptPaste": true, "interceptDrag": false, "updatesAutomatically": true,
            "keepsClipboard": true, "clipboardAsIcons": false, "clipboardRetention": "day", "operationRetention": "month",
            "clipboardKey": KeyCombo.standard.text, "excludedApps": ClipRule.passwordApps,
        ])
        idleOpacity = min(1, max(0.2, store.double(forKey: "idleOpacity")))
        windowSize = WindowSize(rawValue: store.double(forKey: "windowSize")) ?? .small
        isOnTop = store.bool(forKey: "isOnTop")
        notifies = store.bool(forKey: "notifies")
        playsSound = store.bool(forKey: "playsSound")
        showsMenuIcon = store.bool(forKey: "showsMenuIcon")
        interceptsPaste = store.bool(forKey: "interceptPaste")
        interceptsDrag = store.bool(forKey: "interceptDrag")
        updatesAutomatically = store.bool(forKey: "updatesAutomatically")
        keepsClipboard = store.bool(forKey: "keepsClipboard")
        clipboardAsIcons = store.bool(forKey: "clipboardAsIcons")
        clipboardRetention = Retention(rawValue: store.string(forKey: "clipboardRetention") ?? "") ?? .day
        operationRetention = Retention(rawValue: store.string(forKey: "operationRetention") ?? "") ?? .month
        clipboardKey = KeyCombo(text: store.string(forKey: "clipboardKey") ?? "")
        excludedApps = store.stringArray(forKey: "excludedApps") ?? ClipRule.passwordApps
    }

    private func save(_ value: Any, _ key: String) {
        store.set(value, forKey: key)
        onChange()
    }
}
