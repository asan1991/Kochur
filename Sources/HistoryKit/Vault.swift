import CryptoKit
import Darwin
import Foundation

/// Зашифрованная папка истории. Сеть, журналы и чужие папки она не трогает.
///
/// Шифр AES-GCM. Ключ шифра на диск не пишется: он каждый раз выводится внутри Secure Enclave из ключа, который
/// нельзя вынести с этого Mac. Поэтому файлы, скопированные на другой компьютер или в резервную копию, не прочитать.
/// Связка ключей здесь не подходит: программа подписана своим сертификатом, и после каждого обновления macOS
/// спрашивала бы пароль.
public final class Vault {
    public enum Failure: Error { case noKey, damaged }

    private struct KeyFile: Codable {
        let enclave: Data, peer: Data, salt: Data
    }

    public let folder: URL
    private let hasEnclave: Bool
    private var key: SymmetricKey?
    private var keyFile: URL { folder.appendingPathComponent("key") }

    public init(folder: URL, hasEnclave: Bool = SecureEnclave.isAvailable) {
        self.folder = folder
        self.hasEnclave = hasEnclave
    }

    /// Без ключа история живёт только в памяти: открытым текстом она на диск не пишется никогда.
    private func unlock(creating: Bool) throws -> SymmetricKey {
        if let key { return key }
        guard hasEnclave else { throw Failure.noKey }
        let file: KeyFile, own: SecureEnclave.P256.KeyAgreement.PrivateKey
        if let data = try? Self.read(keyFile) {
            guard let saved = try? JSONDecoder().decode(KeyFile.self, from: data),
                let restored = try? SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: saved.enclave)
            else { throw Failure.noKey }
            (file, own) = (saved, restored)
        } else {
            // Файл ключа есть, но не читается: новый поверх него не создаём.
            guard creating, !FileManager.default.fileExists(atPath: keyFile.path) else { throw Failure.noKey }
            own = try SecureEnclave.P256.KeyAgreement.PrivateKey()
            let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            file = KeyFile(enclave: own.dataRepresentation, peer: P256.KeyAgreement.PrivateKey().publicKey.rawRepresentation, salt: salt)
            try makeFolder()
            try Self.write(JSONEncoder().encode(file), to: keyFile)
        }
        let secret = try own.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(rawRepresentation: file.peer))
        let result = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: file.salt, sharedInfo: Data("kochur-history-1".utf8), outputByteCount: 32)
        key = result
        return result
    }

    /// Можно ли хранить историю на диске.
    public func canStore() -> Bool { (try? unlock(creating: true)) != nil }

    public func save(_ data: Data, as name: String) throws {
        let key = try unlock(creating: true)
        // Имя входит в подпись: файлы нельзя незаметно поменять местами.
        guard let sealed = try AES.GCM.seal(data, using: key, authenticating: Data(name.utf8)).combined else { throw Failure.damaged }
        try makeFolder()
        try Self.write(sealed, to: folder.appendingPathComponent(name))
    }

    /// Пусто, если такого файла нет.
    public func load(_ name: String) throws -> Data? {
        let file = folder.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let key = try unlock(creating: false)
        guard let box = try? AES.GCM.SealedBox(combined: Self.read(file)), let data = try? AES.GCM.open(box, using: key, authenticating: Data(name.utf8)) else {
            throw Failure.damaged
        }
        return data
    }

    public func remove(_ name: String) { unlink(folder.appendingPathComponent(name).path) }

    public func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0 != "key" }
    }

    /// Стирает и данные, и ключ: без ключа уцелевшие где-либо копии файлов бесполезны.
    public func destroy() {
        key = nil
        // Сначала ключ. Папка удаляется, только если в ней ничего не осталось.
        unlink(keyFile.path)
        names().forEach(remove)
        rmdir(folder.path)
    }

    private func makeFolder() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(folder.path, 0o700)
        var folder = folder, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
    }

    private static func read(_ file: URL) throws -> Data {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure.damaged }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        return try handle.readToEnd() ?? Data()
    }

    /// Файл появляется сразу целиком и сразу закрыт для других пользователей.
    private static func write(_ data: Data, to file: URL) throws {
        let temporary = file.path + ".new"
        unlink(temporary)
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.damaged }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            guard rename(temporary, file.path) == 0 else { throw Failure.damaged }
        } catch {
            unlink(temporary)
            throw error
        }
    }
}
