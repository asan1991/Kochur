import AppKit
import CopyCore
import CryptoKit
import Observation
import UpdateKit

/// Обновления с GitHub. Сама программа в сеть не выходит: файлы приносит помощник KochurNet.
@MainActor
@Observable
final class Updates {
    private(set) var status = ""
    private(set) var isWorking = false
    /// Собранная и проверенная новая версия, которая ждёт, пока закончится копирование.
    @ObservationIgnored private var ready: (app: URL, version: Version)?
    @ObservationIgnored private var scheduler: NSBackgroundActivityScheduler?
    @ObservationIgnored private var delayed: Timer?
    @ObservationIgnored var isIdle: () -> Bool = { true }
    @ObservationIgnored var beforeRestart: () -> Void = {}

    static var version: Version {
        Version(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") ?? Version("0.0.0")!
    }

    /// Автоматическая проверка: вскоре после запуска и потом примерно раз в шесть часов.
    func setAutomatic(_ isOn: Bool) {
        scheduler?.invalidate()
        scheduler = nil
        guard isOn else { return }
        let scheduler = NSBackgroundActivityScheduler(identifier: "io.github.asan1991.kochur.update")
        scheduler.interval = 6 * 3600
        scheduler.tolerance = 3600
        scheduler.repeats = true
        scheduler.qualityOfService = .utility
        scheduler.schedule { [weak self] done in
            Task { @MainActor in
                await self?.check()
                done(.finished)
            }
        }
        self.scheduler = scheduler
        let last = UserDefaults.standard.double(forKey: "lastUpdateCheck")
        if Date().timeIntervalSince1970 - last > 3600 { Task { await check() } }
    }

    func check() async {
        guard !isWorking, ready == nil else { return installSoon() }
        isWorking = true
        defer { isWorking = false }
        status = "Проверяю…"
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "lastUpdateCheck")
        do {
            guard let text = Bundle.main.object(forInfoDictionaryKey: "KochurUpdateKey") as? String, let raw = Data(base64Encoded: text),
                  let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else { throw UpdateError("В программе нет ключа обновлений") }
            let manifest = try Manifest.open(try await fetch(AllowedAddress.manifest, 1 << 18), key: key)
            guard manifest.isNewer(than: Self.version) else { return status = "У вас последняя версия" }
            status = "Скачиваю \(manifest.version)…"
            let app: URL
            if let patch = manifest.patch(from: Self.version), let built = try? await prepare(manifest, patch, isPatch: true) {
                app = built
            } else {
                app = try await prepare(manifest, manifest.archive, isPatch: false)
            }
            ready = (app, manifest.version)
            status = "Версия \(manifest.version) установится, когда закончится копирование"
            installSoon()
        } catch {
            status = error.localizedDescription
        }
    }

    private func fetch(_ url: URL, _ limit: Int) async throws -> Data {
        let connection = NSXPCConnection(serviceName: "io.github.asan1991.kochur.net")
        connection.remoteObjectInterface = NSXPCInterface(with: FetchService.self)
        connection.resume()
        defer { connection.invalidate() }
        return try await withCheckedThrowingContinuation { continuation in
            let service = connection.remoteObjectProxyWithErrorHandler { _ in
                continuation.resume(throwing: UpdateError("Помощник обновлений не запустился"))
            } as! FetchService
            service.fetch(url.absoluteString, limit: limit) { data, problem in
                if let data { continuation.resume(returning: data) } else { continuation.resume(throwing: UpdateError(problem ?? "Нет связи с GitHub")) }
            }
        }
    }

    private func prepare(_ manifest: Manifest, _ file: Manifest.File, isPatch: Bool) async throws -> URL {
        guard let url = AllowedAddress.asset(version: manifest.version, name: file.name) else { throw UpdateError("Неверное имя файла") }
        let data = try await fetch(url, file.size)
        // Сначала хэш из подписанного описания, и только потом распаковка.
        try file.check(data)
        let requirement = try Installer.ownRequirement(), current = Bundle.main.bundleURL
        return try await Task.detached(priority: .utility) {
            // Рядом с программой: поменять местами можно только на одном диске.
            let folder = current.deletingLastPathComponent().appendingPathComponent(".kochur-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            do {
                try Installer.unpack(data, to: folder)
                let app = folder.appendingPathComponent("Kochur.app")
                if isPatch { try Installer.assemble(old: current, patch: folder.appendingPathComponent("patch"), new: app) }
                try Installer.verify(app, version: manifest.version, requirement: requirement)
                return app
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        }.value
    }

    /// Ставит обновление через двадцать секунд покоя, чтобы итог копирования можно было прочитать.
    func installSoon() {
        delayed?.invalidate()
        guard ready != nil else { return }
        delayed = Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.install() } }
    }

    private func install() {
        guard let ready else { return }
        // Идёт копирование или открыт вопрос: попробуем позже.
        guard isIdle() else { return installSoon() }
        let current = Bundle.main.bundleURL
        do {
            try Installer.swap(ready.app, with: current)
        } catch {
            status = error.localizedDescription
            return
        }
        self.ready = nil
        // На месте новой версии теперь старая, её папка больше не нужна.
        try? FileManager.default.removeItem(at: ready.app.deletingLastPathComponent())
        beforeRestart()
        let options = NSWorkspace.OpenConfiguration()
        options.createsNewApplicationInstance = true
        options.activates = false
        NSWorkspace.shared.openApplication(at: current, configuration: options) { _, error in
            // Новая версия не открылась: старая продолжает работать, новая запустится в следующий раз.
            if error == nil { DispatchQueue.main.async { exit(0) } }
        }
    }
}
