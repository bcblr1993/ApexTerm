import XCTest
import Foundation
import Combine
import SwiftUI
import os
@testable import ApexCore
@testable import ApexSSH
@testable import ApexTerminal
@testable import ApexUI

/// Comprehensive regression suite covering every runtime-log, security, leak, concurrency,
/// terminal-engine, and UI/button defect identified in the v1.39.4 full quality audit.
final class V39QualityAuditRegressionTests: XCTestCase {

    // MARK: - TC-QA-01: Env-based sshpass (Zero plaintext secret in process argv)

    func testTC01_NativeSSHSessionUsesEnvSSHPassAndPrepareStoreCommandAcceptsDashE() throws {
        let pwSession = Session(
            name: "pw-node",
            host: "example.test",
            port: 22,
            username: "ops",
            authMethod: .password(keychainRef: "pw-ref")
        )
        let pwClient = NativeSSHSession(session: pwSession, distributionChannel: .direct)
        let pwArgs = pwClient.sshpassEnvArguments(tool: "/usr/bin/ssh")
        XCTAssertEqual(pwArgs, ["-e", "/usr/bin/ssh"])
        XCTAssertFalse(pwArgs.contains("-p"))

        let keySession = Session(
            name: "key-node",
            host: "example.test",
            port: 22,
            username: "ops",
            authMethod: .privateKey(keychainRef: "/tmp/id_ed25519", passphraseRef: "pp-ref")
        )
        let keyClient = NativeSSHSession(session: keySession, distributionChannel: .direct)
        let keyArgs = keyClient.sshpassEnvArguments(tool: "/usr/bin/scp")
        XCTAssertEqual(keyArgs, ["-e", "-P", "passphrase", "/usr/bin/scp"])

        let env = NativeSSHSession.processEnvironment(withSSHPass: "super-secret-value")
        XCTAssertEqual(env["SSHPASS"], "super-secret-value")

        let ptyEnv = NativeSSHSession.ptyEnvironment(
            terminalType: .xterm256Color,
            inherited: ["PATH": "/usr/bin", "SSHPASS": "stale"],
            grantsPath: nil,
            sshpassSecret: "fresh-secret"
        )
        XCTAssertTrue(ptyEnv.contains("SSHPASS=fresh-secret"))
        XCTAssertFalse(ptyEnv.contains("SSHPASS=stale"))

        // Verify App Store bridge prepareStoreCommand seamlessly handles `-e` sshpass arguments
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("qa-bridge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fakeBridge = tmpDir.appendingPathComponent("ApexSSHBridge")
        try "#!/bin/sh\nexit 0\n".write(to: fakeBridge, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBridge.path)

        let storeClient = NativeSSHSession(
            session: pwSession,
            distributionChannel: .appStore,
            bridgeExecutableURL: fakeBridge,
            sandboxHomeURL: tmpDir,
            sandboxTemporaryURL: tmpDir
        )
        storeClient.setExplicitPassword("store-secret-123")
        if let sshpassBin = storeClient.sshpassExecutablePath {
            let prepared = try storeClient.prepareStoreCommand(
                binaryPath: sshpassBin,
                arguments: storeClient.sshpassEnvArguments(tool: "/usr/bin/ssh") + ["-p", "22", "--", "ops@example.test"],
                accesses: []
            )
            XCTAssertNotNil(prepared)
            XCTAssertEqual(prepared?.hasAuthentication, true)
            XCTAssertEqual(prepared?.arguments.prefix(2), ["--tool", "ssh"])
            prepared?.grants.close()
        }
    }

    // MARK: - TC-QA-02: SFTPSyncBackend resolves bundled sshpass in Contents/MacOS

    func testTC02_SFTPSyncBackendResolvesBundledSSHPassInContentsMacOSFirst() throws {
        let tmpBundle = FileManager.default.temporaryDirectory.appendingPathComponent("FakeAetherTerm-\(UUID().uuidString).app", isDirectory: true)
        let macosDir = tmpBundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let resDir = tmpBundle.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: macosDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpBundle) }

        let macosSSHPass = macosDir.appendingPathComponent("sshpass")
        let resSSHPass = resDir.appendingPathComponent("sshpass")
        try "#!/bin/sh\n".write(to: macosSSHPass, atomically: true, encoding: .utf8)
        try "#!/bin/sh\n".write(to: resSSHPass, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: macosSSHPass.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: resSSHPass.path)

        let resolved = SFTPSyncBackend.resolveBundledOrSystemSSHPass(
            bundleURL: tmpBundle,
            executableURL: macosDir.appendingPathComponent("ApexTerm"),
            resourceURL: resDir,
            includeSystemPaths: false
        )
        XCTAssertEqual(resolved, macosSSHPass.path)
    }

    // MARK: - TC-QA-03: lastLatencyMs publishes outside stateLock (Zero NSLock re-entrancy deadlock)

    func testTC03_NativeSSHSessionLastLatencyMsPublishesOutsideStateLockWithoutDeadlock() {
        let session = Session(name: "rtt-node", host: "example.test", port: 22, username: "ops")
        let client = NativeSSHSession(session: session, distributionChannel: .direct)

        var observedLatencies: [Int?] = []
        var observedStates: [SSHConnectionState] = []
        let cancellable = client.$lastLatencyMs.dropFirst().sink { ms in
            // Reading `connectionState` acquires `stateLock` — previously this deadlocked!
            observedStates.append(client.connectionState)
            observedLatencies.append(ms)
        }
        defer { cancellable.cancel() }

        client.recordLatencySample(ms: 37)
        client.recordLatencySample(ms: 0)

        XCTAssertEqual(observedLatencies, [37, 1])
        XCTAssertEqual(observedStates, [.disconnected, .disconnected])
        XCTAssertEqual(client.lastLatencyMs, 1)
    }

    // MARK: - TC-QA-04: Stale apx-conn-*.log and apx-tun-* artifact cleanup

    func testTC04_CleanupStaleConnectionLogsAndTunnelArtifactsRemovesOnlyStaleMatches() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qa-stale-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let oldConnLog = dir.appendingPathComponent("apx-conn-old.log")
        let oldTunLog = dir.appendingPathComponent("apx-tun-old.log")
        let oldTunPw = dir.appendingPathComponent("apx-tun-pw-old")
        let unrelated = dir.appendingPathComponent("keep-me.log")

        for u in [oldConnLog, oldTunLog, oldTunPw, unrelated] {
            try "data".write(to: u, atomically: true, encoding: .utf8)
        }

        NativeSSHSession.cleanupStaleConnectionLogs(in: dir, olderThan: 0)
        SSHTunnelManager.cleanupStaleTunnelArtifacts(in: dir, olderThan: 0)

        XCTAssertFalse(FileManager.default.fileExists(atPath: oldConnLog.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldTunLog.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldTunPw.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    }

    // MARK: - TC-QA-05: UpdateManager stale staging directory cleanup

    func testTC05_UpdateManagerCleansStaleStagingDirsWhilePreservingActiveAndUnrelated() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qa-upd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let staleStaging = dir.appendingPathComponent("ApexTerm_Staging_OLD", isDirectory: true)
        let activeStaging = dir.appendingPathComponent("ApexTerm_Staging_ACTIVE", isDirectory: true)
        let activeApp = activeStaging.appendingPathComponent("AetherTerm.app", isDirectory: true)
        let staleScript = dir.appendingPathComponent("apexterm_relaunch_OLD.sh")
        let keepFile = dir.appendingPathComponent("user-file.txt")

        try FileManager.default.createDirectory(at: staleStaging, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: activeApp, withIntermediateDirectories: true)
        try "#!/bin/bash\n".write(to: staleScript, atomically: true, encoding: .utf8)
        try "keep".write(to: keepFile, atomically: true, encoding: .utf8)

        UpdateManager.cleanupStaleStagingDirectories(in: dir, excluding: activeApp)

        XCTAssertFalse(FileManager.default.fileExists(atPath: staleStaging.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleScript.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeApp.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepFile.path))
    }

    // MARK: - TC-QA-06: SSHControlMasterPool synchronous closeAll

    func testTC06_SSHControlMasterPoolCloseAllSynchronousDrainsImmediately() {
        let tornDownSockets = OSAllocatedUnfairLock<[String]>(initialState: [])
        let pool = SSHControlMasterPool(teardownHandler: { socketPath, _, _, _, _, _, _ in
            tornDownSockets.withLock { $0.append(socketPath) }
        })
        let s1 = Session(name: "s1", host: "host1.test", port: 22, username: "ops")
        let s2 = Session(name: "s2", host: "host2.test", port: 22, username: "ops")
        let l1 = pool.acquireSocket(for: s1)
        let l2 = pool.acquireSocket(for: s2)
        XCTAssertEqual(pool.activeSocketCount, 2)

        pool.closeAll(synchronous: true)
        XCTAssertEqual(pool.activeSocketCount, 0)
        XCTAssertEqual(Set(tornDownSockets.withLock { $0 }), Set([l1.socketPath, l2.socketPath]))
    }

    // MARK: - TC-QA-07: SFTPFolderCompareViewModel invokes onComplete even after sheet dismisses

    @MainActor
    func testTC07_SFTPFolderCompareOnCompleteFiresAfterViewModelDeallocation() async throws {
        let localDir = FileManager.default.temporaryDirectory.appendingPathComponent("qa-cmp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: localDir) }
        let localFile = localDir.appendingPathComponent("hello.txt")
        try "hello world".write(to: localFile, atomically: true, encoding: .utf8)

        let session = Session(name: "cmp-host", host: "example.test", username: "ops")
        let mock = MockSSHSession(session: session)
        try await mock.connect()
        mock.customUploadHandler = { _, _, progress in
            try await Task.sleep(nanoseconds: 50_000_000)
            progress(1.0)
        }

        let transferManager = TransferManager(maxConcurrentTransfers: 1)
        let completionExp = expectation(description: "onComplete fires after ViewModel is released")
        var receivedSnapshot: SFTPBatchTracker.Snapshot?

        do {
            let vm = SFTPFolderCompareViewModel(
                initialLocalPath: localDir.path,
                remotePath: "/remote",
                remoteItems: []
            )
            vm.reloadLocalAndCompare()
            XCTAssertFalse(vm.entries.isEmpty)
            let count = vm.enqueueSelectedTransfers(
                session: mock,
                transferManager: transferManager,
                tabID: UUID()
            ) { snapshot in
                receivedSnapshot = snapshot
                completionExp.fulfill()
            }
            XCTAssertEqual(count, 1)
            // `vm` goes out of scope immediately here, mirroring `dismiss()` in SFTPFolderCompareSheet.startSync().
        }

        await fulfillment(of: [completionExp], timeout: 3.0)
        XCTAssertEqual(receivedSnapshot?.succeeded, 1)
        XCTAssertEqual(receivedSnapshot?.failed, 0)
    }

    // MARK: - TC-QA-08: BroadcastBar trimmed-empty & zero-target validation

    @MainActor
    func testTC08_BroadcastBarValidationRejectsWhitespaceAndZeroTargets() {
        XCTAssertFalse(BroadcastBar.canSubmitBroadcast(text: "", targetCount: 2))
        XCTAssertFalse(BroadcastBar.canSubmitBroadcast(text: "   \t\n ", targetCount: 2))
        XCTAssertFalse(BroadcastBar.canSubmitBroadcast(text: "uptime", targetCount: 0))
        XCTAssertTrue(BroadcastBar.canSubmitBroadcast(text: "uptime", targetCount: 1))
    }

    // MARK: - TC-QA-09: iCloudSync preserves mid-flight non-session edits and deletions

    @MainActor
    func testTC09_iCloudSyncPreservesMidFlightNonSessionEditsAndDeletions() async throws {
        final class DelayedWriteBackend: CloudStorageBackend, @unchecked Sendable {
            private let lock = NSLock()
            private var stored: Data?
            var onBeforeWrite: (@Sendable () -> Void)?
            func isCloudAvailable() -> Bool { true }
            func readPayloadData() throws -> Data? { lock.withLock { stored } }
            func writePayloadData(_ data: Data) throws {
                lock.withLock { stored = data }
            }
            func writePayloadDataAsync(_ data: Data) async throws {
                onBeforeWrite?()
                try writePayloadData(data)
            }
            func removePayloadData() throws { lock.withLock { stored = nil } }
            func lastModifiedDate() -> Date? { Date() }
            func cloudVaultURL() -> URL? { nil }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qa-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suiteName = "com.apexterm.tests.qa09.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SessionStore(baseDirectory: dir)
        let snippetA = Snippet(title: "Old Title", command: "ls -la", category: "ops")
        let snippetB = Snippet(title: "To Delete", command: "pwd", category: "ops")
        store.addSnippet(snippetA)
        store.addSnippet(snippetB)

        let bookmarkMgr = SFTPBookmarkManager(defaults: defaults)
        let tunnelMgr = SSHTunnelManager(baseDirectory: dir)
        let templateStore = BatchCommandTemplateStore(defaults: defaults, storageKey: "qa09.tpl")
        let backend = DelayedWriteBackend()

        let remotePayload = iCloudSyncPayload(
            deviceId: "remote-dev",
            deviceName: "Remote",
            appVersion: "1.39.4",
            sessions: [],
            snippets: [snippetA, snippetB],
            triggers: [],
            bookmarks: [],
            tunnels: [],
            batchCommandTemplates: []
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try backend.writePayloadData(enc.encode(remotePayload))

        // Add a local session so smart merge performs a remote write
        store.addSession(Session(name: "LocalOnly", host: "10.0.0.1", username: "ops"))

        let syncManager = iCloudSyncManager(
            storageBackend: backend,
            sessionStore: store,
            bookmarkManager: bookmarkMgr,
            tunnelManager: tunnelMgr,
            batchTemplateStore: templateStore,
            conflictStrategy: .smartMerge,
            deviceId: "local-dev",
            deviceName: "Local",
            stateStorageURL: dir.appendingPathComponent("baseline.json"),
            userDefaults: defaults
        )

        // Simulate user editing snippetA and deleting snippetB while the remote write is in flight
        backend.onBeforeWrite = {
            DispatchQueue.main.async {
                var edited = snippetA
                edited.title = "Edited Mid-Flight"
                store.updateSnippet(edited)
                store.deleteSnippet(id: snippetB.id)
            }
            // Wait briefly for main-thread mutation to commit before write finishes
            let sem = DispatchSemaphore(value: 0)
            DispatchQueue.main.async { sem.signal() }
            _ = sem.wait(timeout: .now() + 2.0)
        }

        _ = try await syncManager.syncNow(withTemporaryStrategy: .smartMerge)

        XCTAssertEqual(store.snippets.first(where: { $0.id == snippetA.id })?.title, "Edited Mid-Flight")
        XCTAssertNil(store.snippets.first(where: { $0.id == snippetB.id }))
    }

    // MARK: - TC-QA-10: RingBuffer preserves normal-mode rewind right after alternate-screen exit

    func testTC10_RingBufferPreservesNormalModeRewindAfterAltScreenExitInSameChunk() {
        let rb = TerminalRingBuffer(maxLines: 500)
        rb.appendData(Data("line1\r\nline2\r\nline3\r\n".utf8))
        let baseSnap = rb.consumeRenderSnapshot(
            since: 0,
            renderedCommittedCount: 0,
            exitedAlternateScreen: false,
            snapshotLastCommitted: nil,
            snapshotClearEpoch: nil
        )
        XCTAssertEqual(baseSnap.totalCommittedCount, 3)

        // Enter alternate screen, exit alternate screen, rewind 1 normal line and rewrite + commit it in the same chunk.
        // Because `moveNormalCursorUp` advances `normalClearEpoch`, snapshot reuse must be invalidated and the
        // full rewritten normal lines (`line1`, `line2`, `rewritten`) must be delivered without dropping the rewind.
        rb.appendData(Data("\u{1B}[?1049hALT SCREEN\u{1B}[?1049l\u{1B}[A\u{1B}[2Krewritten\r\n".utf8))
        let exitSnap = rb.consumeRenderSnapshot(
            since: baseSnap.totalCommittedCount,
            renderedCommittedCount: 3,
            exitedAlternateScreen: true,
            snapshotLastCommitted: baseSnap.totalCommittedCount,
            snapshotClearEpoch: baseSnap.normalClearEpoch
        )
        XCTAssertFalse(exitSnap.willRestoreSnapshot)
        XCTAssertTrue(exitSnap.isCleared)
        XCTAssertEqual(exitSnap.deltaLines, ["line1", "line2", "rewritten"])
    }

    // MARK: - TC-QA-11: Spinners & indeterminate bars never use global withAnimation(.repeatForever)

    @MainActor
    func testTC11_PureSwiftUISpinnersIsolateRepeatForeverFromGlobalTransactions() throws {
        let stylePath = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/ApexUI/ApexStyle.swift")
        let source = try String(contentsOf: stylePath, encoding: .utf8)

        // Calling withAnimation(...repeatForever...) or .animation(...repeatForever) inside sheets/toolbars
        // poisons outer sheet and NSToolbarItemViewer layout transactions on macOS 27 (AnimatedRootSizeFeature).
        XCTAssertFalse(
            source.contains(".repeatForever"),
            "ApexStyle pure-SwiftUI spinners must never use .repeatForever; use TimelineView(.animation) + Canvas"
        )
        XCTAssertFalse(
            source.contains(".animation(ApexStyle.springSnappy) { content in"),
            "ApexActionButton must not use unscoped .animation(_:body:) closure which animates layout transitions"
        )

        // Verify pure-SwiftUI spinners and progress bars host cleanly inside NSHostingView without AppKitProgressView
        let spinnerHost = NSHostingView(rootView: ApexMiniSpinner(size: 16, lineWidth: 2, tint: .accentColor))
        spinnerHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(spinnerHost.fittingSize.width, 16)

        let barHost = NSHostingView(rootView: ApexIndeterminateProgressBar(tint: .accentColor, height: 5).frame(width: 180))
        barHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(barHost.fittingSize.width, 180)

        let linearHost = NSHostingView(rootView: ApexLinearProgressBar(value: 0.65, tint: .accentColor, height: 5).frame(width: 180))
        linearHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(linearHost.fittingSize.width, 180)
    }

    // MARK: - TC-QA-12: MetricCapsuleView never uses TimelineView(.periodic(from: .now)) or toolbar Capsule animations

    func testTC12_MetricCapsuleViewTimelineUsesConstantEpochAnchor() throws {
        let path = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/ApexUI/Dashboard/MetricCapsuleView.swift")
        let source = try String(contentsOf: path, encoding: .utf8)

        // Passing `.now` inside `body` recreates PeriodicTimelineSchedule on every render,
        // causing an infinite 57% CPU NSToolbarItemViewer relayout storm on macOS 27.
        XCTAssertFalse(
            source.contains(".periodic(from: .now"),
            "TimelineView(.periodic) inside body must never use .now"
        )
        XCTAssertFalse(
            source.contains(".animation(ApexStyle.hoverTransition) { content in"),
            "MetricCapsuleView must not wrap Capsule() background/overlay in unscoped .animation(_:body:)"
        )
        XCTAssertFalse(
            source.contains(".animation(ApexStyle.springSmooth, value: latest?.timestamp)"),
            "MetricDetailView Swift Charts must not spring-wobble every 2s on metric updates"
        )
    }

    // MARK: - TC-QA-13: ApexThemeModifier fills native macOS 27 sheets edge-to-edge & zero AppKit ProgressView across entire UI

    @MainActor
    func testTC13_ThemePresentationBackgroundAndUpdateSheetLayoutIntegrity() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let styleSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/ApexStyle.swift"), encoding: .utf8)
        XCTAssertTrue(
            styleSource.contains(".presentationBackground(ApexStyle.surface)"),
            "ApexThemeModifier must apply .presentationBackground(ApexStyle.surface) so macOS 27 sheets fill edge-to-edge without white edge gaps"
        )

        // Verify ZERO AppKit ProgressView(...) calls remain anywhere in Sources/ApexUI or Sources/ApexTerm
        let fm = FileManager.default
        for subdir in ["Sources/ApexUI", "Sources/ApexTerm"] {
            let dirURL = root.appendingPathComponent(subdir)
            if let enumerator = fm.enumerator(at: dirURL, includingPropertiesForKeys: nil) {
                for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
                    let text = try String(contentsOf: fileURL, encoding: .utf8)
                    XCTAssertFalse(
                        text.contains("ProgressView("),
                        "\(fileURL.lastPathComponent) must use pure-SwiftUI ApexMiniSpinner / ApexIndeterminateProgressBar / ApexLinearProgressBar instead of AppKit ProgressView("
                    )
                    XCTAssertFalse(
                        text.contains(".repeatForever"),
                        "\(fileURL.lastPathComponent) must not use .repeatForever (causes macOS 27 AnimatedRootSizeFeature sweeps)"
                    )
                }
            }
        }

        let host = NSHostingView(rootView: UpdateSheetView().apexTheme())
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(host.fittingSize.width, 440)
    }

    // MARK: - TC-QA-14: Toolbar controls, root UpdateManager isolation, & KnownHosts atomic bulk cleanup

    func testTC14_ToolbarControlsAvoidSmallToggleMismatchAndScaleClipping() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let syncSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/Workspace/SyncStatusTitlebarPill.swift"), encoding: .utf8)
        XCTAssertFalse(
            syncSource.contains(".animation(ApexStyle.springSnappy, value: syncManager.showSuccessPulse)"),
            "SyncStatusTitlebarPill must not attach outer layout spring animation inside NSToolbarItemViewer"
        )
        XCTAssertFalse(
            syncSource.contains(".animation(ApexStyle.hoverTransition) { content in"),
            "SyncStatusTitlebarPill must not wrap Capsule() in unscoped .animation(_:body:)"
        )

        let capsuleSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/Dashboard/MetricCapsuleView.swift"), encoding: .utf8)
        XCTAssertFalse(
            capsuleSource.contains(".scaleEffect(isCapsuleHovered ? 1.02 : 1.0)"),
            "MetricCapsuleView must not scaleEffect-expand inside NSToolbarItemViewer where it clips and triggers toolbar relayouts"
        )

        let appSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexTerm/ApexTermApp.swift"), encoding: .utf8)
        XCTAssertTrue(
            appSource.contains("struct UpdateSheetPresenterBridge"),
            "ApexTermApp must isolate UpdateManager.shared observation inside UpdateSheetPresenterBridge"
        )
    }

    // MARK: - TC-QA-15: KnownHosts bulk conflict removal removes ALL conflicting entries atomically

    func testTC15_KnownHostsBulkConflictRemovalDeletesAllConflictingEntriesAtomically() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qa-kh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let knownHostsURL = dir.appendingPathComponent("known_hosts")
        let keyA = "AAAAC3NzaC1lZDI1NTE5AAAAIMockKeyDataOneForTestingOnly1234567890"
        let keyB = "AAAAC3NzaC1lZDI1NTE5AAAAIMockKeyDataTwoForTestingOnly0987654321"
        let keySafe = "AAAAC3NzaC1lZDI1NTE5AAAAIMockKeySafeHostTestingOnly555555555"
        let content = """
        198.51.100.10 ssh-ed25519 \(keyA)
        198.51.100.10 ssh-ed25519 \(keyB)
        203.0.113.20 ssh-ed25519 \(keySafe)
        """
        try content.write(to: knownHostsURL, atomically: true, encoding: .utf8)

        let manager = KnownHostsManager(fileURL: knownHostsURL)
        manager.reload()
        XCTAssertEqual(manager.conflicts.count, 1)
        XCTAssertEqual(manager.conflicts.first?.conflictingEntries.count, 2)

        let removed = try manager.removeEntries(matchingEndpoint: "198.51.100.10", port: 22)
        XCTAssertEqual(removed, 2)
        XCTAssertTrue(manager.conflicts.isEmpty)
        XCTAssertEqual(manager.entries.count, 1)
        XCTAssertEqual(manager.entries.first?.displayHostTitle, "203.0.113.20")
    }

    // MARK: - TC-QA-16: Zsh OSC 133;B prompt hook uses ANSI-C $'\e]133;B\a' instead of literal \033

    func testTC16_ZshPromptIntegrationUsesANSICQuotingNotLiteralOctalEscapes() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let startupSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexCore/Models/SessionStartupHelper.swift"), encoding: .utf8)
        XCTAssertFalse(
            startupSource.contains(#"%{\033]133;B\007%}"#),
            "Zsh PS1 does not expand octal \\033 in double quotes; must use ANSI-C $'\\e]133;B\\a'"
        )
        XCTAssertTrue(startupSource.contains(#"%{"$'\e]133;B\a'"%}"#))

        let localSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexSSH/LocalTerminalSession.swift"), encoding: .utf8)
        XCTAssertFalse(
            localSource.contains(#"%{\033]133;B\007%}"#),
            "Local Zsh .zshrc wrapper must use ANSI-C $'\\e]133;B\\a' so literal \\033]133;B\\007 never prints in prompt"
        )
        XCTAssertTrue(localSource.contains(#"%{"$'\e]133;B\a'"%}"#))
    }
}
