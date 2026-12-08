import XCTest
import SwiftUI
import AppKit
import os
@testable import ApexCore
@testable import ApexSSH
@testable import ApexTerminal
@testable import ApexUI

final class V33IntegrationTests: XCTestCase {

    private final class MockPTYSession: SSHSessionProtocol, @unchecked Sendable {
        let session: Session
        private let lock = NSLock()
        private var _state: SSHConnectionState = .connected
        private var _sentInputs: [Data] = []
        private var _outputHandler: (@Sendable (Data) -> Void)?

        var connectionState: SSHConnectionState {
            lock.withLock { _state }
        }

        var sentInputs: [Data] {
            lock.withLock { _sentInputs }
        }

        init(session: Session = Session(name: "mock-host", host: "10.0.0.10", username: "ops")) {
            self.session = session
        }

        func connect() async throws { lock.withLock { _state = .connected } }
        func disconnect() async { lock.withLock { _state = .disconnected } }
        func sendInput(_ data: Data) async throws { sendInputSync(data) }
        func sendInputSync(_ data: Data) { lock.withLock { _sentInputs.append(data) } }
        func resizeTerminal(columns: Int, rows: Int) async throws {}
        func listDirectory(path: String) async throws -> [SFTPItem] { [] }
        func downloadFile(remotePath: String, localURL: URL, progress: @Sendable @escaping (Double) -> Void) async throws {}
        func uploadFile(localURL: URL, remotePath: String, progress: @Sendable @escaping (Double) -> Void) async throws {}
        func setOutputHandler(_ handler: @Sendable @escaping (Data) -> Void) { lock.withLock { _outputHandler = handler } }
        func setMetricsHandler(_ handler: @Sendable @escaping (ServerMetricsSnapshot) -> Void) {}
        func setDirectoryChangeHandler(_ handler: @Sendable @escaping (String) -> Void) {}

        func emitOutput(_ data: Data) {
            let handler = lock.withLock { _outputHandler }
            handler?(data)
        }
    }

    // MARK: - 1. AppSettings & L10n Integration

    @MainActor
    func testAppSettingsZmodemEnabledPersistenceAndReset() {
        let defaults = UserDefaults.standard
        let key = "settings.terminal.zmodemEnabled"
        let prevObject = defaults.object(forKey: key)
        let prevValue = AppSettings.shared.zmodemEnabled
        defer {
            if let prevObject {
                defaults.set(prevObject, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
            AppSettings.shared.zmodemEnabled = prevValue
        }

        defaults.removeObject(forKey: key)
        let fresh = AppSettings()
        XCTAssertTrue(fresh.zmodemEnabled, "zmodemEnabled must default to true")

        AppSettings.shared.zmodemEnabled = false
        XCTAssertFalse(AppSettings.isZmodemEnabledSync)
        XCTAssertEqual(defaults.object(forKey: key) as? Bool, false)

        let reloaded = AppSettings()
        XCTAssertFalse(reloaded.zmodemEnabled)

        AppSettings.shared.resetToDefaults()
        XCTAssertTrue(AppSettings.shared.zmodemEnabled)
        XCTAssertTrue(AppSettings.isZmodemEnabledSync)

        // Verify new L10n constants exist and are non-empty
        XCTAssertFalse(L10n.zmodemEnabledLabel.isEmpty)
        XCTAssertFalse(L10n.zmodemCancelAction.isEmpty)
        XCTAssertFalse(L10n.zmodemCancelledToast.isEmpty)
        XCTAssertFalse(L10n.kittyKeyboardProtocolTitle.isEmpty)
        XCTAssertFalse(L10n.k8sTabTitle.isEmpty)
        XCTAssertFalse(L10n.k8sPodShellTabSuffix.isEmpty)
    }

    // MARK: - 2. NativeSSHSession & Zmodem Gating + Loopback

    func testNativeSSHSessionZmodemGatingAndReceiveWithOverwriteProtection() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ApexV33Zmodem-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let session = Session(name: "zmodem-host", host: "192.0.2.50", username: "deploy")
        let client = NativeSSHSession(session: session)

        // Pre-create collision file to assert non-overwriting (1) suffix through NativeSSHSession
        let existingFile = tmpDir.appendingPathComponent("report.txt")
        try Data("existing".utf8).write(to: existingFile)

        // 1. Disabled gating: ZRQINIT passes through untouched
        client.configureZmodemForTesting(isEnabled: { false }, downloadDirectory: { tmpDir })
        let zrqinitPayload = Data("rz\r**\u{18}B00000000000000\r\n\u{11}".utf8)
        let disabledOut = client.processIncomingPTYDataForZmodem(zrqinitPayload)
        XCTAssertEqual(disabledOut, zrqinitPayload, "Disabled Zmodem must pass bytes straight through")

        // 2. Enabled fast path: normal text passes straight through untouched
        client.configureZmodemForTesting(isEnabled: { true }, downloadDirectory: { tmpDir })
        let normalOutput = Data("ls -la\r\ntotal 42\r\n".utf8)
        XCTAssertEqual(client.processIncomingPTYDataForZmodem(normalOutput), normalOutput)

        // 3. Enabled full sz receive loopback driven via NativeSSHSession.processIncomingPTYDataForZmodem
        let progressEvents = OSAllocatedUnfairLock<[ZmodemTransferProgress]>(initialState: [])
        client.setZmodemProgressHandler { progress in
            progressEvents.withLock { $0.append(progress) }
        }

        let srcFile = tmpDir.appendingPathComponent("source_report.txt")
        let expectedContent = Data("AetherTerm v1.33.0 Zmodem integration payload\n".utf8)
        try expectedContent.write(to: srcFile)

        // Construct a remote sz ZMODEM stream: ZRQINIT -> ZFILE("nested/subdir/report.txt") -> ZDATA -> ZEOF -> ZFIN -> OO
        let zfileHeader = ZmodemHeader(encoding: .bin32, type: .zfile).encode()
        let zfileSub = ZmodemEscaping.encodeDataSubpacket(
            ZmodemFileInfo(rawFilename: "nested/subdir/report.txt", fileSize: UInt64(expectedContent.count)).encodeSubpacketPayload(),
            end: .zcrcw,
            useCRC32: true
        )
        let zdataHeader = ZmodemHeader(encoding: .bin32, type: .zdata, position: 0).encode()
        let zdataSub = ZmodemEscaping.encodeDataSubpacket(expectedContent, end: .zcrce, useCRC32: true)
        let zeofHeader = ZmodemHeader(encoding: .bin32, type: .zeof, position: UInt32(expectedContent.count)).encode()
        let zfinHeader = ZmodemHeader(encoding: .hex, type: .zfin).encode()

        let p1 = client.processIncomingPTYDataForZmodem(zrqinitPayload)
        XCTAssertTrue(p1.isEmpty)

        _ = client.processIncomingPTYDataForZmodem(zfileHeader + zfileSub)
        _ = client.processIncomingPTYDataForZmodem(zdataHeader + zdataSub + zeofHeader)
        _ = client.processIncomingPTYDataForZmodem(zfinHeader)
        _ = client.processIncomingPTYDataForZmodem(ZmodemConstants.overAndOut)

        let savedCopy = tmpDir.appendingPathComponent("report (1).txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedCopy.path), "Existing report.txt must not be overwritten")
        XCTAssertEqual(try Data(contentsOf: savedCopy), expectedContent)
        XCTAssertEqual(try Data(contentsOf: existingFile), Data("existing".utf8))

        let phases = progressEvents.withLock { $0.map(\.phase) }
        XCTAssertTrue(phases.contains(.handshaking))
        XCTAssertTrue(phases.contains(.transferring))
        XCTAssertTrue(phases.contains(.completed))
    }

    @MainActor
    func testTerminalPaneZmodemProgressAndRZCancelSendsCancelSequence() async throws {
        let session = Session(name: "rz-host", host: "192.0.2.51", username: "ops")
        let nativeClient = NativeSSHSession(session: session)
        let pane = TerminalPaneItem(session: session, sshClient: nativeClient, title: session.name)
        defer { pane.tearDown() }

        var toasts: [(String, Bool)] = []
        pane.onZmodemToast = { message, isError in
            toasts.append((message, isError))
        }

        // Simulate active transfer progress -> terminal banner state
        pane.handleZmodemProgress(ZmodemTransferProgress(
            direction: .receive,
            phase: .transferring,
            currentFileName: "bundle.tar.gz",
            bytesTransferred: 512,
            totalBytes: 1024
        ))
        XCTAssertEqual(pane.zmodemProgress?.currentFileName, "bundle.tar.gz")
        XCTAssertEqual(pane.zmodemProgress?.fractionCompleted ?? 0, 0.5, accuracy: 0.001)

        // Completion clears banner and emits non-error toast
        pane.handleZmodemProgress(ZmodemTransferProgress(
            direction: .receive,
            phase: .completed,
            currentFileName: "bundle.tar.gz",
            bytesTransferred: 1024,
            totalBytes: 1024,
            completedFiles: [ZmodemCompletedFile(filename: "bundle.tar.gz", localURL: URL(fileURLWithPath: "/tmp/bundle.tar.gz"), bytesTransferred: 1024)]
        ))
        XCTAssertNil(pane.zmodemProgress)
        XCTAssertEqual(toasts.last?.1, false)
        XCTAssertTrue(toasts.last?.0.contains("bundle.tar.gz") == true)

        // Simulate remote rz ZRINIT -> user cancels NSOpenPanel -> must emit cancel sequence & cancel toast
        var pipeReadFd: Int32 = -1
        var pipeWriteFd: Int32 = -1
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        pipeReadFd = fds[0]
        pipeWriteFd = fds[1]
        defer {
            if pipeReadFd >= 0 { close(pipeReadFd) }
            if pipeWriteFd >= 0 { close(pipeWriteFd) }
        }

        // Verify ZmodemTransferSession directly emits cancel sequence on awaitingFiles cancel (exact path wired by NativeSSHSession)
        let capturedSent = OSAllocatedUnfairLock<Data>(initialState: Data())
        let tmpDir = FileManager.default.temporaryDirectory
        let zSession = ZmodemTransferSession(
            downloadDirectory: tmpDir,
            onSendBytes: { data in capturedSent.withLock { $0.append(data) } },
            onSendRequested: { _ in }
        )
        let zrinit = ZmodemHeader(
            encoding: .hex,
            type: .zrinit,
            bufferSize: 0,
            capabilities: [.canFullDuplex, .canFC32]
        ).encode()
        _ = zSession.consumeIncomingBytes(zrinit)
        XCTAssertEqual(zSession.currentProgress.phase, .awaitingFiles)
        zSession.cancel()
        XCTAssertEqual(capturedSent.withLock { $0 }, ZmodemConstants.cancelSequence)

        // Also verify pane's picker cancellation calls cancelZmodemTransfer & resets state cleanly
        var pickerInvoked = false
        pane.onZmodemSendFilePicker = { completion in
            pickerInvoked = true
            completion(nil)
        }
        pane.handleZmodemSendRequested(ZmodemHeader(encoding: .hex, type: .zrinit))
        XCTAssertTrue(pickerInvoked)
        XCTAssertNil(pane.zmodemProgress)
    }

    // MARK: - 3. Kitty Keyboard Protocol & Query Response Wiring

    @MainActor
    func testNativeTerminalViewKittyEncodingLegacyFallbackAndQueryResponse() throws {
        let view = NativeTerminalView()
        let buffer = TerminalRingBuffer(maxLines: 100)
        var sent: [Data] = []
        view.onInput = { sent.append($0) }
        view.ringBuffer = buffer

        // 1. Legacy fallback when Kitty flags == 0 and modifyOtherKeys == 0
        let shiftEnter = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.shift],
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        let ctrlI = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control],
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "\t", charactersIgnoringModifiers: "i", isARepeat: false, keyCode: 34
        ))
        let escapeEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        ))

        view.keyDown(with: shiftEnter)
        view.keyDown(with: ctrlI)
        view.keyDown(with: escapeEvent)
        XCTAssertEqual(sent, [Data("\r".utf8), Data([0x09]), Data([0x1B])])

        // 2. Push Kitty disambiguate (`CSI > 1 u`) & query (`CSI ? u`)
        sent.removeAll()
        buffer.appendStream("\u{1B}[>1u\u{1B}[?u")
        XCTAssertEqual(sent, [Data("\u{1B}[?1u".utf8)], "Query response must flow from RingBuffer to onInput")

        sent.removeAll()
        view.keyDown(with: shiftEnter)
        view.keyDown(with: ctrlI)
        view.keyDown(with: escapeEvent)

        let ctrlShiftA = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control, .shift],
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "A", charactersIgnoringModifiers: "A", isARepeat: false, keyCode: 0
        ))
        view.keyDown(with: ctrlShiftA)

        XCTAssertEqual(
            sent,
            [
                Data("\u{1B}[13;2u".utf8),
                Data("\u{1B}[105;5u".utf8),
                Data("\u{1B}[27u".utf8),
                Data("\u{1B}[97;6u".utf8)
            ]
        )

        // 3. Report events (`CSI > 3 u`) -> keyUp emits release event (`:3u`)
        sent.removeAll()
        buffer.appendStream("\u{1B}[>3u")
        let enterUp = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyUp, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        let ctrlUp = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyUp, location: .zero, modifierFlags: [.control],
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8
        ))
        view.keyUp(with: enterUp)
        view.keyUp(with: ctrlUp)
        XCTAssertEqual(sent, [Data("\u{1B}[13;1:3u".utf8), Data("\u{1B}[99;5:3u".utf8)])

        // 4. Pop back to 0 -> modifyOtherKeys mode 2 (`CSI > 4 ; 2 m`)
        sent.removeAll()
        buffer.appendStream("\u{1B}[<2u\u{1B}[>4;2m\u{1B}[?4m")
        XCTAssertEqual(sent, [Data("\u{1B}[>4;2m".utf8)])

        sent.removeAll()
        view.keyDown(with: shiftEnter)
        let shiftSpace = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.shift],
            timestamp: 0, windowNumber: 0, context: nil,
            characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        ))
        view.keyDown(with: shiftSpace)
        XCTAssertEqual(sent, [Data("\u{1B}[27;2;13~".utf8), Data("\u{1B}[27;2;32~".utf8)])

        // 5. IME marked text keeps Escape handling intact
        sent.removeAll()
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        view.keyDown(with: escapeEvent)
        XCTAssertTrue(sent.isEmpty, "Escape during IME composition on primary screen must only discard marked text")
        XCTAssertFalse(view.hasMarkedText())
    }

    @MainActor
    func testTerminalPaneWiresQueryResponseToSSHClient() {
        let mock = MockPTYSession()
        let pane = TerminalPaneItem(session: mock.session, sshClient: mock, title: mock.session.name)
        defer { pane.tearDown() }

        pane.ringBuffer.appendStream("\u{1B}[>5u\u{1B}[?u\u{1B}[?4m")
        XCTAssertEqual(
            mock.sentInputs,
            [Data("\u{1B}[?5u".utf8), Data("\u{1B}[>4;0m".utf8)]
        )
    }

    // MARK: - 4. ProcessInspectorView Kubernetes Tab Integration

    @MainActor
    func testProcessInspectorViewIncludesKubernetesTabAndRendersCleanly() throws {
        XCTAssertTrue(ProcessInspectorView.InspectorMode.allCases.contains(.kubernetes))
        XCTAssertEqual(ProcessInspectorView.InspectorMode.kubernetes.rawValue, L10n.k8sTabTitle)

        let session = Session(name: "k8s-cluster", host: "10.0.10.1", username: "ops")
        let mock = MockPTYSession(session: session)
        var capturedPodExec: (Session, String)?

        let inspector = ProcessInspectorView(
            session: session,
            sshClient: mock,
            isPresented: .constant(true),
            onOpenContainerShell: { _, _ in },
            onOpenPodShell: { s, cmd in capturedPodExec = (s, cmd) }
        )

        let host = NSHostingView(rootView: inspector)
        host.frame = NSRect(x: 0, y: 0, width: 840, height: 560)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.subviews.count, 0)
        XCTAssertNil(capturedPodExec)

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let workspaceSource = try String(
            contentsOf: root.appendingPathComponent("Sources/ApexUI/Workspace/WorkspaceView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(workspaceSource.contains("onOpenPodShell:"))
        XCTAssertTrue(workspaceSource.contains("openExecShellTab("))
    }
}
