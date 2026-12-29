// SPDX-FileCopyrightText: Estonian Information System Authority
// SPDX-License-Identifier: LGPL-2.1-or-later

import Foundation
import config

struct Stub: Sendable {
    var status = 200
    var headers: [String: String] = [:]
    var chunks: [Data] = []
}

final class StubProtocol: URLProtocol {
    static let maxSize = 1024
    static let stubs: [String: Stub] = [
        "/exact": Stub(headers: ["Content-Length": "\(maxSize)"], chunks: [Data(count: maxSize)]),
        "/declared": Stub(headers: ["Content-Length": "\(maxSize + 1)"], chunks: [Data(count: 10)]),
        "/chunked": Stub(chunks: Array(repeating: Data(count: 300), count: 4)),
        "/understated": Stub(headers: ["Content-Length": "10"], chunks: [Data(count: maxSize * 2)]),
        "/missing": Stub(status: 404, chunks: [Data("not found".utf8)]),
        "/empty": Stub(headers: ["Content-Length": "0"]),
    ]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, let stub = Self.stubs[url.path],
              let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: stub.headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in stub.chunks {
            client?.urlProtocol(self, didLoad: chunk)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main
struct UpdateTests {
    static func main() async {
        var failures: [String] = []
        func finish() -> Never {
            for failure in failures {
                print("FAIL \(failure)")
            }
            print(failures.isEmpty ? "All tests passed" : "\(failures.count) test(s) failed")
            exit(failures.isEmpty ? 0 : 1)
        }
        func describe(_ error: Error) -> String {
            (error as? UpdateError).map { "\($0)" } ?? "\(error)"
        }
        func check(_ condition: Bool, _ message: String, line: Int = #line) {
            if !condition {
                failures.append("line \(line): \(message)")
            }
        }
        func expect(_ expected: UpdateError, _ message: String, line: Int = #line, _ body: () throws -> Void) {
            do {
                try body()
                failures.append("line \(line): \(message): no error, expected \(expected)")
            } catch let error as UpdateError where error == expected {
            } catch {
                failures.append("line \(line): \(message): \(describe(error)), expected \(expected)")
            }
        }

        // Keys
        check(Update(delegate: nil) != nil, "bundled key and URL")
        check(Update.publicKey(pem: "-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----") == nil, "garbage PEM")
        let prefixes = [
            256: "3059301306072a8648ce3d020106082a8648ce3d030107034200",
            384: "3076301006072a8648ce3d020106052b81040022036200",
            521: "30819b301006072a8648ce3d020106052b8104002303818600",
        ]
        let algorithms: [Int: SecKeyAlgorithm] = [
            256: .ecdsaSignatureMessageX962SHA256,
            384: .ecdsaSignatureMessageX962SHA384,
            521: .ecdsaSignatureMessageX962SHA512,
        ]
        struct TestKey {
            let privateKey: SecKey
            let publicKey: SecKey
            let algorithm: SecKeyAlgorithm
            func sign(_ data: Data) -> Data {
                (SecKeyCreateSignature(privateKey, algorithm, data as CFData, nil)! as Data).base64EncodedData(options: .lineLength64Characters)
            }
        }
        var keys: [Int: TestKey] = [:]
        for size in [256, 384, 521] {
            let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: size]
            guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
                  let point = SecKeyCopyPublicKey(privateKey).flatMap({ SecKeyCopyExternalRepresentation($0, nil) }) as Data? else {
                failures.append("P-\(size): key generation failed")
                continue
            }
            var spki = Data()
            var hex = prefixes[size]![...]
            while !hex.isEmpty {
                spki.append(UInt8(hex.prefix(2), radix: 16)!)
                hex = hex.dropFirst(2)
            }
            spki.append(point)
            let pem = "-----BEGIN PUBLIC KEY-----\n\(spki.base64EncodedString(options: .lineLength64Characters))\n-----END PUBLIC KEY-----\n"
            guard let publicKey = Update.publicKey(pem: pem) else {
                failures.append("P-\(size): PEM not parsed")
                continue
            }
            keys[size] = TestKey(privateKey: privateKey, publicKey: publicKey, algorithm: algorithms[size]!)
        }
        guard let key = keys[256] else {
            failures.append("no P-256 test key")
            finish()
        }

        // Configuration
        let df = DateFormatter()
        df.dateFormat = "yyyyMMddHHmmss'Z'"
        df.timeZone = TimeZone(secondsFromGMT: 0)
        let serial = Int(CONFIG_SERIAL)
        func config(serial: Int = serial, date: Date = Date(timeIntervalSinceNow: -3600), dateString: String? = nil, removing name: String? = nil) -> Data {
            var meta: [String: Any] = ["VER": 1, "SERIAL": serial, "URL": "https://id.eesti.ee/config.json", "DATE": dateString ?? df.string(from: date)]
            var root: [String: Any] = [
                "META-INF": meta,
                "OSX-DOWNLOAD": "https://installer.id.ee/media/osx/Open-EID.dmg",
                "OSX-LATEST": "26.8.7.8430",
                "CERT-BUNDLE": [Data("cert".utf8).base64EncodedString()],
            ]
            if let name {
                meta[name] = nil
                root[name] = nil
                root["META-INF"] = meta
            }
            return try! JSONSerialization.data(withJSONObject: root)
        }
        func parse(_ data: Data) throws -> Config {
            try Config(from: data, signature: key.sign(data), key: key.publicKey)
        }
        do {
            let parsed = try parse(config())
            check(parsed.metaInfo.SERIAL == serial, "serial")
            check(parsed.osxLatest == "26.8.7.8430", "OSX-LATEST")
            check(parsed.certBundle == [Data("cert".utf8)], "CERT-BUNDLE")
            check(parsed.osxMessage == nil && parsed.updaterMessageURL == nil, "optional keys")
        } catch {
            failures.append("valid configuration rejected: \(describe(error))")
        }
        expect(.dateLaterThanCurrent, "future date") { _ = try parse(config(date: Date(timeIntervalSinceNow: 3600))) }
        expect(.serialLowerThanBundled, "serial below bundled") { _ = try parse(config(serial: serial - 1)) }
        expect(.jsonError, "missing OSX-LATEST") { _ = try parse(config(removing: "OSX-LATEST")) }
        expect(.jsonError, "missing DATE") { _ = try parse(config(removing: "DATE")) }
        expect(.jsonError, "malformed date") { _ = try parse(config(dateString: "2026-12-29T10:00:00Z")) }
        expect(.jsonError, "not JSON") { _ = try parse(Data("{".utf8)) }

        // Signatures
        let data = config()
        for (size, testKey) in keys.sorted(by: { $0.key < $1.key }) {
            let signature = testKey.sign(data)
            do {
                _ = try Config(from: data, signature: signature, key: testKey.publicKey)
            } catch {
                failures.append("P-\(size): valid signature rejected: \(describe(error))")
            }
            var tampered = data
            tampered[tampered.startIndex] ^= 1
            expect(.invalidSignature, "P-\(size): changed data") {
                _ = try Config(from: tampered, signature: signature, key: testKey.publicKey)
            }
            let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: size]
            if let otherKey = SecKeyCreateRandomKey(attributes as CFDictionary, nil) {
                let other = TestKey(privateKey: otherKey, publicKey: testKey.publicKey, algorithm: testKey.algorithm)
                expect(.invalidSignature, "P-\(size): other key") {
                    _ = try Config(from: data, signature: other.sign(data), key: testKey.publicKey)
                }
            } else {
                failures.append("P-\(size): other key generation failed")
            }
        }
        expect(.invalidSignature, "unsigned future date") {
            _ = try Config(from: config(date: Date(timeIntervalSinceNow: 3600)), signature: key.sign(data), key: key.publicKey)
        }
        expect(.invalidSignature, "signature not base64") {
            _ = try Config(from: data, signature: Data("not base64!".utf8), key: key.publicKey)
        }

        // Versions
        check(Update.isNewer("26.10.0.8500", than: "26.9.1.8400"), "26.10 newer than 26.9")
        check(!Update.isNewer("26.8.7.8430", than: "26.8.7.8430"), "same version")
        check(!Update.isNewer("26.8.7.8430", than: "26.11.0.8443"), "older version")
        check(Update.isNewer("26.8.7.8430", than: nil), "nothing installed")

        // Download limits
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: configuration)
        func fetch(_ path: String) async -> Result<Data, Error> {
            do {
                let request = URLRequest(url: URL(string: "https://stub.invalid\(path)")!)
                return .success(try await session.dataIfOK(for: request, maxSize: StubProtocol.maxSize))
            } catch {
                return .failure(error)
            }
        }
        if case .success(let body) = await fetch("/exact") {
            check(body.count == StubProtocol.maxSize, "exact size: \(body.count) bytes")
        } else {
            failures.append("exact size rejected")
        }
        for (path, expected) in [("/declared", UpdateError.fileTooLarge), ("/chunked", .fileTooLarge),
                                 ("/understated", .fileTooLarge), ("/missing", .fileNotFound), ("/empty", .fileNotFound)] {
            switch await fetch(path) {
            case .success(let body): failures.append("\(path): \(body.count) bytes accepted, expected \(expected)")
            case .failure(let error as UpdateError) where error == expected: break
            case .failure(let error): failures.append("\(path): \(describe(error)), expected \(expected)")
            }
        }

        finish()
    }
}
