import XCTest
import Darwin
import os
@testable import ApexCore
@testable import ApexSSH

final class V36SSHAndZmodemReliabilityTests: XCTestCase {

    // MARK: - 1. OpenSSH `--` Option Injection Guard & Leading-`-` Rejection

    func testValidateDestinationRejectsLeadingDashAndInvalidChars() {
        XCTAssertThrowsError(try NativeSSHSession.validateDestination(username: "-oProxyCommand=id", host: "10.0.0.1"))
        XCTAssertThrowsError(try NativeSSHSession.validateDestination(username: "root", host: "-oProxyCommand=id"))
        XCTAssertThrowsError(try NativeSSHSession.validateDestination(username: "root", host: "[-badhost]"))
        XCTAssertThrowsError(try NativeSSHSession.validateDestination(username: "bad user", host: "10.0.0.1"))
        XCTAssertThrowsError(try NativeSSHSession.validateDestination(username: "root", host: "host\nLocalCommand=id"))
        XCTAssertThrowsError(try NativeSSHSession.validateDestination(username: "", host: "10.0.0.1"))
        XCTAssertThrowsError(try NativeSSHSession.validateDestination(username: "root", host: ""))

        XCTAssertNoThrow(try NativeSSHSession.validateDestination(username: "ubuntu", host: "prod-01.example.com"))
        XCTAssertNoThrow(try NativeSSHSession.validateDestination(username: "ops_user", host: "[2001:db8::1]"))
        XCTAssertNoThrow(try NativeSSHSession.validateDestination(username: "ops_user", host: "2001:db8::1"))
    }

    func testInteractiveSSHArgumentsInsertDoubleDashBeforeDestination() {
        let session = Session(name: "Prod", host: "10.1.2.3", port: 2222, username: "deploy")
        let client = NativeSSHSession(session: session, distributionChannel: .direct)
        let args = client.interactiveSSHArguments(logPath: "/tmp/test.log", connectTimeout: 8)
        guard let ddIndex = args.firstIndex(of: "--") else {
            XCTFail("Expected '--' delimiter in interactiveSSHArguments: \(args)")
            return
        }
        XCTAssertEqual(args[ddIndex + 1], "deploy@10.1.2.3")
    }

    func testNativeSSHSessionBlocksOptionInjectionBeforeSpawning() async {
        let evilUserSession = Session(name: "EvilUser", host: "127.0.0.1", username: "-oProxyCommand=touch /tmp/pwned")
        let client = NativeSSHSession(session: evilUserSession, distributionChannel: .direct)

        do {
            try await client.connect()
            XCTFail("Expected connect() to reject leading-dash username")
        } catch let err as NativeSSHSession.DestinationValidationError {
            XCTAssertEqual(err, .invalidUsername("-oProxyCommand=touch /tmp/pwned"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await client.executeCommand("id")
            XCTFail("Expected executeCommand() to reject leading-dash username")
        } catch is NativeSSHSession.DestinationValidationError {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let testResult = await client.testConnection()
        XCTAssertFalse(testResult.isSuccess)
        XCTAssertTrue(testResult.errorMessage?.contains("无效的 SSH 用户名") == true)
    }

    // MARK: - 2. LocalTerminalSession PTY FD Double-Close, App Store `/dev/tty`, Large Output & Subtree Cancel

    func testLocalTerminalPTYDoubleCloseRaceAndCleanTeardown() async throws {
        // Repeatedly spawn & race natural shell exit against concurrent disconnect()/terminatePTYProcess().
        for _ in 0..<6 {
            let localSession = LocalTerminalSession()
            try await localSession.connect()
            localSession.sendInputSync(Data("exit\n".utf8))
            async let d1: Void = localSession.disconnect()
            DispatchQueue.global(qos: .userInitiated).async {
                localSession.terminatePTYProcess()
            }
            _ = await d1
            XCTAssertEqual(localSession.connectionState, .disconnected)
        }
    }

    func testAppStorePosixSpawnAcquiresControllingDevTTY() throws {
        var win = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
        let spawned = try LocalTerminalSession.spawnPTYWithPosixSpawn(
            shellPath: "/bin/sh",
            argv: ["/bin/sh", "-c", "if test -c /dev/tty && (: </dev/tty) 2>/dev/null; then echo __TTY_OK__; else echo __TTY_FAIL__; fi"],
            environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
            workingDirectory: NSTemporaryDirectory(),
            windowSize: &win
        )
        defer {
            close(spawned.master)
            var status: Int32 = 0
            _ = waitpid(spawned.pid, &status, 0)
        }

        var output = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(3.0)
        let flags = fcntl(spawned.master, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(spawned.master, F_SETFL, flags | O_NONBLOCK) }

        while Date() < deadline {
            let n = read(spawned.master, &buf, buf.count)
            if n > 0 {
                output.append(contentsOf: buf[0..<n])
                if String(decoding: output, as: UTF8.self).contains("__TTY_OK__") {
                    break
                }
            } else if n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                break
            } else {
                usleep(10_000)
            }
        }

        let text = String(decoding: output, as: UTF8.self)
        XCTAssertTrue(text.contains("__TTY_OK__"), "Expected /dev/tty to be openable in posix_spawnp child, got: \(text)")
    }

    func testLocalExecuteCommandLargeOutputDoesNotSIGPIPEAndCancelKillsSubtree() async throws {
        let localSession = LocalTerminalSession()

        // 1. > 512KB output must be capped cleanly without SIGPIPE (exit code 0, not 141)
        let largeResult = try await localSession.executeCommandWithResult(
            "dd if=/dev/zero bs=1024 count=700 2>/dev/null | tr '\\0' 'A'"
        )
        XCTAssertEqual(largeResult.exitCode, 0, "Large output must not kill child via SIGPIPE")
        XCTAssertEqual(largeResult.stdout.utf8.count, 512 * 1024)

        // 2. Cancelling a shell command with a backgrounded grandchild must kill the grandchild too
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("v36-subtree-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }

        let task = Task {
            try await localSession.executeCommandWithResult(
                "sleep 30 & echo $! > '\(pidFile.path)'; wait"
            )
        }

        var childPid: pid_t = 0
        let waitDeadline = Date().addingTimeInterval(2.0)
        while Date() < waitDeadline {
            if let str = try? String(contentsOf: pidFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = pid_t(str), parsed > 0 {
                childPid = parsed
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertGreaterThan(childPid, 0, "Grandchild sleep process should have recorded its PID")

        task.cancel()
        _ = await task.result

        // Wait up to 1s for subtree killer to terminate grandchild
        let killDeadline = Date().addingTimeInterval(1.0)
        var stillAlive = true
        while Date() < killDeadline {
            if kill(childPid, 0) != 0 && errno == ESRCH {
                stillAlive = false
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        if stillAlive {
            _ = kill(childPid, SIGKILL)
        }
        XCTAssertFalse(stillAlive, "Cancelling executeCommandWithResult must terminate child subtree (pid \(childPid))")
    }

    // MARK: - 3. ZMODEM Post-ZFIN Timeout, Inactivity Timeout, ZNAK Window Resend & `.aetherpart`

    func testZmodemPostZfinTimeoutRecoversToIdleWithoutOO() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("v36-zmodem-zfin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let phases = OSAllocatedUnfairLock(initialState: [ZmodemTransferPhase]())
        let receiver = ZmodemTransferSession(
            downloadDirectory: dir,
            postZfinTimeout: 0.15,
            inactivityTimeout: 5.0,
            onSendBytes: { _ in },
            onProgress: { p in phases.withLock { $0.append(p.phase) } }
        )

        let payload = Data("Hello post-ZFIN recovery!".utf8)
        let info = ZmodemFileInfo(rawFilename: "report.txt", fileSize: UInt64(payload.count))

        // Handshake + ZFILE + ZDATA + ZEOF + ZFIN (deliberately omit "OO"!)
        var stream = Data()
        stream.append(ZmodemHeader(encoding: .hex, type: .zrqinit).encode())
        stream.append(ZmodemHeader(encoding: .bin32, type: .zfile).encode())
        stream.append(ZmodemEscaping.encodeDataSubpacket(info.encodeSubpacketPayload(), end: .zcrcw, useCRC32: true))
        stream.append(ZmodemHeader(encoding: .bin32, type: .zdata, position: 0).encode())
        stream.append(ZmodemEscaping.encodeDataSubpacket(payload, end: .zcrce, useCRC32: true))
        stream.append(ZmodemHeader(encoding: .bin32, type: .zeof, position: UInt32(payload.count)).encode())
        stream.append(ZmodemHeader(encoding: .hex, type: .zfin).encode())

        _ = receiver.consumeIncomingBytes(stream)
        XCTAssertTrue(receiver.isActive, "Immediately after ZFIN without OO, receiver waits briefly for OO")

        // After postZfinTimeout (150ms), session must complete and return to .idle automatically
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline && receiver.isActive {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(receiver.isActive, "Receiver must not freeze permanently when 'OO' is dropped")
        XCTAssertEqual(receiver.currentProgress.phase, .completed)

        // Verify downloaded file is finalized and subsequent terminal output passes through
        let saved = dir.appendingPathComponent("report.txt")
        XCTAssertEqual(try Data(contentsOf: saved), payload)
        let passthrough = receiver.consumeIncomingBytes(Data("user@host:~$ ".utf8))
        XCTAssertEqual(String(decoding: passthrough, as: UTF8.self), "user@host:~$ ")
    }

    func testZmodemInactivityTimeoutAndStagingCleanup() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("v36-zmodem-idle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sentAbort = OSAllocatedUnfairLock(initialState: false)
        let receiver = ZmodemTransferSession(
            downloadDirectory: dir,
            postZfinTimeout: 0.2,
            inactivityTimeout: 0.15,
            onSendBytes: { data in
                if data == ZmodemConstants.cancelSequence {
                    sentAbort.withLock { $0 = true }
                }
            }
        )

        let partialPayload = Data("incomplete-data".utf8)
        let info = ZmodemFileInfo(rawFilename: "partial.bin", fileSize: 1024)
        var partialStream = Data()
        partialStream.append(ZmodemHeader(encoding: .hex, type: .zrqinit).encode())
        partialStream.append(ZmodemHeader(encoding: .bin32, type: .zfile).encode())
        partialStream.append(ZmodemEscaping.encodeDataSubpacket(info.encodeSubpacketPayload(), end: .zcrcw, useCRC32: true))
        partialStream.append(ZmodemHeader(encoding: .bin32, type: .zdata, position: 0).encode())
        partialStream.append(ZmodemEscaping.encodeDataSubpacket(partialPayload, end: .zcrcg, useCRC32: true))

        _ = receiver.consumeIncomingBytes(partialStream)
        XCTAssertTrue(receiver.isActive)

        // While mid-transfer, final destination file must NOT exist; only .aetherpart staging file exists.
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("partial.bin").path))
        let midEntries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(midEntries.contains(where: { $0.hasSuffix(".aetherpart") }), "Expected .aetherpart staging file during download: \(midEntries)")

        // Wait for inactivity timeout
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline && receiver.isActive {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(receiver.isActive)
        XCTAssertTrue(sentAbort.withLock { $0 })
        if case .failed = receiver.currentProgress.phase {
            // Expected
        } else {
            XCTFail("Expected .failed phase on inactivity timeout, got \(receiver.currentProgress.phase)")
        }

        // Neither partial.bin nor orphan .aetherpart should remain
        let postEntries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(postEntries.isEmpty, "Timed-out staging file must be cleaned up, found: \(postEntries)")
    }

    func testZmodemZNAKResendsFromWindowStartOffset() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("v36-zmodem-znak-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 130KB file spans > 2 streaming windows (64KB each)
        let sourceURL = dir.appendingPathComponent("big.bin")
        var payload = Data(count: 130_000)
        for i in 0..<payload.count {
            payload[i] = UInt8((i * 31 + 7) & 0xFF)
        }
        try payload.write(to: sourceURL)

        let outgoingChunks = OSAllocatedUnfairLock(initialState: [Data]())
        let sender = ZmodemTransferSession(
            downloadDirectory: dir,
            chunkSize: 4096,
            onSendBytes: { data in outgoingChunks.withLock { $0.append(data) } }
        )

        // Start sending via ZRINIT from remote `rz`
        let zrinit = ZmodemHeader(encoding: .hex, type: .zrinit, bufferSize: 0, capabilities: [.canFullDuplex, .canFC32])
        _ = sender.consumeIncomingBytes(zrinit.encode())
        try sender.startSending(files: [sourceURL])
        outgoingChunks.withLock { $0.removeAll() }

        // Remote requests offset 0 -> sender emits first 64KB window (0..<65536) and enters .waitingAck
        _ = sender.consumeIncomingBytes(ZmodemHeader(encoding: .hex, type: .zrpos, position: 0).encode())
        let firstWindowBytes = outgoingChunks.withLock { chunks -> Data in
            let combined = chunks.reduce(into: Data()) { $0.append($1) }
            chunks.removeAll()
            return combined
        }
        var dec1 = ZmodemFrameDecoder()
        let firstEvents = dec1.consume(firstWindowBytes)
        guard case .header(let firstZData) = firstEvents.first, firstZData.type == .zdata else {
            XCTFail("Expected ZDATA header in first window")
            return
        }
        XCTAssertEqual(firstZData.position, 0)

        // Simulate corrupted first window: remote sends ZNAK -> sender MUST resend from offset 0 (windowStartOffset), NOT 65536!
        _ = sender.consumeIncomingBytes(ZmodemHeader(encoding: .hex, type: .znak).encode())
        let resentWindowBytes = outgoingChunks.withLock { chunks -> Data in
            let combined = chunks.reduce(into: Data()) { $0.append($1) }
            chunks.removeAll()
            return combined
        }
        var dec2 = ZmodemFrameDecoder()
        let resentEvents = dec2.consume(resentWindowBytes)
        guard case .header(let resentZData) = resentEvents.first, resentZData.type == .zdata else {
            XCTFail("Expected resent ZDATA header after ZNAK")
            return
        }
        XCTAssertEqual(resentZData.position, 0, "ZNAK must resend from windowStartOffset (0), not skip to 65536")
        sender.reset()
    }

    // MARK: - 4. TransferManager Staging Isolation & FileAccessLease Retention on Retry

    @MainActor
    func testTransferManagerDeterministicStagingPreventsCrossHostContamination() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("v36-transfer-iso-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sessionA = Session(name: "HostA", host: "10.0.0.1", username: "root")
        let sessionB = Session(name: "HostB", host: "10.0.0.2", username: "root")
        let localURL = tempDir.appendingPathComponent("archive.tar.gz")

        let stagingA = TransferManager.deterministicStagingURL(
            sessionID: sessionA.id,
            remotePath: "/var/backups/archive.tar.gz",
            localURL: localURL,
            distributionChannel: .direct
        )
        let stagingB = TransferManager.deterministicStagingURL(
            sessionID: sessionB.id,
            remotePath: "/var/backups/archive.tar.gz",
            localURL: localURL,
            distributionChannel: .direct
        )
        XCTAssertNotEqual(stagingA, stagingB)

        // Write a partial file for sessionA only
        try Data("host-a-partial-bytes".utf8).write(to: stagingA)

        // Session B must NOT match session A's partial file
        let detectedForB = TransferManager.detectResumablePartialFile(
            for: localURL,
            sessionID: sessionB.id,
            remotePath: "/var/backups/archive.tar.gz",
            distributionChannel: .direct
        )
        XCTAssertNil(detectedForB, "Session B must never resume from Session A's .aetherpart")

        // Session A with a DIFFERENT remote path must NOT match either
        let detectedForOtherPath = TransferManager.detectResumablePartialFile(
            for: localURL,
            sessionID: sessionA.id,
            remotePath: "/srv/other/archive.tar.gz",
            distributionChannel: .direct
        )
        XCTAssertNil(detectedForOtherPath)

        // Session A with matching (sessionID, remotePath, localURL) DOES match
        let detectedForA = TransferManager.detectResumablePartialFile(
            for: localURL,
            sessionID: sessionA.id,
            remotePath: "/var/backups/archive.tar.gz",
            distributionChannel: .direct
        )
        XCTAssertEqual(detectedForA?.standardizedFileURL, stagingA.standardizedFileURL)

        // Active staging URL exclusion blocks concurrent collision
        let excludedResult = TransferManager.detectResumablePartialFile(
            for: localURL,
            preferredStagingURL: stagingA,
            sessionID: sessionA.id,
            remotePath: "/var/backups/archive.tar.gz",
            excluding: [stagingA],
            distributionChannel: .direct
        )
        XCTAssertNil(excludedResult, "Active in-flight staging file must be excluded from resume detection")
    }

    @MainActor
    func testTransferManagerRetainsFileAccessLeaseAcrossRetryableFailure() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("v36-transfer-lease-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suite = "v36.transfer.lease.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomainAndPlist(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let uploadFile = tempDir.appendingPathComponent("payload.txt")
        try Data("sandbox-upload-content".utf8).write(to: uploadFile)

        // Store bookmark initially, then clear UserDefaults AFTER first enqueue so ONLY the retained
        // FileAccessLease can grant sandbox access when retryTask(id:) runs!
        let store = FileAccessStore(defaults: defaults)
        try store.remember(uploadFile)

        let attemptCounter = OSAllocatedUnfairLock(initialState: 0)
        let mock = MockSSHSession(session: Session(name: "StoreHost", host: "127.0.0.1", username: "qa"))
        try await mock.connect()
        mock.customUploadHandler = { _, _, progress in
            let attempt = attemptCounter.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                throw NSError(domain: "Net", code: 54, userInfo: [NSLocalizedDescriptionKey: "Transient drop"])
            }
            progress(1.0)
        }

        let manager = TransferManager(distributionChannel: .appStore, fileAccessStore: store)
        let firstID = manager.enqueueUpload(
            session: mock,
            localURL: uploadFile,
            remotePath: "/srv/payload.txt"
        )

        let firstFailed = await waitUntilMain {
            if case .failed = manager.tasks.first(where: { $0.id == firstID })?.status { return true }
            return false
        }
        XCTAssertTrue(firstFailed)

        // Wipe bookmark store so a fresh acquire() would fail — proving retryTask uses the retained lease!
        defaults.removePersistentDomainAndPlist(forName: suite)

        let retryID = try XCTUnwrap(manager.retryTask(id: firstID))
        let retryCompleted = await waitUntilMain {
            manager.tasks.first(where: { $0.id == retryID })?.status == .completed
        }
        XCTAssertTrue(retryCompleted, "retryTask must succeed using the FileAccessLease retained across failure")
    }

    // MARK: - 5. NativeSSHSession Connected Wake Health Check, Monitor Interrupt & Passive RTT

    func testConnectedWakeHealthCheckTriggersReconnectWithoutSettingExplicitDisconnect() async throws {
        let wakeMonitor = NetworkWakeMonitor(startMonitoring: false, initialNetworkAvailable: true, initialSystemSleeping: true)
        let session = Session(name: "WakeHost", host: "10.0.0.99", username: "ops")
        let client = NativeSSHSession(
            session: session,
            distributionChannel: .direct,
            networkWakeMonitor: wakeMonitor,
            autoSelfHealEnabled: true,
            maxAutoReconnectAttempts: 3,
            reconnectDelayCalculator: { _, _ in 0.01 }
        )

        let probeCalled = expectation(description: "Wake health check called")
        let reconnected = expectation(description: "Auto self-heal reconnect triggered after dead TCP")
        client.wakeHealthCheckAction = {
            probeCalled.fulfill()
            return false // Simulate dead TCP after sleep
        }
        client.autoReconnectConnectAction = {
            reconnected.fulfill()
        }

        let attemptId = client.simulateConnectedAttemptForTesting()
        client.startConnectedWakeObserver(attemptId: attemptId)

        wakeMonitor.simulateSystemDidWake()
        await fulfillment(of: [probeCalled, reconnected], timeout: 2.0)
        XCTAssertFalse(client.wasUserInitiatedDisconnect, "Wake-triggered recovery must NOT set explicitDisconnectRequested")

        // Verify passive RTT tracking & reset on explicit disconnect
        client.recordLatencySample(ms: 24)
        XCTAssertEqual(client.lastLatencyMs, 24)
        await client.disconnect()
        XCTAssertNil(client.lastLatencyMs)
    }

    func testAltScreenTrackerAndPassiveLatencyClamping() {
        let client = NativeSSHSession(session: Session(name: "Alt", host: "10.0.0.5", username: "ops"))
        XCTAssertFalse(client.isRemoteAlternateScreenActiveForTesting)
        client.recordRemotePTYOutputForTesting(Data("\u{1B}[?1049h".utf8))
        XCTAssertTrue(client.isRemoteAlternateScreenActiveForTesting)
        client.recordRemotePTYOutputForTesting(Data("\u{1B}[?1049l".utf8))
        XCTAssertFalse(client.isRemoteAlternateScreenActiveForTesting)

        client.recordLatencySample(ms: 0)
        XCTAssertEqual(client.lastLatencyMs, 1, "Passive RTT clamps sub-millisecond samples to >= 1ms")
        client.recordLatencySample(ms: 42)
        XCTAssertEqual(client.lastLatencyMs, 42)
    }

    // MARK: - 6. SSHControlMasterPool Per-ConnectionKey Creation Gate

    func testControlMasterPoolCreationGateSerializesSameKeyAndParallelizesDistinctKeys() async {
        let pool = SSHControlMasterPool()
        let keyA = SSHControlMasterPool.makeKey(for: Session(name: "A", host: "10.0.1.1", username: "root"))
        let keyB = SSHControlMasterPool.makeKey(for: Session(name: "B", host: "10.0.1.2", username: "root"))

        let inFlightA = OSAllocatedUnfairLock(initialState: 0)
        let maxConcurrentA = OSAllocatedUnfairLock(initialState: 0)

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    await pool.withCreationGate(for: keyA) {
                        let current = inFlightA.withLock { c -> Int in
                            c += 1
                            return c
                        }
                        maxConcurrentA.withLock { m in m = max(m, current) }
                        try? await Task.sleep(for: .milliseconds(30))
                        inFlightA.withLock { $0 -= 1 }
                    }
                }
            }
        }
        XCTAssertEqual(maxConcurrentA.withLock { $0 }, 1, "Same ConnectionKey must be strictly serialized")

        let overlapDetected = OSAllocatedUnfairLock(initialState: false)
        let activeCount = OSAllocatedUnfairLock(initialState: 0)
        await withTaskGroup(of: Void.self) { group in
            for key in [keyA, keyB] {
                group.addTask {
                    await pool.withCreationGate(for: key) {
                        let c = activeCount.withLock { v -> Int in v += 1; return v }
                        if c >= 2 { overlapDetected.withLock { $0 = true } }
                        try? await Task.sleep(for: .milliseconds(60))
                        activeCount.withLock { $0 -= 1 }
                    }
                }
            }
        }
        XCTAssertTrue(overlapDetected.withLock { $0 }, "Distinct ConnectionKeys must not block each other")
    }

    // MARK: - 7. ExternalEditSessionManager Rapid-Save Race & Transient Probe Preservation

    @MainActor
    func testExternalEditRapidSaveNoFalseConflictAndPreservesBaselineOnProbeError() async throws {
        let suite = "v36.extedit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomainAndPlist(forName: suite) }

        let initialContent = Data("v1\n".utf8)
        let remoteMetaV1 = ExternalEditSessionManager.RemoteFileMetadata(mtime: 1000, size: 3)
        let remoteMetaV2 = ExternalEditSessionManager.RemoteFileMetadata(mtime: 2000, size: 3)
        let remoteMetaV3 = ExternalEditSessionManager.RemoteFileMetadata(mtime: 3000, size: 3)

        let uploadCounter = OSAllocatedUnfairLock(initialState: 0)
        let probeCounter = OSAllocatedUnfairLock(initialState: 0)
        let currentRemoteMeta = OSAllocatedUnfairLock(initialState: remoteMetaV1)
        let enteredPostUpload1Probe = OSAllocatedUnfairLock(initialState: false)

        let manager = ExternalEditSessionManager(
            defaults: defaults,
            debounceDuration: .milliseconds(30),
            fallbackPollInterval: .seconds(30),
            downloadHandler: { _, localURL in
                try initialContent.write(to: localURL)
            },
            uploadHandler: { _, _ in
                let n = uploadCounter.withLock { c -> Int in c += 1; return c }
                currentRemoteMeta.withLock { $0 = (n == 1) ? remoteMetaV2 : remoteMetaV3 }
            },
            metadataProbeHandler: { _ in
                let call = probeCounter.withLock { c -> Int in c += 1; return c }
                // Call 1 = initial open probe, Call 2 = pre-upload #1 conflict check,
                // Call 3 = post-upload #1 baseline refresh probe (delay so Save #2 lands mid-probe!).
                if call == 3 {
                    enteredPostUpload1Probe.withLock { $0 = true }
                    try? await Task.sleep(for: .milliseconds(120))
                    return currentRemoteMeta.withLock { $0 }
                }
                // Call 4 = pre-upload #2 conflict check, Call 5 = post-upload #2 refresh probe (transient error).
                if call == 5 {
                    throw NSError(domain: "Probe", code: 1, userInfo: [NSLocalizedDescriptionKey: "transient timeout"])
                }
                return currentRemoteMeta.withLock { $0 }
            },
            openHandler: { _, _, _ in "TestEditor" }
        )
        defer { manager.stopAllSessions() }

        let editSession = try await manager.openInExternalEditor(
            tabID: nil,
            sessionName: "Prod",
            remotePath: "/etc/app.conf"
        )

        // Save #1 -> wait until post-upload #1 probe is in flight -> immediately fire rapid Save #2
        try Data("v2\n".utf8).write(to: editSession.localURL, options: .atomic)
        let reachedPostProbe1 = await waitUntilMain(timeout: 2.0) {
            enteredPostUpload1Probe.withLock { $0 }
        }
        XCTAssertTrue(reachedPostProbe1, "Upload #1 should enter post-upload metadata probe")
        try Data("v3\n".utf8).write(to: editSession.localURL, options: .atomic)

        let editID = editSession.id
        let bothUploaded = await waitUntilMain(timeout: 3.0) {
            let uploadsDone = uploadCounter.withLock { $0 } >= 2
            let currentStatus = manager.activeSessions.first(where: { $0.id == editID })?.status
            return uploadsDone && currentStatus == .synced
        }
        XCTAssertTrue(bothUploaded, "Both rapid saves should sync cleanly without false .conflict")
        let finalSession = try XCTUnwrap(manager.activeSessions.first(where: { $0.id == editID }))
        XCTAssertFalse(finalSession.status.isConflict)
        // Transient error on post-upload #2 probe (#5) must preserve prior baselineMetadata (remoteMetaV2) rather than wiping to nil!
        XCTAssertEqual(finalSession.baselineMetadata, remoteMetaV2)
    }

    // MARK: - 8. RemoteLogTailStreamer PTY `-tt` & Pipe EOF Drain

    func testRemoteLogTailSSHArgsIncludeTTYAndDoubleDash() {
        let session = Session(name: "LogHost", host: "10.0.0.7", port: 2200, username: "ops")
        let args = RemoteLogTailStreamer.buildSSHStreamArguments(
            session: session,
            authArgs: [],
            jumpArgs: [],
            controlArgs: [],
            tailCommand: "tail -n 500 -F -- '/var/log/syslog'",
            includeBatchMode: true
        )
        XCTAssertTrue(args.contains("-tt"), "Remote tail must request remote PTY (-tt) for HUP cleanup on quiet logs")
        guard let ddIdx = args.firstIndex(of: "--") else {
            XCTFail("Missing '--' before destination in RemoteLogTailStreamer SSH args")
            return
        }
        XCTAssertEqual(args[ddIdx + 1], "ops@10.0.0.7")
    }

    func testRemoteLogTailDrainsAllStdoutLinesToEOFBeforeCompletion() async throws {
        let stream = RemoteLogTailStreamer.makeProcessLineStreamForTesting(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "for i in $(seq 1 200); do echo \"line-$i\"; done"]
        )
        var collected = ""
        for try await chunk in stream {
            collected.append(chunk)
        }
        let lines = collected.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 200)
        XCTAssertEqual(lines.first, "line-1")
        XCTAssertEqual(lines.last, "line-200")
    }

    // MARK: - 9. SFTPRemoteOperations Duplicate & Symlink Builders

    func testSFTPDuplicateAndSymlinkCommandBuilders() {
        let dup = SFTPRemoteOperations.duplicateCommand(
            sourcePath: "/var/app/my 'config' 日志.yml",
            destinationPath: "/var/app/my 'config' 日志 (2).yml"
        )
        XCTAssertEqual(
            dup,
            "cp -a -- '/var/app/my '\\''config'\\'' 日志.yml' '/var/app/my '\\''config'\\'' 日志 (2).yml'"
        )

        let dupHome = SFTPRemoteOperations.duplicateCommand(sourcePath: "~/a.txt", destinationPath: "~/-dash.txt")
        XCTAssertEqual(dupHome, "cp -a -- \"$HOME\"/'a.txt' \"$HOME\"/'-dash.txt'")

        // Validation guards for duplicate
        XCTAssertNil(SFTPRemoteOperations.duplicateCommand(sourcePath: "", destinationPath: "/tmp/b"))
        XCTAssertNil(SFTPRemoteOperations.duplicateCommand(sourcePath: "/tmp/a", destinationPath: "/tmp/a"))
        XCTAssertNil(SFTPRemoteOperations.duplicateCommand(sourcePath: "/tmp/../etc/passwd", destinationPath: "/tmp/b"))
        XCTAssertNil(SFTPRemoteOperations.duplicateCommand(sourcePath: "/", destinationPath: "/tmp/b"))
        XCTAssertNil(SFTPRemoteOperations.duplicateCommand(sourcePath: "/tmp/a\nrm -rf /", destinationPath: "/tmp/b"))

        let sym = SFTPRemoteOperations.createSymlinkCommand(
            targetPath: "/opt/releases/v1.36 'prod'",
            linkPath: "/opt/current"
        )
        XCTAssertEqual(sym, "ln -s -- '/opt/releases/v1.36 '\\''prod'\\''' '/opt/current'")

        // Relative symlink target is allowed, while traversal in linkPath is rejected
        let relSym = SFTPRemoteOperations.createSymlinkCommand(targetPath: "../shared/env", linkPath: "/opt/app/.env")
        XCTAssertEqual(relSym, "ln -s -- '../shared/env' '/opt/app/.env'")
        XCTAssertNil(SFTPRemoteOperations.createSymlinkCommand(targetPath: "/opt/a", linkPath: "/opt/../evil"))
        XCTAssertNil(SFTPRemoteOperations.createSymlinkCommand(targetPath: "/opt/a", linkPath: "/"))
        XCTAssertNil(SFTPRemoteOperations.createSymlinkCommand(targetPath: "/opt/a\0b", linkPath: "/opt/link"))
    }

    // MARK: - 10. UserDefaults `.plist` Hygiene Helper

    func testUserDefaultsHygieneHelperUnlinksBackingPlist() throws {
        let suite = "com.apexterm.tests.v36.hygiene.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set("value", forKey: "probeKey")
        CFPreferencesAppSynchronize(suite as CFString)

        defaults.removePersistentDomainAndPlist(forName: suite)

        let plistURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(suite).plist", isDirectory: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plistURL.path), "Helper must unlink backing .plist file")
    }

    // MARK: - Helper

    @MainActor
    private func waitUntilMain(
        timeout: TimeInterval = 3.0,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }
}
