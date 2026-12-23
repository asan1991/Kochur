import CryptoKit
import Foundation
import Testing
@testable import FetchKit
@testable import UpdateKit

@Suite struct AddressTests {
    private func allowed(_ text: String, redirect: Bool = false) -> Bool { AllowedAddress.isAllowed(URL(string: text)!, isRedirect: redirect) }

    @Test func onlyOwnRepositoryIsAllowed() {
        #expect(AllowedAddress.isAllowed(AllowedAddress.manifest, isRedirect: false))
        #expect(allowed("https://github.com/asan1991/Kochur/releases/download/v1.0.1/Kochur-1.0.1.zip"))
        for bad in [
            "http://github.com/asan1991/Kochur/releases/download/v1/a.zip", "https://github.com/other/Kochur/releases/download/v1/a.zip",
            "https://github.com/asan1991/Kochur-evil/releases/download/v1/a.zip", "https://github.com/asan1991/Kochur/releases/download/../../../x/a.zip",
            "https://github.com/asan1991/Kochur/releases/download/%2e%2e/a.zip", "https://github.com.evil.com/asan1991/Kochur/releases/download/v1/a.zip",
            "https://github.com@evil.com/asan1991/Kochur/releases/download/v1/a.zip", "https://github.com:8443/asan1991/Kochur/releases/download/v1/a.zip",
            "https://api.github.com/repos/asan1991/Kochur", "https://example.com/", "file:///etc/passwd", "https://github.com/asan1991/Kochur/settings",
        ] {
            #expect(!allowed(bad) && !allowed(bad, redirect: true), "\(bad)")
        }
    }

    @Test func assetHostsOnlyAfterRedirect() {
        let url = "https://release-assets.githubusercontent.com/github-production-release-asset/1/2?sig=a%2Fb"
        #expect(allowed(url, redirect: true) && !allowed(url))
        #expect(!allowed("https://gist.githubusercontent.com/a", redirect: true))
    }

    @Test func assetNamesCannotEscape() {
        let version = Version("1.0.1")!
        #expect(AllowedAddress.asset(version: version, name: "Kochur-1.0.1.zip")?.absoluteString.hasSuffix("/v1.0.1/Kochur-1.0.1.zip") == true)
        #expect(AllowedAddress.asset(version: version, name: "../../x.zip") == nil)
    }
}

/// Поддельный сервер внутри теста: сеть не используется.
private final class FakeServer: URLProtocol {
    nonisolated(unsafe) static var redirect: String?
    nonisolated(unsafe) static var asked: [String] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.asked.append(request.url!.host()!)
        if let target = Self.redirect, request.url!.host() == "github.com" {
            let answer = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil, headerFields: ["Location": target])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: target)!), redirectResponse: answer)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 7, count: 100))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized) struct FetchTests {
    private let file = URL(string: "https://github.com/asan1991/Kochur/releases/download/v1.0.1/a.zip")!
    private func fetch(_ url: URL, limit: Int = 1000, redirect: String?) async -> Result<Data, UpdateError> {
        FakeServer.redirect = redirect
        FakeServer.asked = []
        return await withCheckedContinuation { continuation in
            Fetcher.fetch(url, limit: limit, protocols: [FakeServer.self]) { continuation.resume(returning: $0) }
        }
    }

    @Test func followsOnlyGitHubRedirects() async throws {
        #expect(try await fetch(file, redirect: "https://release-assets.githubusercontent.com/x").get().count == 100)
        let bad = await fetch(file, redirect: "https://evil.example/x")
        #expect(bad == .failure(UpdateError("Перенаправление на посторонний адрес")))
        #expect(!FakeServer.asked.contains("evil.example"))
    }

    @Test func refusesForeignAddressAndOversize() async {
        let foreign = await fetch(URL(string: "https://evil.example/x")!, redirect: nil)
        #expect(foreign == .failure(UpdateError("Адрес не разрешён")) && FakeServer.asked.isEmpty)
        let big = await fetch(file, limit: 50, redirect: nil)
        #expect(big == .failure(UpdateError("Файл больше, чем должен быть")))
    }
}

@Suite struct ManifestTests {
    private func envelope(_ version: String, key: Curve25519.Signing.PrivateKey, tamper: Bool = false) throws -> Data {
        var payload = Data(#"{"version":"\#(version)","minimumSystem":"15.0.0","archive":{"name":"a.zip","size":3,"sha256":"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"},"patches":[{"name":"p.zip","size":1,"sha256":"","from":"1.0.0"}]}"#.utf8)
        let signature = try key.signature(for: payload)
        if tamper { payload = Data(String(decoding: payload, as: UTF8.self).replacingOccurrences(of: "a.zip", with: "b.zip").utf8) }
        return try JSONEncoder().encode(["payload": payload, "signature": signature])
    }

    @Test func signatureIsRequired() throws {
        let key = Curve25519.Signing.PrivateKey(), other = Curve25519.Signing.PrivateKey()
        #expect(try Manifest.open(envelope("1.0.1", key: key), key: key.publicKey).version == Version("1.0.1"))
        let wrong = UpdateError("Подпись обновления неверна")
        #expect(throws: wrong) { try Manifest.open(envelope("1.0.1", key: other), key: key.publicKey) }
        #expect(throws: wrong) { try Manifest.open(envelope("1.0.1", key: key, tamper: true), key: key.publicKey) }
        #expect(throws: UpdateError.self) { try Manifest.open(Data("мусор".utf8), key: key.publicKey) }
    }

    @Test func replacedArchiveIsRefused() throws {
        let key = Curve25519.Signing.PrivateKey()
        let manifest = try Manifest.open(envelope("1.0.1", key: key), key: key.publicKey)
        try manifest.archive.check(Data("abc".utf8))
        #expect(throws: UpdateError.self) { try manifest.archive.check(Data("abd".utf8)) }
        #expect(manifest.patch(from: Version("1.0.0")!)?.name == "p.zip" && manifest.patch(from: Version("0.9.0")!) == nil)
    }

    @Test func downgradeIsRefused() throws {
        let key = Curve25519.Signing.PrivateKey()
        let manifest = try Manifest.open(envelope("1.0.1", key: key), key: key.publicKey)
        #expect(manifest.isNewer(than: Version("1.0.0")!))
        #expect(!manifest.isNewer(than: Version("1.0.1")!) && !manifest.isNewer(than: Version("1.0.10")!))
        #expect(!manifest.isNewer(than: Version("1.0.0")!, system: OperatingSystemVersion(majorVersion: 14, minorVersion: 9, patchVersion: 0)))
        #expect(Version("1.0") == nil && Version("1.0.0-beta") == nil && Version("1.0.10")! > Version("1.0.9")!)
    }

    /// Программа, подписанная кем-то другим, не принимается, даже если это настоящая программа macOS.
    @Test func foreignSignatureIsRefused() throws {
        var requirement: SecRequirement?
        SecRequirementCreateWithString("identifier \"io.github.asan1991.kochur\" and certificate leaf = H\"0000000000000000000000000000000000000000\"" as CFString, [], &requirement)
        #expect(throws: UpdateError.self) {
            try Installer.verify(URL(fileURLWithPath: "/System/Applications/TextEdit.app"), version: Version("1.0.1")!, requirement: requirement!)
        }
    }
}
