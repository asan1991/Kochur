import Foundation
import UpdateKit

/// Скачивает один файл в память. Проверяет и первый адрес, и каждое перенаправление, и размер.
public final class Fetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let done: (Result<Data, UpdateError>) -> Void
    private var data = Data()
    private var failure: UpdateError?

    private init(limit: Int, done: @escaping (Result<Data, UpdateError>) -> Void) {
        self.limit = limit
        self.done = done
    }

    public static func fetch(_ url: URL, limit: Int, protocols: [AnyClass] = [], done: @escaping (Result<Data, UpdateError>) -> Void) {
        guard AllowedAddress.isAllowed(url, isRedirect: false) else { return done(.failure(UpdateError("Адрес не разрешён"))) }
        // Без кэша, куки и сохранённых паролей.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        configuration.httpAdditionalHeaders = ["User-Agent": "Kochur"]
        if !protocols.isEmpty { configuration.protocolClasses = protocols }
        let session = URLSession(configuration: configuration, delegate: Fetcher(limit: limit, done: done), delegateQueue: nil)
        session.dataTask(with: url).resume()
        session.finishTasksAndInvalidate()
    }

    public func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let url = request.url, AllowedAddress.isAllowed(url, isRedirect: true) { return completionHandler(request) }
        failure = UpdateError("Перенаправление на посторонний адрес")
        completionHandler(nil)
        task.cancel()
    }

    public func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if (response as? HTTPURLResponse)?.statusCode != 200 { failure = failure ?? UpdateError("GitHub не отдал файл") }
        if response.expectedContentLength > Int64(limit) { failure = failure ?? UpdateError("Файл больше, чем должен быть") }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard data.count + chunk.count <= limit else {
            failure = failure ?? UpdateError("Файл больше, чем должен быть")
            return dataTask.cancel()
        }
        data.append(chunk)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let failure { return done(.failure(failure)) }
        if error != nil { return done(.failure(UpdateError("Нет связи с GitHub"))) }
        done(.success(data))
    }
}
