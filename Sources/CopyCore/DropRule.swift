import Foundation

/// Решает, забирать ли у Finder перетащенные файлы. При любом сомнении ответ пустой, и файлы обрабатывает сам Finder.
public enum DropRule {
    public static func decide(files: [URL], folder: URL, option: Bool, command: Bool, control: Bool = false) -> JobKind? {
        // ⌥⌘ создаёт псевдоним, а не копию.
        if files.isEmpty || control || (option && command) { return nil }
        let target = folder.resolvingSymlinksInPath()
        guard let place = try? FileOps.info(target.path), place.st_mode & S_IFMT == S_IFDIR, access(target.path, W_OK) == 0 else { return nil }
        let parts = target.pathComponents
        if parts.contains(".Trash") || parts.contains(".Trashes") { return nil }
        // Программа, проект или архив выглядят как файл: бросок на них значит «открыть», а не «скопировать внутрь».
        if (try? target.resourceValues(forKeys: [.isPackageKey]))?.isPackage != false { return nil }

        var isSameDisk = true
        for file in files {
            guard file.isFileURL, let info = try? FileOps.info(file.path) else { return nil }
            let source = file.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(file.lastPathComponent).path
            if source.contains("/.Trash/") || source.contains("/.Trashes/") { return nil }
            if target.path == source || target.path.hasPrefix(source + "/") { return nil }
            // В той же папке человек просто раскладывает значки.
            if (source as NSString).deletingLastPathComponent == target.path { return nil }
            if info.st_dev != place.st_dev { isSameDisk = false }
        }
        if option { return .copy }
        if command { return .move }
        return isSameDisk ? .move : .copy
    }
}
