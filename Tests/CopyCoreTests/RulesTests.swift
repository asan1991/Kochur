import CoreGraphics
import Foundation
import Testing
@testable import CopyCore

@Suite struct PlacementTests {
    let area = CGRect(x: 0, y: 80, width: 1500, height: 860)

    @Test func snapsToEdgesAndCorners() {
        #expect(Placement.snap(CGRect(x: 9, y: 300, width: 450, height: 280), in: area).minX == 0)
        let corner = Placement.snap(CGRect(x: 1045, y: 655, width: 450, height: 280), in: area)
        #expect(corner.maxX == area.maxX && corner.maxY == area.maxY)
        let free = CGRect(x: 200, y: 300, width: 450, height: 280)
        #expect(Placement.snap(free, in: area) == free)
    }

    @Test func growsDownAndStopsAtScreenEdge() {
        let frame = CGRect(x: 200, y: 300, width: 450, height: 280)
        let grown = Placement.resize(frame, to: CGSize(width: 450, height: 400), minimum: 280, in: area)
        #expect(grown.maxY == frame.maxY && grown.height == 400)
        let limited = Placement.resize(frame, to: CGSize(width: 450, height: 700), minimum: 280, in: area)
        #expect(limited.maxY == frame.maxY && limited.minY == area.minY)
        let docked = Placement.resize(CGRect(x: 1050, y: 80, width: 450, height: 280), to: CGSize(width: 560, height: 400), minimum: 280, in: area)
        #expect(docked.minY == area.minY && docked.height == 400 && docked.maxX == area.maxX)
    }

    @Test func movesToEdgesWithoutResizing() {
        let frame = CGRect(x: 200, y: 300, width: 450, height: 280)
        #expect(Placement.move(frame, to: .right, in: area) == CGRect(x: 1050, y: 300, width: 450, height: 280))
        #expect(Placement.move(frame, to: .top, in: area).maxY == area.maxY)
        #expect(Placement.move(frame, to: .bottom, in: area).minY == area.minY)
    }
}

@Suite final class DropRuleTests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("kochur-drop-\(UUID().uuidString)")
    let file: URL, folder: URL

    init() throws {
        file = base.appendingPathComponent("a/клип.mov")
        folder = base.appendingPathComponent("b")
        for url in [file.deletingLastPathComponent(), folder, base.appendingPathComponent("P.app"), base.appendingPathComponent(".Trash/x")] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        try Data("1".utf8).write(to: file)
    }
    deinit { try? FileManager.default.removeItem(at: base) }

    private func decide(_ files: [URL], _ folder: URL, option: Bool = false, command: Bool = false) -> JobKind? {
        DropRule.decide(files: files, folder: folder, option: option, command: command)
    }

    @Test func followsFinderRules() {
        #expect(decide([file], folder) == .move)
        #expect(decide([file], folder, option: true) == .copy)
        #expect(decide([file], folder, command: true) == .move)
        // На другой диск Finder копирует. Системный том только для чтения, поэтому туда не вмешиваемся.
        #expect(decide([file], URL(fileURLWithPath: "/System")) == nil)
    }

    @Test func leavesDoubtfulCasesToFinder() {
        #expect(decide([file], folder, option: true, command: true) == nil)
        #expect(decide([], folder) == nil)
        #expect(decide([file], file.deletingLastPathComponent()) == nil)
        #expect(decide([file], file) == nil)
        #expect(decide([file], base.appendingPathComponent("P.app")) == nil)
        #expect(decide([file], base.appendingPathComponent(".Trash/x")) == nil)
        #expect(decide([folder], folder) == nil)
        #expect(decide([base], folder) == nil)
        #expect(decide([file, base.appendingPathComponent("нет")], folder) == nil)
        #expect(decide([file], base.appendingPathComponent("нет")) == nil)
    }
}

@Suite(.serialized) @MainActor final class QueueTests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("kochur-queue-\(UUID().uuidString)")
    deinit { try? FileManager.default.removeItem(at: base) }

    private func make(_ names: [String]) throws -> ([URL], URL) {
        let folder = base.appendingPathComponent("куда")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (try names.map {
            let url = base.appendingPathComponent($0)
            try Data($0.utf8).write(to: url)
            return url
        }, folder)
    }

    private func finish(_ queue: CopyQueue) async throws {
        for _ in 0..<400 where queue.isBusy { try await Task.sleep(for: .milliseconds(25)) }
        #expect(!queue.isBusy)
    }

    @Test func finishedRowsStayUntilNextSeries() async throws {
        let (files, folder) = try make(["1", "2", "3"])
        let queue = CopyQueue()
        var idle = 0
        queue.onIdle = { idle += 1 }
        queue.add(.copy, [files[0], files[1]], to: folder)
        queue.add(.copy, [files[2]], to: folder)
        #expect(queue.rows.map(\.name) == ["1", "2", "3"] && queue.rows[2].state == .waiting && queue.rows[0].state == .active)
        try await finish(queue)
        #expect(queue.rows.map(\.state) == [.done, .done, .done] && idle == 1)
        #expect(queue.rows[0].to.hasSuffix("куда"))
        queue.add(.copy, [files[0]], to: folder)
        #expect(queue.rows.count == 1)
        try await finish(queue)
    }

    @Test func waitingJobCanBeRemovedAndFailureIsMarked() async throws {
        let (files, folder) = try make(["1", "2"])
        let queue = CopyQueue()
        queue.add(.copy, [base.appendingPathComponent("нет такого")], to: folder)
        queue.add(.copy, [files[0]], to: folder)
        queue.add(.copy, [files[1]], to: folder)
        queue.remove(queue.waiting[1].id)
        #expect(queue.rows.count == 2)
        try await finish(queue)
        #expect(queue.rows.map(\.state) == [.failed, .done])
    }
}

@Suite struct SpeedScaleTests {
    @Test func unitFollowsSpeed() {
        #expect(SpeedScale(peak: 0).unit == "кБ/с")
        #expect(SpeedScale(peak: 45_000_000).labels == ["0", "20", "40", "60"] && SpeedScale(peak: 45_000_000).unit == "МБ/с")
        #expect(SpeedScale(peak: 2_030_000_000).labels == ["0", "1", "2", "3"] && SpeedScale(peak: 2_030_000_000).unit == "ГБ/с")
        for peak in [1.0, 999, 5e4, 3.3e5, 8e7, 9.9e8, 1.2e10] { #expect(SpeedScale(peak: peak).top > peak) }
    }
}

/// Имя уже занято. Корзина здесь поддельная: папка внутри временной.
@Suite struct ConflictTests {
    private let base: URL, from: URL, to: URL, bin: URL
    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("kochur-conflict-\(UUID().uuidString)").resolvingSymlinksInPath()
        (from, to, bin) = (base.appendingPathComponent("from"), base.appendingPathComponent("to"), base.appendingPathComponent("bin"))
        for folder in [from, to, bin] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    }
    private func write(_ text: String, _ url: URL) throws -> URL { try Data(text.utf8).write(to: url); return url }
    private func read(_ folder: URL, _ name: String) -> String? { try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }
    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    private func job(_ kind: JobKind, _ files: [URL], _ choice: ConflictChoice?) -> CopyJob {
        let job = CopyJob(kind: kind, sources: files, destination: to, choices: choice.map { choice in Dictionary(files.map { ($0, choice) }) { a, _ in a } } ?? [:])
        job.hasTrash = { _ in true }
        let bin = bin
        job.trash = { try FileManager.default.moveItem(at: $0, to: bin.appendingPathComponent($0.lastPathComponent)) }
        return job
    }

    @Test(arguments: [JobKind.copy, .move]) func replaceSendsOldToTrash(kind: JobKind) throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let file = try write("new", from.appendingPathComponent("a.txt"))
        _ = try write("old", to.appendingPathComponent("a.txt"))
        #expect(NameConflict.find([file], in: to) == [file])
        #expect(job(kind, [file], .replace).run().outcome == .verified)
        #expect(read(to, "a.txt") == "new" && read(bin, "a.txt") == "old" && names(to) == ["a.txt"])
        #expect(names(from) == (kind == .move ? [] : ["a.txt"]))
    }

    @Test(arguments: [JobKind.copy, .move]) func renameKeepsBoth(kind: JobKind) throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let file = try write("new", from.appendingPathComponent("a.txt"))
        _ = try write("old", to.appendingPathComponent("a.txt"))
        #expect(job(kind, [file], .rename("b.txt")).run().outcome == .verified)
        #expect(read(to, "a.txt") == "old" && read(to, "b.txt") == "new" && names(bin).isEmpty)
    }

    @Test func failedCopyNeverReplaces() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let file = try write("new", from.appendingPathComponent("a.txt"))
        _ = try write("old", to.appendingPathComponent("a.txt"))
        let job = job(.copy, [file], .replace)
        job.beforeVerify = { try? Data("bad".utf8).write(to: URL(fileURLWithPath: $0[0])) }
        job.duringRetry = { _, _ in throw CopyError("сбой") }
        #expect(job.run().outcome != .verified)
        #expect(read(to, "a.txt") == "old" && names(bin).isEmpty)
    }

    @Test func cancelledMovePutsOldBack() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let file = try write("new", from.appendingPathComponent("a.txt"))
        _ = try write("old", to.appendingPathComponent("a.txt"))
        let job = job(.move, [file], .replace)
        job.afterRename = { [weak job] _ in job?.cancel() }
        #expect(job.run().outcome == .cancelled)
        #expect(read(to, "a.txt") == "old" && read(from, "a.txt") == "new" && names(to) == ["a.txt"] && names(bin).isEmpty)
    }

    @Test func brokenTrashKeepsBoth() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let file = try write("new", from.appendingPathComponent("a.txt"))
        _ = try write("old", to.appendingPathComponent("a.txt"))
        let job = job(.move, [file], .replace)
        job.trash = { _ in throw CopyError("нет Корзины") }
        #expect(job.run().outcome == .problems)
        #expect(read(to, "a.txt") == "new" && names(to).count == 2 && names(to).compactMap { read(to, $0) }.sorted() == ["new", "old"])
    }

    /// Источник лежит внутри папки, которую просят заменить: заменять нельзя, иначе он уйдёт в Корзину вместе с ней.
    @Test(arguments: [JobKind.copy, .move]) func parentOfSourceIsNotReplaced(kind: JobKind) throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let inner = to.appendingPathComponent("X/X")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        _ = try write("data", inner.appendingPathComponent("f"))
        _ = job(kind, [inner], .replace).run()
        #expect(names(bin).isEmpty && names(to).contains("X") && names(to).count == 2)
    }

    @Test func sameNamesInOneJobAreBothKept() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let other = base.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let one = try write("1", from.appendingPathComponent("a.txt")), two = try write("2", other.appendingPathComponent("a.txt"))
        _ = try write("old", to.appendingPathComponent("a.txt"))
        #expect(job(.copy, [one, two], .replace).run().outcome == .verified)
        #expect(names(to).compactMap { read(to, $0) }.sorted() == ["1", "2"] && read(bin, "a.txt") == "old")
    }

    @Test func copyBesideOriginalAsksNothing() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let file = try write("x", to.appendingPathComponent("a.txt"))
        #expect(NameConflict.find([file], in: to).isEmpty)
        #expect(job(.copy, [file], .replace).run().outcome != .cancelled && read(to, "a.txt") == "x" && names(bin).isEmpty && names(to).count == 2)
    }

    @Test func nameCannotLeaveFolder() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let file = try write("new", from.appendingPathComponent("a.txt"))
        _ = try write("old", to.appendingPathComponent("a.txt"))
        for bad in ["", " ", "a/b", "../x", "..", "a:b", "a.txt"] { #expect(NameConflict.problem(with: bad, in: to) != nil, "\(bad)") }
        #expect(NameConflict.problem(with: "b.txt", in: to) == nil)
        #expect(job(.copy, [file], .rename("../x.txt")).run().outcome == .verified)
        #expect(names(base) == ["bin", "from", "to"] && read(to, "a.txt") == "old" && names(to).count == 2)
    }

    @Test func noTrashKeepsOldBeside() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let file = try write("new", from.appendingPathComponent("a.txt"))
        _ = try write("old", to.appendingPathComponent("a.txt"))
        let job = job(.move, [file], .replace)
        job.hasTrash = { _ in false }
        #expect(job.run().outcome == .verified)
        #expect(read(to, "a.txt") == "new" && names(to).count == 2 && names(to).contains { read(to, $0) == "old" } && names(from).isEmpty)
    }

    /// Имя заняли, пока шло копирование: без ответа ничего не затирается.
    @Test(arguments: [JobKind.copy, .move], [ConflictChoice.replace, .rename("b.txt"), .skip]) func lateConflictAsks(kind: JobKind, answer: ConflictChoice) throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let file = try write("new", from.appendingPathComponent("a.txt")), to = to
        let job = job(kind, [file], nil)
        job.beforeRename = { try? Data("old".utf8).write(to: to.appendingPathComponent("a.txt")) }
        var asked = 0
        job.onConflict = { asked += $0.isLate ? 1 : 100; return ConflictAnswer(answer) }
        let report = job.run()
        #expect(asked == 1)
        switch answer {
        case .replace: #expect(report.outcome == .verified && read(to, "a.txt") == "new" && read(bin, "a.txt") == "old")
        case .rename: #expect(report.outcome == .verified && read(to, "a.txt") == "old" && read(to, "b.txt") == "new")
        case .skip: #expect(report.outcome == .cancelled && names(to) == ["a.txt"] && read(to, "a.txt") == "old" && read(from, "a.txt") == "new")
        case .merge: break
        }
    }

    @Test func lateConflictCanCancel() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let file = try write("new", from.appendingPathComponent("a.txt")), to = to
        let job = job(.move, [file], nil)
        job.beforeRename = { try? Data("old".utf8).write(to: to.appendingPathComponent("a.txt")) }
        job.onConflict = { _ in nil }
        #expect(job.run().outcome == .cancelled && read(to, "a.txt") == "old" && read(from, "a.txt") == "new" && names(to) == ["a.txt"])
    }

    @Test func answerForAll() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let files = try ["a", "b", "c"].map { name in
            _ = try write("old", to.appendingPathComponent(name))
            return try write("new", from.appendingPathComponent(name))
        }
        func run(_ answer: @escaping (Conflict) -> ConflictAnswer?) -> JobReport {
            let job = job(.copy, files, nil)
            job.onConflict = answer
            return job.run()
        }
        #expect(run { _ in nil }.outcome == .cancelled && names(to) == ["a", "b", "c"])
        var left: [Int] = []
        #expect(run { left.append($0.left); return left.count == 1 ? ConflictAnswer(.replace) : ConflictAnswer(.skip, isForAll: true) }.outcome == .verified)
        #expect(left == [3, 2] && read(to, "a") == "new" && read(to, "b") == "old" && read(to, "c") == "old" && names(to).count == 3)
        // «a» теперь совпадает, о нём не спрашивают. Имя подходит одному, остальные получают номера.
        var asked = 0
        #expect(run { _ in asked += 1; return ConflictAnswer(.rename("z"), isForAll: true) }.outcome == .verified)
        #expect(asked == 1 && names(to) == ["a", "b", "c", "c 2", "z"] && read(to, "z") == "new" && read(to, "c 2") == "new")
    }
}

@Suite struct IdleFadeTests {
    @Test func fadesOnlyWhenNothingHappens() {
        #expect(IdleFade.opacity(isBusy: false, isInside: false, isFresh: false, setting: 0.3) == 0.3)
        #expect(IdleFade.opacity(isBusy: true, isInside: false, isFresh: false, setting: 0.3) == 1)
        #expect(IdleFade.opacity(isBusy: false, isInside: true, isFresh: false, setting: 0.3) == 1)
        #expect(IdleFade.opacity(isBusy: false, isInside: false, isFresh: true, setting: 0.3) == 1)
    }
}
