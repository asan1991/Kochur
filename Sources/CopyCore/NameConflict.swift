import Foundation

/// Что делать с объектом, имя которого в папке уже занято.
public enum ConflictChoice: Sendable, Equatable {
    /// Оставить оба, новому дать это имя.
    case rename(String)
    /// Поставить на место прежнего. Прежний уходит в Корзину, когда новый уже проверен.
    case replace
    case skip
    /// Слить папки: добавить недостающее, прежнее не трогать.
    case merge(DifferentFiles)
}

/// Что при слиянии папок делать с файлами, у которых имя одно, а содержимое разное.
public enum DifferentFiles: Sendable, Equatable, CaseIterable {
    case keepBoth, keepOld, replaceOld
}

/// Вопрос человеку. Всё нужное для ответа уже посчитано.
public struct Conflict: Sendable {
    public enum Kind: Sendable { case file, package, folder }
    public let job: JobKind
    public let source: URL
    public let existing: URL
    public let kind: Kind
    /// Есть только у папок и пакетов.
    public let difference: Difference?
    /// Сколько вопросов такого же вида осталось вместе с этим.
    public let left: Int
    /// Имя заняли, пока шло копирование.
    public let isLate: Bool
}

public struct ConflictAnswer: Sendable {
    public let choice: ConflictChoice
    public let isForAll: Bool
    public init(_ choice: ConflictChoice, isForAll: Bool = false) {
        self.choice = choice
        self.isForAll = isForAll
    }
}

public enum NameConflict {
    /// Файлы, имена которых в папке заняты. Копию рядом с оригиналом не считаем: она, как и в Finder, просто получает номер.
    public static func find(_ files: [URL], in folder: URL) -> [URL] {
        guard let target = try? FileOps.real(folder.path) else { return [] }
        return files.filter { file in
            guard FileOps.exists(target + "/" + file.lastPathComponent) else { return false }
            return !FileOps.isSame(file.deletingLastPathComponent().resolvingSymlinksInPath().path, target)
        }
    }

    public static func freeName(for file: URL, in folder: URL) -> String {
        FileOps.name(FileOps.freePath(in: folder.path, name: file.lastPathComponent, isFolder: FileOps.isFolder(file.path)))
    }

    /// Почему такое имя не подходит. Пусто, если подходит.
    public static func problem(with name: String, in folder: URL) -> String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Введите имя" }
        if !isPossible(name) { return "Имя не может содержать «/» и «:»" }
        return FileOps.exists(folder.path + "/" + name) ? "Это имя тоже занято" : nil
    }

    /// Имя – это только имя: увести файл в другую папку оно не может.
    static func isPossible(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255 && !name.contains { "/:\0".contains($0) }
    }

    /// Есть ли у диска Корзина. На сетевых дисках её обычно нет.
    public static func hasTrash(_ folder: URL) -> Bool {
        (try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: folder, create: false)) != nil
    }
}
