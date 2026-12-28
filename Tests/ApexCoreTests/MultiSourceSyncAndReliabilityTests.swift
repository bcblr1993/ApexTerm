import XCTest
import Foundation
import os
@testable import ApexCore

// MARK: - Deterministic Mock URLProtocol for GitHub REST API Tests

private final class SyncMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let handlerLock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func register(sessionToken: String, handler: @escaping Handler) {
        handlerLock.lock()
        handlers[sessionToken] = handler
        handlerLock.unlock()
    }

    static func unregister(sessionToken: String) {
        handlerLock.lock()
        handlers.removeValue(forKey: sessionToken)
        handlerLock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let token = request.value(forHTTPHeaderField: "X-Test-Session-Token") ?? "default"
        Self.handlerLock.lock()
        let handler = Self.handlers[token] ?? Self.handlers["default"]
        Self.handlerLock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }

        // Preserve HTTPBody when URLSession converts it to httpBodyStream
        var normalizedRequest = request
        if normalizedRequest.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count > 0 {
                    data.append(buffer, count: count)
                } else {
                    break
                }
            }
            normalizedRequest.httpBody = data
        }

        do {
            let (response, data) = try handler(normalizedRequest)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - Mock SSH Executor for SFTP Sync Backend Tests

private final class MockSyncSSHExecutor: SyncSSHCommandExecutor, @unchecked Sendable {
    struct Invocation: Sendable {
        let executablePath: String
        let arguments: [String]
        let environment: [String: String]
        let stdinData: Data?
    }

    private let lock = NSLock()
    private var _invocations: [Invocation] = []
    private var handler: @Sendable (Invocation) throws -> SyncSSHExecutionResult

    init(handler: @escaping @Sendable (Invocation) throws -> SyncSSHExecutionResult) {
        self.handler = handler
    }

    var invocations: [Invocation] {
        lock.lock()
        defer { lock.unlock() }
        return _invocations
    }

    func execute(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        stdinData: Data?
    ) async throws -> SyncSSHExecutionResult {
        let invocation = Invocation(
            executablePath: executablePath,
            arguments: arguments,
            environment: environment,
            stdinData: stdinData
        )
        let currentHandler = lock.withLock {
            _invocations.append(invocation)
            return handler
        }
        return try currentHandler(invocation)
    }
}

// MARK: - Slow / Hooked Backend for Concurrency & Mid-Flight Tests

private final class ControlledCloudBackend: CloudStorageBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storedData: Data?
    private var _readCount = 0
    private var _writeCount = 0
    private var _inFlightWrites = 0
    private var _corruptedBackups: [Data] = []
    var writeDelayNanos: UInt64 = 0
    var shouldFailWrite: Bool = false
    var onBeforeWriteComplete: (@Sendable () -> Void)?

    init(initialData: Data? = nil) {
        self.storedData = initialData
    }

    var readCount: Int {
        lock.lock(); defer { lock.unlock() }; return _readCount
    }

    var writeCount: Int {
        lock.lock(); defer { lock.unlock() }; return _writeCount
    }

    var inFlightWrites: Int {
        lock.lock(); defer { lock.unlock() }; return _inFlightWrites
    }

    var currentData: Data? {
        lock.lock(); defer { lock.unlock() }; return storedData
    }

    var corruptedBackups: [Data] {
        lock.lock(); defer { lock.unlock() }; return _corruptedBackups
    }

    func setRawData(_ data: Data?) {
        lock.lock(); storedData = data; lock.unlock()
    }

    func isCloudAvailable() -> Bool { true }

    func readPayloadData() throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        _readCount += 1
        return storedData
    }

    func writePayloadData(_ data: Data) throws {
        lock.lock()
        let fail = shouldFailWrite
        lock.unlock()
        if fail {
            throw iCloudSyncError.writeFailed("simulated network drop")
        }
        lock.lock()
        storedData = data
        _writeCount += 1
        lock.unlock()
    }

    func writePayloadDataAsync(_ data: Data) async throws {
        lock.withLock { _inFlightWrites += 1 }
        defer { lock.withLock { _inFlightWrites -= 1 } }
        if writeDelayNanos > 0 {
            try? await Task.sleep(nanoseconds: writeDelayNanos)
        }
        onBeforeWriteComplete?()
        try writePayloadData(data)
    }

    func removePayloadData() throws {
        lock.lock(); storedData = nil; lock.unlock()
    }

    func lastModifiedDate() -> Date? { Date() }
    func cloudVaultURL() -> URL? { nil }

    func backupCorruptedPayload(_ rawData: Data) async -> URL? {
        lock.withLock {
            _corruptedBackups.append(rawData)
        }
        return nil
    }
}

// MARK: - Zero-Plist In-Memory UserDefaults Double for Hermetic Tests

private final class InMemorySyncUserDefaults: UserDefaults, @unchecked Sendable {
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

// MARK: - Multi-Source Cloud Sync & Reliability TDD Test Suite

final class MultiSourceSyncAndReliabilityTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MultiSourceSyncTests_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    @MainActor
    private func withIsolatedDefaults(_ body: @MainActor (UserDefaults, String) async throws -> Void) async throws {
        let suite = "com.apexterm.tests.sync.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(InMemorySyncUserDefaults(suiteName: suite))
        defer { TestUserDefaultsCleanup.cleanup(suiteName: suite, defaults: defaults) }
        try await body(defaults, suite)
    }

    private func makeMockURLSession(token: String) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SyncMockURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Test-Session-Token": token]
        return URLSession(configuration: config)
    }

    // MARK: - TC-01: Repeated Multi-Cycle Sync Reliability (No Data Loss)

    @MainActor
    func testTC01_RepeatedMultiCycleSyncReliabilityNoDataLoss() async throws {
        try await withIsolatedDefaults { defaults, _ in
            let cloudDir = tempDir.appendingPathComponent("cloud_multi_cycle", isDirectory: true)
            let backend = FileSystemCloudStorageBackend(cloudDirectory: cloudDir)

            let storeA = SessionStore(baseDirectory: tempDir.appendingPathComponent("DeviceA"))
            let storeB = SessionStore(baseDirectory: tempDir.appendingPathComponent("DeviceB"))
            let bmA = SFTPBookmarkManager(defaults: defaults)
            let bmB = SFTPBookmarkManager(defaults: defaults)
            let tunA = SSHTunnelManager(baseDirectory: tempDir.appendingPathComponent("TunA"))
            let tunB = SSHTunnelManager(baseDirectory: tempDir.appendingPathComponent("TunB"))

            let managerA = iCloudSyncManager(
                storageBackend: backend,
                sessionStore: storeA,
                bookmarkManager: bmA,
                tunnelManager: tunA,
                conflictStrategy: .smartMerge,
                deviceId: "mac-a",
                deviceName: "MacBook Pro A",
                stateStorageURL: tempDir.appendingPathComponent("baseA.json"),
                userDefaults: defaults
            )
            let managerB = iCloudSyncManager(
                storageBackend: backend,
                sessionStore: storeB,
                bookmarkManager: bmB,
                tunnelManager: tunB,
                conflictStrategy: .smartMerge,
                deviceId: "mac-b",
                deviceName: "Mac Studio B",
                stateStorageURL: tempDir.appendingPathComponent("baseB.json"),
                userDefaults: defaults
            )

            var expectedIDs = Set<UUID>()
            for cycle in 1...6 {
                let sA = Session(name: "A-Host-\(cycle)", host: "10.1.0.\(cycle)", username: "ops", updatedAt: Date().addingTimeInterval(Double(cycle * 10)))
                storeA.addSession(sA)
                expectedIDs.insert(sA.id)
                _ = try await managerA.syncNow()

                let sB = Session(name: "B-Host-\(cycle)", host: "10.2.0.\(cycle)", username: "deploy", updatedAt: Date().addingTimeInterval(Double(cycle * 10 + 5)))
                storeB.addSession(sB)
                expectedIDs.insert(sB.id)
                _ = try await managerB.syncNow()

                _ = try await managerA.syncNow()
            }

            XCTAssertEqual(Set(storeA.sessions.map(\.id)), expectedIDs)
            XCTAssertEqual(Set(storeB.sessions.map(\.id)), expectedIDs)
            XCTAssertEqual(storeA.sessions.count, 12)
            XCTAssertEqual(storeB.sessions.count, 12)
        }
    }

    // MARK: - TC-02: Concurrent Sync Calls Serialize & Coalesce Without Dropping

    @MainActor
    func testTC02_ConcurrentSyncRequestsSerializeAndCoalesceWithoutDropping() async throws {
        try await withIsolatedDefaults { defaults, _ in
            let backend = ControlledCloudBackend()
            backend.writeDelayNanos = 250_000_000 // 250ms window so concurrent callers reliably coalesce under CI load

            let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("CoalesceStore"))
            store.addSession(Session(name: "Initial-Host", host: "10.0.0.1", username: "ops"))

            let manager = iCloudSyncManager(
                storageBackend: backend,
                sessionStore: store,
                conflictStrategy: .smartMerge,
                userDefaults: defaults
            )

            let t1 = Task { try await manager.syncNow() }
            let enterDeadline = Date().addingTimeInterval(3.0)
            while Date() < enterDeadline && backend.inFlightWrites == 0 {
                try await Task.sleep(nanoseconds: 5_000_000)
            }

            // Add another session while sync #1 is in flight and trigger 3 concurrent sync requests
            store.addSession(Session(name: "Queued-Host", host: "10.0.0.2", username: "ops"))
            let t2 = Task { try await manager.syncNow() }
            let t3 = Task { try await manager.syncNow() }
            let t4 = Task { try await manager.syncNow() }

            let r1 = try await t1.value
            let r2 = try await t2.value
            let r3 = try await t3.value
            let r4 = try await t4.value

            XCTAssertGreaterThanOrEqual(r1.totalSessionsCount, 1)
            XCTAssertEqual(r2.totalSessionsCount, 2)
            XCTAssertEqual(r3.totalSessionsCount, 2)
            XCTAssertEqual(r4.totalSessionsCount, 2)
            // Coalesced: 1 initial sync + 1 coalesced follow-up sync (not 4 separate writes!)
            XCTAssertEqual(backend.writeCount, 2)

            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            let persisted = try dec.decode(iCloudSyncPayload.self, from: try XCTUnwrap(backend.currentData))
            XCTAssertEqual(Set(persisted.sessions.map(\.name)), Set(["Initial-Host", "Queued-Host"]))
        }
    }

    // MARK: - TC-03: Newly Created Local Item During In-Flight Pull/Write Is Never Lost

    @MainActor
    func testTC03_MidFlightLocalCreationDuringRemotePullIsNeverLost() async throws {
        try await withIsolatedDefaults { defaults, _ in
            let remoteOnly = Session(name: "Remote-Node", host: "198.51.100.5", username: "remote")
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            let initialRemoteData = try enc.encode(iCloudSyncPayload(sessions: [remoteOnly]))

            let backend = ControlledCloudBackend(initialData: initialRemoteData)
            backend.writeDelayNanos = 50_000_000

            let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("MidFlightLocal"))
            store.addSession(Session(name: "Existing-Local", host: "10.0.0.10", username: "ops"))

            let injectedFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
            backend.onBeforeWriteComplete = {
                let shouldInject = injectedFlag.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if shouldInject {
                    DispatchQueue.main.sync {
                        store.addSession(Session(name: "Created-Mid-Flight", host: "10.0.0.99", username: "ops"))
                    }
                }
            }

            let manager = iCloudSyncManager(
                storageBackend: backend,
                sessionStore: store,
                conflictStrategy: .smartMerge,
                userDefaults: defaults
            )

            _ = try await manager.syncNow()

            // Wait briefly if a follow-up sync was enqueued to push the mid-flight item
            try await Task.sleep(nanoseconds: 120_000_000)

            let localNames = Set(store.sessions.map(\.name))
            XCTAssertTrue(localNames.contains("Existing-Local"))
            XCTAssertTrue(localNames.contains("Remote-Node"))
            XCTAssertTrue(localNames.contains("Created-Mid-Flight"), "Session created while sync write was in flight must NEVER be lost")
        }
    }

    // MARK: - TC-04: Smart Merge Preserves Local ProxyCommand, Sensitive Env & Keychain Refs

    @MainActor
    func testTC04_SmartMergePreservesLocalProxyCommandSensitiveEnvAndKeychainRefs() async throws {
        try await withIsolatedDefaults { defaults, _ in
            let cloudDir = tempDir.appendingPathComponent("cloud_secrets", isDirectory: true)
            let backend = FileSystemCloudStorageBackend(cloudDirectory: cloudDir)
            let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("LocalSecrets"))

            let id = UUID()
            let t0 = Date().addingTimeInterval(-600)
            let local = Session(
                id: id,
                name: "Bastion",
                host: "192.0.2.10",
                username: "ops",
                authMethod: .password(keychainRef: "ssh_\(id.uuidString)"),
                proxyCommand: "ssh -W %h:%p https://admin:topsecret@corp.proxy:8443",
                environmentVariables: ["ENV": "prod", "DB_PASSWORD": "db_secret_value"],
                updatedAt: t0
            )
            store.addSession(local)

            let manager = iCloudSyncManager(
                storageBackend: backend,
                sessionStore: store,
                conflictStrategy: .smartMerge,
                userDefaults: defaults
            )
            _ = try await manager.syncNow()

            // Remote edits the same session with empty password ref and redacted proxyCommand
            let t1 = t0.addingTimeInterval(120)
            let remoteSession = Session(
                id: id,
                name: "Bastion Updated",
                host: "192.0.2.10",
                username: "ops",
                authMethod: .password(keychainRef: ""),
                proxyCommand: "ssh -W %h:%p https://<REDACTED>@corp.proxy:8443",
                environmentVariables: ["ENV": "prod-west"],
                updatedAt: t1
            )
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            try backend.writePayloadData(try enc.encode(iCloudSyncPayload(sessions: [remoteSession], itemUpdatedAt: [id: t1])))

            _ = try await manager.syncNow()

            let merged = try XCTUnwrap(store.sessions.first(where: { $0.id == id }))
            XCTAssertEqual(merged.name, "Bastion Updated")
            XCTAssertEqual(merged.proxyCommand, "ssh -W %h:%p https://admin:topsecret@corp.proxy:8443")
            XCTAssertEqual(merged.environmentVariables["DB_PASSWORD"], "db_secret_value")
            XCTAssertEqual(merged.environmentVariables["ENV"], "prod-west")
            XCTAssertEqual(merged.authMethod, .password(keychainRef: "ssh_\(id.uuidString)"))
        }
    }

    // MARK: - TC-05: Failed Remote Write Does Not Advance Baseline & Increments Failure Count

    @MainActor
    func testTC05_FailedRemoteWriteDoesNotAdvanceBaselineOrMutateLocal() async throws {
        try await withIsolatedDefaults { defaults, _ in
            let remote = Session(name: "Remote-Only", host: "10.0.1.1", username: "ops")
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            let backend = ControlledCloudBackend(initialData: try enc.encode(iCloudSyncPayload(sessions: [remote])))
            backend.shouldFailWrite = true

            let baselineURL = tempDir.appendingPathComponent("fail_baseline.json")
            let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("FailLocal"))
            store.addSession(Session(name: "Local-Safe", host: "10.0.2.2", username: "ops"))

            let manager = iCloudSyncManager(
                storageBackend: backend,
                sessionStore: store,
                conflictStrategy: .smartMerge,
                stateStorageURL: baselineURL,
                userDefaults: defaults
            )

            do {
                _ = try await manager.syncNow()
                XCTFail("Expected sync to throw on failed write")
            } catch {
                // expected
            }

            XCTAssertEqual(manager.consecutiveFailureCount, 1)
            XCTAssertFalse(manager.showSuccessPulse)
            XCTAssertEqual(store.sessions.map(\.name), ["Local-Safe"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: baselineURL.path))

            // Second failure increments count to 2
            do { _ = try await manager.syncNow() } catch {}
            XCTAssertEqual(manager.consecutiveFailureCount, 2)

            // Recovery resets consecutiveFailureCount to 0
            backend.shouldFailWrite = false
            _ = try await manager.syncNow()
            XCTAssertEqual(manager.consecutiveFailureCount, 0)
        }
    }

    // MARK: - TC-06: Corrupted / Truncated Remote JSON Creates .corrupted Backup & Preserves Local

    @MainActor
    func testTC06_CorruptedAndTruncatedRemoteJSONCreatesCorruptedBackupAndPreservesLocal() async throws {
        try await withIsolatedDefaults { defaults, _ in
            let cloudDir = tempDir.appendingPathComponent("corrupt_cloud", isDirectory: true)
            let backend = FileSystemCloudStorageBackend(cloudDirectory: cloudDir)
            let truncatedJSON = "{\"version\":2,\"sessions\":[{\"name\":\"cut-off"
            try Data(truncatedJSON.utf8).write(to: cloudDir.appendingPathComponent("cloud_vault.json"))

            let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("SafeLocal"))
            store.addSession(Session(name: "Keep-Me", host: "10.9.9.9", username: "admin"))

            let manager = iCloudSyncManager(
                storageBackend: backend,
                sessionStore: store,
                userDefaults: defaults
            )

            do {
                _ = try await manager.syncNow()
                XCTFail("Expected payloadCorrupted error")
            } catch let err as iCloudSyncError {
                guard case .payloadCorrupted = err else {
                    return XCTFail("Expected .payloadCorrupted, got \(err)")
                }
            }

            // Local store untouched
            XCTAssertEqual(store.sessions.map(\.name), ["Keep-Me"])

            // Automatic .corrupted backup exists with the exact truncated bytes
            let files = try FileManager.default.contentsOfDirectory(atPath: cloudDir.path)
            let backupFile = try XCTUnwrap(files.first(where: { $0.hasPrefix("cloud_vault.json.corrupted.") }))
            let backupContents = try String(contentsOf: cloudDir.appendingPathComponent(backupFile), encoding: .utf8)
            XCTAssertEqual(backupContents, truncatedJSON)
        }
    }

    // MARK: - TC-07: Debounced Push Coalesces Rapid Edits Into Single Sync

    @MainActor
    func testTC07_DebouncedPushCoalescesRapidEditsIntoSingleSync() async throws {
        try await withIsolatedDefaults { defaults, _ in
            let backend = ControlledCloudBackend()
            let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("DebounceStore"))

            let manager = iCloudSyncManager(
                storageBackend: backend,
                sessionStore: store,
                userDefaults: defaults,
                debounceIntervalOverride: 0.06
            )
            manager.pushOnChangeEnabled = true

            // Fire 8 rapid edit triggers within 20ms -> must coalesce into 1 single sync!
            for i in 1...8 {
                store.addSession(Session(name: "Fast-\(i)", host: "10.0.0.\(i)", username: "ops"))
                manager.scheduleDebouncedSync(reason: "edit_\(i)")
            }
            XCTAssertTrue(manager.hasPendingDebouncedSync)

            try await Task.sleep(nanoseconds: 160_000_000)

            XCTAssertEqual(backend.writeCount, 1, "Rapid debounced triggers must coalesce into a single remote write")
            XCTAssertEqual(manager.lastSyncResult?.totalSessionsCount, 8)

            // When pushOnChangeEnabled == false, scheduleDebouncedSync does nothing
            manager.pushOnChangeEnabled = false
            manager.scheduleDebouncedSync(reason: "disabled_edit")
            XCTAssertFalse(manager.hasPendingDebouncedSync)
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(backend.writeCount, 1)
        }
    }

    // MARK: - TC-08: Store Changes Trigger Auto Push Without Remote-Apply Feedback Loop

    @MainActor
    func testTC08_StoreObjectWillChangeTriggersDebouncedPushWithoutFeedbackLoop() async throws {
        try await withIsolatedDefaults { defaults, _ in
            let backend = ControlledCloudBackend()
            let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("AutoPushStore"))

            let manager = iCloudSyncManager(
                storageBackend: backend,
                sessionStore: store,
                userDefaults: defaults,
                debounceIntervalOverride: 0.05
            )
            manager.pushOnChangeEnabled = true
            manager.isAutoSyncEnabled = true

            // Local mutation via SessionStore automatically triggers debounced push
            store.addSession(Session(name: "AutoPushed-Host", host: "10.8.0.1", username: "ops"))
            try await Task.sleep(nanoseconds: 150_000_000)
            XCTAssertEqual(backend.writeCount, 1)

            // Wait another debounce window to guarantee applying merged payload did NOT trigger a second feedback sync!
            try await Task.sleep(nanoseconds: 120_000_000)
            XCTAssertEqual(backend.writeCount, 1, "Applying sync result must not trigger an infinite push loop")
        }
    }

    // MARK: - TC-09: Configurable Periodic Sync Interval Options & Manual-Only

    @MainActor
    func testTC09_ConfigurablePeriodicSyncIntervalOptionsAndManualOnly() async throws {
        try await withIsolatedDefaults { defaults, _ in
            XCTAssertEqual(SyncIntervalOption.fifteenMinutes.intervalSeconds, 900)
            XCTAssertEqual(SyncIntervalOption.thirtyMinutes.intervalSeconds, 1800)
            XCTAssertEqual(SyncIntervalOption.oneHour.intervalSeconds, 3600)
            XCTAssertNil(SyncIntervalOption.manualOnly.intervalSeconds)

            let backend = ControlledCloudBackend()
            let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("IntervalStore"))
            let manager = iCloudSyncManager(
                storageBackend: backend,
                sessionStore: store,
                userDefaults: defaults
            )

            // Default interval is .oneHour (3600s)
            XCTAssertEqual(manager.syncInterval, .oneHour)
            XCTAssertNil(manager.activePeriodicTimerInterval, "Timer inactive when auto sync is off")

            manager.isAutoSyncEnabled = true
            XCTAssertEqual(manager.activePeriodicTimerInterval, 3600)

            manager.syncInterval = .fifteenMinutes
            XCTAssertEqual(manager.activePeriodicTimerInterval, 900)

            manager.syncInterval = .thirtyMinutes
            XCTAssertEqual(manager.activePeriodicTimerInterval, 1800)

            manager.syncInterval = .manualOnly
            XCTAssertNil(manager.activePeriodicTimerInterval, "manualOnly must stop periodic timer")
        }
    }

    // MARK: - TC-10: SyncSourceConfiguration UserDefaults Persistence & Zero Secrets

    @MainActor
    func testTC10_SyncSourceConfigurationUserDefaultsPersistenceAndZeroSecretStorage() async throws {
        try await withIsolatedDefaults { defaults, _ in
            var config = SyncSourceConfiguration()
            config.sourceType = .githubRepo
            config.syncInterval = .thirtyMinutes
            config.pushOnChangeEnabled = false
            config.github.repositoryInput = "acme/aether-vault"
            config.github.branch = "sync-prod"
            config.github.filePath = "vault/aether.json"
            config.sftp.host = "backup.example.com"
            config.sftp.port = 2222
            config.sftp.username = "syncer"
            config.sftp.remotePath = "~/.aetherterm/vault.json"

            config.save(to: defaults)

            let reloaded = SyncSourceConfiguration.load(from: defaults)
            XCTAssertEqual(reloaded, config)
            XCTAssertEqual(reloaded.activeSourceDisplayName, "GitHub · acme/aether-vault")

            // Verify UserDefaults keys use sync.source.* prefix
            let keys = defaults.dictionaryRepresentation().keys
            XCTAssertTrue(keys.contains("sync.source.type"))
            XCTAssertTrue(keys.contains("sync.source.interval"))
            XCTAssertTrue(keys.contains("sync.source.pushOnChange"))

            SyncSourceConfiguration.reset(in: defaults)
            let afterReset = SyncSourceConfiguration.load(from: defaults)
            XCTAssertEqual(afterReset.sourceType, .iCloud)
            XCTAssertEqual(afterReset.syncInterval, .oneHour)
            XCTAssertTrue(afterReset.pushOnChangeEnabled)
        }
    }

    // MARK: - TC-11: GitHub Repository URL / Shorthand Parsing

    func testTC11_GitHubRepositoryURLParsingValidFormats() throws {
        let cases: [(String, String, String)] = [
            ("https://github.com/octocat/hello-world", "octocat", "hello-world"),
            ("https://github.com/octocat/hello-world.git", "octocat", "hello-world"),
            ("https://github.com/octocat/hello-world/", "octocat", "hello-world"),
            ("git@github.com:octocat/hello-world.git", "octocat", "hello-world"),
            ("git@github.com:octocat/my.vault_repo", "octocat", "my.vault_repo"),
            ("octocat/hello-world", "octocat", "hello-world")
        ]

        for (input, expectedOwner, expectedRepo) in cases {
            let parsed = try GitHubSyncBackend.parseRepository(input)
            XCTAssertEqual(parsed.owner, expectedOwner, "Failed owner for \(input)")
            XCTAssertEqual(parsed.repo, expectedRepo, "Failed repo for \(input)")
        }
    }

    // MARK: - TC-12: GitHub Validation Rejects Traversal, Control Chars & Insecure URLs

    func testTC12_GitHubRepositoryAndPathValidationRejectsTraversalAndControlChars() {
        let invalidRepos = [
            "",
            "   ",
            "only-owner",
            "http://github.com/owner/repo",
            "https://evil.example.com/owner/repo",
            "owner/../evil",
            "owner/repo\nHeader: inject",
            "owner/repo/extra/path"
        ]
        for bad in invalidRepos {
            XCTAssertThrowsError(try GitHubSyncBackend.parseRepository(bad), "Expected failure for \(bad)")
        }

        let invalidPaths = [
            "",
            "/etc/passwd",
            "aetherterm/../../secret.json",
            "vault\\windows.json",
            "vault/bad\u{0000}file.json",
            "vault//double-slash.json",
            "vault/line\nbreak.json"
        ]
        for badPath in invalidPaths {
            XCTAssertThrowsError(try GitHubSyncBackend.validateFilePath(badPath), "Expected path rejection for \(badPath)")
        }

        XCTAssertEqual(try? GitHubSyncBackend.validateFilePath("aetherterm/cloud_vault.json"), "aetherterm/cloud_vault.json")
        XCTAssertThrowsError(try GitHubSyncBackend.validateBranch("main..evil"))
        XCTAssertThrowsError(try GitHubSyncBackend.validateBranch("branch with space"))
        XCTAssertEqual(try? GitHubSyncBackend.validateBranch("main"), "main")
    }

    // MARK: - TC-13: GitHub Contents API 404 First Push Creates File & Caches SHA

    func testTC13_GitHubContentsAPIFirstPush404CreatesFileAndCachesSHA() async throws {
        let token = "gh-test-\(UUID().uuidString)"
        let capturedRequests = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])

        SyncMockURLProtocol.register(sessionToken: token) { request in
            capturedRequests.withLock { $0.append(request) }
            let url = request.url!
            if request.httpMethod == "GET" {
                let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
                return (resp, Data("{\"message\":\"Not Found\"}".utf8))
            } else {
                let resp = HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil)!
                let body = "{\"content\":{\"sha\":\"sha_created_001\"}}"
                return (resp, Data(body.utf8))
            }
        }
        defer { SyncMockURLProtocol.unregister(sessionToken: token) }

        let creds = InMemorySyncCredentialStore()
        try creds.saveSecret("ghp_test_token_secret_123", forKey: "sync.github.pat")

        let config = GitHubSyncConfig(repositoryInput: "octocat/vault", branch: "main", filePath: "aetherterm/cloud_vault.json")
        let backend = GitHubSyncBackend(config: config, credentialStore: creds, urlSession: makeMockURLSession(token: token))

        let initialRead = try await backend.readPayloadDataAsync()
        XCTAssertNil(initialRead)
        XCTAssertNil(backend.cachedSHA)

        let payloadBytes = Data("{\"version\":2}".utf8)
        try await backend.writePayloadDataAsync(payloadBytes)
        XCTAssertEqual(backend.cachedSHA, "sha_created_001")

        let reqs = capturedRequests.withLock { $0 }
        XCTAssertEqual(reqs.count, 2)
        XCTAssertEqual(reqs[0].value(forHTTPHeaderField: "Authorization"), "Bearer ghp_test_token_secret_123")
        let putBody = try XCTUnwrap(reqs[1].httpBody)
        let putJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: putBody) as? [String: Any])
        XCTAssertNil(putJSON["sha"], "First push after 404 must omit sha")
        XCTAssertEqual(putJSON["branch"] as? String, "main")
        XCTAssertEqual(putJSON["content"] as? String, payloadBytes.base64EncodedString())
    }

    // MARK: - TC-14: GitHub Contents API GET/PUT Roundtrip with Base64 & SHA Optimistic Lock

    @MainActor
    func testTC14_GitHubContentsAPIGetPutRoundtripWithBase64AndSHALock() async throws {
        try await withIsolatedDefaults { defaults, _ in
            let token = "gh-rt-\(UUID().uuidString)"
            let remoteSession = Session(name: "GitHub-Remote-Host", host: "203.0.113.10", username: "gitops")
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            let remoteBytes = try enc.encode(iCloudSyncPayload(sessions: [remoteSession]))
            // GitHub returns Base64 wrapped with newlines every 60 chars
            let chunkedBase64 = remoteBytes.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])

            let capturedPutSHA = OSAllocatedUnfairLock<String?>(initialState: nil)
            let storedBytes = OSAllocatedUnfairLock<Data?>(initialState: nil)

            SyncMockURLProtocol.register(sessionToken: token) { request in
                let url = request.url!
                if request.httpMethod == "GET" {
                    let json: [String: Any] = [
                        "sha": "sha_remote_v1",
                        "encoding": "base64",
                        "content": chunkedBase64
                    ]
                    let data = try JSONSerialization.data(withJSONObject: json)
                    return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
                } else {
                    let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
                    let putSHA = body?["sha"] as? String
                    capturedPutSHA.withLock { $0 = putSHA }
                    if let b64 = body?["content"] as? String, let decoded = Data(base64Encoded: b64) {
                        storedBytes.withLock { $0 = decoded }
                    }
                    let resp = "{\"content\":{\"sha\":\"sha_remote_v2\"}}"
                    return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(resp.utf8))
                }
            }
            defer { SyncMockURLProtocol.unregister(sessionToken: token) }

            let creds = InMemorySyncCredentialStore()
            try creds.saveSecret("ghp_roundtrip_token", forKey: "sync.github.pat")
            let config = GitHubSyncConfig(repositoryInput: "git@github.com:team/aether-sync.git")
            let backend = GitHubSyncBackend(config: config, credentialStore: creds, urlSession: makeMockURLSession(token: token))

            let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("GHLocal"))
            store.addSession(Session(name: "Local-Host", host: "10.0.0.5", username: "dev"))

            let manager = iCloudSyncManager(
                storageBackend: backend,
                sessionStore: store,
                conflictStrategy: .smartMerge,
                userDefaults: defaults
            )

            let result = try await manager.syncNow()
            XCTAssertEqual(result.totalSessionsCount, 2)
            XCTAssertEqual(capturedPutSHA.withLock { $0 }, "sha_remote_v1", "PUT must send cached remote SHA for optimistic locking")
            XCTAssertEqual(backend.cachedSHA, "sha_remote_v2")
            XCTAssertEqual(Set(store.sessions.map(\.name)), Set(["GitHub-Remote-Host", "Local-Host"]))
            XCTAssertNotNil(storedBytes.withLock { $0 })
        }
    }

    // MARK: - TC-15: GitHub HTTP 409/422 SHA Conflict Detection & Conflict State Flag

    @MainActor
    func testTC15_GitHubContentsAPI409And422ConflictSurfacesClearErrorAndSetsConflictFlag() async throws {
        try await withIsolatedDefaults { defaults, _ in
            for statusCode in [409, 422] {
                let token = "gh-conflict-\(statusCode)-\(UUID().uuidString)"
                let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
                let emptyPayloadB64 = try enc.encode(iCloudSyncPayload()).base64EncodedString()

                SyncMockURLProtocol.register(sessionToken: token) { request in
                    let url = request.url!
                    if request.httpMethod == "GET" {
                        let json: [String: Any] = ["sha": "stale_sha_\(statusCode)", "encoding": "base64", "content": emptyPayloadB64]
                        return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: json))
                    } else {
                        let errBody = "{\"message\":\"cloud_vault.json does not match stale_sha\"}"
                        return (HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: nil)!, Data(errBody.utf8))
                    }
                }
                defer { SyncMockURLProtocol.unregister(sessionToken: token) }

                let creds = InMemorySyncCredentialStore()
                try creds.saveSecret("ghp_conflict_tok", forKey: "sync.github.pat")
                let backend = GitHubSyncBackend(
                    config: GitHubSyncConfig(repositoryInput: "acme/vault"),
                    credentialStore: creds,
                    urlSession: makeMockURLSession(token: token)
                )
                let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("GHConflict_\(statusCode)"))
                let manager = iCloudSyncManager(storageBackend: backend, sessionStore: store, userDefaults: defaults)

                do {
                    _ = try await manager.syncNow()
                    XCTFail("Expected conflict error for HTTP \(statusCode)")
                } catch let error as iCloudSyncError {
                    guard case .mergeFailed(let msg) = error else {
                        return XCTFail("Expected .mergeFailed for HTTP \(statusCode), got \(error)")
                    }
                    XCTAssertTrue(msg.contains("SHA") || msg.contains("冲突") || msg.contains("\(statusCode)"))
                }

                XCTAssertTrue(manager.hasConflict, "hasConflict must be true after HTTP \(statusCode) SHA conflict")
                XCTAssertNil(backend.cachedSHA, "Stale SHA must be invalidated after conflict")
            }
        }
    }

    // MARK: - TC-16: GitHub 401/403 Auth Diagnostics & testConnection()

    func testTC16_GitHubContentsAPI401And403AuthErrorsAndTestConnection() async throws {
        let token = "gh-auth-\(UUID().uuidString)"
        let mode = OSAllocatedUnfairLock<Int>(initialState: 401)

        SyncMockURLProtocol.register(sessionToken: token) { request in
            let url = request.url!
            let code = mode.withLock { $0 }
            if code == 200 {
                let body = "{\"full_name\":\"acme/vault\",\"default_branch\":\"main\",\"permissions\":{\"push\":true,\"pull\":true}}"
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            let msg = code == 401 ? "Bad credentials" : "Resource not accessible by personal access token"
            return (HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!, Data("{\"message\":\"\(msg)\"}".utf8))
        }
        defer { SyncMockURLProtocol.unregister(sessionToken: token) }

        let creds = InMemorySyncCredentialStore()
        try creds.saveSecret("ghp_invalid", forKey: "sync.github.pat")
        let backend = GitHubSyncBackend(
            config: GitHubSyncConfig(repositoryInput: "https://github.com/acme/vault.git"),
            credentialStore: creds,
            urlSession: makeMockURLSession(token: token)
        )

        // 401 on read & testConnection
        do {
            _ = try await backend.readPayloadDataAsync()
            XCTFail("Expected 401 error")
        } catch let err as iCloudSyncError {
            XCTAssertTrue(err.localizedDescription.contains("401"))
        }
        let fail401 = await backend.testConnection()
        XCTAssertFalse(fail401.isSuccess)
        XCTAssertTrue(fail401.message.contains("401"))

        // 403 on testConnection
        mode.withLock { $0 = 403 }
        let fail403 = await backend.testConnection()
        XCTAssertFalse(fail403.isSuccess)
        XCTAssertTrue(fail403.message.contains("403"))

        // 200 success on testConnection
        mode.withLock { $0 = 200 }
        let ok = await backend.testConnection()
        XCTAssertTrue(ok.isSuccess)
        XCTAssertTrue(ok.message.contains("acme/vault"))
        XCTAssertNotNil(ok.latencyMs)
    }

    // MARK: - TC-17: SFTP Remote Path Validation & POSIX Quoting Security

    func testTC17_SFTPRemotePathValidationAndPOSIXQuotingSecurity() throws {
        let invalidPaths = [
            "",
            "relative/path.json",
            "~/.aetherterm/../../etc/passwd",
            "/tmp/evil;rm -rf /",
            "/tmp/$(whoami)/vault.json",
            "/tmp/`id`/vault.json",
            "/tmp/a|b.json",
            "/tmp/a\nb.json",
            "/tmp/dir/",
            "~/"
        ]
        for bad in invalidPaths {
            XCTAssertThrowsError(try SFTPSyncBackend.validateRemotePath(bad), "Expected rejection for \(bad)")
        }

        let validHome = try SFTPSyncBackend.validateRemotePath("~/.aetherterm/cloud_vault.json")
        XCTAssertEqual(SFTPSyncBackend.posixQuotedRemotePath(validHome), "\"$HOME\"/'.aetherterm/cloud_vault.json'")

        let validWithSpaceAndQuote = try SFTPSyncBackend.validateRemotePath("/srv/ops's dir/cloud vault.json")
        XCTAssertEqual(SFTPSyncBackend.posixQuotedRemotePath(validWithSpaceAndQuote), "'/srv/ops'\\''s dir/cloud vault.json'")
    }

    // MARK: - TC-18: SFTP Backend SSH Arguments Use `--` & Zero Plaintext Secret in Argv

    func testTC18_SFTPBackendSSHArgumentsUseDoubleDashAndNoPlaintextSecretInArgv() async throws {
        let executor = MockSyncSSHExecutor { _ in
            SyncSSHExecutionResult(exitCode: 44, stdout: Data(), stderr: Data())
        }
        let creds = InMemorySyncCredentialStore()
        try creds.saveSecret("UltraSecretSftpPass!", forKey: "sync.sftp.password")

        let config = SFTPSyncConfig(
            host: "sftp.example.com",
            port: 2222,
            username: "syncuser",
            authMode: .agent,
            remotePath: "~/.aetherterm/cloud_vault.json"
        )
        let backend = SFTPSyncBackend(config: config, credentialStore: creds, executor: executor)
        let data = try await backend.readPayloadDataAsync()
        XCTAssertNil(data)

        let inv = try XCTUnwrap(executor.invocations.first)
        XCTAssertEqual(inv.executablePath, "/usr/bin/ssh")
        XCTAssertTrue(inv.arguments.contains("BatchMode=yes"))
        XCTAssertTrue(inv.arguments.contains("-p"))
        XCTAssertTrue(inv.arguments.contains("2222"))
        let dashDashIdx = try XCTUnwrap(inv.arguments.firstIndex(of: "--"))
        XCTAssertEqual(inv.arguments[dashDashIdx + 1], "syncuser@sftp.example.com")
        // Verify password never appears in argv
        XCTAssertFalse(inv.arguments.joined(separator: " ").contains("UltraSecretSftpPass!"))
    }

    // MARK: - TC-19: SFTP Backend Atomic Write (.tmp.<UUID> + .bak + mv -f) & Roundtrip

    @MainActor
    func testTC19_SFTPBackendAtomicWriteBackupAndReadRoundtripViaMockExecutor() async throws {
        try await withIsolatedDefaults { defaults, _ in
            let remoteFile = OSAllocatedUnfairLock<Data?>(initialState: nil)
            let capturedWriteCommand = OSAllocatedUnfairLock<String?>(initialState: nil)

            let executor = MockSyncSSHExecutor { invocation in
                let cmd = invocation.arguments.last ?? ""
                if let stdin = invocation.stdinData {
                    capturedWriteCommand.withLock { $0 = cmd }
                    remoteFile.withLock { $0 = stdin }
                    return SyncSSHExecutionResult(exitCode: 0, stdout: Data(), stderr: Data())
                } else {
                    if let current = remoteFile.withLock({ $0 }) {
                        return SyncSSHExecutionResult(exitCode: 0, stdout: current, stderr: Data())
                    }
                    return SyncSSHExecutionResult(exitCode: 44, stdout: Data(), stderr: Data())
                }
            }

            let config = SFTPSyncConfig(
                host: "nas.internal",
                port: 22,
                username: "backup",
                authMode: .privateKey,
                privateKeyPath: "~/.ssh/id_ed25519",
                remotePath: "~/.aetherterm/cloud_vault.json"
            )
            let backend = SFTPSyncBackend(config: config, credentialStore: InMemorySyncCredentialStore(), executor: executor)

            let storeA = SessionStore(baseDirectory: tempDir.appendingPathComponent("SFTPA"))
            storeA.addSession(Session(name: "NAS-Synced-Host", host: "10.50.0.1", username: "root"))
            let managerA = iCloudSyncManager(storageBackend: backend, sessionStore: storeA, userDefaults: defaults)

            _ = try await managerA.syncNow()

            // Verify atomic remote write shell command uses tmp.<UUID>, chmod 600, .bak, and mv -f
            let writeCmd = try XCTUnwrap(capturedWriteCommand.withLock { $0 })
            XCTAssertTrue(writeCmd.contains(".tmp."), "Must stage into .tmp.<UUID>")
            XCTAssertTrue(writeCmd.contains("chmod 600"), "Must enforce 0600 permissions")
            XCTAssertTrue(writeCmd.contains(".bak"), "Must back up existing vault to .bak")
            XCTAssertTrue(writeCmd.contains("mv -f"), "Must atomically swap via mv -f")
            XCTAssertTrue(writeCmd.contains("mkdir -p"), "Must ensure parent directory exists")

            // Device B pulls from the same SFTP backend and receives NAS-Synced-Host
            let storeB = SessionStore(baseDirectory: tempDir.appendingPathComponent("SFTPB"))
            let managerB = iCloudSyncManager(storageBackend: backend, sessionStore: storeB, userDefaults: defaults)
            _ = try await managerB.syncNow()

            XCTAssertEqual(storeB.sessions.map(\.name), ["NAS-Synced-Host"])
        }
    }

    // MARK: - TC-20: SFTP Backend Existing Session Resolution & testConnection()

    func testTC20_SFTPBackendExistingSessionResolutionAndTestConnection() async throws {
        let session = Session(
            name: "Prod Storage",
            host: "storage.prod.internal",
            port: 2202,
            username: "vaultops",
            authMethod: .privateKey(keychainRef: "~/.ssh/prod_key", passphraseRef: nil),
            compression: true
        )

        let executor = MockSyncSSHExecutor { invocation in
            let cmd = invocation.arguments.last ?? ""
            if cmd.contains("AETHER_SYNC_OK") {
                return SyncSSHExecutionResult(exitCode: 0, stdout: Data("AETHER_SYNC_OK\n".utf8), stderr: Data())
            }
            return SyncSSHExecutionResult(exitCode: 1, stdout: Data(), stderr: Data("permission denied".utf8))
        }

        let config = SFTPSyncConfig(sessionId: session.id, remotePath: "/var/backups/aether_vault.json")
        let backend = SFTPSyncBackend(
            config: config,
            sessionResolver: { id in id == session.id ? session : nil },
            credentialStore: InMemorySyncCredentialStore(),
            executor: executor
        )

        let result = await backend.testConnection()
        XCTAssertTrue(result.isSuccess)
        XCTAssertNotNil(result.latencyMs)

        let inv = try XCTUnwrap(executor.invocations.first)
        XCTAssertTrue(inv.arguments.contains("vaultops@storage.prod.internal"))
        XCTAssertTrue(inv.arguments.contains("2202"))
        XCTAssertTrue(inv.arguments.contains("-C"))
        XCTAssertTrue(inv.arguments.contains("-i"))
    }

    // MARK: - TC-21: Titlebar Sync Feedback State Transitions & Success Pulse Auto-Dismiss

    @MainActor
    func testTC21_TitlebarSyncFeedbackStateTransitionsAndSuccessPulseAutoDismiss() async throws {
        try await withIsolatedDefaults { defaults, _ in
            let backend = ControlledCloudBackend()
            let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("TitlebarStore"))
            store.addSession(Session(name: "Web-1", host: "10.0.0.1", username: "ops"))
            store.addSession(Session(name: "Web-2", host: "10.0.0.2", username: "ops"))
            store.replaceAllSnippets([
                Snippet(title: "Disk", command: "df -h"),
                Snippet(title: "Mem", command: "free -m"),
                Snippet(title: "CPU", command: "uptime")
            ])

            let manager = iCloudSyncManager(
                storageBackend: backend,
                sessionStore: store,
                userDefaults: defaults,
                successPulseDuration: 0.08
            )

            XCTAssertFalse(manager.showSuccessPulse)
            XCTAssertNil(manager.lastSyncSuccessBanner)
            XCTAssertEqual(manager.consecutiveFailureCount, 0)

            _ = try await manager.syncNow()

            XCTAssertTrue(manager.showSuccessPulse)
            XCTAssertEqual(manager.lastSyncSuccessBanner, "已同步")
            XCTAssertEqual(manager.lastSyncSummary, "已同步 · 2 主机 / 3 片段")
            XCTAssertEqual(manager.recentActivityLog.count, 1)
            XCTAssertTrue(manager.recentActivityLog.first?.isSuccess == true)

            // Success pulse auto-dismisses after configured duration
            try await Task.sleep(nanoseconds: 140_000_000)
            XCTAssertFalse(manager.showSuccessPulse)
            XCTAssertNil(manager.lastSyncSuccessBanner)
            // Summary remains available for popover
            XCTAssertEqual(manager.lastSyncSummary, "已同步 · 2 主机 / 3 片段")
        }
    }

    // MARK: - TC-22: Multi-Source Switching Updates Display Name & Routes to Active Backend

    @MainActor
    func testTC22_MultiSourceSwitchingUpdatesDisplayNameAndRoutesToSelectedBackend() async throws {
        try await withIsolatedDefaults { defaults, _ in
            let icloudBackend = ControlledCloudBackend()
            let githubBackend = ControlledCloudBackend()
            let sftpBackend = ControlledCloudBackend()
            let webdavBackend = ControlledCloudBackend()

            let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("MultiSourceStore"))
            store.addSession(Session(name: "Core-API", host: "10.20.0.1", username: "ops"))

            let manager = iCloudSyncManager(
                storageBackend: nil,
                sessionStore: store,
                userDefaults: defaults,
                backendFactory: { cfg in
                    switch cfg.sourceType {
                    case .iCloud: return icloudBackend
                    case .githubRepo: return githubBackend
                    case .customSFTP: return sftpBackend
                    case .webdav: return webdavBackend
                    case .bitwarden: return webdavBackend
                    }
                }
            )

            XCTAssertEqual(manager.activeSourceDisplayName, "iCloud Drive")
            _ = try await manager.syncNow()
            XCTAssertEqual(icloudBackend.writeCount, 1)
            XCTAssertEqual(githubBackend.writeCount, 0)

            // Switch to GitHub
            var ghConfig = manager.sourceConfiguration
            ghConfig.sourceType = .githubRepo
            ghConfig.github.repositoryInput = "myorg/aether-config"
            manager.updateSourceConfiguration(ghConfig)
            XCTAssertEqual(manager.activeSourceDisplayName, "GitHub · myorg/aether-config")
            _ = try await manager.syncNow()
            XCTAssertEqual(githubBackend.writeCount, 1)

            // Switch to Custom SFTP
            var sftpConfig = manager.sourceConfiguration
            sftpConfig.sourceType = .customSFTP
            sftpConfig.sftp.host = "sync.mycorp.net"
            sftpConfig.sftp.username = "ops"
            manager.updateSourceConfiguration(sftpConfig)
            XCTAssertEqual(manager.activeSourceDisplayName, "SFTP · sync.mycorp.net")
            _ = try await manager.syncNow()
            XCTAssertEqual(sftpBackend.writeCount, 1)
        }
    }

    // MARK: - TC-23: Tombstone Propagation & Newer Re-Creation Across Cycles

    @MainActor
    func testTC23_TombstonePropagationAcrossRepeatedCyclesWithReCreation() async throws {
        try await withIsolatedDefaults { defaults, _ in
            let cloudDir = tempDir.appendingPathComponent("tombstone_cloud", isDirectory: true)
            let backend = FileSystemCloudStorageBackend(cloudDirectory: cloudDir)

            let storeA = SessionStore(baseDirectory: tempDir.appendingPathComponent("TombA"))
            let storeB = SessionStore(baseDirectory: tempDir.appendingPathComponent("TombB"))
            let mgrA = iCloudSyncManager(storageBackend: backend, sessionStore: storeA, deviceId: "a", deviceName: "A", userDefaults: defaults)
            let mgrB = iCloudSyncManager(storageBackend: backend, sessionStore: storeB, deviceId: "b", deviceName: "B", userDefaults: defaults)

            let targetID = UUID()
            let t0 = Date().addingTimeInterval(-300)
            storeA.addSession(Session(id: targetID, name: "Ephemeral", host: "10.0.0.1", username: "ops", updatedAt: t0))
            _ = try await mgrA.syncNow()
            _ = try await mgrB.syncNow()
            XCTAssertEqual(storeB.sessions.count, 1)

            // Delete on A -> propagates to B
            let tDelete = t0.addingTimeInterval(60)
            storeA.deleteSession(id: targetID)
            mgrA.recordDeletion(id: targetID, at: tDelete)
            _ = try await mgrA.syncNow()
            _ = try await mgrB.syncNow()
            XCTAssertTrue(storeB.sessions.isEmpty)

            // Re-create with newer timestamp on B -> survives merge onto A
            let tRecreate = tDelete.addingTimeInterval(60)
            storeB.addSession(Session(id: targetID, name: "Ephemeral-Revived", host: "10.0.0.2", username: "ops", updatedAt: tRecreate))
            _ = try await mgrB.syncNow()
            _ = try await mgrA.syncNow()
            XCTAssertEqual(storeA.sessions.first?.name, "Ephemeral-Revived")
        }
    }

    // MARK: - TC-24: Credential Isolation Guarantee (Zero Tokens/Passwords in UserDefaults)

    @MainActor
    func testTC24_GitHubTokenAndSFTPPasswordStrictlyIsolatedToCredentialStore() async throws {
        try await withIsolatedDefaults { defaults, _ in
            let creds = InMemorySyncCredentialStore()
            let secretPAT = "ghp_NEVER_IN_USER_DEFAULTS_998877"
            let secretSFTPPass = "SFTP_SECRET_PASSWORD_445566!"

            var config = SyncSourceConfiguration()
            config.sourceType = .githubRepo
            config.github.repositoryInput = "acme/private-vault"
            config.sftp.host = "vault.acme.internal"
            config.sftp.username = "ops"
            config.sftp.authMode = .password

            try creds.saveSecret(secretPAT, forKey: config.github.keychainTokenRef)
            try creds.saveSecret(secretSFTPPass, forKey: config.sftp.keychainPasswordRef)
            config.save(to: defaults)

            let dump = String(describing: defaults.dictionaryRepresentation())
            XCTAssertFalse(dump.contains(secretPAT), "GitHub PAT must NEVER be persisted in UserDefaults")
            XCTAssertFalse(dump.contains(secretSFTPPass), "SFTP password must NEVER be persisted in UserDefaults")

            // Verify credential store actually holds the secrets
            XCTAssertEqual(try creds.readSecret(forKey: config.github.keychainTokenRef), secretPAT)
            XCTAssertEqual(try creds.readSecret(forKey: config.sftp.keychainPasswordRef), secretSFTPPass)
        }
    }

    // MARK: - TC-25: Smart Merge Does Not Trigger Debounced Feedback Loop (v1.39.2 P0 Regression)

    @MainActor
    func testDebouncedSyncDoesNotFeedbackLoopAfterSmartMerge() async throws {
        try await withIsolatedDefaults { defaults, _ in
            let remoteSession = Session(name: "Remote-Prod", host: "198.51.100.10", username: "ops")
            let remoteTunnel = SSHTunnel(
                name: "Remote-PG",
                type: .local,
                sessionId: remoteSession.id,
                bindHost: "127.0.0.1",
                bindPort: 15432,
                targetHost: "127.0.0.1",
                targetPort: 5432
            )
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            let remoteData = try enc.encode(iCloudSyncPayload(
                sessions: [remoteSession],
                tunnels: [remoteTunnel]
            ))

            let backend = ControlledCloudBackend(initialData: remoteData)
            let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("LoopStore"))
            let bm = SFTPBookmarkManager(defaults: defaults)
            let tun = SSHTunnelManager(baseDirectory: tempDir.appendingPathComponent("LoopTunnels"))
            let tpl = BatchCommandTemplateStore(defaults: defaults, storageKey: "loop_templates")

            // Local has one additional session so smart merge both uploads AND pulls remote items
            store.addSession(Session(name: "Local-Dev", host: "10.0.0.5", username: "dev"))

            let manager = iCloudSyncManager(
                storageBackend: backend,
                sessionStore: store,
                bookmarkManager: bm,
                tunnelManager: tun,
                batchTemplateStore: tpl,
                conflictStrategy: .smartMerge,
                userDefaults: defaults,
                debounceIntervalOverride: 0.08
            )
            manager.isAutoSyncEnabled = true
            manager.pushOnChangeEnabled = true

            // Trigger smart merge (mutates SessionStore + SSHTunnelManager, firing real objectWillChange)
            _ = try await manager.syncNow()

            XCTAssertEqual(Set(store.sessions.map(\.name)), Set(["Local-Dev", "Remote-Prod"]))
            XCTAssertEqual(tun.tunnels.map(\.name), ["Remote-PG"])

            let writesAfterMerge = backend.writeCount
            let readsAfterMerge = backend.readCount
            XCTAssertEqual(writesAfterMerge, 1)

            // Wait > 4x debounce interval (0.35s > 4 * 0.08s): must NOT re-trigger sync in a feedback loop
            try await Task.sleep(nanoseconds: 350_000_000)

            XCTAssertFalse(manager.hasPendingDebouncedSync, "Smart merge applying remote items must not schedule a debounced sync")
            XCTAssertEqual(backend.writeCount, writesAfterMerge, "Smart merge must not enter a debounced sync feedback loop")
            XCTAssertEqual(backend.readCount, readsAfterMerge, "No follow-up sync reads should occur after smart merge settles")

            // A subsequent explicit smart merge when local and remote are already identical must NOT re-write remote vault
            _ = try await manager.syncNow()
            XCTAssertEqual(backend.writeCount, writesAfterMerge, "Identical local and remote payloads must skip redundant remote write")
        }
    }

    // MARK: - TC-26: Unrelated Runtime @Published Changes & No-Op Writes Do Not Trigger Remote Writes

    @MainActor
    func testUnrelatedRuntimeChangeAndIdenticalPayloadDoNotTriggerRedundantWrites() async throws {
        try await withIsolatedDefaults { defaults, _ in
            let backend = ControlledCloudBackend()
            let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("NoOpStore"))
            let bm = SFTPBookmarkManager(defaults: defaults)
            let tun = SSHTunnelManager(baseDirectory: tempDir.appendingPathComponent("NoOpTunnels"))
            let tpl = BatchCommandTemplateStore(defaults: defaults, storageKey: "noop_templates")

            let session = Session(name: "Stable-Host", host: "10.10.0.1", username: "ops")
            store.addSession(session)
            try tun.addTunnel(SSHTunnel(
                name: "Stable-Tunnel",
                type: .local,
                sessionId: session.id,
                bindHost: "127.0.0.1",
                bindPort: 18080,
                targetHost: "127.0.0.1",
                targetPort: 8080
            ))

            let manager = iCloudSyncManager(
                storageBackend: backend,
                sessionStore: store,
                bookmarkManager: bm,
                tunnelManager: tun,
                batchTemplateStore: tpl,
                conflictStrategy: .smartMerge,
                userDefaults: defaults,
                debounceIntervalOverride: 0.06
            )
            manager.isAutoSyncEnabled = true
            manager.pushOnChangeEnabled = true

            // Initial sync writes the baseline vault once
            _ = try await manager.syncNow()
            XCTAssertEqual(backend.writeCount, 1)

            // 1. Fire unrelated runtime objectWillChange on tunnelManager (e.g. tunnelStatuses / logs)
            tun.objectWillChange.send()
            // 2. Re-apply identical sessions list (no-op write firing sessionStore.objectWillChange)
            store.replaceAllSessions(store.sessions)

            try await Task.sleep(nanoseconds: 180_000_000)

            XCTAssertFalse(manager.hasPendingDebouncedSync)
            XCTAssertEqual(backend.writeCount, 1, "Unrelated runtime @Published events or no-op rewrites must not trigger remote sync")

            // 3. A genuine local edit MUST still trigger debounced auto-push
            store.addSession(Session(name: "New-Genuine-Host", host: "10.10.0.2", username: "ops"))
            try await Task.sleep(nanoseconds: 180_000_000)

            XCTAssertEqual(backend.writeCount, 2, "Genuine syncable edit must still auto-push promptly")
        }
    }
}
