import Foundation

/// Что делать с объектом, имя которого в папке уже занято.
public enum ConflictChoice: Sendable, Equatable {
    /// Оставить оба, новому дать это имя.
    case rename(String)
    /// Поставить на место прежнего. Прежний уходит в Корзину, когда новый уже проверен.
    case replace
    case skip
}

public enum NameConflict {
    /// Файлы, имена которых в папке заняты. Копию рядом с оригиналом не считаем: она, как и в Finder, просто получает номер.
    public static func find(_ files: [URL], in folder: URL) -> [URL] {
        guard let target = try? FileOps.real(folder.path) else { return [] }
        return files.filter { file in
            guard FileOps.exists(target + "/" + file.lastPathComponent) else { return false }
            return (try? FileOps.real(file.deletingLastPathComponent().path)) != target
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

    /// Спрашивает о каждом совпадении. `ask` возвращает ответ и галочку «Для всех»; пустой ответ отменяет всё.
    public static func resolve(_ taken: [URL], in folder: URL, ask: (URL, Int) -> (ConflictChoice, Bool)?) -> [URL: ConflictChoice]? {
        var answers: [URL: ConflictChoice] = [:]
        for (index, file) in taken.enumerated() {
            guard let (choice, isForAll) = ask(file, taken.count - index) else { return nil }
            answers[file] = choice
            guard isForAll else { continue }
            for other in taken[(index + 1)...] {
                if case .rename = choice { answers[other] = .rename(freeName(for: other, in: folder)) } else { answers[other] = choice }
            }
            break
        }
        return answers
    }
}
