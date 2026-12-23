import Darwin
import Foundation

/// Один файл, папка или ссылка из задания.
final class Entry {
    enum Kind { case folder, file, link }
    let relative: String
    let kind: Kind
    let info: stat
    /// Путь внутри копии. Отличается от `relative`, если на диске назначения два имени слились в одно (А.txt и а.txt).
    var copyRelative: String
    var sourceHash: Data?
    var copyHash: Data?
    var isCopied = false
    /// Каким был такой же файл в папке назначения, когда его сверяли.
    var twin: Fingerprint?
    init(_ relative: String, _ kind: Kind, _ info: stat) {
        self.relative = relative
        self.kind = kind
        self.info = info
        copyRelative = relative
    }
    var size: Int64 { kind == .file ? Int64(info.st_size) : 0 }
    var name: String { FileOps.name(relative) }

    /// Путь внутри папки `folder`. Сравниваются байты: буква, склеенная с «/», не должна сбить разбор.
    func path(inside folder: Entry) -> String? {
        if folder.relative.isEmpty { return relative }
        if relative.utf8.elementsEqual(folder.relative.utf8) { return "" }
        let prefix = folder.relative + "/"
        return relative.utf8.starts(with: prefix.utf8) ? String(decoding: relative.utf8.dropFirst(prefix.utf8.count), as: UTF8.self) : nil
    }
}

/// По этим числам видно, что объект тот же самый и с момента сравнения не менялся.
struct Fingerprint: Equatable {
    let device: dev_t, inode: ino_t, size: off_t
    let modified: Int, modifiedNano: Int, changed: Int, changedNano: Int
    init(_ info: stat) {
        (device, inode, size) = (info.st_dev, info.st_ino, info.st_size)
        (modified, modifiedNano) = (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
        (changed, changedNano) = (info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec)
    }
}

/// Чем отличаются источник и объект с тем же именем в папке назначения.
public struct Difference: Sendable, Equatable {
    /// Файлов: совпадает, не хватает в назначении, отличается, есть только в назначении.
    public var same = 0, missing = 0, different = 0, extra = 0
    /// Не хватает только пустых папок.
    var missingFolders = 0
    public init() {}
    var isIdentical: Bool { missing == 0 && different == 0 && extra == 0 && missingFolders == 0 }
}

/// Сравнивает источник с тем, что уже лежит в папке назначения. Только читает, ничего не меняет.
///
/// Имена ищет сам диск, поэтому регистр букв и разные записи «й» учитываются так, как их понимает он.
/// По символическим ссылкам не ходит. Всё, что прочитать не удалось, считается другим: такое никогда не заменяется и не удаляется.
final class Comparison {
    enum State {
        case same, missing, different
        /// Файл против папки, второе имя для того же места или нечитаемое: заменять нельзя, только сохранить рядом.
        case clash
    }

    final class Item {
        /// Какие записи источника сюда входят: файл или папка со всем содержимым.
        let range: Range<Int>
        let target: String
        var state: State
        var old: Fingerprint?
        /// Источник и назначение – один и тот же объект на диске.
        var isSelf = false
        var pairs: [(Entry, String)] = []
        init(_ range: Range<Int>, _ target: String, _ state: State) {
            self.range = range
            self.target = target
            self.state = state
        }
    }

    let source: String
    let entries: [Entry]
    private(set) var items: [Item] = []
    private(set) var difference = Difference()
    /// Можно ли сливать: обе стороны – обычные папки.
    private(set) var isMergeable = false

    /// Первый проход: имена, типы и размеры.
    init(source: String, entries: [Entry], target: String) {
        self.source = source
        self.entries = entries
        guard !entries.isEmpty else { return }
        walk(0, target, isTaken: false)
        isMergeable = !(items.first?.range.lowerBound == 0)
    }

    var bytesToHash: Int64 { items.lazy.filter { $0.state == .same }.reduce(0) { $0 + $1.pairs.reduce(0) { $0 + $1.0.size * 2 } } }

    static func isService(_ name: String) -> Bool { name == ".DS_Store" || name.hasPrefix("._") }

    private func end(of index: Int) -> Int {
        let entry = entries[index]
        guard entry.kind == .folder else { return index + 1 }
        if entry.relative.isEmpty { return entries.count }
        var next = index + 1
        while next < entries.count && entries[next].path(inside: entry) != nil { next += 1 }
        return next
    }

    private func path(_ entry: Entry) -> String { entry.relative.isEmpty ? source : source + "/" + entry.relative }

    private static func isPackage(_ path: String) -> Bool {
        (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isPackageKey]))?.isPackage != false
    }

    @discardableResult
    private func add(_ index: Int, _ target: String, _ state: State, _ info: stat? = nil) -> Item {
        let item = Item(index..<end(of: index), target, state)
        item.old = info.map(Fingerprint.init)
        items.append(item)
        return item
    }

    /// Возвращает номер следующей записи. `isTaken`: с этим объектом назначения уже сравнили соседа (А.txt и а.txt).
    @discardableResult
    private func walk(_ index: Int, _ target: String, isTaken: Bool) -> Int {
        let entry = entries[index], next = end(of: index)
        guard FileOps.exists(target) else {
            add(index, target, .missing)
            return next
        }
        guard !isTaken, let info = try? FileOps.safeInfo(target) else {
            add(index, target, .clash)
            return next
        }
        let isSelf = info.st_dev == entry.info.st_dev && info.st_ino == entry.info.st_ino
        switch (entry.kind, info.st_mode & S_IFMT) {
        case (.file, S_IFREG), (.link, S_IFLNK):
            let item = add(index, target, .same, info)
            item.isSelf = isSelf
            if !isSelf && !matches(entry, target, info, &item.pairs) { item.state = .different }
        case (.folder, S_IFDIR):
            if isSelf || Self.isPackage(path(entry)) || Self.isPackage(target) {
                let item = add(index, target, .same, info)
                item.isSelf = isSelf
                if !isSelf && !matchesWhole(index..<next, target, &item.pairs) { item.state = .different }
                return next
            }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: target) else {
                add(index, target, .clash)
                return next
            }
            var child = index + 1
            // Имена сверяются по байтам: для Swift разные записи «й» – одна строка.
            let exact = Set(names.map { Data($0.utf8) }), folded = Dictionary(grouping: names, by: Self.fold)
            var found: Set<Data> = []
            while child < next {
                if Self.isService(entries[child].name) {
                    child = end(of: child)
                    continue
                }
                let place = target + "/" + entries[child].name
                let own = Data(entries[child].name.utf8)
                let real = exact.contains(own) ? own : folded[Self.fold(entries[child].name)]?.first.map { Data($0.utf8) }
                let isTaken = real.map { FileOps.exists(place) && !found.insert($0).inserted } ?? false
                child = walk(child, place, isTaken: isTaken)
            }
            for name in names where !Self.isService(name) {
                guard !found.contains(Data(name.utf8)) else { continue }
                difference.extra += Self.count(target + "/" + name)
            }
        default: add(index, target, .clash)
        }
        return next
    }

    private static func fold(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil)
    }

    private static func count(_ path: String) -> Int {
        guard FileOps.isFolder(path) else { return 1 }
        // Пустая папка тоже отличие.
        return max(1, ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).filter { !isService($0) }.reduce(0) { $0 + count(path + "/" + $1) })
    }

    private func matches(_ entry: Entry, _ target: String, _ info: stat, _ pairs: inout [(Entry, String)]) -> Bool {
        if entry.kind == .link {
            guard let a = try? FileOps.linkTarget(path(entry)), let b = try? FileOps.linkTarget(target) else { return false }
            entry.twin = Fingerprint(info)
            return a == b
        }
        guard entry.info.st_size == info.st_size else { return false }
        pairs.append((entry, target))
        return true
    }

    /// Программы, проекты и медиатеки сравниваются целиком: слить их содержимое значило бы испортить.
    private func matchesWhole(_ range: Range<Int>, _ target: String, _ pairs: inout [(Entry, String)]) -> Bool {
        let root = entries[range.lowerBound]
        var seen = 0
        for entry in entries[range] where !Self.isService(entry.name) || entry === root {
            let place = entry === root ? target : target + "/" + (entry.path(inside: root) ?? "")
            guard let info = try? FileOps.safeInfo(place) else { return false }
            seen += 1
            switch (entry.kind, info.st_mode & S_IFMT) {
            case (.folder, S_IFDIR): continue
            case (.file, S_IFREG), (.link, S_IFLNK): if !matches(entry, place, info, &pairs) { return false }
            default: return false
            }
        }
        return seen == Self.countAll(target)
    }

    private static func countAll(_ path: String) -> Int {
        guard FileOps.isFolder(path) else { return 1 }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return -1 }
        return names.filter { !isService($0) }.reduce(1) { $0 + countAll(path + "/" + $1) }
    }

    /// Второй проход: SHA-256 там, где размеры равны.
    func hash(tick: (Int) throws -> Void) throws {
        for item in items {
            for (entry, target) in item.pairs where item.state == .same {
                do {
                    let before = Fingerprint(try FileOps.safeInfo(target)), mine = Fingerprint(try FileOps.safeInfo(path(entry)))
                    let a = try FileOps.hash(path(entry), tick: tick), b = try FileOps.hash(target, tick: tick)
                    guard try Fingerprint(FileOps.safeInfo(target)) == before, try Fingerprint(FileOps.safeInfo(path(entry))) == mine,
                          mine == Fingerprint(entry.info) else {
                        item.state = .clash
                        break
                    }
                    (entry.sourceHash, entry.copyHash, entry.twin) = (a, b, before)
                    if a != b { item.state = .different }
                } catch {
                    if error is Cancelled { throw error }
                    item.state = .clash
                }
            }
            if item.state != .same { for (entry, _) in item.pairs { (entry.sourceHash, entry.copyHash) = (nil, nil) } }
        }
        for item in items {
            let part = entries[item.range], files = part.lazy.filter { $0.kind != .folder }.count
            switch item.state {
            case .same: difference.same += files
            case .missing: files == 0 ? (difference.missingFolders += 1) : (difference.missing += files)
            case .different, .clash: difference.different += max(1, isUnit(item) ? 1 : files)
            }
        }
    }

    private func isUnit(_ item: Item) -> Bool { entries[item.range.lowerBound].kind == .folder }
}
