import XCTest
import Combine
import Darwin
@testable import ApexCore

final class V36CoreSecurityAndFeaturesTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("V36CoreTests_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func withIsolatedDefaults(_ body: (UserDefaults, String) throws -> Void) throws {
        let suite = "com.apexterm.tests.v36.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { TestUserDefaultsCleanup.cleanup(suiteName: suite, defaults: defaults) }
        try body(defaults, suite)
    }

    // MARK: - P0.1: SSHTunnelManager IPv6 Positional Host, Non-Blocking Stderr Drain, Secret-Free Argv & Quarantine

    func testTunnelIPv6PositionalHostStripsBracketsWhileKeepingForwardingBrackets() {
        let session = Session(
            name: "IPv6 Node",
            host: "2001:db8::1",
            port: 2222,
            username: "ops"
        )
        let bracketedSession = Session(
            name: "IPv6 Bracketed",
            host: "[2001:db8::1]",
            port: 2222,
            username: "ops"
        )
        let tunnel = SSHTunnel(
            name: "IPv6 Local",
            type: .local,
            sessionId: session.id,
            bindHost: "::1",
            bindPort: 18080,
            targetHost: "2001:db8::2",
            targetPort: 443
        )

        let args1 = SSHTunnelManager.buildSSHArguments(tunnel: tunnel, session: session)
        let args2 = SSHTunnelManager.buildSSHArguments(tunnel: tunnel, session: bracketedSession)

        XCTAssertTrue(args1.contains("[::1]:18080:[2001:db8::2]:443"))
        XCTAssertEqual(args1.last, "ops@2001:db8::1")
        XCTAssertEqual(args2.last, "ops@2001:db8::1")
        XCTAssertFalse(args1.last?.contains("[") == true)
    }

    func testTunnelDrainNonBlockingDoesNotHangWhenWriteEndRemainsOpen() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        defer {
            Darwin.close(fds[0])
            Darwin.close(fds[1])
        }

        let msg = "debug: inherited fd still open\n"
        _ = msg.withCString { ptr in
            Darwin.write(fds[1], ptr, strlen(ptr))
        }
        // Intentionally leave fds[1] open (simulating a ControlPersist child inheriting stderr)
        let drained = SSHTunnelManager.drainNonBlocking(fileDescriptor: fds[0], maxBytes: 4096)
        XCTAssertEqual(String(decoding: drained, as: UTF8.self), msg)

        // Second non-blocking drain returns immediately with empty data
        let emptyDrained = SSHTunnelManager.drainNonBlocking(fileDescriptor: fds[0], maxBytes: 4096)
        XCTAssertTrue(emptyDrained.isEmpty)
    }

    func testTunnelSshpassFileAndEnvArgumentsDoNotExposeSecretInArgv() {
        let keySession = Session(
            name: "KeyHost",
            host: "192.0.2.10",
            username: "ops",
            authMethod: .privateKey(keychainRef: "~/.ssh/id_ed25519", passphraseRef: "pass_1")
        )
        let fileArgs = SSHTunnelManager.sshpassFileArguments(passwordFilePath: "/tmp/pwfile", session: keySession)
        XCTAssertEqual(fileArgs, ["-f", "/tmp/pwfile", "-P", "passphrase", "/usr/bin/ssh"])

        let envArgs = SSHTunnelManager.sshpassEnvArguments(session: keySession)
        XCTAssertEqual(envArgs, ["-e", "-P", "passphrase", "/usr/bin/ssh"])
    }

    @MainActor
    func testTunnelManagerQuarantinesCorruptedJSON() throws {
        let dir = tempDir.appendingPathComponent("tunnels_corrupt", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tunnelsFile = dir.appendingPathComponent("tunnels.json")
        let corruptPayload = "{ broken tunnels json ["
        try corruptPayload.write(to: tunnelsFile, atomically: true, encoding: .utf8)

        let manager = SSHTunnelManager(baseDirectory: dir)
        XCTAssertTrue(manager.tunnels.isEmpty)

        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let quarantined = entries.first { $0.hasPrefix("tunnels.json.corrupted.") }
        XCTAssertNotNil(quarantined, "Corrupted tunnels.json must be quarantined")
        if let qName = quarantined {
            let preserved = try String(contentsOf: dir.appendingPathComponent(qName), encoding: .utf8)
            XCTAssertEqual(preserved, corruptPayload)
        }
    }

    // MARK: - P0.2: SessionLogger Split-Chunk Redaction, Stateful ANSI Stripper & .rawAnsi Shadow Map

    func testSessionLogRedactorHoldsIncompleteLinesAcrossArbitraryChunkSplits() {
        var redactor = SessionLogRedactor()

        // Split right inside keywords ("Be"+"arer", "Pa"+"ssword", "tok"+"en")
        let c1 = redactor.redactChunk("Header: Be")
        let c2 = redactor.redactChunk("arer sk_live_SUPERSECRET999\n")
        let c3 = redactor.redactChunk("[sudo] Pa")
        let c4 = redactor.redactChunk("ssword: TopSecretPass!23\n")
        let c5 = redactor.redactChunk("export api_")
        let c6 = redactor.redactChunk("key=my-secret-api-key\n")
        let combined = c1 + c2 + c3 + c4 + c5 + c6 + redactor.flush()

        XCTAssertEqual(c1, "", "Incomplete line must be held until newline")
        XCTAssertEqual(c3, "", "Incomplete line must be held until newline")
        XCTAssertFalse(combined.contains("sk_live_SUPERSECRET999"))
        XCTAssertFalse(combined.contains("TopSecretPass!23"))
        XCTAssertFalse(combined.contains("my-secret-api-key"))
        XCTAssertTrue(combined.contains("Bearer [REDACTED]"))
        XCTAssertTrue(combined.contains("Password: [REDACTED]"))
        XCTAssertTrue(combined.contains("api_key=[REDACTED]"))
    }

    func testANSIStreamStripperMaintainsCSIOscStateAcrossChunks() {
        var stripper = ANSIStreamStripper()
        let out1 = stripper.process("Hello \u{1B}[3")
        let out2 = stripper.process("1;1mRed\u{1B}[0m \u{1B}]0;Window")
        let out3 = stripper.process(" Title\u{07}World\r")
        let out4 = stripper.process("\nNext")
        let combined = out1 + out2 + out3 + out4 + stripper.finish()

        XCTAssertEqual(combined, "Hello Red World\nNext")
    }

    func testSessionLogRedactorRawAnsiShadowMappingRedactsColoredSecrets() {
        let rawBearer = "\u{1B}[33mBearer\u{1B}[0m \u{1B}[31mSuperSecretToken123\u{1B}[0m\n"
        let redactedBearer = SessionLogRedactor.redactRawAnsi(rawBearer)
        XCTAssertFalse(redactedBearer.contains("SuperSecretToken123"))
        XCTAssertTrue(redactedBearer.contains("\u{1B}[33mBearer\u{1B}[0m"))
        XCTAssertTrue(redactedBearer.contains("[REDACTED]"))
        XCTAssertTrue(redactedBearer.contains("\u{1B}[0m"))

        let rawPass = "\u{1B}[1mPassword:\u{1B}[0m \u{1B}[32mMyP@ssword!\u{1B}[0m\n"
        let redactedPass = SessionLogRedactor.redactRawAnsi(rawPass)
        XCTAssertFalse(redactedPass.contains("MyP@ssword!"))
        XCTAssertTrue(redactedPass.contains("[REDACTED]"))

        let rawPEM = "\u{1B}[36m-----BEGIN OPENSSH\u{1B}[0m PRIVATE KEY-----\nSECRET_BODY_LINE\n-----END OPENSSH PRIVATE KEY-----\n\u{1B}[32mOK\u{1B}[0m\n"
        let redactedPEM = SessionLogRedactor.redactRawAnsi(rawPEM)
        XCTAssertFalse(redactedPEM.contains("SECRET_BODY_LINE"))
        XCTAssertTrue(redactedPEM.contains("[REDACTED PRIVATE KEY BLOCK]"))
        XCTAssertTrue(redactedPEM.contains("\u{1B}[32mOK\u{1B}[0m"))
    }

    // MARK: - P0.3: iCloudSyncManager SHA-256 Digest, 0o600 Baseline, Secret-Preserving Merge & Failure Rollback

    @MainActor
    func testICloudBaselineUsesSHA256HexWith0600AndPreservesLocalSecretsOnMerge() async throws {
        let localDir = tempDir.appendingPathComponent("icloud_local", isDirectory: true)
        let cloudDir = tempDir.appendingPathComponent("icloud_cloud", isDirectory: true)
        let baselineURL = tempDir.appendingPathComponent("icloud_sync_baseline.json")
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloudDir, withIntermediateDirectories: true)

        let store = SessionStore(baseDirectory: localDir)
        let sharedId = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let localSession = Session(
            id: sharedId,
            name: "Prod Bastion",
            host: "192.0.2.40",
            username: "ops",
            authMethod: .password(keychainRef: "ssh_\(sharedId.uuidString)"),
            proxyCommand: "ssh -W %h:%p https://alice:supersecret@proxy.example.com",
            environmentVariables: [
                "APP_ENV": "prod",
                "API_TOKEN": "tok_local_secret_999"
            ],
            updatedAt: baseDate
        )
        store.addSession(localSession)

        let backend = FileSystemCloudStorageBackend(cloudDirectory: cloudDir)
        let manager = iCloudSyncManager(
            storageBackend: backend,
            sessionStore: store,
            conflictStrategy: .smartMerge,
            stateStorageURL: baselineURL
        )

        _ = try await manager.syncNow()

        // 1. Baseline must exist with 0o600 permissions, SHA-256 hex hashes, and NO raw secrets
        let attrs = try FileManager.default.attributesOfItem(atPath: baselineURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o600)

        let baselineText = try String(contentsOf: baselineURL, encoding: .utf8)
        XCTAssertFalse(baselineText.contains("supersecret"))
        XCTAssertFalse(baselineText.contains("tok_local_secret_999"))
        // Verify digest is a 64-char lowercase SHA-256 hex string
        struct BaselineProbe: Decodable {
            let itemHashes: [UUID: String]
        }
        let baselineProbe = try JSONDecoder().decode(BaselineProbe.self, from: Data(baselineText.utf8))
        let sessionHash = try XCTUnwrap(baselineProbe.itemHashes[sharedId])
        XCTAssertEqual(sessionHash.count, 64)
        XCTAssertTrue(sessionHash.allSatisfy { ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") })

        // 2. Simulate another device updating the session name & notes from cloud-sanitized copy
        let cloudData = try XCTUnwrap(try backend.readPayloadData())
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var remotePayload = try decoder.decode(iCloudSyncPayload.self, from: cloudData)
        XCTAssertEqual(remotePayload.sessions.count, 1)
        XCTAssertTrue(remotePayload.sessions[0].proxyCommand?.contains("<REDACTED>") == true)
        XCTAssertNil(remotePayload.sessions[0].environmentVariables["API_TOKEN"])

        let newerDate = baseDate.addingTimeInterval(300)
        remotePayload.sessions[0].name = "Prod Bastion (Renamed)"
        remotePayload.sessions[0].notes = "Maintenance window Sunday 02:00 UTC"
        remotePayload.sessions[0].environmentVariables["APP_ENV"] = "prod-eu"
        remotePayload.sessions[0].updatedAt = newerDate
        remotePayload.itemUpdatedAt = [sharedId: newerDate]

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try backend.writePayloadData(try encoder.encode(remotePayload))

        _ = try await manager.syncNow()

        let merged = try XCTUnwrap(store.sessions.first(where: { $0.id == sharedId }))
        XCTAssertEqual(merged.name, "Prod Bastion (Renamed)")
        XCTAssertEqual(merged.notes, "Maintenance window Sunday 02:00 UTC")
        XCTAssertEqual(merged.environmentVariables["APP_ENV"], "prod-eu")
        // Local secrets MUST be preserved rather than overwritten with <REDACTED> or wiped!
        XCTAssertEqual(merged.proxyCommand, "ssh -W %h:%p https://alice:supersecret@proxy.example.com")
        XCTAssertEqual(merged.environmentVariables["API_TOKEN"], "tok_local_secret_999")
    }

    @MainActor
    func testICloudSmartMergeDoesNotMutateLocalStoreOrBaselineWhenCloudWriteFails() async throws {
        struct FailingWriteBackend: iCloudStorageBackend {
            let remoteData: Data
            func isCloudAvailable() -> Bool { true }
            func readPayloadData() throws -> Data? { remoteData }
            func writePayloadData(_ data: Data) throws {
                throw iCloudSyncError.writeFailed("simulated disk full")
            }
            func removePayloadData() throws {}
            func lastModifiedDate() -> Date? { Date() }
            func cloudVaultURL() -> URL? { nil }
        }

        let localDir = tempDir.appendingPathComponent("icloud_fail_local", isDirectory: true)
        let baselineURL = tempDir.appendingPathComponent("icloud_fail_baseline.json")
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)

        let store = SessionStore(baseDirectory: localDir)
        let localOnly = Session(name: "LocalOnly", host: "10.0.0.1", username: "ops")
        store.addSession(localOnly)

        let remoteOnly = Session(name: "RemoteOnly", host: "10.0.0.2", username: "ops")
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let remoteData = try enc.encode(iCloudSyncPayload(sessions: [remoteOnly]))

        let manager = iCloudSyncManager(
            storageBackend: FailingWriteBackend(remoteData: remoteData),
            sessionStore: store,
            conflictStrategy: .smartMerge,
            stateStorageURL: baselineURL
        )

        do {
            _ = try await manager.syncNow()
            XCTFail("Expected writeFailed error")
        } catch {
            // Expected failure
        }

        XCTAssertEqual(store.sessions.map(\.name), ["LocalOnly"], "Local store must not be mutated if cloud write fails")
        XCTAssertFalse(FileManager.default.fileExists(atPath: baselineURL.path), "Baseline must not be committed if cloud write fails")
    }

    // MARK: - P0.4: SessionStore Per-File Saves, Quarantine & RemotePath Defaults Cleanup

    @MainActor
    func testSessionStoreQuarantinesCorruptedSessionsWithoutOverwritingOnSnippetSeed() throws {
        let dir = tempDir.appendingPathComponent("store_corrupt", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sessionsFile = dir.appendingPathComponent("sessions.json")
        let corruptRaw = "{ invalid sessions json content !!"
        try corruptRaw.write(to: sessionsFile, atomically: true, encoding: .utf8)

        let store = SessionStore(baseDirectory: dir)
        XCTAssertTrue(store.sessions.isEmpty)
        // Seeding default snippets must NOT write [] over sessions.json
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionsFile.path))

        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let quarantined = entries.first { $0.hasPrefix("sessions.json.corrupted.") }
        XCTAssertNotNil(quarantined)
        if let qName = quarantined {
            XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent(qName), encoding: .utf8), corruptRaw)
        }
    }

    @MainActor
    func testSessionStoreDeletesAndPrunesWorkspaceRemotePathDefaults() throws {
        try withIsolatedDefaults { defaults, _ in
            let dir = tempDir.appendingPathComponent("store_remote_paths", isDirectory: true)
            let store = SessionStore(baseDirectory: dir)
            let tunnelMgr = SSHTunnelManager(baseDirectory: dir)

            let active = Session(name: "Active", host: "10.0.0.1", username: "ops")
            let toDelete = Session(name: "DeleteMe", host: "10.0.0.2", username: "ops")
            let orphanId = UUID()
            store.addSession(active)
            store.addSession(toDelete)

            defaults.set("/srv/active", forKey: "\(SessionStore.remotePathDefaultsPrefix)\(active.id.uuidString)")
            defaults.set("/srv/delete", forKey: "\(SessionStore.remotePathDefaultsPrefix)\(toDelete.id.uuidString)")
            defaults.set("/srv/orphan", forKey: "\(SessionStore.remotePathDefaultsPrefix)\(orphanId.uuidString)")

            store.deleteSession(id: toDelete.id, tunnelManager: tunnelMgr, defaults: defaults)
            XCTAssertNil(defaults.string(forKey: "\(SessionStore.remotePathDefaultsPrefix)\(toDelete.id.uuidString)"))
            XCTAssertEqual(defaults.string(forKey: "\(SessionStore.remotePathDefaultsPrefix)\(active.id.uuidString)"), "/srv/active")

            let pruned = store.pruneStaleRemotePathDefaults(in: defaults)
            XCTAssertEqual(pruned, 1)
            XCTAssertNil(defaults.string(forKey: "\(SessionStore.remotePathDefaultsPrefix)\(orphanId.uuidString)"))
            XCTAssertEqual(defaults.string(forKey: "\(SessionStore.remotePathDefaultsPrefix)\(active.id.uuidString)"), "/srv/active")
        }
    }

    @MainActor
    func testSSHKeyVaultManagerQuarantinesCorruptedVaultJSON() throws {
        let dir = tempDir.appendingPathComponent("vault_corrupt", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let vaultFile = dir.appendingPathComponent("key_vault.json")
        let corruptRaw = "[ broken vault json"
        try corruptRaw.write(to: vaultFile, atomically: true, encoding: .utf8)

        let vault = SSHKeyVaultManager(baseDirectory: dir)
        XCTAssertTrue(vault.keys.isEmpty)
        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(entries.contains { $0.hasPrefix("key_vault.json.corrupted.") })
    }

    // MARK: - P0.5: SessionBundleExporter Directive Injection & Path Quoting

    func testSessionBundleExporterBlocksMultilineDirectiveInjectionAndQuotesPaths() {
        let session = Session(
            name: "Edge Node",
            host: "192.0.2.99",
            port: 22,
            username: "ops",
            authMethod: .certificate(
                keychainRef: "/Users/alice/My Keys/id_ed25519",
                certificatePath: "/Users/alice/My Keys/id_ed25519-cert.pub",
                passphraseRef: nil
            ),
            proxyCommand: "nc %h %p\nLocalCommand touch /tmp/pwned",
            identityAgentPath: "~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock",
            customSSHOptions: ["HostKeyAlgorithms=+ssh-rsa", "LocalCommand=evil"],
            forwardX11: true,
            environmentVariables: ["SAFE_ENV": "val1\nLocalCommand id"],
            notes: "Line 1\nLocalCommand injected"
        )

        let config = SessionBundleExporter.generateOpenSSHConfig(from: [session])
        let lines = config.components(separatedBy: .newlines)

        // No standalone LocalCommand directive may ever appear on its own line
        XCTAssertFalse(lines.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("LocalCommand") })
        XCTAssertTrue(config.contains("IdentityFile \"~/My Keys/id_ed25519\""))
        XCTAssertTrue(config.contains("CertificateFile \"~/My Keys/id_ed25519-cert.pub\""))
        XCTAssertTrue(config.contains("IdentityAgent \"~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock\""))
        XCTAssertTrue(config.contains("ForwardX11 yes"))
        XCTAssertTrue(config.contains("HostKeyAlgorithms +ssh-rsa"))
        XCTAssertTrue(config.contains("# Note: Line 1"))
        XCTAssertTrue(config.contains("# Note: LocalCommand injected"))
    }

    // MARK: - P1/P2: KnownHostsManager Deadlock-Free Publishing

    func testKnownHostsManagerDoesNotDeadlockOnReentrantSubscriber() throws {
        let khURL = tempDir.appendingPathComponent("known_hosts")
        let initial = "host1.example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockKeyData111111111111111111111111111111\n"
        try initial.write(to: khURL, atomically: true, encoding: .utf8)

        let manager = KnownHostsManager(fileURL: khURL)
        var reentrantCount = 0
        var cancellable: AnyCancellable?
        cancellable = manager.$entries.dropFirst().sink { _ in
            // Re-entering KnownHostsManager synchronously during @Published notification must NOT deadlock!
            _ = manager.currentEntries()
            _ = manager.currentConflicts()
            reentrantCount += 1
        }
        defer { cancellable?.cancel() }

        let updated = initial + "host2.example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockKeyData222222222222222222222222222222\n"
        try updated.write(to: khURL, atomically: true, encoding: .utf8)
        manager.reload()

        XCTAssertEqual(reentrantCount, 1)
        XCTAssertEqual(manager.entries.count, 2)
    }

    // MARK: - P1/P2: ChildProcessFileGrants CertificateFile Rebase, 0o755 Repair & Word-Boundary OTP

    func testChildProcessFileGrantsWordBoundaryOTPRebaseCertAndRepairDirPerms() throws {
        // 1. Word-boundary OTP matching: hotspot.local is NOT 2FA; "OTP:" IS 2FA
        XCTAssertFalse(ChildProcessAuthentication.isTwoFactorPrompt("ops@hotspot.local's password:"))
        XCTAssertFalse(ChildProcessAuthentication.isTwoFactorPrompt("admin@laptop.internal's password:"))
        XCTAssertTrue(ChildProcessAuthentication.isTwoFactorPrompt("Enter OTP:"))
        XCTAssertTrue(ChildProcessAuthentication.isTwoFactorPrompt("Please enter your otp code:"))
        XCTAssertTrue(ChildProcessAuthentication.isTwoFactorPrompt("TOTP token:"))

        let passwordAuth = ChildProcessAuthentication(kind: .password, secret: "secret")
        XCTAssertTrue(passwordAuth.accepts(prompt: "ops@hotspot.local's password:", hint: nil))
        XCTAssertFalse(passwordAuth.accepts(prompt: "Enter OTP password:", hint: nil))

        // 2. Rebase -o CertificateFile=... (both unquoted and quoted)
        let args = [
            "-i", "/old/id_ed25519",
            "-o", "CertificateFile=/old/id_ed25519-cert.pub",
            "-o", "CertificateFile=\"/old/my certs/host-cert.pub\"",
            "-o", "ServerAliveInterval=30",
            "--", "ops@192.0.2.1"
        ]
        let indices = try ChildProcessGrantPayload.localFileArgumentIndices(in: args, tool: "ssh")
        XCTAssertTrue(indices.contains(1))
        XCTAssertTrue(indices.contains(3))
        XCTAssertTrue(indices.contains(5))
        XCTAssertFalse(indices.contains(7))

        let rebased = ChildProcessGrantPayload.rebaseArguments(
            args,
            using: [("/old", URL(fileURLWithPath: "/rebased/dir"))],
            at: indices
        )
        XCTAssertEqual(rebased[1], "/rebased/dir/id_ed25519")
        XCTAssertEqual(rebased[3], "CertificateFile=/rebased/dir/id_ed25519-cert.pub")
        XCTAssertEqual(rebased[5], "CertificateFile=\"/rebased/dir/my certs/host-cert.pub\"")

        // 3. prepareKnownHosts repairs pre-existing 0o755 ApexTerm/SSH directory to 0o700
        let fakeHome = tempDir.appendingPathComponent("sandbox_home", isDirectory: true)
        let sshDir = SandboxSSHEnvironment.directory(home: fakeHome)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(sshDir.path, 0o755), 0)

        let khURL = try SandboxSSHEnvironment.prepareKnownHosts(home: fakeHome)
        XCTAssertTrue(FileManager.default.fileExists(atPath: khURL.path))
        let dirPerms = (try FileManager.default.attributesOfItem(atPath: sshDir.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(dirPerms & 0o777, 0o700)
    }

    // MARK: - P1/P2: UpdateManager HTTP 2xx Validation & Temp Download Cleanup

    func testUpdateManagerValidatesHTTPStatusAndCleansParentDownloadDir() throws {
        let url = URL(string: "https://example.com/AetherTerm.tar.gz")!
        let okResp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        XCTAssertNoThrow(try UpdateManager.validateDownloadResponse(okResp))

        let notFoundResp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)
        XCTAssertThrowsError(try UpdateManager.validateDownloadResponse(notFoundResp))

        let downloadParent = tempDir.appendingPathComponent("ApexTermDownload_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: downloadParent, withIntermediateDirectories: true)
        let archive = downloadParent.appendingPathComponent("AetherTerm.tar.gz")
        try Data("stub".utf8).write(to: archive)

        UpdateManager.cleanupDownloadedArchive(at: archive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloadParent.path))
    }

    // MARK: - P1/P2: SharePackCrypto Header Consistency Verification

    func testSharePackCryptoRejectsTamperedHeaderMetadata() throws {
        let s1 = Session(name: "Node1", host: "10.0.0.1", username: "ops")
        let pack = AetherSharePack(sessions: [s1])
        let creds = SharePackCredentialPayload(sessionPasswords: [s1.id: "top-secret"])
        let bundle = SharePackSecretBundle(pack: pack, credentials: creds)
        let header = AetherShareEnvelopeHeader(groupNames: ["常用会话"], sessionCount: 1, tunnelCount: 0, includesCredentials: true)

        let envelope = try SharePackCrypto.encryptBundle(bundle, mode: .passphrase, passphrase: "Strong-Pass-123", header: header)
        let decrypted = try SharePackCrypto.decryptEnvelope(envelope, passphrase: "Strong-Pass-123")
        XCTAssertEqual(decrypted.pack.sessions.count, 1)

        // Tamper sessionCount in unencrypted header -> must be rejected
        var tamperedCount = envelope
        tamperedCount.header.sessionCount = 99
        XCTAssertThrowsError(try SharePackCrypto.decryptEnvelope(tamperedCount, passphrase: "Strong-Pass-123"))

        // Tamper includesCredentials to false while ciphertext carries secrets -> must be rejected
        var tamperedCreds = envelope
        tamperedCreds.header.includesCredentials = false
        XCTAssertThrowsError(try SharePackCrypto.decryptEnvelope(tamperedCreds, passphrase: "Strong-Pass-123"))
    }

    // MARK: - P1/P2: SFTPItem `--` Option Guard & Whitespace Preservation

    func testSFTPInspectorHelperPreservesWhitespaceAndInsertsDoubleDash() {
        let checksumCmd = SFTPInspectorHelper.buildChecksumCommand(remotePath: "/tmp/ lead space ", algorithm: .sha256)
        XCTAssertTrue(checksumCmd.contains("sha256sum -- '/tmp/ lead space '"))
        XCTAssertTrue(checksumCmd.contains("shasum -a 256 -- '/tmp/ lead space '"))

        let dashSymlink = SFTPInspectorHelper.buildSymlinkCommand(targetPath: "-target", linkPath: "/tmp/link")
        XCTAssertEqual(dashSymlink, "ln -s -- '-target' '/tmp/link'")

        let dashDup = SFTPInspectorHelper.buildServerSideDuplicateCommand(sourcePath: "-evil", destinationPath: "/tmp/copy ", isDirectory: false)
        XCTAssertEqual(dashDup, "cp -p -- '-evil' '/tmp/copy '")

        let spaceItem = SFTPItem(name: " ", path: "/ ", isDirectory: false)
        XCTAssertTrue(spaceItem.isModifiableRemoteItem)
    }

    // MARK: - P1/P2: KubernetesPodItem Negative UTC Offset, ProcessDetailItem Overflow & BatchOutputClusterer Baseline Skip

    func testKubernetesPodItemParsesNegativeUTCOffset() {
        let now = ISO8601DateFormatter().date(from: "2026-12-25T12:00:00Z")!
        // 2026-12-25T05:00:00-05:00 == 2026-12-25T10:00:00Z (2h before `now`)
        let raw = """
        NAMESPACE\tNAME\tPHASE\tREADY\tRESTARTS\tNODE\tIP\tCREATED\tCONTAINERS
        default\tapi-pod\tRunning\ttrue\t0\tnode-1\t10.0.0.5\t2026-12-25T05:00:00-05:00\tapi
        """
        let pods = KubernetesCommandBuilder.parsePodsOutput(raw, defaultNamespace: "default", now: now)
        XCTAssertEqual(pods.count, 1)
        XCTAssertEqual(pods[0].age, "2h")
    }

    func testProcessDetailItemSaturatesOverflowingMemoryValues() {
        let hugeKB = String(UInt64.max)
        let psRaw = """
        PID USER %CPU %MEM RSS VSZ STAT COMM ARGS
        4242 root 1.0 0.5 \(hugeKB) \(hugeKB) S hugeproc /usr/bin/hugeproc
        """
        let items = ProcessListParser.parsePSOutput(psRaw)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].rssBytes, UInt64.max)
        XCTAssertEqual(items[0].vszBytes, UInt64.max)
        XCTAssertFalse(items[0].formattedRSS.isEmpty)
    }

    func testBatchOutputClustererSkipsSelfDiffOnBaseline() {
        let samples = [
            BatchOutputHostSample(id: UUID(), hostName: "web-1", hostAddress: "10.0.0.1", stdout: "lineA\nlineB\n"),
            BatchOutputHostSample(id: UUID(), hostName: "web-2", hostAddress: "10.0.0.2", stdout: "lineA\nlineB\n"),
            BatchOutputHostSample(id: UUID(), hostName: "web-3", hostAddress: "10.0.0.3", stdout: "lineA\nlineC\n")
        ]
        let report = BatchOutputClusterer.cluster(samples: samples, options: .default)
        XCTAssertEqual(report.baselineCluster?.diffFromBaseline.isEmpty, true)
        XCTAssertEqual(report.driftClusters.count, 1)
        XCTAssertTrue(report.driftClusters[0].hasDiffChanges)
    }

    func testApexLogSanitizerRedactsEndpointsIPsAndSecrets() {
        let raw = "Failed connecting to ops@192.168.1.50 (2001:db8::42) with password=supersecret"
        let clean = ApexLog.sanitize(raw)
        XCTAssertFalse(clean.contains("192.168.1.50"))
        XCTAssertFalse(clean.contains("2001:db8::42"))
        XCTAssertFalse(clean.contains("supersecret"))
        XCTAssertFalse(clean.contains("ops@"))
    }

    // MARK: - v1.36.0 High-ROI Model & Settings Additions

    func testSessionNewFieldsBackwardCompatibilityAndRoundTrip() throws {
        // Legacy v1.35 JSON without notes / identityAgentPath / customSSHOptions / forwardX11
        let legacyId = UUID()
        let legacyJSON = """
        {
          "id": "\(legacyId.uuidString)",
          "name": "Legacy",
          "host": "10.0.0.5",
          "port": 22,
          "username": "ops",
          "authMethod": { "agent": {} }
        }
        """
        let decodedLegacy = try JSONDecoder().decode(Session.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decodedLegacy.notes)
        XCTAssertNil(decodedLegacy.identityAgentPath)
        XCTAssertNil(decodedLegacy.customSSHOptions)
        XCTAssertNil(decodedLegacy.forwardX11)

        // Round-trip with all v1.36 fields populated
        let modern = Session(
            name: "Legacy Router",
            host: "192.0.2.100",
            username: "admin",
            identityAgentPath: "~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock",
            customSSHOptions: ["HostKeyAlgorithms=+ssh-rsa", "KexAlgorithms=+diffie-hellman-group14-sha1"],
            forwardX11: true,
            notes: "Core router in rack B4\nContact: netops"
        )
        let data = try JSONEncoder().encode(modern)
        let roundTripped = try JSONDecoder().decode(Session.self, from: data)
        XCTAssertEqual(roundTripped.notes, modern.notes)
        XCTAssertEqual(roundTripped.identityAgentPath, modern.identityAgentPath)
        XCTAssertEqual(roundTripped.customSSHOptions, modern.customSSHOptions)
        XCTAssertEqual(roundTripped.forwardX11, true)
    }

    func testSSHArgumentBuilderIdentityAgentCustomOptionsForwardX11AndPresets() {
        let session = Session(
            name: "Router",
            host: "192.0.2.100",
            username: "admin",
            forwardAgent: true,
            compression: true,
            identityAgentPath: "~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock",
            customSSHOptions: [
                "HostKeyAlgorithms=+ssh-rsa",
                "LocalCommand=touch /tmp/bad",
                "BadOption=foo;rm -rf /",
                "NewlineOpt=val\nInjected=1"
            ],
            forwardX11: true
        )

        let interactive = SSHArgumentBuilder.buildAdvancedOptions(for: session, channel: .interactiveSSH, resolvedJumpHops: [])
        XCTAssertTrue(interactive.contains("-A"))
        XCTAssertTrue(interactive.contains("-X"))
        XCTAssertTrue(interactive.contains("-C"))
        XCTAssertTrue(interactive.contains { $0.hasPrefix("IdentityAgent=\"") && $0.contains("2BUA8C4S2C.com.1password/t/agent.sock\"") })
        XCTAssertTrue(interactive.contains("HostKeyAlgorithms=+ssh-rsa"))
        XCTAssertFalse(interactive.contains { $0.contains("LocalCommand") || $0.contains("BadOption") || $0.contains("NewlineOpt") })

        // scp MUST NOT receive -A or -X
        let scpArgs = SSHArgumentBuilder.buildAdvancedOptions(for: session, channel: .scp, resolvedJumpHops: [])
        XCTAssertFalse(scpArgs.contains("-A"))
        XCTAssertFalse(scpArgs.contains("-X"))
        XCTAssertTrue(scpArgs.contains("HostKeyAlgorithms=+ssh-rsa"))

        // App Store sandbox advisory warns about external IdentityAgent socket
        XCTAssertNotNil(ProxyCommandValidator.sandboxAdvisory(for: session, isAppStore: true))
        XCTAssertNil(ProxyCommandValidator.sandboxAdvisory(for: session, isAppStore: false))

        // SSHIdentityAgentPreset socket detection
        let onePassPath = SSHIdentityAgentPreset.onePassword.socketPath(homeDirectory: "/Users/mock")!
        let detected = SSHIdentityAgentPreset.detectedPresets(
            homeDirectory: "/Users/mock",
            environment: ["SSH_AUTH_SOCK": "/tmp/mock-agent.sock"],
            fileExists: { $0 == "/tmp/mock-agent.sock" || $0 == onePassPath }
        )
        XCTAssertEqual(detected, [.system, .onePassword])
    }

    func testSSHConfigParserParsesIdentityAgentAndForwardX11() {
        let config = """
        Host legacy-box
            HostName 192.0.2.77
            User netops
            IdentityAgent "~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"
            IdentityAgent none
            ForwardX11 yes
            ForwardX11 no
        """
        let parsed = SSHConfigParser.parse(content: config)
        XCTAssertEqual(parsed.count, 1)
        let host = parsed[0]
        XCTAssertTrue(host.identityAgent?.hasSuffix("Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock") == true)
        XCTAssertTrue(host.forwardX11)
        XCTAssertEqual(host.explicitForwardX11, true)

        let session = host.toSession()
        XCTAssertEqual(session.identityAgentPath, host.identityAgent)
        XCTAssertEqual(session.forwardX11, true)
    }

    @MainActor
    func testAppSettingsV36TypographyAndWatermarkPersistenceAndReset() {
        let settings = AppSettings()
        let savedLigatures = settings.ligaturesEnabled
        let savedLineHeight = settings.lineHeightMultiple
        let savedWatermark = settings.environmentWatermarkEnabled
        defer {
            settings.ligaturesEnabled = savedLigatures
            settings.lineHeightMultiple = savedLineHeight
            settings.environmentWatermarkEnabled = savedWatermark
        }

        settings.ligaturesEnabled = true
        settings.lineHeightMultiple = 1.9 // should clamp to 1.5
        settings.environmentWatermarkEnabled = false

        XCTAssertTrue(settings.ligaturesEnabled)
        XCTAssertEqual(settings.lineHeightMultiple, 1.5, accuracy: 0.0001)
        XCTAssertFalse(settings.environmentWatermarkEnabled)

        settings.lineHeightMultiple = 0.5 // should clamp to 1.0
        XCTAssertEqual(settings.lineHeightMultiple, 1.0, accuracy: 0.0001)

        settings.lineHeightMultiple = 1.25
        let reloaded = AppSettings()
        XCTAssertTrue(reloaded.ligaturesEnabled)
        XCTAssertEqual(reloaded.lineHeightMultiple, 1.25, accuracy: 0.0001)
        XCTAssertFalse(reloaded.environmentWatermarkEnabled)

        settings.resetToDefaults()
        XCTAssertFalse(settings.ligaturesEnabled)
        XCTAssertEqual(settings.lineHeightMultiple, 1.0, accuracy: 0.0001)
        XCTAssertTrue(settings.environmentWatermarkEnabled)
    }
}
