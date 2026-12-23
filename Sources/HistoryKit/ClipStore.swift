import CryptoKit
import Foundation
import Observation

/// Одна запись истории буфера обмена. Полное содержимое лежит отдельно и читается, только когда запись выбрали.
public struct Clip: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case text, link, image, files }
    public var id = UUID()
    public var date: Date
    public var kind: Kind
    /// Начало текста, адрес, пути к файлам: для списка и поиска.
    public var preview: String
    public var thumbnail: Data?
    public var bytes: Int
    public var isPinned = false
    var digest: Data

    public init(date: Date, kind: Kind, preview: String, thumbnail: Data? = nil, content: [String: Data]) {
        self.date = date
        self.kind = kind
        self.preview = String(preview.prefix(2000))
        self.thumbnail = thumbnail
        bytes = content.reduce(0) { $0 + $1.value.count }
        var hash = SHA256()
        for key in content.keys.sorted() {
            hash.update(data: Data("\(key)\u{0}\(content[key]!.count)\u{0}".utf8))
            hash.update(data: content[key]!)
        }
        digest = Data(hash.finalize())
    }
}

/// История буфера обмена. На диске только зашифрованная; если ключа нет – только в памяти.
@MainActor
@Observable
public final class ClipStore {
    public nonisolated static let itemLimit = 10 << 20, totalLimit = 60 << 20, countLimit = 300

    public private(set) var clips: [Clip] = []
    /// Хранить на диске не вышло, история пропадёт при выходе.
    public private(set) var isMemoryOnly = false
    public var retention: Retention { didSet { if retention != oldValue { retentionChanged() } } }

    @ObservationIgnored private let vault: Vault
    @ObservationIgnored private var memory: [UUID: Data] = [:]
    @ObservationIgnored private var isOnDisk: Bool { retention.isStored && !isMemoryOnly }
    private static let index = "index"

    public init(vault: Vault, retention: Retention, now: Date = Date()) {
        self.vault = vault
        self.retention = retention
        guard retention.isStored else {
            vault.destroy()
            return
        }
        do {
            if let data = try vault.load(Self.index) { clips = try JSONDecoder().decode([Clip].self, from: data) }
        } catch Vault.Failure.noKey {
            isMemoryOnly = true
        } catch {
            // Файл повреждён или подменён: доверять ему нельзя, начинаем заново.
            vault.destroy()
        }
        let known = Set(clips.map(\.id.uuidString))
        if !isMemoryOnly { vault.names().filter { $0 != Self.index && !known.contains($0) }.forEach(vault.remove) }
        purge(now: now)
    }

    public func add(_ clip: Clip, _ content: [String: Data]) {
        guard clip.bytes > 0, clip.bytes <= Self.itemLimit else { return }
        var clip = clip
        // То же самое скопировали ещё раз: запись поднимается наверх, а не повторяется.
        if let old = clips.first(where: { $0.digest == clip.digest }) {
            clip.id = old.id
            clip.isPinned = old.isPinned
            clips.removeAll { $0.id == old.id }
        } else {
            guard let data = try? PropertyListEncoder.binary.encode(content) else { return }
            keep(data, clip.id)
        }
        clips.insert(clip, at: 0)
        purge(now: clip.date)
        saveIndex()
    }

    public func content(of id: UUID) -> [String: Data]? {
        guard let data = memory[id] ?? (try? vault.load(id.uuidString)) ?? nil else { return nil }
        return try? PropertyListDecoder().decode([String: Data].self, from: data)
    }

    /// Запись вставили: она снова первая.
    public func raise(_ id: UUID, now: Date = Date()) {
        guard let place = clips.firstIndex(where: { $0.id == id }) else { return }
        var clip = clips.remove(at: place)
        clip.date = now
        clips.insert(clip, at: 0)
        saveIndex()
    }

    public func togglePin(_ id: UUID) {
        guard let place = clips.firstIndex(where: { $0.id == id }) else { return }
        clips[place].isPinned.toggle()
        saveIndex()
    }

    public func remove(_ id: UUID) {
        clips.removeAll { $0.id == id }
        forget(id)
        saveIndex()
    }

    /// Стирает всё вместе с ключом, закреплённое тоже.
    public func clear() {
        clips = []
        memory = [:]
        vault.destroy()
        isMemoryOnly = false
    }

    /// Удаляет просроченное и лишнее. Закреплённые записи по сроку не удаляются.
    public func purge(now: Date = Date()) {
        var gone: [UUID] = []
        if let cutoff = retention.cutoff(now) { gone = clips.filter { !$0.isPinned && $0.date < cutoff }.map(\.id) }
        var total = 0, count = 0
        // Закреплённые занимают место первыми, потом новые.
        for clip in clips.filter(\.isPinned) + clips.filter({ !$0.isPinned }) where !gone.contains(clip.id) {
            total += clip.bytes
            count += 1
            if !clip.isPinned && (total > Self.totalLimit || count > Self.countLimit) {
                gone.append(clip.id)
                total -= clip.bytes
                count -= 1
            }
        }
        guard !gone.isEmpty else { return }
        clips.removeAll { gone.contains($0.id) }
        gone.forEach(forget)
        saveIndex()
    }

    private func keep(_ data: Data, _ id: UUID) {
        if isOnDisk {
            do { return try vault.save(data, as: id.uuidString) } catch { goToMemory() }
        }
        memory[id] = data
    }

    private func forget(_ id: UUID) {
        memory[id] = nil
        vault.remove(id.uuidString)
    }

    private func saveIndex() {
        guard isOnDisk else { return }
        do { try vault.save(JSONEncoder().encode(clips), as: Self.index) } catch { goToMemory() }
    }

    /// Диск или ключ недоступны: дальше только память. Открытым текстом ничего не пишется.
    private func goToMemory() {
        for clip in clips where memory[clip.id] == nil { memory[clip.id] = (try? vault.load(clip.id.uuidString)) ?? nil }
        isMemoryOnly = true
    }

    private func retentionChanged() {
        if retention.isStored {
            purge()
            guard !isMemoryOnly else { return }
            for (id, data) in memory {
                do { try vault.save(data, as: id.uuidString) } catch { return goToMemory() }
            }
            memory = [:]
            saveIndex()
        } else {
            for clip in clips where memory[clip.id] == nil { memory[clip.id] = (try? vault.load(clip.id.uuidString)) ?? nil }
            vault.destroy()
        }
    }
}

private extension PropertyListEncoder {
    static let binary: PropertyListEncoder = {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return encoder
    }()
}
