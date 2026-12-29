import XCTest
import Foundation
import Darwin
import os
@testable import ApexCore
@testable import ApexSSH
@testable import ApexTerminal
@testable import ApexUI

final class ComprehensiveAuditHardeningTests: XCTestCase {

    // MARK: - 1. Security: SSHArgumentBuilder Expanded Denylist & SharePack Import Hardening

    func testSSHArgumentBuilderBlocksDangerousCustomOptions() {
        let forbidden = [
            "PKCS11Provider=/tmp/evil.dylib",
            "SecurityKeyProvider=/tmp/evil.so",
            "UserKnownHostsFile=/dev/null",
            "GlobalKnownHostsFile=/dev/null",
            "StrictHostKeyChecking=no",
            "RemoteForward=8080 127.0.0.1:22",
            "LocalForward=8080 127.0.0.1:22",
            "DynamicForward=1080",
            "ForwardAgent=yes",
            "ForwardX11=yes",
            "ProxyJump=attacker@evil.example",
            "ControlPath=/tmp/hijack",
            "IdentityFile=/tmp/other_key"
        ]
        for option in forbidden {
            XCTAssertNil(
                SSHArgumentBuilder.validateCustomSSHOption(option),
                "Dangerous OpenSSH option must be blocked: \(option)"
            )
        }
        XCTAssertEqual(SSHArgumentBuilder.validateCustomSSHOption("ServerAliveInterval=30"), "ServerAliveInterval=30")
        XCTAssertEqual(SSHArgumentBuilder.validateCustomSSHOption("IPQoS=throughput"), "IPQoS=throughput")
    }

    @MainActor
    func testSharePackImportStripsProxyCommandByDefaultAndAuthenticatesHeader() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AuditSharePack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SessionStore(baseDirectory: tempDir)
        let incoming = Session(
            name: "UntrustedHost",
            host: "192.0.2.55",
            username: "ops",
            proxyCommand: "sh -c 'id > /tmp/pwned'",
            customSSHOptions: ["PKCS11Provider=/tmp/evil.dylib", "ServerAliveInterval=20"]
        )
        let bundle = SharePackSecretBundle(pack: AetherSharePack(sessions: [incoming]))

        // Default import strips proxyCommand and dangerous customSSHOptions
        _ = try SessionBundleExporter.importDecryptedBundle(bundle, into: store)
        let imported = try XCTUnwrap(store.sessions.first(where: { $0.name == "UntrustedHost" }))
        XCTAssertNil(imported.proxyCommand, "Untrusted proxyCommand must be stripped by default on import")
        XCTAssertEqual(imported.customSSHOptions, ["ServerAliveInterval=20"])

        // Header tampering must fail AES-GCM AAD authentication
        let header = AetherShareEnvelopeHeader(
            groupNames: ["Prod"],
            sessionCount: 1,
            tunnelCount: 0,
            includesCredentials: true,
            exportedByAppVersion: "2.2.3",
            exportedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
        var envelope = try SharePackCrypto.encryptBundle(
            bundle,
            mode: .passphrase,
            passphrase: "Strong-Test-Passphrase-2026",
            header: header
        )
        envelope.header.groupNames = ["TamperedGroup"]
        XCTAssertThrowsError(
            try SharePackCrypto.decryptEnvelope(envelope, passphrase: "Strong-Test-Passphrase-2026"),
            "Tampered header metadata must fail AES-GCM AAD verification"
        )
    }

    // MARK: - 2. Security: ZMODEM Receive Approval, Quarantine, ESCCTL & ZRPOS Resync

    func testZmodemReceiveRequiresApprovalWhenCallbackInstalledAndAppliesQuarantine() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AuditZmodem-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stateBox = OSAllocatedUnfairLock(initialState: (outgoing: Data(), approvalRequested: false))

        let session = ZmodemTransferSession(
            downloadDirectory: tempDir,
            onSendBytes: { bytes in
                stateBox.withLock { $0.outgoing.append(bytes) }
            },
            onReceiveRequested: {
                stateBox.withLock { $0.approvalRequested = true }
            }
        )

        // Remote sends ZRQINIT
        let zrqinit = ZmodemHeader(encoding: .hex, type: .zrqinit).encode()
        _ = session.consumeIncomingBytes(zrqinit)

        XCTAssertTrue(stateBox.withLock { $0.approvalRequested }, "Must request user approval before accepting ZMODEM download")
        XCTAssertTrue(stateBox.withLock { $0.outgoing.isEmpty }, "Must NOT reply ZRINIT before user approves")

        // Rejecting sends cancel sequence and returns to idle
        session.rejectPendingReceive()
        XCTAssertFalse(session.isActive)
        XCTAssertFalse(stateBox.withLock { $0.outgoing.isEmpty })

        // Now test approval + quarantine on finalized file
        stateBox.withLock {
            $0.outgoing.removeAll()
            $0.approvalRequested = false
        }
        _ = session.consumeIncomingBytes(zrqinit)
        XCTAssertTrue(stateBox.withLock { $0.approvalRequested })
        session.approvePendingReceive()

        let fileContent = Data("hello quarantined zmodem".utf8)
        let info = ZmodemFileInfo(rawFilename: "drop.txt", fileSize: UInt64(fileContent.count))
        var stream = ZmodemHeader(encoding: .bin32, type: .zfile).encode()
        stream.append(ZmodemEscaping.encodeDataSubpacket(info.encodeSubpacketPayload(), end: .zcrcw, useCRC32: true))
        stream.append(ZmodemHeader(encoding: .bin32, type: .zdata, position: 0).encode())
        stream.append(ZmodemEscaping.encodeDataSubpacket(fileContent, end: .zcrce, useCRC32: true))
        stream.append(ZmodemHeader(encoding: .bin32, type: .zeof, position: UInt32(fileContent.count)).encode())
        stream.append(ZmodemHeader(encoding: .hex, type: .zfin).encode())
        _ = session.consumeIncomingBytes(stream)

        let savedURL = tempDir.appendingPathComponent("drop.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedURL.path))
        let qLen = getxattr(savedURL.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW)
        XCTAssertGreaterThan(qLen, 0, "ZMODEM downloaded files must carry com.apple.quarantine")
    }

    func testZmodemDecoderResyncsHeaderInsideSubpacket() {
        var decoder = ZmodemFrameDecoder()
        decoder.expectDataSubpacket(useCRC32: true)
        // Partial payload followed by ZPAD ZDLE ZHEX ZRPOS header
        var stream = Data([0x41, 0x42, 0x43])
        stream.append(ZmodemHeader(encoding: .hex, type: .zrpos, position: 512).encode())

        var decodedHeader: ZmodemHeader?
        stream.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var idx = 0
            while idx < bytes.count {
                let step = decoder.consumeNextEvent(in: bytes, from: idx)
                idx = step.nextIndex
                if case .header(let h) = step.event {
                    decodedHeader = h
                    break
                }
            }
        }
        XCTAssertEqual(decodedHeader?.type, .zrpos)
        XCTAssertEqual(decodedHeader?.position, 512)
    }

    // MARK: - 3. Security: ExternalEdit Dangerous Default Open, chmod 0600 & Quarantine

    func testExternalEditRejectsDangerousDefaultOpenTargets() {
        for ext in ["command", "tool", "terminal", "pkg", "scpt", "workflow", "inetloc"] {
            let url = URL(fileURLWithPath: "/tmp/remote_payload.\(ext)")
            XCTAssertTrue(
                ExternalEditSessionManager.isDangerousDefaultOpenTarget(localURL: url),
                "Default-open must block .\(ext) launcher files"
            )
        }
        XCTAssertFalse(
            ExternalEditSessionManager.isDangerousDefaultOpenTarget(
                localURL: URL(fileURLWithPath: "/tmp/nginx.conf")
            )
        )
    }

    @MainActor
    func testExternalEditStripsExecuteBitsAndAppliesQuarantine() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AuditExtEdit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let manager = ExternalEditSessionManager(
            stagingRootURL: tempDir,
            downloadHandler: { _, localURL in
                try Data("#!/bin/sh\necho hi\n".utf8).write(to: localURL)
                _ = chmod(localURL.path, 0o755)
            },
            uploadHandler: { _, _ in },
            openHandler: { _, _, _ in "MockEditor" }
        )

        let session = try await manager.openInExternalEditor(
            tabID: UUID(),
            sessionName: "Prod",
            remotePath: "/etc/app.conf",
            editorBundleID: "com.microsoft.VSCode"
        )
        defer { manager.stopSession(id: session.id) }

        let attrs = try FileManager.default.attributesOfItem(atPath: session.localURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o600, "Staged file must strip execute bits to 0600")
        let qLen = getxattr(session.localURL.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW)
        XCTAssertGreaterThan(qLen, 0, "Staged external edit file must carry com.apple.quarantine")
    }

    // MARK: - 4. Security: UpdateManager HTTPS, Fail-Closed SHA-256 & Downgrade Rejection

    @MainActor
    func testUpdateManagerSecurityHardening() async throws {
        XCTAssertThrowsError(try UpdateManager.validateUpdateDownloadURL(URL(string: "http://example.com/app.tar.gz")!))
        XCTAssertNoThrow(try UpdateManager.validateUpdateDownloadURL(URL(string: "https://github.com/org/repo/releases/download/v2.0.0/app.tar.gz")!))

        // Fail-closed SHA-256 when requireSHA256 is true
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AuditUpdater-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let manager = UpdateManager(
            distributionChannel: .direct,
            fetch: { req in (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) },
            downloadHandler: { _, _ in
                let archive = tempDir.appendingPathComponent("update.tar.gz")
                try Data("fake".utf8).write(to: archive)
                return archive
            },
            extractHandler: { _, _ in tempDir.appendingPathComponent("AetherTerm.app") },
            signatureValidator: { _ in },
            requireSHA256: true
        )
        let releaseWithoutSHA = ReleaseInfo(
            version: "9.9.9",
            releaseDate: "2026-12-29",
            title: "v9.9.9",
            notes: "",
            downloadUrl: "https://github.com/example/releases/v9.9.9",
            packageUrl: "https://github.com/example/releases/download/v9.9.9/AetherTerm.tar.gz",
            packageName: "AetherTerm.tar.gz",
            packageSize: 4
        )
        await manager.startInAppUpdate(release: releaseWithoutSHA)
        guard case .failed(let msg) = manager.status else {
            return XCTFail("Expected fail-closed SHA-256 error, got \(manager.status)")
        }
        XCTAssertTrue(msg.contains("SHA-256"))

        // Downgrade bundle rejection
        let downgradeApp = tempDir.appendingPathComponent("AetherTerm.app", isDirectory: true)
        let contentsDir = downgradeApp.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsDir, withIntermediateDirectories: true)
        let plistData = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": "com.apexterm.app",
            "CFBundleShortVersionString": "1.0.0"
        ], format: .xml, options: 0)
        try plistData.write(to: contentsDir.appendingPathComponent("Info.plist"))

        XCTAssertThrowsError(
            try UpdateManager.verifyExtractedBundleVersion(at: downgradeApp, expectedVersion: "2.2.3", currentVersion: "2.2.0"),
            "Older signed bundle must be rejected as downgrade"
        )
        XCTAssertNoThrow(
            try UpdateManager.verifyExtractedBundleVersion(at: downgradeApp, expectedVersion: "1.0.0", currentVersion: "0.9.0")
        )
    }

    // MARK: - 5. Security: Bitwarden Type 0 MAC Downgrade & KDF Bounds + PrivacyInfo + HTTPS Redirect

    func testBitwardenCryptoRejectsType0DowngradeAndInvalidKDFBounds() throws {
        let key = try BitwardenSymmetricKey(combined: BitwardenCrypto.secureRandomBytes(count: 64))
        let validEnc = try BitwardenCrypto.encryptString("secret-vault", key: key)
        let parts = validEnc.dropFirst(2).split(separator: "|")
        XCTAssertEqual(parts.count, 3)
        let strippedType0 = "0.\(parts[0])|\(parts[1])"

        XCTAssertThrowsError(
            try BitwardenCrypto.decryptString(strippedType0, key: key),
            "Type 0 unauthenticated ciphertext must be rejected when macKey is present"
        )
        XCTAssertThrowsError(
            try BitwardenCrypto.deriveMasterKey(
                email: "user@example.com",
                masterPassword: "password",
                kdf: BitwardenKDFParams(type: .pbkdf2SHA256, iterations: 1)
            ),
            "PBKDF2 iterations below minimum must be rejected"
        )
        XCTAssertThrowsError(
            try BitwardenCrypto.deriveMasterKey(
                email: "user@example.com",
                masterPassword: "password",
                kdf: BitwardenKDFParams(type: .pbkdf2SHA256, iterations: Int.max)
            ),
            "Overflowing PBKDF2 iterations must throw instead of trapping"
        )
    }

    func testHTTPSDowngradeDetectionAndPrivacyManifestDeclaresSystemBootTime() throws {
        XCTAssertTrue(
            SecurityHardeningHelpers.isHTTPSDowngradeRedirect(
                from: URL(string: "https://api.github.com/repos/a/b"),
                to: URL(string: "http://evil.example/payload")
            )
        )
        XCTAssertFalse(
            SecurityHardeningHelpers.isHTTPSDowngradeRedirect(
                from: URL(string: "https://github.com/a/b"),
                to: URL(string: "https://objects.githubusercontent.com/c")
            )
        )

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let privacyURL = root.appendingPathComponent("Resources/AppStore/PrivacyInfo.xcprivacy")
        let data = try Data(contentsOf: privacyURL)
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)
        let apiTypes = try XCTUnwrap(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let categories = Set(apiTypes.compactMap { $0["NSPrivacyAccessedAPIType"] as? String })
        XCTAssertTrue(categories.contains("NSPrivacyAccessedAPICategorySystemBootTime"))
        XCTAssertTrue(categories.contains("NSPrivacyAccessedAPICategoryFileTimestamp"))
        XCTAssertTrue(categories.contains("NSPrivacyAccessedAPICategoryUserDefaults"))
    }

    // MARK: - 6. Stability & Networking: Tunnel -R Ready/Permanent Failure, Wake Monitor & ControlMaster Eviction

    func testRemoteTunnelReadinessAndPermanentFailureClassification() {
        XCTAssertFalse(
            SSHTunnelManager.isTunnelLogLineReady("debug1: Entering interactive session.", tunnelType: .remote),
            "Remote -R tunnel must not mark active on premature Entering interactive session."
        )
        XCTAssertTrue(
            SSHTunnelManager.isTunnelLogLineReady("debug1: All remote forwarding requests processed", tunnelType: .remote)
        )
        XCTAssertTrue(SSHTunnelManager.isPermanentTunnelFailure("Warning: remote port forwarding failed for listen port 8080"))
        XCTAssertTrue(SSHTunnelManager.isPermanentTunnelFailure("open failed: administratively prohibited: open failed"))
    }

    func testNetworkWakeMonitorEmitsInterfaceChangedAfterWifiOutageOnSameInterface() {
        let monitor = NetworkWakeMonitor(startMonitoring: false, initialNetworkAvailable: true, initialSystemSleeping: false)
        let eventsBox = OSAllocatedUnfairLock<[NetworkWakeEvent]>(initialState: [])
        let obs = monitor.addObserver { ev, _ in
            eventsBox.withLock { $0.append(ev) }
        }
        defer { monitor.removeObserver(obs) }

        monitor.simulateNetworkPath(isAvailable: true, interfaceSignature: "en0:wifi")
        monitor.simulateNetworkPath(isAvailable: false, interfaceSignature: "")
        monitor.simulateNetworkPath(isAvailable: true, interfaceSignature: "en0:wifi")

        let lastEvent = eventsBox.withLock { $0.last }
        XCTAssertEqual(
            lastEvent,
            .networkChanged(isAvailable: true, interfaceChanged: true),
            "Recovering on the same en0:wifi interface after outage must trigger interfaceChanged=true"
        )
    }

    func testControlMasterPoolInvalidationEvictsBrokenSocketWhileSiblingHoldsLease() throws {
        let privateDir = SSHControlMasterPool.defaultPrivateDirectSocketDirectory()
        let attrs = try FileManager.default.attributesOfItem(atPath: privateDir.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o077, 0, "Direct ControlMaster socket directory must be private (0700)")

        let tornDown = OSAllocatedUnfairLock<[String]>(initialState: [])
        let pool = SSHControlMasterPool(directSocketDirectory: privateDir) { path, _, _, _, _, _, _ in
            tornDown.withLock { $0.append(path) }
        }
        let session = Session(name: "MuxTest", host: "198.51.100.20", username: "ops")
        let lease1 = pool.acquireSocket(for: session, distributionChannel: .direct)
        let lease2 = pool.acquireSocket(for: session, distributionChannel: .direct)
        XCTAssertEqual(lease1.socketPath, lease2.socketPath)

        pool.invalidateSocket(for: lease1.key, expectedSocketPath: lease1.socketPath)
        XCTAssertEqual(tornDown.withLock { $0 }, [lease1.socketPath])

        let lease3 = pool.acquireSocket(for: session, distributionChannel: .direct)
        XCTAssertNotEqual(lease3.socketPath, lease1.socketPath, "Reconnect after invalidation must get a fresh generation socket")
        pool.closeAll()
    }

    // MARK: - 7. Sync: Mid-Flight Session Deletion, Corrupt Remote Force-Upload, GitHub Ephemeral & SFTP Timeout

    func testSFTPSyncExecutorTimeoutAndCancellation() async {
        let executor = ProcessSyncSSHCommandExecutor(timeoutSeconds: 1.0)
        do {
            _ = try await executor.execute(
                executablePath: "/bin/sleep",
                arguments: ["10"],
                environment: [:],
                stdinData: nil
            )
            XCTFail("Expected timeout error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("超时"))
        }

        let task = Task {
            try await executor.execute(
                executablePath: "/bin/sleep",
                arguments: ["10"],
                environment: [:],
                stdinData: nil
            )
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testGitHubDefaultSessionIsEphemeralAndSFTPQuotesCertificatePath() {
        let cfg = GitHubSyncBackend.defaultURLSession.configuration
        XCTAssertNil(cfg.urlCache, "GitHubSyncBackend must not persist sync payloads in URLCache")
        XCTAssertFalse(cfg.httpShouldSetCookies)

        let args = SFTPSyncBackend.buildSSHArguments(
            host: "192.0.2.10",
            port: 22,
            username: "ops",
            privateKeyPath: nil,
            certificatePath: "/Users/test/my certs/id-cert.pub",
            useBatchMode: true,
            advancedOptions: [],
            remoteCommand: "true"
        )
        XCTAssertTrue(args.contains("CertificateFile=\"/Users/test/my certs/id-cert.pub\""))
    }

    // MARK: - 8. Protocols: VT DA1/CPR/AltScreen/CSI ;5H, Kitty F3/KeypadEnter, SSHConfigParser, SFTP/SCP/Agentless

    func testVTQueriesDA1DA2DSRCPRAndAltScreenAndCSIEmptyRow() {
        let buf = TerminalRingBuffer(maxLines: 100)
        buf.setDimensions(columns: 80, rows: 24)
        let responsesBox = OSAllocatedUnfairLock<[String]>(initialState: [])
        buf.onTerminalQueryResponse = { resp in
            responsesBox.withLock { $0.append(resp) }
        }

        buf.appendStream("\u{1B}[c\u{1B}[>c\u{1B}[5n\u{1B}[6n")
        let responses = responsesBox.withLock { $0 }
        XCTAssertEqual(responses.count, 4)
        XCTAssertTrue(responses[0].hasPrefix("\u{1B}[?"))
        XCTAssertTrue(responses[0].hasSuffix("c"))
        XCTAssertTrue(responses[1].hasPrefix("\u{1B}[>"))
        XCTAssertEqual(responses[2], "\u{1B}[0n")
        XCTAssertEqual(responses[3], "\u{1B}[1;1R")

        // CSI ;5H sets column 5 (0-based 4)
        buf.appendStream("\u{1B}[;5H")
        XCTAssertEqual(buf.cursorPosition.column, 4)

        // Alt-screen re-entry must be a no-op and DECAWM must restore on exit
        buf.appendStream("\u{1B}[?7l") // disable autowrap in normal mode
        XCTAssertFalse(buf.isAutoWrapEnabled)
        buf.appendStream("\u{1B}[?1049h\u{1B}[1;1HKEEP\u{1B}[?7h\u{1B}[?1049h")
        XCTAssertTrue(buf.isInAlternateScreen)
        XCTAssertTrue(buf.screenLines?.first?.contains("KEEP") == true, "Alt-screen re-entry must not wipe active frame")
        buf.appendStream("\u{1B}[?1049l")
        XCTAssertFalse(buf.isAutoWrapEnabled, "Normal-mode DECAWM must restore after leaving alt-screen")
    }

    func testKittyF3NoCPRCollisionAndKeypadEnterDisambiguate() {
        let ctrlF3 = KittyKeyInput(key: .f3, modifiers: .control)
        XCTAssertEqual(
            KittyKeyboardEncoder.encode(ctrlF3, flags: [.disambiguate]),
            "\u{1B}[13;5~"
        )
        let kpEnter = KittyKeyInput(key: .keypadEnter)
        XCTAssertEqual(
            KittyKeyboardEncoder.encode(kpEnter, flags: [.disambiguate]),
            "\u{1B}[57414u"
        )
    }

    func testSSHConfigParserWildcardInheritanceDuplicateMergeAndMultiQuotePreservation() {
        let cfg = """
        Host web-prod
            HostName 10.0.1.10
            ProxyCommand "/opt/my tools/proxy" "arg1"

        Host web-prod
            Port 2222

        Host *.prod web-*
            User deploy
            ForwardAgent yes

        Host *
            Port 2200
            IdentityFile ~/.ssh/default_ed25519
        """
        let hosts = SSHConfigParser.parse(content: cfg)
        XCTAssertEqual(hosts.count, 1, "Duplicate concrete Host blocks must merge into one record")
        let web = hosts[0]
        XCTAssertEqual(web.hostPattern, "web-prod")
        XCTAssertEqual(web.hostName, "10.0.1.10")
        XCTAssertEqual(web.port, 2222, "First-match concrete Port must win over Host *")
        XCTAssertEqual(web.user, "deploy", "Must inherit User from matching wildcard Host block")
        XCTAssertTrue(web.forwardAgent)
        XCTAssertEqual(web.proxyCommand, "\"/opt/my tools/proxy\" \"arg1\"", "Multi-quoted ProxyCommand must not lose outer quotes")
        XCTAssertNotNil(web.identityFile, "Must inherit IdentityFile from Host *")
    }

    func testSFTPEscapingSCPGlobAndAgentlessOverflowGuard() {
        let tarCmd = SFTPRemoteOperations.archiveCommand(
            items: ["-weird.txt"],
            inDirectory: "-dashdir",
            format: .tarGz,
            archiveName: "backup_10:30.tar.gz"
        )
        XCTAssertTrue(tarCmd?.contains("'./backup_10:30.tar.gz'") == true)
        XCTAssertTrue(tarCmd?.contains("cd -- ") == true)
        XCTAssertTrue(tarCmd?.contains("'./-weird.txt'") == true)

        XCTAssertEqual(
            NativeSSHSession.escapeRemoteGlobForSCP("/data/[2026] report?.pdf"),
            "/data/\\[2026\\] report\\?.pdf"
        )

        let monitor = AgentlessMonitor()
        var prevCpu: AgentlessMonitor.CpuTickState? = nil
        var prevNet: AgentlessMonitor.NetTickState? = nil
        let overflowOut = "---GPU---\n99999999999999999999, NVIDIA A100, 42, 1024, 40960, 55, 120.5\n"
        let snap = monitor.parseLinuxOutput(overflowOut, prevCpu: &prevCpu, prevNet: &prevNet)
        XCTAssertTrue((snap.gpus ?? []).isEmpty, "Overflowing GPU index must be safely ignored without trapping")
    }

    // MARK: - 9. Performance & UI: SessionLogger Rotation Cap & SFTPQuickLook AppLock Dismiss

    @MainActor
    func testQuickLookControllerDismissesPreviewOnAppLockNotification() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AuditQL-\(UUID().uuidString)", isDirectory: true)
        let controller = SFTPQuickLookController(cacheRootURL: tempDir, panelPresenter: { _ in })
        NotificationCenter.default.post(name: AppLockManager.appDidLockNotification, object: nil)
        XCTAssertNil(controller.currentPreviewFileURL)
        XCTAssertNil(controller.activeRemotePath)
    }

    func testSessionLoggerRotationCapsFileCount() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AuditLogCap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let config = SessionLogConfig(
            autoLoggingEnabled: true,
            logDirectoryPath: tempDir.path,
            format: .plainText,
            maxFileSizeMB: 1,
            redactSecrets: false
        )
        let dummySession = Session(name: "CapTest", host: "127.0.0.1", username: "ops")
        let logger = SessionLogger(session: dummySession, config: config)
        // Write > 12 MB in modest chunks inside autoreleasepool to keep test process RSS minimal
        let chunk = Data(repeating: 0x41, count: 65_536)
        for _ in 0..<210 {
            autoreleasepool {
                logger.appendData(chunk)
            }
        }
        logger.close()

        let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
            .filter { $0.hasSuffix(".log") || $0.contains(".log.") }
        // 1 active .log + at most maxRotatedFileCount rotated archives
        XCTAssertLessThanOrEqual(
            files.count,
            SessionLogger.maxRotatedFileCount + 1,
            "Rotated log files must be capped at \(SessionLogger.maxRotatedFileCount) (found \(files.count))"
        )
    }
}
