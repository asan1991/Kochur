import CopyCore
import Foundation

extension JobReport {
    var isGood: Bool { outcome == .verified || outcome == .renamed }
    /// Снимок нужен и тогда, когда суммы посчитаны, но не совпали.
    var canSnapshot: Bool { copy != nil && (isGood || hashesMatch == false) }
    /// Пусто, если какой-то из сумм нет.
    var hashesMatch: Bool? {
        guard let before = source.hash, let after = copy?.hash else { return nil }
        return before == after
    }

    var headline: String {
        if isAllSame == true { return "Уже есть, совпадает" }
        switch outcome {
        case .verified, .renamed: return kind == .move ? "Перемещение завершено" : "Копирование завершено"
        case .problems: return kind == .move ? "Перемещено с ошибками" : "Скопировано не всё"
        case .failed: return kind == .move ? "Переместить не удалось" : "Скопировать не удалось"
        case .cancelled: return "Отменено"
        }
    }

    var details: String {
        let what = "\(source.name): \(Format.files(source.files)), \(Format.bytes(source.bytes))."
        if isAllSame == true {
            return what + (kind == .move ? " Точно такое же уже лежало в папке, копировать было нечего. Оригиналы, которые совпали, убраны." : " Точно такое же уже лежит в папке, копировать нечего.")
        }
        switch outcome {
        case .verified:
            // У папки без файлов и у ссылки сверять нечего.
            return what + (hashesMatch == true ? " Все хэш-суммы совпали." : "")
        case .renamed: return what + " Файлы остались на том же диске, хэш-суммы не считались."
        case .problems:
            return what + " Ошибок: \(problems.count)." + (kind == .move ? " Проверьте список: что-то могло остаться на прежнем месте." : "")
        case .failed: return "\(problems.first ?? "Неизвестная ошибка"). Исходные файлы на месте."
        case .cancelled: return notices?.last ?? what
        }
    }
}
