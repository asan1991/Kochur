import Foundation
import FetchKit
import UpdateKit

/// Помощник работает в песочнице: сеть ему можно, файлы нельзя. Скачанное он отдаёт программе через память.
final class Service: NSObject, FetchService, NSXPCListenerDelegate {
    func fetch(_ address: String, limit: Int, reply: @escaping (Data?, String?) -> Void) {
        guard let url = URL(string: address), limit > 0, limit <= 64 << 20 else { return reply(nil, "Адрес не разрешён") }
        Fetcher.fetch(url, limit: limit) { result in
            switch result {
            case .success(let data): reply(data, nil)
            case .failure(let error): reply(nil, error.message)
            }
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: FetchService.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }
}

let service = Service()
let listener = NSXPCListener.service()
listener.delegate = service
listener.resume()
