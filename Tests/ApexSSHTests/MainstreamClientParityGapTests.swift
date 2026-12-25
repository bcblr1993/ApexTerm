import XCTest
import AppKit
import CryptoKit
@testable import ApexCore
@testable import ApexSSH
@testable import ApexTerminal
@testable import ApexUI

/// Offline mainstream SSH client parity & security gap suite (Pillars 2–5).
/// Benchmarks against OpenSSH `regress/`, Termius, WindTerm, Tabby, FinalShell, Electerm, Royal TSX, iTerm2 & Warp.
final class MainstreamClientParityGapTests: XCTestCase {

    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MainstreamParityGap_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    // MARK: - Pillar 2: OpenSSH regress/ Combined Matrix, Config Roundtrip, URL & KnownHosts

    func testPillar2_CombinedOpenSSHRegressMatrixInteractiveVsSCP() {
        let hop1 = Session(name: "bastion-v4", host: "198.51.100.1", port: 2222, username: "jump1", authMethod: .agent)
        let hop2 = Session(name: "bastion-v6", host: "2001:db8::2", port: 2200, username: "jump2", authMethod: .agent)
        let target = Session(
            name: "prod-v6",
            host: "2001:db8::99",
            port: 2244,
            username: "deploy",
            authMethod: .certificate(
                keychainRef: "/tmp/id_ed25519",
                certificatePath: "/tmp/id_ed25519-cert.pub",
                passphraseRef: nil
            ),
            jumpServerChain: [hop1.id, hop2.id],
            forwardAgent: true,
            compression: true,
            identityAgentPath: SSHIdentityAgentPreset.onePassword.portableSocketPath,
            customSSHOptions: [
                "ServerAliveCountMax=4",
                "LocalCommand=touch /tmp/pwn",
                "ProxyCommand=nc evil 22",
                "ControlPersist=60s",
                "BadOption;rm -rf /"
            ],
            forwardX11: true
        )

        let resolved = SSHArgumentBuilder.resolveJumpChain(for: target, availableSessions: [hop1, hop2, target])
        XCTAssertFalse(resolved.hasCycle)
        XCTAssertEqual(resolved.hops.map(\.id), [hop1.id, hop2.id])

        // Interactive SSH includes -A, -X, -C, quoted IdentityAgent, validated -o options, and IPv4+IPv6 -J
        let interactive = SSHArgumentBuilder.buildAdvancedOptions(
            for: target,
            channel: .interactiveSSH,
            resolvedJumpHops: resolved.hops
        )
        XCTAssertTrue(interactive.contains("-A"))
        XCTAssertTrue(interactive.contains("-X"))
        XCTAssertTrue(interactive.contains("-C"))
        XCTAssertTrue(interactive.contains(where: { $0.hasPrefix("IdentityAgent=") && $0.contains("1password") }))
        XCTAssertTrue(interactive.contains("ServerAliveCountMax=4"))
        XCTAssertTrue(interactive.contains("ControlPersist=60s"))
        XCTAssertFalse(interactive.contains(where: { $0.contains("LocalCommand") || $0.contains("ProxyCommand") || $0.contains("rm -rf") }))
        XCTAssertTrue(interactive.contains("-J"))
        XCTAssertTrue(interactive.contains("jump1@198.51.100.1:2222,jump2@[2001:db8::2]:2200"))

        // SCP strips -A and -X while preserving -C, IdentityAgent, custom -o, and -J
        let scp = SSHArgumentBuilder.buildAdvancedOptions(
            for: target,
            channel: .scp,
            resolvedJumpHops: resolved.hops
        )
        XCTAssertFalse(scp.contains("-A"), "macOS /usr/bin/scp rejects -A")
        XCTAssertFalse(scp.contains("-X"), "macOS /usr/bin/scp rejects -X")
        XCTAssertTrue(scp.contains("-C"))
        XCTAssertTrue(scp.contains("jump1@198.51.100.1:2222,jump2@[2001:db8::2]:2200"))

        // Non-interactive SSH also strips -A and -X
        let nonInteractive = SSHArgumentBuilder.buildAdvancedOptions(
            for: target,
            channel: .nonInteractiveSSH,
            resolvedJumpHops: resolved.hops
        )
        XCTAssertFalse(nonInteractive.contains("-A"))
        XCTAssertFalse(nonInteractive.contains("-X"))

        // IPv6 formatting: bracketed for -J/-L/-R, unbracketed for IPv4
        XCTAssertEqual(SSHArgumentBuilder.formatHost("2001:db8::99"), "[2001:db8::99]")
        XCTAssertEqual(SSHArgumentBuilder.formatHost("[2001:db8::99]"), "[2001:db8::99]")
        XCTAssertEqual(SSHArgumentBuilder.formatHost("198.51.100.1"), "198.51.100.1")

        // Tunnel specifiers for IPv4 & IPv6
        let localV6 = SSHTunnel(
            name: "v6-local",
            type: .local,
            sessionId: target.id,
            bindHost: "::1",
            bindPort: 18080,
            targetHost: "2001:db8::50",
            targetPort: 443
        )
        XCTAssertEqual(localV6.openSSHSpecifier, "-L [::1]:18080:[2001:db8::50]:443")

        // Multi-hop cycle detection (self-loop and transitive A -> B -> A)
        var nodeA = Session(name: "A", host: "198.51.100.10", username: "ops")
        var nodeB = Session(name: "B", host: "198.51.100.11", username: "ops")
        nodeA.jumpServerChain = [nodeB.id]
        nodeB.jumpServerChain = [nodeA.id]
        XCTAssertTrue(SSHArgumentBuilder.hasJumpCycle(startingAt: nodeA.id, jumpChain: [nodeA.id], allSessions: [nodeA, nodeB]))
        XCTAssertTrue(SSHArgumentBuilder.hasJumpCycle(startingAt: nodeA.id, jumpChain: [nodeB.id], allSessions: [nodeA, nodeB]))
        let cycleResult = SSHArgumentBuilder.resolveJumpChain(for: nodeA, availableSessions: [nodeA, nodeB])
        XCTAssertTrue(cycleResult.hasCycle)
    }

    func testPillar2_SSHConfigFullV36ExportParseRoundtrip() throws {
        let bastion = Session(
            name: "bastion-eu",
            host: "198.51.100.5",
            port: 2222,
            username: "jumpuser",
            authMethod: .privateKey(keychainRef: "/tmp/keys/my bastion key", passphraseRef: nil)
        )
        let appServer = Session(
            name: "app-primary",
            host: "198.51.100.6",
            port: 2201,
            username: "deploy",
            authMethod: .certificate(
                keychainRef: "/tmp/keys/id_ed25519",
                certificatePath: "/tmp/keys/id_ed25519-cert.pub",
                passphraseRef: nil
            ),
            folder: "Production\nInjectedLine",
            jumpServerChain: [bastion.id],
            forwardAgent: true,
            compression: true,
            identityAgentPath: "/tmp/agent dir/agent.sock",
            forwardX11: true,
            startupCommand: "tmux attach || tmux new",
            environmentVariables: ["APP_ENV": "prod", "LC_ALL": "C"],
            notes: "Line 1\nLine 2"
        )

        let exported = SessionBundleExporter.generateOpenSSHConfig(from: [bastion, appServer])
        // Multiline injection in folder/notes must remain commented and never become raw directives
        XCTAssertFalse(exported.contains("\nInjectedLine\n"), "Multiline folder name must be sanitized to single-line comment")
        XCTAssertTrue(exported.contains("ForwardX11 yes"))
        XCTAssertTrue(exported.contains("CertificateFile /tmp/keys/id_ed25519-cert.pub"))
        XCTAssertTrue(exported.contains("ProxyJump bastion-eu"))

        // Append extra OpenSSH edge cases: first-value-wins, Match isolation, cert-only key derivation
        let augmented = exported + """

        Host edge-first-wins
            HostName 198.51.100.50
            HostName 198.51.100.99
            User alice
            User bob
            Port 2255
            Port 9999
            CertificateFile /tmp/certs/user_key-cert.pub
        Match host edge-first-wins
            User leaked_from_match
            Port 4444
        """

        let parsed = SSHConfigParser.parse(content: augmented)
        let parsedApp = try XCTUnwrap(parsed.first(where: { $0.hostPattern == "app-primary" }))
        XCTAssertEqual(parsedApp.hostName, "198.51.100.6")
        XCTAssertEqual(parsedApp.port, 2201)
        XCTAssertEqual(parsedApp.user, "deploy")
        XCTAssertTrue(parsedApp.forwardAgent)
        XCTAssertTrue(parsedApp.compression)
        XCTAssertTrue(parsedApp.forwardX11)
        XCTAssertEqual(parsedApp.identityAgent, "/tmp/agent dir/agent.sock")
        XCTAssertEqual(parsedApp.certificateFile, "/tmp/keys/id_ed25519-cert.pub")
        XCTAssertEqual(parsedApp.proxyJump, ["bastion-eu"])
        XCTAssertEqual(parsedApp.environmentVariables["APP_ENV"], "prod")

        // Resolve ProxyJump chains back to Session UUIDs
        let importedSessions = parsed.map { $0.toSession() }
        let linked = SSHConfigParser.resolveProxyJumpChains(hosts: parsed, sessions: importedSessions)
        let linkedBastion = try XCTUnwrap(linked.first(where: { $0.name == "bastion-eu" }))
        let linkedApp = try XCTUnwrap(linked.first(where: { $0.name == "app-primary" }))
        XCTAssertEqual(linkedApp.jumpServerChain, [linkedBastion.id])

        // Verify first-value-wins, Match isolation, and cert-only key derivation
        let edge = try XCTUnwrap(parsed.first(where: { $0.hostPattern == "edge-first-wins" }))
        XCTAssertEqual(edge.hostName, "198.51.100.50")
        XCTAssertEqual(edge.user, "alice")
        XCTAssertEqual(edge.port, 2255)
        let edgeSession = edge.toSession()
        if case .certificate(let keyPath, let certPath, _) = edgeSession.authMethod {
            XCTAssertEqual(keyPath, "/tmp/certs/user_key")
            XCTAssertEqual(certPath, "/tmp/certs/user_key-cert.pub")
        } else {
            XCTFail("Expected .certificate auth derived from *-cert.pub")
        }
    }

    @MainActor
    func testPillar2_SSHURLRoutingIPv6PercentEncodingAndInjectionGuard() throws {
        // Valid ssh:// bracketed IPv6 literal + username + custom port
        let sshIPv6URL = try XCTUnwrap(URL(string: "ssh://ops@[2001:db8::1]:2222"))
        switch IncomingURLRouter.parse(sshIPv6URL) {
        case .success(let req):
            XCTAssertEqual(req.scheme, "ssh")
            XCTAssertEqual(req.username, "ops")
            XCTAssertEqual(req.host, "2001:db8::1")
            XCTAssertEqual(req.port, 2222)
        case .failure(let err):
            XCTFail("Expected valid bracketed IPv6 ssh:// URL, got error: \(err)")
        }

        // Valid aetherterm:// IPv6 host + port route
        let ipv6URL = try XCTUnwrap(URL(string: "aetherterm://connect?host=2001:db8::1&port=2222&user=ops"))
        switch IncomingURLRouter.parse(ipv6URL) {
        case .success(let req):
            XCTAssertEqual(req.username, "ops")
            XCTAssertEqual(req.host, "2001:db8::1")
            XCTAssertEqual(req.port, 2222)
        case .failure(let err):
            XCTFail("Expected valid IPv6 aetherterm:// URL, got error: \(err)")
        }

        // Valid ssh:// without username defaults to port 22 and resolves fallback username
        let noUserURL = try XCTUnwrap(URL(string: "ssh://example.test"))
        switch IncomingURLRouter.parse(noUserURL) {
        case .success(let req):
            XCTAssertNil(req.username)
            XCTAssertEqual(req.port, 22)
            let resolved = try XCTUnwrap(req.resolveSession(from: []))
            XCTAssertFalse(resolved.username.isEmpty)
        case .failure(let err):
            XCTFail("Unexpected failure for host-only ssh:// URL: \(err)")
        }

        // Injection & malformed edge cases MUST be rejected
        let badURLs = [
            "ssh://ops:secret@example.test",                              // embedded password
            "ssh://-oProxyCommand=id@example.test",                       // option injection in user
            "ssh://ops@example.test%0aProxyCommand=id",                   // percent-encoded newline
            "ssh://ops@example.test:0",                                   // port 0
            "ssh://ops@example.test:70000",                               // port > 65535
            "ssh://ops@example.test?ProxyCommand=whoami",                 // query option injection
            "aetherterm://connect?host=-oLocalCommand=id"                 // flag-prefixed host
        ]
        for raw in badURLs {
            if let url = URL(string: raw) {
                if case .success(let req) = IncomingURLRouter.parse(url) {
                    XCTFail("Malicious/invalid URL \(raw) should be rejected, got: \(req)")
                }
            }
        }

        // AppLock deferral queues incoming request until unlocked
        final class LockStateBox: @unchecked Sendable {
            private let lock = NSLock()
            private var locked = true
            var isLocked: Bool {
                get { lock.withLock { locked } }
                set { lock.withLock { locked = newValue } }
            }
        }
        let lockState = LockStateBox()
        let center = NotificationCenter()
        let router = IncomingURLRouter(isLockedProvider: { lockState.isLocked }, notificationCenter: center)
        let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("url-store"))
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func inc() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }
        let dispatched = CounterBox()
        let token = center.addObserver(forName: IncomingURLRouter.connectSessionNotification, object: nil, queue: nil) { _ in
            dispatched.inc()
        }
        defer { center.removeObserver(token) }

        XCTAssertTrue(router.handle(url: ipv6URL, sessionStore: store))
        XCTAssertEqual(router.pendingRequests.count, 1)
        XCTAssertEqual(dispatched.count, 0)

        lockState.isLocked = false
        router.flushPendingIfUnlocked(sessionStore: store)
        XCTAssertTrue(router.pendingRequests.isEmpty)
        XCTAssertEqual(dispatched.count, 1)
    }

    func testPillar2_KnownHostsMultiAlgorithmCoexistenceVsMITMConflict() {
        let keyA1 = Data("ed25519-key-material-1".utf8).base64EncodedString()
        let keyA2 = Data("ed25519-key-material-2-MITM".utf8).base64EncodedString()
        let keyECDSA = Data("ecdsa-p256-key-material-1".utf8).base64EncodedString()
        let content = """
        # Standard dual-algorithm host (must NOT trigger conflict)
        prod.example.test ssh-ed25519 \(keyA1) ops@prod
        prod.example.test ecdsa-sha2-nistp256 \(keyECDSA) ops@prod
        # Bracketed default port matches plain host; different key of SAME algorithm triggers MITM conflict
        [mitm.example.test]:22 ssh-ed25519 \(keyA1)
        mitm.example.test ssh-ed25519 \(keyA2)
        # IPv6 custom port & revoked marker
        [2001:db8::10]:2222 ssh-ed25519 \(keyA1)
        @revoked compromised.example.test ssh-ed25519 \(keyA2)
        |1|c2FsdDEyMzQ=|aGFzaDEyMzQ= ssh-ed25519 \(keyA1)
        """

        let entries = KnownHostsManager.parse(content: content)
        XCTAssertEqual(entries.count, 7)

        let conflicts = KnownHostsManager.detectConflicts(in: entries)
        XCTAssertEqual(conflicts.count, 1, "Multi-algorithm coexistence must not cause false conflict; MITM duplicate must")
        XCTAssertEqual(conflicts.first?.endpoint, "mitm.example.test")
        XCTAssertEqual(conflicts.first?.keyType, "ssh-ed25519")
        XCTAssertEqual(conflicts.first?.conflictingEntries.count, 2)

        // Endpoint matching for IPv6 custom port and default port
        let ipv6Entry = entries.first(where: { $0.hostPattern == "[2001:db8::10]:2222" })
        XCTAssertEqual(ipv6Entry?.matchesEndpoint(host: "2001:db8::10", port: 2222), true)
        XCTAssertEqual(ipv6Entry?.matchesEndpoint(host: "2001:db8::10", port: 22), false)
        XCTAssertTrue(entries.contains { $0.marker == .revoked })
        XCTAssertTrue(entries.contains { $0.isHashed })
    }

    // MARK: - Pillar 3: SFTP Special Chars, Archive/Search, Staging Isolation & ExternalEdit Conflict Machine

    func testPillar3_SFTPSpecialCharsDashPrefixedArchiveExtractAndLiteralGrep() throws {
        // 1. Leading-dash filenames must be prefixed with `./` inside tar & zip to block option injection
        let tarCmd = try XCTUnwrap(SFTPRemoteOperations.archiveCommand(
            items: ["-rf", "report '1' $literal 中文.txt"],
            inDirectory: "/srv/data dir",
            format: .tarGz,
            archiveName: "-evil.tar.gz"
        ))
        XCTAssertTrue(tarCmd.contains("'./-evil.tar.gz'"))
        XCTAssertTrue(tarCmd.contains("'./-rf'"))
        XCTAssertTrue(tarCmd.contains("'report '\\''1'\\'' $literal 中文.txt'"))

        let zipCmd = try XCTUnwrap(SFTPRemoteOperations.archiveCommand(
            items: ["-checkpoint=1", "file.txt"],
            inDirectory: "/srv/data",
            format: .zip,
            archiveName: "pack.zip"
        ))
        XCTAssertTrue(zipCmd.contains("zip -rq 'pack.zip' './-checkpoint=1' 'file.txt'"))

        let unzipCmd = try XCTUnwrap(SFTPRemoteOperations.extractCommand(
            archivePath: "/srv/data/pack.zip",
            targetDirectory: "/srv/out dir"
        ))
        XCTAssertTrue(unzipCmd.contains("unzip -oq '/srv/data/pack.zip' -d '/srv/out dir'"))

        // 2. Compound extensions preserved in availableRemoteName
        XCTAssertEqual(
            SFTPRemoteOperations.availableRemoteName(for: "backup.tar.gz", isDirectory: false, existingNames: ["backup.tar.gz"]),
            "backup (2).tar.gz"
        )
        XCTAssertEqual(
            SFTPRemoteOperations.availableRemoteName(for: "logs.tar.bz2", isDirectory: false, existingNames: ["logs.tar.bz2"]),
            "logs (2).tar.bz2"
        )
        XCTAssertEqual(
            SFTPRemoteOperations.availableRemoteName(for: "dump.tar.xz", isDirectory: false, existingNames: ["dump.tar.xz"]),
            "dump (2).tar.xz"
        )

        // 3. Literal grep -F & colon-preserving parse with regex metacharacters
        let grepCmd = try XCTUnwrap(SFTPRemoteOperations.searchCommand(
            basePath: "/srv/app",
            query: "foo.*[bar]+(baz)?",
            mode: .content
        ))
        XCTAssertTrue(grepCmd.contains("grep -rnI --max-count=5 -F -- 'foo.*[bar]+(baz)?'"))

        let parsedHits = SFTPRemoteOperations.parseSearchOutput(
            "/srv/app/a:b.log:42:http://localhost:8080/api:v1 foo.*[bar]+(baz)?\n",
            mode: .content
        )
        XCTAssertEqual(parsedHits.count, 1)
        XCTAssertEqual(parsedHits[0].path, "/srv/app/a:b.log")
        XCTAssertEqual(parsedHits[0].lineNumber, 42)
        XCTAssertEqual(parsedHits[0].snippet, "http://localhost:8080/api:v1 foo.*[bar]+(baz)?")

        // 4. Deterministic .aetherpart staging isolation: distinct sessions downloading same filename never collide
        let s1 = Session(name: "S1", host: "198.51.100.1", username: "ops")
        let s2 = Session(name: "S2", host: "198.51.100.2", username: "ops")
        let dest = tempDir.appendingPathComponent("shared.bin")
        let part1 = TransferManager.deterministicStagingURL(sessionID: s1.id, remotePath: "/var/shared.bin", localURL: dest)
        let part2 = TransferManager.deterministicStagingURL(sessionID: s2.id, remotePath: "/var/shared.bin", localURL: dest)
        XCTAssertTrue(part1.lastPathComponent.hasSuffix(".aetherpart"))
        XCTAssertTrue(part2.lastPathComponent.hasSuffix(".aetherpart"))
        XCTAssertNotEqual(part1, part2, "Two sessions downloading the same filename must get isolated .aetherpart files")
    }

    @MainActor
    func testPillar3_ExternalEditConflictKeepLocalVsReloadRemoteStateMachine() async throws {
        let suiteName = "com.apexterm.tests.parity.extedit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomainAndPlist(forName: suiteName) }

        final class RemoteBox: @unchecked Sendable {
            private let lock = NSLock()
            var content = "v1-initial"
            var mtime: TimeInterval = 1000
            var uploadCount = 0

            func read() -> (String, TimeInterval) {
                lock.withLock { (content, mtime) }
            }
            func write(_ newText: String, bumpTime: TimeInterval) {
                lock.withLock {
                    content = newText
                    mtime = bumpTime
                }
            }
            func recordUpload(_ newText: String) {
                lock.withLock {
                    content = newText
                    mtime += 10
                    uploadCount += 1
                }
            }
            func meta() -> ExternalEditSessionManager.RemoteFileMetadata {
                lock.withLock {
                    let data = Data(content.utf8)
                    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    return ExternalEditSessionManager.RemoteFileMetadata(
                        mtime: mtime,
                        size: Int64(data.count),
                        sha256: digest
                    )
                }
            }
        }

        let remote = RemoteBox()
        let stagingRoot = tempDir.appendingPathComponent("ext-staging", isDirectory: true)
        let manager = ExternalEditSessionManager(
            defaults: defaults,
            stagingRootURL: stagingRoot,
            debounceDuration: .milliseconds(40),
            fallbackPollInterval: .milliseconds(40),
            downloadHandler: { _, localURL in
                let (text, _) = remote.read()
                try Data(text.utf8).write(to: localURL, options: .atomic)
            },
            uploadHandler: { localURL, _ in
                let text = try String(contentsOf: localURL, encoding: .utf8)
                remote.recordUpload(text)
            },
            metadataProbeHandler: { _ in remote.meta() },
            openHandler: { _, _, _ in "TestEditor" }
        )
        defer { manager.stopAllSessions() }

        // Open remote file
        let edit = try await manager.openInExternalEditor(
            sessionName: "test-host",
            remotePath: "/etc/app.conf"
        )
        XCTAssertEqual(try String(contentsOf: edit.localURL, encoding: .utf8), "v1-initial")

        // 1. Mutate remote externally, then edit local -> debounced watcher must enter .conflict
        remote.write("v2-remote-change", bumpTime: 2000)
        try Data("v2-local-change".utf8).write(to: edit.localURL, options: .atomic)
        let conflict1Deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < conflict1Deadline, manager.session(id: edit.id)?.status.isConflict != true {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(manager.session(id: edit.id)?.status.isConflict == true, "Remote divergence must enter .conflict state")

        // 2. Choose "Keep Local (Force Upload)" -> overwrites remote and returns to .synced
        await manager.resolveConflictForceOverwrite(id: edit.id)
        XCTAssertEqual(remote.read().0, "v2-local-change")
        XCTAssertEqual(manager.session(id: edit.id)?.status, .synced)

        // 3. Trigger second conflict and choose "Reload Remote" -> local file replaced with remote version
        remote.write("v3-remote-authoritative", bumpTime: 3000)
        try Data("v3-local-discard".utf8).write(to: edit.localURL, options: .atomic)
        let conflict2Deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < conflict2Deadline, manager.session(id: edit.id)?.status.isConflict != true {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(manager.session(id: edit.id)?.status.isConflict == true)

        await manager.resolveConflictReloadRemote(id: edit.id)
        XCTAssertEqual(try String(contentsOf: edit.localURL, encoding: .utf8), "v3-remote-authoritative")
        XCTAssertEqual(manager.session(id: edit.id)?.status, .watching)

        // 4. Stop all sessions removes staging file
        let stagedPath = edit.localURL.path
        manager.stopAllSessions()
        XCTAssertTrue(manager.activeSessions.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedPath))
    }

    // MARK: - Pillar 4: Metrics, Persistent Frame Decoder, Process/Container/K8s & Unified [PROD] Guardrails

    func testPillar4_Agentless64CoreMetricsAndPersistentFrameStress() {
        // 1. 64-core Linux metrics parse
        var statLines = ["cpu  10000 0 2000 88000 100 0 0 0 0 0"]
        for core in 0..<64 {
            statLines.append("cpu\(core) 100 0 20 880 0 0 0 0 0 0")
        }
        let sample = """
        \(statLines.joined(separator: "\n"))
        MemTotal:       131072000 kB
        MemAvailable:    65536000 kB
        ---DF---
        Filesystem 1024-blocks Used Available Capacity Mounted on
        /dev/nvme0n1p1 1048576000 524288000 524288000 50% /
        ---UPTIME---
        86400.50 123456.00
        ---LOAD---
        1.25 1.10 0.95 2/512 9999
        """
        let monitor = AgentlessMonitor()
        var prevCpu: AgentlessMonitor.CpuTickState? = nil
        var prevNet: AgentlessMonitor.NetTickState? = nil
        let metrics = monitor.parseOutput(sample, prevCpu: &prevCpu, prevNet: &prevNet)
        XCTAssertEqual(metrics.cpuCores, 64)
        XCTAssertEqual(metrics.memoryTotalBytes, 131_072_000 * 1024)
        XCTAssertEqual(metrics.diskTotalBytes, 1_048_576_000 * 1024)

        // 2. Persistent frame decoder across 1-byte chunks, noise prefix, duplicate start & overflow truncation
        let wire =
            "motd-noise\n" +
            "\(AgentlessMonitor.frameStartMarker)\nFRAME_ONE\n\(AgentlessMonitor.frameEndMarker)\n" +
            "\(AgentlessMonitor.frameStartMarker)\nFRAME_TWO\r\n\(AgentlessMonitor.frameEndMarker)\n"
        var decoder = AgentlessMonitor.AgentlessFrameDecoder()
        var extracted: [String] = []
        for ch in wire {
            extracted.append(contentsOf: decoder.append(String(ch)))
        }
        XCTAssertEqual(extracted, ["FRAME_ONE", "FRAME_TWO"])

        // Oversized corrupt chunk (>512KB without end marker) must truncate without unbounded memory growth, then parse next valid frame
        var overflowDecoder = AgentlessMonitor.AgentlessFrameDecoder()
        _ = overflowDecoder.append(AgentlessMonitor.frameStartMarker + "\n" + String(repeating: "Z", count: 600_000))
        let recovered = overflowDecoder.append("\n\(AgentlessMonitor.frameStartMarker)\nCLEAN_AFTER_OVERFLOW\n\(AgentlessMonitor.frameEndMarker)\n")
        XCTAssertEqual(recovered, ["CLEAN_AFTER_OVERFLOW"])
    }

    func testPillar4_ProcessInspectorCriticalPIDAndContainerK8sGuards() {
        // Process inspector protected PIDs & large RSS overflow safety
        let psOut = """
        PID USER %CPU %MEM RSS VSZ STAT COMMAND ARGS
        1 root 0.1 0.1 12000 160000 Ss systemd /sbin/init
        420 root 0.0 0.2 8192 72000 Ss sshd sshd: /usr/sbin/sshd -D
        9999 ops 12.5 5.0 999999999999999 999999999999999 Rl worker ./worker --port 8080
        """
        let procs = ProcessListParser.parsePSOutput(psOut)
        XCTAssertEqual(procs.count, 3)
        XCTAssertTrue(procs[0].isProtected)
        XCTAssertTrue(procs[1].isProtected)
        XCTAssertFalse(procs[2].isProtected)
        XCTAssertFalse(procs[2].canKill(sessionPid: 9999).allowed, "Must never allow killing current shell PID")
        XCTAssertTrue(procs[2].canKill(sessionPid: 1234).allowed)

        // Docker/Podman container ID injection guard
        XCTAssertNil(AgentlessMonitor.containerActionCommand(runtime: .docker, id: "abc;rm -rf /", action: .restart))
        XCTAssertNotNil(AgentlessMonitor.containerActionCommand(runtime: .docker, id: "a1b2c3d4e5f6", action: .restart))

        // Kubernetes protected namespace & RFC-1123 allowlist
        XCTAssertTrue(KubernetesCommandBuilder.isProtectedSystemNamespace("kube-system"))
        XCTAssertTrue(KubernetesCommandBuilder.isProtectedSystemNamespace("kube-public"))
        XCTAssertFalse(KubernetesCommandBuilder.isProtectedSystemNamespace("payments"))
        XCTAssertFalse(KubernetesCommandBuilder.isValidPodName("bad;whoami"))
        XCTAssertTrue(KubernetesCommandBuilder.isValidPodName("api-server-7d9f8c-abc12"))
    }

    @MainActor
    func testPillar4_UnifiedProdEnvironmentSafetyGuardrailsAndBatchClustering() {
        let prodSession = Session(name: "db-master", host: "198.51.100.70", username: "ops", environmentTier: .prod)
        let devSession = Session(name: "dev-box", host: "198.51.100.71", username: "ops", environmentTier: .dev)

        // 1. BatchOps production detection
        XCTAssertTrue(BatchOperationsSheet.isProductionSession(prodSession))
        XCTAssertFalse(BatchOperationsSheet.isProductionSession(devSession))

        // 2. PasteSafetyHelper escalates dangerous command in PROD even on single line
        let dangerAnalysis = PasteSafetyHelper.analyze("rm -rf /var/lib/postgresql")
        XCTAssertTrue(dangerAnalysis.hasDangerousCommand)
        XCTAssertTrue(dangerAnalysis.shouldConfirm(multilineGuardEnabled: false, prodGuardEnabled: true, isProductionEnvironment: true))
        XCTAssertFalse(dangerAnalysis.shouldConfirm(multilineGuardEnabled: false, prodGuardEnabled: true, isProductionEnvironment: false))

        // 3. Environment Watermark text
        XCTAssertEqual(WorkspaceView.environmentWatermarkText(for: .prod, enabled: true), "PROD")
        XCTAssertEqual(WorkspaceView.environmentWatermarkText(for: .staging, enabled: true), "STAGING")
        XCTAssertNil(WorkspaceView.environmentWatermarkText(for: .dev, enabled: true))

        // 4. Protected Systemd sshd stop blocked
        XCTAssertNil(AgentlessMonitor.systemdActionCommand(unit: "sshd", action: .stop))
        XCTAssertNil(AgentlessMonitor.systemdActionCommand(unit: "systemd-journald", action: .stop))
        XCTAssertNotNil(AgentlessMonitor.systemdActionCommand(unit: "nginx", action: .restart))

        // 5. K8s kube-system guardrail
        let kubePod = KubernetesPodItem(name: "coredns-1", namespace: "kube-system", phase: "Running")
        XCTAssertTrue(kubePod.isInProtectedNamespace)

        // 6. BatchOutputClusterer baseline vs drift clustering
        let h1 = BatchOutputHostSample(id: UUID(), hostName: "web-1", hostAddress: "ops@198.51.100.1:22", stdout: "nginx 1.26.2\nstatus: ok\n")
        let h2 = BatchOutputHostSample(id: UUID(), hostName: "web-2", hostAddress: "ops@198.51.100.2:22", stdout: "nginx 1.26.2\nstatus: ok\n")
        let h3 = BatchOutputHostSample(id: UUID(), hostName: "web-3", hostAddress: "ops@198.51.100.3:22", stdout: "nginx 1.24.0\nstatus: degraded\n")
        let report = BatchOutputClusterer.cluster(samples: [h1, h2, h3])
        XCTAssertEqual(report.clusters.count, 2)
        XCTAssertEqual(report.baselineCluster?.hostCount, 2)
        XCTAssertEqual(report.driftClusters.count, 1)
        XCTAssertEqual(report.driftClusters.first?.hosts.first?.hostName, "web-3")
    }

    // MARK: - Pillar 5: Multi-Window, Tabs/Snapshots, Command Palette/Snippets/Triggers & Defense-in-Depth

    @MainActor
    func testPillar5_MultiWindowGuardsTabPoliciesAndWorkspaceSnapshotRoundtrip() throws {
        // 1. Multi-window connected sessions registry isolation
        let registry = WorkspaceConnectedSessionsRegistry.shared
        let winA = UUID()
        let winB = UUID()
        let sid1 = UUID()
        let sid2 = UUID()
        defer {
            registry.remove(windowID: winA)
            registry.remove(windowID: winB)
        }
        registry.update(windowID: winA, sessionIDs: [sid1])
        registry.update(windowID: winB, sessionIDs: [sid2])
        XCTAssertTrue(registry.mergedSessionIDs.isSuperset(of: [sid1, sid2]))
        registry.remove(windowID: winA)
        XCTAssertFalse(registry.mergedSessionIDs.contains(sid1))
        XCTAssertTrue(registry.mergedSessionIDs.contains(sid2), "Closing window A must not wipe window B's connected sessions")

        // 2. Tab close-left/right/other policies & closeGuardSummary for live TUI
        let s1 = Session(name: "T1", host: "198.51.100.1", username: "ops")
        let s2 = Session(name: "T2", host: "198.51.100.2", username: "ops")
        let s3 = Session(name: "T3", host: "198.51.100.3", username: "ops")
        let t1 = TerminalTabItem(session: s1, sshClient: MockSSHSession(session: s1))
        let t2 = TerminalTabItem(session: s2, sshClient: MockSSHSession(session: s2))
        let t3 = TerminalTabItem(session: s3, sshClient: MockSSHSession(session: s3))
        defer { t1.tearDown(); t2.tearDown(); t3.tearDown() }

        let tabs = [t1, t2, t3]
        XCTAssertEqual(WorkspaceView.tabsToTheLeft(of: t2.id, in: tabs).map(\.id), [t1.id])
        XCTAssertEqual(WorkspaceView.tabsToTheRight(of: t2.id, in: tabs).map(\.id), [t3.id])
        XCTAssertEqual(WorkspaceView.otherTabs(excluding: t2.id, in: tabs).map(\.id), [t1.id, t3.id])

        // Simulate live TUI on t1 -> closeGuardSummary requires confirmation
        t1.panes.first?.connectionState = .connected
        t1.panes.first?.ringBuffer.appendStream("\u{1B}[?1049hVIM")
        let guardSummary = WorkspaceView.closeGuardSummary(for: [t1], externalEditSessions: [])
        XCTAssertEqual(guardSummary.liveTUICount, 1)
        XCTAssertTrue(guardSummary.requiresConfirmation)

        // 3. WorkspaceSnapshot persistence roundtrip preserving split ratio & active pane/tab
        let snapStore = WorkspaceSnapshotStore(baseDirectory: tempDir.appendingPathComponent("snaps"))
        let tabSnap1 = WorkspaceTabSnapshot(
            sessionID: s1.id,
            splitMode: .vertical,
            paneCount: 2,
            paneSplitRatio: 0.62,
            isPaneMaximized: true,
            currentRemotePath: "/var/log",
            isDirectoryLinkageEnabled: false
        )
        let tabSnapLocal = WorkspaceTabSnapshot(sessionID: nil, isLocal: true, customTitle: "Local Zsh")
        let created = snapStore.createSnapshot(
            name: "Incident Layout",
            tabs: [tabSnap1, tabSnapLocal],
            selectedTabIndex: 1,
            isSFTPVisible: false,
            filesSplitRatio: 0.78
        )
        let reloadedStore = WorkspaceSnapshotStore(baseDirectory: tempDir.appendingPathComponent("snaps"))
        let restored = try XCTUnwrap(reloadedStore.snapshot(id: created.id))
        XCTAssertEqual(restored.selectedTabIndex, 1)
        XCTAssertEqual(restored.filesSplitRatio, 0.78, accuracy: 0.001)
        XCTAssertEqual(restored.tabs.first?.splitMode, .vertical)
        XCTAssertEqual(restored.tabs.first?.paneSplitRatio ?? 0, 0.62, accuracy: 0.001)
        XCTAssertEqual(restored.tabs.first?.isPaneMaximized, true)
        XCTAssertEqual(restored.resolvedTabs(using: [s1]).count, 2)
        XCTAssertEqual(restored.resolvedTabs(using: []).count, 1, "Deleted remote session tabs must be filtered while keeping local tabs")
    }

    @MainActor
    func testPillar5_CommandPaletteAllPrefixesQuickCommandsAndTriggers() {
        let store = SessionStore(baseDirectory: tempDir.appendingPathComponent("palette-store"))
        let session = Session(
            name: "Checkout-API",
            host: "198.51.100.80",
            username: "deploy",
            notes: "Runbook: flush-redis-cache on failover"
        )
        store.addSession(session)
        let snippet = Snippet(title: "Restart Service", command: "systemctl restart {{svc}} # {{date}}", category: "服务")
        store.addSnippet(snippet)

        let items = CommandPaletteModalView.buildItems(store: store, snapshots: [])
        XCTAssertTrue(CommandPaletteSearchEngine.search(items: items, query: ">ANSI").contains { $0.action == .executeAppAction(.exportTranscript) })
        XCTAssertEqual(CommandPaletteSearchEngine.search(items: items, query: "@flush-redis-cache").first?.action, .connectSession(session.id))
        XCTAssertTrue(CommandPaletteSearchEngine.search(items: items, query: "/var").contains { $0.category == .bookmark })
        XCTAssertTrue(CommandPaletteSearchEngine.search(items: items, query: "#Restart").contains { $0.category == .snippet })

        // `!` OSC 133 command history mode
        let rec = CommandExecutionRecord(commandText: "journalctl -u checkout -f", promptStartLine: 0, commandStartLine: 0, outputStartLine: 1, exitCode: 0)
        XCTAssertEqual(CommandPaletteModalView.filterCommandHistory([rec], query: "!checkout").count, 1)

        // Quick command {{var}} & {{date}} resolution
        XCTAssertEqual(snippet.extractVariables(), ["svc"])
        let resolvedCmd = snippet.resolvedCommand(context: ["svc": "checkout"])
        XCTAssertTrue(resolvedCmd.hasPrefix("systemctl restart checkout # 20"))

        // Trigger cooldown & auto-response gating
        let trigger = Trigger(name: "Continue", regexPattern: "continue\\?", action: .sendResponse(text: "yes\n"), cooldownSeconds: 10)
        let highlighter = KeywordHighlighter()
        highlighter.setTriggers([trigger])
        XCTAssertTrue(highlighter.evaluateActions(in: "Do you want to continue?", allowAutoResponse: false).isEmpty)
        XCTAssertEqual(highlighter.evaluateActions(in: "Do you want to continue?", allowAutoResponse: true).count, 1)
        XCTAssertTrue(highlighter.evaluateActions(in: "Do you want to continue?", allowAutoResponse: true).isEmpty, "Cooldown must suppress immediate re-fire")
    }

    @MainActor
    func testPillar5_SecurityDefenseInDepthAuditRedactionICloudV2AndAetherPack() async throws {
        // 1. SessionLogRedactor across 1-byte chunk splits (plain & rawAnsi colored splits)
        let secretLog = """
        Authorization: Bearer ghp_SuperSecretToken1234567890
        Authorization: Basic dXNlcjpwYXNzMTIz
        export API_KEY=AKIAIOSFODNN7EXAMPLE password=MyPass999!
        curl https://admin:TopSecretPW@api.example.test/v1
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAABG5vbmU=
        -----END OPENSSH PRIVATE KEY-----
        """
        var redactor = SessionLogRedactor()
        var redactedPlain = ""
        for ch in secretLog {
            redactedPlain.append(redactor.redactChunk(String(ch)))
        }
        redactedPlain.append(redactor.flush())

        for leaked in ["ghp_SuperSecretToken1234567890", "dXNlcjpwYXNzMTIz", "AKIAIOSFODNN7EXAMPLE", "MyPass999!", "TopSecretPW", "b3BlbnNzaC1rZXktdjEAAAAABG5vbmU="] {
            XCTAssertFalse(redactedPlain.contains(leaked), "Redactor leaked secret: \(leaked)")
        }

        // Colored rawAnsi split across color codes
        let ansiSecret = "\u{1B}[31mpass\u{1B}[32mword\u{1B}[0m=\u{1B}[33mColorSecret77!\u{1B}[0m\n"
        var rawRedactor = SessionLogRedactor()
        var redactedAnsi = ""
        for ch in ansiSecret {
            redactedAnsi.append(rawRedactor.redactRawAnsiChunk(String(ch)))
        }
        redactedAnsi.append(rawRedactor.flushRawAnsi())
        XCTAssertFalse(redactedAnsi.contains("ColorSecret77!"), "Raw ANSI shadow redactor must scrub color-split secrets")

        // 2. iCloud v2 merge preserves local Keychain secret reference while pulling cloud metadata
        let cloudBackend = FileSystemCloudStorageBackend(cloudDirectory: tempDir.appendingPathComponent("cloud-v2"))
        let sharedID = UUID()
        let t0 = Date().addingTimeInterval(-120)
        let t1 = Date()

        let storeLocal = SessionStore(baseDirectory: tempDir.appendingPathComponent("local-mac"))
        storeLocal.addSession(Session(
            id: sharedID,
            name: "VaultHost",
            host: "198.51.100.10",
            username: "ops",
            authMethod: .password(keychainRef: "kc-local-secret-ref"),
            updatedAt: t0
        ))
        let storeRemote = SessionStore(baseDirectory: tempDir.appendingPathComponent("remote-mac"))
        storeRemote.addSession(Session(
            id: sharedID,
            name: "VaultHost-Renamed",
            host: "198.51.100.10",
            username: "ops",
            authMethod: .password(keychainRef: ""),
            notes: "Updated from Mac B",
            updatedAt: t1
        ))
        let mgrRemote = iCloudSyncManager(storageBackend: cloudBackend, sessionStore: storeRemote, deviceId: "mac-b", deviceName: "Mac B")
        _ = try await mgrRemote.syncNow()

        let mgrLocal = iCloudSyncManager(storageBackend: cloudBackend, sessionStore: storeLocal, deviceId: "mac-a", deviceName: "Mac A")
        _ = try await mgrLocal.syncNow()

        let merged = try XCTUnwrap(storeLocal.sessions.first(where: { $0.id == sharedID }))
        XCTAssertEqual(merged.name, "VaultHost-Renamed")
        XCTAssertEqual(merged.notes, "Updated from Mac B")
        if case .password(let ref) = merged.authMethod {
            XCTAssertEqual(ref, "kc-local-secret-ref", "iCloud smart merge must preserve local Keychain ref")
        } else {
            XCTFail("Expected preserved password authMethod")
        }

        // 3. .aetherpack AES-256-GCM encrypt/decrypt + header tamper rejection
        let pack = AetherSharePack(sessions: [merged])
        let bundle = SharePackSecretBundle(pack: pack, credentials: SharePackCredentialPayload())
        let header = AetherShareEnvelopeHeader(
            groupNames: ["SRE"],
            sessionCount: 1,
            tunnelCount: 0,
            includesCredentials: false
        )
        let envelope = try SharePackCrypto.encryptBundle(bundle, mode: .passphrase, passphrase: "Strong-Test-Pass-2026!", header: header)
        let decrypted = try SharePackCrypto.decryptEnvelope(envelope, passphrase: "Strong-Test-Pass-2026!")
        XCTAssertEqual(decrypted.pack.sessions.count, 1)

        // Wrong passphrase must fail
        XCTAssertThrowsError(try SharePackCrypto.decryptEnvelope(envelope, passphrase: "Wrong-Pass"))

        // Tampered header magic must fail
        let tampered = AetherShareEnvelope(
            magic: "TAMPERED",
            envelopeVersion: envelope.envelopeVersion,
            protectionMode: envelope.protectionMode,
            header: envelope.header,
            plainPack: envelope.plainPack,
            encryptedPayload: envelope.encryptedPayload
        )
        XCTAssertThrowsError(try SharePackCrypto.decryptEnvelope(tampered, passphrase: "Strong-Test-Pass-2026!"))
    }
}
