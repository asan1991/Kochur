import CryptoKit
import Darwin
import Foundation

/// Одно задание: скопировать или переместить выбранное в папку.
///
/// Порядок такой: копия пишется под именем «Имя.копируется», потом читается с диска заново и сверяется по SHA-256,
/// и только тогда получает настоящее имя. При перемещении исходник удаляется самым последним шагом.
public final class CopyJob: @unchecked Sendable, Identifiable {
    public let id = UUID()
    public let kind: JobKind
    public let sources: [URL]
    public let destination: URL
    /// Ответы, полученные до начала.
    public let choices: [URL: ConflictChoice]
    /// В папке уже есть другой объект с таким именем. Вызывается из рабочего потока и ждёт ответа; пустой ответ отменяет задание.
    public var onConflict: ((Conflict) -> ConflictAnswer?)?
    public static let partialSuffix = ".копируется"
    /// Папка, где прежний объект ждёт, пока проверится новый.
    static let asideSuffix = ".заменяется"

    /// Убирает прежний объект. В тестах подменяется, чтобы не трогать настоящую Корзину.
    package var hasTrash: (URL) -> Bool = NameConflict.hasTrash
    package var trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    /// Для тестов: вызывается после записи, до проверки.
    var beforeVerify: (([String]) -> Void)?
    /// Для тестов: вызывается после переноса атрибутов, до их сравнения. Получает путь копии.
    var beforeAttributeCheck: ((String) -> Void)?
    /// Для тестов: вызывается во время повторного копирования (false) и повторной сверки (true). Получает путь копии.
    var duringRetry: ((String, Bool) throws -> Void)?

    /// Для тестов: перемещение внутри одного диска, прямо перед переименованием и сразу после него.
    var beforeRename: (() -> Void)?
    var afterRename: (([String]) -> Void)?
    /// Для тестов: сравнение и ответы получены, запись ещё не началась.
    var afterCompare: (() -> Void)?
    /// Для тестов: копии проверены, сейчас они получат имена.
    var beforePublish: (() -> Void)?

    private let gate = NSCondition()
    private var paused = false
    private var cancelled = false
    private var state = JobProgress()

    private var roots: [Root] = []
    /// Настоящий путь папки назначения, без символических ссылок.
    private var folder = ""
    private var problems: [String] = []
    private var notices: [String] = []
    private var merges: [Merge] = []
    /// Объекты, у которых прочитался не весь список файлов.
    private var unread: Set<Int> = []
    private var hiddenProblems = 0
    /// Сколько частей каждого объекта ещё не сверено.
    private var unverified: [Int: Int] = [:]

    private final class Root {
        let source: String
        /// Номер объекта из `sources`.
        let index: Int
        /// Папка, в которую ложится объект. При слиянии это может быть вложенная папка.
        let folder: String
        var entries: [Entry] = []
        var partial = ""
        var final = ""
        /// Имя, под которым объект появится в папке назначения.
        var name: String
        var isReplacing = false
        /// Человек решил этот объект пропустить.
        var isDeclined = false
        var isSettled = false
        /// С чем совпало содержимое.
        var twins: [Comparison.Item] = []
        /// Прежний объект с тем же именем, отложенный до конца проверки.
        var aside = ""
        var isRenamed = false
        /// Файлы не прочитались до переименования, поэтому объект остаётся на прежнем месте.
        var isSkipped = false
        /// Хотя бы один файл объекта не скопировался или не сошёлся.
        var hasProblem = false
        /// Недостающая часть папки, которую сливают.
        var isPart = false
        /// Такой же объект уже лежит на месте, `final` указывает на него.
        var isTwin = false
        /// При сравнении имя было свободно.
        var wasFree = false
        /// Каким был прежний объект во время сравнения.
        var old: Fingerprint?
        var isVerified = false
        var isIdle: Bool { isTwin || isDeclined || isSkipped }
        init(_ source: String, _ index: Int, in folder: String) {
            self.source = source
            self.index = index
            self.folder = folder
            name = FileOps.name(source)
        }
        func apply(_ choice: ConflictChoice?) {
            if case .rename(let new) = choice, NameConflict.isPossible(new) { name = new }
            // Человек согласился на номер, больше об этом имени не спрашиваем.
            if case .rename("") = choice { isSettled = true }
            // Слить можно только папки, для остального такой ответ значит «сохранить оба».
            if case .merge = choice { isSettled = true }
            isReplacing = choice == .replace
            isDeclined = choice == .skip
        }
        var isFolder: Bool { entries.first?.kind == .folder }
        /// Записи, которые входят в совпавшую часть.
        func twinEntries(_ item: Comparison.Item) -> [Entry] { isPart ? entries : Array(entries[item.range]) }
        func path(_ entry: Entry, in base: String) -> String { entry.relative.isEmpty ? base : base + "/" + entry.relative }
        func copyPath(_ entry: Entry, in base: String) -> String { entry.copyRelative.isEmpty ? base : base + "/" + entry.copyRelative }
    }

    /// Слияние одной папки: что с чем слили. Сами недостающие части лежат в `roots`.
    private struct Merge {
        let index: Int
        let source: String
        let target: String
        let entries: [Entry]
        /// Сколько файлов человек решил оставить как есть.
        let left: Int
    }

    public init(kind: JobKind, sources: [URL], destination: URL, choices: [URL: ConflictChoice] = [:]) {
        self.choices = choices
        self.kind = kind
        self.sources = sources
        self.destination = destination
    }

    public var title: String {
        let first = sources.first?.lastPathComponent ?? ""
        return sources.count > 1 ? "\(first) и ещё \(sources.count - 1)" : first
    }

    // MARK: Управление

    public var progress: JobProgress { gate.withLock { state } }
    public var isPaused: Bool { gate.withLock { paused } }

    public func pause() { gate.withLock { paused = true } }

    public func resume() {
        gate.withLock {
            paused = false
            gate.broadcast()
        }
    }

    public func cancel() {
        gate.withLock {
            cancelled = true
            gate.broadcast()
        }
    }

    private func update(_ change: (inout JobProgress) -> Void) { gate.withLock { change(&state) } }

    /// Здесь задание останавливается на паузе и прерывается при отмене.
    private func checkpoint() throws {
        try gate.withLock {
            while paused && !cancelled { gate.wait() }
            if cancelled { throw Cancelled() }
        }
    }

    // MARK: Работа

    /// Выполняет задание целиком. Вызывать не из главного потока.
    public func run() -> JobReport {
        let start = Date()
        var outcome = JobOutcome.failed
        var sourceProperties = ItemProperties()
        var copyProperties: ItemProperties?
        do {
            try checkpoint()
            update { $0.phase = .scanning }
            try scan()
            // Снимок свойств источника делается до любых изменений: после перемещения источника уже не будет.
            sourceProperties = properties(paths: roots.map(\.source))
            try compareAndAsk()
            afterCompare?()
            try planTargets()
            try hashBeforeRename()
            try copyAll()
            try verifyAll()
            beforeRename?()
            try checkpoint()
            try askLateConflicts()
            try renameWhatStaysOnDisk()
            try hashAfterRename()
            try checkpoint()
            update { $0.phase = .finishing }
            fill(&sourceProperties, hash: \.sourceHash)
            beforePublish?()
            try publish()
            settleAsides()
            if problems.isEmpty && kind == .move {
                deleteSources()
                deleteTwins()
                deleteEmptiedFolders()
            }
            // Часть файлов человек решил не трогать: сверять источник и папку целиком было бы нечестно.
            copyProperties = merges.contains { $0.left > 0 } ? nil : copyInfo()
            outcome = merges.isEmpty && roots.allSatisfy(\.isDeclined) ? .cancelled : merges.isEmpty && roots.allSatisfy { $0.final.isEmpty } ? .failed : !problems.isEmpty ? .problems : .verified
        } catch is Cancelled {
            let isUndone = undo()
            outcome = isUndone ? .cancelled : .problems
        } catch {
            let isUndone = undo()
            problems.insert(error.localizedDescription, at: 0)
            outcome = isUndone ? .failed : .problems
        }
        update { $0.phase = .done }
        if hiddenProblems > 0 { problems.append("И ещё ошибок: \(hiddenProblems)") }
        return JobReport(
            kind: kind, outcome: outcome, source: sourceProperties, copy: copyProperties,
            resultPaths: results().filter { !$0.isEmpty },
            problems: problems, finished: Date(), seconds: Date().timeIntervalSince(start), notices: notices,
            isAllSame: outcome == .verified && !roots.isEmpty && merges.isEmpty && roots.allSatisfy(\.isTwin), results: results())
    }

    /// Выполняет работу над одним объектом и запоминает, появились ли при этом ошибки.
    private func track(_ root: Root, _ work: () throws -> Void) rethrows {
        let before = problems.count + hiddenProblems
        update { $0.currentSource = root.index }
        try work()
        if problems.count + hiddenProblems > before { root.hasProblem = true }
    }

    private func markVerified(_ root: Root) {
        root.isVerified = !root.hasProblem
        if unread.contains(root.index) { return }
        unverified[root.index, default: 1] -= root.isVerified ? 1 : 0
        if unverified[root.index] == 0 { update { $0.verifiedSources.insert(root.index) } }
    }

    private func notice(_ text: String) {
        if notices.count < 50 { notices.append(text) }
    }

    /// Где оказался каждый объект из задания.
    private func results() -> [String] {
        sources.indices.map { index in
            if let merge = merges.first(where: { $0.index == index }) { return merge.target }
            let path = roots.first { $0.index == index }?.final ?? ""
            return !path.isEmpty && FileOps.exists(path) ? path : ""
        }
    }

    private func note(_ problem: String) {
        if problems.count < 50 { problems.append(problem) } else { hiddenProblems += 1 }
    }

    /// Ошибка одного файла не прерывает всё задание, а потеря диска прерывает.
    private func note(_ error: Error, _ entry: String) throws {
        if error is Cancelled { throw error }
        if let error = error as? CopyError, error.isFatal { throw error }
        note("\(entry): \(error.localizedDescription)")
    }

    // MARK: 1. Список файлов

    private func scan() throws {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: destination.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw CopyError("Папка назначения не найдена")
        }
        let target = try FileOps.real(destination.path)
        folder = target
        for (index, url) in sources.enumerated() {
            let parent = try FileOps.real(url.standardizedFileURL.deletingLastPathComponent().path)
            let path = (parent as NSString).appendingPathComponent(url.standardizedFileURL.lastPathComponent)
            let root = Root(path, index, in: target)
            root.apply(choices[url])
            try track(root) { try list(root, "", try FileOps.safeInfo(path)) }
            if root.isFolder && FileOps.isInside(target, path) {
                throw CopyError("Нельзя поместить папку «\(url.lastPathComponent)» в неё саму")
            }
            if kind == .move && FileOps.isSame(parent, target) {
                throw CopyError("«\(url.lastPathComponent)» уже лежит в этой папке")
            }
            if root.hasProblem { unread.insert(index) }
            roots.append(root)
        }
        guard !roots.isEmpty else { throw CopyError("Нечего копировать") }
        countWork()
    }

    private func countWork() {
        let work = roots.filter { !$0.isIdle }
        unverified = Dictionary(work.map { ($0.index, 1) }, uniquingKeysWith: +)
        update { state in
            state.filesTotal = work.reduce(0) { $0 + $1.entries.lazy.filter { $0.kind != .folder }.count }
            state.bytesTotal = work.reduce(0) { $0 + $1.entries.reduce(0) { $0 + $1.size } }
        }
    }

    // MARK: Сравнение с тем, что уже есть

    /// Сравнивает занятые имена с источником, спрашивает о различиях и раскладывает слияние на обычные части.
    private func compareAndAsk() throws {
        let taken = roots.filter { root in
            let path = root.folder + "/" + FileOps.name(root.source)
            // Копия рядом с оригиналом просто получает номер, как в Finder.
            return FileOps.exists(path) && !FileOps.isSame((root.source as NSString).deletingLastPathComponent, root.folder) && !isNested(root, path)
        }.filter { root in
            guard let choice = choices[sources[root.index]] else { return onConflict != nil }
            if case .merge = choice { return true }
            return false
        }
        guard !taken.isEmpty else { return }

        let comparisons = taken.map { Comparison(source: $0.source, entries: $0.entries, target: $0.folder + "/" + FileOps.name($0.source)) }
        update { state in
            state.phase = .comparing
            state.verifyDone = 0
            state.verifyTotal = comparisons.reduce(0) { $0 + $1.bytesToHash }
        }
        for (root, comparison) in zip(taken, comparisons) {
            try checkpoint()
            update {
                $0.currentSource = root.index
                $0.currentFile = root.name
            }
            try comparison.hash(tick: tickVerify)
        }

        var questions: [(Root, Comparison, Conflict.Kind)] = []
        for (root, comparison) in zip(taken, comparisons) {
            let whole = comparison.items.first { $0.range.lowerBound == 0 }
            if whole?.state == .clash {
                notice("\(root.name): в папке лежит объект другого вида с таким именем, новый сохранён рядом")
                root.isSettled = true
            } else if whole?.state == .same || (whole == nil && comparison.difference.isIdentical) {
                becomeTwin(root, comparison)
            } else if whole?.state != .missing {
                root.old = whole?.old
                questions.append((root, comparison, comparison.isMergeable ? .folder : root.isFolder ? .package : .file))
            }
        }
        var forAll: [Conflict.Kind: ConflictChoice] = [:]
        for (index, (root, comparison, conflictKind)) in questions.enumerated() {
            let path = root.folder + "/" + root.name
            var choice = choices[sources[root.index]] ?? forAll[conflictKind]
            if choice == nil {
                try checkpoint()
                let left = questions[index...].lazy.filter { $0.2 == conflictKind }.count
                guard let answer = onConflict?(Conflict(
                    job: kind, source: URL(fileURLWithPath: root.source), existing: URL(fileURLWithPath: path), kind: conflictKind,
                    difference: root.isFolder ? comparison.difference : nil, left: left, isLate: false)) else { throw Cancelled() }
                choice = answer.choice
                if answer.isForAll {
                    // Имя для одного объекта другим не подходит: они получат номера.
                    if case .rename = answer.choice { forAll[conflictKind] = .rename("") } else { forAll[conflictKind] = answer.choice }
                }
            }
            if case .merge(let rule) = choice {
                if conflictKind == .folder { split(root, comparison, rule) }
            } else {
                root.apply(choice)
            }
        }
        countWork()
        update { state in
            for index in sources.indices where !unread.contains(index) {
                let mine = roots.filter { $0.index == index }
                if mine.allSatisfy(\.isTwin) { state.verifiedSources.insert(index) }
                if mine.allSatisfy(\.isTwin) && !merges.contains(where: { $0.index == index }) { state.sameSources.insert(index) }
            }
        }
    }

    /// Источник внутри того, что лежит под этим именем, или наоборот. Такое не сливаем и не заменяем, новый получает номер.
    private func isNested(_ root: Root, _ path: String) -> Bool {
        // Сам объект не в счёт: второе имя того же файла – это не вложенность, его узнаёт сравнение.
        FileOps.isInside((root.source as NSString).deletingLastPathComponent, path)
            || FileOps.isInside((path as NSString).deletingLastPathComponent, root.source)
    }

    private func becomeTwin(_ root: Root, _ comparison: Comparison) {
        root.isTwin = true
        root.isVerified = true
        root.final = root.folder + "/" + root.name
        root.twins = comparison.items
    }

    /// Раскладывает слияние на части: каждая недостающая часть – обычный объект со своей папкой назначения.
    private func split(_ root: Root, _ comparison: Comparison, _ rule: DifferentFiles) {
        var parts: [Root] = [], left = 0
        for item in comparison.items {
            let entries = Array(root.entries[item.range]), first = entries[0]
            let isLeft = rule == .keepOld && item.state != .same && item.state != .missing
            if isLeft {
                left += 1
                continue
            }
            let part = Root(root.source + "/" + first.relative, root.index, in: (item.target as NSString).deletingLastPathComponent)
            part.isPart = true
            part.entries = entries.map { entry in
                let new = Entry(entry.path(inside: first) ?? "", entry.kind, entry.info)
                (new.sourceHash, new.copyHash, new.twin) = (entry.sourceHash, entry.copyHash, entry.twin)
                return new
            }
            switch item.state {
            case .same:
                part.isTwin = true
                part.isVerified = true
                part.final = item.target
                part.twins = [item]
            case .missing: part.wasFree = true
            case .different:
                part.isReplacing = rule == .replaceOld
                part.old = item.old
            case .clash: break
            }
            parts.append(part)
        }
        if left > 0 { notice("\(root.name): оставлены прежние файлы, которые отличаются: \(left)") }
        merges.append(Merge(index: root.index, source: root.source, target: root.folder + "/" + root.name, entries: root.entries, left: left))
        let place = roots.firstIndex { $0 === root }!
        roots.replaceSubrange(place...place, with: parts)
    }

    private func list(_ root: Root, _ relative: String, _ info: stat) throws {
        try checkpoint()
        let path = relative.isEmpty ? root.source : root.source + "/" + relative
        switch info.st_mode & S_IFMT {
        case S_IFREG: root.entries.append(Entry(relative, .file, info))
        case S_IFLNK: root.entries.append(Entry(relative, .link, info))
        case S_IFDIR:
            root.entries.append(Entry(relative, .folder, info))
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: path).sorted() } catch {
                note("\(FileOps.name(path)): не удалось открыть папку")
                return
            }
            let all = Set(names)
            let hasSidecars =
                names.contains { $0.hasPrefix("._") }
                && (FileOps.usesSidecars(path) || FileOps.usesSidecars(destination.path))
            for name in names {
                // «._имя» – это атрибуты соседнего файла, они копируются вместе с ним.
                if hasSidecars && name.hasPrefix("._") && all.contains(String(name.dropFirst(2))) { continue }
                let child = relative.isEmpty ? name : relative + "/" + name
                do { try list(root, child, try FileOps.safeInfo(path + "/" + name)) } catch { try note(error, name) }
            }
        default: note("\(FileOps.name(path)): это не файл и не папка, пропущено")
        }
    }

    private func planTargets() throws {
        let place = try FileOps.info(folder), canClone = FileOps.fileSystem(folder) == "apfs"
        var needed: Int64 = 0
        for root in roots {
            let isSameDisk = root.entries[0].info.st_dev == place.st_dev
            root.isRenamed = isSameDisk && kind == .move && !root.isIdle
            if !root.isIdle && !root.isRenamed && !(isSameDisk && canClone) { needed += root.entries.reduce(0) { $0 + $1.size } }
        }
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        if needed > 0, let values = try? destination.resourceValues(forKeys: keys) {
            let free = max(values.volumeAvailableCapacityForImportantUsage ?? 0, Int64(values.volumeAvailableCapacity ?? 0))
            if free > 0 && needed > free {
                let format = { (bytes: Int64) in ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
                throw CopyError("Не хватает места: нужно \(format(needed)), свободно \(format(free))", isFatal: true)
            }
        }
    }

    // MARK: Перемещение внутри одного диска

    private func files(renamed: Bool) -> [(Root, Entry)] {
        roots.filter { $0.isRenamed == renamed && !$0.isIdle }
            .flatMap { root in root.entries.filter { $0.kind == .file }.map { (root, $0) } }
    }

    private func size(_ files: [(Root, Entry)]) -> Int64 { files.reduce(0) { $0 + $1.1.size } }

    private func tickVerify(_ count: Int) throws {
        try checkpoint()
        update { $0.verifyDone += Int64(count) }
    }

    /// Суммы «до». Пока они считаются, на диске ничего не меняется.
    private func hashBeforeRename() throws {
        let files = files(renamed: true)
        guard roots.contains(where: \.isRenamed) else { return }
        let isAlone = roots.allSatisfy { $0.isRenamed || $0.isIdle }
        update { state in
            state.phase = .verifying
            state.verifyDone = 0
            // Если копировать больше нечего, суммы «до» и «после» идут одним ходом проверки.
            state.verifyTotal = size(files) * (isAlone ? 2 : 1)
        }
        for root in roots where root.isRenamed {
            try track(root) {
                for entry in root.entries where entry.kind == .file {
                    try checkpoint()
                    let path = root.path(entry, in: root.source)
                    update { $0.currentFile = FileOps.name(path) }
                    do { entry.sourceHash = try FileOps.hash(path, tick: tickVerify) } catch {
                        try note(error, FileOps.name(path))
                        root.isSkipped = true
                    }
                }
            }
        }
        for root in roots where root.isRenamed {
            if root.isSkipped { note("\(FileOps.name(root.source)): оставлено на прежнем месте, не все файлы прочитались") }
            update { state in
                state.filesDone += root.entries.lazy.filter { $0.kind != .folder }.count
                state.bytesDone += root.entries.reduce(0) { $0 + $1.size }
            }
        }
    }

    /// Суммы «после». Файлы здесь никогда не удаляются, даже если сумма не совпала.
    private func hashAfterRename() throws {
        for root in roots where root.isRenamed && !root.isIdle {
            try track(root) {
                for entry in root.entries where entry.kind == .file {
                    try checkpoint()
                    let path = root.path(entry, in: root.final)
                    update { $0.currentFile = FileOps.name(path) }
                    do {
                        entry.copyHash = try FileOps.hash(path, tick: tickVerify)
                        if entry.copyHash != entry.sourceHash { throw CopyError("хэш-сумма после перемещения не совпала") }
                    } catch { try note(error, FileOps.name(path)) }
                }
            }
            markVerified(root)
        }
    }

    // MARK: Замена объекта с тем же именем

    /// Во время сравнения имя было свободно, а теперь занято: чужой файл не трогаем, новый получит номер.
    private func noticeIfTaken(_ root: Root) {
        if root.wasFree && FileOps.exists(root.folder + "/" + root.name) {
            notice("\(root.name): имя уже занял другой файл, сохранены оба")
        }
    }

    private func isBlocked(_ root: Root) -> Bool {
        let path = root.folder + "/" + root.name
        // Копия рядом с оригиналом просто получает номер.
        return !root.isReplacing && path != root.source && FileOps.exists(path)
    }

    /// Перед самым появлением копий: если имя за это время заняли, спрашивает ещё раз.
    private func askLateConflicts() throws {
        guard let onConflict else { return }
        for root in roots where !root.isIdle && !root.isPart && !root.isSettled {
            while isBlocked(root) {
                try checkpoint()
                let path = root.folder + "/" + root.name
                root.old = (try? FileOps.safeInfo(path)).map(Fingerprint.init)
                guard let answer = onConflict(Conflict(
                    job: kind, source: URL(fileURLWithPath: root.source), existing: URL(fileURLWithPath: path),
                    kind: root.isFolder ? .package : .file, difference: nil, left: 1, isLate: true)) else { throw Cancelled() }
                root.apply(answer.choice)
                if root.isSettled { break }
                if root.isDeclined { break }
            }
        }
        for root in roots where root.isDeclined && !root.partial.isEmpty {
            try? FileManager.default.removeItem(atPath: root.partial)
        }
    }

    /// Освобождает имя для нового объекта: прежний откладывается рядом, в папку «Имя.заменяется».
    private func setAside(_ root: Root) throws {
        let path = root.folder + "/" + root.name
        guard root.isReplacing, root.aside.isEmpty, let old = try? FileOps.safeInfo(path) else { return }
        if let expected = root.old, expected != Fingerprint(old) {
            return notice("\(root.name): прежний файл изменился после сравнения, поэтому сохранены оба")
        }
        // Прежним может оказаться сам источник, папка, в которой он лежит, или то, что положило это же задание.
        let isSame = { (other: String) in
            guard let info = try? FileOps.info(other) else { return false }
            return info.st_dev == old.st_dev && info.st_ino == old.st_ino
        }
        if roots.contains(where: { !$0.final.isEmpty && isSame($0.final) }) { return }
        for other in roots {
            var place = other.source
            while place != "/" && !place.isEmpty {
                if isSame(place) { return note("\(root.name): прежний объект не заменён, в нём лежит источник") }
                place = (place as NSString).deletingLastPathComponent
            }
        }
        let box = FileOps.freePath(in: root.folder, name: String(root.name.prefix(100)) + Self.asideSuffix, isFolder: true)
        try FileOps.makeFolder(box)
        do {
            guard try FileOps.renameExclusive(path, box + "/" + root.name) else { throw CopyError("не удалось заменить «\(root.name)»") }
        } catch {
            FileOps.remove(box, isFolder: true)
            throw error
        }
        root.aside = box + "/" + root.name
        // Файл могли подменить в последний миг: тогда возвращаем его и сохраняем оба.
        let moved = try? FileOps.safeInfo(root.aside)
        guard let moved, moved.st_ino == old.st_ino, moved.st_size == old.st_size, isUnchanged(moved, old) else {
            putBack(root)
            return notice("\(root.name): прежний файл изменился во время замены, поэтому сохранены оба")
        }
    }

    private func putBack(_ root: Root) {
        guard !root.aside.isEmpty else { return }
        while true {
            let path = FileOps.freePath(in: root.folder, name: root.name, isFolder: FileOps.isFolder(root.aside))
            guard let isMoved = try? FileOps.renameExclusive(root.aside, path) else {
                return note("\(root.name): прежний объект лежит в «\(root.aside)»")
            }
            if isMoved { break }
        }
        FileOps.remove((root.aside as NSString).deletingLastPathComponent, isFolder: true)
        root.aside = ""
    }

    /// Новые объекты проверены и стоят на месте: прежние уходят в Корзину. Если не вышло, прежний остаётся рядом под другим именем.
    private func settleAsides() {
        for root in roots where !root.aside.isEmpty {
            if !root.hasProblem && !root.final.isEmpty {
                // Нет Корзины: прежний объект остаётся рядом, об этом человека предупредил вопрос.
                if !hasTrash(URL(fileURLWithPath: root.folder)) {
                    putBack(root)
                    continue
                }
                do {
                    try trash(URL(fileURLWithPath: root.aside))
                    FileOps.remove((root.aside as NSString).deletingLastPathComponent, isFolder: true)
                    root.aside = ""
                    continue
                } catch { note("\(root.name): прежний объект не удалось убрать в Корзину, он оставлен рядом") }
            } else {
                note("\(root.name): прежний объект оставлен рядом, новый скопировался с ошибками")
            }
            putBack(root)
        }
    }

    /// Отмена или сбой: возвращает переименованное на прежнее место. Возвращает false, если вернуть удалось не всё.
    private func undoRenames() -> Bool {
        var isUndone = true
        for root in roots where root.isRenamed && !root.final.isEmpty {
            if (try? FileOps.renameExclusive(root.final, root.source)) == true {
                root.final = ""
                putBack(root)
            } else {
                note("\(FileOps.name(root.source)): не удалось вернуть на прежнее место, лежит в «\(root.final)»")
                isUndone = false
            }
        }
        for root in roots where !root.aside.isEmpty && root.final.isEmpty { putBack(root) }
        return isUndone
    }

    /// Перемещение внутри одного диска – это смена адреса файла, сами данные остаются на месте.
    private func renameWhatStaysOnDisk() throws {
        for root in roots where root.isRenamed && !root.isIdle {
            try setAside(root)
            noticeIfTaken(root)
            while true {
                let path = FileOps.freePath(in: root.folder, name: root.name, isFolder: root.isFolder)
                if try FileOps.renameExclusive(root.source, path) {
                    root.final = path
                    break
                }
            }
        }
        let renamed = roots.filter { $0.isRenamed && !$0.final.isEmpty }
        if !renamed.isEmpty { afterRename?(renamed.map(\.final)) }
    }

    // MARK: 2. Копирование

    private func copyAll() throws {
        guard roots.contains(where: { !$0.isRenamed && !$0.isIdle }) else { return }
        update { $0.phase = .copying }
        for root in roots where !root.isRenamed && !root.isIdle {
            try track(root) {
                var folders: [String: String] = [:]
                let name = String(FileOps.name(root.source).prefix(100)) + Self.partialSuffix
                root.partial = FileOps.freePath(in: root.folder, name: name, isFolder: true)
                for entry in root.entries {
                    try checkpoint()
                    let source = root.path(entry, in: root.source)
                    // Диск назначения мог слить два имени в одно: второй файл сохраняем под номером, а не поверх первого.
                    if !entry.relative.isEmpty { settleName(entry, in: root, &folders) }
                    let target = root.copyPath(entry, in: root.partial)
                    do { try copy(entry, source, target) } catch {
                        try note(error, FileOps.name(source))
                        // Папка целиком не создалась: её содержимое копировать некуда, переходим к следующему объекту.
                        if entry.kind == .folder && entry.relative.isEmpty { break }
                    }
                    if entry.kind != .folder { update { $0.filesDone += 1 } }
                }
            }
        }
    }

    private func settleName(_ entry: Entry, in root: Root, _ folders: inout [String: String]) {
        let parent = (entry.relative as NSString).deletingLastPathComponent
        let base = folders[parent] ?? parent
        entry.copyRelative = base.isEmpty ? entry.name : base + "/" + entry.name
        let path = root.copyPath(entry, in: root.partial)
        if FileOps.exists(path) {
            let new = FileOps.name(FileOps.freePath(in: (path as NSString).deletingLastPathComponent, name: entry.name, isFolder: entry.kind == .folder))
            entry.copyRelative = base.isEmpty ? new : base + "/" + new
            notice("\(entry.name): на этом диске имя совпало с соседним, сохранено как «\(new)»")
        }
        if entry.kind == .folder && entry.copyRelative != entry.relative { folders[entry.relative] = entry.copyRelative }
    }

    private func copy(_ entry: Entry, _ source: String, _ target: String) throws {
        switch entry.kind {
        case .folder:
            try FileOps.makeFolder(target)
            entry.isCopied = true
        case .link:
            try FileOps.copyLink(from: source, to: target)
            FileOps.applyModeAndDates(entry.info, to: target)
            entry.isCopied = true
        case .file:
            update { $0.currentFile = FileOps.name(source) }
            if entry.size > 0 && FileOps.clone(from: source, to: target) {
                update { $0.bytesDone += entry.size }
            } else {
                try writeCopy(entry, source, target)
            }
            entry.isCopied = true
        }
    }

    private func writeCopy(_ entry: Entry, _ source: String, _ target: String) throws {
        var counted: Int64 = 0
        do {
            entry.sourceHash = try FileOps.copyData(from: source, to: target) { count in
                try checkpoint()
                counted += Int64(count)
                if count > 0 { update { $0.bytesDone += Int64(count) } }
            }
            let now = try FileOps.safeInfo(source)
            guard isUnchanged(now, entry.info) else { throw CopyError("файл изменился во время копирования") }
        } catch {
            FileOps.remove(target)
            // Незаписанный файл всё равно считаем пройденным, иначе остаток не дойдёт до нуля.
            update { $0.bytesDone += entry.size - counted }
            throw error
        }
        copyAttributes(source, target)
        FileOps.applyModeAndDates(entry.info, to: target)
    }

    /// Переносит дополнительные атрибуты. Потеря попадает в список ошибок, поэтому при перемещении оригиналы останутся.
    private func copyAttributes(_ source: String, _ target: String) {
        FileOps.copyAttributes(from: source, to: target)
        beforeAttributeCheck?(target)
        let problem: String
        do {
            let missing = try FileOps.missingAttributes(from: source, to: target)
            if missing.isEmpty { return }
            problem = "не перенеслись дополнительные атрибуты (\(missing.joined(separator: ", ")))"
        } catch { problem = error.localizedDescription }
        note("\(FileOps.name(source)): \(problem)")
    }

    private func isUnchanged(_ now: stat, _ before: stat) -> Bool {
        now.st_size == before.st_size && now.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec
            && now.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec
    }

    // MARK: 3. Проверка

    private func verifyAll() throws {
        let copied = roots.filter { !$0.isRenamed && !$0.isIdle }
        guard !copied.isEmpty else { return }
        beforeVerify?(copied.map(\.partial))
        let files = copied.flatMap { root in root.entries.filter { $0.kind == .file && $0.isCopied }.map { (root, $0) } }
        update { state in
            state.phase = .verifying
            state.verifyTotal = files.reduce(0) { $0 + $1.1.size * ($1.1.sourceHash == nil ? 2 : 1) } + size(self.files(renamed: true))
            state.verifyDone = 0
        }
        copied.forEach { FileOps.flushDrive($0.partial) }

        for root in roots where !root.isRenamed && !root.isIdle {
            try track(root) {
                for entry in root.entries where entry.kind == .file && entry.isCopied {
                    try checkpoint()
                    let source = root.path(entry, in: root.source)
                    let target = root.copyPath(entry, in: root.partial)
                    update { $0.currentFile = FileOps.name(source) }
                    let tick = { (count: Int) throws in
                        try self.checkpoint()
                        self.update { $0.verifyDone += Int64(count) }
                    }
                    do {
                        if entry.sourceHash == nil { entry.sourceHash = try FileOps.hash(source, tick: tick) }
                        entry.copyHash = try FileOps.hash(target, tick: tick)
                        if entry.copyHash != entry.sourceHash {
                            // Одна повторная попытка: копируем файл заново и снова сверяем.
                            FileOps.remove(target)
                            do { try retry(entry, source, target) } catch {
                                // Недописанную или непроверенную копию не оставляем.
                                FileOps.remove(target)
                                entry.isCopied = false
                                entry.copyHash = nil
                                throw error
                            }
                        }
                    } catch { try note(error, FileOps.name(source)) }
                }
            }
            markVerified(root)
        }
    }

    private func retry(_ entry: Entry, _ source: String, _ target: String) throws {
        entry.sourceHash = try FileOps.copyData(from: source, to: target) { count in
            try checkpoint()
            if count > 0 { try duringRetry?(target, false) }
        }
        guard isUnchanged(try FileOps.safeInfo(source), entry.info) else { throw CopyError("файл изменился во время копирования") }
        copyAttributes(source, target)
        FileOps.applyModeAndDates(entry.info, to: target)
        entry.copyHash = try FileOps.hash(target) { _ in
            try checkpoint()
            try duringRetry?(target, true)
        }
        if entry.copyHash != entry.sourceHash { throw CopyError("хэш-сумма не совпала дважды, испорченная копия удалена") }
    }

    // MARK: 4. Завершение

    /// Свойства папок – с конца, когда внутри уже ничего не меняется.
    private func finishFolders(_ root: Root) {
        for entry in root.entries.reversed() where entry.kind == .folder && entry.isCopied {
            let target = root.copyPath(entry, in: root.partial)
            copyAttributes(root.path(entry, in: root.source), target)
            FileOps.applyModeAndDates(entry.info, to: target)
        }
    }

    private func publish() throws {
        for root in roots where !root.isRenamed && !root.isIdle && root.final.isEmpty {
            guard FileOps.exists(root.partial) else {
                // Готовая копия исчезла: диск отключили или её кто-то удалил. Оригиналы трогать нельзя.
                note("\(root.name): копия пропала до завершения, возможно, диск отключился")
                root.hasProblem = true
                continue
            }
            finishFolders(root)
            // Копию с ошибками на место прежнего не ставим.
            if !root.hasProblem { try setAside(root) }
            noticeIfTaken(root)
            while true {
                let path = FileOps.freePath(in: root.folder, name: root.name, isFolder: root.isFolder)
                if try FileOps.renameExclusive(root.partial, path) {
                    root.final = path
                    break
                }
            }
        }
    }

    /// Удаляет исходники. Сюда попадаем, только если совпали хэши всех файлов.
    private func deleteSources() {
        let copied = roots.filter { !$0.isRenamed && !$0.isIdle }
        copied.last.map { FileOps.flushDrive($0.folder) }
        for root in copied {
            for entry in root.entries where entry.kind != .folder {
                let path = root.path(entry, in: root.source)
                guard entry.isCopied, entry.kind == .link || (entry.copyHash != nil && entry.copyHash == entry.sourceHash),
                    let now = try? FileOps.safeInfo(path), isUnchanged(now, entry.info),
                    // Копия прямо сейчас стоит под своим именем: диск на месте.
                    !root.final.isEmpty, let copy = try? FileOps.safeInfo(root.copyPath(entry, in: root.final)), entry.kind == .link || copy.st_size == now.st_size
                else {
                    note("\(FileOps.name(path)): оригинал оставлен на месте, он или его копия изменились после копирования")
                    continue
                }
                if !FileOps.remove(path) { note("\(FileOps.name(path)): копия готова, но оригинал не удалось удалить") }
            }
            for entry in root.entries.reversed() where entry.kind == .folder {
                let path = root.path(entry, in: root.source)
                if FileOps.remove(path, isFolder: true) { continue }
                // Finder мог успеть создать свой служебный файл.
                if (try? FileManager.default.contentsOfDirectory(atPath: path)) == [".DS_Store"] {
                    FileOps.remove(path + "/.DS_Store")
                    if FileOps.remove(path, isFolder: true) { continue }
                }
                note("Папка \(FileOps.name(path)): копия готова, но оригинал не удалось удалить")
            }
        }
    }

    /// Удаляет оригиналы, точно такие же файлы которых уже лежат в назначении. Любое сомнение – оригинал остаётся.
    private func deleteTwins() {
        for root in roots where root.isTwin {
            for item in root.twins {
                guard !item.isSelf else {
                    notice("\(root.name): это тот же самый файл, он оставлен на месте")
                    continue
                }
                if item.state == .same { deleteTwin(root, item) }
            }
        }
    }

    private func deleteTwin(_ root: Root, _ item: Comparison.Item) {
        // Сначала проверяем всё, потом удаляем: пакет не должен остаться наполовину удалённым.
        let entries = root.twinEntries(item)
        let place = { (entry: Entry) in
            let rest = entry.path(inside: entries[0]) ?? ""
            return rest.isEmpty ? item.target : item.target + "/" + rest
        }
        var files: [String] = []
        for entry in entries where entry.kind != .folder {
            let source = root.path(entry, in: root.source), name = FileOps.name(source)
            if Comparison.isService(name) { continue }
            let target = place(entry)
            guard let mine = try? FileOps.safeInfo(source), let other = try? FileOps.safeInfo(target),
                Fingerprint(mine) == Fingerprint(entry.info), Fingerprint(other) == entry.twin, !(mine.st_dev == other.st_dev && mine.st_ino == other.st_ino),
                entry.kind == .link || (entry.sourceHash != nil && entry.sourceHash == entry.copyHash && mine.st_size == other.st_size)
            else { return notice("\(name): оригинал оставлен, файлы изменились после сравнения") }
            guard (try? FileOps.missingAttributes(from: source, to: target))?.isEmpty == true else {
                return notice("\(name): содержимое совпадает, но метки или другие атрибуты отличаются, поэтому оригинал оставлен")
            }
            files.append(source)
        }
        for path in files where !FileOps.remove(path) { note("\(FileOps.name(path)): такой же файл уже есть, но оригинал не удалось удалить") }
        removeFolders(entries.filter { $0.kind == .folder }.map { (root.path($0, in: root.source), place($0)) })
    }

    private func deleteEmptiedFolders() {
        for merge in merges {
            removeFolders(merge.entries.filter { $0.kind == .folder }.map { entry in
                let rest = entry.relative.isEmpty ? "" : "/" + entry.relative
                return (merge.source + rest, merge.target + rest)
            })
            if FileOps.exists(merge.source) { notice("\(FileOps.name(merge.source)): исходная папка осталась, в ней есть неперемещённые файлы") }
        }
        for root in roots where root.isTwin && root.isFolder && !root.isPart {
            removeFolders(root.entries.filter { $0.kind == .folder }.map { (root.path($0, in: root.source), root.path($0, in: root.final)) })
        }
    }

    /// Удаляет только пустые папки, начиная с вложенных. Служебный файл Finder пустоте не мешает.
    /// Папка с метками, которых нет у папки назначения, остаётся: вместе с ней пропали бы и метки.
    private func removeFolders(_ paths: [(source: String, target: String)]) {
        for (path, target) in paths.reversed() where FileOps.exists(path) {
            if FileOps.exists(target), (try? FileOps.missingAttributes(from: path, to: target))?.isEmpty != true {
                notice("\(FileOps.name(path)): у исходной папки свои метки или атрибуты, поэтому она оставлена")
                continue
            }
            if FileOps.remove(path, isFolder: true) { continue }
            if (try? FileManager.default.contentsOfDirectory(atPath: path)) == [".DS_Store"] {
                FileOps.remove(path + "/.DS_Store")
                FileOps.remove(path, isFolder: true)
            }
        }
    }

    /// Отмена или сбой. При слиянии уже проверенные новые файлы остаются, всё остальное возвращается как было.
    private func undo() -> Bool {
        var kept = 0
        for root in roots where root.isPart && !root.isTwin && !root.isRenamed {
            if root.final.isEmpty && root.isVerified && !root.isReplacing && !root.partial.isEmpty {
                finishFolders(root)
                let path = FileOps.freePath(in: root.folder, name: root.name, isFolder: root.isFolder)
                if (try? FileOps.renameExclusive(root.partial, path)) == true { root.final = path }
            }
            if !root.final.isEmpty { kept += root.entries.lazy.filter { $0.kind != .folder }.count }
        }
        removePartials()
        let isUndone = undoRenames()
        settleAsides()
        if !merges.isEmpty { notice(kept > 0 ? "Успели добавиться и остались в папке проверенные файлы: \(kept)" : "В папку ничего не добавлено") }
        return isUndone
    }

    private func removePartials() {
        for root in roots where !root.partial.isEmpty && root.final.isEmpty { try? FileManager.default.removeItem(atPath: root.partial) }
    }

    // MARK: Свойства для снимка

    private func fill(_ properties: inout ItemProperties, hash: KeyPath<Entry, Data?>) {
        let files = roots.flatMap { root in root.entries.filter { $0.kind == .file }.map { (root, $0) } }
        guard files.allSatisfy({ $0.1[keyPath: hash] != nil }), !files.isEmpty else { return }
        let hex = { (data: Data) in data.map { String(format: "%02x", $0) }.joined() }
        if files.count == 1 && files[0].1.relative.isEmpty {
            properties.hash = hex(files[0].1[keyPath: hash]!)
            return
        }
        properties.combinedFiles = files.count
        var total = SHA256()
        for (root, entry) in files {
            let line = "\(FileOps.name(root.source))/\(entry.relative)\u{0}\(hex(entry[keyPath: hash]!))\n"
            total.update(data: Data(line.utf8))
        }
        properties.hash = hex(Data(total.finalize()))
    }

    private func copyInfo() -> ItemProperties {
        var result = properties(paths: results().filter { !$0.isEmpty })
        fill(&result, hash: \.copyHash)
        return result
    }

    /// Считает свойства заново по тому, что лежит на диске.
    private func properties(paths: [String]) -> ItemProperties {
        var result = ItemProperties()
        guard let first = paths.first, let info = try? FileOps.info(first) else { return result }
        let url = URL(fileURLWithPath: first)
        result.name = paths.count > 1 ? "\(url.lastPathComponent) и ещё \(paths.count - 1)" : url.lastPathComponent
        result.path = paths.count > 1 ? url.deletingLastPathComponent().path : first
        let kind = try? url.resourceValues(forKeys: [.localizedTypeDescriptionKey, .volumeNameKey])
        result.type = paths.count > 1 ? "Объектов: \(paths.count)" : kind?.localizedTypeDescription ?? ""
        result.volume = kind?.volumeName ?? ""
        if paths.count == 1 {
            result.created = date(info.st_birthtimespec)
            result.modified = date(info.st_mtimespec)
        }
        for path in paths { count(path, &result, isRoot: true) }
        return result
    }

    private func count(_ path: String, _ result: inout ItemProperties, isRoot: Bool) {
        guard let info = try? FileOps.info(path) else { return }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            result.files += 1
            if info.st_mode & S_IFMT == S_IFREG { result.bytes += Int64(info.st_size) }
            return
        }
        if !isRoot { result.folders += 1 }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        let all = Set(names)
        let hasSidecars = names.contains { $0.hasPrefix("._") } && FileOps.usesSidecars(path)
        for name in names where !(hasSidecars && name.hasPrefix("._") && all.contains(String(name.dropFirst(2)))) {
            count(path + "/" + name, &result, isRoot: false)
        }
    }

    private func date(_ time: timespec) -> Date {
        Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
    }
}
