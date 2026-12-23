import CryptoKit
import Foundation

public struct Version: Comparable, Codable, CustomStringConvertible, Sendable {
    let parts: [Int]
    public init?(_ text: String) {
        guard text.wholeMatch(of: #/\d{1,6}\.\d{1,6}\.\d{1,6}/#) != nil else { return nil }
        parts = text.split(separator: ".").map { Int($0)! }
    }
    public init(from decoder: Decoder) throws {
        guard let value = Version(try decoder.singleValueContainer().decode(String.self)) else { throw UpdateError("Неверный номер версии") }
        self = value
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
    public var description: String { parts.map(String.init).joined(separator: ".") }
    public static func < (a: Version, b: Version) -> Bool { a.parts.lexicographicallyPrecedes(b.parts) }
}

/// Описание выпуска. Подписано целиком: версия, размеры и хэши файлов подменить нельзя.
public struct Manifest: Codable, Sendable {
    public struct File: Codable, Sendable {
        public let name: String
        public let size: Int
        public let sha256: String
        /// Для патча: с какой версии он обновляет.
        public let from: Version?

        public func check(_ data: Data) throws {
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard data.count == size, hash == sha256 else { throw UpdateError("Скачанный файл не совпал с подписанным описанием") }
        }
    }
    public let version: Version
    public let minimumSystem: Version
    public let archive: File
    public let patches: [File]

    private struct Envelope: Codable {
        let payload: Data
        let signature: Data
    }

    /// Читает описание, только если его подпись верна.
    public static func open(_ data: Data, key: Curve25519.Signing.PublicKey) throws -> Manifest {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else { throw UpdateError("Описание обновления не читается") }
        guard key.isValidSignature(envelope.signature, for: envelope.payload) else { throw UpdateError("Подпись обновления неверна") }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: envelope.payload) else { throw UpdateError("Описание обновления не читается") }
        return manifest
    }

    /// Возвращаться на старую версию нельзя, даже если описание подписано.
    public func isNewer(than current: Version, system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> Bool {
        let mac = Version("\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)")!
        return version > current && minimumSystem <= mac
    }

    public func patch(from current: Version) -> File? { patches.first { $0.from == current } }
}
