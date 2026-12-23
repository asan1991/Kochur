import AppKit
import CopyCore

/// Вопрос, когда в папке уже есть такое имя: заменить, переименовать или пропустить.
@MainActor
final class ConflictQuestion: NSObject, NSTextFieldDelegate {
    let alert = NSAlert()
    private let folder: URL
    private let field = NSTextField(string: "")
    private let hint = NSTextField(labelWithString: "")

    /// Пустой ответ – отмена. `left` – сколько совпадений осталось вместе с этим.
    static func ask(_ kind: JobKind, _ file: URL, _ folder: URL, left: Int, name: String? = nil) -> (ConflictChoice, Bool)? {
        NSApp.activate()
        let question = ConflictQuestion(kind, file, folder, left: left, name: name ?? file.lastPathComponent)
        let isForAll = { question.alert.suppressionButton?.state == .on }
        switch question.alert.runModal() {
        case .alertFirstButtonReturn: return (.rename(question.field.stringValue), isForAll())
        case .alertSecondButtonReturn: return (.replace, isForAll())
        case .alertThirdButtonReturn: return (.skip, isForAll())
        default: return nil
        }
    }

    init(_ kind: JobKind, _ file: URL, _ folder: URL, left: Int, name: String) {
        self.folder = folder
        super.init()
        let old = folder.appendingPathComponent(name)
        let isFolder = Self.isFolder(old)
        let word = kind == .move ? "Переместить" : "Копировать"
        alert.messageText = "«\(name)» уже есть в папке «\(FileManager.default.displayName(atPath: folder.path))»"
        alert.informativeText = """
            Новый: \(Self.about(file))
            Прежний: \(Self.about(old))

            Если выбрать «\(word) с заменой», \(isFolder ? "прежняя папка заменится целиком. Она" : "прежний файл") \(NameConflict.hasTrash(folder)
                ? "уйдёт в Корзину, когда новое будет проверено." : "останется рядом под другим именем: на этом диске нет Корзины.")
            """
        alert.addButton(withTitle: "Переименовать")
        alert.addButton(withTitle: "\(word) с заменой")
        alert.addButton(withTitle: "Пропустить")
        alert.addButton(withTitle: "Отмена").keyEquivalent = "\u{1b}"
        if left > 1 {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Для всех (ещё \(left - 1))"
        }
        field.stringValue = NameConflict.freeName(for: file.deletingLastPathComponent().appendingPathComponent(name), in: folder)
        field.delegate = self
        field.frame = NSRect(x: 0, y: 18, width: 230, height: 24)
        field.setAccessibilityLabel("Новое имя")
        hint.frame = NSRect(x: 0, y: 0, width: 230, height: 15)
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.stringValue = "Имя, если переименовать"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 230, height: 42))
        box.addSubview(field)
        box.addSubview(hint)
        alert.accessoryView = box
        alert.window.initialFirstResponder = field
    }

    func controlTextDidChange(_ notification: Notification) {
        let problem = NameConflict.problem(with: field.stringValue, in: folder)
        alert.buttons[0].isEnabled = problem == nil
        hint.stringValue = problem ?? "Имя, если переименовать"
        hint.textColor = problem == nil ? .secondaryLabelColor : .systemRed
    }

    private static func isFolder(_ url: URL) -> Bool { (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }

    private static func about(_ url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return "\(isFolder(url) ? "папка" : Format.bytes(Int64(values?.fileSize ?? 0))), изменён \(SnapshotView.date(values?.contentModificationDate))"
            .replacingOccurrences(of: "папка, изменён", with: "папка, изменена")
    }
}
