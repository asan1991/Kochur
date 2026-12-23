import Foundation

/// Сколько хранить историю.
public enum Retention: String, CaseIterable, Codable, Sendable, Identifiable {
    case untilQuit, hour, day, week, month, forever
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .untilQuit: return "До выхода из программы"
        case .hour: return "Час"
        case .day: return "День"
        case .week: return "Неделя"
        case .month: return "Месяц"
        case .forever: return "Не удалять"
        }
    }

    /// Записи старше этого времени удаляются.
    public func cutoff(_ now: Date) -> Date? {
        switch self {
        case .untilQuit, .forever: return nil
        case .hour: return now.addingTimeInterval(-3600)
        case .day: return now.addingTimeInterval(-86_400)
        case .week: return now.addingTimeInterval(-7 * 86_400)
        case .month: return now.addingTimeInterval(-30 * 86_400)
        }
    }

    public var isStored: Bool { self != .untilQuit }
}
