import XCTest
import Foundation
import os
@testable import ApexCore

// MARK: - Deterministic Mock URLProtocol for WebDAV RFC 4918 Tests

private final class WebDAVMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func register(token: String, handler: @escaping Handler) {
        lock.lock()
        handlers[token] = handler
        lock.unlock()
    }

    static func unregister(token: String) {
        lock.lock()
        handlers.removeValue(forKey: token)
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let token = request.value(forHTTPHeaderField: "X-WebDAV-Test-Token") ?? "default"
        Self.lock.lock()
        let handler = Self.handlers[token]
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }

        var normalized = request
        if normalized.httpBody == nil, let stream = normalized.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n > 0 {
                    body.append(buffer, count: n)
                } else {
                    break
                }
            }
            normalized.httpBody = body
        }

        do {
            let (response, data) = try handler(normalized)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - Zero-Plist Pure In-Memory UserDefaults Double

private final class InMemoryWebDAVUserDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Any] = [:]

    override init?(suiteName suitename: String?) {
        super.init(suiteName: nil)
    }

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

    override func set(_ value: Bool, forKey defaultName: String) {
        set(value as Any?, forKey: defaultName)
    }

    override func set(_ value: Double, forKey defaultName: String) {
        set(value as Any?, forKey: defaultName)
    }

    override func set(_ value: Int, forKey defaultName: String) {
        set(value as Any?, forKey: defaultName)
    }

    override func removeObject(forKey defaultName: String) {
        lock.withLock { _ = storage.removeValue(forKey: defaultName) }
    }

    override func string(forKey defaultName: String) -> String? {
        object(forKey: defaultName) as? String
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

    override func data(forKey defaultName: String) -> Data? {
        object(forKey: defaultName) as? Data
    }

    override func dictionaryRepresentation() -> [String: Any] {
        lock.withLock { storage }
    }
}

// MARK: - In-Memory RFC 4918 WebDAV Server Simulator

private final class SimulatedWebDAVServer: @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private let lock = NSLock()
    private var collections: Set<String> = ["/dav/"]
    private var files: [String: (data: Data, etag: String)] = [:]
    private var etagCounter: Int = 0
    private var _requests: [RecordedRequest] = []
    var expectedAuthHeader: String?
    var mkcolExistingStatusCode: Int = 405
    var omitETagOnPutResponse: Bool = false

    init(rootPath: String = "/dav/") {
        collections = [rootPath]
    }

    var requests: [RecordedRequest] {
        lock.withLock { _requests }
    }

    func fileData(at path: String) -> Data? {
        lock.withLock { files[path]?.data }
    }

    func allFilePaths() -> [String] {
        lock.withLock { Array(files.keys).sorted() }
    }

    func seedFile(path: String, data: Data, etag: String) {
        lock.withLock {
            files[path] = (data, etag)
        }
    }

    func handle(_ request: URLRequest) -> (HTTPURLResponse, Data) {
        let url = request.url!
        let method = (request.httpMethod ?? "GET").uppercased()
        let path = url.path.hasSuffix("/") || method == "MKCOL"
            ? (url.absoluteString.hasSuffix("/") && !url.path.hasSuffix("/") ? url.path + "/" : url.path)
            : url.path
        let headers = request.allHTTPHeaderFields ?? [:]
        let body = request.httpBody ?? Data()

        return lock.withLock {
            _requests.append(RecordedRequest(method: method, path: path, headers: headers, body: body))

            if let expectedAuthHeader {
                let actual = request.value(forHTTPHeaderField: "Authorization")
                if actual != expectedAuthHeader {
                    return (
                        HTTPURLResponse(url: url, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: ["WWW-Authenticate": "Basic realm=\"WebDAV\""])!,
                        Data("Unauthorized".utf8)
                    )
                }
            }

            switch method {
            case "PROPFIND":
                let normalizedDir = path.hasSuffix("/") ? path : path + "/"
                if collections.contains(normalizedDir) || files[path] != nil {
                    let xml = """
                    <?xml version="1.0" encoding="utf-8"?>
                    <d:multistatus xmlns:d="DAV:"><d:response><d:href>\(path)</d:href></d:response></d:multistatus>
                    """
                    return (
                        HTTPURLResponse(url: url, statusCode: 207, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/xml"])!,
                        Data(xml.utf8)
                    )
                }
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!, Data())

            case "MKCOL":
                let normalizedDir = path.hasSuffix("/") ? path : path + "/"
                if collections.contains(normalizedDir) {
                    return (HTTPURLResponse(url: url, statusCode: mkcolExistingStatusCode, httpVersion: "HTTP/1.1", headerFields: nil)!, Data())
                }
                collections.insert(normalizedDir)
                return (HTTPURLResponse(url: url, statusCode: 201, httpVersion: "HTTP/1.1", headerFields: nil)!, Data())

            case "GET":
                guard let entry = files[path] else {
                    return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!, Data("Not Found".utf8))
                }
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                        "Content-Type": "application/json",
                        "ETag": entry.etag
                    ])!,
                    entry.data
                )

            case "PUT":
                if let ifMatch = request.value(forHTTPHeaderField: "If-Match") {
                    guard let existing = files[path], existing.etag == ifMatch else {
                        return (
                            HTTPURLResponse(url: url, statusCode: 412, httpVersion: "HTTP/1.1", headerFields: nil)!,
                            Data("Precondition Failed".utf8)
                        )
                    }
                }
                let isNew = (files[path] == nil)
                etagCounter += 1
                let newETag = "\"etag-v\(etagCounter)\""
                files[path] = (body, newETag)
                var respHeaders: [String: String] = [:]
                if !omitETagOnPutResponse {
                    respHeaders["ETag"] = newETag
                }
                return (
                    HTTPURLResponse(url: url, statusCode: isNew ? 201 : 204, httpVersion: "HTTP/1.1", headerFields: respHeaders)!,
                    Data()
                )

            case "DELETE":
                files.removeValue(forKey: path)
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: nil)!, Data())

            default:
                return (HTTPURLResponse(url: url, statusCode: 405, httpVersion: "HTTP/1.1", headerFields: nil)!, Data())
            }
        }
    }
}

// MARK: - v1.39.0 WebDAV Self-Hosted Cloud Sync TDD Suite

final class V39WebDAVSyncTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("V39WebDAVSyncTests_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func makeMockSession(token: String) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [WebDAVMockURLProtocol.self]
        cfg.httpAdditionalHeaders = ["X-WebDAV-Test-Token": token]
        return URLSession(configuration: cfg)
    }

    @MainActor
    private func withIsolatedDefaults(_ body: @MainActor (UserDefaults) async throws -> Void) async throws {
        let defaults = try XCTUnwrap(InMemoryWebDAVUserDefaults(suiteName: nil))
        try await body(defaults)
    }

    // MARK: - TC-WEBDAV-01: Base URL Security Validation (HTTPS Enforced, Loopback HTTP Allowed)

    func testTC01_WebDAVBaseURLValidationEnforcesHTTPSExceptLoopback() throws {
        let validEndpoints: [(String, String)] = [
            ("https://dav.jianguoyun.com/dav/", "https://dav.jianguoyun.com/dav/"),
            ("https://dav.jianguoyun.com/dav", "https://dav.jianguoyun.com/dav/"),
            ("https://dav.example.com/remote.php/dav/files/ops", "https://dav.example.com/remote.php/dav/files/ops/"),
            ("https://198.51.100.42:5006/webdav/", "https://198.51.100.42:5006/webdav/"),
            ("http://127.0.0.1:8080/dav", "http://127.0.0.1:8080/dav/"),
            ("http://localhost:9000/webdav/", "http://localhost:9000/webdav/"),
            ("http://[::1]:8080/dav", "http://[::1]:8080/dav/")
        ]

        for (raw, expected) in validEndpoints {
            let normalized = try WebDAVSyncBackend.validateBaseURL(raw)
            XCTAssertEqual(normalized.absoluteString, expected, "Unexpected normalized URL for \(raw)")
        }

        let invalidEndpoints = [
            "",
            "   ",
            "http://dav.example.com/dav/",
            "http://198.51.100.42:5005/dav/",
            "http://dav.jianguoyun.com/dav/",
            "ftp://dav.example.com/dav/",
            "dav.example.com/dav/",
            "https://ops:secret@dav.example.com/dav/",
            "https://dav.example.com/dav/?token=leak",
            "https://dav.example.com/dav/#fragment",
            "https://dav.example.com/dav/\r\nX-Injected: 1"
        ]

        for invalid in invalidEndpoints {
            XCTAssertThrowsError(
                try WebDAVSyncBackend.validateBaseURL(invalid),
                "Expected WebDAV URL validation failure for \(invalid)"
            )
        }
    }

    // MARK: - TC-WEBDAV-02: Remote Relative File Path Validation (Anti-Traversal & Anti-Injection)

    func testTC02_WebDAVRemoteFilePathValidationRejectsTraversalAndInjection() throws {
        XCTAssertEqual(WebDAVSyncConfig.defaultRemoteFilePath, "AetherTerm/cloud_vault.json")
        XCTAssertEqual(try WebDAVSyncBackend.validateRemoteFilePath("AetherTerm/cloud_vault.json"), "AetherTerm/cloud_vault.json")
        XCTAssertEqual(try WebDAVSyncBackend.validateRemoteFilePath("  cloud_vault.json  "), "cloud_vault.json")
        XCTAssertEqual(try WebDAVSyncBackend.validateRemoteFilePath("ops/team-a/aether_vault.json"), "ops/team-a/aether_vault.json")

        let invalidPaths = [
            "",
            "   ",
            "/AetherTerm/cloud_vault.json",
            "AetherTerm/cloud_vault.json/",
            "../cloud_vault.json",
            "AetherTerm/../../etc/passwd",
            "AetherTerm/./cloud_vault.json",
            "AetherTerm//cloud_vault.json",
            "AetherTerm\\cloud_vault.json",
            "AetherTerm/cloud_vault.json?override=1",
            "AetherTerm/cloud_vault.json#section",
            "AetherTerm/bad\u{0000}vault.json",
            "AetherTerm/bad\nvault.json",
            "\u{0007}AetherTerm/cloud_vault.json"
        ]

        for bad in invalidPaths {
            XCTAssertThrowsError(
                try WebDAVSyncBackend.validateRemoteFilePath(bad),
                "Expected WebDAV file path rejection for \(bad.debugDescription)"
            )
        }
    }

    // MARK: - TC-WEBDAV-03: Basic & Bearer Auth + SyncCredentialStore Isolation (Zero UserDefaults Leak)

    @MainActor
    func testTC03_BasicAndBearerAuthenticationAndZeroSecretLeakageInUserDefaults() async throws {
        try await withIsolatedDefaults { defaults in
            let creds = InMemorySyncCredentialStore()
            let basicSecret = "nutstore_app_pw_NEVER_IN_PLIST_8844!"
            let bearerSecret = "nextcloud_bearer_TOKEN_NEVER_IN_PLIST_9911!"

            var syncCfg = SyncSourceConfiguration()
            syncCfg.sourceType = .webdav
            syncCfg.webdav = WebDAVSyncConfig(
                baseURLString: "https://dav.jianguoyun.com/dav/",
                remoteFilePath: "AetherTerm/cloud_vault.json",
                authMode: .basic,
                username: "ops@example.com"
            )

            XCTAssertEqual(SyncSourceType.webdav.displayName, "WebDAV / 私有云")
            XCTAssertEqual(syncCfg.activeSourceDisplayName, "WebDAV · dav.jianguoyun.com")

            // Save secrets via SyncCredentialStore WebDAV accessors
            try creds.saveWebDAVSecret(basicSecret, for: syncCfg.webdav)
            XCTAssertEqual(try creds.readWebDAVSecret(for: syncCfg.webdav), basicSecret)

            var bearerCfg = syncCfg.webdav
            bearerCfg.authMode = .bearer
            try creds.saveWebDAVSecret(bearerSecret, for: bearerCfg)
            XCTAssertEqual(try creds.readWebDAVSecret(for: bearerCfg), bearerSecret)

            // Persist configuration to UserDefaults & verify roundtrip + zero secret leakage
            syncCfg.save(to: defaults)
            let reloaded = SyncSourceConfiguration.load(from: defaults)
            XCTAssertEqual(reloaded.sourceType, .webdav)
            XCTAssertEqual(reloaded.webdav, syncCfg.webdav)

            let serializedDefaults = String(describing: defaults.dictionaryRepresentation())
            XCTAssertFalse(serializedDefaults.contains(basicSecret), "WebDAV Basic password must NEVER enter UserDefaults")
            XCTAssertFalse(serializedDefaults.contains(bearerSecret), "WebDAV Bearer token must NEVER enter UserDefaults")

            // Verify actual HTTP Authorization headers for Basic and Bearer
            let basicToken = "webdav-auth-basic-\(UUID().uuidString)"
            let expectedBasicB64 = Data("ops@example.com:\(basicSecret)".utf8).base64EncodedString()
            let capturedBasicAuth = OSAllocatedUnfairLock<String?>(initialState: nil)
            WebDAVMockURLProtocol.register(token: basicToken) { req in
                capturedBasicAuth.withLock { $0 = req.value(forHTTPHeaderField: "Authorization") }
                return (HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            defer { WebDAVMockURLProtocol.unregister(token: basicToken) }

            let basicBackend = WebDAVSyncBackend(
                config: syncCfg.webdav,
                credentialStore: creds,
                urlSession: makeMockSession(token: basicToken)
            )
            XCTAssertTrue(basicBackend.isCloudAvailable())
            _ = try await basicBackend.readPayloadDataAsync()
            XCTAssertEqual(capturedBasicAuth.withLock { $0 }, "Basic \(expectedBasicB64)")

            let bearerReqToken = "webdav-auth-bearer-\(UUID().uuidString)"
            let capturedBearerAuth = OSAllocatedUnfairLock<String?>(initialState: nil)
            WebDAVMockURLProtocol.register(token: bearerReqToken) { req in
                capturedBearerAuth.withLock { $0 = req.value(forHTTPHeaderField: "Authorization") }
                return (HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            defer { WebDAVMockURLProtocol.unregister(token: bearerReqToken) }

            let bearerBackend = WebDAVSyncBackend(
                config: bearerCfg,
                credentialStore: creds,
                urlSession: makeMockSession(token: bearerReqToken)
            )
            XCTAssertTrue(bearerBackend.isCloudAvailable())
            _ = try await bearerBackend.readPayloadDataAsync()
            XCTAssertEqual(capturedBearerAuth.withLock { $0 }, "Bearer \(bearerSecret)")

            // Delete secret -> backend cleanly reports unavailable
            try creds.deleteWebDAVSecret(for: bearerCfg)
            XCTAssertFalse(bearerBackend.isCloudAvailable())

            // Reset config in UserDefaults restores factory default (.iCloud)
            SyncSourceConfiguration.reset(in: defaults)
            XCTAssertEqual(SyncSourceConfiguration.load(from: defaults).sourceType, .iCloud)
        }
    }

    // MARK: - TC-WEBDAV-04: Read 404 Returns Nil & 200 Caches Strong ETag (Skips Weak ETag)

    func testTC04_ReadPayload404ReturnsNilAnd200RecordsStrongETag() async throws {
        let token = "webdav-read-\(UUID().uuidString)"
        let mode = OSAllocatedUnfairLock<Int>(initialState: 0)
        let samplePayload = Data("{\"version\":2,\"sessions\":[]}".utf8)

        WebDAVMockURLProtocol.register(token: token) { req in
            let url = req.url!
            let step = mode.withLock { $0 }
            switch step {
            case 0:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            case 1:
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "\"strong-etag-001\""])!,
                    samplePayload
                )
            default:
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "W/\"weak-gzip-etag\""])!,
                    samplePayload
                )
            }
        }
        defer { WebDAVMockURLProtocol.unregister(token: token) }

        let cfg = WebDAVSyncConfig(
            baseURLString: "https://dav.example.com/dav/",
            remoteFilePath: "AetherTerm/cloud_vault.json",
            authMode: .bearer
        )
        let creds = InMemorySyncCredentialStore()
        try creds.saveWebDAVSecret("tok_read_test", for: cfg)
        let backend = WebDAVSyncBackend(config: cfg, credentialStore: creds, urlSession: makeMockSession(token: token))

        // Step 0: 404 -> nil
        let r0 = try await backend.readPayloadDataAsync()
        XCTAssertNil(r0)
        XCTAssertNil(backend.cachedETag)

        // Step 1: 200 with strong ETag -> records ETag
        mode.withLock { $0 = 1 }
        let r1 = try await backend.readPayloadDataAsync()
        XCTAssertEqual(r1, samplePayload)
        XCTAssertEqual(backend.cachedETag, "\"strong-etag-001\"")

        // Step 2: 200 with weak ETag (W/"...") -> returns data cleanly, clears If-Match cachedETag
        mode.withLock { $0 = 2 }
        let r2 = try await backend.readPayloadDataAsync()
        XCTAssertEqual(r2, samplePayload)
        XCTAssertNil(backend.cachedETag, "Weak ETags must not be cached for strong If-Match preconditions")
    }

    // MARK: - TC-WEBDAV-05: 401 & 403 Auth / Permission Errors Surface Clear Diagnostics

    func testTC05_ReadAndWrite401And403SurfaceClearAuthAndPermissionDiagnostics() async throws {
        let token = "webdav-401-403-\(UUID().uuidString)"
        let statusCode = OSAllocatedUnfairLock<Int>(initialState: 401)

        WebDAVMockURLProtocol.register(token: token) { req in
            let code = statusCode.withLock { $0 }
            return (HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { WebDAVMockURLProtocol.unregister(token: token) }

        let cfg = WebDAVSyncConfig(
            baseURLString: "https://dav.example.com/dav/",
            remoteFilePath: "cloud_vault.json",
            authMode: .basic,
            username: "ops"
        )
        let creds = InMemorySyncCredentialStore()
        try creds.saveWebDAVSecret("wrong-app-password", for: cfg)
        let backend = WebDAVSyncBackend(config: cfg, credentialStore: creds, urlSession: makeMockSession(token: token))

        // 401 on GET
        do {
            _ = try await backend.readPayloadDataAsync()
            XCTFail("Expected 401 error on GET")
        } catch let err as iCloudSyncError {
            XCTAssertTrue(err.localizedDescription.contains("401"))
        }

        // 403 on GET
        statusCode.withLock { $0 = 403 }
        do {
            _ = try await backend.readPayloadDataAsync()
            XCTFail("Expected 403 error on GET")
        } catch let err as iCloudSyncError {
            XCTAssertTrue(err.localizedDescription.contains("403"))
        }

        // 403 on PUT
        do {
            try await backend.writePayloadDataAsync(Data("{}".utf8))
            XCTFail("Expected 403 error on PUT")
        } catch let err as iCloudSyncError {
            guard case .writeFailed(let msg) = err else {
                return XCTFail("Expected .writeFailed on PUT 403, got \(err)")
            }
            XCTAssertTrue(msg.contains("403"))
        }
    }

    // MARK: - TC-WEBDAV-06: Idempotent MKCOL (201 / 405 / 301 / 200) Ensures Nested Parent Directories

    func testTC06_WritePayloadCreatesParentCollectionsViaIdempotentMKCOL() async throws {
        for existingStatus in [201, 405, 301, 200] {
            let token = "webdav-mkcol-\(existingStatus)-\(UUID().uuidString)"
            let recordedMethodsAndPaths = OSAllocatedUnfairLock<[(String, String)]>(initialState: [])

            WebDAVMockURLProtocol.register(token: token) { req in
                let method = req.httpMethod ?? ""
                let path = req.url?.path ?? ""
                recordedMethodsAndPaths.withLock { $0.append((method, path)) }
                if method == "MKCOL" {
                    let code = path.contains("TeamOps") && !path.contains("AetherTerm") ? existingStatus : 201
                    return (HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, Data())
                }
                return (
                    HTTPURLResponse(url: req.url!, statusCode: 201, httpVersion: nil, headerFields: ["ETag": "\"created-1\""])!,
                    Data()
                )
            }
            defer { WebDAVMockURLProtocol.unregister(token: token) }

            let cfg = WebDAVSyncConfig(
                baseURLString: "https://dav.example.com/remote.php/dav/files/ops/",
                remoteFilePath: "TeamOps/AetherTerm/cloud_vault.json",
                authMode: .bearer,
                writeBackupCopy: false
            )
            let creds = InMemorySyncCredentialStore()
            try creds.saveWebDAVSecret("nc_token", for: cfg)
            let backend = WebDAVSyncBackend(config: cfg, credentialStore: creds, urlSession: makeMockSession(token: token))

            try await backend.writePayloadDataAsync(Data("{\"ok\":true}".utf8))

            let calls = recordedMethodsAndPaths.withLock { $0 }
            XCTAssertEqual(calls.count, 3, "Expected 2 progressive MKCOLs + 1 PUT for status \(existingStatus)")
            XCTAssertEqual(calls[0].0, "MKCOL")
            XCTAssertTrue(calls[0].1.hasSuffix("/remote.php/dav/files/ops/TeamOps") || calls[0].1.hasSuffix("/remote.php/dav/files/ops/TeamOps/"))
            XCTAssertEqual(calls[1].0, "MKCOL")
            XCTAssertTrue(calls[1].1.hasSuffix("/remote.php/dav/files/ops/TeamOps/AetherTerm") || calls[1].1.hasSuffix("/remote.php/dav/files/ops/TeamOps/AetherTerm/"))
            XCTAssertEqual(calls[2].0, "PUT")
            XCTAssertEqual(calls[2].1, "/remote.php/dav/files/ops/TeamOps/AetherTerm/cloud_vault.json")
        }
    }

    // MARK: - TC-WEBDAV-07: ETag If-Match Optimistic Locking, .bak Backup Copy & 412 Precondition Failed

    func testTC07_OptimisticConcurrencyIfMatchETagBackupCopyAnd412ConflictDetection() async throws {
        let token = "webdav-etag-\(UUID().uuidString)"
        let server = SimulatedWebDAVServer(rootPath: "/dav/")
        let v1 = Data("{\"version\":2,\"gen\":1}".utf8)
        let v2 = Data("{\"version\":2,\"gen\":2}".utf8)
        let v3 = Data("{\"version\":2,\"gen\":3}".utf8)
        server.seedFile(path: "/dav/AetherTerm/cloud_vault.json", data: v1, etag: "\"etag-seed-1\"")

        WebDAVMockURLProtocol.register(token: token) { req in
            server.handle(req)
        }
        defer { WebDAVMockURLProtocol.unregister(token: token) }

        let cfg = WebDAVSyncConfig(
            baseURLString: "http://127.0.0.1:8080/dav/",
            remoteFilePath: "AetherTerm/cloud_vault.json",
            authMode: .basic,
            username: "localdev",
            writeBackupCopy: true
        )
        let creds = InMemorySyncCredentialStore()
        try creds.saveWebDAVSecret("devpass", for: cfg)
        let backend = WebDAVSyncBackend(config: cfg, credentialStore: creds, urlSession: makeMockSession(token: token))

        // 1. Read seeds cachedETag = "etag-seed-1"
        let initial = try await backend.readPayloadDataAsync()
        XCTAssertEqual(initial, v1)
        XCTAssertEqual(backend.cachedETag, "\"etag-seed-1\"")

        // 2. Write v2 -> writes .bak with v1, sends PUT with If-Match: "etag-seed-1" & Content-Type: application/json
        try await backend.writePayloadDataAsync(v2)
        XCTAssertEqual(backend.cachedETag, "\"etag-v2\"")
        XCTAssertEqual(server.fileData(at: "/dav/AetherTerm/cloud_vault.json.bak"), v1, ".bak copy must preserve pre-update vault payload")
        XCTAssertEqual(server.fileData(at: "/dav/AetherTerm/cloud_vault.json"), v2)

        let mainPutReq = try XCTUnwrap(server.requests.last(where: { $0.method == "PUT" && $0.path == "/dav/AetherTerm/cloud_vault.json" }))
        XCTAssertEqual(mainPutReq.headers["If-Match"], "\"etag-seed-1\"")
        XCTAssertEqual(mainPutReq.headers["Content-Type"], "application/json")

        // 3. External device updates remote file behind our back -> ETag changes to "etag-external-99"
        server.seedFile(path: "/dav/AetherTerm/cloud_vault.json", data: Data("{\"external\":true}".utf8), etag: "\"etag-external-99\"")

        // 4. Write v3 with stale cachedETag ("etag-v2") -> HTTP 412 Precondition Failed!
        do {
            try await backend.writePayloadDataAsync(v3)
            XCTFail("Expected HTTP 412 conflict to throw iCloudSyncError.mergeFailed")
        } catch let err as iCloudSyncError {
            guard case .mergeFailed(let msg) = err else {
                return XCTFail("Expected .mergeFailed for HTTP 412, got \(err)")
            }
            XCTAssertTrue(msg.contains("412"))
        }

        // Cached ETag must be invalidated so next sync cycle refreshes cleanly!
        XCTAssertNil(backend.cachedETag, "Stale cachedETag must be invalidated immediately on 412 Precondition Failed")

        // 5. Verify PUT response without ETag header clears cachedETag rather than keeping stale tag
        _ = try await backend.readPayloadDataAsync()
        XCTAssertEqual(backend.cachedETag, "\"etag-external-99\"")
        server.omitETagOnPutResponse = true
        try await backend.writePayloadDataAsync(v3)
        XCTAssertNil(backend.cachedETag, "When PUT 204 omits ETag header, cachedETag must clear to avoid stale If-Match")
    }

    // MARK: - TC-WEBDAV-08: Corrupted Remote Payload Uploads .corrupted.<timestamp> Backup

    @MainActor
    func testTC08_CorruptedRemotePayloadUploadsTimestampedCorruptedBackupOnWebDAV() async throws {
        try await withIsolatedDefaults { defaults in
            let token = "webdav-corrupt-\(UUID().uuidString)"
            let server = SimulatedWebDAVServer(rootPath: "/dav/")
            let brokenBytes = Data("{\"version\":2,\"sessions\":[{\"broken".utf8)
            server.seedFile(path: "/dav/AetherTerm/cloud_vault.json", data: brokenBytes, etag: "\"etag-corrupt\"")

            WebDAVMockURLProtocol.register(token: token) { req in
                server.handle(req)
            }
            defer { WebDAVMockURLProtocol.unregister(token: token) }

            let cfg = WebDAVSyncConfig(
                baseURLString: "https://dav.example.com/dav/",
                remoteFilePath: "AetherTerm/cloud_vault.json",
                authMode: .bearer
            )
            let creds = InMemorySyncCredentialStore()
            try creds.saveWebDAVSecret("secret_token", for: cfg)
            let backend = WebDAVSyncBackend(config: cfg, credentialStore: creds, urlSession: makeMockSession(token: token))

            let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("LocalSafeStore"))
            store.addSession(Session(name: "Safe-Prod-Host", host: "198.51.100.10", username: "ops"))

            let manager = iCloudSyncManager(
                storageBackend: backend,
                sessionStore: store,
                userDefaults: defaults
            )

            do {
                _ = try await manager.syncNow()
                XCTFail("Expected .payloadCorrupted error")
            } catch let err as iCloudSyncError {
                guard case .payloadCorrupted = err else {
                    return XCTFail("Expected .payloadCorrupted, got \(err)")
                }
            }

            // Local sessions untouched
            XCTAssertEqual(store.sessions.map(\.name), ["Safe-Prod-Host"])

            // Remote WebDAV server received <filePath>.corrupted.<timestamp> with exact broken bytes
            let corruptedPath = try XCTUnwrap(
                server.allFilePaths().first(where: { $0.hasPrefix("/dav/AetherTerm/cloud_vault.json.corrupted.") })
            )
            XCTAssertEqual(server.fileData(at: corruptedPath), brokenBytes)
        }
    }

    // MARK: - TC-WEBDAV-09: testConnection() PROPFIND Depth: 0 & Parent Folder Accessibility

    func testTC09_TestConnectionPropfindDepthZeroAndParentFolderCheckWithLatency() async throws {
        let token = "webdav-propfind-\(UUID().uuidString)"
        let capturedRequests = OSAllocatedUnfairLock<[(method: String, path: String, depth: String?)]>(initialState: [])
        let parentStatus = OSAllocatedUnfairLock<Int>(initialState: 207)
        let baseStatus = OSAllocatedUnfairLock<Int>(initialState: 207)

        WebDAVMockURLProtocol.register(token: token) { req in
            let path = req.url?.path ?? ""
            capturedRequests.withLock {
                $0.append((req.httpMethod ?? "", path, req.value(forHTTPHeaderField: "Depth")))
            }
            let code = path.contains("AetherTerm") ? parentStatus.withLock({ $0 }) : baseStatus.withLock({ $0 })
            return (HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { WebDAVMockURLProtocol.unregister(token: token) }

        let cfg = WebDAVSyncConfig(
            baseURLString: "https://dav.jianguoyun.com/dav/",
            remoteFilePath: "AetherTerm/cloud_vault.json",
            authMode: .basic,
            username: "user@example.com"
        )
        let creds = InMemorySyncCredentialStore()
        try creds.saveWebDAVSecret("jianguoyun_app_pwd", for: cfg)
        let backend = WebDAVSyncBackend(config: cfg, credentialStore: creds, urlSession: makeMockSession(token: token))

        // Case 1: Base 207 + Parent 207 -> success with latencyMs
        let ok207 = await backend.testConnection()
        XCTAssertTrue(ok207.isSuccess)
        XCTAssertEqual(ok207.sourceType, .webdav)
        XCTAssertNotNil(ok207.latencyMs)

        let calls = capturedRequests.withLock { $0 }
        XCTAssertGreaterThanOrEqual(calls.count, 2)
        XCTAssertEqual(calls[0].method, "PROPFIND")
        XCTAssertEqual(calls[0].depth, "0")
        XCTAssertEqual(calls[1].method, "PROPFIND")
        XCTAssertEqual(calls[1].depth, "0")

        // Case 2: Base 200 + Parent 404 (not created yet, will MKCOL on first sync) -> still succeeds
        baseStatus.withLock { $0 = 200 }
        parentStatus.withLock { $0 = 404 }
        let okFirstSetup = await backend.testConnection()
        XCTAssertTrue(okFirstSetup.isSuccess)

        // Case 3: Parent folder 403 Forbidden -> fails parent accessibility check
        parentStatus.withLock { $0 = 403 }
        let deniedParent = await backend.testConnection()
        XCTAssertFalse(deniedParent.isSuccess)
        XCTAssertTrue(deniedParent.message.contains("403"))

        // Case 4: Base 401 Unauthorized -> fails auth
        baseStatus.withLock { $0 = 401 }
        let authFail = await backend.testConnection()
        XCTAssertFalse(authFail.isSuccess)
        XCTAssertTrue(authFail.message.contains("401"))
    }

    // MARK: - TC-WEBDAV-10: End-to-End 2-Device Smart Merge, Sanitization & 412 Recovery via iCloudSyncManager

    @MainActor
    func testTC10_EndToEndTwoDeviceSmartMergeAndSourceRoutingOverWebDAV() async throws {
        try await withIsolatedDefaults { defaultsA in
            try await withIsolatedDefaults { defaultsB in
                let token = "webdav-e2e-\(UUID().uuidString)"
                let server = SimulatedWebDAVServer(rootPath: "/dav/")
                let expectedBasic = "Basic " + Data("ops@example.com:app_secret_99".utf8).base64EncodedString()
                server.expectedAuthHeader = expectedBasic

                WebDAVMockURLProtocol.register(token: token) { req in
                    server.handle(req)
                }
                defer { WebDAVMockURLProtocol.unregister(token: token) }

                let webdavCfg = WebDAVSyncConfig(
                    baseURLString: "https://dav.jianguoyun.com/dav/",
                    remoteFilePath: "AetherTerm/cloud_vault.json",
                    authMode: .basic,
                    username: "ops@example.com"
                )
                let creds = InMemorySyncCredentialStore()
                try creds.saveWebDAVSecret("app_secret_99", for: webdavCfg)
                let sharedMockSession = makeMockSession(token: token)

                var sourceCfg = SyncSourceConfiguration(sourceType: .webdav)
                sourceCfg.webdav = webdavCfg
                sourceCfg.save(to: defaultsA)
                sourceCfg.save(to: defaultsB)

                let storeA = SessionStore(baseDirectory: tempDir.appendingPathComponent("MacA"))
                let storeB = SessionStore(baseDirectory: tempDir.appendingPathComponent("MacB"))

                // Verify production buildDynamicBackend() directly constructs WebDAVSyncBackend when backendFactory is nil
                let directManager = iCloudSyncManager(
                    storageBackend: nil,
                    sessionStore: storeA,
                    stateStorageURL: tempDir.appendingPathComponent("directBase.json"),
                    userDefaults: defaultsA,
                    credentialStore: creds
                )
                XCTAssertTrue(directManager.activeBackend is WebDAVSyncBackend)
                XCTAssertEqual(directManager.activeSourceDisplayName, "WebDAV · dav.jianguoyun.com")

                let backendA = WebDAVSyncBackend(config: webdavCfg, credentialStore: creds, urlSession: sharedMockSession)
                let backendB = WebDAVSyncBackend(config: webdavCfg, credentialStore: creds, urlSession: sharedMockSession)

                let managerA = iCloudSyncManager(
                    storageBackend: nil,
                    sessionStore: storeA,
                    conflictStrategy: .smartMerge,
                    deviceId: "mac-a",
                    deviceName: "MacBook Pro A",
                    stateStorageURL: tempDir.appendingPathComponent("baseA.json"),
                    userDefaults: defaultsA,
                    credentialStore: creds,
                    backendFactory: { cfg in
                        XCTAssertEqual(cfg.sourceType, .webdav)
                        return backendA
                    }
                )
                XCTAssertEqual(managerA.activeSourceDisplayName, "WebDAV · dav.jianguoyun.com")

                let managerB = iCloudSyncManager(
                    storageBackend: nil,
                    sessionStore: storeB,
                    conflictStrategy: .smartMerge,
                    deviceId: "mac-b",
                    deviceName: "Mac Studio B",
                    stateStorageURL: tempDir.appendingPathComponent("baseB.json"),
                    userDefaults: defaultsB,
                    credentialStore: creds,
                    backendFactory: { _ in backendB }
                )
                managerB.updateSourceConfiguration(sourceCfg)

                // Device A adds a host (with sensitive env var that must be stripped in WebDAV payload)
                storeA.addSession(Session(
                    name: "Edge-Gateway-1",
                    host: "198.51.100.11",
                    username: "admin",
                    environmentVariables: ["ROLE": "edge", "API_SECRET": "TOP_SECRET_DO_NOT_UPLOAD"]
                ))
                _ = try await managerA.syncNow()

                let rawVault = try XCTUnwrap(server.fileData(at: "/dav/AetherTerm/cloud_vault.json"))
                let rawVaultString = String(decoding: rawVault, as: UTF8.self)
                XCTAssertFalse(rawVaultString.contains("TOP_SECRET_DO_NOT_UPLOAD"), "Sensitive env secrets must NEVER be uploaded to WebDAV")
                XCTAssertFalse(rawVaultString.contains("app_secret_99"), "WebDAV password must NEVER appear in payload JSON")

                // Device B pulls Edge-Gateway-1 and adds DB-Replica-2
                storeB.addSession(Session(
                    name: "DB-Replica-2",
                    host: "203.0.113.22",
                    username: "postgres"
                ))
                _ = try await managerB.syncNow()
                XCTAssertEqual(Set(storeB.sessions.map(\.name)), Set(["Edge-Gateway-1", "DB-Replica-2"]))

                // Device A pulls DB-Replica-2 while keeping its local API_SECRET intact!
                _ = try await managerA.syncNow()
                XCTAssertEqual(Set(storeA.sessions.map(\.name)), Set(["Edge-Gateway-1", "DB-Replica-2"]))
                let edgeOnA = try XCTUnwrap(storeA.sessions.first(where: { $0.name == "Edge-Gateway-1" }))
                XCTAssertEqual(edgeOnA.environmentVariables["API_SECRET"], "TOP_SECRET_DO_NOT_UPLOAD")

                // Live testConnection via managerA
                let connTest = await managerA.testActiveSourceConnection()
                XCTAssertTrue(connTest.isSuccess)
                XCTAssertEqual(connTest.sourceType, .webdav)
            }
        }
    }
}
