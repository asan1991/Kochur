import Foundation
import Testing
@testable import CopyCore

/// Сравнение и слияние папок. Главное правило всех проверок: ни один прежний файл и ни один оригинал не пропадает.
@Suite(.serialized)
final class MergeTests {
    let base: URL
    private var volumes: [URL] = []
    private var questions: [Conflict] = []

    init() throws {
        // Настоящий путь: /var – это ссылка на /private/var.
        base = URL(fileURLWithPath: try FileOps.real(FileManager.default.temporaryDirectory.path)).appendingPathComponent("kochur-merge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("bin"), withIntermediateDirectories: true)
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

    private func volume(_ format: String, megabytes: Int = 40) throws -> URL {
        let image = base.appendingPathComponent("\(UUID().uuidString).dmg"), mount = base.appendingPathComponent("disk-\(UUID().uuidString.prefix(6))")
        #expect(try Self.shell("/usr/bin/hdiutil", ["create", "-size", "\(megabytes)m", "-fs", format, "-volname", "T", image.path]) == 0)
        #expect(try Self.shell("/usr/bin/hdiutil", ["attach", image.path, "-nobrowse", "-mountpoint", mount.path]) == 0)
        volumes.append(mount)
        return mount
    }

    enum Place: CaseIterable { case same, apfs, exfat }
    private func destination(_ place: Place, megabytes: Int = 40) throws -> URL {
        let root = place == .same ? base : try volume(place == .apfs ? "APFS" : "ExFAT", megabytes: megabytes)
        let folder = root.appendingPathComponent("куда")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Создаёт файлы; имя с «/» на конце – пустая папка.
    @discardableResult
    private func make(_ folder: URL, _ files: [String: String]) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, text) in files {
            let url = URL(fileURLWithPath: folder.path + "/" + name)
            let parent = name.hasSuffix("/") ? url : url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            if !name.hasSuffix("/") { try Data(text.utf8).write(to: url) }
        }
        return folder
    }

    /// Всё, что лежит в папке: путь и содержимое. Соседние «._» на exFAT не считаются.
    private func files(_ folder: URL) -> [String: String] {
        var result: [String: String] = [:]
        for name in FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String] ?? [] {
            let path = folder.path + "/" + name
            guard let info = try? FileOps.info(path), info.st_mode & S_IFMT != S_IFDIR, !FileOps.name(name).hasPrefix("._") else { continue }
            result[name] = info.st_mode & S_IFMT == S_IFLNK ? "→" : (try? String(contentsOfFile: path, encoding: .utf8)) ?? "?"
        }
        return result
    }

    private func job(_ kind: JobKind, _ sources: [URL], _ to: URL, _ answer: ConflictChoice?) -> CopyJob {
        let job = CopyJob(kind: kind, sources: sources, destination: to)
        job.hasTrash = { _ in true }
        let bin = base.appendingPathComponent("bin")
        // Настоящая Корзина не трогается. Имя прежнего файла сохраняется, а папки разделяются.
        job.trash = { file in
            let box = bin.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: file, to: box.appendingPathComponent(file.lastPathComponent))
            try FileManager.default.removeItem(at: file)
        }
        job.onConflict = { [weak self] in
            self?.questions.append($0)
            return answer.map { ConflictAnswer($0) }
        }
        return job
    }

    private var trashed: [String] { files(base.appendingPathComponent("bin")).values.sorted() }

    // MARK: Одинаковое

    @Test(arguments: Place.allCases, [JobKind.copy, .move]) func identicalFileIsNotCopied(place: Place, kind: JobKind) throws {
        let to = try make(try destination(place), ["a.txt": "одно"]), from = try make(base.appendingPathComponent("from"), ["a.txt": "одно"])
        let before = try FileOps.info(to.path + "/a.txt")
        let job = job(kind, [from.appendingPathComponent("a.txt")], to, nil)
        let report = job.run()
        #expect(report.outcome == .verified && report.isAllSame == true && questions.isEmpty, "\(report.problems)")
        #expect(job.progress.sameSources == [0] && report.source.hash != nil && report.source.hash == report.copy?.hash)
        #expect(files(to) == ["a.txt": "одно"] && files(from) == (kind == .move ? [:] : ["a.txt": "одно"]))
        #expect(try Fingerprint(FileOps.info(to.path + "/a.txt")) == Fingerprint(before))
    }

    @Test func sameSizeButDifferentContentsAsks() throws {
        let to = try make(try destination(.same), ["a.txt": "1234"]), from = try make(base.appendingPathComponent("from"), ["a.txt": "1235"])
        #expect(job(.move, [from.appendingPathComponent("a.txt")], to, nil).run().outcome == .cancelled)
        #expect(questions.count == 1 && questions[0].kind == .file && !questions[0].isLate)
        #expect(files(to) == ["a.txt": "1234"] && files(from) == ["a.txt": "1235"])
    }

    @Test(arguments: [JobKind.copy, .move]) func identicalFolderIsNotCopied(kind: JobKind) throws {
        let to = try destination(.same)
        let source = try make(base.appendingPathComponent("Папка"), ["a": "1", "б/в": "2", "пусто/": "", ".DS_Store": "x"])
        try make(to.appendingPathComponent("Папка"), ["a": "1", "б/в": "2", "пусто/": "", "б/.DS_Store": "другой"])
        for folder in [source, to.appendingPathComponent("Папка")] {
            try FileManager.default.createSymbolicLink(atPath: folder.path + "/ссылка", withDestinationPath: "a")
        }
        let report = job(kind, [source], to, nil).run()
        #expect(report.outcome == .verified && report.isAllSame == true && questions.isEmpty, "\(report.notices ?? [])")
        #expect(files(to) == ["Папка/a": "1", "Папка/б/в": "2", "Папка/б/.DS_Store": "другой", "Папка/ссылка": "→"])
        #expect(FileOps.exists(source.path) == (kind == .copy))
    }

    @Test func linksAreComparedByAddress() throws {
        let to = try destination(.same), source = try make(base.appendingPathComponent("П"), ["a": "1"])
        try make(to.appendingPathComponent("П"), ["a": "1"])
        try FileManager.default.createSymbolicLink(atPath: source.path + "/л", withDestinationPath: "a")
        try FileManager.default.createSymbolicLink(atPath: to.path + "/П/л", withDestinationPath: "б")
        _ = job(.copy, [source], to, nil).run()
        #expect(questions.first?.difference?.different == 1 && questions.first?.difference?.same == 1)
    }

    @Test func summaryCountsFiles() throws {
        let to = try destination(.same)
        let source = try make(base.appendingPathComponent("П"), ["same1": "1", "in/same2": "2", "diff": "new", "miss": "3", "newdir/a": "4", "newdir/b": "5"])
        try make(to.appendingPathComponent("П"), ["same1": "1", "in/same2": "2", "diff": "old", "extra": "6", "in/extra2": "7", "in/extra/x": "8"])
        #expect(job(.copy, [source], to, nil).run().outcome == .cancelled)
        let found = try #require(questions.first?.difference)
        #expect(found.same == 2 && found.missing == 3 && found.different == 1 && found.extra == 3 && questions[0].kind == .folder)
        #expect(files(to).count == 6)
    }

    // MARK: Слияние

    @Test(arguments: Place.allCases, [JobKind.copy, .move]) func mergeAddsOnlyMissing(place: Place, kind: JobKind) throws {
        for rule in DifferentFiles.allCases {
            let to = try make(try destination(place), [:]).appendingPathComponent("\(rule)")
            let source = try make(base.appendingPathComponent("from-\(rule)/П"), [
                "same": "1", "in/same": "2", "diff.txt": "new", "miss": "3", "in/miss": "4", "newdir/deep/a": "5", "empty/": "", "zero": "", "zero2": "",
            ])
            try make(to.appendingPathComponent("П"), ["same": "1", "in/same": "2", "diff.txt": "old", "extra": "6", "in/extra": "7", "zero": "", "zero2": ""])
            let report = job(kind, [source], to, .merge(rule)).run()
            #expect(report.outcome == .verified && report.problems.isEmpty, "\(report.problems)")
            var expected = [
                "same": "1", "in/same": "2", "extra": "6", "in/extra": "7", "miss": "3", "in/miss": "4", "newdir/deep/a": "5", "zero": "", "zero2": "",
            ]
            switch rule {
            case .keepBoth: (expected["diff.txt"], expected["diff 2.txt"]) = ("old", "new")
            case .keepOld: expected["diff.txt"] = "old"
            case .replaceOld: expected["diff.txt"] = "new"
            }
            #expect(files(to.appendingPathComponent("П")) == expected)
            #expect(FileOps.isFolder(to.path + "/П/empty"))
            #expect(try FileManager.default.contentsOfDirectory(atPath: to.path) == ["П"])
            #expect(trashed == (rule == .replaceOld ? ["old"] : []))
            if kind == .copy {
                #expect(files(source).count == 8)
            } else if rule == .keepOld {
                #expect(files(source) == ["diff.txt": "new"] && report.notices?.isEmpty == false)
            } else {
                #expect(!FileOps.exists(source.path), "\(report.notices ?? [])")
            }
        }
    }

    @Test func mergeWithNothingNew() throws {
        let to = try destination(.same), source = try make(base.appendingPathComponent("П"), ["a": "1"])
        try make(to.appendingPathComponent("П"), ["a": "1", "b": "2"])
        #expect(job(.move, [source], to, .merge(.keepBoth)).run().outcome == .verified)
        #expect(questions.count == 1 && files(to) == ["П/a": "1", "П/b": "2"] && !FileOps.exists(source.path))
    }

    @Test(arguments: [JobKind.copy, .move]) func folderIsReplacedOrRenamed(kind: JobKind) throws {
        let to = try destination(.same)
        for (answer, expected) in [(ConflictChoice.replace, ["П/a": "new"]), (.rename("Р"), ["П/a": "old", "П/b": "2", "Р/a": "new"])] {
            try? FileManager.default.removeItem(at: to)
            let source = try make(base.appendingPathComponent("П"), ["a": "new"])
            try make(to.appendingPathComponent("П"), ["a": "old", "b": "2"])
            #expect(job(kind, [source], to, answer).run().outcome == .verified)
            #expect(files(to) == expected)
        }
        #expect(trashed == ["2", "old"])
    }

    // MARK: Разные виды объектов

    @Test(arguments: [JobKind.copy, .move], [ConflictChoice.merge(.replaceOld), .replace]) func fileAgainstFolderKeepsBoth(kind: JobKind, answer: ConflictChoice) throws {
        let to = try destination(.same)
        let source = try make(base.appendingPathComponent("П"), ["x": "file", "y/a": "1"])
        try make(to.appendingPathComponent("П"), ["x/inside": "old", "y": "old file"])
        #expect(job(kind, [source], to, .merge(.replaceOld)).run().outcome == .verified)
        #expect(files(to) == ["П/x/inside": "old", "П/x 2": "file", "П/y": "old file", "П/y 2/a": "1"] && trashed.isEmpty)
        // То же самое на верхнем уровне: вопроса нет, прежнее не трогается.
        questions = []
        let top = try make(base.appendingPathComponent("top"), ["П": "просто файл"]).appendingPathComponent("П")
        #expect(job(kind, [top], to, answer).run().outcome == .verified)
        #expect(questions.isEmpty && files(to)["П 2"] == "просто файл" && files(to)["П/y"] == "old file" && trashed.isEmpty)
    }

    /// Папка в назначении – символическая ссылка: через неё ничего не пишется.
    @Test(arguments: [JobKind.copy, .move]) func linkedFolderIsNotEntered(kind: JobKind) throws {
        let to = try destination(.same), outside = try make(base.appendingPathComponent("чужое"), ["a": "чужой"])
        let source = try make(base.appendingPathComponent("П"), ["in/a": "1", "in/b": "2", "c": "3"])
        try make(to.appendingPathComponent("П"), ["c": "3"])
        try FileManager.default.createSymbolicLink(atPath: to.path + "/П/in", withDestinationPath: outside.path)
        #expect(job(kind, [source], to, .merge(.replaceOld)).run().outcome == .verified)
        #expect(files(outside) == ["a": "чужой"])
        #expect(files(to) == ["П/in": "→", "П/in 2/a": "1", "П/in 2/b": "2", "П/c": "3"] && trashed.isEmpty)
    }

    @Test func packagesAreNeverMerged() throws {
        let to = try destination(.same)
        let source = try make(base.appendingPathComponent("П"), ["Same.app/Contents/x": "1", "Diff.app/Contents/x": "new", "Diff.app/Contents/y": "2"])
        try make(to.appendingPathComponent("П"), ["Same.app/Contents/x": "1", "Diff.app/Contents/x": "old", "Diff.app/Contents/z": "3"])
        #expect(job(.move, [source], to, .merge(.keepBoth)).run().outcome == .verified)
        #expect(questions[0].difference?.same == 1 && questions[0].difference?.different == 1)
        #expect(files(to) == [
            "П/Same.app/Contents/x": "1", "П/Diff.app/Contents/x": "old", "П/Diff.app/Contents/z": "3",
            "П/Diff 2.app/Contents/x": "new", "П/Diff 2.app/Contents/y": "2",
        ])
        #expect(!FileOps.exists(source.path))
        // Пакет, который бросили сам по себе: слияния среди ответов нет, а если оно всё же пришло, сохраняются оба.
        questions = []
        let app = try make(base.appendingPathComponent("Diff.app"), ["Contents/x": "ещё"])
        #expect(job(.copy, [app], to.appendingPathComponent("П"), .merge(.replaceOld)).run().outcome == .verified)
        #expect(questions[0].kind == .package && files(to)["П/Diff.app/Contents/x"] == "old" && files(to)["П/Diff 3.app/Contents/x"] == "ещё")
    }

    // MARK: Назначение изменилось после сравнения

    @Test(arguments: [Place.same, .apfs], [JobKind.copy, .move]) func destinationChangedAfterComparison(place: Place, kind: JobKind) throws {
        let to = try destination(place), target = to.appendingPathComponent("П")
        let source = try make(base.appendingPathComponent("П"), ["diff": "new", "miss": "3", "same": "1"])
        try make(target, ["diff": "old", "same": "1"])
        let job = job(kind, [source], to, .merge(.replaceOld))
        job.afterCompare = {
            try? Data("old, но уже другой".utf8).write(to: target.appendingPathComponent("diff"))
            try? Data("чужой".utf8).write(to: target.appendingPathComponent("miss"))
            try? Data("9".utf8).write(to: target.appendingPathComponent("same"))
        }
        let report = job.run()
        #expect(files(to) == ["П/diff": "old, но уже другой", "П/diff 2": "new", "П/miss": "чужой", "П/miss 2": "3", "П/same": "9"])
        #expect(trashed.isEmpty && report.notices?.isEmpty == false)
        // «same» в назначении уже другой, поэтому оригинал обязан остаться.
        #expect(files(source) == (kind == .move ? ["same": "1"] : ["diff": "new", "miss": "3", "same": "1"]))
    }

    /// Вложенную папку подменили ссылкой: туда ничего не пишется и ничего не удаляется.
    @Test(arguments: [Place.same, .apfs], [JobKind.copy, .move]) func folderSwappedForLink(place: Place, kind: JobKind) throws {
        let to = try destination(place), outside = try make(base.appendingPathComponent("чужое"), ["x": "чужой"])
        let source = try make(base.appendingPathComponent("П"), ["in/x": "1", "in/miss": "2"])
        try make(to.appendingPathComponent("П"), ["in/x": "1"])
        let job = job(kind, [source], to, .merge(.keepBoth))
        job.afterCompare = {
            try? FileManager.default.moveItem(atPath: to.path + "/П/in", toPath: to.path + "/П/was")
            try? FileManager.default.createSymbolicLink(atPath: to.path + "/П/in", withDestinationPath: outside.path)
        }
        #expect(job.run().outcome != .verified)
        #expect(files(outside) == ["x": "чужой"] && files(source) == ["in/x": "1", "in/miss": "2"])
    }

    // MARK: Один и тот же объект, регистр и Unicode

    @Test(arguments: [JobKind.copy, .move]) func hardLinkIsNeverDeleted(kind: JobKind) throws {
        let to = try destination(.same), from = try make(base.appendingPathComponent("from"), ["a": "1", "П/b": "2"])
        try make(to.appendingPathComponent("П"), [:])
        try FileManager.default.linkItem(atPath: from.path + "/a", toPath: to.path + "/a")
        try FileManager.default.linkItem(atPath: from.path + "/П/b", toPath: to.path + "/П/b")
        let report = job(kind, [from.appendingPathComponent("a"), from.appendingPathComponent("П")], to, .replace).run()
        #expect(report.outcome == .verified && questions.isEmpty)
        #expect(files(from) == ["a": "1", "П/b": "2"] && files(to) == ["a": "1", "П/b": "2"] && trashed.isEmpty)
    }

    /// Та же папка, но путь записан другим регистром или через ссылку.
    @Test(arguments: ["КУДА", "ссылка"]) func sameFolderByAnotherPath(name: String) throws {
        let to = try make(try destination(.same), ["a.txt": "1"])
        try? FileManager.default.createSymbolicLink(atPath: base.path + "/ссылка", withDestinationPath: to.path)
        let source = base.appendingPathComponent(name).appendingPathComponent("a.txt")
        #expect(job(.move, [source], to, .replace).run().outcome == .failed)
        #expect(files(to) == ["a.txt": "1"] && trashed.isEmpty)
        #expect(job(.copy, [source], to, .replace).run().outcome == .verified)
        #expect(files(to) == ["a.txt": "1", "a 2.txt": "1"] && trashed.isEmpty)
    }

    @Test func folderIntoItselfByAnotherCase() throws {
        let source = try make(base.appendingPathComponent("Папка"), ["in/a": "1"])
        #expect(job(.move, [source], base.appendingPathComponent("ПАПКА/in"), .replace).run().outcome == .failed)
        #expect(files(source) == ["in/a": "1"])
    }

    /// На диске назначения «А.txt» и «а.txt» – одно имя: должны уцелеть оба файла.
    @Test(arguments: [Place.same, .exfat], [JobKind.copy, .move]) func namesThatCollideAreBothKept(place: Place, kind: JobKind) throws {
        let card = try volume("Case-sensitive APFS")
        for hasOld in [false, true] {
            let to = try destination(place).appendingPathComponent("\(hasOld)")
            try make(to, [:])
            let source = try make(card.appendingPathComponent("П"), ["А.txt": "большая", "а.txt": "малая", "Д/x": "1", "д/x": "2"])
            if hasOld { try make(to.appendingPathComponent("П"), ["А.txt": "большая"]) }
            let report = job(kind, [source], to, .merge(.replaceOld)).run()
            #expect(report.outcome == .verified, "\(report.problems)")
            #expect(files(to).values.sorted() == ["1", "2", "большая", "малая"] && trashed.isEmpty, "\(files(to))")
            #expect(files(source).count == (kind == .copy ? 4 : 0), "\(files(source)) \(report.notices ?? [])")
            try? FileManager.default.removeItem(at: source)
        }
    }

    /// «й» одним знаком и «й» из двух знаков – одно и то же имя.
    @Test(arguments: Place.allCases) func unicodeFormsMatch(place: Place) throws {
        let to = try destination(place), composed = "Файл й.txt".precomposedStringWithCanonicalMapping, decomposed = composed.decomposedStringWithCanonicalMapping
        let source = try make(base.appendingPathComponent("П"), [decomposed: "1", "b": "2"])
        try make(to.appendingPathComponent("П"), [composed: "1"])
        let report = job(.move, [source], to, .merge(.keepBoth)).run()
        #expect(report.outcome == .verified && files(to).count == 2 && Set(files(to).values) == ["1", "2"], "\(files(to))")
        #expect(questions[0].difference == { var d = Difference(); d.same = 1; d.missing = 1; return d }())
        #expect(!FileOps.exists(source.path))
    }

    // MARK: Перемещение: что нельзя удалять

    @Test(arguments: [Place.same, .apfs]) func differentTagsKeepOriginal(place: Place) throws {
        let to = try destination(place), source = try make(base.appendingPathComponent("П"), ["same": "1", "miss": "2"])
        try make(to.appendingPathComponent("П"), ["same": "1"])
        #expect(setxattr(source.path + "/same", "com.apple.metadata:_kMDItemUserTags", "метка", 10, 0, 0) == 0)
        let report = job(.move, [source], to, .merge(.keepBoth)).run()
        #expect(files(source) == ["same": "1"] && files(to) == ["П/same": "1", "П/miss": "2"])
        #expect(report.notices?.contains { $0.contains("метки") } == true)
    }

    @Test func taggedFolderIsKept() throws {
        let to = try destination(.same), source = try make(base.appendingPathComponent("П"), ["same": "1"])
        try make(to.appendingPathComponent("П"), ["same": "1"])
        #expect(setxattr(source.path, "com.apple.metadata:_kMDItemUserTags", "метка", 10, 0, 0) == 0)
        _ = job(.move, [source], to, nil).run()
        #expect(FileOps.exists(source.path) && files(to) == ["П/same": "1"])
    }

    /// Один файл не прочитался: ни один оригинал не удаляется.
    @Test func anyErrorKeepsAllOriginals() throws {
        let to = try destination(.apfs), all = ["same": "1", "miss": "2", "bad": "3"]
        let source = try make(base.appendingPathComponent("П"), all)
        try make(to.appendingPathComponent("П"), ["same": "1"])
        chmod(source.path + "/bad", 0)
        let report = job(.move, [source], to, .merge(.keepBoth)).run()
        chmod(source.path + "/bad", 0o600)
        #expect(report.outcome == .problems && files(source) == all && files(to) == ["П/same": "1", "П/miss": "2"])
    }

    @Test func sourceChangedAfterComparisonStays() throws {
        let to = try destination(.same), source = try make(base.appendingPathComponent("П"), ["same": "1", "miss": "2"])
        try make(to.appendingPathComponent("П"), ["same": "1"])
        let job = job(.move, [source], to, .merge(.keepBoth))
        job.afterCompare = { try? Data("9".utf8).write(to: source.appendingPathComponent("same")) }
        _ = job.run()
        #expect(files(source) == ["same": "9"] && files(to) == ["П/same": "1", "П/miss": "2"])
    }

    // MARK: Отмена, сбои, место

    @Test func comparisonCanBePausedAndCancelled() throws {
        let to = try destination(.same), text = String(repeating: "x", count: 30 << 20)
        let source = try make(base.appendingPathComponent("П"), ["a": text])
        try make(to.appendingPathComponent("П"), ["a": text])
        let job = job(.move, [source], to, nil)
        job.pause()
        let done = DispatchSemaphore(value: 0)
        var report: JobReport?
        Thread.detachNewThread { report = job.run(); done.signal() }
        #expect(done.wait(timeout: .now() + 0.3) == .timedOut)
        job.resume()
        while job.progress.phase != .comparing || job.progress.verifyDone == 0 { usleep(200) }
        #expect(job.progress.verifyTotal == 60 << 20)
        job.cancel()
        done.wait()
        #expect(report?.outcome == .cancelled && FileOps.exists(source.path + "/a") && FileOps.exists(to.path + "/П/a"))
    }

    /// Отмена во время проверки и сбой при выдаче имён: проверенное остаётся, недописанного нет, источник и прежние файлы целы.
    @Test(arguments: [JobKind.copy, .move], [true, false]) func interruptedMergeLeavesOnlyVerified(kind: JobKind, isCancel: Bool) throws {
        let to = try destination(.apfs), all = ["1": "a", "2/x": "b", "diff": "new"]
        let source = try make(base.appendingPathComponent("П"), all)
        try make(to.appendingPathComponent("П"), ["diff": "old", "extra": "6"])
        let job = job(kind, [source], to, .merge(.replaceOld))
        if isCancel {
            job.beforeRename = { [weak job] in job?.cancel() }
        } else {
            job.beforePublish = { try? FileManager.default.removeItem(at: to.appendingPathComponent("П/extra")); chmod(to.path + "/П", 0o500) }
        }
        let report = job.run()
        chmod(to.path + "/П", 0o700)
        #expect(files(source) == all && report.outcome != .verified)
        var left = files(to.appendingPathComponent("П"))
        #expect(left["diff"] == "old" && trashed.isEmpty)
        if isCancel {
            #expect(left == ["1": "a", "2/x": "b", "diff": "old", "extra": "6"] && report.notices?.isEmpty == false)
        } else {
            left = left.filter { !$0.key.contains(CopyJob.partialSuffix) }
            #expect(left == ["diff": "old"])
        }
    }

    @Test func cancelOnSameDiskReturnsEverything() throws {
        let to = try destination(.same), all = ["1": "a", "same": "b", "diff": "new"], old = ["П/diff": "old", "П/same": "b"]
        let source = try make(base.appendingPathComponent("П"), all)
        try make(to.appendingPathComponent("П"), ["diff": "old", "same": "b"])
        let job = job(.move, [source], to, .merge(.replaceOld))
        job.afterRename = { [weak job] _ in job?.cancel() }
        #expect(job.run().outcome == .cancelled)
        #expect(files(source) == all && files(to) == old && trashed.isEmpty)
    }

    /// Нужное место считается по недостающим файлам, а не по всей папке.
    @Test func onlyMissingFilesNeedSpace() throws {
        let to = try destination(.apfs, megabytes: 80), big = String(repeating: "x", count: 30 << 20), half = String(big.prefix(15 << 20))
        let source = try make(base.appendingPathComponent("П"), ["a": big, "b": half])
        try make(to.appendingPathComponent("П"), ["a": big])
        let report = job(.copy, [source], to, .merge(.keepBoth)).run()
        #expect(report.outcome == .verified, "\(report.problems)")
        try make(source, ["c": big, "d": big])
        #expect(job(.copy, [source], to, .merge(.keepBoth)).run().outcome == .failed)
        #expect(files(to).keys.sorted() == ["П/a", "П/b"])
    }

    @Test func detachedDiskKeepsSource() throws {
        let to = try destination(.apfs), all = ["1": "a", "2": "b"]
        let source = try make(base.appendingPathComponent("П"), all)
        try make(to.appendingPathComponent("П"), ["1": "a"])
        let job = job(.move, [source], to, .merge(.keepBoth)), disk = volumes[0].path
        var status: Int32?
        job.beforePublish = { status = try? Self.shell("/usr/bin/hdiutil", ["detach", disk, "-force"]) }
        let report = job.run()
        #expect(status == 0 && report.outcome != .verified && files(source) == all, "\(String(describing: status)) \(report.outcome) \(report.problems) \(files(source))")
    }

    /// То же без слияния: диск отключили сразу после сверки обычного перемещения.
    @Test func detachedDiskKeepsSourceOfPlainMove() throws {
        let to = try destination(.apfs), all = ["1": "a", "2": "b"]
        let source = try make(base.appendingPathComponent("П"), all), disk = volumes[0].path
        let job = job(.move, [source], to, nil)
        job.beforePublish = { try? Self.shell("/usr/bin/hdiutil", ["detach", disk, "-force"]) }
        #expect(job.run().outcome != .verified && files(source) == all)
    }

    /// Процесс обрывают (kill -9) в разные моменты. Всё содержимое должно остаться, а под настоящими именами – только целые файлы.
    @Test(arguments: [Place.same, .apfs], ["both", "replace"]) func killedProcessLosesNothing(place: Place, rule: String) throws {
        let probe = Bundle(for: MergeTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("CopyProbe")
        let disk = try destination(place), bin = base.appendingPathComponent("bin")
        var data: [String: String] = [:]
        for index in 0..<40 { data["папка \(index % 5)/\(index)"] = "\(index)-" + String(repeating: "д", count: 40_000) }
        var killed = 0
        for round in 0..<24 {
            let root = base.appendingPathComponent("r\(round)"), to = disk.appendingPathComponent("r\(round)")
            let source = try make(root.appendingPathComponent("П"), data)
            let old = ["папка 0/0": data["папка 0/0"]!, "папка 1/1": "прежний \(round)", "своё": "только здесь \(round)"]
            try make(to.appendingPathComponent("П"), old)
            let process = Process()
            process.executableURL = probe
            process.arguments = ["move", rule, source.path, to.path, bin.path]
            try process.run()
            usleep(useconds_t(4_000 + round * 4_000))
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
            if process.terminationReason == .uncaughtSignal { killed += 1 }
            let after = files(to), everything = Set(files(source).values).union(after.values).union(files(bin).values)
            for text in Array(data.values) + Array(old.values) { #expect(everything.contains(text), "потеряно в раунде \(round)") }
            let whole = Set(data.values).union(old.values)
            for (name, text) in after where !name.contains(CopyJob.partialSuffix) { #expect(whole.contains(text), "недописан \(name)") }
            #expect(after["П/своё"] == old["своё"])
            // Повторный запуск спокойно доделывает работу.
            if round % 6 == 0, FileOps.exists(source.path) {
                #expect(job(.move, [source], to, .merge(.keepBoth)).run().outcome == .verified)
                #expect(Set(files(to).values).union(files(bin).values).isSuperset(of: data.values) && files(source).isEmpty)
            }
            try? FileManager.default.removeItem(at: to)
        }
        #expect(killed >= 5, "оборвать удалось только \(killed) раз")
    }
}
