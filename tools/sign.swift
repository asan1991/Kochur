// Ключ обновлений. Команды: new – новый приватный ключ, public – публичный к нему, sign – подписать описание выпуска.
// Приватный ключ приходит через стандартный ввод и нигде не записывается.
import CryptoKit
import Foundation

let arguments = CommandLine.arguments
func key() -> Curve25519.Signing.PrivateKey {
    let text = (readLine() ?? "").trimmingCharacters(in: .whitespaces)
    guard let data = Data(base64Encoded: text), let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) else {
        FileHandle.standardError.write(Data("Ключ не читается\n".utf8))
        exit(1)
    }
    return key
}
switch arguments.count > 1 ? arguments[1] : "" {
case "new": print(Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString())
case "public": print(key().publicKey.rawRepresentation.base64EncodedString())
case "sign":
    let payload = try Data(contentsOf: URL(fileURLWithPath: arguments[2]))
    let envelope = ["payload": payload.base64EncodedString(), "signature": try key().signature(for: payload).base64EncodedString()]
    try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .prettyPrinted]).write(to: URL(fileURLWithPath: arguments[3]))
default: exit(2)
}
