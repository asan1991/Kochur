import CryptoKit
import Foundation
import Testing
@testable import HistoryKit

/// Все данные придуманные и лежат во временной папке. Настоящий буфер обмена не читается.
@Suite(.serialized) @MainActor final class HistoryTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kochur-history-\(UUID().uuidString)/История")
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    deinit { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }

    private func store(_ retention: Retention = .day, at date: Date? = nil, enclave: Bool = true) -> ClipStore {
        ClipStore(vault: Vault(folder: folder, hasEnclave: enclave), retention: retention, now: date ?? now)
    }
    private func add(_ text: String, to store: ClipStore, at date: Date? = nil) {
        let content = ["public.utf8-plain-text": Data(text.utf8)]
        store.add(Clip(date: date ?? now, kind: .text, preview: text, content: content), content)
    }
    private var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    @Test func survivesRestartAndIsEncrypted() throws {
        let secret = "секретная строка 12345"
        add(secret, to: store())
        #expect(names.count == 3)
        for name in names {
            let url = folder.appendingPathComponent(name), data = try Data(contentsOf: url)
            #expect(data.range(of: Data(secret.utf8)) == nil && data.range(of: Data("12345".utf8)) == nil)
            #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
        }
        #expect(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int == 0o700)
        #expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let again = store()
        #expect(again.clips.map(\.preview) == [secret])
        #expect(again.content(of: again.clips[0].id) == ["public.utf8-plain-text": Data(secret.utf8)])
    }

    @Test func otherKeyCannotRead() throws {
        let vault = Vault(folder: folder)
        try vault.save(Data("x".utf8), as: "a")
        // Файл переставили под другое имя или изменили: он не откроется.
        try FileManager.default.copyItem(at: folder.appendingPathComponent("a"), to: folder.appendingPathComponent("b"))
        #expect(throws: Vault.Failure.damaged) { try vault.load("b") }
        let stolen = folder.deletingLastPathComponent().appendingPathComponent("другая")
        let other = Vault(folder: stolen)
        try other.save(Data("y".utf8), as: "z")
        try FileManager.default.copyItem(at: folder.appendingPathComponent("a"), to: stolen.appendingPathComponent("a"))
        #expect(throws: Vault.Failure.damaged) { try other.load("a") }
        #expect(try vault.load("a") == Data("x".utf8) && vault.load("нет") == nil)
    }

    @Test func withoutKeyNothingIsWritten() {
        let store = store(enclave: false)
        add("только в памяти", to: store)
        #expect(store.isMemoryOnly && store.clips.count == 1 && store.content(of: store.clips[0].id) != nil && names.isEmpty)
    }

    /// Файл ключа испорчен: старое не затирается открытым текстом, новое живёт в памяти.
    @Test func brokenKeyMeansMemoryOnly() throws {
        add("раз", to: store())
        try Data("мусор".utf8).write(to: folder.appendingPathComponent("key"))
        let store = store()
        #expect(store.isMemoryOnly && store.clips.isEmpty)
        let before = names
        add("два", to: store)
        #expect(names == before && store.clips.count == 1)
    }

    @Test func damagedIndexStartsOver() throws {
        add("раз", to: store())
        try Data("мусор".utf8).write(to: folder.appendingPathComponent("index"))
        let store = store()
        #expect(store.clips.isEmpty && !store.isMemoryOnly && names.isEmpty)
        add("два", to: store)
        #expect(self.store().clips.map(\.preview) == ["два"])
    }

    @Test func clearRemovesFilesAndKey() {
        let store = store()
        add("a", to: store)
        store.togglePin(store.clips[0].id)
        store.clear()
        #expect(store.clips.isEmpty && !FileManager.default.fileExists(atPath: folder.path))
        add("b", to: store)
        #expect(self.store().clips.map(\.preview) == ["b"])
    }

    @Test(arguments: [(Retention.hour, 3600.0), (.day, 86_400), (.week, 604_800), (.month, 2_592_000)]) func oldClipsExpire(retention: Retention, seconds: Double) {
        let first = store(retention)
        add("старое", to: first, at: now.addingTimeInterval(-seconds + 5))
        add("закреплено", to: first, at: now.addingTimeInterval(-seconds + 5))
        first.togglePin(first.clips.first { $0.preview == "закреплено" }!.id)
        add("новое", to: first)
        first.purge(now: now)
        #expect(first.clips.count == 3)
        // И во время работы, и при запуске.
        first.purge(now: now.addingTimeInterval(10))
        #expect(Set(first.clips.map(\.preview)) == ["закреплено", "новое"] && names.count == 4)
        #expect(store(retention, at: now.addingTimeInterval(seconds + 10)).clips.map(\.preview) == ["закреплено"])
    }

    @Test func foreverKeepsAndUntilQuitForgets() {
        add("a", to: store(.forever))
        #expect(store(.forever, at: now.addingTimeInterval(1e9)).clips.count == 1)
        let store = store(.forever)
        store.retention = .untilQuit
        #expect(names.isEmpty && store.clips.count == 1 && store.content(of: store.clips[0].id) != nil)
        add("b", to: store)
        #expect(names.isEmpty)
        store.retention = .forever
        #expect(self.store(.forever).clips.map(\.preview) == ["b", "a"])
        #expect(self.store(.untilQuit).clips.isEmpty && names.isEmpty)
    }

    @Test func repeatedClipRises() {
        let store = store()
        for text in ["a", "b", "a"] { add(text, to: store) }
        #expect(store.clips.map(\.preview) == ["a", "b"] && names.count == 4)
        store.raise(store.clips[1].id, now: now)
        #expect(store.clips.map(\.preview) == ["b", "a"])
        store.remove(store.clips[0].id)
        #expect(names.count == 3 && self.store().clips.map(\.preview) == ["a"])
    }

    @Test func limitsAreKept() {
        let store = store()
        add(String(repeating: "x", count: ClipStore.itemLimit + 1), to: store)
        #expect(store.clips.isEmpty)
        for index in 0..<8 { add("\(index)" + String(repeating: "x", count: 9 << 20), to: store) }
        #expect(store.clips.count == 6 && store.clips[0].preview.hasPrefix("7") && store.clips[0].preview.count == 2000)
        #expect(names.count == 8)
    }

    @Test func secretsAreSkipped() {
        let plain = "public.utf8-plain-text"
        #expect(ClipRule.isAllowed(types: [plain], apps: ["com.apple.Safari"], excluded: ClipRule.passwordApps))
        for type in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword"] {
            #expect(!ClipRule.isAllowed(types: [plain, type], apps: [], excluded: []), "\(type)")
        }
        for app in ["com.apple.Passwords", "com.apple.keychainaccess", "com.1password.1password", "COM.BITWARDEN.desktop"] {
            #expect(!ClipRule.isAllowed(types: [plain], apps: ["com.apple.Safari", app], excluded: ClipRule.passwordApps), "\(app)")
        }
    }

    @Test func operationsAreStoredAndExpire() throws {
        func store(_ retention: Retention, _ date: Date) -> OperationStore { OperationStore(vault: Vault(folder: folder), retention: retention, now: date) }
        func operation(_ name: String, _ date: Date) -> HistoryKit.Operation {
            Operation(date: date, isMove: false, name: name, source: "/личное/\(name)", destination: "/куда", result: nil, isGood: true, isSame: false)
        }
        let first = store(.month, now)
        first.add([operation("a", now)])
        first.add([operation("b", now.addingTimeInterval(86_400))])
        for name in names { #expect(try Data(contentsOf: folder.appendingPathComponent(name)).range(of: Data("личное".utf8)) == nil) }
        #expect(store(.month, now.addingTimeInterval(86_400)).operations.map(\.name) == ["b", "a"])
        #expect(store(.month, now.addingTimeInterval(30.5 * 86_400)).operations.map(\.name) == ["b"])
        let last = store(.month, now.addingTimeInterval(86_400))
        last.clear()
        #expect(last.operations.isEmpty && !FileManager.default.fileExists(atPath: folder.path))
    }
}
