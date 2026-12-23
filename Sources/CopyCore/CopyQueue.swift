import Foundation
import Observation

public struct SpeedSample: Sendable {
    /// Какая доля задания пройдена, от 0 до 1.
    public let fraction: Double
    public let speed: Double
}

/// Строка очереди: один файл или папка из задания.
public struct QueueRow: Identifiable, Equatable, Sendable {
    public enum State: Sendable { case waiting, active, done, failed }
    public let id: String
    public let jobID: UUID
    public let path: String
    public let name: String
    public let from: String
    public let to: String
    public let kind: JobKind
    public let state: State
    /// Папка назначения целиком, без сокращений.
    public let destination: String
    /// Где лежит готовый объект. Пусто, пока он не скопирован.
    public let result: String?
    /// Короткое пояснение вместо путей: «уже есть, совпадает».
    public let isSame: Bool
}

/// Очередь: задания выполняются по одному, в том порядке, в каком пришли.
@MainActor
@Observable
public final class CopyQueue {
    public private(set) var current: CopyJob?
    public private(set) var waiting: [CopyJob] = []
    public private(set) var progress = JobProgress()
    public private(set) var samples: [SpeedSample] = []
    public private(set) var speed = 0.0
    public private(set) var isPaused = false
    public private(set) var lastReport: JobReport?
    /// Все строки текущей серии: готовые, текущая, ожидающие. Готовые исчезают, когда начинается новая серия.
    public private(set) var rows: [QueueRow] = []

    @ObservationIgnored public var onStart: () -> Void = {}
    @ObservationIgnored public var onFinish: (JobReport) -> Void = { _ in }
    /// Строки законченного задания: для истории.
    @ObservationIgnored public var onRows: ([QueueRow]) -> Void = { _ in }
    /// В папке уже есть другой объект с таким именем. Вызывается из рабочего потока и ждёт ответа.
    @ObservationIgnored public var onConflict: ((Conflict) -> ConflictAnswer?)?
    /// Очередь опустела.
    @ObservationIgnored public var onIdle: () -> Void = {}
    /// Пока окна не видно, числа и график не обновляются: незачем тратить процессор.
    @ObservationIgnored public var isWatched = true { didSet { if isWatched && !oldValue { tick() } } }
    @ObservationIgnored private var finished: [QueueRow] = []
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var lastTick = Date()
    @ObservationIgnored private var lastBytes: Int64 = 0
    @ObservationIgnored private var lastPhase = JobPhase.waiting
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var whenEmpty: (() -> Void)?

    public init() {}

    public var isBusy: Bool { current != nil }

    public var fraction: Double {
        let (done, total) = progress.phase == .verifying || progress.phase == .comparing
            ? (progress.verifyDone, progress.verifyTotal) : (progress.bytesDone, progress.bytesTotal)
        return total > 0 ? min(1, max(0, Double(done) / Double(total))) : 0
    }

    public var secondsLeft: Double? {
        guard speed > 0, !isPaused else { return nil }
        switch progress.phase {
        case .copying: return Double(progress.bytesLeft) / speed
        case .verifying, .comparing: return Double(progress.verifyTotal - progress.verifyDone) / speed
        default: return nil
        }
    }

    public func add(_ kind: JobKind, _ files: [URL], to folder: URL, choices: [URL: ConflictChoice] = [:]) {
        if current == nil { finished = [] }
        let job = CopyJob(kind: kind, sources: files, destination: folder, choices: choices)
        job.onConflict = onConflict
        waiting.append(job)
        if current == nil { startNext() } else { onStart() }
        updateRows()
    }

    /// Возвращает на экран итог, сохранённый перед обновлением программы.
    public func restore(_ report: JobReport) { if current == nil { lastReport = report } }

    public func remove(_ jobID: UUID) {
        waiting.removeAll { $0.id == jobID }
        updateRows()
    }

    public func togglePause() {
        guard let current else { return }
        isPaused.toggle()
        if isPaused { current.pause() } else { current.resume() }
        speed = 0
        lastTick = Date()
        lastBytes = bytesNow(current.progress)
    }

    public func cancelCurrent() { current?.cancel() }

    public func cancelAll(then action: @escaping () -> Void) {
        waiting = []
        guard let current else { return action() }
        whenEmpty = action
        current.cancel()
    }

    private func startNext() {
        guard !waiting.isEmpty else {
            timer?.invalidate()
            timer = nil
            activity.map(ProcessInfo.processInfo.endActivity)
            activity = nil
            updateRows()
            whenEmpty?()
            onIdle()
            return
        }
        let job = waiting.removeFirst()
        current = job
        progress = JobProgress()
        samples = []
        speed = 0
        isPaused = false
        lastBytes = 0
        lastTick = Date()
        lastPhase = .waiting
        // Пока идёт копирование, Mac не засыпает сам.
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Копирование файлов")
        }
        if timer == nil {
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
            timer.tolerance = 0.05
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
        updateRows()
        onStart()
        Thread.detachNewThread {
            let report = job.run()
            DispatchQueue.main.async { MainActor.assumeIsolated { self.finish(report) } }
        }
    }

    private func finish(_ report: JobReport) {
        if isWatched { tick() }
        if let current, report.outcome != .cancelled {
            let isGood = report.outcome == .verified || report.outcome == .renamed
            let verified = current.progress.verifiedSources
            // После общего сбоя недокопированное удалено, поэтому галочек нет ни у чего.
            let new = rows(of: current, report.results ?? []) { index in
                isGood || (report.outcome == .problems && verified.contains(index)) ? .done : .failed
            }
            finished += new
            onRows(new)
        }
        current = nil
        isPaused = false
        speed = 0
        if report.outcome != .cancelled {
            lastReport = report
            onFinish(report)
        } else if report.notices?.isEmpty == false {
            // Слияние отменили на полпути: что успело добавиться, человек должен увидеть.
            lastReport = report
        }
        startNext()
    }

    private func rows(of job: CopyJob, _ results: [String] = [], _ state: (Int) -> QueueRow.State) -> [QueueRow] {
        let same = job.progress.sameSources
        return job.sources.enumerated().map { index, url in
            QueueRow(
                id: "\(job.id)-\(index)", jobID: job.id, path: url.path, name: url.lastPathComponent,
                from: Self.short(url.deletingLastPathComponent().path), to: Self.short(job.destination.path),
                kind: job.kind, state: state(index),
                destination: job.destination.path,
                result: results.indices.contains(index) && !results[index].isEmpty ? results[index] : nil, isSame: same.contains(index))
        }
    }

    private static func short(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

    private func updateRows() {
        var all = finished
        if let current {
            all += rows(of: current) { index in
                progress.verifiedSources.contains(index) ? .done : index == progress.currentSource ? .active : .waiting
            }
        }
        for job in waiting { all += rows(of: job) { _ in .waiting } }
        if all != rows { rows = all }
    }

    private func bytesNow(_ progress: JobProgress) -> Int64 {
        progress.phase == .verifying || progress.phase == .comparing ? progress.verifyDone : progress.bytesDone
    }

    private func tick() {
        guard let current, isWatched else { return }
        let old = progress
        progress = current.progress
        if progress.currentSource != old.currentSource || progress.verifiedSources.count != old.verifiedSources.count { updateRows() }
        let now = Date(), bytes = bytesNow(progress)
        if progress.phase != lastPhase {
            // У проверки свой график: скорость чтения не похожа на скорость копирования.
            if [.comparing, .copying, .verifying].contains(progress.phase) {
                samples = []
                speed = 0
                lastBytes = 0
            }
            lastPhase = progress.phase
        }
        guard !isPaused, [.comparing, .copying, .verifying].contains(progress.phase) else { return }
        let seconds = now.timeIntervalSince(lastTick)
        guard seconds > 0.05 else { return }
        let instant = Double(max(0, bytes - lastBytes)) / seconds
        speed = speed == 0 ? instant : speed * 0.7 + instant * 0.3
        lastBytes = bytes
        lastTick = now
        // Не больше 400 точек на график, сколько бы ни шло копирование.
        if let last = samples.last, fraction - last.fraction < 0.0025 { return }
        samples.append(SpeedSample(fraction: fraction, speed: speed))
    }
}
