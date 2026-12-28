import XCTest
@testable import ApexCore

/// Hermetic mock backend tracking read/write/test invocations per sync source.
private final class SpyCloudStorageBackend: CloudStorageBackend, @unchecked Sendable {
    let backendDisplayName: String
    let sourceType: SyncSourceType
    private let lock = NSLock()
    private var storedData: Data?
    var available: Bool
    var failWriteError: Error?
    private(set) var readCount = 0
    private(set) var writeCount = 0
    private(set) var testConnectionCount = 0

    init(name: String, sourceType: SyncSourceType = .iCloud, available: Bool = true, failWriteError: Error? = nil) {
        self.backendDisplayName = name
        self.sourceType = sourceType
        self.available = available
        self.failWriteError = failWriteError
    }

    func isCloudAvailable() -> Bool {
        lock.withLock { available }
    }

    func readPayloadData() throws -> Data? {
        lock.withLock {
            readCount += 1
            return storedData
        }
    }

    func writePayloadData(_ data: Data) throws {
        try lock.withLock {
            writeCount += 1
            if let err = failWriteError {
                throw err
            }
            storedData = data
        }
    }

    func removePayloadData() throws {
        lock.withLock { storedData = nil }
    }

    func lastModifiedDate() -> Date? { Date() }
    func cloudVaultURL() -> URL? { nil }

    func testConnection() async -> SyncConnectionTestResult {
        let reachable = isCloudAvailable()
        lock.withLock { testConnectionCount += 1 }
        return SyncConnectionTestResult(
            isSuccess: reachable,
            sourceType: sourceType,
            message: reachable ? "\(backendDisplayName) 可达" : "\(backendDisplayName) 不可达",
            latencyMs: 5
        )
    }

    var snapshotCounts: (reads: Int, writes: Int, tests: Int) {
        lock.withLock { (readCount, writeCount, testConnectionCount) }
    }

    var hasStoredData: Bool {
        lock.withLock { storedData != nil }
    }
}

private final class InMemorySwitchDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Any] = [:]

    override init?(suiteName suitename: String?) {
        super.init(suiteName: nil)
    }

    convenience init() {
        self.init(suiteName: nil)!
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
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func set(_ value: Double, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func removeObject(forKey defaultName: String) {
        lock.withLock { _ = storage.removeValue(forKey: defaultName) }
    }

    override func bool(forKey defaultName: String) -> Bool {
        (object(forKey: defaultName) as? NSNumber)?.boolValue ?? (object(forKey: defaultName) as? Bool) ?? false
    }

    override func double(forKey defaultName: String) -> Double {
        (object(forKey: defaultName) as? NSNumber)?.doubleValue ?? 0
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
}

@MainActor
final class SyncSwitchControlTests: XCTestCase {
    private func makeTempDir(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex_sync_sw_\(name)_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        InMemorySwitchDefaults()
    }

    // MARK: - TC-SYNCSW-01: Persistence & Backward Compatibility

    func testTC01_MasterAndPerSourceSwitchesPersistenceAndLegacyCompat() {
        let defaults = makeIsolatedDefaults()

        // 1. Fresh defaults load enabled with default single source [.iCloud]
        let initial = SyncSourceConfiguration.load(from: defaults)
        XCTAssertTrue(initial.isSyncEnabled)
        XCTAssertEqual(initial.sourceType, .iCloud)
        XCTAssertEqual(initial.orderedEnabledSources, [.iCloud])

        // 2. Legacy single-source mutation (without touching individual switches) auto-tracks sourceType
        var legacy = initial
        legacy.sourceType = .webdav
        XCTAssertEqual(legacy.orderedEnabledSources, [.webdav])
        legacy.save(to: defaults)

        var reloadedLegacy = SyncSourceConfiguration.load(from: defaults)
        XCTAssertEqual(reloadedLegacy.orderedEnabledSources, [.webdav])
        reloadedLegacy.sourceType = .githubRepo
        XCTAssertEqual(reloadedLegacy.orderedEnabledSources, [.githubRepo])

        // 3. Explicit multi-source toggling persists independently from selected config tab
        var multi = SyncSourceConfiguration.load(from: defaults)
        multi.setSource(.iCloud, enabled: true)
        multi.setSource(.githubRepo, enabled: true)
        multi.setSource(.webdav, enabled: false)
        multi.sourceType = .customSFTP // viewing SFTP config must NOT enable SFTP
        XCTAssertFalse(multi.isSourceEnabled(.customSFTP))
        XCTAssertEqual(multi.orderedEnabledSources, [.iCloud, .githubRepo])
        multi.save(to: defaults)

        let reloadedMulti = SyncSourceConfiguration.load(from: defaults)
        XCTAssertTrue(reloadedMulti.isSyncEnabled)
        XCTAssertEqual(reloadedMulti.sourceType, .customSFTP)
        XCTAssertEqual(reloadedMulti.orderedEnabledSources, [.iCloud, .githubRepo])
        XCTAssertFalse(reloadedMulti.isSourceEnabled(.customSFTP))

        // 4. Master switch OFF & explicit empty set [] roundtrip cleanly
        var allOff = reloadedMulti
        allOff.isSyncEnabled = false
        allOff.setSource(.iCloud, enabled: false)
        allOff.setSource(.githubRepo, enabled: false)
        allOff.save(to: defaults)

        let reloadedOff = SyncSourceConfiguration.load(from: defaults)
        XCTAssertFalse(reloadedOff.isSyncEnabled)
        XCTAssertTrue(reloadedOff.orderedEnabledSources.isEmpty)
        XCTAssertFalse(reloadedOff.hasAnyActiveSource)

        // 5. Reset restores factory defaults
        SyncSourceConfiguration.reset(in: defaults)
        let afterReset = SyncSourceConfiguration.load(from: defaults)
        XCTAssertTrue(afterReset.isSyncEnabled)
        XCTAssertEqual(afterReset.orderedEnabledSources, [.iCloud])
    }

    // MARK: - TC-SYNCSW-02: Master Switch OFF Gates Manual Sync, Debounce & Periodic Timer

    func testTC02_MasterSwitchOffBlocksAllSyncPathsWhilePreservingPerSourceToggles() async throws {
        let dir = try makeTempDir("master_off")
        let defaults = makeIsolatedDefaults()
        let store = SessionStore(baseDirectory: dir)
        store.addSession(Session(name: "prod-1", host: "198.51.100.10", username: "ops"))

        let spies: [SyncSourceType: SpyCloudStorageBackend] = [
            .iCloud: SpyCloudStorageBackend(name: "iCloud"),
            .customSFTP: SpyCloudStorageBackend(name: "SFTP"),
            .githubRepo: SpyCloudStorageBackend(name: "GitHub"),
            .webdav: SpyCloudStorageBackend(name: "WebDAV"),
            .bitwarden: SpyCloudStorageBackend(name: "Bitwarden")
        ]

        let manager = iCloudSyncManager(
            sessionStore: store,
            stateStorageURL: dir.appendingPathComponent("state.json"),
            userDefaults: defaults,
            debounceIntervalOverride: 0.05,
            backendFactory: { cfg in spies[cfg.sourceType]! }
        )

        manager.setSourceEnabled(.iCloud, enabled: true)
        manager.setSourceEnabled(.githubRepo, enabled: true)
        manager.isAutoSyncEnabled = true
        manager.syncInterval = .fifteenMinutes
        XCTAssertEqual(manager.activePeriodicTimerInterval, 900)

        // Flip Master Switch OFF
        manager.isSyncEnabled = false
        XCTAssertNil(manager.activePeriodicTimerInterval, "Periodic timer must stop when master switch is off")
        manager.scheduleDebouncedSync(reason: "test_edit")
        XCTAssertFalse(manager.hasPendingDebouncedSync, "Debounced push must not schedule when master switch is off")

        do {
            _ = try await manager.syncNow()
            XCTFail("Expected syncDisabled error when master switch is off")
        } catch let err as iCloudSyncError {
            if case .syncDisabled = err {
                // Expected
            } else {
                XCTFail("Expected .syncDisabled, got \(err)")
            }
        }

        // Zero backend I/O across all 4 sources
        for (_, spy) in spies {
            XCTAssertEqual(spy.snapshotCounts.reads, 0)
            XCTAssertEqual(spy.snapshotCounts.writes, 0)
        }

        // Individual toggles preserved; turning Master Switch back ON restores timer & sources
        XCTAssertTrue(manager.isSourceEnabled(.iCloud))
        XCTAssertTrue(manager.isSourceEnabled(.githubRepo))
        manager.isSyncEnabled = true
        XCTAssertEqual(manager.activePeriodicTimerInterval, 900)
        XCTAssertEqual(manager.effectiveEnabledSources, [.iCloud, .githubRepo])
    }

    // MARK: - TC-SYNCSW-03: Master Switch ON with Zero Enabled Sources

    func testTC03_MasterOnWithZeroEnabledSourcesSkipsAllBackendsAndStopsTimer() async throws {
        let dir = try makeTempDir("zero_sources")
        let defaults = makeIsolatedDefaults()
        let store = SessionStore(baseDirectory: dir)
        let spy = SpyCloudStorageBackend(name: "Spy")

        let manager = iCloudSyncManager(
            sessionStore: store,
            stateStorageURL: dir.appendingPathComponent("state.json"),
            userDefaults: defaults,
            debounceIntervalOverride: 0.05,
            backendFactory: { _ in spy }
        )

        manager.isAutoSyncEnabled = true
        manager.syncInterval = .thirtyMinutes
        XCTAssertEqual(manager.activePeriodicTimerInterval, 1800)

        // Turn off the default iCloud switch so 0 sources are enabled
        manager.setSourceEnabled(.iCloud, enabled: false)
        XCTAssertTrue(manager.isSyncEnabled)
        XCTAssertFalse(manager.hasAnyEnabledSource)
        XCTAssertNil(manager.activePeriodicTimerInterval, "Timer must stop when 0 sources are enabled")

        manager.scheduleDebouncedSync(reason: "edit_with_zero_sources")
        XCTAssertFalse(manager.hasPendingDebouncedSync)

        do {
            _ = try await manager.syncNow()
            XCTFail("Expected syncDisabled error when 0 sources are enabled")
        } catch let err as iCloudSyncError {
            if case .syncDisabled = err {
                // Expected
            } else {
                XCTFail("Expected .syncDisabled, got \(err)")
            }
        }

        XCTAssertEqual(spy.snapshotCounts.reads, 0)
        XCTAssertEqual(spy.snapshotCounts.writes, 0)
    }

    // MARK: - TC-SYNCSW-04: Multi-Source Simultaneous Sync (Enabled Only)

    func testTC04_MultiSourceSimultaneousSyncTouchesOnlyEnabledSources() async throws {
        let dir = try makeTempDir("multi_sync")
        let defaults = makeIsolatedDefaults()
        let store = SessionStore(baseDirectory: dir)
        store.addSession(Session(name: "edge-01", host: "198.51.100.42", username: "root"))

        let spies: [SyncSourceType: SpyCloudStorageBackend] = [
            .iCloud: SpyCloudStorageBackend(name: "iCloud Drive"),
            .customSFTP: SpyCloudStorageBackend(name: "Custom SFTP"),
            .githubRepo: SpyCloudStorageBackend(name: "GitHub Repo"),
            .webdav: SpyCloudStorageBackend(name: "WebDAV"),
            .bitwarden: SpyCloudStorageBackend(name: "Bitwarden")
        ]

        let manager = iCloudSyncManager(
            sessionStore: store,
            stateStorageURL: dir.appendingPathComponent("state.json"),
            userDefaults: defaults,
            backendFactory: { cfg in spies[cfg.sourceType]! }
        )

        manager.setSourceEnabled(.iCloud, enabled: true)
        manager.setSourceEnabled(.githubRepo, enabled: true)
        manager.setSourceEnabled(.webdav, enabled: true)
        manager.setSourceEnabled(.customSFTP, enabled: false)

        let result = try await manager.syncNow()
        XCTAssertEqual(result.totalSessionsCount, 1)
        XCTAssertTrue(result.message.contains("3 个同步源"))

        XCTAssertTrue(spies[.iCloud]!.hasStoredData)
        XCTAssertTrue(spies[.githubRepo]!.hasStoredData)
        XCTAssertTrue(spies[.webdav]!.hasStoredData)
        XCTAssertFalse(spies[.customSFTP]!.hasStoredData)
        XCTAssertEqual(spies[.customSFTP]!.snapshotCounts.reads, 0)
        XCTAssertEqual(spies[.customSFTP]!.snapshotCounts.writes, 0)

        XCTAssertEqual(manager.perSourceStatus[.iCloud]?.isSuccess, true)
        XCTAssertEqual(manager.perSourceStatus[.githubRepo]?.isSuccess, true)
        XCTAssertEqual(manager.perSourceStatus[.webdav]?.isSuccess, true)
        XCTAssertNil(manager.perSourceStatus[.customSFTP])
        XCTAssertTrue(manager.activeSourceDisplayName.contains("多源同步 (3)"))
    }

    // MARK: - TC-SYNCSW-05: Partial Failure Isolation Across Multi-Source Sync

    func testTC05_PartialFailureInOneSourceDoesNotBlockOtherEnabledSources() async throws {
        let dir = try makeTempDir("partial_fail")
        let defaults = makeIsolatedDefaults()
        let store = SessionStore(baseDirectory: dir)
        store.addSession(Session(name: "api-01", host: "203.0.113.11", username: "deploy"))

        let spies: [SyncSourceType: SpyCloudStorageBackend] = [
            .iCloud: SpyCloudStorageBackend(name: "iCloud Drive"),
            .customSFTP: SpyCloudStorageBackend(name: "Custom SFTP"),
            .githubRepo: SpyCloudStorageBackend(name: "GitHub Repo", failWriteError: iCloudSyncError.writeFailed("HTTP 401 Token 无效")),
            .webdav: SpyCloudStorageBackend(name: "WebDAV"),
            .bitwarden: SpyCloudStorageBackend(name: "Bitwarden")
        ]

        let manager = iCloudSyncManager(
            sessionStore: store,
            stateStorageURL: dir.appendingPathComponent("state.json"),
            userDefaults: defaults,
            backendFactory: { cfg in spies[cfg.sourceType]! }
        )

        manager.setSourceEnabled(.iCloud, enabled: true)
        manager.setSourceEnabled(.githubRepo, enabled: true)
        manager.setSourceEnabled(.webdav, enabled: true)

        do {
            _ = try await manager.syncNow()
            XCTFail("Expected aggregated error when one of three enabled sources fails")
        } catch let err as iCloudSyncError {
            XCTAssertTrue(err.localizedDescription.contains("成功 2/3"), "Unexpected error: \(err.localizedDescription)")
        }

        // Healthy sources before AND after the failing one must both succeed
        XCTAssertTrue(spies[.iCloud]!.hasStoredData)
        XCTAssertTrue(spies[.webdav]!.hasStoredData)
        XCTAssertEqual(manager.perSourceStatus[.iCloud]?.isSuccess, true)
        XCTAssertEqual(manager.perSourceStatus[.githubRepo]?.isSuccess, false)
        XCTAssertEqual(manager.perSourceStatus[.webdav]?.isSuccess, true)
    }

    // MARK: - TC-SYNCSW-06: Per-Source Connection Testing Works Even When Switch Is Off

    func testTC06_ConnectionTestWorksEvenWhenMasterOrSourceSwitchIsOff() async throws {
        let dir = try makeTempDir("conn_test")
        let defaults = makeIsolatedDefaults()
        let store = SessionStore(baseDirectory: dir)

        let webdavSpy = SpyCloudStorageBackend(name: "WebDAV")
        let iCloudSpy = SpyCloudStorageBackend(name: "iCloud")

        let manager = iCloudSyncManager(
            sessionStore: store,
            stateStorageURL: dir.appendingPathComponent("state.json"),
            userDefaults: defaults,
            backendFactory: { cfg in cfg.sourceType == .webdav ? webdavSpy : iCloudSpy }
        )

        manager.isSyncEnabled = false
        manager.setSourceEnabled(.webdav, enabled: false)

        let res = await manager.testConnection(for: .webdav)
        XCTAssertTrue(res.isSuccess)
        XCTAssertEqual(webdavSpy.snapshotCounts.tests, 1)
        XCTAssertEqual(iCloudSpy.snapshotCounts.tests, 0)
    }

    // MARK: - TC-SYNCSW-07: Debounced Auto-Push Respects Master & Per-Source Switches

    func testTC07_DebouncedAutoPushTargetsOnlyEnabledSourcesAndStopsWhenMasterOff() async throws {
        let dir = try makeTempDir("debounce_sw")
        let defaults = makeIsolatedDefaults()
        let store = SessionStore(baseDirectory: dir)

        let spies: [SyncSourceType: SpyCloudStorageBackend] = [
            .iCloud: SpyCloudStorageBackend(name: "iCloud"),
            .customSFTP: SpyCloudStorageBackend(name: "SFTP"),
            .githubRepo: SpyCloudStorageBackend(name: "GitHub"),
            .webdav: SpyCloudStorageBackend(name: "WebDAV"),
            .bitwarden: SpyCloudStorageBackend(name: "Bitwarden")
        ]

        let manager = iCloudSyncManager(
            sessionStore: store,
            stateStorageURL: dir.appendingPathComponent("state.json"),
            userDefaults: defaults,
            debounceIntervalOverride: 0.05,
            backendFactory: { cfg in spies[cfg.sourceType]! }
        )

        manager.isAutoSyncEnabled = true
        manager.pushOnChangeEnabled = true
        manager.setSourceEnabled(.iCloud, enabled: true)
        manager.setSourceEnabled(.githubRepo, enabled: true)
        manager.setSourceEnabled(.webdav, enabled: false)

        store.addSession(Session(name: "auto-1", host: "198.51.100.88", username: "ops"))
        try await Task.sleep(nanoseconds: 250_000_000)

        XCTAssertGreaterThanOrEqual(spies[.iCloud]!.snapshotCounts.writes, 1)
        XCTAssertGreaterThanOrEqual(spies[.githubRepo]!.snapshotCounts.writes, 1)
        XCTAssertEqual(spies[.webdav]!.snapshotCounts.writes, 0)

        let icloudWritesBefore = spies[.iCloud]!.snapshotCounts.writes
        let githubWritesBefore = spies[.githubRepo]!.snapshotCounts.writes

        // Turn Master Switch OFF and make another local edit
        manager.isSyncEnabled = false
        store.addSession(Session(name: "auto-2", host: "198.51.100.89", username: "ops"))
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(spies[.iCloud]!.snapshotCounts.writes, icloudWritesBefore)
        XCTAssertEqual(spies[.githubRepo]!.snapshotCounts.writes, githubWritesBefore)
        XCTAssertEqual(spies[.webdav]!.snapshotCounts.writes, 0)
    }
}
