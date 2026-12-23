import AppKit
import CopyCore

/// Вопрос, когда в папке уже есть другой объект с таким именем. Enter всегда выбирает безопасный ответ, Esc отменяет.
@MainActor
final class ConflictQuestion: NSObject, NSTextFieldDelegate {
    private enum Answer { case merge, rename, replace, skip, cancel }

    let alert = NSAlert()
    private let folder: URL
    private var answers: [Answer] = []
    private let field = NSTextField(string: "")
    private let hint = NSTextField(labelWithString: "")
    private let rule = NSPopUpButton()

    /// Пустой ответ – отмена.
    static func ask(_ conflict: Conflict) -> ConflictAnswer? {
        NSApp.activate()
        let question = ConflictQuestion(conflict)
        let index = question.alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        let isForAll = question.alert.suppressionButton?.state == .on
        switch question.answers.indices.contains(index) ? question.answers[index] : .cancel {
        case .merge: return ConflictAnswer(.merge(DifferentFiles.allCases[max(0, question.rule.indexOfSelectedItem)]), isForAll: isForAll)
        case .rename: return ConflictAnswer(.rename(question.field.stringValue), isForAll: isForAll)
        case .replace: return ConflictAnswer(.replace, isForAll: isForAll)
        case .skip: return ConflictAnswer(.skip, isForAll: isForAll)
        case .cancel: return nil
        }
    }

    init(_ conflict: Conflict) {
        folder = conflict.existing.deletingLastPathComponent()
        super.init()
        let name = conflict.existing.lastPathComponent, isFolder = conflict.kind != .file, canMerge = conflict.kind == .folder
        let hasTrash = NameConflict.hasTrash(folder)
        alert.messageText = "«\(name)» уже есть в папке «\(FileManager.default.displayName(atPath: folder.path))»"
        var lines: [String] = []
        if let found = conflict.difference {
            lines = [
                "Содержимое сверено по хэш-суммам. Файлов:",
                "совпадает \(found.same), не хватает \(found.missing), отличается \(found.different), есть только в папке назначения \(found.extra).",
            ]
        } else {
            lines = ["Новый: \(Self.about(conflict.source))", "Прежний: \(Self.about(conflict.existing))"]
            if conflict.kind == .file && !conflict.isLate { lines.append("Содержимое у них разное.") }
        }
        if canMerge { lines += ["", "«Объединить» добавит недостающее. То, что есть только в папке назначения, не изменится."] }
        lines += ["", "«Заменить» \(isFolder ? "поставит новую папку вместо прежней целиком. Прежняя" : "поставит новый файл вместо прежнего. Прежний") "
            + (hasTrash ? "уйдёт в Корзину, когда новое будет проверено." : "останется рядом под другим именем: на этом диске нет Корзины.")]
        alert.informativeText = lines.joined(separator: "\n")

        if canMerge { add("Объединить", .merge) }
        add("Переименовать", .rename)
        add("Заменить", .replace)
        add("Пропустить", .skip)
        add("Отмена", .cancel).keyEquivalent = "\u{1b}"
        if conflict.left > 1 {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = isFolder ? "Для всех папок (ещё \(conflict.left - 1))" : "Для всех файлов (ещё \(conflict.left - 1))"
        }

        let width: CGFloat = 250
        let box = NSView(frame: NSRect(x: 0, y: 0, width: width, height: canMerge ? 92 : 42))
        field.stringValue = NameConflict.freeName(for: conflict.source.deletingLastPathComponent().appendingPathComponent(name), in: folder)
        field.delegate = self
        field.frame = NSRect(x: 0, y: 18, width: width, height: 24)
        field.setAccessibilityLabel("Новое имя")
        hint.frame = NSRect(x: 0, y: 0, width: width, height: 15)
        Self.small(hint, "Имя, если переименовать")
        box.addSubview(field)
        box.addSubview(hint)
        if canMerge {
            rule.addItems(withTitles: ["Сохранить оба", "Оставить прежние", hasTrash ? "Заменить, прежние в Корзину" : "Заменить, прежние рядом"])
            rule.frame = NSRect(x: -2, y: 68, width: width + 4, height: 25)
            rule.setAccessibilityLabel("Отличающиеся файлы при объединении")
            let label = NSTextField(labelWithString: "")
            label.frame = NSRect(x: 0, y: 51, width: width, height: 15)
            Self.small(label, "Отличающиеся файлы, если объединить")
            box.addSubview(rule)
            box.addSubview(label)
        } else {
            alert.window.initialFirstResponder = field
        }
        alert.accessoryView = box
    }

    @discardableResult
    private func add(_ title: String, _ answer: Answer) -> NSButton {
        answers.append(answer)
        return alert.addButton(withTitle: title)
    }

    private static func small(_ label: NSTextField, _ text: String) {
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.stringValue = text
    }

    func controlTextDidChange(_ notification: Notification) {
        let problem = NameConflict.problem(with: field.stringValue, in: folder)
        if let index = answers.firstIndex(where: { $0 == .rename }) { alert.buttons[index].isEnabled = problem == nil }
        hint.stringValue = problem ?? "Имя, если переименовать"
        hint.textColor = problem == nil ? .secondaryLabelColor : .systemRed
    }

    private static func isFolder(_ url: URL) -> Bool { (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }

    private static func about(_ url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return "\(isFolder(url) ? "папка, изменена" : Format.bytes(Int64(values?.fileSize ?? 0)) + ", изменён") \(SnapshotView.date(values?.contentModificationDate))"
    }
}
