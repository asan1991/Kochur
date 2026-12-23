import CryptoKit
import Darwin
import Foundation
import Security

/// Собирает новую версию рядом со старой, проверяет её и меняет их местами.
public enum Installer {
    /// Содержимое патча: `files.json` со списком всех файлов новой версии и сами изменения.
    /// Файл «имя.bspatch» – разница со старым файлом, просто «имя» – новый файл целиком. Остальное берётся из старой версии.
    struct Contents: Codable { let files: [String: String] }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = [:]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateError("Не удалось подготовить обновление") }
    }

    /// Распаковывает уже проверенный по подписи архив в `folder`.
    public static func unpack(_ archive: Data, to folder: URL) throws {
        let file = folder.appendingPathComponent("archive.zip")
        try archive.write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        try run("/usr/bin/ditto", ["-x", "-k", file.path, folder.path])
    }

    /// Собирает новую версию из старой и распакованного патча.
    public static func assemble(old: URL, patch: URL, new: URL) throws {
        let manager = FileManager.default
        let contents = try JSONDecoder().decode(Contents.self, from: Data(contentsOf: patch.appendingPathComponent("files.json")))
        for (path, hash) in contents.files.sorted(by: { $0.key < $1.key }) {
            guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { throw UpdateError("Неверный патч") }
            let target = new.appendingPathComponent(path), before = old.appendingPathComponent(path)
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let whole = patch.appendingPathComponent("tree/" + path), difference = patch.appendingPathComponent("tree/" + path + ".bspatch")
            if manager.fileExists(atPath: difference.path) {
                try run("/usr/bin/bspatch", [before.path, target.path, difference.path])
                chmod(target.path, 0o755)
            } else {
                try manager.copyItem(at: manager.fileExists(atPath: whole.path) ? whole : before, to: target)
            }
            let now = SHA256.hash(data: try Data(contentsOf: target)).map { String(format: "%02x", $0) }.joined()
            guard now == hash else { throw UpdateError("Файл после патча не совпал с выпуском") }
        }
    }

    /// Новая версия должна быть подписана тем же сертификатом, что и работающая, и иметь обещанный номер.
    public static func verify(_ app: URL, version: Version, requirement: SecRequirement) throws {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { throw UpdateError("Новая версия повреждена") }
        // Проверка подписи не обращается в интернет (kSecCSNoNetworkAccess, в Swift это имя недоступно).
        let noNetwork: UInt32 = 1 << 29
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate | noNetwork)
        guard SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { throw UpdateError("Новая версия подписана не тем сертификатом") }
        let plist = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard plist?["CFBundleShortVersionString"] as? String == version.description else { throw UpdateError("Номер новой версии не совпал") }
    }

    /// Требование к подписи самой работающей программы.
    public static func ownRequirement() throws -> SecRequirement {
        var me: SecCode?, disk: SecStaticCode?, requirement: SecRequirement?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me, SecCodeCopyStaticCode(me, [], &disk) == errSecSuccess, let disk,
              SecCodeCopyDesignatedRequirement(disk, [], &requirement) == errSecSuccess, let requirement
        else { throw UpdateError("Не удалось прочитать подпись программы") }
        return requirement
    }

    /// Меняет версии местами одним действием: ни на миг не бывает, что программы нет на месте.
    public static func swap(_ new: URL, with current: URL) throws {
        guard renamex_np(new.path, current.path, UInt32(RENAME_SWAP | RENAME_NOFOLLOW_ANY)) == 0 else {
            throw UpdateError("Нет права заменить программу в этой папке")
        }
    }
}
