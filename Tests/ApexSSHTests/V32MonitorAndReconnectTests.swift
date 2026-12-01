import XCTest
import AppKit
import SwiftUI
import os
@testable import ApexCore
@testable import ApexSSH
@testable import ApexUI

final class V32MonitorAndReconnectTests: XCTestCase {

    // MARK: - TC-V32-06: Network/Sleep Suspension, Staggered Reconnect & Sanitized tmux Attach

    func testTC_V32_06_NetworkSleepSuspensionStaggeredDelayAndSanitizedTmux() async throws {
        // 1. Staggered reconnect delays strictly separate tab slots to prevent thundering herd
        let d0 = NetworkWakeMonitor.staggeredReconnectDelay(slot: 0, attempt: 0, randomUnit: { 1.0 })
        let d1 = NetworkWakeMonitor.staggeredReconnectDelay(slot: 1, attempt: 0, randomUnit: { 0.0 })
        let d2 = NetworkWakeMonitor.staggeredReconnectDelay(slot: 2, attempt: 0, randomUnit: { 0.0 })
        XCTAssertLessThan(d0, d1, "Slot 1 must remain staggered after Slot 0 even under worst-case jitter")
        XCTAssertLessThan(d1, d2, "Slot 2 must be staggered after Slot 1")

        // Exponential backoff increases across attempts
        let attempt0 = NetworkWakeMonitor.staggeredReconnectDelay(slot: 0, attempt: 0, randomUnit: { 0.0 })
        let attempt2 = NetworkWakeMonitor.staggeredReconnectDelay(slot: 0, attempt: 2, randomUnit: { 0.0 })
        XCTAssertGreaterThan(attempt2, attempt0)

        // 2. Offline / Sleep states must NEVER consume reconnect attempts
        let monitor = NetworkWakeMonitor(startMonitoring: false, initialNetworkAvailable: false, initialSystemSleeping: false)
        XCTAssertFalse(NativeSSHSession.shouldConsumeReconnectAttempt(monitorState: monitor.currentState))

        let session = Session(name: "prod-web", host: "10.0.1.10", port: 22, username: "ops")
        let connectInvocations = OSAllocatedUnfairLock(initialState: 0)
        let reconnectedExp = expectation(description: "Self-healing reconnect fired after network/wake recovery")

        let client = NativeSSHSession(
            session: session,
            distributionChannel: .direct,
            networkWakeMonitor: monitor,
            reconnectSlot: 1,
            autoSelfHealEnabled: true,
            maxAutoReconnectAttempts: 5,
            tmuxSessionName: "prod_main-1.0",
            reconnectDelayCalculator: { _, _ in 0.02 }
        )
        client.autoReconnectConnectAction = {
            let count = connectInvocations.withLock { c -> Int in
                c += 1
                return c
            }
            if count == 1 {
                reconnectedExp.fulfill()
            }
        }

        // Trigger self-healing while network is offline -> suspended, 0 attempts consumed
        client.scheduleSelfHealingReconnectIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(client.isSuspendedWaitingForNetworkOrWake)
        XCTAssertEqual(client.reconnectAttemptsUsed, 0, "Offline suspension must NOT consume retry attempts")
        XCTAssertEqual(connectInvocations.withLock { $0 }, 0)

        // Transition into system sleep while still offline -> still 0 attempts consumed
        monitor.simulateSystemWillSleep()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(client.reconnectAttemptsUsed, 0, "Sleep must NOT consume retry attempts")

        // Network returns while system is still sleeping -> must stay suspended until wake!
        monitor.simulateNetworkPath(isAvailable: true, interfaceSignature: "en0:wifi")
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(client.isSuspendedWaitingForNetworkOrWake)
        XCTAssertEqual(client.reconnectAttemptsUsed, 0)
        XCTAssertEqual(connectInvocations.withLock { $0 }, 0)

        // System wakes up -> staggered self-heal runs and resets counter on success
        monitor.simulateSystemDidWake()
        await fulfillment(of: [reconnectedExp], timeout: 2.0)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(connectInvocations.withLock { $0 }, 1)
        XCTAssertEqual(client.reconnectAttemptsUsed, 0)
        XCTAssertFalse(client.isSuspendedWaitingForNetworkOrWake)
        await client.disconnect()

        // 3. tmuxSessionName strict sanitization against command injection
        XCTAssertEqual(NativeSSHSession.sanitizeTmuxSessionName("  ops_prod-01.main  "), "ops_prod-01.main")
        XCTAssertNil(NativeSSHSession.sanitizeTmuxSessionName("main; rm -rf /"))
        XCTAssertNil(NativeSSHSession.sanitizeTmuxSessionName("main && id"))
        XCTAssertNil(NativeSSHSession.sanitizeTmuxSessionName("$(whoami)"))
        XCTAssertNil(NativeSSHSession.sanitizeTmuxSessionName("-oProxyCommand=bad"))
        XCTAssertNil(NativeSSHSession.sanitizeTmuxSessionName(".hidden"))
        XCTAssertNil(NativeSSHSession.sanitizeTmuxSessionName("   "))

        let tmuxCmd = NativeSSHSession.tmuxAttachCommand(sessionName: "ops_prod-01")
        XCTAssertNotNil(tmuxCmd)
        XCTAssertTrue(tmuxCmd?.contains("tmux new -As ops_prod-01") == true)
        XCTAssertNil(NativeSSHSession.tmuxAttachCommand(sessionName: "bad;id"))

        let args = client.interactiveSSHArguments(logPath: "/tmp/test.log", connectTimeout: 10, isReconnect: true)
        XCTAssertTrue(args.last?.contains("tmux new -As prod_main-1.0") == true)
    }

    // MARK: - TC-V32-07: Static/Dynamic Separation, Persistent Single-Stream Framing & Anti-Orphan Broken Pipe

    func testTC_V32_07_PersistentStreamFramingAndBrokenPipeAntiOrphan() async throws {
        // 1. Static vs dynamic separation
        XCTAssertTrue(AgentlessMonitor.staticProbeCommand.contains("LC_ALL=C"))
        XCTAssertTrue(AgentlessMonitor.staticProbeCommand.contains("---OS---"))
        XCTAssertTrue(AgentlessMonitor.staticProbeCommand.contains("---CPUMODEL---"))
        XCTAssertFalse(AgentlessMonitor.dynamicLinuxProbeSnippet.contains("/proc/cpuinfo"))
        XCTAssertFalse(AgentlessMonitor.dynamicLinuxProbeSnippet.contains("lsblk"))
        XCTAssertFalse(AgentlessMonitor.dynamicMacOSProbeSnippet.contains("diskutil"))

        let staticRaw = """
        ---OS---
        Linux
        aarch64
        Ubuntu 24.04.1 LTS
        ---CORES---
        16
        ---CPUMODEL---
        AWS Graviton4
        ---DISKTYPE---
        NVMe SSD
        ---GPUMODEL---
        NVIDIA L4
        """
        let staticInfo = AgentlessMonitor.parseStaticHostInfo(staticRaw)
        XCTAssertEqual(staticInfo.osName, "Ubuntu 24.04.1 LTS")
        XCTAssertEqual(staticInfo.architecture, "aarch64")
        XCTAssertEqual(staticInfo.cpuCores, 16)
        XCTAssertEqual(staticInfo.cpuModel, "AWS Graviton4")
        XCTAssertEqual(staticInfo.diskType, "NVMe SSD")
        XCTAssertTrue(staticInfo.isSSD)
        XCTAssertEqual(staticInfo.gpuModel, "NVIDIA L4")

        // 2. Persistent stream probe generation & broken-pipe anti-orphan guards
        let streamCmd = AgentlessMonitor.persistentStreamProbeCommand(intervalSeconds: 2)
        XCTAssertTrue(streamCmd.contains("LC_ALL=C"))
        XCTAssertTrue(streamCmd.contains("trap 'exit 0' PIPE INT TERM HUP"))
        XCTAssertTrue(streamCmd.contains(AgentlessMonitor.frameStartMarker))
        XCTAssertTrue(streamCmd.contains(AgentlessMonitor.frameEndMarker))
        XCTAssertTrue(streamCmd.contains("|| exit 0"))

        // 3. Real POSIX broken-pipe test: spawn /bin/sh running the persistent stream, close read end, verify rapid exit 0
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", AgentlessMonitor.persistentStreamProbeCommand(intervalSeconds: 1)]
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()

        // Read first frame start/end then immediately close stdout read end to simulate SSH disconnect
        var received = Data()
        let readDeadline = Date().addingTimeInterval(3.0)
        while Date() < readDeadline {
            if let chunk = try? pipe.fileHandleForReading.read(upToCount: 4096), !chunk.isEmpty {
                received.append(chunk)
                if let str = String(data: received, encoding: .utf8),
                   str.contains(AgentlessMonitor.frameEndMarker) {
                    break
                }
            }
        }
        try? pipe.fileHandleForReading.close()
        try? pipe.fileHandleForWriting.close()

        let exitDeadline = Date().addingTimeInterval(2.5)
        while process.isRunning && Date() < exitDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            XCTFail("Persistent stream remote shell did not exit promptly after stdout pipe broke")
        }

        // 4. Chunked frame reassembly
        var decoder = AgentlessMonitor.AgentlessFrameDecoder()
        let firstText = try XCTUnwrap(String(data: received, encoding: .utf8))
        let mid = firstText.index(firstText.startIndex, offsetBy: firstText.count / 2)
        let part1 = String(firstText[..<mid])
        let part2 = String(firstText[mid...])
        XCTAssertTrue(decoder.append(part1).isEmpty)
        let extracted = decoder.append(part2)
        XCTAssertEqual(extracted.count, 1)
    }

    // MARK: - TC-V32-08: Multi-Mount DF, Diskstats IO, Optional GPU & Benchmark 5 (>= 8k/s)

    func testTC_V32_08_MultiMountDiskIOGPUAndBenchmark5Throughput() async throws {
        let monitor = AgentlessMonitor()
        var cpu: AgentlessMonitor.CpuTickState? = AgentlessMonitor.CpuTickState(idle: 800_000, total: 900_000)
        var net: AgentlessMonitor.NetTickState? = AgentlessMonitor.NetTickState(
            rx: 1_000_000,
            tx: 500_000,
            timestamp: Date().addingTimeInterval(-2.0),
            remoteUptime: 1000.0
        )
        var diskIO: AgentlessMonitor.DiskIOTickState? = AgentlessMonitor.DiskIOTickState(
            sectorsRead: 10_000,
            sectorsWritten: 20_000,
            readsCompleted: 500,
            writesCompleted: 800,
            timestamp: Date().addingTimeInterval(-2.0),
            remoteUptime: 1000.0,
            deviceCount: 2
        )

        let staticInfo = StaticHostInfo(
            osName: "Debian 12",
            architecture: "x86_64",
            cpuCores: 64,
            cpuModel: "AMD EPYC 9554",
            diskType: "NVMe SSD",
            isSSD: true
        )

        var lines = ["cpu  50000 2000 40000 900000 1000 500 200 0 0 0"]
        for c in 0..<64 {
            lines.append("cpu\(c) 800 30 600 14000 15 8 3 0 0 0")
        }
        lines.append("""
        MemTotal:      131072000 kB
        MemFree:        32000000 kB
        MemAvailable:  90000000 kB
        Buffers:         2000000 kB
        Cached:         40000000 kB
        SwapTotal:       4194304 kB
        SwapFree:        4000000 kB
        eth0: 5000000 3500 0 0 0 0 0 0 2500000 1800 0 0 0 0 0 0
        ---DISKSTATS---
           7       0 loop0 0 0 0 0 0 0 0 0 0 0 0
         259       0 nvme0n1 1500 0 18000 120 1800 0 28000 180 0 200 300
         259       1 nvme0n1p1 1500 0 18000 120 1800 0 28000 180 0 200 300
           8       0 sda 200 0 4000 10 100 0 8000 20 0 30 30
        ---DF---
        Filesystem     Type     1024-blocks      Used Available Capacity Mounted on
        udev           devtmpfs     8000000         0   8000000       0% /dev
        tmpfs          tmpfs        1600000      2048   1597952       1% /run
        /dev/nvme0n1p1 ext4       104857600  41943040  62914560      40% /
        overlay        overlay    104857600  41943040  62914560      40% /var/lib/docker/overlay2/abc/merged
        /dev/sda1      xfs       1048576000 524288000 524288000      50% /data
        squashfs       squashfs      131072    131072         0     100% /snap/core/1
        ---UPTIME---
        1002.00 55296000.00
        ---LOAD---
        1.25 0.95 0.72 2/850 12345
        ---GPU---
        0, NVIDIA A100-SXM4-40GB, 42, 12450, 40960, 58, 165.40
        1, NVIDIA A100-SXM4-40GB, 15, 2048, 40960, [N/A], [N/A]
        """)
        let sample = lines.joined(separator: "\n")

        let snap = monitor.parseLinuxOutput(
            sample,
            prevCpu: &cpu,
            prevNet: &net,
            prevDiskIO: &diskIO,
            staticInfo: staticInfo
        )

        // Multi-mount disks filtered properly (only `/` and `/data`)
        XCTAssertEqual(snap.disks.map(\.mountPoint), ["/", "/data"])
        XCTAssertEqual(snap.diskMountPoint, "/")
        XCTAssertEqual(snap.diskTotalBytes, 104_857_600 * 1024)
        XCTAssertEqual(snap.disks[1].totalBytes, 1_048_576_000 * 1024)

        // Diskstats whole-disk delta (nvme0n1 + sda, avoiding double-counting nvme0n1p1 & loop0)
        // deltaSecRead = (18000 + 4000) - 10000 = 12000 sectors = 6,144,000 bytes over 2.0s => 3,072,000 B/s
        // deltaSecWritten = (28000 + 8000) - 20000 = 16000 sectors = 8,192,000 bytes over 2.0s => 4,096,000 B/s
        let parsedIO = try XCTUnwrap(snap.diskIO)
        XCTAssertEqual(parsedIO.deviceCount, 2)
        XCTAssertEqual(parsedIO.readBytesPerSec, 3_072_000, accuracy: 1.0)
        XCTAssertEqual(parsedIO.writeBytesPerSec, 4_096_000, accuracy: 1.0)
        XCTAssertEqual(parsedIO.readIOPS, 600.0, accuracy: 0.1)
        XCTAssertEqual(parsedIO.writeIOPS, 550.0, accuracy: 0.1)

        // Optional GPU parsing (handles [N/A] gracefully)
        let gpus = try XCTUnwrap(snap.gpus)
        XCTAssertEqual(gpus.count, 2)
        XCTAssertEqual(gpus[0].name, "NVIDIA A100-SXM4-40GB")
        XCTAssertEqual(gpus[0].utilizationPercent, 42.0, accuracy: 0.1)
        XCTAssertEqual(gpus[0].temperatureCelsius ?? -1, 58.0, accuracy: 0.1)
        XCTAssertNil(gpus[1].temperatureCelsius)
        XCTAssertNil(gpus[1].powerDrawWatts)

        // Backward-compatible Codable decoding of legacy JSON lacking new fields
        let legacyJSON = """
        {
          "id": "\(UUID().uuidString)",
          "timestamp": 0,
          "cpuUsagePercent": 12.5,
          "cpuCores": 4,
          "cpuModel": "Xeon",
          "memoryTotalBytes": 8589934592,
          "memoryUsedBytes": 2147483648,
          "memoryCachedBytes": 1073741824,
          "swapTotalBytes": 0,
          "swapUsedBytes": 0,
          "networkRxBytesPerSec": 1024,
          "networkTxBytesPerSec": 512,
          "diskTotalBytes": 107374182400,
          "diskUsedBytes": 53687091200,
          "diskDevice": "/dev/vda1",
          "diskMountPoint": "/",
          "diskType": "SSD",
          "isSSD": true,
          "disks": [],
          "loadAvg1m": 0.5,
          "loadAvg5m": 0.4,
          "loadAvg15m": 0.3,
          "uptimeSeconds": 3600,
          "topProcesses": []
        }
        """
        let decodedLegacy = try JSONDecoder().decode(ServerMetricsSnapshot.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decodedLegacy.diskIO)
        XCTAssertNil(decodedLegacy.gpus)
        XCTAssertNil(decodedLegacy.osName)

        // Benchmark 5 Gate (>= 8,000 parses/sec even with 64 cores + multi-mount + diskstats + GPU)
        let iterations = 2000
        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<iterations {
            _ = monitor.parseLinuxOutput(
                sample,
                prevCpu: &cpu,
                prevNet: &net,
                prevDiskIO: &diskIO,
                staticInfo: staticInfo
            )
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        let parsesPerSec = Double(iterations) / elapsed
        XCTAssertGreaterThanOrEqual(parsesPerSec, 8_000.0, "Benchmark 5 must stay >= 8,000 parses/sec (got \(Int(parsesPerSec))/s)")

        // Render MetricDetailView with and without extended fields on MainActor
        await MainActor.run {
            let history = ObservableMetricsHistory()
            history.append(snap)
            let detailWithExtras = MetricDetailView(
                historyStore: history,
                monitoringEnabled: true,
                connectionActive: true,
                connectionConnecting: false
            )
            let host = NSHostingView(rootView: detailWithExtras.frame(width: 416).apexTheme())
            host.frame = NSRect(x: 0, y: 0, width: 416, height: 800)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 100)

            let minimalHistory = ObservableMetricsHistory()
            minimalHistory.append(decodedLegacy)
            let detailMinimal = MetricDetailView(
                historyStore: minimalHistory,
                monitoringEnabled: true,
                connectionActive: true,
                connectionConnecting: false
            )
            let minimalHost = NSHostingView(rootView: detailMinimal.frame(width: 416).apexTheme())
            minimalHost.frame = NSRect(x: 0, y: 0, width: 416, height: 800)
            minimalHost.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(minimalHost.fittingSize.height, 100)
            XCTAssertGreaterThan(host.fittingSize.height, minimalHost.fittingSize.height)
        }
    }

    // MARK: - TC-V32-09: RemoteLogTailStreamer Incremental Filtering & Debounce Cache

    @MainActor
    func testTC_V32_09_RemoteLogTailIncrementalFilteringAndDebounce() async throws {
        let streamer = RemoteLogTailStreamer(
            remotePath: "/var/log/app.log",
            maxLines: 10_000,
            filterDebounceNanoseconds: 60_000_000
        )

        for i in 0..<10_000 {
            let tag = (i % 100 == 0) ? "[ERROR]" : "[INFO]"
            streamer.appendLine("\(tag) request sequence=\(i) latency=12ms")
        }
        XCTAssertEqual(streamer.lines.count, 10_000)

        // Rapid filter updates collapse into 1 debounced full rebuild
        streamer.isRegexFilter = true
        streamer.filterQuery = #"\[ERR"#
        streamer.filterQuery = #"\[ERROR"#
        streamer.filterQuery = #"\[ERROR\] request sequence=(9[0-9]{3})"#
        let buildsBeforeDebounce = streamer.fullFilterRebuildCount
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(streamer.fullFilterRebuildCount - buildsBeforeDebounce, 1, "Rapid filter changes must debounce into a single rebuild")
        XCTAssertEqual(streamer.filteredLines.count, 10)

        // Repeated reads during UI redraws are O(1) cached hits (no extra full rebuilds)
        let readStart = CFAbsoluteTimeGetCurrent()
        for _ in 0..<1_000 {
            _ = streamer.filteredLines
        }
        let readElapsed = CFAbsoluteTimeGetCurrent() - readStart
        XCTAssertLessThan(readElapsed, 0.05)
        XCTAssertEqual(streamer.fullFilterRebuildCount - buildsBeforeDebounce, 1)

        // Appending 500 new lines (evicting 500 oldest) filters ONLY the 500 new lines incrementally
        let rebuildsBeforeAppend = streamer.fullFilterRebuildCount
        let incBeforeAppend = streamer.incrementalFilteredLineCount
        for i in 10_000..<10_500 {
            let tag = (i % 100 == 0) ? "[ERROR]" : "[INFO]"
            streamer.appendLine("\(tag) request sequence=\(i) latency=9ms")
        }
        XCTAssertEqual(streamer.fullFilterRebuildCount, rebuildsBeforeAppend, "New log lines must NEVER trigger a full-buffer rebuild")
        XCTAssertEqual(streamer.incrementalFilteredLineCount - incBeforeAppend, 500)
        // Expected: sequence 9000..9900 (10) minus evicted 0..499 (0), wait: 9000..9900 still in 500..10499; regex matches 9xxx (10 lines)
        XCTAssertEqual(streamer.filteredLines.count, 10)
    }

    // MARK: - TC-V32-18: H1 Jump Chain Never Silently Dropped on Timeout or Missing Hop

    func testTC_V32_18_JumpChainNeverSilentlyDroppedOnTimeout() async throws {
        let bastion = Session(name: "bastion", host: "bastion.internal", port: 2222, username: "jump")
        let target = Session(
            name: "private-db",
            host: "10.99.0.5",
            port: 22,
            username: "dba",
            jumpServerChain: [bastion.id]
        )

        // 1. Slow/stalled MainActor or provider exceeding jumpResolutionTimeout must throw .timedOut and fail connect()
        let stalledClient = NativeSSHSession(
            session: target,
            distributionChannel: .direct,
            jumpSessionsProvider: {
                try await Task.sleep(for: .milliseconds(300))
                return [bastion, target]
            },
            jumpResolutionTimeout: .milliseconds(40)
        )

        do {
            _ = try await stalledClient.ensureJumpChainResolved()
            XCTFail("Timed-out jump chain resolution must throw instead of silently returning []")
        } catch let err as NativeSSHSession.JumpChainResolutionError {
            XCTAssertEqual(err, .timedOut)
        }

        do {
            try await stalledClient.connect()
            XCTFail("connect() must fail closed when jump chain resolution times out")
        } catch let err as NativeSSHSession.JumpChainResolutionError {
            XCTAssertEqual(err, .timedOut)
        }
        if case .failed(let message) = stalledClient.connectionState {
            XCTAssertTrue(message.contains("跳板机"), "Expected jump chain failure message, got: \(message)")
        } else {
            XCTFail("Expected .failed state on jump chain timeout, got: \(stalledClient.connectionState)")
        }
        XCTAssertTrue(stalledClient.jumpServerArgs().isEmpty, "Must not have resolved hops when blocked")

        // 2. Missing jump host must also fail closed (never downgrade to direct connection)
        let missingHopClient = NativeSSHSession(
            session: target,
            distributionChannel: .direct,
            availableSessions: [target]
        )
        do {
            try await missingHopClient.connect()
            XCTFail("Missing jump host must block direct connection")
        } catch let err as NativeSSHSession.JumpChainResolutionError {
            XCTAssertEqual(err, .missingJumpHosts([bastion.id]))
        }

        // 3. Valid jump chain resolves cleanly
        let validClient = NativeSSHSession(
            session: target,
            distributionChannel: .direct,
            jumpSessionsProvider: { [bastion, target] },
            jumpResolutionTimeout: .seconds(2)
        )
        let hops = try await validClient.ensureJumpChainResolved()
        XCTAssertEqual(hops.map(\.id), [bastion.id])
        XCTAssertEqual(validClient.jumpServerArgs(), ["-J", "jump@bastion.internal:2222"])
    }

    // MARK: - H4: SFTPFilePromiseProvider Drag Cancellation & TransferDrawer Sync

    @MainActor
    func testH4_SFTPFilePromiseCancelSynchronizesWithTransferManager() async throws {
        TransferManager.shared.cancelAllTasks()
        TransferManager.shared.clearCompleted()
        defer {
            TransferManager.shared.cancelAllTasks()
            TransferManager.shared.clearCompleted()
        }

        let session = Session(name: "SFTPNode", host: "10.0.0.42", username: "ops")
        let mock = MockSSHSession(session: session)
        let startedExp = expectation(description: "Promised download started")
        let downloadCancelled = OSAllocatedUnfairLock(initialState: false)
        mock.customDownloadHandler = { _, _, _ in
            await MainActor.run { startedExp.fulfill() }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(15))
            }
            downloadCancelled.withLock { $0 = true }
            throw CancellationError()
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("v32-promise-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let item = SFTPItem(name: "backup.sql.gz", path: "/srv/backup.sql.gz", isDirectory: false, size: 10_485_760)
        let finishExp = expectation(description: "Promise finished callback")
        let completionExp = expectation(description: "Promise completionHandler invoked")
        let promiseErrorBox = OSAllocatedUnfairLock<Error?>(initialState: nil)

        let provider = SFTPDragExportHelper.makeFilePromiseProvider(
            for: item,
            session: mock,
            onPromiseFinished: {
                finishExp.fulfill()
            }
        )
        let delegate = try XCTUnwrap(provider.delegate)
        let dest = tempDir.appendingPathComponent("backup.sql.gz")

        delegate.filePromiseProvider(provider, writePromiseTo: dest) { error in
            promiseErrorBox.withLock { $0 = error }
            completionExp.fulfill()
        }

        await fulfillment(of: [startedExp], timeout: 3.0)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(TransferManager.shared.tasks.first(where: { $0.id == provider.transferTaskId })?.status, .transferring)

        // Cancel drag export via SFTPFilePromiseProvider -> cancels download & marks TransferManager .cancelled
        provider.cancelExport()

        await fulfillment(of: [completionExp, finishExp], timeout: 3.0)
        XCTAssertTrue(downloadCancelled.withLock { $0 })
        XCTAssertTrue(promiseErrorBox.withLock { $0 is CancellationError })
        XCTAssertEqual(TransferManager.shared.tasks.first(where: { $0.id == provider.transferTaskId })?.status, .cancelled)
    }
}
