import XCTest
import Foundation
@testable import ApexCore

// MARK: - Hermetic In-Memory UserDefaults (Zero .plist Residue)

private final class InMemoryBitwardenDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Any] = [:]

    override func object(forKey defaultName: String) -> Any? {
        lock.withLock { storage[defaultName] }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.withLock {
            if let value {
                storage[defaultName] = value
            } else {
                _ = storage.removeValue(forKey: defaultName)
            }
        }
    }

    override func removeObject(forKey defaultName: String) {
        _ = lock.withLock { storage.removeValue(forKey: defaultName) }
    }

    override func string(forKey defaultName: String) -> String? {
        object(forKey: defaultName) as? String
    }

    override func stringArray(forKey defaultName: String) -> [String]? {
        object(forKey: defaultName) as? [String]
    }

    override func data(forKey defaultName: String) -> Data? {
        object(forKey: defaultName) as? Data
    }

    override func bool(forKey defaultName: String) -> Bool {
        if let b = object(forKey: defaultName) as? Bool { return b }
        if let n = object(forKey: defaultName) as? NSNumber { return n.boolValue }
        return false
    }

    override func double(forKey defaultName: String) -> Double {
        if let d = object(forKey: defaultName) as? Double { return d }
        if let n = object(forKey: defaultName) as? NSNumber { return n.doubleValue }
        return 0
    }

    func dumpAllSerializedText() -> String {
        lock.withLock {
            var parts: [String] = []
            for (k, v) in storage {
                parts.append(k)
                if let s = v as? String {
                    parts.append(s)
                } else if let d = v as? Data, let utf8 = String(data: d, encoding: .utf8) {
                    parts.append(utf8)
                } else {
                    parts.append(String(describing: v))
                }
            }
            return parts.joined(separator: "\n")
        }
    }
}

// MARK: - Mock Self-Hosted Vaultwarden / Bitwarden Server via URLProtocol

private final class MockVaultwardenServer: @unchecked Sendable {
    private let lock = NSLock()
    let email: String
    let expectedClientId: String
    let expectedClientSecret: String
    let expectedMasterPasswordHash: String
    let kdf: BitwardenKDFParams
    let protectedProfileKey: String
    var requireTwoFactorWithoutTOTP: Bool = false
    var expectedTOTP: String? = nil
    var nextPutReturns401Once: Bool = false

    private(set) var activeToken: String = "mock-bw-token-1"
    private(set) var tokenIssueCount: Int = 0
    private(set) var folders: [[String: Any]] = []
    private(set) var ciphers: [[String: Any]] = []
    private(set) var requestLog: [(method: String, path: String)] = []

    init(
        email: String,
        masterPassword: String,
        clientId: String = "user.aether-test-client",
        clientSecret: String = "bw-secret-xyz-987654",
        kdf: BitwardenKDFParams = BitwardenKDFParams(type: .pbkdf2SHA256, iterations: 5_000)
    ) throws {
        self.email = email.lowercased()
        self.expectedClientId = clientId
        self.expectedClientSecret = clientSecret
        self.kdf = kdf

        let masterKey = try BitwardenCrypto.deriveMasterKey(email: email, masterPassword: masterPassword, kdf: kdf)
        self.expectedMasterPasswordHash = try BitwardenCrypto.deriveMasterPasswordHash(masterKey: masterKey, masterPassword: masterPassword)
        let stretched = try BitwardenCrypto.stretchMasterKey(masterKey)
        let vaultRawKey = try BitwardenCrypto.secureRandomBytes(count: 64)
        self.protectedProfileKey = try BitwardenCrypto.encrypt(vaultRawKey, key: stretched)
    }

    func snapshotCiphers() -> [[String: Any]] {
        lock.withLock { ciphers }
    }

    func snapshotFolders() -> [[String: Any]] {
        lock.withLock { folders }
    }

    func snapshotRequests() -> [(method: String, path: String)] {
        lock.withLock { requestLog }
    }

    func dropLastChunk() {
        lock.withLock {
            guard var fields = ciphers.first?["fields"] as? [[String: Any]], !fields.isEmpty else { return }
            fields.removeLast()
            ciphers[0]["fields"] = fields
        }
    }

    func insertPreexistingCipher(_ cipher: [String: Any]) {
        lock.withLock { ciphers.append(cipher) }
    }

    func handle(request: URLRequest, bodyData: Data?) -> (statusCode: Int, headers: [String: String], body: Data) {
        let method = (request.httpMethod ?? "GET").uppercased()
        let path = request.url?.path ?? ""
        lock.withLock { requestLog.append((method, path)) }

        if method == "POST" && path.hasSuffix("/identity/accounts/prelogin") {
            var dict: [String: Any] = [
                "kdf": kdf.type.rawValue,
                "kdfIterations": kdf.iterations
            ]
            if let mem = kdf.memoryMB { dict["kdfMemory"] = mem }
            if let par = kdf.parallelism { dict["kdfParallelism"] = par }
            return jsonResponse(200, dict)
        }

        if method == "POST" && path.hasSuffix("/identity/connect/token") {
            // Vaultwarden 1.38+ enforces Bitwarden-Client-Version and Bitwarden-Client-Name headers.
            let clientVersion = request.value(forHTTPHeaderField: "Bitwarden-Client-Version") ?? ""
            let clientName = request.value(forHTTPHeaderField: "Bitwarden-Client-Name") ?? ""
            if clientVersion.isEmpty || clientName.isEmpty {
                return jsonResponse(400, [
                    "error": "",
                    "error_description": "",
                    "errorModel": [
                        "message": "No client version header found, required to prevent encryption errors. Please confirm your client is supplying the header: \"Bitwarden-Client-Version\""
                    ]
                ])
            }
            let form = parseForm(bodyData)
            let grantType = form["grant_type"] ?? ""
            if grantType == "client_credentials" {
                guard form["client_id"] == expectedClientId,
                      form["client_secret"] == expectedClientSecret else {
                    return jsonResponse(400, ["error": "invalid_client", "error_description": "Invalid API key"])
                }
            } else if grantType == "password" {
                guard form["username"]?.lowercased() == email,
                      form["password"] == expectedMasterPasswordHash else {
                    return jsonResponse(400, ["error": "invalid_grant", "error_description": "Invalid username or password"])
                }
                if requireTwoFactorWithoutTOTP {
                    let provided = form["twoFactorToken"]
                    if provided == nil || provided != expectedTOTP {
                        return jsonResponse(400, [
                            "error": "invalid_grant",
                            "TwoFactorProviders": ["0"],
                            "TwoFactorProviders2": ["0": NSNull()]
                        ])
                    }
                }
            } else {
                return jsonResponse(400, ["error": "unsupported_grant_type"])
            }

            let newToken: String = lock.withLock {
                tokenIssueCount += 1
                activeToken = "mock-bw-token-\(tokenIssueCount)"
                return activeToken
            }
            var tokenResp: [String: Any] = [
                "access_token": newToken,
                "expires_in": 3600,
                "token_type": "Bearer",
                "Key": protectedProfileKey,
                "Kdf": kdf.type.rawValue,
                "KdfIterations": kdf.iterations
            ]
            if let mem = kdf.memoryMB { tokenResp["KdfMemory"] = mem }
            if let par = kdf.parallelism { tokenResp["KdfParallelism"] = par }
            return jsonResponse(200, tokenResp)
        }

        // All /api/* endpoints require valid Bearer token
        let authHeader = request.value(forHTTPHeaderField: "Authorization") ?? ""
        let currentToken = lock.withLock { activeToken }
        guard authHeader == "Bearer \(currentToken)" else {
            return jsonResponse(401, ["message": "Unauthorized"])
        }

        if method == "GET" && path.hasSuffix("/api/sync") {
            let (f, c) = lock.withLock { (folders, ciphers) }
            return jsonResponse(200, [
                "profile": ["id": "profile-1", "email": email, "key": protectedProfileKey],
                "folders": f,
                "ciphers": c
            ])
        }

        if method == "POST" && path.hasSuffix("/api/folders") {
            guard let raw = bodyData,
                  let json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                  let encName = json["name"] as? String else {
                return jsonResponse(400, ["message": "Missing folder name"])
            }
            let created: [String: Any] = [
                "id": "folder-\(UUID().uuidString.lowercased())",
                "name": encName,
                "revisionDate": isoNow()
            ]
            lock.withLock { folders.append(created) }
            return jsonResponse(200, created)
        }

        if ["POST", "PUT"].contains(method), path.contains("/api/ciphers"),
           let bodyData, let request = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
            if let notes = request["notes"] as? String, notes.count > 10_000 {
                return jsonResponse(400, ["message": "The field Notes exceeds the maximum encrypted value length of 10000 characters."])
            }
            for field in request["fields"] as? [[String: Any]] ?? [] {
                if (field["value"] as? String ?? "").count > 5_000 {
                    return jsonResponse(400, ["message": "Encrypted field too long"])
                }
            }
        }

        if method == "POST" && path.hasSuffix("/api/ciphers") {
            guard let raw = bodyData,
                  var json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
                return jsonResponse(400, ["message": "Invalid cipher JSON"])
            }
            let now = isoNow()
            json["id"] = "cipher-\(UUID().uuidString.lowercased())"
            json["creationDate"] = now
            json["revisionDate"] = now
            lock.withLock { ciphers.append(json) }
            return jsonResponse(200, json)
        }

        if method == "PUT", let range = path.range(of: "/api/ciphers/") {
            let shouldExpire: Bool = lock.withLock {
                if nextPutReturns401Once {
                    nextPutReturns401Once = false
                    return true
                }
                return false
            }
            if shouldExpire {
                return jsonResponse(401, ["message": "Token expired"])
            }

            let id = String(path[range.upperBound...])
            guard let raw = bodyData,
                  var json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
                return jsonResponse(400, ["message": "Invalid cipher JSON"])
            }
            json["id"] = id
            json["revisionDate"] = isoNow()
            let updated: Bool = lock.withLock {
                if let idx = ciphers.firstIndex(where: { ($0["id"] as? String) == id }) {
                    json["creationDate"] = ciphers[idx]["creationDate"] ?? isoNow()
                    ciphers[idx] = json
                    return true
                }
                return false
            }
            guard updated else { return jsonResponse(404, ["message": "Cipher not found"]) }
            return jsonResponse(200, json)
        }

        return jsonResponse(404, ["message": "Not found: \(method) \(path)"])
    }

    private func jsonResponse(_ status: Int, _ object: [String: Any]) -> (Int, [String: String], Data) {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        return (status, ["Content-Type": "application/json"], data)
    }

    private func isoNow() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date())
    }

    private func parseForm(_ data: Data?) -> [String: String] {
        guard let data, let str = String(data: data, encoding: .utf8) else { return [:] }
        var map: [String: String] = [:]
        for pair in str.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                let k = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                let v = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                map[k] = v
            }
        }
        return map
    }
}

private final class BitwardenMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var serversByHost: [String: MockVaultwardenServer] = [:]

    static func register(server: MockVaultwardenServer, forHost host: String) {
        lock.withLock { serversByHost[host.lowercased()] = server }
    }

    static func unregister(host: String) {
        _ = lock.withLock { serversByHost.removeValue(forKey: host.lowercased()) }
    }

    static func makeSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [BitwardenMockURLProtocol.self]
        cfg.urlCache = nil
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host?.lowercased(),
              let server = Self.lock.withLock({ Self.serversByHost[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        let bodyData: Data?
        if let direct = request.httpBody {
            bodyData = direct
        } else if let stream = request.httpBodyStream {
            stream.open()
            var acc = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n > 0 { acc.append(buf, count: n) } else { break }
            }
            stream.close()
            bodyData = acc
        } else {
            bodyData = nil
        }

        let res = server.handle(request: request, bodyData: bodyData)
        let http = HTTPURLResponse(
            url: url,
            statusCode: res.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: res.headers
        )!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: res.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class SpyPlainBackend: CloudStorageBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?
    let sourceType: SyncSourceType
    var backendDisplayName: String { sourceType.displayName }

    init(sourceType: SyncSourceType = .iCloud) {
        self.sourceType = sourceType
    }

    var storedUTF8: String {
        lock.withLock { stored.flatMap { String(data: $0, encoding: .utf8) } ?? "" }
    }

    func isCloudAvailable() -> Bool { true }
    func isCloudAvailableAsync() async -> Bool { true }
    func readPayloadData() throws -> Data? { lock.withLock { stored } }
    func writePayloadData(_ data: Data) throws { lock.withLock { stored = data } }
    func removePayloadData() throws { lock.withLock { stored = nil } }
    func lastModifiedDate() -> Date? { Date() }
    func cloudVaultURL() -> URL? { nil }
    func readPayloadDataAsync() async throws -> Data? { lock.withLock { stored } }
    func writePayloadDataAsync(_ data: Data) async throws { lock.withLock { stored = data } }
    func testConnection() async -> SyncConnectionTestResult {
        SyncConnectionTestResult(isSuccess: true, sourceType: sourceType, message: "OK")
    }
    func backupCorruptedPayload(_ rawData: Data) async -> URL? { nil }
}

// MARK: - Bitwarden / Self-Hosted Vaultwarden End-to-End Tests

@MainActor
final class BitwardenSyncTests: XCTestCase {

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aether_bw_\(label)_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // TC-BW-01: Official RFC 9106 Argon2id Test Vector + PBKDF2 + Encrypt-then-MAC AES-256-CBC-HMAC
    func testTC_BW_01_Argon2idRFC9106VectorAndBitwardenCryptoPrimitives() throws {
        // Official RFC 9106 Section 5.3 Argon2id test vector:
        // p=4, T=32, m=32 KiB, t=3, v=0x13, y=2
        // P=0x01*32, S=0x02*16, K=0x03*8, X=0x04*12
        let digest = try BitwardenArgon2id.hash(
            password: Data(repeating: 0x01, count: 32),
            salt: Data(repeating: 0x02, count: 16),
            timeCost: 3,
            memoryKiB: 32,
            parallelism: 4,
            tagLength: 32,
            secret: Data(repeating: 0x03, count: 8),
            associatedData: Data(repeating: 0x04, count: 12)
        )
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(
            hex,
            "0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659",
            "Pure-Swift Argon2id must match RFC 9106 Section 5.3 test vector bit-for-bit"
        )

        // PBKDF2-SHA256 Master Key + HKDF-Expand-only stretch + EncString Type 2 roundtrip
        let masterKey = try BitwardenCrypto.deriveMasterKey(
            email: "User@Example.COM ",
            masterPassword: "correct-horse-battery-staple",
            kdf: BitwardenKDFParams(type: .pbkdf2SHA256, iterations: 5_000)
        )
        XCTAssertEqual(masterKey.count, 32)
        let masterKeyNormalized = try BitwardenCrypto.deriveMasterKey(
            email: "user@example.com",
            masterPassword: "correct-horse-battery-staple",
            kdf: BitwardenKDFParams(type: .pbkdf2SHA256, iterations: 5_000)
        )
        XCTAssertEqual(masterKey, masterKeyNormalized)

        let stretched = try BitwardenCrypto.stretchMasterKey(masterKey)
        XCTAssertEqual(stretched.encKey.count, 32)
        XCTAssertEqual(stretched.macKey?.count, 32)
        XCTAssertNotEqual(stretched.encKey, stretched.macKey)

        let encString = try BitwardenCrypto.encryptString("AetherTerm 端到端加密测试 🔐", key: stretched)
        XCTAssertTrue(encString.hasPrefix("2."))
        XCTAssertEqual(try BitwardenCrypto.decryptString(encString, key: stretched), "AetherTerm 端到端加密测试 🔐")

        // Tampering with ciphertext or MAC must fail MAC verification before decrypt
        let parts = encString.dropFirst(2).split(separator: "|")
        XCTAssertEqual(parts.count, 3)
        var badMac = Data(base64Encoded: String(parts[2]))!
        badMac[0] ^= 0xFF
        let tampered = "2.\(parts[0])|\(parts[1])|\(badMac.base64EncodedString())"
        XCTAssertThrowsError(try BitwardenCrypto.decryptString(tampered, key: stretched)) { error in
            XCTAssertEqual(error as? BitwardenCryptoError, .macVerificationFailed)
        }
    }

    // TC-BW-02: Endpoint Resolution & Security Validation (Self-Hosted Vaultwarden, Subpath, Cloud, Loopback)
    func testTC_BW_02_EndpointResolutionAndSecurityValidation() throws {
        let selfHosted = try BitwardenSyncBackend.resolveEndpoints(from: "https://vault.example.com/")
        XCTAssertEqual(selfHosted.preloginURL.absoluteString, "https://vault.example.com/identity/accounts/prelogin")
        XCTAssertEqual(selfHosted.tokenURL.absoluteString, "https://vault.example.com/identity/connect/token")
        XCTAssertEqual(selfHosted.syncURL.absoluteString, "https://vault.example.com/api/sync")

        let subpath = try BitwardenSyncBackend.resolveEndpoints(from: "https://nas.example.com:8443/bw/")
        XCTAssertEqual(subpath.tokenURL.absoluteString, "https://nas.example.com:8443/bw/identity/connect/token")
        XCTAssertEqual(subpath.ciphersURL.absoluteString, "https://nas.example.com:8443/bw/api/ciphers")

        let usCloud = try BitwardenSyncBackend.resolveEndpoints(from: "https://vault.bitwarden.com")
        XCTAssertEqual(usCloud.identityBaseURL.absoluteString, "https://identity.bitwarden.com")
        XCTAssertEqual(usCloud.apiBaseURL.absoluteString, "https://api.bitwarden.com")

        let euCloud = try BitwardenSyncBackend.resolveEndpoints(from: "https://vault.bitwarden.eu")
        XCTAssertEqual(euCloud.identityBaseURL.absoluteString, "https://identity.bitwarden.eu")
        XCTAssertEqual(euCloud.apiBaseURL.absoluteString, "https://api.bitwarden.eu")

        // Loopback HTTP allowed for local development/testing
        let local = try BitwardenSyncBackend.resolveEndpoints(from: "http://127.0.0.1:8080")
        XCTAssertEqual(local.syncURL.absoluteString, "http://127.0.0.1:8080/api/sync")

        // Remote HTTP, embedded credentials, query/fragment, control chars rejected
        XCTAssertThrowsError(try BitwardenSyncBackend.resolveEndpoints(from: "http://vault.example.com"))
        XCTAssertThrowsError(try BitwardenSyncBackend.resolveEndpoints(from: "https://user:pass@vault.example.com"))
        XCTAssertThrowsError(try BitwardenSyncBackend.resolveEndpoints(from: "https://vault.example.com?foo=bar"))
        XCTAssertThrowsError(try BitwardenSyncBackend.resolveEndpoints(from: "https://vault.example.com/..\n"))
    }

    // TC-BW-03: Config Persistence & Zero Secret Leakage in UserDefaults
    func testTC_BW_03_ConfigPersistenceAndZeroSecretLeakageInUserDefaults() throws {
        let defaults = InMemoryBitwardenDefaults()
        let creds = InMemorySyncCredentialStore()

        var cfg = SyncSourceConfiguration(sourceType: .bitwarden)
        cfg.bitwarden = BitwardenSyncConfig(
            serverURLString: "https://vault.example.com",
            email: "admin@example.com",
            authMode: .apiKey,
            itemName: "My AetherTerm Vault",
            folderName: "Servers",
            syncCredentials: true
        )
        cfg.save(to: defaults)

        let secretClientId = "user.super-secret-client-id"
        let secretClientSecret = "super-secret-client-secret-999"
        let secretMaster = "ultra-secret-master-password-42"
        try creds.saveBitwardenClientId(secretClientId, for: cfg.bitwarden)
        try creds.saveBitwardenClientSecret(secretClientSecret, for: cfg.bitwarden)
        try creds.saveBitwardenMasterPassword(secretMaster, for: cfg.bitwarden)

        let reloaded = SyncSourceConfiguration.load(from: defaults)
        XCTAssertEqual(reloaded.sourceType, .bitwarden)
        XCTAssertEqual(reloaded.bitwarden, cfg.bitwarden)
        XCTAssertTrue(reloaded.bitwarden.syncCredentials)

        let dump = defaults.dumpAllSerializedText()
        XCTAssertFalse(dump.contains(secretClientId), "Client ID must NEVER be persisted in UserDefaults")
        XCTAssertFalse(dump.contains(secretClientSecret), "Client Secret must NEVER be persisted in UserDefaults")
        XCTAssertFalse(dump.contains(secretMaster), "Master Password must NEVER be persisted in UserDefaults")
    }

    // TC-BW-04: Self-Hosted API Key Auth, E2E Encryption Verification, Update Without Duplicates & >64KB Zlib Compression
    func testTC_BW_04_SelfHostedAPIKeyAuthVaultReadWriteAndLargePayloadCompression() async throws {
        let host = "bw-tc04-\(UUID().uuidString.lowercased()).test"
        let server = try MockVaultwardenServer(email: "ops@example.com", masterPassword: "master-pass-tc04")
        BitwardenMockURLProtocol.register(server: server, forHost: host)
        addTeardownBlock { BitwardenMockURLProtocol.unregister(host: host) }

        let creds = InMemorySyncCredentialStore()
        let bwCfg = BitwardenSyncConfig(
            serverURLString: "https://\(host)",
            email: "ops@example.com",
            authMode: .apiKey,
            itemName: "AetherTerm Cloud Vault",
            folderName: "AetherTerm",
            syncCredentials: false
        )
        try creds.saveBitwardenClientId(server.expectedClientId, for: bwCfg)
        try creds.saveBitwardenClientSecret(server.expectedClientSecret, for: bwCfg)
        try creds.saveBitwardenMasterPassword("master-pass-tc04", for: bwCfg)

        let backend = BitwardenSyncBackend(
            config: bwCfg,
            credentialStore: creds,
            urlSession: BitwardenMockURLProtocol.makeSession()
        )

        // Fresh vault returns nil
        let initial = try await backend.readPayloadDataAsync()
        XCTAssertNil(initial)

        // Write small JSON payload -> creates folder + cipher, server stores ONLY E2E encrypted strings
        let smallPayload = Data(#"{"hello":"aetherterm","hosts":["prod-web-01"]}"#.utf8)
        try await backend.writePayloadDataAsync(smallPayload)
        XCTAssertEqual(server.snapshotFolders().count, 1)
        XCTAssertEqual(server.snapshotCiphers().count, 1)

        let storedCipher = try XCTUnwrap(server.snapshotCiphers().first)
        let rawStoredName = try XCTUnwrap(storedCipher["name"] as? String)
        let rawStoredNotes = try XCTUnwrap(storedCipher["notes"] as? String)
        XCTAssertTrue(rawStoredName.hasPrefix("2."), "Cipher name must be E2E encrypted on server")
        XCTAssertTrue(rawStoredNotes.hasPrefix("2."), "Cipher notes must be E2E encrypted on server")
        XCTAssertFalse(rawStoredNotes.contains("prod-web-01"), "Plaintext must NEVER appear on server")

        // Second write updates existing cipher (PUT) instead of creating duplicate
        let largePayload = Data(String(repeating: #"{"host":"node-99","tag":"prod"},"#, count: 3_000).utf8)
        XCTAssertGreaterThan(largePayload.count, BitwardenSyncBackend.compressionThresholdBytes)
        try await backend.writePayloadDataAsync(largePayload)
        XCTAssertEqual(server.snapshotCiphers().count, 1, "Update must reuse existing Secure Note without duplicates")

        // Fresh backend instance discovers & decompresses the >64KB payload losslessly
        let readerBackend = BitwardenSyncBackend(
            config: bwCfg,
            credentialStore: creds,
            urlSession: BitwardenMockURLProtocol.makeSession()
        )
        let readBack = try await readerBackend.readPayloadDataAsync()
        XCTAssertEqual(readBack, largePayload)

        for length in [7_439, 7_440, 10_001] {
            let payload = Data(repeating: 65, count: length)
            try await readerBackend.writePayloadDataAsync(payload)
            let decoded = try await readerBackend.readPayloadDataAsync()
            XCTAssertEqual(decoded, payload)
        }
        let sparse = Data((0..<1_200).map { _ in UUID().uuidString }.joined().utf8)
        try await readerBackend.writePayloadDataAsync(sparse)
        let reassembled = try await readerBackend.readPayloadDataAsync()
        XCTAssertEqual(reassembled, sparse)
        XCTAssertEqual(server.snapshotCiphers().count, 1)
        let fields = try XCTUnwrap(server.snapshotCiphers().first?["fields"] as? [[String: Any]])
        XCTAssertGreaterThan(fields.count, 1)
        for field in fields {
            XCTAssertTrue((field["value"] as? String)?.hasPrefix("2.") == true)
            XCTAssertTrue((field["name"] as? String)?.hasPrefix("2.") == true)
        }
        server.dropLastChunk()
        do {
            _ = try await readerBackend.readPayloadDataAsync()
            XCTFail("Missing encrypted field must reject the entire payload")
        } catch BitwardenSyncError.invalidResponse { }
        try await readerBackend.writePayloadDataAsync(smallPayload)
        let restored = try await readerBackend.readPayloadDataAsync()
        XCTAssertEqual(restored, smallPayload)
        XCTAssertTrue((server.snapshotCiphers().first?["fields"] as? [Any] ?? []).isEmpty)

    }

    // TC-BW-05: Argon2id Master Password Login, 2FA TOTP Enforcement & Wrong Master Password Rejection
    func testTC_BW_05_Argon2idMasterPasswordLoginTwoFactorAndWrongPassword() async throws {
        let host = "bw-tc05-\(UUID().uuidString.lowercased()).test"
        let argonKDF = BitwardenKDFParams(type: .argon2id, iterations: 2, memoryMB: 1, parallelism: 2)
        let server = try MockVaultwardenServer(
            email: "argon@example.com",
            masterPassword: "argon-master-secret",
            kdf: argonKDF
        )
        server.requireTwoFactorWithoutTOTP = true
        server.expectedTOTP = "654321"
        BitwardenMockURLProtocol.register(server: server, forHost: host)
        addTeardownBlock { BitwardenMockURLProtocol.unregister(host: host) }

        let creds = InMemorySyncCredentialStore()
        let bwCfg = BitwardenSyncConfig(
            serverURLString: "https://\(host)",
            email: "argon@example.com",
            authMode: .masterPassword
        )
        try creds.saveBitwardenMasterPassword("argon-master-secret", for: bwCfg)

        // Missing TOTP surfaces actionable twoFactorRequired error
        let noTotpBackend = BitwardenSyncBackend(
            config: bwCfg,
            credentialStore: creds,
            urlSession: BitwardenMockURLProtocol.makeSession()
        )
        do {
            _ = try await noTotpBackend.readPayloadDataAsync()
            XCTFail("Expected twoFactorRequired error")
        } catch let err as BitwardenSyncError {
            XCTAssertEqual(err, .twoFactorRequired)
        }

        // Providing valid TOTP succeeds and unlocks Argon2id vault
        let totpBackend = BitwardenSyncBackend(
            config: bwCfg,
            credentialStore: creds,
            urlSession: BitwardenMockURLProtocol.makeSession(),
            totpProvider: { "654321" }
        )
        let testRes = await totpBackend.testConnection()
        XCTAssertTrue(testRes.isSuccess, "Expected Argon2id + TOTP connection success, got: \(testRes.message)")
        XCTAssertTrue(testRes.detail?.contains("Argon2id") == true)

        // Wrong master password under API Key mode fails vault key MAC decryption cleanly
        var apiCfg = bwCfg
        apiCfg.authMode = .apiKey
        try creds.saveBitwardenClientId(server.expectedClientId, for: apiCfg)
        try creds.saveBitwardenClientSecret(server.expectedClientSecret, for: apiCfg)
        try creds.saveBitwardenMasterPassword("wrong-master-password", for: apiCfg)

        let badPassBackend = BitwardenSyncBackend(
            config: apiCfg,
            credentialStore: creds,
            urlSession: BitwardenMockURLProtocol.makeSession()
        )
        let failRes = await badPassBackend.testConnection()
        XCTAssertFalse(failRes.isSuccess)
        XCTAssertTrue(failRes.message.contains("解密") || failRes.message.contains("主密码"))
    }

    // TC-BW-06: Connection Test Diagnostics & Corrupted Payload Encrypted Backup
    func testTC_BW_06_ConnectionTestAndCorruptedBackupCipher() async throws {
        let sizeError = BitwardenSyncError.httpError(400, "The field Notes exceeds the maximum encrypted value length of 10000 characters.")
        XCTAssertTrue(sizeError.localizedDescription.contains("加密备注"))
        XCTAssertTrue(BitwardenSyncError.httpError(400, "Other error").localizedDescription.contains("Other error"))
        let host = "bw-tc06-\(UUID().uuidString.lowercased()).test"
        let server = try MockVaultwardenServer(email: "diag@example.com", masterPassword: "diag-password")
        BitwardenMockURLProtocol.register(server: server, forHost: host)
        addTeardownBlock { BitwardenMockURLProtocol.unregister(host: host) }

        let creds = InMemorySyncCredentialStore()
        let bwCfg = BitwardenSyncConfig(
            serverURLString: "https://\(host)",
            email: "diag@example.com",
            authMode: .apiKey
        )
        try creds.saveBitwardenClientId(server.expectedClientId, for: bwCfg)
        try creds.saveBitwardenClientSecret(server.expectedClientSecret, for: bwCfg)
        try creds.saveBitwardenMasterPassword("diag-password", for: bwCfg)

        let backend = BitwardenSyncBackend(
            config: bwCfg,
            credentialStore: creds,
            urlSession: BitwardenMockURLProtocol.makeSession()
        )
        let conn = await backend.testConnection()
        XCTAssertTrue(conn.isSuccess)
        XCTAssertEqual(conn.sourceType, .bitwarden)
        XCTAssertNotNil(conn.latencyMs)

        let backupURL = await backend.backupCorruptedPayload(Data("{broken-json".utf8))
        XCTAssertNotNil(backupURL)
        XCTAssertEqual(server.snapshotCiphers().count, 1)
    }

    // TC-BW-07: Two-Device End-to-End Sanitized Sync Over Self-Hosted Bitwarden (syncCredentials = false)
    func testTC_BW_07_TwoDeviceSanitizedSyncOverBitwarden() async throws {
        let host = "bw-tc07-\(UUID().uuidString.lowercased()).test"
        let server = try MockVaultwardenServer(email: "team@example.com", masterPassword: "team-vault-pass")
        BitwardenMockURLProtocol.register(server: server, forHost: host)
        addTeardownBlock { BitwardenMockURLProtocol.unregister(host: host) }

        let dirA = try makeTempDir("macA")
        let dirB = try makeTempDir("macB")
        let storeA = SessionStore(baseDirectory: dirA)
        let storeB = SessionStore(baseDirectory: dirB)

        let credsA = InMemorySyncCredentialStore()
        let credsB = InMemorySyncCredentialStore()
        let bwCfg = BitwardenSyncConfig(
            serverURLString: "https://\(host)",
            email: "team@example.com",
            authMode: .apiKey,
            syncCredentials: false
        )
        for c in [credsA, credsB] {
            try c.saveBitwardenClientId(server.expectedClientId, for: bwCfg)
            try c.saveBitwardenClientSecret(server.expectedClientSecret, for: bwCfg)
            try c.saveBitwardenMasterPassword("team-vault-pass", for: bwCfg)
        }

        let sessionARef = "ssh_\(UUID().uuidString)"
        let sessionA = Session(name: "Seoul-Prod", host: "198.51.100.11", username: "ubuntu", authMethod: .password(keychainRef: sessionARef))
        try credsA.saveSecret("secret-not-uploaded", forKey: sessionARef)
        storeA.addSession(sessionA)

        let sessionB = Session(name: "Tokyo-Stage", host: "198.51.100.22", username: "ops")
        storeB.addSession(sessionB)

        let urlSession = BitwardenMockURLProtocol.makeSession()
        let defaultsA = InMemoryBitwardenDefaults()
        let defaultsB = InMemoryBitwardenDefaults()

        var cfg = SyncSourceConfiguration(isSyncEnabled: true, enabledSources: [.bitwarden], sourceType: .bitwarden)
        cfg.bitwarden = bwCfg
        cfg.save(to: defaultsA)
        cfg.save(to: defaultsB)

        let mgrA = iCloudSyncManager(
            sessionStore: storeA,
            deviceId: "mac-a",
            deviceName: "Mac-A",
            stateStorageURL: dirA.appendingPathComponent("state.json"),
            userDefaults: defaultsA,
            credentialStore: credsA,
            sshSecretStore: credsA,
            backendFactory: { c in BitwardenSyncBackend(config: c.bitwarden, credentialStore: credsA, urlSession: urlSession) }
        )
        let mgrB = iCloudSyncManager(
            sessionStore: storeB,
            deviceId: "mac-b",
            deviceName: "Mac-B",
            stateStorageURL: dirB.appendingPathComponent("state.json"),
            userDefaults: defaultsB,
            credentialStore: credsB,
            sshSecretStore: credsB,
            backendFactory: { c in BitwardenSyncBackend(config: c.bitwarden, credentialStore: credsB, urlSession: urlSession) }
        )

        _ = try await mgrA.syncNow()
        _ = try await mgrB.syncNow()
        _ = try await mgrA.syncNow()

        XCTAssertEqual(Set(storeA.sessions.map(\.name)), Set(["Seoul-Prod", "Tokyo-Stage"]))
        XCTAssertEqual(Set(storeB.sessions.map(\.name)), Set(["Seoul-Prod", "Tokyo-Stage"]))
        // Only the 1 Secure Note should exist (NO SSH Login credential cipher when syncCredentials == false)
        XCTAssertEqual(server.snapshotCiphers().count, 1)
    }

    // TC-BW-08: Optional End-to-End Encrypted SSH Passwords + SSH Key Vault Private Keys Sync Between Two Macs
    func testTC_BW_08_OptionalEncryptedSSHCredentialsAndKeyVaultSyncBetweenTwoMacs() async throws {
        let host = "bw-tc08-\(UUID().uuidString.lowercased()).test"
        let server = try MockVaultwardenServer(email: "sec@example.com", masterPassword: "vault-master-key")
        BitwardenMockURLProtocol.register(server: server, forHost: host)
        addTeardownBlock { BitwardenMockURLProtocol.unregister(host: host) }

        let dirA = try makeTempDir("credA")
        let dirB = try makeTempDir("credB")
        let storeA = SessionStore(baseDirectory: dirA)
        let storeB = SessionStore(baseDirectory: dirB)
        let keyVaultA = SSHKeyVaultManager(baseDirectory: dirA)
        let keyVaultB = SSHKeyVaultManager(baseDirectory: dirB)

        let credsA = InMemorySyncCredentialStore()
        let credsB = InMemorySyncCredentialStore()
        let bwCfg = BitwardenSyncConfig(
            serverURLString: "https://\(host)",
            email: "sec@example.com",
            authMode: .apiKey,
            syncCredentials: true
        )
        for c in [credsA, credsB] {
            try c.saveBitwardenClientId(server.expectedClientId, for: bwCfg)
            try c.saveBitwardenClientSecret(server.expectedClientSecret, for: bwCfg)
            try c.saveBitwardenMasterPassword("vault-master-key", for: bwCfg)
        }

        // Seed Mac A with an SSH password session, a private-key session with passphrase, AND an SSH Key Vault private key
        let sessionId = UUID()
        let pwRef = "ssh_\(sessionId.uuidString)"
        try credsA.saveSecret("ProdSSH-P@ssw0rd!", forKey: pwRef)
        let sessionA = Session(
            id: sessionId,
            name: "Bastion-HK",
            host: "203.0.113.50",
            port: 2222,
            username: "deploy",
            authMethod: .password(keychainRef: pwRef)
        )
        storeA.addSession(sessionA)

        let keySessionId = UUID()
        let keySessionPassRef = "passphrase_\(keySessionId.uuidString)"
        try credsA.saveSecret("KeyPass-8888", forKey: keySessionPassRef)
        let keySessionA = Session(
            id: keySessionId,
            name: "App-Node-SG",
            host: "203.0.113.51",
            port: 22,
            username: "ops",
            authMethod: .privateKey(keychainRef: "~/.ssh/id_ed25519", passphraseRef: keySessionPassRef)
        )
        storeA.addSession(keySessionA)

        let keyId = UUID()
        let privRef = "vault.priv.\(keyId.uuidString)"
        let keyPassRef = "vault.pass.\(keyId.uuidString)"
        let samplePubKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockKeyMaterialForBitwardenUnitTest001 deploy@mac-a"
        let samplePrivMaterial = "MOCK_ED25519_PRIVATE_KEY_BODY_ENCRYPTED_IN_BITWARDEN_TEST"
        try credsA.saveSecret(samplePrivMaterial, forKey: privRef)
        try credsA.saveSecret("VaultKeyPassphrase!", forKey: keyPassRef)
        try keyVaultA.addKey(SSHKeyIdentity(
            id: keyId,
            name: "Deploy-Ed25519",
            algorithm: .ed25519,
            fingerprintSHA256: SSHKeyIdentity.computeFingerprint(from: samplePubKey),
            publicKeyOpenSSH: samplePubKey,
            keychainPrivateKeyRef: privRef,
            hasPassphrase: true,
            keychainPassphraseRef: keyPassRef
        ))

        let urlSession = BitwardenMockURLProtocol.makeSession()
        let defaultsA = InMemoryBitwardenDefaults()
        let defaultsB = InMemoryBitwardenDefaults()
        var cfg = SyncSourceConfiguration(isSyncEnabled: true, enabledSources: [.bitwarden], sourceType: .bitwarden)
        cfg.bitwarden = bwCfg
        cfg.save(to: defaultsA)
        cfg.save(to: defaultsB)

        let mgrA = iCloudSyncManager(
            sessionStore: storeA,
            deviceId: "mac-a",
            deviceName: "Mac-A",
            stateStorageURL: dirA.appendingPathComponent("state.json"),
            userDefaults: defaultsA,
            credentialStore: credsA,
            sshKeyVaultManager: keyVaultA,
            sshSecretStore: credsA,
            backendFactory: { c in BitwardenSyncBackend(config: c.bitwarden, credentialStore: credsA, urlSession: urlSession) }
        )
        let mgrB = iCloudSyncManager(
            sessionStore: storeB,
            deviceId: "mac-b",
            deviceName: "Mac-B",
            stateStorageURL: dirB.appendingPathComponent("state.json"),
            userDefaults: defaultsB,
            credentialStore: credsB,
            sshKeyVaultManager: keyVaultB,
            sshSecretStore: credsB,
            backendFactory: { c in BitwardenSyncBackend(config: c.bitwarden, credentialStore: credsB, urlSession: urlSession) }
        )

        // Mac A uploads sanitized vault + 2 encrypted SSH login items + 1 encrypted SSH key item
        let resA = try await mgrA.syncNow()
        XCTAssertTrue(resA.message.contains("凭据 ↑3"))
        // Server should hold 4 E2E encrypted ciphers: 1 config note + 2 SSH Logins + 1 SSH Key note
        XCTAssertEqual(server.snapshotCiphers().count, 4)
        let serverDump = String(data: try JSONSerialization.data(withJSONObject: server.snapshotCiphers()), encoding: .utf8) ?? ""
        XCTAssertFalse(serverDump.contains("ProdSSH-P@ssw0rd!"), "Password must be E2E encrypted on server")
        XCTAssertFalse(serverDump.contains(samplePrivMaterial), "Private key must be E2E encrypted on server")

        // Mac B syncs fresh -> automatically receives sessions + decrypted Keychain password/passphrase + SSH Key Vault key!
        let resB = try await mgrB.syncNow()
        XCTAssertTrue(resB.message.contains("凭据 ↑0 ↓3"))

        let syncedSessionB = try XCTUnwrap(storeB.sessions.first(where: { $0.id == sessionId }))
        guard case .password(let bPwRef) = syncedSessionB.authMethod else {
            return XCTFail("Expected restored password authMethod, got \(syncedSessionB.authMethod)")
        }
        XCTAssertTrue(KeychainStore.isManagedReference(bPwRef))
        XCTAssertEqual(try credsB.readSecret(forKey: bPwRef), "ProdSSH-P@ssw0rd!")

        let syncedKeySessionB = try XCTUnwrap(storeB.sessions.first(where: { $0.id == keySessionId }))
        guard case .privateKey(_, let bPassRefOpt) = syncedKeySessionB.authMethod,
              let bPassRef = bPassRefOpt else {
            return XCTFail("Expected restored privateKey passphraseRef, got \(syncedKeySessionB.authMethod)")
        }
        XCTAssertTrue(KeychainStore.isManagedReference(bPassRef))
        XCTAssertEqual(try credsB.readSecret(forKey: bPassRef), "KeyPass-8888")

        let syncedKeyB = try XCTUnwrap(keyVaultB.keys.first(where: { $0.id == keyId }))
        XCTAssertEqual(syncedKeyB.name, "Deploy-Ed25519")
        XCTAssertEqual(syncedKeyB.publicKeyOpenSSH, samplePubKey)
        XCTAssertTrue(syncedKeyB.hasPassphrase)
        XCTAssertEqual(try credsB.readSecret(forKey: syncedKeyB.keychainPrivateKeyRef), samplePrivMaterial)
        XCTAssertEqual(try credsB.readSecret(forKey: syncedKeyB.keychainPassphraseRef ?? ""), "VaultKeyPassphrase!")
    }

    // TC-BW-09: Multi-Source Isolation — Enabling Bitwarden syncCredentials NEVER Leaks Secrets to iCloud/SFTP/GitHub/WebDAV
    func testTC_BW_09_BitwardenCredentialsNeverLeakToOtherEnabledBackends() async throws {
        let host = "bw-tc09-\(UUID().uuidString.lowercased()).test"
        let server = try MockVaultwardenServer(email: "iso@example.com", masterPassword: "iso-master-password")
        BitwardenMockURLProtocol.register(server: server, forHost: host)
        addTeardownBlock { BitwardenMockURLProtocol.unregister(host: host) }

        let dir = try makeTempDir("iso")
        let store = SessionStore(baseDirectory: dir)
        let creds = InMemorySyncCredentialStore()
        let bwCfg = BitwardenSyncConfig(
            serverURLString: "https://\(host)",
            email: "iso@example.com",
            authMode: .apiKey,
            syncCredentials: true
        )
        try creds.saveBitwardenClientId(server.expectedClientId, for: bwCfg)
        try creds.saveBitwardenClientSecret(server.expectedClientSecret, for: bwCfg)
        try creds.saveBitwardenMasterPassword("iso-master-password", for: bwCfg)

        let sid = UUID()
        let pwRef = "ssh_\(sid.uuidString)"
        try creds.saveSecret("TopSecret-BitwardenOnly-Password!", forKey: pwRef)
        store.addSession(Session(id: sid, name: "DB-Primary", host: "203.0.113.99", username: "dbadmin", authMethod: .password(keychainRef: pwRef)))

        let icloudSpy = SpyPlainBackend(sourceType: .iCloud)
        let urlSession = BitwardenMockURLProtocol.makeSession()
        let defaults = InMemoryBitwardenDefaults()
        var cfg = SyncSourceConfiguration(isSyncEnabled: true, enabledSources: [.iCloud, .bitwarden], sourceType: .bitwarden)
        cfg.bitwarden = bwCfg
        cfg.save(to: defaults)

        let mgr = iCloudSyncManager(
            sessionStore: store,
            stateStorageURL: dir.appendingPathComponent("state.json"),
            userDefaults: defaults,
            credentialStore: creds,
            sshSecretStore: creds,
            backendFactory: { c in
                if c.sourceType == .bitwarden {
                    return BitwardenSyncBackend(config: c.bitwarden, credentialStore: creds, urlSession: urlSession)
                }
                return icloudSpy
            }
        )

        _ = try await mgr.syncNow()

        // iCloud received sanitized metadata ONLY — zero plaintext password leakage
        XCTAssertTrue(icloudSpy.storedUTF8.contains("DB-Primary"))
        XCTAssertFalse(icloudSpy.storedUTF8.contains("TopSecret-BitwardenOnly-Password!"))
        // Bitwarden received both config note + encrypted login cipher
        XCTAssertEqual(server.snapshotCiphers().count, 2)
    }

    // TC-BW-10: Transparent 401 Token Refresh During Cipher Update
    func testTC_BW_10_ExpiredToken401AutoRefreshesAndRetriesWrite() async throws {
        let host = "bw-tc10-\(UUID().uuidString.lowercased()).test"
        let server = try MockVaultwardenServer(email: "refresh@example.com", masterPassword: "refresh-password")
        BitwardenMockURLProtocol.register(server: server, forHost: host)
        addTeardownBlock { BitwardenMockURLProtocol.unregister(host: host) }

        let creds = InMemorySyncCredentialStore()
        let bwCfg = BitwardenSyncConfig(
            serverURLString: "https://\(host)",
            email: "refresh@example.com",
            authMode: .apiKey
        )
        try creds.saveBitwardenClientId(server.expectedClientId, for: bwCfg)
        try creds.saveBitwardenClientSecret(server.expectedClientSecret, for: bwCfg)
        try creds.saveBitwardenMasterPassword("refresh-password", for: bwCfg)

        let backend = BitwardenSyncBackend(
            config: bwCfg,
            credentialStore: creds,
            urlSession: BitwardenMockURLProtocol.makeSession()
        )

        try await backend.writePayloadDataAsync(Data(#"{"v":1}"#.utf8))
        XCTAssertEqual(server.tokenIssueCount, 1)

        // Simulate expired token on next PUT -> backend must re-authenticate and retry seamlessly
        server.nextPutReturns401Once = true
        let updated = Data(#"{"v":2}"#.utf8)
        try await backend.writePayloadDataAsync(updated)
        XCTAssertEqual(server.tokenIssueCount, 2)
        let readBack = try await backend.readPayloadDataAsync()
        XCTAssertEqual(readBack, updated)
    }
}
