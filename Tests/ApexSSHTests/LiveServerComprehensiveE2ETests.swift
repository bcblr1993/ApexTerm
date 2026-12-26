import XCTest
import Foundation
import CryptoKit
import Security
import Darwin
@testable import ApexCore
@testable import ApexSSH
@testable import ApexTerminal
@testable import ApexUI

/// Comprehensive 16-scenario live remote SSH server E2E test matrix (`TC-LIVE-01` .. `TC-LIVE-16`).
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

    // MARK: - TC-LIVE-13: Custom SFTP Multi-Source Cloud Sync Real Server Push / Pull / Merge Roundtrip

    private final class LiveE2EInMemoryUserDefaults: UserDefaults, @unchecked Sendable {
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
    }

    @MainActor
    func testTC_LIVE_13_CustomSFTPCloudSync_RealServerPushPullMergeRoundtrip() async throws {
        let config = try requireLiveConfig()
        let runID = UUID().uuidString
        let remoteDir = "/tmp/aetherterm_live_e2e_\(runID)"
        let remoteVaultPath = "\(remoteDir)/cloud_vault.json"
        let localRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("aetherterm_live_sftp_sync_\(runID)", isDirectory: true)
        try FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)

        defer {
            cleanupRemoteDirectory(remoteDir, config: config)
            try? FileManager.default.removeItem(at: localRoot)
        }

        let probeClient = config.makeClient(name: "live-sftp-sync-probe")
        defer { Task { await probeClient.disconnect() } }

        let credentialStore = InMemorySyncCredentialStore()
        let sftpConfig: SFTPSyncConfig
        let sessionResolver: @Sendable (UUID) -> Session?

        if let certPath = config.certPath, !certPath.isEmpty,
           let keyPath = config.keyPath, !keyPath.isEmpty {
            let passRef: String?
            if let pass = config.keyPassphrase, !pass.isEmpty {
                passRef = "live.sync.cert.passphrase.\(runID)"
                try credentialStore.saveSecret(pass, forKey: passRef!)
            } else {
                passRef = nil
            }
            let liveSession = Session(
                name: "live-sync-cert",
                host: config.host,
                port: config.port,
                username: config.user,
                authMethod: .certificate(keychainRef: keyPath, certificatePath: certPath, passphraseRef: passRef)
            )
            sftpConfig = SFTPSyncConfig(sessionId: liveSession.id, remotePath: remoteVaultPath)
            sessionResolver = { id in id == liveSession.id ? liveSession : nil }
        } else if let keyPath = config.keyPath, !keyPath.isEmpty {
            let passRef = "live.sync.key.passphrase.\(runID)"
            if let pass = config.keyPassphrase, !pass.isEmpty {
                try credentialStore.saveSecret(pass, forKey: passRef)
            }
            sftpConfig = SFTPSyncConfig(
                sessionId: nil,
                host: config.host,
                port: config.port,
                username: config.user,
                authMode: .privateKey,
                privateKeyPath: keyPath,
                remotePath: remoteVaultPath,
                keychainPassphraseRef: passRef
            )
            sessionResolver = { _ in nil }
        } else if let password = config.password, !password.isEmpty {
            let pwRef = "live.sync.password.\(runID)"
            try credentialStore.saveSecret(password, forKey: pwRef)
            sftpConfig = SFTPSyncConfig(
                sessionId: nil,
                host: config.host,
                port: config.port,
                username: config.user,
                authMode: .password,
                remotePath: remoteVaultPath,
                keychainPasswordRef: pwRef
            )
            sessionResolver = { _ in nil }
        } else {
            sftpConfig = SFTPSyncConfig(
                sessionId: nil,
                host: config.host,
                port: config.port,
                username: config.user,
                authMode: .agent,
                remotePath: remoteVaultPath
            )
            sessionResolver = { _ in nil }
        }

        let sshpassPath = probeClient.sshpassExecutablePath
        let backendA = SFTPSyncBackend(
            config: sftpConfig,
            sessionResolver: sessionResolver,
            credentialStore: credentialStore,
            sshpassPathOverride: sshpassPath
        )
        let backendB = SFTPSyncBackend(
            config: sftpConfig,
            sessionResolver: sessionResolver,
            credentialStore: credentialStore,
            sshpassPathOverride: sshpassPath
        )

        // 1. Live connectivity & remote directory writeability check
        let testResult = await backendA.testConnection()
        XCTAssertTrue(testResult.isSuccess, "SFTPSyncBackend.testConnection() failed: \(testResult.message) \(testResult.detail ?? "")")

        // Isolated stores for Device A and Device B
        let defaultsA = LiveE2EInMemoryUserDefaults()
        let defaultsB = LiveE2EInMemoryUserDefaults()
        let storeA = SessionStore(baseDirectory: localRoot.appendingPathComponent("DeviceA", isDirectory: true))
        let storeB = SessionStore(baseDirectory: localRoot.appendingPathComponent("DeviceB", isDirectory: true))
        let bmA = SFTPBookmarkManager(defaults: defaultsA)
        let bmB = SFTPBookmarkManager(defaults: defaultsB)
        let tunA = SSHTunnelManager(baseDirectory: localRoot.appendingPathComponent("TunA", isDirectory: true))
        let tunB = SSHTunnelManager(baseDirectory: localRoot.appendingPathComponent("TunB", isDirectory: true))
        let batchA = BatchCommandTemplateStore(defaults: defaultsA)
        let batchB = BatchCommandTemplateStore(defaults: defaultsB)

        let managerA = iCloudSyncManager(
            storageBackend: backendA,
            sessionStore: storeA,
            bookmarkManager: bmA,
            tunnelManager: tunA,
            batchTemplateStore: batchA,
            conflictStrategy: .smartMerge,
            deviceId: "live-device-a",
            deviceName: "Live Mac A",
            stateStorageURL: localRoot.appendingPathComponent("baselineA.json"),
            userDefaults: defaultsA,
            credentialStore: credentialStore
        )
        let managerB = iCloudSyncManager(
            storageBackend: backendB,
            sessionStore: storeB,
            bookmarkManager: bmB,
            tunnelManager: tunB,
            batchTemplateStore: batchB,
            conflictStrategy: .smartMerge,
            deviceId: "live-device-b",
            deviceName: "Live Mac B",
            stateStorageURL: localRoot.appendingPathComponent("baselineB.json"),
            userDefaults: defaultsB,
            credentialStore: credentialStore
        )

        // 2. Device A populates sessions (with embedded ProxyCommand secret & sensitive env var), snippets, and folders -> push
        let localProxyA = "ssh -W %h:%p https://alice:secret_device_a_999@bastion.example.com"
        let localProxyB = "ssh -W %h:%p https://alice:secret_device_b_777@bastion.example.com"
        let sharedHostA1 = Session(
            name: "LiveSync-Core-A1",
            host: "198.51.100.11",
            port: 2222,
            username: "ops",
            authMethod: .agent,
            folder: "SyncFolderA",
            tags: ["core", "sync"],
            proxyCommand: localProxyA,
            environmentVariables: ["APP_ENV": "prod", "API_TOKEN": "tok_live_secret_a"]
        )
        let snippetA1 = Snippet(title: "LiveSync Check A1", command: "uptime && df -h", category: "运维")
        _ = storeA.createFolder(name: "SyncFolderA")
        storeA.addSession(sharedHostA1)
        storeA.addSnippet(snippetA1)

        let pushResA = try await managerA.syncNow()
        XCTAssertGreaterThanOrEqual(pushResA.totalSessionsCount, 1)

        // Verify remote vault file exists and has chmod 600 permissions
        let quotedVault = SFTPRemoteOperations.shellQuotedRemotePath(remoteVaultPath)
        let permOut = try await probeClient.executeCommand(
            "stat -c '%a' -- \(quotedVault) 2>/dev/null || stat -f '%Lp' -- \(quotedVault)"
        )
        XCTAssertEqual(permOut.trimmingCharacters(in: .whitespacesAndNewlines), "600", "Remote cloud vault must have 600 permissions")

        // Verify cloud payload scrubs embedded ProxyCommand credentials & sensitive env vars before upload
        let rawCloudText = try await probeClient.executeCommand("cat -- \(quotedVault)")
        XCTAssertTrue(rawCloudText.contains("LiveSync-Core-A1"))
        XCTAssertTrue(rawCloudText.contains("<REDACTED>"), "Cloud payload must redact embedded ProxyCommand credentials")
        XCTAssertFalse(rawCloudText.contains("secret_device_a_999"), "Embedded ProxyCommand password must not leak to cloud")
        XCTAssertFalse(rawCloudText.contains("tok_live_secret_a"), "Sensitive API_TOKEN env var must not leak to cloud")

        // 3. Device B pulls -> matches Device A sessions, snippets, and folders with sanitized credentials
        _ = try await managerB.syncNow()
        XCTAssertTrue(storeB.sessions.contains(where: { $0.id == sharedHostA1.id && $0.name == "LiveSync-Core-A1" }))
        XCTAssertTrue(storeB.snippets.contains(where: { $0.id == snippetA1.id && $0.title == "LiveSync Check A1" }))
        XCTAssertTrue(storeB.folders.contains("SyncFolderA"))
        XCTAssertEqual(
            storeB.sessions.first(where: { $0.id == sharedHostA1.id })?.proxyCommand,
            "ssh -W %h:%p https://alice:<REDACTED>@bastion.example.com"
        )
        XCTAssertNil(storeB.sessions.first(where: { $0.id == sharedHostA1.id })?.environmentVariables["API_TOKEN"])

        // 4. Concurrent edits on Device A and Device B + device-local ProxyCommand/env secret preservation on both devices
        if var bCopyOfA1 = storeB.sessions.first(where: { $0.id == sharedHostA1.id }) {
            bCopyOfA1.proxyCommand = localProxyB
            bCopyOfA1.notes = "Updated on Live Device B"
            bCopyOfA1.updatedAt = Date().addingTimeInterval(5)
            storeB.updateSession(bCopyOfA1)
        }
        let hostA2 = Session(name: "LiveSync-Edge-A2", host: "198.51.100.12", port: 22, username: "deploy", authMethod: .agent, folder: "SyncFolderA")
        let snippetA2 = Snippet(title: "LiveSync Check A2", command: "free -m", category: "运维")
        storeA.addSession(hostA2)
        storeA.addSnippet(snippetA2)

        let hostB2 = Session(name: "LiveSync-DB-B2", host: "198.51.100.22", port: 5432, username: "dbadmin", authMethod: .agent, folder: "SyncFolderB")
        _ = storeB.createFolder(name: "SyncFolderB")
        storeB.addSession(hostB2)

        // Device A pushes first (creates first .bak backup on overwrite)
        _ = try await managerA.syncNow()
        // Device B smart-merges concurrent edits (preserves A2 & B2 and keeps B's local proxyCommand credential)
        _ = try await managerB.syncNow()
        // Device A pulls back B's concurrent additions (keeps A's local proxyCommand credential & API_TOKEN)
        _ = try await managerA.syncNow()

        for (label, store, expectedProxy) in [
            ("DeviceA", storeA, localProxyA),
            ("DeviceB", storeB, localProxyB)
        ] {
            let ids = Set(store.sessions.map(\.id))
            XCTAssertTrue(ids.contains(sharedHostA1.id), "\(label) lost A1")
            XCTAssertTrue(ids.contains(hostA2.id), "\(label) lost A2")
            XCTAssertTrue(ids.contains(hostB2.id), "\(label) lost B2")
            XCTAssertTrue(store.snippets.contains(where: { $0.id == snippetA1.id }), "\(label) lost snippet A1")
            XCTAssertTrue(store.snippets.contains(where: { $0.id == snippetA2.id }), "\(label) lost snippet A2")
            XCTAssertTrue(store.folders.contains("SyncFolderA"), "\(label) lost SyncFolderA")
            XCTAssertTrue(store.folders.contains("SyncFolderB"), "\(label) lost SyncFolderB")
            XCTAssertEqual(
                store.sessions.first(where: { $0.id == sharedHostA1.id })?.notes,
                "Updated on Live Device B",
                "\(label) must receive non-secret metadata update from Device B"
            )
            XCTAssertEqual(
                store.sessions.first(where: { $0.id == sharedHostA1.id })?.proxyCommand,
                expectedProxy,
                "\(label) must preserve its device-local proxyCommand credential across Smart Merge"
            )
        }
        XCTAssertEqual(
            storeA.sessions.first(where: { $0.id == sharedHostA1.id })?.environmentVariables["API_TOKEN"],
            "tok_live_secret_a",
            "DeviceA must preserve its local sensitive env var across Smart Merge"
        )
        let finalCloudText = try await probeClient.executeCommand("cat -- \(quotedVault)")
        XCTAssertFalse(finalCloudText.contains("secret_device_a_999"))
        XCTAssertFalse(finalCloudText.contains("secret_device_b_777"))
        XCTAssertFalse(finalCloudText.contains("tok_live_secret_a"))

        // Verify remote atomic backup (.bak) exists with 600 permissions
        let quotedBak = SFTPRemoteOperations.shellQuotedRemotePath("\(remoteVaultPath).bak")
        let bakPerm = try await probeClient.executeCommand(
            "test -f \(quotedBak) && (stat -c '%a' -- \(quotedBak) 2>/dev/null || stat -f '%Lp' -- \(quotedBak))"
        )
        XCTAssertEqual(bakPerm.trimmingCharacters(in: .whitespacesAndNewlines), "600", "Remote .bak backup must exist with 600 permissions")

        await probeClient.disconnect()
    }

    // MARK: - TC-LIVE-14: SFTP Directory Compare & Selective Sync Roundtrip

    @MainActor
    func testTC_LIVE_14_SFTPDirectoryCompareAndSelectiveSyncRoundtrip() async throws {
        let config = try requireLiveConfig()
        let client = config.makeClient(name: "live-sftp-compare-sync")
        let runID = UUID().uuidString
        let remoteRoot = "/tmp/aetherterm_live_e2e_\(runID)"
        let localDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aetherterm_live_e2e_cmp_\(runID)", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)

        defer {
            try? FileManager.default.removeItem(at: localDir)
            cleanupRemoteDirectory(remoteRoot, config: config)
        }

        try await client.createDirectory(remotePath: remoteRoot)

        // Deterministic UTC timestamps (2024-12-25 04:13:20 UTC vs +1h 05:13:20 UTC) so clock skew cannot affect diffing
        let baseDate = Date(timeIntervalSince1970: 1_735_100_000)
        let newerDate = Date(timeIntervalSince1970: 1_735_103_600)
        let baseTouchToken = "202412250413.20"
        let newerTouchToken = "202412250513.20"

        func writeLocal(_ name: String, content: String, mtime: Date) throws {
            let url = localDir.appendingPathComponent(name)
            try Data(content.utf8).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
        }

        // 1. Seed local files (.identical, .onlyLocal, .modified localNewer, .modified remoteNewer)
        try writeLocal("identical.txt", content: "same-content-v37\n", mtime: baseDate)
        try writeLocal("only_local.txt", content: "only-local-payload-v37\n", mtime: baseDate)
        try writeLocal("mod_local_newer.txt", content: "updated-on-local-v37-longer\n", mtime: newerDate)
        try writeLocal("mod_remote_newer.txt", content: "stale-local\n", mtime: baseDate)

        // 2. Seed remote files (.identical, .onlyRemote, .modified localNewer, .modified remoteNewer)
        let qIdentical = SFTPRemoteOperations.shellQuotedRemotePath("\(remoteRoot)/identical.txt")
        let qOnlyRemote = SFTPRemoteOperations.shellQuotedRemotePath("\(remoteRoot)/only_remote.txt")
        let qModLocalNewer = SFTPRemoteOperations.shellQuotedRemotePath("\(remoteRoot)/mod_local_newer.txt")
        let qModRemoteNewer = SFTPRemoteOperations.shellQuotedRemotePath("\(remoteRoot)/mod_remote_newer.txt")

        let seedCmd = [
            "printf 'same-content-v37\\n' > \(qIdentical)",
            "TZ=UTC touch -t \(baseTouchToken) \(qIdentical)",
            "printf 'only-remote-payload-v37\\n' > \(qOnlyRemote)",
            "TZ=UTC touch -t \(baseTouchToken) \(qOnlyRemote)",
            "printf 'stale-remote\\n' > \(qModLocalNewer)",
            "TZ=UTC touch -t \(baseTouchToken) \(qModLocalNewer)",
            "printf 'updated-on-remote-v37-longer\\n' > \(qModRemoteNewer)",
            "TZ=UTC touch -t \(newerTouchToken) \(qModRemoteNewer)"
        ].joined(separator: " && ")
        let seedRes = try await client.executeCommandWithResult(seedCmd)
        XCTAssertEqual(seedRes.exitCode, 0, "Remote seed failed: \(seedRes.stderr)")

        // 3. Initial listing & SFTPDirectoryComparator diffing
        let remoteBefore = try await client.listDirectory(path: remoteRoot)
        let localBefore = try SFTPFolderCompareViewModel.readLocalDirectoryItems(atPath: localDir.path)
        let initialDiff = SFTPDirectoryComparator.compare(localItems: localBefore, remoteItems: remoteBefore)

        XCTAssertEqual(initialDiff.summary.onlyLocalCount, 1)
        XCTAssertEqual(initialDiff.summary.onlyRemoteCount, 1)
        XCTAssertEqual(initialDiff.summary.modifiedCount, 2)
        XCTAssertEqual(initialDiff.summary.identicalCount, 1)
        XCTAssertEqual(initialDiff.summary.typeMismatchCount, 0)

        let byName = Dictionary(uniqueKeysWithValues: initialDiff.entries.map { ($0.name, $0) })
        XCTAssertEqual(byName["only_local.txt"]?.status, .onlyLocal)
        XCTAssertEqual(byName["only_remote.txt"]?.status, .onlyRemote)
        XCTAssertEqual(byName["identical.txt"]?.status, .identical)
        XCTAssertEqual(byName["mod_local_newer.txt"]?.status, .modified)
        XCTAssertEqual(byName["mod_local_newer.txt"]?.newerSide, .localNewer)
        XCTAssertEqual(byName["mod_remote_newer.txt"]?.status, .modified)
        XCTAssertEqual(byName["mod_remote_newer.txt"]?.newerSide, .remoteNewer)

        // 4. Selective upload/download sync via SFTPFolderCompareViewModel + TransferManager
        let vm = SFTPFolderCompareViewModel(
            initialLocalPath: localDir.path,
            remotePath: remoteRoot,
            remoteItems: remoteBefore
        )
        vm.reloadLocalAndCompare()
        XCTAssertEqual(vm.preset, .bidirectionalNewer)
        XCTAssertEqual(vm.selectedUploadCount, 2)
        XCTAssertEqual(vm.selectedDownloadCount, 2)
        XCTAssertEqual(vm.selectedAction(for: "identical.txt"), .skip)

        let transferManager = TransferManager()
        let syncDone = expectation(description: "Selective SFTP directory sync batch completes")
        var finalSnapshot: SFTPBatchTracker.Snapshot?
        let enqueuedCount = vm.enqueueSelectedTransfers(
            session: client,
            transferManager: transferManager
        ) { snapshot in
            finalSnapshot = snapshot
            syncDone.fulfill()
        }
        XCTAssertEqual(enqueuedCount, 4)
        await fulfillment(of: [syncDone], timeout: 30.0)
        XCTAssertEqual(finalSnapshot?.isDone, true)
        XCTAssertEqual(finalSnapshot?.succeeded, 4)
        XCTAssertEqual(finalSnapshot?.failed, 0)
        XCTAssertFalse(vm.isSyncing)

        // 5. Re-list & re-compare -> all 5 entries must now be .identical
        let remoteAfter = try await client.listDirectory(path: remoteRoot)
        let localAfter = try SFTPFolderCompareViewModel.readLocalDirectoryItems(atPath: localDir.path)
        let afterDiff = SFTPDirectoryComparator.compare(localItems: localAfter, remoteItems: remoteAfter)

        XCTAssertEqual(afterDiff.summary.differenceCount, 0, "Expected 0 differences after sync, got: \(afterDiff.entries)")
        XCTAssertEqual(afterDiff.summary.identicalCount, 5)
        XCTAssertTrue(afterDiff.entries.allSatisfy { $0.status == .identical })

        // Verify synced contents byte-for-byte on both local and remote sides + zero .aetherpart leftovers
        XCTAssertEqual(
            try String(contentsOf: localDir.appendingPathComponent("only_remote.txt"), encoding: .utf8),
            "only-remote-payload-v37\n"
        )
        XCTAssertEqual(
            try String(contentsOf: localDir.appendingPathComponent("mod_remote_newer.txt"), encoding: .utf8),
            "updated-on-remote-v37-longer\n"
        )
        let remoteOnlyLocalBody = try await client.executeCommand("cat -- \(SFTPRemoteOperations.shellQuotedRemotePath("\(remoteRoot)/only_local.txt"))")
        XCTAssertEqual(remoteOnlyLocalBody, "only-local-payload-v37\n")
        let remoteModLocalBody = try await client.executeCommand("cat -- \(qModLocalNewer)")
        XCTAssertEqual(remoteModLocalBody, "updated-on-local-v37-longer\n")

        let localEntries = try FileManager.default.contentsOfDirectory(atPath: localDir.path)
        XCTAssertFalse(localEntries.contains(where: { $0.hasSuffix(".aetherpart") }))

        // 6. Explicit remote & local temp cleanup before disconnect
        try await client.removeDirectory(remotePath: remoteRoot, recursive: true)
        try FileManager.default.removeItem(at: localDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: localDir.path))

        await client.disconnect()
    }

    // MARK: - TC-LIVE-15: VT220/xterm Completeness, Dynamic OSC Window Title, Focus Reporting & Command Block Inspector

    @MainActor
    func testTC_LIVE_15_VT220Completeness_OSCWindowTitle_FocusAndCommandInspector() async throws {
        let config = try requireLiveConfig()
        let session = config.makeSession(name: "live-v38-vt220-pane")
        let client = config.makeClient(name: "live-v38-vt220-pane")
        client.setShellIntegrationEnabled(false)
        let pane = TerminalPaneItem(
            session: session,
            sshClient: client,
            title: session.name,
            initialState: .connecting(step: "正在连接")
        )
        let token = String(UUID().uuidString.prefix(8))

        try await client.connect()
        defer {
            pane.tearDown()
            Task { await client.disconnect() }
        }

        // Fixed 24x10 viewport for deterministic DECAWM, DECOM/DECSTBM, and programmable tab-stop verification
        pane.ringBuffer.setDimensions(columns: 24, rows: 10)
        try await client.resizeTerminal(columns: 24, rows: 10)

        let parser = VTParser()
        func plainLine(_ raw: String) -> String {
            raw.contains("\u{1B}") ? parser.parseANSI(raw).map(\.text).joined() : raw
        }

        // Disable remote input echo and prompt escape noise so PTY output is 100% controlled
        let bootstrapCmd = "stty -echo; PS1=''; PROMPT_COMMAND=''; printf 'READY_V38_\(token)\\n'\r"
        try await client.sendInput(Data(bootstrapCmd.utf8))
        let ready = try await waitUntil(timeout: .seconds(10)) {
            pane.ringBuffer.exportTranscript(includeANSI: false).contains("READY_V38_\(token)")
        }
        XCTAssertTrue(ready, "Expected remote shell bootstrap marker READY_V38_\(token)")

        // Phase 1: Over real remote SSH PTY, enter alt-screen, emit OSC 2 dynamic title, enable DEC ?1004,
        // disable DECAWM (?7l), configure HTS/TBC/CHT/CBT tab stops, enable DECSTBM + DECOM (?6h),
        // and pause on `IFS= read -r _` so we inspect exact live buffer + pane state before soft reset.
        let expectedTitle = "AetherLive-集群-\(token)"
        let phase1And2Script = [
            "printf '\\033[?1049h\\033[2J'",
            "printf '\\033]2;\(expectedTitle)\\007'",
            "printf '\\033[?1004h'",
            // Row 1 (0-based 0): DECAWM off (?7l) overwrites rightmost column 23 in-place with 'Y'
            "printf '\\033[?7l\\033[1;1H123456789012345678901234XY'",
            // Row 2 (0-based 1): Clear all stops (3g), set HTS at 1-based cols 5, 11, 17, 21 (0-based 4, 10, 16, 20),
            // clear col 11 (0g), then exercise \\t -> 4 ('B'), CHT (\\033[I) -> 16 ('C'), and CBT from col 23 (\\033[Z) -> 20 ('D')
            "printf '\\033[3g\\033[2;5H\\033H\\033[2;11H\\033H\\033[2;17H\\033H\\033[2;21H\\033H'",
            "printf '\\033[2;11H\\033[0g\\033[2;1HA\\tB\\033[IC\\033[2;23H\\033[ZD'",
            // Rows 4..7 (0-based 3..6): DECSTBM (4;7r) + DECOM (?6h) relative CUP homing & bottom clamping
            "printf '\\033[4;7r\\033[?6h\\033[1;3HORIG_TOP\\033[99;2HORIG_CLAMP'",
            "IFS= read -r _",
            // Phase 2: DECSTR (!p) soft reset + exit alt-screen (?1049l), verify normal auto-wrap restored,
            // and emit two real OSC 133 command blocks (1 success exit 0, 1 failure exit 23 with synthetic Bearer token)
            "printf '\\033[!p\\033[?1049l'",
            "printf '123456789012345678901234WRAP\\n'",
            "printf '\\033]7;file://live-node/var/log\\007'",
            "printf '\\033]133;A\\007$ \\033]133;B\\007uptime -p\\n\\033]133;C;uptime -p\\007up 42 days\\n\\033]133;D;0\\007'",
            "printf '\\033]133;A\\007$ \\033]133;B\\007curl -fsSL https://198.51.100.25/healthz\\n\\033]133;C;curl -fsSL https://198.51.100.25/healthz\\007'",
            "printf 'HTTP 502 Bad Gateway (Authorization: Bearer live_v38_secret_998877)\\n\\033]133;D;23\\007'",
            "printf 'DONE_V38_\(token)\\n'"
        ].joined(separator: "; ")

        try await client.sendInput(Data((phase1And2Script + "\r").utf8))

        let phase1Ready = try await waitUntil(timeout: .seconds(10)) {
            let lines = (pane.ringBuffer.screenLines ?? []).map(plainLine)
            return pane.dynamicTerminalTitle == expectedTitle
                && lines.contains(where: { $0.contains("ORIG_CLAMP") })
        }
        XCTAssertTrue(phase1Ready, "Expected Phase 1 alt-screen VT220 state & OSC 2 dynamic title to arrive over live SSH PTY")

        // Verify OSC 2 -> ringBuffer.onWindowTitleChanged -> @MainActor pane.dynamicTerminalTitle wiring
        XCTAssertEqual(pane.ringBuffer.windowTitle, expectedTitle)
        XCTAssertEqual(pane.dynamicTerminalTitle, expectedTitle)
        XCTAssertEqual(pane.effectiveDynamicTerminalTitle(isEnabled: true), expectedTitle)
        XCTAssertNil(pane.effectiveDynamicTerminalTitle(isEnabled: false))

        // Verify DEC ?1004 Focus Reporting state & focus escape encoding
        XCTAssertTrue(pane.ringBuffer.isFocusReportingEnabled)
        XCTAssertEqual(pane.ringBuffer.encodeFocusEvent(focused: true), Data("\u{1B}[I".utf8))
        XCTAssertEqual(pane.ringBuffer.encodeFocusEvent(focused: false), Data("\u{1B}[O".utf8))

        // Verify DEC ?7 (DECAWM off) & DEC ?6 (DECOM) + programmable HTS/TBC/CHT/CBT tab stops on live alt-screen
        XCTAssertFalse(pane.ringBuffer.isAutoWrapEnabled)
        XCTAssertTrue(pane.ringBuffer.isOriginModeEnabled)

        let altLines = (pane.ringBuffer.screenLines ?? []).map(plainLine)
        XCTAssertEqual(altLines.count, 10)
        XCTAssertEqual(altLines[0], "12345678901234567890123Y", "DECAWM (?7l) must overwrite col 23 in-place without wrapping")

        let row1Chars = Array(altLines[1])
        XCTAssertGreaterThanOrEqual(row1Chars.count, 21, "Unexpected tab-stop row: '\(altLines[1])'")
        if row1Chars.count >= 21 {
            XCTAssertEqual(row1Chars[0], "A")
            XCTAssertEqual(row1Chars[4], "B", "Tab must land on HTS stop at col 4")
            XCTAssertEqual(row1Chars[16], "C", "CHT must skip TBC-cleared col 10 and land on col 16")
            XCTAssertEqual(row1Chars[20], "D", "CBT from col 22 must step backward to HTS stop at col 20")
        }

        XCTAssertEqual(altLines[3], "  ORIG_TOP", "DECOM (?6h) row 1 col 3 must address (scrollTop=3, col=2)")
        XCTAssertEqual(altLines[6], " ORIG_CLAMP", "DECOM (?6h) row 99 col 2 must clamp to scrollBottom=6, col=1")
        XCTAssertEqual(altLines[7], "")
        XCTAssertEqual(altLines[9], "")

        // Release Phase 2 (`DECSTR` + exit alt-screen + DECAWM restored + OSC 133 command blocks)
        try await client.sendInput(Data("go\n".utf8))

        let phase2Done = try await waitUntil(timeout: .seconds(10)) {
            pane.ringBuffer.exportTranscript(includeANSI: false).contains("DONE_V38_\(token)")
                && pane.ringBuffer.shellIntegration.allRecords().count >= 2
        }
        XCTAssertTrue(phase2Done, "Expected Phase 2 DECSTR reset & OSC 133 command blocks to complete")

        // Verify DECSTR (!p) + ?1049l restored normal modes & soft-wrapping
        XCTAssertFalse(pane.ringBuffer.isInAlternateScreen)
        XCTAssertFalse(pane.ringBuffer.isFocusReportingEnabled)
        XCTAssertNil(pane.ringBuffer.encodeFocusEvent(focused: true))
        XCTAssertTrue(pane.ringBuffer.isAutoWrapEnabled)
        XCTAssertFalse(pane.ringBuffer.isOriginModeEnabled)

        let normalTranscript = pane.ringBuffer.exportTranscript(includeANSI: false)
        XCTAssertTrue(normalTranscript.contains("123456789012345678901234WRAP"), "DECAWM on soft-wrapped line must rejoin cleanly in transcript")

        // Verify OSC 133 prompt marks & CommandBlockInspectorModel failed-only filtering, bookmarking & redacted Markdown report
        let promptLines = pane.ringBuffer.shellIntegration.allPromptLines()
        XCTAssertGreaterThanOrEqual(promptLines.count, 2)

        let records = Array(pane.ringBuffer.shellIntegration.allRecords().suffix(2))
        XCTAssertEqual(records.count, 2)

        var inspector = CommandBlockInspectorModel()
        let failedOnly = inspector.filter(records, statusFilter: .failedOnly, query: "", scopeID: pane.id)
        XCTAssertEqual(failedOnly.count, 1)
        let failedRecord = try XCTUnwrap(failedOnly.first)
        XCTAssertEqual(failedRecord.exitCode, 23)
        XCTAssertEqual(failedRecord.workingDirectory, "/var/log")
        XCTAssertEqual(failedRecord.commandText, "curl -fsSL https://198.51.100.25/healthz")

        // Output keyword search ("502 gateway") via real ringBuffer.extractOSC133CommandOutput(for:)
        let keywordMatched = inspector.filter(
            records,
            statusFilter: .all,
            query: "! 502 gateway",
            scopeID: pane.id,
            outputPreviewProvider: { pane.ringBuffer.extractOSC133CommandOutput(for: $0) }
        )
        XCTAssertEqual(keywordMatched.map(\.id), [failedRecord.id])

        // Toggle bookmark & verify .bookmarked filter
        XCTAssertTrue(inspector.toggleBookmark(for: failedRecord, scopeID: pane.id))
        XCTAssertEqual(inspector.filter(records, statusFilter: .bookmarked, query: "", scopeID: pane.id).map(\.id), [failedRecord.id])

        // 1-click Incident Markdown export with SessionLogRedactor secret scrubbing (RFC 5737 host label)
        let extractedOutput = pane.ringBuffer.extractOSC133CommandOutput(for: failedRecord)
        XCTAssertTrue(extractedOutput?.contains("HTTP 502 Bad Gateway") == true)
        let markdown = CommandBlockInspectorModel.formatMarkdownReport(
            for: failedRecord,
            hostLabel: "ops@198.51.100.25:22",
            output: extractedOutput,
            redactSecrets: true
        )
        XCTAssertTrue(markdown.contains("### 终端命令排障记录"))
        XCTAssertTrue(markdown.contains("`ops@198.51.100.25:22`"))
        XCTAssertTrue(markdown.contains("`/var/log`"))
        XCTAssertTrue(markdown.contains("23 (失败)"))
        XCTAssertTrue(markdown.contains("HTTP 502 Bad Gateway"))
        XCTAssertFalse(markdown.contains("live_v38_secret_998877"), "Bearer token in live PTY output must be scrubbed from Markdown incident report")

        // Confirm zero remote /tmp/aetherterm_live_e2e_* leftovers across TC-LIVE-01..15
        let leftoverRaw = try await client.executeCommand("ls -1d /tmp/aetherterm_live_e2e_* 2>/dev/null | wc -l")
        XCTAssertEqual(Int(leftoverRaw.trimmingCharacters(in: .whitespacesAndNewlines)), 0, "Expected 0 remote /tmp/aetherterm_live_e2e_* leftovers")

        // Teardown clears dynamicTerminalTitle & callbacks cleanly
        pane.tearDown()
        XCTAssertNil(pane.dynamicTerminalTitle)
        await client.disconnect()
    }

    // MARK: - TC-LIVE-16: 5-Stage SSH Connection Doctor & 1-Click Remote Listening Port Forwarding Live Roundtrip

    @MainActor
    func testTC_LIVE_16_SSHConnectionDoctorAndQuickPortForwardLiveRoundtrip() async throws {
        let config = try requireLiveConfig()
        let session = config.makeSession(name: "live-v39-doctor-portmap")

        // (a) Real 5-stage SSHConnectionDoctor live network diagnostics against remote server
        final class DoctorProgressBox: @unchecked Sendable {
            private let lock = NSLock()
            private var snapshots: [SSHConnectionDoctorReport] = []
            func append(_ report: SSHConnectionDoctorReport) {
                lock.withLock { snapshots.append(report) }
            }
            var count: Int {
                lock.withLock { snapshots.count }
            }
        }

        let progressBox = DoctorProgressBox()
        let doctor = SSHConnectionDoctor(timeoutSeconds: 6.0)
        let report = await doctor.diagnose(session: session) { snapshot in
            progressBox.append(snapshot)
        }

        XCTAssertTrue(report.isComplete, "SSHConnectionDoctor report must mark isComplete")
        XCTAssertFalse(report.isCancelled, "SSHConnectionDoctor report must not be cancelled")
        XCTAssertEqual(report.stages.count, 5)
        XCTAssertGreaterThanOrEqual(progressBox.count, 5, "Expected progressive live stage updates")

        let stage1 = try XCTUnwrap(report.stage(.localConfigAndKeyHygiene))
        XCTAssertEqual(stage1.status, .passed, "Stage 1 local config & key hygiene must pass")

        let stage2 = try XCTUnwrap(report.stage(.dnsResolution))
        XCTAssertEqual(stage2.status, .passed, "Stage 2 DNS resolution must pass")
        XCTAssertFalse(report.resolvedAddresses.isEmpty, "Stage 2 must resolve at least one IP address")

        let stage3 = try XCTUnwrap(report.stage(.tcpHandshake))
        XCTAssertEqual(stage3.status, .passed, "Stage 3 non-blocking TCP handshake must pass")
        XCTAssertGreaterThan(try XCTUnwrap(stage3.latencyMs), 0, "Stage 3 non-blocking TCP RTT must be > 0 ms")

        let stage4 = try XCTUnwrap(report.stage(.sshProtocolBanner))
        XCTAssertEqual(stage4.status, .passed, "Stage 4 SSH banner probe must pass")
        XCTAssertTrue(stage4.detail.contains("SSH-2.0-"), "Stage 4 must capture real SSH-2.0- server identification banner")

        let stage5 = try XCTUnwrap(report.stage(.authAndHostKeyProbe))
        XCTAssertTrue(
            stage5.status == .passed || stage5.status == .warning,
            "Stage 5 non-interactive auth/HostKey probe must succeed or report accepted password auth"
        )
        XCTAssertNotEqual(report.authClassification, .notRun)

        let redactedReport = report.formatMarkdownReport(redacted: true)
        XCTAssertTrue(redactedReport.contains("# AetherTerm SSH 连接诊断报告"))
        XCTAssertTrue(redactedReport.contains("<REDACTED_USER>@<REDACTED_HOST>:\(config.port)"))
        let strippedRedactedReport = redactedReport
            .replacingOccurrences(of: "<REDACTED_USER>", with: "")
            .replacingOccurrences(of: "<REDACTED_HOST>", with: "")
            .replacingOccurrences(of: "<REDACTED_IPV6>", with: "")
            .replacingOccurrences(of: "<REDACTED_IP>", with: "")
            .replacingOccurrences(of: "<REDACTED>", with: "")
        XCTAssertFalse(
            strippedRedactedReport.localizedCaseInsensitiveContains(config.host),
            "Redacted diagnostic Markdown must scrub raw server host"
        )
        for resolvedIP in report.resolvedAddresses where !resolvedIP.isEmpty {
            XCTAssertFalse(
                strippedRedactedReport.localizedCaseInsensitiveContains(resolvedIP),
                "Redacted diagnostic Markdown must scrub every resolved server IP"
            )
        }
        XCTAssertFalse(
            strippedRedactedReport.localizedCaseInsensitiveContains("\(config.user)@"),
            "Redacted diagnostic Markdown must scrub user@ endpoint prefix"
        )
        if config.user.count >= 3 && config.user.lowercased() != "ssh" {
            XCTAssertFalse(
                strippedRedactedReport.localizedCaseInsensitiveContains(config.user),
                "Redacted diagnostic Markdown must scrub raw username"
            )
        }

        // (b) Real remote listening port discovery -> QuickPortForwardPlanner -> SSHTunnelManager live -L forward -> SSH-2.0- banner -> stopAll()
        let client = config.makeClient(name: "live-v39-portmap-probe")
        let localTunnelDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aetherterm_live_v39_portmap_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: localTunnelDir, withIntermediateDirectories: true)
        let tunnelManager = SSHTunnelManager(baseDirectory: localTunnelDir)

        defer {
            tunnelManager.stopAll()
            try? FileManager.default.removeItem(at: localTunnelDir)
            Task { await client.disconnect() }
        }

        let portsRaw = try await client.executeCommand(AgentlessMonitor.listeningPortsProbeCommand)
        let discoveredPorts = ListeningPortParser.parseOutput(portsRaw)
        let sshListeningItem = try XCTUnwrap(
            discoveredPorts.first(where: {
                $0.port == config.port && QuickPortForwardPlanner.supportsLocalForwarding(proto: $0.proto)
            }),
            "Expected remote SSH listening TCP socket in ListeningPortParser output"
        )

        let forwardPlan = QuickPortForwardPlanner.plan(
            for: session,
            item: sshListeningItem,
            existingTunnels: tunnelManager.tunnels,
            activeStates: tunnelManager.activeStates
        )
        XCTAssertFalse(forwardPlan.isExistingTunnel)
        XCTAssertEqual(forwardPlan.localBindHost, "127.0.0.1")
        XCTAssertGreaterThanOrEqual(forwardPlan.localBindPort, 1024)
        XCTAssertEqual(forwardPlan.remoteTargetPort, config.port)
        XCTAssertEqual(
            QuickPortForwardPlanner.formatLocalEndpointBadge(for: forwardPlan.tunnel),
            "127.0.0.1:\(forwardPlan.localBindPort)"
        )

        try tunnelManager.addTunnel(forwardPlan.tunnel)
        try tunnelManager.startTunnel(
            id: forwardPlan.tunnel.id,
            session: session,
            password: config.secretForAuth,
            privateKeyPath: config.keyPath,
            sshpassPath: client.sshpassExecutablePath
        )

        // Re-planning while active must detect and reuse the existing running tunnel without duplicate allocation
        let reusedPlan = QuickPortForwardPlanner.plan(
            for: session,
            item: sshListeningItem,
            existingTunnels: tunnelManager.tunnels,
            activeStates: tunnelManager.activeStates
        )
        XCTAssertTrue(reusedPlan.isExistingTunnel)
        XCTAssertEqual(reusedPlan.tunnel.id, forwardPlan.tunnel.id)

        var forwardedBanner = ""
        let tunnelConnected = try await waitUntil(timeout: .seconds(10), pollInterval: .milliseconds(150)) {
            guard let fd = self.connectLocalTCP(port: forwardPlan.localBindPort, timeoutSeconds: 2) else {
                return false
            }
            defer { Darwin.close(fd) }
            var buf = [UInt8](repeating: 0, count: 64)
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                forwardedBanner = String(decoding: buf.prefix(n), as: UTF8.self)
                return forwardedBanner.hasPrefix("SSH-2.0-")
            }
            return false
        }
        XCTAssertTrue(tunnelConnected, "1-click planned local forward -L must stream real remote SSH-2.0- banner")

        tunnelManager.stopAll()
        XCTAssertEqual(tunnelManager.state(for: forwardPlan.tunnel.id), .stopped)

        // Confirm zero remote /tmp/aetherterm_live_e2e_* leftovers after full 16-test E2E suite
        let leftoverRaw = try await client.executeCommand("ls -1d /tmp/aetherterm_live_e2e_* 2>/dev/null | wc -l")
        XCTAssertEqual(
            Int(leftoverRaw.trimmingCharacters(in: .whitespacesAndNewlines)),
            0,
            "Expected 0 remote /tmp/aetherterm_live_e2e_* leftovers"
        )

        await client.disconnect()
    }
}
