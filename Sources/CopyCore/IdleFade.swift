/// Когда окно бледнеет.
public enum IdleFade {
    /// `isFresh` – окно только что открыли, и человеку нужно время его прочитать.
    public static func opacity(isBusy: Bool, isInside: Bool, isFresh: Bool, setting: Double) -> Double {
        isBusy || isInside || isFresh ? 1 : setting
    }
}
