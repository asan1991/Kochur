import Foundation

/// Куда можно обращаться. Всё, чего здесь нет, запрещено.
public enum AllowedAddress {
    public static let repository = "/asan1991/Kochur/"
    static let assetHosts: Set<String> = ["objects.githubusercontent.com", "release-assets.githubusercontent.com"]

    #if LOCAL_FEED
    // Только для проверки обновлений на своём Mac. В обычную сборку этот адрес не попадает.
    public static let manifest = URL(string: "http://127.0.0.1:8765/update.json")!
    public static func asset(version: Version, name: String) -> URL? { URL(string: "http://127.0.0.1:8765/\(name)") }
    #else
    public static let manifest = URL(string: "https://raw.githubusercontent.com\(repository)main/update.json")!
    public static func asset(version: Version, name: String) -> URL? {
        guard name.wholeMatch(of: #/[A-Za-z0-9.\-]+/#) != nil else { return nil }
        return URL(string: "https://github.com\(repository)releases/download/v\(version)/\(name)")
    }
    #endif

    /// `isRedirect` – адрес, на который перенаправил сам GitHub: файлы выпусков лежат на его отдельных узлах.
    public static func isAllowed(_ url: URL, isRedirect: Bool) -> Bool {
        #if LOCAL_FEED
        if url.scheme == "http" && url.host() == "127.0.0.1" && url.port == 8765 { return true }
        #endif
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true), parts.scheme == "https",
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443, let host = parts.host else { return false }
        if assetHosts.contains(host) { return isRedirect }
        // «..» и закодированные символы могли бы вывести за пределы репозитория.
        let path = parts.percentEncodedPath
        guard !path.contains("%"), !path.contains("//"), !path.split(separator: "/").contains("..") else { return false }
        switch host {
        case "raw.githubusercontent.com": return path.hasPrefix(repository)
        case "github.com": return path.hasPrefix(repository + "releases/download/")
        default: return false
        }
    }
}
