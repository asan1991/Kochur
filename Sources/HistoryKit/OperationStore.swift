import Foundation
import Observation

/// Одна строка истории копирования.
public struct Operation: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var date: Date
    public var isMove: Bool
    public var name: String
    /// Полные пути: где лежал объект, в какую папку его положили и где он оказался.
    public var source: String
    public var destination: String
    public var result: String?
    public var isGood: Bool
    /// Такой же объект уже лежал на месте.
    public var isSame: Bool

    public init(date: Date, isMove: Bool, name: String, source: String, destination: String, result: String?, isGood: Bool, isSame: Bool) {
        self.date = date
        self.isMove = isMove
        self.name = name
        self.source = source
        self.destination = destination
        self.result = result
        self.isGood = isGood
        self.isSame = isSame
    }
}

/// История копирования. Пути тоже личные, поэтому хранится так же, как буфер обмена: зашифрованной.
@MainActor
@Observable
public final class OperationStore {
    public nonisolated static let countLimit = 5000
    public private(set) var operations: [Operation] = []
    public private(set) var isMemoryOnly = false
    public var retention: Retention {
        didSet {
            guard retention != oldValue else { return }
            if retention.isStored { purge(); save() } else { vault.destroy() }
        }
    }
    @ObservationIgnored private let vault: Vault
    private static let file = "operations"

    public init(vault: Vault, retention: Retention, now: Date = Date()) {
        self.vault = vault
        self.retention = retention
        guard retention.isStored else {
            vault.destroy()
            return
        }
        do {
            if let data = try vault.load(Self.file) { operations = try JSONDecoder().decode([Operation].self, from: data) }
        } catch Vault.Failure.noKey { isMemoryOnly = true } catch { vault.destroy() }
        purge(now: now)
    }

    public func add(_ new: [Operation]) {
        operations.insert(contentsOf: new, at: 0)
        purge(now: new.first?.date ?? Date())
        save()
    }

    public func remove(_ id: UUID) {
        operations.removeAll { $0.id == id }
        save()
    }

    public func clear() {
        operations = []
        vault.destroy()
        isMemoryOnly = false
    }

    public func purge(now: Date = Date()) {
        let cutoff = retention.cutoff(now) ?? .distantPast
        let left = Array(operations.filter { $0.date >= cutoff }.prefix(Self.countLimit))
        if left.count != operations.count {
            operations = left
            save()
        }
    }

    private func save() {
        guard retention.isStored, !isMemoryOnly else { return }
        do { try vault.save(JSONEncoder().encode(operations), as: Self.file) } catch { isMemoryOnly = true }
    }
}
