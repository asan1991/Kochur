import CryptoKit
import Darwin
import Foundation
import UniformTypeIdentifiers

/// Работа с файлами напрямую через системные вызовы: так видно каждую ошибку и можно читать мимо кэша.
///
/// Во всех рабочих путях запрещены символические ссылки (O_NOFOLLOW_ANY). Если во время копирования папку
/// подменят ссылкой, система откажет, и чужие файлы не будут ни прочитаны, ни изменены, ни удалены.
enum FileOps {
    static let chunk = 8 << 20
    private static let page = 16384

    static func info(_ path: String) throws -> stat {
        var result = stat()
        guard lstat(path, &result) == 0 else { throw CopyError.posix(errno, "Не удалось прочитать «\(name(path))»") }
        return result
    }

    /// Настоящий путь без ссылок. Для нового имени разбирается его папка.
    static func real(_ path: String) throws -> String {
        guard let resolved = realpath(path, nil) else { throw CopyError.posix(errno, "Не удалось открыть «\(name(path))»") }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Открывает папку, в которой лежит объект, и отдаёт её вместе с именем: дальше работа идёт относительно неё.
    static func at<T>(_ path: String, _ body: (Int32, String) throws -> T) throws -> T {
        let folder = open((path as NSString).deletingLastPathComponent, O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard folder >= 0 else { throw CopyError.posix(errno, "Не удалось открыть папку с «\(name(path))»") }
        defer { close(folder) }
        return try body(folder, name(path))
    }

    /// Как `info`, но не проходит через подменённые папки.
    static func safeInfo(_ path: String) throws -> stat {
        try at(path) { folder, name in
            var result = stat()
            guard fstatat(folder, name, &result, AT_SYMLINK_NOFOLLOW) == 0 else { throw CopyError.posix(errno, "Не удалось прочитать «\(name)»") }
            return result
        }
    }

    static func makeFolder(_ path: String) throws {
        try at(path) { guard mkdirat($0, $1, 0o700) == 0 else { throw CopyError.posix(errno, "Не удалось создать папку") } }
    }

    /// Один и тот же объект на диске, каким бы путём к нему ни пришли.
    static func isSame(_ a: String, _ b: String) -> Bool {
        guard let a = try? info(a), let b = try? info(b) else { return false }
        return a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    /// Лежит ли `path` внутри `folder` или совпадает с ней.
    static func isInside(_ path: String, _ folder: String) -> Bool {
        var place = path
        while true {
            if isSame(place, folder) { return true }
            if place == "/" || place.isEmpty { return false }
            place = (place as NSString).deletingLastPathComponent
        }
    }

    static func linkTarget(_ path: String) throws -> [CChar] {
        try at(path) { folder, name in
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            guard readlinkat(folder, name, &buffer, Int(PATH_MAX)) >= 0 else { throw CopyError.posix(errno, "Не удалось прочитать ссылку") }
            return buffer
        }
    }

    static func copyLink(from source: String, to target: String) throws {
        let link = try linkTarget(source)
        try at(target) { guard symlinkat(link, $0, $1) == 0 else { throw CopyError.posix(errno, "Не удалось создать ссылку") } }
    }

    @discardableResult
    static func remove(_ path: String, isFolder: Bool = false) -> Bool {
        (try? at(path) { unlinkat($0, $1, isFolder ? AT_REMOVEDIR : 0) == 0 }) ?? false
    }

    static func isFolder(_ path: String) -> Bool { (try? info(path)).map { $0.st_mode & S_IFMT == S_IFDIR } ?? false }

    static func exists(_ path: String) -> Bool {
        var result = stat()
        return lstat(path, &result) == 0
    }

    static func name(_ path: String) -> String { (path as NSString).lastPathComponent }

    static func fileSystem(_ path: String) -> String {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return "" }
        return withUnsafeBytes(of: &fs.f_fstypename) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }

    /// Диски FAT и exFAT хранят дополнительные атрибуты в соседних файлах «._имя».
    static func usesSidecars(_ path: String) -> Bool { ["exfat", "msdos"].contains(fileSystem(path)) }

    // MARK: Данные

    private final class Pipe: @unchecked Sendable {
        let buffers: [UnsafeMutableRawPointer]
        var counts: [Int]
        var readError: Int32 = 0
        var stop = false
        var digest: SHA256.Digest?
        // Семафоры начинаются с нуля: система не даёт удалить семафор, если его счётчик меньше начального.
        let free = DispatchSemaphore(value: 0)
        let filled = DispatchSemaphore(value: 0)

        init(slots: Int) {
            buffers = (0..<slots).map { _ in .allocate(byteCount: FileOps.chunk, alignment: FileOps.page) }
            counts = Array(repeating: 0, count: slots)
            for _ in 0..<slots { free.signal() }
        }
        deinit { buffers.forEach { $0.deallocate() } }
    }

    private static func readFull(_ file: Int32, _ buffer: UnsafeMutableRawPointer) -> Int {
        var total = 0
        while total < chunk {
            let count = read(file, buffer + total, chunk - total)
            if count < 0 {
                if errno == EINTR { continue }
                return -1
            }
            if count == 0 { break }
            total += count
        }
        return total
    }

    private static func writeFull(_ file: Int32, _ buffer: UnsafeMutableRawPointer, _ size: Int) throws {
        var total = 0
        while total < size {
            let count = write(file, buffer + total, size - total)
            if count < 0 {
                if errno == EINTR { continue }
                throw CopyError.posix(errno, "Не удалось записать")
            }
            total += count
        }
    }

    /// Читает файл в отдельном потоке и считает SHA-256, а куски отдаёт `consume`. Чтение и запись идут одновременно.
    private static func stream(_ path: String, consume: (UnsafeMutableRawPointer, Int) throws -> Void) throws -> Data {
        let input = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard input >= 0 else { throw CopyError.posix(errno, "Не удалось открыть «\(name(path))»") }
        defer { close(input) }
        _ = fcntl(input, F_NOCACHE, 1)

        var size = stat()
        fstat(input, &size)
        let pipe = Pipe(slots: size.st_size > chunk ? 4 : 1)
        let slots = pipe.buffers.count

        func readAll() {
            var hasher = SHA256()
            var index = 0
            while true {
                pipe.free.wait()
                if pipe.stop { return }
                let count = readFull(input, pipe.buffers[index % slots])
                if count < 0 { pipe.readError = errno }
                if count > 0 { hasher.update(bufferPointer: UnsafeRawBufferPointer(start: pipe.buffers[index % slots], count: count)) }
                if count == 0 { pipe.digest = hasher.finalize() }
                pipe.counts[index % slots] = count
                pipe.filled.signal()
                if count <= 0 { return }
                index += 1
            }
        }

        let group = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: group, execute: DispatchWorkItem { readAll() })
        var index = 0
        do {
            while true {
                pipe.filled.wait()
                let count = pipe.counts[index % slots]
                if count == 0 { break }
                if count < 0 { throw CopyError.posix(pipe.readError, "Не удалось прочитать «\(name(path))»") }
                try consume(pipe.buffers[index % slots], count)
                pipe.free.signal()
                index += 1
            }
        } catch {
            pipe.stop = true
            pipe.free.signal()
            group.wait()
            throw error
        }
        group.wait()
        return Data(pipe.digest!)
    }

    /// Копирует содержимое и возвращает SHA-256 прочитанного.
    static func copyData(from source: String, to target: String, tick: (Int) throws -> Void) throws -> Data {
        let output = open(target, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw CopyError.posix(errno, "Не удалось создать «\(name(target))»") }
        defer { close(output) }
        _ = fcntl(output, F_NOCACHE, 1)
        var written = 0
        let digest = try stream(source) { buffer, count in
            try tick(0)
            try writeFull(output, buffer, count)
            written += count
            try tick(count)
        }
        if written >= 1 << 20, fsync(output) != 0 { throw CopyError.posix(errno, "Не удалось записать «\(name(target))»") }
        return digest
    }

    static func hash(_ path: String, tick: (Int) throws -> Void) throws -> Data {
        dropCache(path)
        return try stream(path) { _, count in try tick(count) }
    }

    /// Просит диск записать всё из собственного буфера.
    static func flushDrive(_ path: String) {
        let file = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard file >= 0 else { return }
        _ = fcntl(file, F_FULLFSYNC)
        close(file)
    }

    /// Выбрасывает файл из памяти, чтобы проверка читала его с диска, а не из кэша.
    private static func dropCache(_ path: String) {
        let file = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard file >= 0 else { return }
        defer { close(file) }
        var size = stat()
        guard fstat(file, &size) == 0, size.st_size > 0 else { return }
        let length = Int(size.st_size)
        guard let map = mmap(nil, length, PROT_READ, MAP_SHARED, file, 0), map != MAP_FAILED else { return }
        msync(map, length, MS_INVALIDATE)
        munmap(map, length)
    }

    // MARK: Свойства

    static func copyAttributes(from source: String, to target: String) {
        let flags = O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC
        let input = open(source, flags), output = open(target, flags)
        if input >= 0 && output >= 0 { fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_XATTR)) }
        if input >= 0 { close(input) }
        if output >= 0 { close(output) }
    }

    /// Эти атрибуты система ведёт сама: у копии они могут отличаться или отсутствовать.
    private static let systemAttributes: Set<String> = [
        "com.apple.provenance", "com.apple.quarantine", "com.apple.macl", "com.apple.lastuseddate#PS", "com.apple.rootless",
    ]

    /// Сравнивает дополнительные атрибуты (метки Finder и т. п.) и возвращает имена тех, что не перенеслись.
    static func missingAttributes(from source: String, to target: String) throws -> [String] {
        try attributeNames(source).filter { name in
            if systemAttributes.contains(name) { return false }
            guard let original = attribute(name, source) else { return true }
            if attribute(name, target) == original { return false }
            // Пустые сведения Finder система не хранит, терять там нечего.
            return !(name == "com.apple.FinderInfo" && original.allSatisfy { $0 == 0 })
        }
    }

    private static func attributeNames(_ path: String) throws -> [String] {
        while true {
            let size = listxattr(path, nil, 0, XATTR_NOFOLLOW | XATTR_NOFOLLOW_ANY)
            if size == 0 || (size < 0 && errno == ENOTSUP) { return [] }
            var buffer = [UInt8](repeating: 0, count: max(size, 1))
            let count = size < 0 ? -1 : buffer.withUnsafeMutableBytes {
                listxattr(path, $0.baseAddress!.assumingMemoryBound(to: CChar.self), size, XATTR_NOFOLLOW | XATTR_NOFOLLOW_ANY)
            }
            if count >= 0 { return buffer.prefix(count).split(separator: 0).map { String(decoding: $0, as: UTF8.self) } }
            // Список вырос между двумя вызовами: читаем заново.
            if size >= 0 && errno == ERANGE { continue }
            throw CopyError.posix(errno, "Не удалось прочитать атрибуты «\(name(path))»")
        }
    }

    private static func attribute(_ name: String, _ path: String) -> Data? {
        let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW | XATTR_NOFOLLOW_ANY)
        guard size >= 0 else { return nil }
        guard size > 0 else { return Data() }
        var data = Data(count: size)
        let count = data.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, size, 0, XATTR_NOFOLLOW | XATTR_NOFOLLOW_ANY) }
        return count == size ? data : nil
    }

    static func applyModeAndDates(_ info: stat, to target: String) {
        if info.st_mode & S_IFMT != S_IFLNK {
            _ = try? at(target) { fchmodat($0, $1, info.st_mode & 0o777, AT_SYMLINK_NOFOLLOW) }
        }
        if info.st_flags & UInt32(UF_HIDDEN) != 0 { setFlags(UInt32(UF_HIDDEN), target) }
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_CRTIME) | attrgroup_t(ATTR_CMN_MODTIME)
        var times = [info.st_birthtimespec, info.st_mtimespec]
        _ = try? at(target) { setattrlistat($0, $1, &list, &times, MemoryLayout<timespec>.stride * 2, UInt32(FSOPT_NOFOLLOW)) }
    }

    private static func setFlags(_ flags: UInt32, _ target: String) {
        var list = attrlist(), flags = flags
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_FLAGS)
        _ = try? at(target) { setattrlistat($0, $1, &list, &flags, 4, UInt32(FSOPT_NOFOLLOW)) }
    }

    /// Мгновенная копия на том же диске APFS. Возвращает false, если диск так не умеет.
    static func clone(from source: String, to target: String) -> Bool {
        guard clonefile(source, target, UInt32(CLONE_NOFOLLOW | CLONE_NOFOLLOW_ANY)) == 0 else { return false }
        if let copy = try? safeInfo(target), copy.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND) != 0 {
            setFlags(copy.st_flags & ~UInt32(UF_IMMUTABLE | UF_APPEND), target)
        }
        return true
    }

    /// Переименовывает и никогда не затирает существующий файл. Возвращает false, если имя занято.
    static func renameExclusive(_ source: String, _ target: String) throws -> Bool {
        if renamex_np(source, target, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)) == 0 { return true }
        if errno == EEXIST { return false }
        guard errno == ENOTSUP || errno == EINVAL else { throw CopyError.posix(errno, "Не удалось переименовать «\(name(source))»") }
        // Диски вроде exFAT не умеют переименовывать с запретом замены, поэтому сначала проверяем имя.
        if exists(target) { return false }
        guard try at(source, { from, old in try at(target) { to, new in renameat(from, old, to, new) } }) == 0 else { throw CopyError.posix(errno, "Не удалось переименовать «\(name(source))»") }
        return true
    }

    /// «Клип.mov», «Клип 2.mov», «Клип 3.mov»: первое свободное имя.
    static func freePath(in folder: String, name: String, isFolder: Bool) -> String {
        let base = folder as NSString
        let full = base.appendingPathComponent(name)
        if !exists(full) { return full }
        // У программ и других пакетов номер ставится перед расширением: «Программа 2.app».
        var ext = (name as NSString).pathExtension
        if isFolder && UTType(filenameExtension: ext, conformingTo: .directory)?.conforms(to: .package) != true { ext = "" }
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var number = 2
        while true {
            let path = base.appendingPathComponent(ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)")
            if !exists(path) { return path }
            number += 1
        }
    }
}
