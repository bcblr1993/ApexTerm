import XCTest
import CryptoKit
@testable import ApexCore
@testable import ApexSSH
@testable import ApexTerminal
@testable import ApexUI

final class AuditHardeningRegressionTests: XCTestCase {

    // MARK: - 1. iCloud Sync Passphrase Sanitization & Folder Collision Tombstone

    func testICloudSanitizeStripsPlaintextPassphrasesAndCertPEM() {
        let managedPass = "passphrase_\(UUID().uuidString)"
        let safeKeySession = Session(
            name: "SafeKey",
            host: "10.0.0.1",
            username: "ops",
            authMethod: .privateKey(keychainRef: "~/.ssh/id_ed25519", passphraseRef: managedPass)
        )
        let leakyKeySession = Session(
            name: "LeakyKey",
            host: "10.0.0.2",
            username: "ops",
            authMethod: .privateKey(keychainRef: "~/.ssh/id_rsa", passphraseRef: "my-inline-plaintext-secret")
        )
        let leakyCertSession = Session(
            name: "LeakyCert",
            host: "10.0.0.3",
            username: "ops",
            authMethod: .certificate(
                keychainRef: "~/.ssh/id_ed25519",
                certificatePath: "-----BEGIN PRIVATE KEY-----\nabc",
                passphraseRef: "inline-cert-pass"
            )
        )

        let payload = iCloudSyncPayload(sessions: [safeKeySession, leakyKeySession, leakyCertSession])
        let sanitized = iCloudSyncManager.sanitizeForCloud(payload: payload)

        XCTAssertEqual(sanitized.sessions[0].passphraseRef, managedPass)
        XCTAssertNil(sanitized.sessions[1].passphraseRef, "Inline plaintext passphrase on .privateKey must be stripped")
        XCTAssertNil(sanitized.sessions[2].passphraseRef, "Inline plaintext passphrase on .certificate must be stripped")
        XCTAssertEqual(sanitized.sessions[2].certificatePath, "redacted_cert_ref")
    }

    @MainActor
    func testICloudFolderNameCollisionRecordsTombstoneForDroppedUUID() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex_icloud_tombstone_\(UUID().uuidString)", isDirectory: true)
        let cloudDir = dir.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let backend = FileSystemCloudStorageBackend(cloudDirectory: cloudDir)
        let now = Date()
        let older = SessionFolder(id: UUID(), name: "Prod", sortOrder: 0, updatedAt: now.addingTimeInterval(-60))
        let newer = SessionFolder(id: UUID(), name: "prod", sortOrder: 1, updatedAt: now)

        let storeA = SessionStore(baseDirectory: dir.appendingPathComponent("storeA"))
        storeA.replaceAllFolderRecords([older])
        let managerA = iCloudSyncManager(storageBackend: backend, sessionStore: storeA, deviceId: "dev-a", deviceName: "Mac A")
        _ = try await managerA.syncNow()

        let storeB = SessionStore(baseDirectory: dir.appendingPathComponent("storeB"))
        storeB.replaceAllFolderRecords([newer])
        let managerB = iCloudSyncManager(storageBackend: backend, sessionStore: storeB, deviceId: "dev-b", deviceName: "Mac B")
        _ = try await managerB.syncNow()

        XCTAssertEqual(storeB.folderRecords.count, 1)
        XCTAssertEqual(storeB.folderRecords.first?.id, newer.id)
        let rawCloudData = try Data(contentsOf: cloudDir.appendingPathComponent("cloud_vault.json"))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let persisted = try decoder.decode(iCloudSyncPayload.self, from: rawCloudData)
        XCTAssertNotNil(persisted.deletedTombstones?[older.id], "Dropped duplicate folder UUID must receive a tombstone")
    }

    // MARK: - 2. SessionLogRedactor Chunk-Boundary Redaction

    func testSessionLogRedactorRedactsSplitPEMAndBearerAcrossChunks() {
        var redactor = SessionLogRedactor()
        let part1 = redactor.redactChunk("before\n-----BEGIN OPENSSH ")
        let part2 = redactor.redactChunk("PRIVATE KEY-----\nSUPER_SECRET_KEY_BODY\n-----END OPENSSH ")
        let part3 = redactor.redactChunk("PRIVATE KEY-----\nAuthorization: Bear")
        let part4 = redactor.redactChunk("er eyJhbGciOiJIUzI1NiJ9.secret\nafter\n")
        let combined = part1 + part2 + part3 + part4 + redactor.flush()

        XCTAssertTrue(combined.contains("before\n"))
        XCTAssertTrue(combined.contains("[REDACTED PRIVATE KEY BLOCK]"))
        XCTAssertFalse(combined.contains("SUPER_SECRET_KEY_BODY"))
        XCTAssertTrue(combined.contains("[REDACTED]"))
        XCTAssertFalse(combined.contains("eyJhbGciOiJIUzI1NiJ9"))
        XCTAssertTrue(combined.contains("after\n"))
    }

    // MARK: - 3. SFTPRemoteOperations Guardrail Against Home/Root Aliases

    func testRemoveDirectoryCommandRejectsHomeAndRootAliases() {
        let forbidden = ["/", "//", "///", "/.", "/./", "~", "~/", "~//", "~///", ".", "./", "..", "../foo", "$HOME", "${HOME}"]
        for path in forbidden {
            XCTAssertNil(SFTPRemoteOperations.removeDirectoryCommand(remotePath: path), "Must reject dangerous path: \(path)")
        }
        XCTAssertEqual(
            SFTPRemoteOperations.removeDirectoryCommand(remotePath: "/tmp/safe_dir"),
            "rm -rf -- '/tmp/safe_dir'"
        )
    }

    // MARK: - 4. TerminalRingBuffer CSI Bounds, Alt-Screen Exit Reflow, Deadlock-Free OSC 133, SGR 58

    func testTerminalRingBufferCSIBoundsAndAltScreenResizeReflow() {
        let buf = TerminalRingBuffer(maxLines: 200)
        buf.setDimensions(columns: 120, rows: 30)

        // Adversarial unclamped CSI counts must not OOM or overflow
        buf.appendStream("hello\u{1B}[1000000000@\u{1B}[9223372036854775807C\u{1B}[9223372036854775807X\n")

        // Write 100 chars, enter alt screen, shrink to 60 cols, exit alt screen, emit BCE ECH (CSI 44m CSI 1X)
        buf.appendStream(String(repeating: "A", count: 100))
        buf.appendStream("\u{1B}[?1049h")
        buf.setDimensions(columns: 60, rows: 20)
        buf.appendStream("\u{1B}[?1049l")
        buf.appendStream("\u{1B}[44m\u{1B}[1X")

        XCTAssertFalse(buf.isInAlternateScreen)
        XCTAssertEqual(buf.dimensions.columns, 60)
    }

    func testShellIntegrationCompletionCallbackDoesNotDeadlockRingBuffer() {
        let buf = TerminalRingBuffer(maxLines: 100)
        let exp = expectation(description: "OSC 133 completion callback runs unlocked")
        buf.shellIntegration.onCommandCompleted = { _ in
            // Re-entering ringBuffer.allLines() inside callback would deadlock if RingBuffer lock were still held
            let snapshot = buf.allLines()
            XCTAssertFalse(snapshot.isEmpty)
            exp.fulfill()
        }
        buf.appendStream("\u{1B}]133;A\u{07}$ \u{1B}]133;B\u{07}echo hi\r\n\u{1B}]133;C\u{07}hi\r\n\u{1B}]133;D;0\u{07}")
        wait(for: [exp], timeout: 2.0)
    }

    func testSGR58UnderlineColorDoesNotCorruptStyleAttributes() {
        var style = SGRStyle(foreground: nil, index: nil, bold: true)
        style.apply(param: "58;2;255;0;0")
        XCTAssertTrue(style.bold, "SGR 58;2;255;0;0 must not treat 0 as SGR reset")
        XCTAssertFalse(style.dim, "SGR 58;2;... must not treat 2 as SGR dim")

        style.apply(param: "58;5;7")
        XCTAssertFalse(style.inverse, "SGR 58;5;7 must not treat 7 as SGR inverse")
    }

    // MARK: - 5. ZMODEM Stream Detector Linear-Time Scan on Repeated '*'

    func testZmodemDetectorLinearTimeOnAsteriskBanner() {
        var detector = ZmodemStreamDetector()
        let banner = Data(repeating: 0x2A, count: 4000) + Data("\r\n".utf8)
        let start = CFAbsoluteTimeGetCurrent()
        let result = detector.consume(banner)
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertNil(result.detectedTrigger)
        XCTAssertEqual(result.passthroughData, banner)
        XCTAssertLessThan(elapsed, 0.25, "4000-byte '*' banner must scan in linear time")
    }

    // MARK: - 6. V34 Folder Case-Insensitive Matching, Protected Default Guard & Trigger Sync

    @MainActor
    func testFolderCaseInsensitiveMatchingProtectedGuardAndTriggerSync() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex_audit_folders_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SessionStore(baseDirectory: dir)
        XCTAssertEqual(store.createFolder(name: L10n.generalFolder), .protectedFolder)
        XCTAssertTrue(store.folderRecords.isEmpty)

        _ = store.createFolder(name: "Prod")
        let sLower = Session(name: "api-1", host: "10.0.1.1", username: "ops", folder: "prod")
        let sDefault = Session(name: "def-1", host: "10.0.1.2", username: "ops", folder: nil)
        store.addSession(sLower)
        store.addSession(sDefault)

        // Sidebar case-insensitive matching must not hide "prod" under "Prod"
        let visibleInProd = SidebarView.sessions(in: "Prod", from: store.sessions, searchFilter: "")
        XCTAssertEqual(visibleInProd.map(\.id), [sLower.id])

        // Trigger groupFilter updates on folder rename & matches nil folder against L10n.generalFolder
        let trigger = Trigger(name: "ProdErr", regexPattern: "ERROR", action: .notify(title: "Alert"), groupFilter: "Prod")
        let defaultTrigger = Trigger(name: "GenErr", regexPattern: "WARN", action: .notify(title: "Warn"), groupFilter: L10n.generalFolder)
        store.addTrigger(trigger)
        store.addTrigger(defaultTrigger)
        XCTAssertTrue(defaultTrigger.applies(to: sDefault))

        _ = store.renameFolder(from: "Prod", to: "Production")
        XCTAssertEqual(store.triggers.first(where: { $0.id == trigger.id })?.groupFilter, "Production")
    }

    // MARK: - 7. LocalTerminalSession Real Exit Code & Stderr Capture

    func testLocalTerminalSessionExecuteCommandWithResultCapturesExitCodeAndStderr() async throws {
        let local = LocalTerminalSession()
        let result = try await local.executeCommandWithResult("echo out_msg; echo err_msg >&2; exit 7")
        XCTAssertEqual(result.exitCode, 7)
        XCTAssertTrue(result.stdout.contains("out_msg"))
        XCTAssertTrue(result.stderr.contains("err_msg"))
    }

    // MARK: - 8. KnownHostsManager Hashed |1| Entry Removal & Marker Preservation

    func testKnownHostsManagerRemovesHashedEntryAndPreservesRevokedMarker() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex_kh_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let khURL = dir.appendingPathComponent("known_hosts")
        let salt = Data([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20])
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data("hashed.example.test".utf8), using: SymmetricKey(data: salt))
        let hashedPattern = "|1|\(salt.base64EncodedString())|\(Data(mac).base64EncodedString())"
        let content = """
        \(hashedPattern) ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey1
        @revoked hashed.example.test ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIRevokedKey
        other.example.test ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOtherKey
        """
        try content.write(to: khURL, atomically: true, encoding: .utf8)

        let manager = KnownHostsManager(fileURL: khURL)
        let removed = try manager.removeEntries(matchingEndpoint: "hashed.example.test", port: 22)
        XCTAssertEqual(removed, 1)

        let updated = try String(contentsOf: khURL, encoding: .utf8)
        XCTAssertFalse(updated.contains(hashedPattern), "Matching |1| hashed entry must be removed")
        XCTAssertTrue(updated.contains("@revoked hashed.example.test"), "@revoked security marker must be preserved")
        XCTAssertTrue(updated.contains("other.example.test"))
    }

    // MARK: - 9. UpdateManager Replacement Script Preserves Bundle Permissions

    func testUpdateReplacementScriptPreservesBundlePermissionsUnderUmask077() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("apex_upd_perm_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stageApp = root.appendingPathComponent("stage/AetherTerm.app", isDirectory: true)
        try FileManager.default.createDirectory(at: stageApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("plist".utf8).write(to: stageApp.appendingPathComponent("Contents/Info.plist"))
        _ = chmod(stageApp.path, 0o755)

        let targetApp = root.appendingPathComponent("AetherTerm.app", isDirectory: true)
        let script = """
        umask 077
        \(UpdateManager.replacementScript(staging: stageApp, current: targetApp, destination: targetApp))
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = ["-c", script]
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)

        let attrs = try FileManager.default.attributesOfItem(atPath: targetApp.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o755, "Installed app bundle must keep 0755 permissions instead of 0700")
    }
}
