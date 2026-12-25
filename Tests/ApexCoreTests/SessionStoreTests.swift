import XCTest
@testable import ApexCore

final class SessionStoreTests: XCTestCase {
    @MainActor
    func testCandidateStoreDoesNotLoadOrModifyProductionSessions() throws {
        let productionURL = SessionStore.defaultDirectory(appSupport: tempDirectory, bundleIdentifier: "com.apexterm.app")
        let candidateURL = SessionStore.defaultDirectory(appSupport: tempDirectory, bundleIdentifier: "com.apexterm.candidate")
        XCTAssertNotEqual(productionURL, candidateURL)
        XCTAssertEqual(productionURL.lastPathComponent, "ApexTerm")
        let production = SessionStore(baseDirectory: productionURL)
        production.addSession(Session(name: "Existing", host: "192.0.2.1", username: "demo", authMethod: .agent))
        let file = productionURL.appendingPathComponent("sessions.json")
        let original = try Data(contentsOf: file)
        let candidate = SessionStore(baseDirectory: candidateURL)
        XCTAssertTrue(candidate.sessions.isEmpty)
        candidate.addSession(Session(name: "Candidate", host: "192.0.2.2", username: "qa", authMethod: .agent))
        let qaURL = SessionStore.defaultDirectory(appSupport: tempDirectory, bundleIdentifier: "com.apexterm.qa.reopen")
        XCTAssertNotEqual(qaURL, productionURL)
        let qa = SessionStore(baseDirectory: qaURL)
        XCTAssertTrue(qa.sessions.isEmpty)
        qa.addSession(Session(name: "QA", host: "192.0.2.3", username: "qa", authMethod: .agent))
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(SessionStore(baseDirectory: productionURL).sessions.map(\.name), ["Existing"])
    }

    func testDefaultDirectoryIsolatesXCTestFromProductionData() {
        let productionDir = tempDirectory.appendingPathComponent("ApexTerm", isDirectory: true)
        let nilBundleDir = SessionStore.defaultDirectory(appSupport: tempDirectory, bundleIdentifier: nil, isTestEnvironment: true)
        let xctestToolDir = SessionStore.defaultDirectory(appSupport: tempDirectory, bundleIdentifier: "com.apple.dt.xctest.tool", isTestEnvironment: true)
        let prodDir = SessionStore.defaultDirectory(appSupport: tempDirectory, bundleIdentifier: "com.apexterm.app", isTestEnvironment: false)

        let tempPrefix = FileManager.default.temporaryDirectory.path
        XCTAssertNotEqual(nilBundleDir, productionDir)
        XCTAssertTrue(nilBundleDir.path.hasPrefix(tempPrefix), "Expected nil bundle under XCTest to redirect to temp directory, got: \(nilBundleDir.path)")
        XCTAssertNotEqual(xctestToolDir, productionDir)
        XCTAssertTrue(xctestToolDir.path.hasPrefix(tempPrefix), "Expected xctest tool bundle to redirect to temp directory, got: \(xctestToolDir.path)")
        XCTAssertEqual(prodDir, productionDir)
    }
    
    private var tempDirectory: URL!
    
    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("SessionStoreTests_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }
    
    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDirectory)
        super.tearDown()
    }
    
    @MainActor
    func testSessionCRUDAndPersistence() {
        let store = SessionStore(baseDirectory: tempDirectory)
        XCTAssertEqual(store.sessions.count, 0)
        
        // 1. Add session
        let session1 = Session(
            name: "Production Gateway",
            host: "192.168.10.1",
            port: 2222,
            username: "deploy",
            authMethod: .agent,
            folder: "Production",
            tags: ["prod", "gateway"]
        )
        store.addSession(session1)
        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertEqual(store.sessions[0].name, "Production Gateway")
        
        // 2. Add second session
        var session2 = Session(
            name: "Staging API",
            host: "10.0.0.5",
            port: 22,
            username: "ubuntu",
            authMethod: .password(keychainRef: "pass_ref_123"),
            folder: "Staging",
            tags: ["staging"]
        )
        store.addSession(session2)
        XCTAssertEqual(store.sessions.count, 2)
        
        // 3. Update session
        session2.port = 8022
        session2.tags.append("api")
        store.updateSession(session2)
        
        let updated = store.sessions.first(where: { $0.id == session2.id })
        XCTAssertEqual(updated?.port, 8022)
        XCTAssertTrue(updated?.tags.contains("api") == true)
        
        // 4. Persistence Reload Test
        let reloadedStore = SessionStore(baseDirectory: tempDirectory)
        XCTAssertEqual(reloadedStore.sessions.count, 2)
        XCTAssertEqual(reloadedStore.sessions.first(where: { $0.id == session2.id })?.port, 8022)
        
        // 5. Delete session
        store.deleteSession(id: session1.id)
        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertEqual(store.sessions[0].id, session2.id)
        
        let reloadedStoreAfterDelete = SessionStore(baseDirectory: tempDirectory)
        XCTAssertEqual(reloadedStoreAfterDelete.sessions.count, 1)
    }
    
    @MainActor
    func testDefaultTriggersSeeded() {
        let store = SessionStore(baseDirectory: tempDirectory)
        XCTAssertGreaterThanOrEqual(store.triggers.count, 3)
        let triggerNames = store.triggers.map { $0.name }
        XCTAssertTrue(triggerNames.contains("Error Highlighter"))
        XCTAssertTrue(triggerNames.contains("IP Address Highlighter"))
        XCTAssertTrue(triggerNames.contains("Success Highlighter"))
    }
    
    @MainActor
    func testCorruptedFileResilience() throws {
        // Write corrupted JSON to sessions.json
        let sessionsFile = tempDirectory.appendingPathComponent("sessions.json")
        try "{ corrupted json !! not valid [".write(to: sessionsFile, atomically: true, encoding: .utf8)
        
        // Should not crash and safely default to empty list
        let store = SessionStore(baseDirectory: tempDirectory)
        XCTAssertEqual(store.sessions.count, 0)
    }

    @MainActor
    func testSessionDecoderNormalizesJumpServerIdAndDiamondDAG() throws {
        let sessionId = UUID()
        let hopA = UUID()
        let hopB = UUID()
        let json = """
        {
          "id": "\(sessionId.uuidString)",
          "name": "Target",
          "host": "192.0.2.50",
          "port": 22,
          "username": "ops",
          "authMethod": { "agent": {} },
          "jumpServerId": "\(sessionId.uuidString)",
          "jumpServerChain": ["\(hopA.uuidString)", "\(hopB.uuidString)", "\(hopA.uuidString)"]
        }
        """
        let decoded = try JSONDecoder().decode(Session.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.jumpServerChain, [hopA, hopB])
        XCTAssertEqual(decoded.jumpServerId, hopA)

        // Diamond DAG: S -> [B, A] and A -> [B] is acyclic
        let bSession = Session(id: hopB, name: "B", host: "192.0.2.10", username: "u")
        let aSession = Session(id: hopA, name: "A", host: "192.0.2.11", username: "u", jumpServerChain: [hopB])
        let sSession = Session(id: sessionId, name: "S", host: "192.0.2.12", username: "u", jumpServerChain: [hopB, hopA])
        XCTAssertFalse(SSHArgumentBuilder.hasJumpCycle(startingAt: sSession.id, jumpChain: [hopB, hopA], allSessions: [bSession, aSession, sSession]))

        // Transitive cycle: S -> A -> B -> S
        let cycB = Session(id: hopB, name: "B", host: "192.0.2.10", username: "u", jumpServerChain: [sessionId])
        let resolved = SSHArgumentBuilder.resolveJumpChain(for: sSession, availableSessions: [aSession, cycB, sSession])
        XCTAssertTrue(resolved.hasCycle)
    }

    @MainActor
    func testSFTPBookmarkManagerReplaceFiltersPresetsAndDuplicates() {
        let suite = "apexterm-bm-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { TestUserDefaultsCleanup.cleanup(suiteName: suite, defaults: defaults) }

        let manager = SFTPBookmarkManager(defaults: defaults)
        manager.replaceCustomBookmarks([
            SFTPBookmark(name: "Preset Leak", path: "/tmp", isPreset: true),
            SFTPBookmark(name: "Empty", path: "   ", isPreset: false),
            SFTPBookmark(name: "App Logs", path: " /var/log/app ", isPreset: false),
            SFTPBookmark(name: "Dup Logs", path: "/var/log/app", isPreset: false)
        ])
        XCTAssertEqual(manager.customBookmarks.count, 1)
        XCTAssertEqual(manager.customBookmarks.first?.name, "App Logs")
        XCTAssertEqual(manager.customBookmarks.first?.path, "/var/log/app")
    }
}
