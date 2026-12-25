import XCTest
import AppKit
import SwiftUI
@testable import ApexCore
@testable import ApexSSH
@testable import ApexTerminal
@testable import ApexUI

@MainActor
final class UIQualityOverhaulTests: XCTestCase {

    private func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // MARK: - 1. Solarized Selection & WCAG Theme Contrast

    func testSolarizedSelectionIsDistinctAndAccessibleContrast() {
        let solarized = ThemePalette.forPreset(.solarized)
        XCTAssertNotEqual(
            solarized.selection.uppercased(),
            solarized.surface.uppercased(),
            "Solarized selection color must differ from surface so editor and list selections remain visible"
        )

        for preset in TerminalThemePreset.allCases {
            let p = preset.palette
            for bg in [p.surface, p.sidebar, p.selection] {
                XCTAssertGreaterThanOrEqual(
                    ThemePalette.contrast(p.foreground, bg),
                    4.5,
                    "\(preset.rawValue): foreground must maintain >=4.5:1 contrast on \(bg)"
                )
                XCTAssertGreaterThanOrEqual(
                    ThemePalette.contrast(p.accent, bg),
                    4.5,
                    "\(preset.rawValue): accent must maintain >=4.5:1 contrast on \(bg)"
                )
            }
        }
    }

    // MARK: - 2. CommandPaletteItem Deterministic Stable IDs

    func testCommandPaletteStableIDDeterminism() throws {
        let a1 = CommandPaletteItem.stableID(for: "action.openSettings")
        let a2 = CommandPaletteItem.stableID(for: "action.openSettings")
        let b = CommandPaletteItem.stableID(for: "action.newLocalTerminal")
        XCTAssertEqual(a1, a2, "Identical keys must produce identical stable UUIDs")
        XCTAssertNotEqual(a1, b, "Distinct keys must produce distinct stable UUIDs")

        let source = try String(
            contentsOf: repoRoot().appendingPathComponent("Sources/ApexUI/Workspace/CommandPaletteModalView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(
            source.contains("CommandPaletteItem.stableID(for:"),
            "CommandPaletteModalView must assign deterministic stable IDs instead of random UUID() per redraw"
        )
    }

    // MARK: - 3. Foundation Controls: ApexIconButton isEnabled & ApexGlassCardModifier Clipping

    func testApexStyleIconButtonIsEnabledAndGlassCardClipping() throws {
        let styleSource = try String(
            contentsOf: repoRoot().appendingPathComponent("Sources/ApexUI/ApexStyle.swift"),
            encoding: .utf8
        )

        let iconStart = try XCTUnwrap(styleSource.range(of: "public struct ApexIconButton: View"))
        let iconRest = styleSource[iconStart.upperBound...]
        let iconBody = iconRest.range(of: "\npublic struct ").map { iconRest[..<$0.lowerBound] } ?? iconRest
        XCTAssertTrue(iconBody.contains("@Environment(\\.isEnabled)"), "ApexIconButton must observe @Environment(\\.isEnabled)")
        XCTAssertTrue(iconBody.contains("activeHover"), "ApexIconButton must suppress hover highlights when disabled")

        let glassStart = try XCTUnwrap(styleSource.range(of: "public struct ApexGlassCardModifier: ViewModifier"))
        let glassRest = styleSource[glassStart.upperBound...]
        let glassBody = glassRest.range(of: "\n/// ").map { glassRest[..<$0.lowerBound] } ?? glassRest
        XCTAssertTrue(glassBody.contains(".clipShape(RoundedRectangle(cornerRadius: cornerRadius))"),
                      "ApexGlassCardModifier must clip inner backgrounds to its rounded border")

        let disabledBtn = ApexIconButton(icon: "play.fill", label: "Run", size: 24, iconSize: 11) {}
            .disabled(true)
            .apexTheme()
        let host = NSHostingView(rootView: disabledBtn)
        host.frame = NSRect(x: 0, y: 0, width: 32, height: 32)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.subviews.count, 0)
    }

    // MARK: - 4. Sheet Theme Propagation Across Modules

    func testSheetsAndModalsApplyApexTheme() throws {
        let root = repoRoot()

        let sftpSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/SFTP/SFTPView.swift"), encoding: .utf8)
        let editorSheetRange = try XCTUnwrap(sftpSource.range(of: ".sheet(item: $editingFile)"))
        let editorSnippet = String(sftpSource[editorSheetRange.upperBound...].prefix(500))
        XCTAssertTrue(editorSnippet.contains(".apexTheme()"), "QuickEditorView sheet in SFTPView must apply .apexTheme()")

        let sidebarSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/Sidebar/SidebarView.swift"), encoding: .utf8)
        for sheetName in ["$showingAddSheet", "$showingImportSheet", "$editingSession", "$cloningSession"] {
            let range = try XCTUnwrap(sidebarSource.range(of: ".sheet(isPresented: \(sheetName))") ?? sidebarSource.range(of: ".sheet(item: \(sheetName))"), sheetName)
            let snippet = String(sidebarSource[range.upperBound...].prefix(350))
            XCTAssertTrue(snippet.contains(".apexTheme()"), "Sidebar sheet \(sheetName) must apply .apexTheme()")
        }

        let vaultSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/Settings/SSHKeyVaultSettingsView.swift"), encoding: .utf8)
        for sheetName in ["$showingImportSheet", "$showingDeploySheet"] {
            let range = try XCTUnwrap(vaultSource.range(of: ".sheet(isPresented: \(sheetName))"), sheetName)
            let snippet = String(vaultSource[range.upperBound...].prefix(200))
            XCTAssertTrue(snippet.contains(".apexTheme()"), "KeyVault sheet \(sheetName) must apply .apexTheme()")
        }
    }

    // MARK: - 5. App, Update, KnownHosts, About & SFTP Notice Verification

    func testAppSettingsObserverAndModalBehaviorGuards() throws {
        let root = repoRoot()

        let appSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexTerm/ApexTermApp.swift"), encoding: .utf8)
        XCTAssertTrue(appSource.contains("NSNotification.Name(\"OpenSettingsModal\")"),
                      "ApexTermApp must observe OpenSettingsModal notifications from Command Palette")

        let updateSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/About/UpdateSheetView.swift"), encoding: .utf8)
        XCTAssertFalse(updateSource.contains("case .idle:\n            EmptyView()"),
                       "UpdateSheetView must render an explicit idle fallback with dismiss control rather than EmptyView")
        XCTAssertTrue(updateSource.contains("idleView"), "UpdateSheetView must provide an idleView fallback")

        let knownHostsSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/Settings/KnownHostsSettingsView.swift"), encoding: .utf8)
        XCTAssertFalse(knownHostsSource.contains("try? manager.removeEntry"),
                       "KnownHostsSettingsView must handle removeEntry errors instead of swallowing with try?")

        let aboutSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/About/AboutView.swift"), encoding: .utf8)
        XCTAssertTrue(aboutSource.contains("distributionChannel == .appStore"),
                      "AboutView check-update button must route App Store builds to the App Store listing")

        let sftpSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/SFTP/SFTPView.swift"), encoding: .utf8)
        XCTAssertTrue(sftpSource.contains("enum SFTPNoticeKind"),
                      "SFTPView must classify notice severity via explicit SFTPNoticeKind enum")
    }

    // MARK: - 6. Compact 600x400 & Multi-Theme Render Smoke Checks

    func testCompact600x400AndSheetRenderSmokeChecks() {
        let store = SessionStore()
        let local = Session.local()
        let remote = Session(name: "ProdNode", host: "10.8.8.71", port: 22, username: "root")
        store.sessions = [local, remote]
        let client = SSHClientFactory.makeClient(for: local)
        let tab = TerminalTabItem(session: local, sshClient: client)

        let workspace = WorkspaceView(
            store: store,
            activeTabs: .constant([tab]),
            selectedTabId: .constant(tab.id)
        )
        let wsHost = NSHostingView(rootView: workspace.apexTheme())
        wsHost.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        wsHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(wsHost.subviews.count, 0)

        let palette = CommandPaletteModalView(store: store, isPresented: .constant(true)) { _ in }
        let paletteHost = NSHostingView(rootView: palette.apexTheme())
        paletteHost.frame = NSRect(x: 0, y: 0, width: 400, height: 360)
        paletteHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(paletteHost.subviews.count, 0)

        let metrics = ServerMetricsSnapshot(
            cpuUsagePercent: 42.5,
            cpuCores: 8,
            cpuModel: "Apple Silicon",
            memoryTotalBytes: 16 * 1024 * 1024 * 1024,
            memoryUsedBytes: 4 * 1024 * 1024 * 1024,
            swapTotalBytes: 2 * 1024 * 1024 * 1024,
            swapUsedBytes: 128 * 1024 * 1024,
            networkRxBytesPerSec: 1_240_000,
            networkTxBytesPerSec: 420_000,
            diskTotalBytes: 200_000_000_000,
            diskUsedBytes: 128_000_000_000,
            loadAvg1m: 1.20,
            loadAvg5m: 0.95,
            loadAvg15m: 0.80,
            uptimeSeconds: 12 * 86400,
            topProcesses: [
                ProcessMetricItem(pid: 101, user: "root", cpuPercent: 18.2, memPercent: 4.5, command: "swift")
            ]
        )
        let history = ObservableMetricsHistory()
        history.append(metrics)
        for dockWidth in [188.0, 310.0] {
            let detail = MetricDetailView(
                historyStore: history,
                monitoringEnabled: true,
                connectionActive: true,
                connectionConnecting: false,
                isPinned: true,
                sessionLabel: "root@10.8.8.71",
                onTogglePin: {},
                onDismiss: {}
            )
            let detailHost = NSHostingView(rootView: detail.apexTheme())
            detailHost.frame = NSRect(x: 0, y: 0, width: dockWidth, height: 360)
            detailHost.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(detailHost.subviews.count, 0)
        }

        let prevPreset = AppSettings.shared.themePreset
        let prevFollow = AppSettings.shared.followsSystemAppearance
        defer {
            AppSettings.shared.themePreset = prevPreset
            AppSettings.shared.followsSystemAppearance = prevFollow
        }
        AppSettings.shared.followsSystemAppearance = false
        AppSettings.shared.themePreset = .solarized

        let editor = QuickEditorView(
            item: SFTPItem(name: "nginx.conf", path: "/etc/nginx/nginx.conf", isDirectory: false, size: 128, permissions: 0o644),
            content: .constant("server { listen 80; }\n"),
            onSave: { _ in },
            onReload: { "server { listen 80; }\n" }
        )
        let editorHost = NSHostingView(rootView: editor.apexTheme())
        editorHost.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
        editorHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(editorHost.subviews.count, 0)

        let drawer = TransferDrawer(isExpanded: .constant(true))
        let drawerHost = NSHostingView(rootView: drawer.apexTheme())
        drawerHost.frame = NSRect(x: 0, y: 0, width: 320, height: 220)
        drawerHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(drawerHost.subviews.count, 0)

        for view in [
            AnyView(SSHTunnelModalView(store: store).apexTheme()),
            AnyView(UpdateSheetView().apexTheme()),
            AnyView(AboutView().apexTheme()),
            AnyView(ShortcutsSheetView().apexTheme())
        ] {
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.subviews.count, 0)
        }
    }

    // MARK: - 7. Active Tab & Monitor Session Metadata Live Sync

    func testActiveTabAndMonitorSyncWhenSessionEditedInStore() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ui-tab-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SessionStore(baseDirectory: tempDir)
        let session = Session(
            name: "198.51.100.10-1111",
            host: "198.51.100.10",
            port: 22,
            username: "root",
            authMethod: .agent,
            colorHex: "#0A84FF"
        )
        store.addSession(session)

        let tab = TerminalTabItem(session: session, sshClient: MockSSHSession(session: session))
        tab.split(mode: .vertical)
        defer { tab.tearDown() }

        XCTAssertEqual(tab.displayTitle, "198.51.100.10-1111")
        XCTAssertEqual(tab.panes[0].title, "198.51.100.10-1111")
        XCTAssertEqual(tab.panes[1].title, "198.51.100.10-1111 (分屏)")

        // External edit in SessionStore (e.g. Sidebar -> Edit Session while connecting/connected)
        var edited = session
        edited.name = "核心业务主库"
        edited.colorHex = "#30D158"
        store.updateSession(edited)

        WorkspaceView.syncActiveTabs([tab], with: store.sessions)
        XCTAssertEqual(tab.session.name, "核心业务主库")
        XCTAssertEqual(tab.session.colorHex, "#30D158")
        XCTAssertEqual(tab.displayTitle, "核心业务主库")
        XCTAssertEqual(tab.panes[0].session.name, "核心业务主库")
        XCTAssertEqual(tab.panes[0].title, "核心业务主库")
        XCTAssertEqual(tab.panes[1].title, "核心业务主库 (分屏)")

        // Explicit custom per-tab override stays intact across subsequent store edits
        tab.customTitle = "临时观察窗"
        var editedAgain = edited
        editedAgain.name = "核心业务主库-V2"
        store.updateSession(editedAgain)
        WorkspaceView.syncActiveTabs([tab], with: store.sessions)
        XCTAssertEqual(tab.session.name, "核心业务主库-V2")
        XCTAssertEqual(tab.displayTitle, "临时观察窗")

        // Local tab stays isolated from remote store entries
        let local = Session.local()
        let localTab = TerminalTabItem(session: local, sshClient: MockSSHSession(session: local))
        defer { localTab.tearDown() }
        WorkspaceView.syncActiveTabs([localTab], with: store.sessions)
        XCTAssertEqual(localTab.displayTitle, local.name)
    }

    // MARK: - 8. Group Share, Settings Tabs, ProcessInspector & Cross-Theme Regression

    func testGroupShareExportAndImportSheetsRenderCleanlyAcrossThemes() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ui-share-sheets-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SessionStore(baseDirectory: tempDir)
        let bastion = Session(name: "Bastion", host: "bastion.example.invalid", username: "ops", folder: "Core")
        let app = Session(name: "App01", host: "app01.example.invalid", username: "deploy", folder: "Prod", jumpServerChain: [bastion.id])
        store.addSession(bastion)
        store.addSession(app)

        let prevPreset = AppSettings.shared.themePreset
        let prevFollow = AppSettings.shared.followsSystemAppearance
        defer {
            AppSettings.shared.themePreset = prevPreset
            AppSettings.shared.followsSystemAppearance = prevFollow
        }
        AppSettings.shared.followsSystemAppearance = false

        for preset in [TerminalThemePreset.nativeLight, .modern, .solarized] {
            AppSettings.shared.themePreset = preset

            let exportSheet = GroupShareExportSheet(store: store, initialFolder: "Prod")
            let exportHost = NSHostingView(rootView: exportSheet.apexTheme())
            exportHost.frame = NSRect(x: 0, y: 0, width: 600, height: 610)
            exportHost.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(exportHost.subviews.count, 0)

            let importSheet = GroupShareImportSheet(store: store)
            let importHost = NSHostingView(rootView: importSheet.apexTheme())
            importHost.frame = NSRect(x: 0, y: 0, width: 600, height: 600)
            importHost.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(importHost.subviews.count, 0)
        }
    }

    func testSidebarLocalRowHasStableIDAndSettingsAllTabsRenderCleanly() {
        let local1 = Session.local(id: SidebarView.sidebarLocalRowID)
        let local2 = Session.local(id: SidebarView.sidebarLocalRowID)
        XCTAssertEqual(local1.id, local2.id, "Sidebar virtual local row must use a deterministic UUID")

        let prevPreset = AppSettings.shared.themePreset
        let prevFollow = AppSettings.shared.followsSystemAppearance
        defer {
            AppSettings.shared.themePreset = prevPreset
            AppSettings.shared.followsSystemAppearance = prevFollow
        }
        AppSettings.shared.followsSystemAppearance = false

        for preset in [TerminalThemePreset.nativeLight, .modern] {
            AppSettings.shared.themePreset = preset
            for tabIndex in 0..<6 {
                let settingsHost = NSHostingView(rootView: SettingsView(initialTab: tabIndex).apexTheme())
                let window = NSWindow(
                    contentRect: NSRect(x: 100, y: 100, width: 760, height: 560),
                    styleMask: [.titled, .closable, .resizable],
                    backing: .buffered,
                    defer: false
                )
                window.contentView = settingsHost
                window.makeKeyAndOrderFront(nil)
                settingsHost.layoutSubtreeIfNeeded()
                XCTAssertGreaterThan(settingsHost.subviews.count, 0, "Settings tab \(tabIndex) must render on \(preset.rawValue)")
                window.orderOut(nil)
            }
        }
    }

    func testNewUIBugFixesSourceGuards() throws {
        let root = repoRoot()

        let appSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexTerm/ApexTermApp.swift"), encoding: .utf8)
        XCTAssertTrue(appSource.contains(".onOpenURL {"), "ApexTermApp must register .onOpenURL for .aetherpack file opening")

        let workspaceSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/Workspace/WorkspaceView.swift"), encoding: .utf8)
        XCTAssertTrue(workspaceSource.contains(".id(tab.id)\n                    .frame(height: sftpHeight)"),
                      "SFTPTransferBoundView must key by tab.id so switching split panes preserves SFTP state")

        let sftpSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/SFTP/SFTPView.swift"), encoding: .utf8)
        XCTAssertTrue(sftpSource.contains("let isCustomBookmarked = bookmarkManager.customBookmarks.contains"),
                      "SFTPView must distinguish custom bookmarks from built-in presets for unbookmark action")
        XCTAssertTrue(sftpSource.contains("if item.isParentNavigationEntry {\n            navigateUp()"),
                      "Double-clicking '..' in SFTPView must navigateUp() cleanly")

        let metricSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/Dashboard/MetricCapsuleView.swift"), encoding: .utf8)
        let popoverRange = try XCTUnwrap(metricSource.range(of: "content.popover(isPresented: $isPresented"))
        let popoverSnippet = String(metricSource[popoverRange.upperBound...].prefix(180))
        XCTAssertTrue(popoverSnippet.contains(".apexTheme()"), "Standalone MetricCapsuleView popover must apply .apexTheme()")

        let processSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/Dashboard/ProcessInspectorView.swift"), encoding: .utf8)
        XCTAssertTrue(processSource.contains("if sshClient == nil, fetchedItems.isEmpty"),
                      "ProcessInspectorView must only inject sample preview data when sshClient is nil")

        let settingsSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/Settings/SettingsView.swift"), encoding: .utf8)
        XCTAssertTrue(settingsSource.contains("CloudSyncSettingsContent()"),
                      "BackupSettingsTab must embed CloudSyncSettingsContent")
        let cloudSyncSource = try String(contentsOf: root.appendingPathComponent("Sources/ApexUI/Settings/CloudSyncSettingsView.swift"), encoding: .utf8)
        XCTAssertTrue(cloudSyncSource.contains("pendingForceSyncAction") && cloudSyncSource.contains(".confirmationDialog("),
                      "CloudSyncSettingsContent must confirm destructive force overwrite actions")
    }
}
