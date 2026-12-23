import Foundation
import Testing
@testable import CopyCore

/// Все проверки идут во временной папке и на временных образах дисков, чужие файлы не трогаются.
@Suite(.serialized)
final class CopyJobTests {
    let base: URL
    private var volumes: [URL] = []

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("kochur-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    deinit {
        volumes.forEach { try? Self.shell("/usr/bin/hdiutil", ["detach", $0.path, "-force"]) }
        try? FileManager.default.removeItem(at: base)
    }

    @discardableResult
    private static func shell(_ tool: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Отдельный диск нужного формата.
    private func volume(_ format: String = "APFS", megabytes: Int = 120) throws -> URL {
        let image = base.appendingPathComponent("\(UUID().uuidString).dmg")
        let mount = base.appendingPathComponent("disk-\(UUID().uuidString.prefix(6))")
        #expect(try Self.shell("/usr/bin/hdiutil", ["create", "-size", "\(megabytes)m", "-fs", format, "-volname", "T", image.path]) == 0)
        #expect(try Self.shell("/usr/bin/hdiutil", ["attach", image.path, "-nobrowse", "-mountpoint", mount.path]) == 0)
        volumes.append(mount)
        return mount
    }

    private func tree(megabytes: Int = 20) throws -> URL {
        let root = base.appendingPathComponent("Карта A001")
        let inner = root.appendingPathComponent("CLIPS/пустая")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        var big = Data(count: megabytes << 20 | 12_345)
        big.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        try big.write(to: root.appendingPathComponent("CLIPS/A001_C001.mov"))
        try Data().write(to: root.appendingPathComponent("пустой.txt"))
        try Data("скрытый".utf8).write(to: root.appendingPathComponent(".hidden"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("ссылка").path, withDestinationPath: "пустой.txt")
        let old = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.creationDate: old, .modificationDate: old], ofItemAtPath: root.appendingPathComponent("CLIPS/A001_C001.mov").path)
        try FileManager.default.setAttributes([.creationDate: old, .modificationDate: old], ofItemAtPath: root.path)
        return root
    }

    private func same(_ a: URL, _ b: URL) throws -> Bool { try Self.shell("/usr/bin/diff", ["-r", a.path, b.path]) == 0 }
    private func contents(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    @Test(arguments: ["APFS", "ExFAT"]) func copyToAnotherDisk(format: String) throws {
        let source = try tree(), disk = try volume(format)
        let job = CopyJob(kind: .copy, sources: [source], destination: disk)
        let report = job.run()
        #expect(report.outcome == .verified, "\(report.problems)")
        #expect(report.source.hash != nil && report.source.hash == report.copy?.hash)
        #expect(report.source.bytes == report.copy?.bytes && report.source.files == 4 && report.copy?.files == 4)
        #expect(report.source.folders == 2 && report.copy?.folders == 2)
        #expect(contents(disk) == ["Карта A001"])
        #expect(try same(source, disk.appendingPathComponent("Карта A001")))
        #expect(job.progress.bytesLeft == 0 && job.progress.filesLeft == 0)
        if format == "APFS" { #expect(report.copy?.modified == report.source.modified && report.copy?.created == report.source.created) }
    }

    @Test func copyOnSameDisk() throws {
        let source = try tree(), target = base.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let report = CopyJob(kind: .copy, sources: [source], destination: target).run()
        #expect(report.outcome == .verified && report.source.hash == report.copy?.hash && report.source.hash != nil)
        #expect(try same(source, target.appendingPathComponent("Карта A001")))
    }

    @Test func moveDeletesOnlyAfterVerification() throws {
        let source = try tree(), disk = try volume()
        let job = CopyJob(kind: .move, sources: [source], destination: disk)
        var existedBeforeCheck = false
        job.beforeVerify = { _ in existedBeforeCheck = FileManager.default.fileExists(atPath: source.appendingPathComponent("CLIPS/A001_C001.mov").path) }
        let report = job.run()
        #expect(report.outcome == .verified, "\(report.problems)")
        #expect(existedBeforeCheck)
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(report.source.files == 4 && report.source.modified != nil && report.source.hash == report.copy?.hash)
    }

    /// Портим копию перед проверкой: программа должна заметить и записать файл заново.
    @Test func corruptionIsRepaired() throws {
        let source = try tree(), disk = try volume()
        let job = CopyJob(kind: .move, sources: [source], destination: disk)
        var corrupted = false
        job.beforeVerify = { partials in
            let file = FileHandle(forWritingAtPath: partials[0] + "/CLIPS/A001_C001.mov")
            try? file?.seek(toOffset: 5_000_000)
            try? file?.write(contentsOf: Data("битые данные".utf8))
            try? file?.close()
            corrupted = file != nil
        }
        let report = job.run()
        #expect(corrupted && report.outcome == .verified && report.source.hash == report.copy?.hash)
    }

    /// Исходник пропал до повторной попытки: перемещение не должно ничего удалить.
    @Test func moveKeepsSourcesWhenSomethingFails() throws {
        let source = try tree(), disk = try volume()
        let clip = source.appendingPathComponent("CLIPS/A001_C001.mov")
        let job = CopyJob(kind: .move, sources: [source], destination: disk)
        job.beforeVerify = { partials in
            try? FileManager.default.removeItem(atPath: partials[0] + "/CLIPS/A001_C001.mov")
        }
        let report = job.run()
        #expect(report.outcome == .problems && !report.problems.isEmpty)
        #expect(FileManager.default.fileExists(atPath: clip.path))
        #expect(FileManager.default.fileExists(atPath: source.appendingPathComponent("пустой.txt").path))
    }

    private static let tag = "com.apple.metadata:_kMDItemUserTags"
    private func setTag(_ url: URL) { #expect(setxattr(url.path, Self.tag, "метка", 10, 0, 0) == 0) }
    private func hasTag(_ url: URL) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = getxattr(url.path, Self.tag, &buffer, 64, 0, 0)
        return count == 10 && Data(buffer.prefix(10)) == Data("метка".utf8)
    }

    /// Метки Finder есть у папки, у файла внутри и у отдельного файла.
    @Test(arguments: ["APFS", "ExFAT"], [JobKind.copy, .move]) func tagsAreKept(format: String, kind: JobKind) throws {
        let folder = try tree(), single = base.appendingPathComponent("клип.mov"), disk = try volume(format)
        try Data("клип".utf8).write(to: single)
        setTag(folder)
        setTag(folder.appendingPathComponent("CLIPS/A001_C001.mov"))
        setTag(single)
        let report = CopyJob(kind: kind, sources: [folder, single], destination: disk).run()
        #expect(report.outcome == .verified && report.problems.isEmpty, "\(report.problems)")
        #expect(hasTag(disk.appendingPathComponent("Карта A001")))
        #expect(hasTag(disk.appendingPathComponent("Карта A001/CLIPS/A001_C001.mov")))
        #expect(hasTag(disk.appendingPathComponent("клип.mov")))
        for source in [folder, single] { #expect(FileManager.default.fileExists(atPath: source.path) == (kind == .copy)) }
    }

    /// Метка не перенеслась у файла или у папки (папки обрабатываются в самом конце): ни один оригинал не удаляется.
    @Test(arguments: ["A001_C001.mov", "CLIPS"]) func moveKeepsSourcesWhenAttributesAreLost(name: String) throws {
        let source = try tree(), disk = try volume()
        let clip = source.appendingPathComponent("CLIPS/A001_C001.mov")
        setTag(clip)
        setTag(source.appendingPathComponent("CLIPS"))
        let copy = base.appendingPathComponent("эталон")
        try FileManager.default.copyItem(at: source, to: copy)
        let job = CopyJob(kind: .move, sources: [source], destination: disk)
        job.beforeAttributeCheck = { if $0.hasSuffix("/" + name) { removexattr($0, Self.tag, 0) } }
        let report = job.run()
        #expect(report.outcome == .problems && report.problems.count == 1, "\(report.problems)")
        #expect(report.problems.first?.contains(Self.tag) == true)
        #expect(try same(copy, source))
        #expect(hasTag(clip))
    }

    enum Break: CaseIterable { case writing, checking, sourceChanged }

    /// Повторная попытка оборвалась: недописанной копии не остаётся, оригинал на месте.
    @Test(arguments: Break.allCases) func brokenRetryLeavesNoPartialFile(reason: Break) throws {
        let source = try tree(), disk = try volume()
        let clip = source.appendingPathComponent("CLIPS/A001_C001.mov")
        let job = CopyJob(kind: .move, sources: [source], destination: disk)
        job.beforeVerify = { partials in
            let file = FileHandle(forWritingAtPath: partials[0] + "/CLIPS/A001_C001.mov")
            try? file?.write(contentsOf: Data("битые данные".utf8))
            try? file?.close()
        }
        var existed = false
        job.duringRetry = { target, isChecking in
            existed = existed || FileManager.default.fileExists(atPath: target)
            switch reason {
            case .writing: if !isChecking { throw CopyError("обрыв записи") }
            case .checking: if isChecking { throw CopyError("обрыв сверки") }
            case .sourceChanged: utimes(clip.path, nil)
            }
        }
        let report = job.run()
        #expect(existed)
        #expect(report.outcome == .problems && report.problems.count == 1, "\(report.problems)")
        #expect(contents(disk.appendingPathComponent("Карта A001/CLIPS")) == ["пустая"])
        #expect(FileManager.default.fileExists(atPath: clip.path))
        #expect(FileManager.default.fileExists(atPath: source.appendingPathComponent("пустой.txt").path))
    }

    /// Пока шло копирование, папку подменили ссылкой на чужую: чужие файлы не трогаем.
    @Test func swappedFolderIsNotFollowed() throws {
        let source = try tree(), disk = try volume(), other = base.appendingPathComponent("чужое")
        let inner = source.appendingPathComponent("CLIPS")
        let job = CopyJob(kind: .move, sources: [source], destination: disk)
        job.beforeVerify = { _ in
            // Чужая папка с точно такими же именами, размерами и датами.
            try? FileManager.default.moveItem(at: inner, to: other)
            try? FileManager.default.createSymbolicLink(at: inner, withDestinationURL: other)
        }
        let report = job.run()
        #expect(report.outcome == .verified || report.outcome == .problems)
        #expect(!report.problems.isEmpty)
        #expect(FileManager.default.fileExists(atPath: other.appendingPathComponent("A001_C001.mov").path))
    }

    /// Подменили папку внутри копии: проверка не уходит по ссылке и не принимает чужой файл.
    @Test func swappedCopyIsNotFollowed() throws {
        let source = try tree(), disk = try volume(), other = base.appendingPathComponent("чужое")
        let job = CopyJob(kind: .move, sources: [source], destination: disk)
        job.beforeVerify = { partials in
            let inner = URL(fileURLWithPath: partials[0] + "/CLIPS")
            try? FileManager.default.copyItem(at: inner, to: other)
            try? FileManager.default.removeItem(at: inner)
            try? FileManager.default.createSymbolicLink(at: inner, withDestinationURL: other)
        }
        let report = job.run()
        #expect(report.outcome == .problems)
        #expect(FileManager.default.fileExists(atPath: source.appendingPathComponent("CLIPS/A001_C001.mov").path))
        #expect(FileManager.default.fileExists(atPath: other.appendingPathComponent("A001_C001.mov").path))
    }

    @Test func moveOnSameDisk() throws {
        let source = try tree(), target = base.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let job = CopyJob(kind: .move, sources: [source], destination: target)
        let report = job.run()
        #expect(report.outcome == .verified && contents(target) == ["Карта A001"], "\(report.problems)")
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(report.source.hash != nil && report.source.hash == report.copy?.hash)
        // Ссылка в сумму не входит: файлов с данными три.
        #expect(report.source.combinedFiles == 3 && report.copy?.combinedFiles == 3)
        #expect(job.progress.verifyTotal == report.source.bytes * 2 && job.progress.verifyDone == job.progress.verifyTotal)
    }

    /// Отмена до переименования ничего не меняет, а после него возвращает всё на место.
    @Test(arguments: [true, false]) func cancelOnSameDiskChangesNothing(isBefore: Bool) throws {
        let source = try tree(), target = base.appendingPathComponent("target"), copy = base.appendingPathComponent("эталон")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: copy)
        let job = CopyJob(kind: .move, sources: [source], destination: target)
        if isBefore { job.beforeRename = { job.cancel() } } else { job.afterRename = { _ in job.cancel() } }
        #expect(job.run().outcome == .cancelled)
        #expect(contents(target).isEmpty)
        #expect(try same(copy, source))
    }

    /// Файл испортился или перестал читаться после переименования: это ошибка, но ничего не удаляется.
    @Test(arguments: [true, false]) func badHashOnSameDiskIsReported(isUnreadable: Bool) throws {
        let source = try tree(), target = base.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let clip = target.appendingPathComponent("Карта A001/CLIPS/A001_C001.mov")
        let job = CopyJob(kind: .move, sources: [source], destination: target)
        job.afterRename = { _ in
            if isUnreadable { chmod(clip.path, 0); return }
            let file = FileHandle(forWritingAtPath: clip.path)
            try? file?.write(contentsOf: Data("битые данные".utf8))
            try? file?.close()
        }
        let report = job.run()
        #expect(report.outcome == .problems && report.problems.count == 1, "\(report.problems)")
        #expect(report.source.hash != nil && report.source.hash != report.copy?.hash)
        #expect(FileManager.default.fileExists(atPath: clip.path))
        #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("Карта A001/пустой.txt").path))
    }

    /// Файл не читается ещё до переименования: папка остаётся на прежнем месте.
    @Test func unreadableSourceStaysOnSameDisk() throws {
        let source = try tree(), target = base.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        chmod(source.appendingPathComponent("CLIPS/A001_C001.mov").path, 0)
        let report = CopyJob(kind: .move, sources: [source], destination: target).run()
        #expect(report.outcome == .failed && !report.problems.isEmpty)
        #expect(contents(target).isEmpty && contents(source) == ["CLIPS", "пустой.txt", "ссылка"])
    }

    /// Одно задание сразу с двух дисков: часть копируется, часть переименовывается.
    @Test func moveFromTwoDisks() throws {
        let far = try tree(), disk = try volume(), near = disk.appendingPathComponent("рядом.mov"), target = disk.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data(count: 3_000_000).write(to: near)
        let job = CopyJob(kind: .move, sources: [near, far], destination: target)
        let report = job.run()
        #expect(report.outcome == .verified && report.source.hash != nil && report.source.hash == report.copy?.hash, "\(report.problems)")
        #expect(contents(target) == ["Карта A001", "рядом.mov"])
        #expect(!FileManager.default.fileExists(atPath: near.path) && !FileManager.default.fileExists(atPath: far.path))
        #expect(job.progress.verifyDone == job.progress.verifyTotal && job.progress.bytesLeft == 0 && job.progress.filesLeft == 0)
    }

    /// Отчёт прежней версии хранится в уведомлениях и должен читаться.
    @Test func oldReportIsReadable() throws {
        let json = """
            {"kind":"move","outcome":"renamed","source":{"name":"а","path":"/а","type":"","bytes":1,"files":1,"folders":0,"volume":""},
            "resultPaths":["/б"],"problems":[],"finished":0,"seconds":1}
            """
        let report = try JSONDecoder().decode(JobReport.self, from: Data(json.utf8))
        #expect(report.outcome == .renamed && report.source.hash == nil && report.source.combinedFiles == nil)
    }

    @Test func nothingIsOverwritten() throws {
        let source = base.appendingPathComponent("клип.mov"), disk = try volume()
        try Data("новый".utf8).write(to: source)
        try Data("старый".utf8).write(to: disk.appendingPathComponent("клип.mov"))
        let report = CopyJob(kind: .copy, sources: [source], destination: disk).run()
        #expect(report.outcome == .verified && contents(disk) == ["клип 2.mov", "клип.mov"])
        #expect(try String(contentsOf: disk.appendingPathComponent("клип.mov"), encoding: .utf8) == "старый")
    }

    @Test func pauseStopsAndResumeContinues() throws {
        let source = try tree(megabytes: 60), disk = try volume()
        let job = CopyJob(kind: .copy, sources: [source], destination: disk)
        job.pause()
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var report: JobReport?
        Thread.detachNewThread { report = job.run(); done.signal() }
        #expect(done.wait(timeout: .now() + 0.7) == .timedOut)
        #expect(job.progress.bytesDone == 0)
        job.resume()
        #expect(done.wait(timeout: .now() + 60) == .success)
        #expect(report?.outcome == .verified)
    }

    @Test func cancelLeavesNoTrash() throws {
        let source = try tree(), disk = try volume()
        let job = CopyJob(kind: .move, sources: [source], destination: disk)
        job.beforeVerify = { _ in job.cancel() }
        #expect(job.run().outcome == .cancelled)
        #expect(contents(disk).isEmpty)
        #expect(FileManager.default.fileExists(atPath: source.appendingPathComponent("CLIPS/A001_C001.mov").path))
    }

    @Test func notEnoughSpace() throws {
        let source = try tree(megabytes: 60), disk = try volume(megabytes: 30)
        let report = CopyJob(kind: .move, sources: [source], destination: disk).run()
        #expect(report.outcome == .failed && contents(disk).isEmpty)
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func folderIntoItself() throws {
        let source = try tree()
        let report = CopyJob(kind: .copy, sources: [source], destination: source.appendingPathComponent("CLIPS")).run()
        #expect(report.outcome == .failed)
    }
}
