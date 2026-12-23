import Foundation

/// Разговор программы с помощником: адрес туда, содержимое обратно.
@objc public protocol FetchService {
    func fetch(_ address: String, limit: Int, reply: @escaping (Data?, String?) -> Void)
}

public struct UpdateError: Error, LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
