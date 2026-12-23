import CoreGraphics

/// Где стоит окно: прилипание к краям, сдвиг клавишами и рост вниз вместе с очередью.
/// Координаты как в AppKit: ноль внизу экрана. `area` – часть экрана без строки меню и Dock.
public enum Placement {
    public enum Edge: Sendable { case left, right, top, bottom, center }

    /// Притягивает окно к краям и углам, если до них осталось не больше `distance`.
    public static func snap(_ frame: CGRect, in area: CGRect, distance: CGFloat = 12) -> CGRect {
        var result = frame
        if abs(frame.minX - area.minX) <= distance { result.origin.x = area.minX }
        else if abs(frame.maxX - area.maxX) <= distance { result.origin.x = area.maxX - frame.width }
        if abs(frame.maxY - area.maxY) <= distance { result.origin.y = area.maxY - frame.height }
        else if abs(frame.minY - area.minY) <= distance { result.origin.y = area.minY }
        return result
    }

    /// Ставит окно к краю экрана, размер не меняется.
    public static func move(_ frame: CGRect, to edge: Edge, in area: CGRect) -> CGRect {
        var result = frame
        switch edge {
        case .left: result.origin.x = area.minX
        case .right: result.origin.x = area.maxX - frame.width
        case .top: result.origin.y = area.maxY - frame.height
        case .bottom: result.origin.y = area.minY
        case .center: result.origin = CGPoint(x: (area.midX - frame.width / 2).rounded(), y: (area.midY - frame.height / 2).rounded())
        }
        return result
    }

    /// Новый размер. Верхний край остаётся на месте, окно растёт вниз, а у нижнего края экрана перестаёт расти.
    /// Окно, которое уже стоит на нижнем крае, растёт вверх. Меньше `minimum` по высоте не бывает.
    public static func resize(_ frame: CGRect, to size: CGSize, minimum: CGFloat, in area: CGRect) -> CGRect {
        var result = CGRect(x: frame.minX, y: 0, width: size.width, height: min(size.height, area.height))
        if abs(frame.maxX - area.maxX) <= 1 { result.origin.x = area.maxX - size.width }
        if abs(frame.minY - area.minY) <= 1 && abs(frame.maxY - area.maxY) > 1 {
            result.origin.y = area.minY
        } else {
            result.size.height = min(result.height, max(minimum, frame.maxY - area.minY))
            result.origin.y = max(area.minY, frame.maxY - result.height)
        }
        result.origin.x = max(area.minX, min(result.minX, area.maxX - result.width))
        return result
    }
}
