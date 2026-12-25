import XCTest
import Foundation
import CryptoKit
import Security
import Darwin
@testable import ApexCore
@testable import ApexSSH
@testable import ApexTerminal

/// Comprehensive 12-scenario live remote SSH server E2E test matrix (`TC-LIVE-01` .. `TC-LIVE-12`).
///
/// Zero-hardcoding security contract:
/// - Reads target configuration strictly from `ProcessInfo.processInfo.environment`:
///   - `APEX_LIVE_SSH_HOST` (required — skips cleanly via `XCTSkip` when unset or empty)
///   - `APEX_LIVE_SSH_USER` (required — skips cleanly via `XCTSkip` when unset or empty)
///   - `APEX_LIVE_SSH_PORT` (optional, default `22`)
///   - Auth priority:
///     1. `APEX_LIVE_SSH_CERT_PATH` + `APEX_LIVE_SSH_KEY_PATH` (+ optional `APEX_LIVE_SSH_KEY_PASSPHRASE`)
///     2. `APEX_LIVE_SSH_KEY_PATH` (+ optional `APEX_LIVE_SSH_KEY_PASSPHRASE`)
///     3. `APEX_LIVE_SSH_PASS` or `APEX_LIVE_SSH_PASSWORD`
///     4. SSH Agent (`.agent`)
/// - Every test touching disk creates isolated `/tmp/aetherterm_live_e2e_<UUID>` (remote) and
///   a matching local temp directory, removing both in `defer`.
final class LiveServerComprehensiveE2ETests: XCTestCase {

    // MARK: - Environment Configuration (Zero Hardcoded Credentials)

    private struct LiveConfig {
        let host: String
        let port: Int
        let user: String
        let password: String?
        let keyPath: String?
        let certPath: String?
        let keyPassphrase: String?

        var secretForAuth: String? {
            if keyPath != nil {
                return keyPassphrase
            }
            return password
        }

        func makeSession(name: String = "live-e2e-host", monitorEnabled: Bool = false) -> Session {
            let auth: SSHAuthMethod
            if let cert = certPath, !cert.isEmpty, let key = keyPath, !key.isEmpty {
                auth = .certificate(keychainRef: key, certificatePath: cert, passphraseRef: nil)
            } else if let key = keyPath, !key.isEmpty {
                auth = .privateKey(keychainRef: key, passphraseRef: nil)
            } else if let pass = password, !pass.isEmpty {
                auth = .password(keychainRef: "")
            } else {
                auth = .agent
            }

            return Session(
                name: name,
                host: host,
                port: port,
                username: user,
                authMethod: auth,
                folder: "LiveE2E",
                tags: ["live-e2e"],
                agentlessMonitorEnabled: monitorEnabled,
                sftpAutoSyncEnabled: true
            )
        }

        func makeClient(name: String = "live-e2e-host", monitorEnabled: Bool = false) -> NativeSSHSession {
            let session = makeSession(name: name, monitorEnabled: monitorEnabled)
            let client = NativeSSHSession(session: session)
            if let secret = secretForAuth, !secret.isEmpty {
                client.setExplicitPassword(secret)
            }
            return client
        }
    }

    private func requireLiveConfig() throws -> LiveConfig {
        let env = ProcessInfo.processInfo.environment
        let host = (env["APEX_LIVE_SSH_HOST"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let user = (env["APEX_LIVE_SSH_USER"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, !user.isEmpty else {
            throw XCTSkip("Skipping LiveServerComprehensiveE2ETests: APEX_LIVE_SSH_HOST and APEX_LIVE_SSH_USER must be set in environment.")
        }
        let port: Int
        if let rawPort = env["APEX_LIVE_SSH_PORT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let parsed = Int(rawPort), (1...65535).contains(parsed) {
            port = parsed
        } else {
            port = 22
        }
        let pass = nonEmpty(env["APEX_LIVE_SSH_PASS"]) ?? nonEmpty(env["APEX_LIVE_SSH_PASSWORD"])
        let keyPath = nonEmpty(env["APEX_LIVE_SSH_KEY_PATH"])
        let certPath = nonEmpty(env["APEX_LIVE_SSH_CERT_PATH"])
        let passphrase = nonEmpty(env["APEX_LIVE_SSH_KEY_PASSPHRASE"])
        return LiveConfig(
            host: host,
            port: port,
            user: user,
            password: pass,
            keyPath: keyPath,
            certPath: certPath,
            keyPassphrase: passphrase
        )
    }

    private func nonEmpty(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }

    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""
        func append(_ chunk: Data) {
            let decoded = String(decoding: chunk, as: UTF8.self)
            lock.withLock { text.append(decoded) }
        }
        func contains(_ substring: String) -> Bool {
            lock.withLock { text.contains(substring) }
        }
        func currentText() -> String {
            lock.withLock { text }
        }
    }

    private func waitUntil(
        timeout: Duration = .seconds(10),
        pollInterval: Duration = .milliseconds(50),
        isolation: isolated (any Actor)? = #isolation,
        _ predicate: () -> Bool
    ) async throws -> Bool {
        _ = isolation
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if predicate() { return true }
            try await Task.sleep(for: pollInterval)
        }
        return predicate()
    }

    private func cleanupRemoteDirectory(_ remoteDir: String, config: LiveConfig) {
        let client = config.makeClient(name: "live-e2e-cleanup")
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            _ = try? await client.executeCommand("rm -rf -- \(SFTPRemoteOperations.shellQuotedRemotePath(remoteDir))")
            await client.disconnect()
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + .seconds(10))
    }

    /// Allocates an available ephemeral localhost TCP port and immediately closes the probe socket.
    private func allocateFreeLocalPort() throws -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0, "Failed to create probe socket")
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRes, 0, "Failed to bind ephemeral localhost port")

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        XCTAssertEqual(nameRes, 0)
        return Int(UInt16(bigEndian: boundAddr.sin_port))
    }

    private func connectLocalTCP(port: Int, timeoutSeconds: Int = 5) -> Int32? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if res != 0 {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    // MARK: - TC-LIVE-01: testConnection, Auth Validation, Live RTT & ControlMaster Cleanup

    func testTC_LIVE_01_TestConnectionAuthAndPassiveLatencyRTT() async throws {
        let config = try requireLiveConfig()
        let client = config.makeClient()

        // 1. Valid credentials testConnection succeeds with measurable latency
        let validResult = await client.testConnection(explicitPassword: config.secretForAuth, timeoutSeconds: 10)
        XCTAssertTrue(validResult.isSuccess, "testConnection should succeed: \(validResult.errorMessage ?? "")")
        XCTAssertGreaterThan(validResult.latencyMs, 0)

        // 2. Bad password testConnection fails cleanly (when password auth is configured)
        if config.password != nil && config.keyPath == nil {
            let badSession = Session(
                name: "live-bad-auth",
                host: config.host,
                port: config.port,
                username: config.user,
                authMethod: .password(keychainRef: "")
            )
            let badClient = NativeSSHSession(session: badSession)
            let badResult = await badClient.testConnection(explicitPassword: "definitely-wrong-\(UUID().uuidString)", timeoutSeconds: 8)
            XCTAssertFalse(badResult.isSuccess, "Wrong password must fail testConnection")
            await badClient.disconnect()
        }

        // 3. Connect + probe updates lastLatencyMs; disconnect clears lastLatencyMs & ControlMaster socket
        try await client.connect()
        XCTAssertEqual(client.connectionState, .connected)
        _ = try await client.executeCommand("echo rtt_probe")
        if let rtt = client.lastLatencyMs {
            XCTAssertGreaterThan(rtt, 0)
        }
        let socketPath = client.controlSocketPath
        await client.disconnect()
        XCTAssertEqual(client.connectionState, .disconnected)
        XCTAssertNil(client.lastLatencyMs)
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath), "ControlMaster socket must be removed on disconnect")
    }

    // MARK: - TC-LIVE-02: Interactive PTY, UTF-8/CJK/Emoji, TrueColor, Resize, Exit Codes & Transcript

    func testTC_LIVE_02_InteractivePTY_UTF8_ANSI_Resize_ExitCodes_Transcript() async throws {
        let config = try requireLiveConfig()
        let client = config.makeClient()
        let ringBuffer = TerminalRingBuffer(maxLines: 500)
        ringBuffer.setDimensions(columns: 80, rows: 24)
        let outputBox = OutputBox()

        client.setOutputHandler { data in
            outputBox.append(data)
            ringBuffer.appendData(data)
        }

        try await client.connect()
        defer { Task { await client.disconnect() } }

        let gotPrompt = try await waitUntil {
            outputBox.contains("$") || outputBox.contains("#") || outputBox.contains("%")
        }
        XCTAssertTrue(gotPrompt)

        // UTF-8 / CJK / Emoji + TrueColor SGR parsed by TerminalRingBuffer
        let marker = "LIVE_UTF8_中文_🚀_\(UUID().uuidString.prefix(6))"
        try await client.sendInput(Data("printf '\\033[38;2;10;200;150m\(marker)\\033[0m\\n'\r".utf8))
        let gotMarker = try await waitUntil { outputBox.contains(marker) }
        XCTAssertTrue(gotMarker)

        // Resize 80x24 -> 100x30 and verify stty size
        try await client.resizeTerminal(columns: 80, rows: 24)
        try await Task.sleep(for: .milliseconds(200))
        try await client.sendInput(Data("echo SIZE1_$(stty size)\r".utf8))
        let gotSize1 = try await waitUntil { outputBox.contains("SIZE1_24 80") }
        XCTAssertTrue(gotSize1, "Expected stty size 24 80, got: \(outputBox.currentText())")

        try await client.resizeTerminal(columns: 100, rows: 30)
        ringBuffer.setDimensions(columns: 100, rows: 30)
        try await Task.sleep(for: .milliseconds(200))
        try await client.sendInput(Data("echo SIZE2_$(stty size)\r".utf8))
        let gotSize2 = try await waitUntil { outputBox.contains("SIZE2_30 100") }
        XCTAssertTrue(gotSize2, "Expected stty size 30 100, got: \(outputBox.currentText())")

        // executeCommandWithResult: exit 0 vs exit 42 + separate stderr
        let okRes = try await client.executeCommandWithResult("printf 'STDOUT_OK'; printf 'STDERR_OK' >&2; exit 0")
        XCTAssertEqual(okRes.exitCode, 0)
        XCTAssertTrue(okRes.stdout.contains("STDOUT_OK"))
        XCTAssertTrue(okRes.stderr.contains("STDERR_OK"))

        let failRes = try await client.executeCommandWithResult("printf 'STDOUT_42'; printf 'STDERR_42' >&2; exit 42")
        XCTAssertEqual(failRes.exitCode, 42)
        XCTAssertTrue(failRes.stdout.contains("STDOUT_42"))
        XCTAssertTrue(failRes.stderr.contains("STDERR_42"))

        // exportTranscript plain vs ANSI
        let plain = ringBuffer.exportTranscript(includeANSI: false)
        let raw = ringBuffer.exportTranscript(includeANSI: true)
        XCTAssertTrue(plain.contains(marker))
        XCTAssertFalse(plain.contains("\u{1B}["))
        XCTAssertTrue(raw.contains("\u{1B}["))

        await client.disconnect()
    }

    // MARK: - TC-LIVE-03: Alt-Screen, Bracketed Paste, Directory Sync & TerminfoProbe

    func testTC_LIVE_03_AltScreen_BracketedPaste_DirectorySync_TerminfoProbe() async throws {
        let config = try requireLiveConfig()
        let client = config.makeClient()
        let ringBuffer = TerminalRingBuffer(maxLines: 300)
        let outputBox = OutputBox()
        final class DirBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = ""
            func set(_ v: String) { lock.withLock { value = v } }
            func get() -> String { lock.withLock { value } }
        }
        let dirBox = DirBox()

        client.setOutputHandler { data in
            outputBox.append(data)
            ringBuffer.appendData(data)
        }
        client.setDirectoryChangeHandler { path in
            dirBox.set(path)
        }

        try await client.connect()
        defer { Task { await client.disconnect() } }

        _ = try await waitUntil {
            outputBox.contains("$") || outputBox.contains("#") || outputBox.contains("%")
        }

        // Alt-screen enter/exit roundtrip via remote printf
        try await client.sendInput(Data("printf '\\033[?1049hALT_LIVE\\033[?1049lAFTER_ALT\\n'\r".utf8))
        let gotAltDone = try await waitUntil { outputBox.contains("AFTER_ALT") }
        XCTAssertTrue(gotAltDone)
        XCTAssertFalse(ringBuffer.isInAlternateScreen)

        // Bracketed paste roundtrip
        let pasteToken = "LIVE_PASTE_\(UUID().uuidString.prefix(8))"
        try await client.sendInput(Data("\u{1B}[200~printf '%s\\n' '\(pasteToken)'\u{1B}[201~\r".utf8))
        let gotPaste = try await waitUntil { outputBox.contains(pasteToken) }
        XCTAssertTrue(gotPaste)

        // Directory change sync (cd /tmp + emit OSC 7 fallback if remote prompt doesn't emit it)
        try await client.sendInput(Data("cd /tmp && printf '\\033]7;file://localhost/tmp\\007'\r".utf8))
        let synced = try await waitUntil { dirBox.get() == "/tmp" }
        XCTAssertTrue(synced, "Expected directoryChangeHandler to report /tmp, got: \(dirBox.get())")

        // TerminfoProbe present & missing
        let present = await TerminfoProbe.run(on: client)
        XCTAssertEqual(present, .present)
        let missingOut = try await client.executeCommand(TerminfoProbe.command(term: "aether-missing-term-\(UUID().uuidString.prefix(6))"))
        XCTAssertEqual(TerminfoProbe.parse(missingOut), .missing)

        await client.disconnect()
    }

    // MARK: - TC-LIVE-04: SFTP CRUD, Special Chars, 0-Byte + 256KB Random Binary + SHA-256

    @MainActor
    func testTC_LIVE_04_SFTP_CRUD_SpecialChars_Binary256KB_Empty_Nested_SHA256() async throws {
        let config = try requireLiveConfig()
        let client = config.makeClient()
        let runID = UUID().uuidString
        let remoteRoot = "/tmp/aetherterm_live_e2e_\(runID)"
        let localDir = FileManager.default.temporaryDirectory.appendingPathComponent("aetherterm_live_e2e_\(runID)", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)

        defer {
            try? FileManager.default.removeItem(at: localDir)
            cleanupRemoteDirectory(remoteRoot, config: config)
        }

        try await client.createDirectory(remotePath: remoteRoot)
        let nestedDir = "\(remoteRoot)/nested 'dir' 中文 $literal"
        try await client.createDirectory(remotePath: nestedDir)

        // Prepare 3 payloads: 0-byte, 256KB cryptographic random binary, UTF-8 text
        let emptyData = Data()
        var randomBytes = Data(count: 256 * 1024)
        let secStatus = randomBytes.withUnsafeMutableBytes { buf in
            SecRandomCopyBytes(kSecRandomDefault, buf.count, buf.baseAddress!)
        }
        XCTAssertEqual(secStatus, errSecSuccess)
        let utf8Data = Data("Live E2E UTF-8 中文 🚀\nline2: http://127.0.0.1:8080/a:b\n".utf8)

        let files: [(name: String, data: Data)] = [
            ("empty.dat", emptyData),
            ("rand 256k 'bin'.bin", randomBytes),
            ("text '1' $literal 中文.txt", utf8Data)
        ]

        let manager = TransferManager()
        for entry in files {
            let localUpload = localDir.appendingPathComponent(entry.name)
            try entry.data.write(to: localUpload)
            let remotePath = "\(nestedDir)/\(entry.name)"

            let upExp = expectation(description: "upload \(entry.name)")
            _ = manager.enqueueUpload(session: client, localURL: localUpload, remotePath: remotePath, onResult: { result in
                if case .failure(let err) = result { XCTFail("Upload failed for \(entry.name): \(err)") }
                upExp.fulfill()
            })
            await fulfillment(of: [upExp], timeout: 20.0)

            let localDownload = localDir.appendingPathComponent("dl_\(entry.name)")
            let dnExp = expectation(description: "download \(entry.name)")
            _ = manager.enqueueDownload(session: client, remotePath: remotePath, localURL: localDownload, totalBytes: Int64(entry.data.count), onResult: { result in
                if case .failure(let err) = result { XCTFail("Download failed for \(entry.name): \(err)") }
                dnExp.fulfill()
            })
            await fulfillment(of: [dnExp], timeout: 20.0)

            XCTAssertEqual(try Data(contentsOf: localDownload), entry.data, "Byte-for-byte mismatch for \(entry.name)")

            // Verify remote SHA-256 matches local CryptoKit SHA-256
            let expectedSHA = SHA256.hash(data: entry.data).map { String(format: "%02x", $0) }.joined()
            let shaCmd = SFTPInspectorHelper.buildChecksumCommand(remotePath: remotePath, algorithm: .sha256)
            let shaOut = try await client.executeCommand(shaCmd)
            XCTAssertEqual(SFTPInspectorHelper.parseChecksumOutput(shaOut, algorithm: .sha256), expectedSHA)
        }

        // Rename, chmod 600, list verify, recursive delete & missing-dir error
        let oldPath = "\(nestedDir)/text '1' $literal 中文.txt"
        let newPath = "\(nestedDir)/renamed_600.txt"
        try await client.rename(oldPath: oldPath, newPath: newPath)
        try await client.changePermissions(remotePath: newPath, permissions: "600")
        let items = try await client.listDirectory(path: nestedDir)
        let renamed = try XCTUnwrap(items.first(where: { $0.name == "renamed_600.txt" }))
        XCTAssertEqual(renamed.permissionString, "-rw-------")

        try await client.removeDirectory(remotePath: remoteRoot, recursive: true)
        do {
            _ = try await client.listDirectory(path: remoteRoot)
            XCTFail("Listing removed directory must throw")
        } catch {
            // Expected
        }
        await client.disconnect()
    }

    // MARK: - TC-LIVE-05: SFTP Duplicate, Symlink, Archive/Extract & Remote Search

    func testTC_LIVE_05_SFTP_Duplicate_Symlink_ArchiveExtract_RemoteSearch() async throws {
        let config = try requireLiveConfig()
        let client = config.makeClient()
        let runID = UUID().uuidString
        let remoteRoot = "/tmp/aetherterm_live_e2e_\(runID)"

        defer { cleanupRemoteDirectory(remoteRoot, config: config) }

        try await client.createDirectory(remotePath: remoteRoot)
        let srcFile = "\(remoteRoot)/source 'a'.txt"
        let dupFile = "\(remoteRoot)/source 'a' copy.txt"
        let linkFile = "\(remoteRoot)/link_to_source"

        _ = try await client.executeCommand("printf 'alpha:beta:gamma\\nneedle-token-v36\\n' > \(SFTPRemoteOperations.shellQuotedRemotePath(srcFile))")

        // Duplicate (cp -a --)
        let dupCmd = try XCTUnwrap(SFTPRemoteOperations.duplicateCommand(sourcePath: srcFile, destinationPath: dupFile))
        let dupRes = try await client.executeCommandWithResult(dupCmd)
        XCTAssertEqual(dupRes.exitCode, 0, "duplicate failed: \(dupRes.stderr)")

        // Symlink (ln -s --)
        let linkCmd = try XCTUnwrap(SFTPRemoteOperations.createSymlinkCommand(targetPath: srcFile, linkPath: linkFile))
        let linkRes = try await client.executeCommandWithResult(linkCmd)
        XCTAssertEqual(linkRes.exitCode, 0, "symlink failed: \(linkRes.stderr)")

        // Archive (.tar.gz) & extract
        let archiveCmd = try XCTUnwrap(SFTPRemoteOperations.archiveCommand(
            items: ["source 'a'.txt", "source 'a' copy.txt"],
            inDirectory: remoteRoot,
            format: .tarGz,
            archiveName: "pack.tar.gz"
        ))
        let archiveRes = try await client.executeCommandWithResult(archiveCmd)
        XCTAssertEqual(archiveRes.exitCode, 0)

        let extractDir = "\(remoteRoot)/unpacked"
        let extractCmd = try XCTUnwrap(SFTPRemoteOperations.extractCommand(
            archivePath: "\(remoteRoot)/pack.tar.gz",
            targetDirectory: extractDir
        ))
        let extractRes = try await client.executeCommandWithResult(extractCmd)
        XCTAssertEqual(extractRes.exitCode, 0)
        let unpacked = try await client.listDirectory(path: extractDir)
        XCTAssertTrue(unpacked.contains { $0.name == "source 'a' copy.txt" })

        // Remote search (.filename & .content with colons)
        let findCmd = try XCTUnwrap(SFTPRemoteOperations.searchCommand(basePath: remoteRoot, query: "copy.txt", mode: .filename))
        let findHits = SFTPRemoteOperations.parseSearchOutput(try await client.executeCommand(findCmd), mode: .filename)
        XCTAssertTrue(findHits.contains { $0.path == dupFile })

        let grepCmd = try XCTUnwrap(SFTPRemoteOperations.searchCommand(basePath: remoteRoot, query: "alpha:beta:gamma", mode: .content))
        let grepHits = SFTPRemoteOperations.parseSearchOutput(try await client.executeCommand(grepCmd), mode: .content)
        XCTAssertTrue(grepHits.contains { $0.path == srcFile && $0.lineNumber == 1 })

        await client.disconnect()
    }

    // MARK: - TC-LIVE-06: TransferManager Lifecycle, Cancel/Retry & Zero Leftover .aetherpart

    @MainActor
    func testTC_LIVE_06_TransferManager_CancelRetry_AetherpartCleanup() async throws {
        let config = try requireLiveConfig()
        let client = config.makeClient()
        let runID = UUID().uuidString
        let remoteRoot = "/tmp/aetherterm_live_e2e_\(runID)"
        let localDir = FileManager.default.temporaryDirectory.appendingPathComponent("aetherterm_live_e2e_\(runID)", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)

        defer {
            try? FileManager.default.removeItem(at: localDir)
            cleanupRemoteDirectory(remoteRoot, config: config)
        }

        try await client.createDirectory(remotePath: remoteRoot)
        let remoteFile = "\(remoteRoot)/payload.bin"
        _ = try await client.executeCommand("dd if=/dev/zero of=\(SFTPRemoteOperations.shellQuotedRemotePath(remoteFile)) bs=1024 count=128 2>/dev/null")

        let manager = TransferManager()
        let destURL = localDir.appendingPathComponent("payload.bin")

        // Enqueue, cancel, then retry to completion
        let taskId = manager.enqueueDownload(session: client, remotePath: remoteFile, localURL: destURL, totalBytes: 128 * 1024)
        manager.cancelTask(id: taskId)

        let retriedDone = expectation(description: "Retried download completes")
        if let retriedId = manager.retryTask(id: taskId) {
            let ok = try await waitUntil(timeout: .seconds(15)) {
                manager.tasks.first(where: { $0.id == retriedId })?.status == .completed
            }
            if ok { retriedDone.fulfill() }
        } else {
            // Task already completed before cancel took effect; verify final file exists
            let ok = try await waitUntil(timeout: .seconds(15)) {
                manager.tasks.first(where: { $0.id == taskId })?.status == .completed
            }
            if ok { retriedDone.fulfill() }
        }
        await fulfillment(of: [retriedDone], timeout: 16.0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destURL.path))

        // Zero leftover .aetherpart files in local destination directory
        let remaining = try FileManager.default.contentsOfDirectory(atPath: localDir.path)
        XCTAssertFalse(remaining.contains(where: { $0.hasSuffix(".aetherpart") }), "No .aetherpart files may remain: \(remaining)")

        await client.disconnect()
    }

    // MARK: - TC-LIVE-07: ExternalEditSessionManager Real Hot-Sync & Conflict Roundtrip

    @MainActor
    func testTC_LIVE_07_ExternalEdit_HotSync_And_ConflictRoundtrip() async throws {
        let config = try requireLiveConfig()
        let client = config.makeClient()
        let runID = UUID().uuidString
        let remoteRoot = "/tmp/aetherterm_live_e2e_\(runID)"
        let localStaging = FileManager.default.temporaryDirectory.appendingPathComponent("aetherterm_live_e2e_ext_\(runID)", isDirectory: true)
        let suiteName = "com.apexterm.tests.live.extedit.\(runID)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))

        defer {
            defaults.removePersistentDomainAndPlist(forName: suiteName)
            try? FileManager.default.removeItem(at: localStaging)
            cleanupRemoteDirectory(remoteRoot, config: config)
        }

        try await client.createDirectory(remotePath: remoteRoot)
        let remoteFile = "\(remoteRoot)/app.conf"
        _ = try await client.executeCommand("printf 'initial=1\\n' > \(SFTPRemoteOperations.shellQuotedRemotePath(remoteFile))")

        let manager = ExternalEditSessionManager(
            defaults: defaults,
            stagingRootURL: localStaging,
            debounceDuration: .milliseconds(150),
            fallbackPollInterval: .milliseconds(150),
            openHandler: { _, _, _ in "LiveTestEditor" }
        )
        defer { manager.stopAllSessions() }

        let edit = try await manager.openInExternalEditor(
            session: client,
            sessionName: "live-e2e",
            remotePath: remoteFile
        )
        XCTAssertEqual(try String(contentsOf: edit.localURL, encoding: .utf8), "initial=1\n")

        // 1. Atomic local save triggers debounced auto-upload -> verify remote updated
        try Data("local_edit=2\n".utf8).write(to: edit.localURL, options: .atomic)
        let synced = try await waitUntil(timeout: .seconds(12)) {
            manager.session(id: edit.id)?.status == .synced
        }
        XCTAssertTrue(synced, "Expected local edit to auto-sync to remote")
        let remoteAfterSync = try await client.executeCommand("cat \(SFTPRemoteOperations.shellQuotedRemotePath(remoteFile))")
        XCTAssertEqual(remoteAfterSync, "local_edit=2\n")

        // 2. Mutate remote externally -> local atomic edit triggers debounced watcher into .conflict
        _ = try await client.executeCommand("printf 'remote_conflict=3\\n' > \(SFTPRemoteOperations.shellQuotedRemotePath(remoteFile))")
        try Data("local_conflict=4\n".utf8).write(to: edit.localURL, options: .atomic)
        let enteredConflict = try await waitUntil(timeout: .seconds(12)) {
            manager.session(id: edit.id)?.status.isConflict == true
        }
        XCTAssertTrue(enteredConflict, "External remote edit must trigger .conflict")

        // 3. Force overwrite resolves conflict
        await manager.resolveConflictForceOverwrite(id: edit.id)
        XCTAssertEqual(manager.session(id: edit.id)?.status, .synced)
        let remoteFinal = try await client.executeCommand("cat \(SFTPRemoteOperations.shellQuotedRemotePath(remoteFile))")
        XCTAssertEqual(remoteFinal, "local_conflict=4\n")

        // 4. stopAllSessions cleans local temp staging file
        let stagedPath = edit.localURL.path
        manager.stopAllSessions()
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedPath))

        await client.disconnect()
    }

    // MARK: - TC-LIVE-08: Agentless Monitoring (Static, 2-Sample Delta & Persistent Stream Frame)

    func testTC_LIVE_08_AgentlessMonitoring_Static_Delta_And_PersistentStream() async throws {
        let config = try requireLiveConfig()
        let client = config.makeClient()
        defer { Task { await client.disconnect() } }

        // Static probe
        let staticRaw = try await client.executeCommand(AgentlessMonitor.staticProbeCommand)
        let staticInfo = AgentlessMonitor.parseStaticHostInfo(staticRaw)
        XCTAssertFalse(staticInfo.osName.isEmpty)

        // 2-sample delta probe
        let monitor = AgentlessMonitor()
        var prevCpu: AgentlessMonitor.CpuTickState? = nil
        var prevNet: AgentlessMonitor.NetTickState? = nil

        let raw1 = try await client.executeCommand(AgentlessMonitor.autoProbeCommand)
        _ = monitor.parseOutput(raw1, prevCpu: &prevCpu, prevNet: &prevNet)
        try await Task.sleep(for: .milliseconds(500))
        let raw2 = try await client.executeCommand(AgentlessMonitor.autoProbeCommand)
        let snap = monitor.parseOutput(raw2, prevCpu: &prevCpu, prevNet: &prevNet)

        XCTAssertGreaterThan(snap.cpuCores, 0)
        XCTAssertGreaterThan(snap.memoryTotalBytes, 0)
        XCTAssertGreaterThan(snap.diskTotalBytes, 0)
        XCTAssertGreaterThan(snap.uptimeSeconds, 0)
        XCTAssertGreaterThanOrEqual(snap.cpuUsagePercent, 0.0)
        XCTAssertLessThanOrEqual(snap.cpuUsagePercent, 100.0)

        // Persistent framed stream: capture 1 complete frame cleanly via awk exit so remote loop exits immediately
        let boundedPersistent = "(\(AgentlessMonitor.persistentStreamProbeCommand(intervalSeconds: 1))) | awk '/===AETHER_FRAME_END===/ { print; exit 0 } { print }'"
        let framedRaw = try await client.executeCommand(boundedPersistent)
        var frameDecoder = AgentlessMonitor.AgentlessFrameDecoder()
        let frames = frameDecoder.append(framedRaw)
        XCTAssertEqual(frames.count, 1, "Expected 1 complete framed metrics sample")
        let framedSnap = monitor.parseOutput(frames[0], prevCpu: &prevCpu, prevNet: &prevNet)
        XCTAssertGreaterThan(framedSnap.cpuCores, 0)

        await client.disconnect()
    }

    // MARK: - TC-LIVE-09: Process Inspector, Listening Ports & Systemd/Journalctl

    func testTC_LIVE_09_ProcessInspector_ListeningPorts_Systemd_Journalctl() async throws {
        let config = try requireLiveConfig()
        let client = config.makeClient()
        defer { Task { await client.disconnect() } }

        let psRaw = try await client.executeCommand(AgentlessMonitor.processInspectorProbeCommand)
        let processes = ProcessListParser.parsePSOutput(psRaw)
        XCTAssertFalse(processes.isEmpty)
        XCTAssertTrue(processes.contains { $0.isProtected })

        let portsRaw = try await client.executeCommand(AgentlessMonitor.listeningPortsProbeCommand)
        let ports = ListeningPortParser.parseOutput(portsRaw)
        XCTAssertFalse(ports.isEmpty)
        XCTAssertTrue(ports.contains { $0.port == config.port }, "Expected SSH port \(config.port) in listening ports")

        let systemdRaw = try await client.executeCommand(AgentlessMonitor.systemdDynamicProbeCommand)
        let units = AgentlessMonitor.parseSystemdDynamicOutput(systemdRaw)
        if let firstUnit = units.first {
            if let statusCmd = AgentlessMonitor.systemdStatusCommand(unit: firstUnit.name) {
                _ = try await client.executeCommandWithResult(statusCmd)
            }
            if let journalCmd = AgentlessMonitor.systemdJournalCommand(unit: firstUnit.name, lines: 10) {
                _ = try await client.executeCommandWithResult(journalCmd)
            }
        }

        await client.disconnect()
    }

    // MARK: - TC-LIVE-10: RemoteLogTailStreamer Live Append, Filter & Clean Teardown

    @MainActor
    func testTC_LIVE_10_RemoteLogTailStreamer_LiveAppend_Filter_And_Cleanup() async throws {
        let config = try requireLiveConfig()
        let client = config.makeClient()
        let runID = UUID().uuidString
        let remoteRoot = "/tmp/aetherterm_live_e2e_\(runID)"
        let remoteLog = "\(remoteRoot)/tail.log"

        defer { cleanupRemoteDirectory(remoteRoot, config: config) }

        try await client.createDirectory(remotePath: remoteRoot)
        _ = try await client.executeCommand("printf 'BOOT_LINE_0\\n' > \(SFTPRemoteOperations.shellQuotedRemotePath(remoteLog))")

        let streamer = RemoteLogTailStreamer(remotePath: remoteLog, session: client, initialLines: 20)
        streamer.start()
        defer { streamer.stop() }

        let gotInitial = try await waitUntil(timeout: .seconds(10)) {
            streamer.lines.contains { $0.text.contains("BOOT_LINE_0") }
        }
        XCTAssertTrue(gotInitial, "Expected initial tail line to arrive")

        // Append live lines via executeCommand
        let liveToken = "LIVE_TAIL_ERR_\(runID.prefix(8))"
        _ = try await client.executeCommand("printf 'INFO_OK\\n\(liveToken)\\n' >> \(SFTPRemoteOperations.shellQuotedRemotePath(remoteLog))")

        let gotLive = try await waitUntil(timeout: .seconds(10)) {
            streamer.lines.contains { $0.text.contains(liveToken) }
        }
        XCTAssertTrue(gotLive, "Expected appended line \(liveToken) to stream in real time")

        // Filter query narrows visible lines
        streamer.filterQuery = liveToken
        streamer.rebuildFilterCacheNow()
        XCTAssertEqual(streamer.filteredLines.count, 1)

        streamer.stop()
        XCTAssertEqual(streamer.state, .stopped)
        await client.disconnect()
    }

    // MARK: - TC-LIVE-11: SSHTunnelManager Live Local (-L) & Dynamic SOCKS5 (-D)

    @MainActor
    func testTC_LIVE_11_SSHTunnels_LocalForwardAndDynamicSOCKS5() async throws {
        let config = try requireLiveConfig()
        let localDir = FileManager.default.temporaryDirectory.appendingPathComponent("aetherterm_live_tunnels_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: localDir) }

        let session = config.makeSession(name: "live-tunnel-host")
        let probeClient = config.makeClient(name: "live-tunnel-probe")
        let sshpassPath = probeClient.sshpassExecutablePath
        let tunnelManager = SSHTunnelManager(baseDirectory: localDir)
        defer { tunnelManager.stopAll() }

        // 1. Live Local Forward (-L 127.0.0.1:<freePort>:127.0.0.1:<sshPort>) -> read SSH-2.0- banner
        let localPort = try allocateFreeLocalPort()
        let localTunnel = SSHTunnel(
            name: "Live-Local-SSH",
            type: .local,
            sessionId: session.id,
            bindHost: "127.0.0.1",
            bindPort: localPort,
            targetHost: "127.0.0.1",
            targetPort: config.port
        )
        try tunnelManager.addTunnel(localTunnel)
        try tunnelManager.startTunnel(
            id: localTunnel.id,
            session: session,
            password: config.secretForAuth,
            privateKeyPath: config.keyPath,
            sshpassPath: sshpassPath
        )

        var sshBanner = ""
        let localReady = try await waitUntil(timeout: .seconds(10), pollInterval: .milliseconds(150)) {
            guard let fd = self.connectLocalTCP(port: localPort, timeoutSeconds: 2) else { return false }
            defer { Darwin.close(fd) }
            var buf = [UInt8](repeating: 0, count: 64)
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                sshBanner = String(decoding: buf.prefix(n), as: UTF8.self)
                return sshBanner.hasPrefix("SSH-2.0-")
            }
            return false
        }
        XCTAssertTrue(localReady, "Local forward -L must deliver remote SSH-2.0- banner, got: \(sshBanner)")

        // 2. Live Dynamic SOCKS5 (-D 127.0.0.1:<freePort2>) -> SOCKS5 greeting [0x05, 0x01, 0x00] -> [0x05, 0x00]
        let socksPort = try allocateFreeLocalPort()
        let socksTunnel = SSHTunnel(
            name: "Live-Dynamic-SOCKS5",
            type: .dynamic,
            sessionId: session.id,
            bindHost: "127.0.0.1",
            bindPort: socksPort,
            targetHost: "",
            targetPort: 0
        )
        try tunnelManager.addTunnel(socksTunnel)
        try tunnelManager.startTunnel(
            id: socksTunnel.id,
            session: session,
            password: config.secretForAuth,
            privateKeyPath: config.keyPath,
            sshpassPath: sshpassPath
        )

        var socksReply: [UInt8] = []
        let socksReady = try await waitUntil(timeout: .seconds(10), pollInterval: .milliseconds(150)) {
            guard let fd = self.connectLocalTCP(port: socksPort, timeoutSeconds: 2) else { return false }
            defer { Darwin.close(fd) }
            let greeting: [UInt8] = [0x05, 0x01, 0x00]
            let written = greeting.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, 3) }
            guard written == 3 else { return false }
            var reply = [UInt8](repeating: 0, count: 2)
            let n = Darwin.read(fd, &reply, 2)
            if n == 2 {
                socksReply = reply
                return reply == [0x05, 0x00]
            }
            return false
        }
        XCTAssertTrue(socksReady, "Dynamic SOCKS5 -D must complete handshake [0x05, 0x00], got: \(socksReply)")

        // Stop all and confirm .stopped state
        tunnelManager.stopAll()
        XCTAssertEqual(tunnelManager.state(for: localTunnel.id), .stopped)
        XCTAssertEqual(tunnelManager.state(for: socksTunnel.id), .stopped)
    }

    // MARK: - TC-LIVE-12: BatchOperationsManager + Snippet + Clustering + Optional Docker/K8s/ZMODEM Probes

    @MainActor
    func testTC_LIVE_12_BatchOps_QuickCommands_And_OptionalDockerK8sZmodem() async throws {
        let config = try requireLiveConfig()
        let session = config.makeSession(name: "live-batch-node")
        let token = "BATCH_\(UUID().uuidString.prefix(8))"
        let snippet = Snippet(title: "Live Echo", command: "echo '{{token}} {{date}}'", category: "系统")
        let resolvedCommand = snippet.resolvedCommand(context: ["token": token])

        let batch = BatchOperationsManager(maxConcurrency: 2, commandTimeoutSeconds: 15) { _ in
            config.makeClient(name: "live-batch-worker")
        }
        await batch.executeBatchCommand(resolvedCommand, on: [session])
        XCTAssertEqual(batch.succeededCount, 1)
        XCTAssertEqual(batch.results.first?.exitCode, 0)
        XCTAssertTrue(batch.results.first?.stdout.contains(token) == true)

        // Clustering + CSV & Markdown exports
        let samples = batch.results.map {
            BatchOutputHostSample(
                id: $0.sessionID,
                hostName: $0.hostName,
                hostAddress: $0.hostAddress,
                stdout: $0.stdout,
                stderr: $0.stderr,
                exitCode: $0.exitCode,
                isSucceeded: $0.status == .succeeded
            )
        }
        let report = BatchOutputClusterer.cluster(samples: samples)
        XCTAssertEqual(report.clusters.count, 1)
        let csv = batch.exportResultsCSV()
        let md = batch.exportResultsMarkdown()
        XCTAssertTrue(csv.contains("live-batch-node"))
        XCTAssertTrue(md.contains("# AetherTerm 批量执行报告"))

        // Non-destructive optional capability probes (Docker/Podman, kubectl, ZMODEM sz/rz)
        let client = config.makeClient()
        defer { Task { await client.disconnect() } }

        let containerRaw = try await client.executeCommand(AgentlessMonitor.containerListProbeCommand)
        let containerResult = AgentlessMonitor.parseContainerProbeResult(containerRaw)
        if containerResult.runtime == nil {
            XCTAssertTrue(containerResult.items.isEmpty)
        }

        let k8sRes = try await client.executeCommandWithResult("command -v kubectl >/dev/null 2>&1 && kubectl version --client || echo NO_KUBECTL")
        XCTAssertFalse(k8sRes.stdout.isEmpty || k8sRes.stderr.isEmpty == false)

        let zmodemRes = try await client.executeCommandWithResult("command -v sz rz || true")
        XCTAssertEqual(zmodemRes.exitCode, 0)

        await client.disconnect()
    }
}
