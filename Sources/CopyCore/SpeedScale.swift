import Foundation

/// Шкала слева от графика: круглый шаг и единица, подходящая к скорости.
public struct SpeedScale: Equatable, Sendable {
    /// Скорость у верхнего края графика, байт в секунду. По высоте помещается ровно четыре шага.
    public let top: Double
    public let unit: String
    /// Подписи снизу вверх: ноль и три линии сетки. У верхнего края стоит единица.
    public let labels: [String]

    public init(peak: Double) {
        let wanted = max(peak, 1_000) * 1.1 / 4
        var power = 1.0
        while power * 10 <= wanted { power *= 10 }
        let step = [1, 2, 2.5, 5, 10].map { $0 * power }.first { $0 >= wanted } ?? power * 10
        let (divider, unit): (Double, String) = step * 3 >= 1e9 ? (1e9, "ГБ/с") : step * 3 >= 1e6 ? (1e6, "МБ/с") : (1e3, "кБ/с")
        top = step * 4
        self.unit = unit
        labels = (0...3).map { line in
            let value = (step * Double(line) / divider * 100).rounded() / 100
            let text = value == value.rounded() ? String(Int(value)) : String(value)
            return text.replacingOccurrences(of: ".", with: ",")
        }
    }
}
