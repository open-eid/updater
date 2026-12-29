// SPDX-FileCopyrightText: Estonian Information System Authority
// SPDX-License-Identifier: LGPL-2.1-or-later

import CryptoTokenKit

#if !NO_CONFIG_MODULE
import config
#endif

@objc public enum UpdateError: Int, LocalizedError {
    case invalidSignature = 1000
    case dateLaterThanCurrent = 1001
    case fileNotFound = 1002
    case serialLowerThanBundled = 1003
    case jsonError = 1004
    case fileTooLarge = 1005

    public var errorDescription: String? {
        let bundle = Update.localizedBundle
        switch self {
        case .invalidSignature:
            return String(localized: "The configuration file located on the server cannot be validated.", bundle: bundle)
        case .dateLaterThanCurrent:
            return String(localized: "The configuration file date is later than the current date. Check your computer's date and time.", bundle: bundle)
        case .fileNotFound:
            return String(localized: "File not found", bundle: bundle)
        case .serialLowerThanBundled:
            return String(localized: "Your computer's configuration file is later than the server has.", bundle: bundle)
        case .jsonError:
            return String(localized: "The configuration file located on the server is invalid.", bundle: bundle)
        case .fileTooLarge:
            return String(localized: "The configuration file or its signature is too large.", bundle: bundle)
        }
    }
}

@objc public protocol UpdateDelegate: AnyObject {
    func didFinish(_ error: Error?)
    func message(_ message: String)
    func updateAvailable(_ available: String, filename: URL)
}

open class Update: NSObject, URLSessionDelegate {
    public var delegate: UpdateDelegate?
    @objc public var baseVersion: String? { Update.versionInfo("ee.ria.open-eid") }
    @objc(cert_bundle) public var certBundle: [Data] = []

    private let url: URL
    private let key: SecKey
    private static let maxConfigSize = 1024 * 1024
    private static let maxMessageSize = 256 * 1024

    @objc public static var localizedBundle: Bundle {
        let bundle = Bundle(for: Update.self)
        let languages = UserDefaults.standard.stringArray(forKey: "AppleLanguages")
        let preferred = Bundle.preferredLocalizations(from: bundle.localizations, forPreferences: languages)
        return preferred.first.flatMap { bundle.url(forResource: $0, withExtension: "lproj") }
            .flatMap(Bundle.init(url:)) ?? bundle
    }

    @objc
    public init?(delegate: UpdateDelegate?) {
        guard let url = URL(string: CONFIG_URL) else {
            return nil
        }
        let pem = withUnsafeBytes(of: config_ecpub) {
            String(decoding: $0.bindMemory(to: UInt8.self), as: UTF8.self)
        }
        guard let key = Update.publicKey(pem: pem) else {
            return nil
        }
        self.delegate = delegate
        self.key = key
        self.url = url.deletingLastPathComponent()
    }

    static func publicKey(pem: String) -> SecKey? {
        let base64 = pem
            .replacingOccurrences(of: "-----BEGIN PUBLIC KEY-----", with: "")
            .replacingOccurrences(of: "-----END PUBLIC KEY-----", with: "")
        guard let keyData = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
              let record = TKBERTLVRecord(from: keyData),
              let eckey = TKBERTLVRecord
            .sequenceOfRecords(from: record.value)?
            .first(where: { $0.tag == 0x03 })?
            .value.dropFirst() else {
            NSLog("Failed to parse key")
            return nil
        }
        let parameters = [
            kSecAttrKeyType: kSecAttrKeyTypeEC,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
        ]
        var err: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(eckey as CFData, parameters as CFDictionary, &err) else {
            NSLog("Failed to create key: \(String(describing: err))")
            return nil
        }
        return key
    }

    static func isNewer(_ available: String, than installed: String?) -> Bool {
        available.compare(installed ?? "", options: .numeric) == .orderedDescending
    }

    func checkCertificatePinning(_ serverTrust: SecTrust) -> Bool {
        var error: CFError?
        if !SecTrustEvaluateWithError(serverTrust, &error) {
            NSLog("SecTrustEvaluateWithError \(String(describing: error))")
            //return false
        }

        var trustResult = SecTrustResultType.invalid
        SecTrustGetTrustResult(serverTrust, &trustResult)
        if (trustResult == .unspecified ||
           trustResult == .proceed ||
           trustResult == .recoverableTrustFailure),
           let chain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate],
           let firstCert = chain.first {
            return certBundle.contains(SecCertificateCopyData(firstCert) as Data)
        }
        return false
    }

    @objc(request) public func makeRequest() {
        Task {
            do {
                var request = URLRequest(url: url.appendingPathComponent("config.ecc"), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
                request.addValue(userAgent(diagnostics: true), forHTTPHeaderField: "User-Agent")
                let signature = try await URLSession.shared.dataIfOK(for: request, maxSize: Update.maxConfigSize)
                request.url = url.appendingPathComponent("config.json")
                let json = try await URLSession.shared.dataIfOK(for: request, maxSize: Update.maxConfigSize)

                let config = try Config(from: json, signature: signature, key: key)
                NSLog("Config: \(config.metaInfo.SERIAL) \(config.metaInfo.URL) \(config.metaInfo.DATE)")
                certBundle = config.certBundle

                NSLog("Remote version: \(config.osxLatest) base version: \(baseVersion ?? "nil")")
                if Update.isNewer(config.osxLatest, than: baseVersion) {
                    delegate?.updateAvailable(config.osxLatest, filename: config.osxDownload)
                }

                if let messageURL = config.updaterMessageURL {
                    do {
                        var request = URLRequest(url: messageURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
                        request.addValue(userAgent(diagnostics: false), forHTTPHeaderField: "User-Agent")
                        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
                        let data = try await session.dataIfOK(for: request, maxSize: Update.maxMessageSize)
                        if let message = String(data: data, encoding: .utf8) {
                            self.delegate?.message(message)
                        }
                    } catch {
                        NSLog("Failed to fetch message \(error)")
                    }
                }

                if let message = config.osxMessage {
                    NSLog("Message: \(message)", message)
                    delegate?.message(message)
                }
                delegate?.didFinish(nil)
            } catch let error as UpdateError {
                self.delegate?.didFinish(error)
            } catch {
                NSLog("Failed to fetch file \(error)")
                self.delegate?.didFinish(UpdateError.fileNotFound)
            }
        }
    }

    public func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
            let serverTrust = challenge.protectionSpace.serverTrust,
            checkCertificatePinning(serverTrust) {
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    @objc(userAgent:) public func userAgent(diagnostics: Bool) -> String {
        let os = NSDictionary(contentsOfFile: "/System/Library/CoreServices/SystemVersion.plist") as? [String: Any]
        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafeBytes(of: systemInfo.machine) {
            String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
        }
        let devices = TKSmartCardSlotManager.default?.slotNames.joined(separator: "/") ?? ""
        var agent = ["id-updater/\(Update.versionInfo("ee.ria.ID-updater") ?? "0.0.0.0")"]

        if diagnostics, let digidoc4 = Update.versionInfo("ee.ria.qdigidoc4"), !digidoc4.isEmpty {
            agent.append("qdigidoc4/\(digidoc4)")
        }

        let locale = Locale.current.identifier
        agent.append("(Mac OS \(os?["ProductVersion"] as? String ?? "0.0.0") (\(MemoryLayout<UInt>.size * 8)/\(machine)) Locale: \(locale) / UTF-8 Devices: \(devices)")

        return agent.joined(separator: " ")
    }

    static func versionInfo(_ pkg: String) -> String? {
        let list = NSDictionary(contentsOfFile: "/var/db/receipts/\(pkg).plist")
        return list?["PackageVersion"] as? String
    }
}

struct Config: Decodable {
    struct MetaInfo: Decodable {
        let VER: Int
        let SERIAL: Int
        let URL: URL
        let DATE: Date
    }

    let metaInfo: MetaInfo
    let osxDownload: URL
    let osxLatest: String
    let osxMessage: String?
    let updaterMessageURL: URL?
    let certBundle: [Data]

    private enum CodingKeys: String, CodingKey {
        case metaInfo = "META-INF"
        case osxDownload = "OSX-DOWNLOAD"
        case osxLatest = "OSX-LATEST"
        case osxMessage = "OSX-MESSAGE"
        case updaterMessageURL = "UPDATER-MESSAGE-URL"
        case certBundle = "CERT-BUNDLE"
    }

    init(from data: Data, signature: Data, key: SecKey) throws {
        guard let signature = Data(base64Encoded: signature, options: .ignoreUnknownCharacters) else {
            NSLog("Invalid signature encoding")
            throw UpdateError.invalidSignature
        }
        guard let attributes = SecKeyCopyAttributes(key) as? [CFString: Any],
              let keySize = attributes[kSecAttrKeySizeInBits] as? Int else {
            NSLog("Failed to get key size")
            throw UpdateError.invalidSignature
        }
        let algorithm: SecKeyAlgorithm = switch keySize {
        case 256: .ecdsaSignatureMessageX962SHA256
        case 384: .ecdsaSignatureMessageX962SHA384
        default:  .ecdsaSignatureMessageX962SHA512
        }
        var error: Unmanaged<CFError>?
        guard SecKeyVerifySignature(key, algorithm, data as CFData, signature as CFData, &error) else {
            NSLog("Verify error: \(error?.takeRetainedValue() as Error?)")
            throw UpdateError.invalidSignature
        }
        let df = DateFormatter()
        df.dateFormat = "yyyyMMddHHmmss'Z'"
        df.timeZone = TimeZone(secondsFromGMT: 0)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .formatted(df)
        do {
            self = try decoder.decode(Config.self, from: data)
        } catch {
            NSLog("Failed to parse json: \(error)")
            throw UpdateError.jsonError
        }
        guard metaInfo.DATE < Date() else {
            NSLog("Config date \(metaInfo.DATE) is later than \(Date())")
            throw UpdateError.dateLaterThanCurrent
        }
        guard metaInfo.SERIAL >= Int(CONFIG_SERIAL) else {
            NSLog("Config serial \(metaInfo.SERIAL) is lower than bundled \(CONFIG_SERIAL)")
            throw UpdateError.serialLowerThanBundled
        }
    }
}

extension URLSession {
    func dataIfOK(for request: URLRequest, maxSize: Int) async throws -> Data {
        let (bytes, response) = try await bytes(for: request)
        defer { bytes.task.cancel() }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw UpdateError.fileNotFound
        }
        guard response.expectedContentLength <= maxSize else {
            throw UpdateError.fileTooLarge
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maxSize else {
                throw UpdateError.fileTooLarge
            }
            data.append(byte)
        }
        guard !data.isEmpty else {
            throw UpdateError.fileNotFound
        }
        return data
    }
}
