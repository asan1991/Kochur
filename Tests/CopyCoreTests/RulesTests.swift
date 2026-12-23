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
