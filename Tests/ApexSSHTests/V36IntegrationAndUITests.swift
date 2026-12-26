import XCTest
import AppKit
import ApexCore
import ApexSSH
import ApexTerminal
import ApexUI

/// Cross-module v1.36.0 integration & UI tests covering typography/watermark, transcript export,
/// tab reordering, OSC 133 `!` command history, SFTP duplicate/symlink, advanced SSH options & notes,
/// live RTT pill, startup hygiene, and sanitized Unified Logging.
final class V36IntegrationAndUITests: XCTestCase {

    // MARK: - 1. Settings -> Terminal Typography & Environment Watermark

    @MainActor
    func testTypographyAndEnvironmentWatermarkIntegration() {
        let settings = AppSettings.shared
        let savedLigatures = settings.ligaturesEnabled
        let savedLineHeight = settings.lineHeightMultiple
        let savedWatermark = settings.environmentWatermarkEnabled
        defer {
            settings.ligaturesEnabled = savedLigatures
            settings.lineHeightMultiple = savedLineHeight
            settings.environmentWatermarkEnabled = savedWatermark
        }

        // Verify computed watermark text helper across tiers and toggle
        XCTAssertEqual(WorkspaceView.environmentWatermarkText(for: .prod, enabled: true), "PROD")
        XCTAssertEqual(WorkspaceView.environmentWatermarkText(for: .staging, enabled: true), "STAGING")
        XCTAssertNil(WorkspaceView.environmentWatermarkText(for: .dev, enabled: true))
        XCTAssertNil(WorkspaceView.environmentWatermarkText(for: nil, enabled: true))
        XCTAssertNil(WorkspaceView.environmentWatermarkText(for: .prod, enabled: false))
        XCTAssertNil(WorkspaceView.environmentWatermarkText(for: .staging, enabled: false))

        // Verify NativeTerminalScrollView + NativeTerminalView picks up settings & watermark
        settings.ligaturesEnabled = true
        settings.lineHeightMultiple = 1.35
        settings.environmentWatermarkEnabled = true

        let scrollView = NativeTerminalScrollView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        let termView = scrollView.terminalView
        let buffer = TerminalRingBuffer(maxLines: 500)
        buffer.appendLine("let arrow = a != b => c")
        termView.ringBuffer = buffer

        XCTAssertTrue(termView.ligaturesEnabled)
        XCTAssertEqual(Double(termView.lineHeightMultiple), 1.35, accuracy: 0.001)

        termView.environmentWatermarkText = WorkspaceView.environmentWatermarkText(
            for: .prod,
            enabled: settings.environmentWatermarkEnabled
        )
        termView.refresh()
        scrollView.layoutSubtreeIfNeeded()

        XCTAssertFalse(scrollView.watermarkBadge.isHidden, "PROD watermark badge must be visible when enabled")
        XCTAssertNil(scrollView.watermarkBadge.hitTest(NSPoint(x: 10, y: 10)), "Watermark must remain non-interactive")

        if let storage = termView.textStorage, storage.length > 0 {
            let ligVal = storage.attribute(.ligature, at: 0, effectiveRange: nil) as? Int
            XCTAssertEqual(ligVal, 1, "Rendered terminal text must enable ligature attribute when ligaturesEnabled=true")
        }

        // Disable watermark & ligatures -> updates cleanly
        termView.ligaturesEnabled = false
        termView.lineHeightMultiple = 1.0
        termView.environmentWatermarkText = WorkspaceView.environmentWatermarkText(for: .prod, enabled: false)
        termView.refresh()
        XCTAssertTrue(scrollView.watermarkBadge.isHidden, "Watermark badge must hide when disabled")
        if let storage = termView.textStorage, storage.length > 0 {
            let ligVal = storage.attribute(.ligature, at: 0, effectiveRange: nil) as? Int
            XCTAssertEqual(ligVal, 0, "Rendered terminal text must disable ligature attribute when ligaturesEnabled=false")
        }

        // Settings width constraint (TC-REV-14) preserved
        XCTAssertGreaterThanOrEqual(SettingsView.contentWidth, 700)
    }

    // MARK: - 2. Terminal Transcript Export (⌘⇧S)

    @MainActor
    func testTerminalTranscriptExportAndShortcutRegistration() throws {
        // Shortcut registered cleanly with zero duplicates
        XCTAssertEqual(ApexShortcutRegistry.shortcutHint(for: .exportTranscript), "⌘⇧S")
        XCTAssertTrue(ApexShortcutRegistry.duplicateKeyboardShortcuts().isEmpty)
        XCTAssertEqual(CommandPaletteAppAction.exportTranscript.shortcutHint, "⌘⇧S")

        // Present in Command Palette items
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("V36Palette_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SessionStore(baseDirectory: tempDir)
        let paletteItems = CommandPaletteModalView.buildItems(store: store, snapshots: [])
        XCTAssertTrue(paletteItems.contains { $0.action == .executeAppAction(.exportTranscript) })

        // Export plain text vs raw ANSI
        let buffer = TerminalRingBuffer(maxLines: 200)
        buffer.appendData(Data("\u{1B}[32mOK\u{1B}[0m deploy finished\r\nactive prompt$ ".utf8))

        let plainData = WorkspaceView.buildTranscriptExportData(from: buffer, includeANSI: false)
        let plainText = try XCTUnwrap(String(data: plainData, encoding: .utf8))
        XCTAssertTrue(plainText.contains("OK deploy finished"))
        XCTAssertTrue(plainText.contains("active prompt$"))
        XCTAssertFalse(plainText.contains("\u{1B}["), "Plain export must strip ANSI escapes")

        let ansiData = WorkspaceView.buildTranscriptExportData(from: buffer, includeANSI: true)
        let ansiText = try XCTUnwrap(String(data: ansiData, encoding: .utf8))
        XCTAssertTrue(ansiText.contains("\u{1B}[32m") || ansiText.contains("\u{1B}["), "ANSI export must retain SGR sequences")
        XCTAssertTrue(ansiText.contains("deploy finished"))

        // Suggested filename sanitization & extensions
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let txtName = WorkspaceView.suggestedTranscriptFileName(for: "prod/api:01", includeANSI: false, date: fixedDate)
        XCTAssertTrue(txtName.hasSuffix(".txt"))
        XCTAssertFalse(txtName.contains("/"))
        XCTAssertFalse(txtName.contains(":"))

        let ansiName = WorkspaceView.suggestedTranscriptFileName(for: "prod-api", includeANSI: true, date: fixedDate)
        XCTAssertTrue(ansiName.hasSuffix(".ansi"))
    }

    // MARK: - 3. Tab Reordering (Drag & Keyboard Move)

    @MainActor
    func testTabReorderByIDAndDelta() {
        let s1 = Session(name: "Tab-1", host: "10.0.0.1", username: "root")
        let s2 = Session(name: "Tab-2", host: "10.0.0.2", username: "root")
        let s3 = Session(name: "Tab-3", host: "10.0.0.3", username: "root")
        let t1 = TerminalTabItem(session: s1, sshClient: MockSSHSession(session: s1))
        let t2 = TerminalTabItem(session: s2, sshClient: MockSSHSession(session: s2))
        let t3 = TerminalTabItem(session: s3, sshClient: MockSSHSession(session: s3))
        defer {
            t1.tearDown()
            t2.tearDown()
            t3.tearDown()
        }

        var tabs = [t1, t2, t3]
        XCTAssertTrue(WorkspaceView.moveTab(fromID: t3.id, toID: t1.id, in: &tabs))
        XCTAssertEqual(tabs.map(\.id), [t3.id, t1.id, t2.id])

        // Keyboard move right/left and boundary no-op
        XCTAssertTrue(WorkspaceView.moveTab(id: t3.id, by: 1, in: &tabs))
        XCTAssertEqual(tabs.map(\.id), [t1.id, t3.id, t2.id])
        XCTAssertFalse(WorkspaceView.moveTab(id: t1.id, by: -1, in: &tabs), "Moving first tab left must be a no-op")
        XCTAssertFalse(WorkspaceView.moveTab(id: t2.id, by: 1, in: &tabs), "Moving last tab right must be a no-op")
    }

    // MARK: - 4. Command Palette `!` OSC 133 Command History Mode

    @MainActor
    func testCommandPaletteHistoryFiltering() {
        let r1 = CommandExecutionRecord(
            commandText: "kubectl get pods -n payments",
            promptStartLine: 0,
            commandStartLine: 0,
            outputStartLine: 1,
            startedAt: Date(),
            finishedAt: Date().addingTimeInterval(0.4),
            exitCode: 0,
            workingDirectory: "/srv/k8s"
        )
        let r2 = CommandExecutionRecord(
            commandText: "systemctl restart nginx",
            promptStartLine: 5,
            commandStartLine: 5,
            outputStartLine: 6,
            startedAt: Date(),
            finishedAt: Date().addingTimeInterval(1.2),
            exitCode: 1,
            workingDirectory: "/etc/nginx"
        )
        let r3 = CommandExecutionRecord(
            commandText: "docker ps -a",
            promptStartLine: 10,
            commandStartLine: 10,
            outputStartLine: 11,
            startedAt: Date(),
            finishedAt: Date().addingTimeInterval(0.2),
            exitCode: 0,
            workingDirectory: "/home/ops"
        )

        let all = CommandPaletteModalView.filterCommandHistory([r1, r2, r3], query: "!")
        XCTAssertEqual(all.count, 3)

        let byCmd = CommandPaletteModalView.filterCommandHistory([r1, r2, r3], query: "!kubectl payments")
        XCTAssertEqual(byCmd.map(\.id), [r1.id])

        let byFailed = CommandPaletteModalView.filterCommandHistory([r1, r2, r3], query: "!fail nginx")
        XCTAssertEqual(byFailed.map(\.id), [r2.id])

        let byDir = CommandPaletteModalView.filterCommandHistory([r1, r2, r3], query: "!/home/ops")
        XCTAssertEqual(byDir.map(\.id), [r3.id])
    }

    // MARK: - 5. SFTP Duplicate & Symlink Command Safety

    func testSFTPDuplicateAndSymlinkCommands() {
        let dup = SFTPRemoteOperations.duplicateCommand(
            sourcePath: "/var/data/report 2026's.txt",
            destinationPath: "/var/data/report 2026's 副本.txt"
        )
        XCTAssertEqual(dup, "cp -a -- '/var/data/report 2026'\\''s.txt' '/var/data/report 2026'\\''s 副本.txt'")

        let link = SFTPRemoteOperations.createSymlinkCommand(
            targetPath: "/opt/app/releases/v1.36.0",
            linkPath: "/opt/app/current"
        )
        XCTAssertEqual(link, "ln -s -- '/opt/app/releases/v1.36.0' '/opt/app/current'")

        // Traversal & newline injection must be rejected
        XCTAssertNil(SFTPRemoteOperations.duplicateCommand(sourcePath: "/tmp/../etc/passwd", destinationPath: "/tmp/p"))
        XCTAssertNil(SFTPRemoteOperations.duplicateCommand(sourcePath: "/tmp/a\nrm -rf /", destinationPath: "/tmp/b"))
        XCTAssertNil(SFTPRemoteOperations.createSymlinkCommand(targetPath: "/tmp/a", linkPath: "/tmp/../evil"))
        XCTAssertNil(SFTPRemoteOperations.createSymlinkCommand(targetPath: "/tmp/a\nwhoami", linkPath: "/tmp/link"))
    }

    // MARK: - 6. Session Notes, IdentityAgent, customSSHOptions, forwardX11

    @MainActor
    func testSessionNotesAndAdvancedSSHOptionsIntegration() throws {
        // Custom SSH options validation in SessionEditModal
        let parsed = SessionEditModal.parseCustomSSHOptions("""
        # comment line
        ServerAliveCountMax=3
        ConnectTimeout=10
        ProxyCommand=evil
        bad option without equals
        """)
        XCTAssertEqual(parsed.valid, ["ServerAliveCountMax=3", "ConnectTimeout=10"])
        XCTAssertEqual(parsed.invalid, ["ProxyCommand=evil", "bad option without equals"])
        XCTAssertNotNil(SessionEditModal.customSSHOptionsValidationMessage(for: "LocalCommand=id"))
        XCTAssertNil(SessionEditModal.customSSHOptionsValidationMessage(for: "ServerAliveCountMax=3\nStrictHostKeyChecking=accept-new"))

        // Build Session with notes, 1Password IdentityAgent, custom options, forwardX11
        let agentPath = SSHIdentityAgentPreset.onePassword.portableSocketPath
        let session = Session(
            name: "Billing Primary",
            host: "10.20.30.40",
            port: 2222,
            username: "deploy",
            authMethod: .agent,
            environmentTier: .prod,
            identityAgentPath: agentPath,
            customSSHOptions: ["ServerAliveCountMax=4", "TCPKeepAlive=yes"],
            forwardX11: true,
            notes: "Owner: SRE-Team | Runbook: restart billing-worker after schema migration"
        )

        // Interactive SSH emits -X, quoted IdentityAgent, and validated custom -o options
        let interactiveArgs = SSHArgumentBuilder.buildAdvancedOptions(
            for: session,
            channel: .interactiveSSH,
            resolvedJumpHops: []
        )
        XCTAssertTrue(interactiveArgs.contains("-X"))
        XCTAssertTrue(interactiveArgs.contains(where: { $0.hasPrefix("IdentityAgent=") && $0.contains("1password") }))
        XCTAssertTrue(interactiveArgs.contains("ServerAliveCountMax=4"))
        XCTAssertTrue(interactiveArgs.contains("TCPKeepAlive=yes"))

        // SCP must NOT receive -X
        let scpArgs = SSHArgumentBuilder.buildAdvancedOptions(
            for: session,
            channel: .scp,
            resolvedJumpHops: []
        )
        XCTAssertFalse(scpArgs.contains("-X"))

        // Sidebar search matches session.notes
        XCTAssertTrue(SidebarView.matchesSearch(session, filter: "billing-worker"))
        XCTAssertTrue(SidebarView.matchesSearch(session, filter: "SRE-Team"))
        XCTAssertFalse(SidebarView.matchesSearch(session, filter: "unrelated-keyword"))

        // Command Palette builds session item including notes and matches via search engine
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("V36Notes_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SessionStore(baseDirectory: tempDir)
        store.addSession(session)

        let items = CommandPaletteModalView.buildItems(store: store, snapshots: [])
        let hits = CommandPaletteSearchEngine.search(items: items, query: "@billing-worker")
        XCTAssertEqual(hits.first?.action, .connectSession(session.id))
    }

    // MARK: - 7. Live RTT Pill & TerminalPaneItem Latency Binding

    @MainActor
    func testLiveLatencyPillFormattingAndPaneBinding() async {
        XCTAssertNil(WorkspaceView.formatLatencyPill(ms: nil))
        XCTAssertNil(WorkspaceView.formatLatencyPill(ms: 0))
        XCTAssertEqual(WorkspaceView.formatLatencyPill(ms: 18), "18ms")
        XCTAssertEqual(WorkspaceView.formatLatencyPill(ms: 245), "245ms")

        let session = Session(name: "RTT Node", host: "198.51.100.10", username: "ops")
        let nativeSSH = NativeSSHSession(session: session)
        let pane = TerminalPaneItem(session: session, sshClient: nativeSSH, title: session.name)
        XCTAssertNil(pane.lastLatencyMs)

        pane.tearDown()
        XCTAssertNil(pane.lastLatencyMs)
    }

    // MARK: - 8. Startup Hygiene & ApexLog Sanitization

    @MainActor
    func testStartupRemotePathPruningAndApexLogSanitization() throws {
        let suiteName = "com.apexterm.tests.v36.prune.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(InMemoryTestUserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomainAndPlist(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("V36Prune_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SessionStore(baseDirectory: tempDir)
        let activeSession = Session(name: "Active", host: "10.0.1.1", username: "root")
        store.addSession(activeSession)

        let staleID = UUID()
        defaults.set("/srv/app", forKey: "workspace.remotePath.\(activeSession.id.uuidString)")
        defaults.set("/srv/orphan", forKey: "workspace.remotePath.\(staleID.uuidString)")

        let pruned = store.pruneStaleRemotePathDefaults(in: defaults)
        XCTAssertEqual(pruned, 1)
        XCTAssertEqual(defaults.string(forKey: "workspace.remotePath.\(activeSession.id.uuidString)"), "/srv/app")
        XCTAssertNil(defaults.string(forKey: "workspace.remotePath.\(staleID.uuidString)"))

        // ApexLog redaction never leaks IPs, endpoints, passwords, or private keys
        let rawMsg = "Connect failed for deploy@192.168.10.22 password=SuperSecret123! ipv6=2001:db8::42"
        let sanitized = ApexLog.sanitize(rawMsg)
        XCTAssertFalse(sanitized.contains("192.168.10.22"))
        XCTAssertFalse(sanitized.contains("SuperSecret123!"))
        XCTAssertFalse(sanitized.contains("deploy@"))
        XCTAssertFalse(sanitized.contains("2001:db8::42"))
        XCTAssertEqual(
            ApexLog.sanitize("-----BEGIN OPENSSH PRIVATE KEY-----\nabc"),
            "[REDACTED PRIVATE KEY CONTENT]"
        )
    }
}
