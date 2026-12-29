import AppKit
import SwiftUI
import XCTest
@testable import ApexCore
@testable import ApexSSH
@testable import ApexUI
@testable import ApexTerminal

@MainActor
final class InterfaceConsistencyTests: XCTestCase {
    func testSyncPanelSeparatesFailureFromConnectionAndOverwriteActions() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ApexUI/Settings/CloudSyncSettingsView.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(source.contains("同步失败"))
        XCTAssertTrue(source.contains("更多操作"))
        XCTAssertFalse(source.contains("同步异常："))
        XCTAssertTrue(source.contains("if case .error = syncManager.syncStatus"))
        XCTAssertTrue(source.contains("pendingForceSyncAction = .overwriteCloud"))
        XCTAssertTrue(source.contains("pendingForceSyncAction = .overwriteLocal"))
    }

    func testSaveButtonExposesBusyStateWhileSpinnerIsDecorative() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ApexUI/SFTP/QuickEditorView.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(source.contains(#".accessibilityValue(isSaving ? "保存中" : "")"#))
        XCTAssertTrue(source.contains("isLoading: isSaving"))
        XCTAssertTrue(source.contains(".disabled(isSaving || isReloading)"))
    }

    func testMissingUpdateVersionIsNotRenderedAsAnEmptyLabel() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ApexUI/About/UpdateSheetView.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(source.contains(#"updateVersionLabel(updateManager.latestRelease?.version ?? "")"#))
    }

    func testEmptyFolderDropAcceptsOnlyLocalFileURLs() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(SFTPFileDropTarget.files(on: board).isEmpty)
        board.writeObjects([try XCTUnwrap(NSURL(string: "https://example.invalid/file"))])
        XCTAssertTrue(SFTPFileDropTarget.files(on: board).isEmpty)
        board.clearContents()
        let file = URL(fileURLWithPath: "/tmp/drag test.txt")
        board.writeObjects([file as NSURL])
        XCTAssertEqual(SFTPFileDropTarget.files(on: board), [file])
    }

    func testFinderDragKeepsTargetWhileApplicationActivates() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ApexUI/SFTP/SFTPView.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let activation = try XCTUnwrap(source.components(separatedBy: "NSApplication.didBecomeActiveNotification").last)
        XCTAssertTrue(activation.prefix(250).contains("!isDropTargeted"))
        let status = try XCTUnwrap(source.range(of: "if items.isEmpty && isLoading"))
        let receiver = try XCTUnwrap(source[status.lowerBound...].range(of: "SFTPFileDropTarget(targeted:"))
        let content = source[status.lowerBound..<receiver.lowerBound]
        XCTAssertTrue(content.contains("文件夹为空"))
        XCTAssertFalse(content.contains(".onDrop("), "Loading must not replace the active Finder target")
    }

    func testFilePanelUsesCompactStatusWhenShort() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ApexUI/SFTP/SFTPView.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(source.contains("ViewThatFits(in: .vertical)"))
        XCTAssertTrue(source.contains("filePanelStatus("))
    }

    func testOperationsFitMinimumWindow() {
        _ = NSApplication.shared
        let pods = NSHostingView(rootView: KubernetesOpsView(sshClient: nil, onOpenPodShell: { _ in }))
        XCTAssertLessThanOrEqual(pods.fittingSize.width, 720)
    }

    func testActionHeightsAcrossFontsAndStates() {
        _ = NSApplication.shared
        let settings = AppSettings.shared
        let original = settings.uiFontScale
        defer { settings.uiFontScale = original }
        for scale in UIFontScale.allCases {
            settings.uiFontScale = scale
            for size in [ControlSize.small, .regular] {
                let heights = [("取消", false), ("保存", true), ("Import SSH Key", false)].map { title, loading in
                    let button = ApexActionButton(title, icon: loading ? "checkmark" : nil, size: size,
                                                  isProminent: loading, isLoading: loading) {}
                    return NSHostingView(rootView: button).fittingSize.height
                }
                XCTAssertGreaterThanOrEqual(heights.min()!, size == .small ? 24 : 30)
                XCTAssertLessThanOrEqual(heights.max()! - heights.min()!, 0.5)
            }
        }
    }

    func testPaletteAvoidsRepeatingCategoryAsSubtitle() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let items = CommandPaletteModalView.buildItems(store: SessionStore(baseDirectory: temp), snapshots: [])
        XCTAssertFalse(items.isEmpty)
        XCTAssertFalse(items.contains { $0.subtitle == $0.category.rawValue })
    }

    func testLongFolderNamesAndEmptyStates() throws {
        let ui = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ApexUI")
        for (file, expected) in [("Sidebar/FolderManagerSheet", ".help(folder)"),
                                 ("Settings/KnownHostsSettingsView", ".help(manager.displayPath)"),
                                 ("SFTP/SFTPSupportingViews", "暂无外部编辑任务")] {
            let text = try String(contentsOf: ui.appendingPathComponent(file + ".swift"), encoding: .utf8)
            XCTAssertTrue(text.contains(expected), file)
        }
    }

    func testSheetHeadersAndStableHover() throws {
        let ui = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ApexUI")
        for path in ["Dashboard/ProcessInspectorView", "Dashboard/ContainerAndLogsSheets", "Dashboard/KubernetesOpsView",
                     "About/UpdateSheetView", "Sidebar/SessionEditModal", "Settings/SSHKeyVaultSettingsView", "Help/ShortcutsSheetView",
                     "Tunnel/SSHTunnelModalView", "Batch/BatchOperationsSheet", "Dashboard/ConnectionDoctorSheet",
                     "SFTP/SFTPFolderCompareSheet", "Settings/TriggerManagerSheet", "Sidebar/GroupShareImportSheet",
                     "Sidebar/GroupShareExportSheet", "Settings/AuditLogViewerSheet", "Settings/iCloudConflictDiffSheet"] {
            let source = try String(contentsOf: ui.appendingPathComponent(path + ".swift"), encoding: .utf8)
            XCTAssertTrue(source.contains(".apexHeaderIcon(") && source.contains(".apexHeaderTitle("), path)
        }
        let controls = try String(contentsOf: ui.appendingPathComponent("ApexStyle.swift"), encoding: .utf8)
        XCTAssertFalse(controls.contains(".scaleEffect(isHovered"))
    }
}

extension UILayoutPolishRegressionTests {
    func testExtendedVisualPreviewsIfRequested() throws {
        guard let path = ProcessInfo.processInfo.environment["APEX_CAPTURE_PREVIEW_DIR"], !path.isEmpty else { return }
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let store = SessionStore(baseDirectory: temp)
        let session = Session(name: "Development • West", host: "example.invalid", username: "demo", folder: "开发环境")
        store.sessions = [session]
        let settings = AppSettings.shared
        let saved = (settings.themePreset, settings.followsSystemAppearance, settings.uiFontScale)
        defer { (settings.themePreset, settings.followsSystemAppearance, settings.uiFontScale) = saved }
        settings.followsSystemAppearance = false
        for dark in [false, true] {
            settings.themePreset = dark ? .modern : .nativeLight
            settings.uiFontScale = dark ? .large : .standard
            func capture<V: View>(_ name: String, _ width: CGFloat, _ height: CGFloat, _ view: V) throws {
                let file = name + (dark ? "-large-dark.png" : "-light.png")
                try renderSnapshot(view.apexTheme(), size: CGSize(width: width, height: height), dark: dark,
                                   to: directory.appendingPathComponent(file))
            }
            let tab = TerminalTabItem(session: session, sshClient: MockSSHSession(session: session))
            tab.connectionState = .connected
            tab.activePane?.connectionState = .connected
            let workspace = WorkspaceView(store: store, activeTabs: .constant([tab]), selectedTabId: .constant(tab.id))
            try capture("active", 600, 400, workspace)
            tab.split(mode: .vertical, sshClient: MockSSHSession(session: session))
            try capture("split", 980, 620, workspace)
            let record = CommandExecutionRecord(commandText: "echo demo", promptStartLine: 0, commandStartLine: 0, outputStartLine: 1, exitCode: 1)
            try capture("timeline", 440, 280, TerminalCommandTimelineView(records: [record], onJumpToRecord: { _ in },
                        onCopyOutput: { _ in }, onRerun: { _ in }, onJumpPreviousFailed: {}))
            try capture("workspace", 360, 400, WorkspaceView(store: store, activeTabs: .constant([]), selectedTabId: .constant(nil)))
            try capture("sidebar", 200, 400, SidebarView(store: store, selectedSession: .constant(nil), onConnect: { _ in }))
            try capture("shortcuts", 580, 560, ShortcutsSheetView())
            try capture("palette", 400, 360, CommandPaletteModalView(store: store, isPresented: .constant(true)) { _ in })
            try capture("batch", 900, 600, BatchOperationsSheet(availableSessions: store.sessions))
            try capture("process", 720, 480, ProcessInspectorView(session: session, sshClient: nil, isPresented: .constant(true)))
            try capture("transfer", 360, 240, TransferDrawer(isExpanded: .constant(true)))
            for width: CGFloat in [240, 320, 680, 880] {
                try capture("files-\(Int(width))", width, 120,
                            SFTPView(currentPath: .constant("/example/long/path"), session: nil, connectionState: .disconnected))
            }
            let local = LocalDualPaneView(localPath: .constant(temp.path), remotePath: "/", remoteItems: [],
                                          isRemoteConnected: false, hasSelectedRemoteItems: false, onUploadURLs: { _ in },
                                          onDownloadSelectedRemoteToLocal: { _ in }, onDownloadRemoteItemsToLocal: { _, _ in })
            for width: CGFloat in [320, 680] {
                try capture("dual-\(Int(width))", width, 260, SFTPDualPaneLayout(local: local, remote: Text("远端文件")))
            }
            try capture("files", 600, 340, SFTPView(currentPath: .constant("/"), session: nil, connectionState: .disconnected))
            try capture("editor", 740, 520, QuickEditorView(
                item: SFTPItem(name: "sample.conf", path: "/sample.conf", isDirectory: false, size: 10, permissions: 0o644),
                content: .constant("mode = demo"), onSave: { _ in }, onReload: { "mode = demo" }))
            try capture("share", 600, 580, GroupShareImportSheet(store: store))
            try capture("export", 600, 580, GroupShareExportSheet(store: store))
            try capture("audit", 780, 540, AuditLogViewerSheet(logDirectoryPath: temp.path))
            try capture("trigger", 760, 560, TriggerManagerSheet(store: store))
            try capture("tunnel", 720, 480, SSHTunnelModalView(store: store))
            try capture("quick", 352, 480, MenuBarQuickConnectView(store: store, onShowMainWindow: {}))
            let longFolder = String(repeating: "生产环境 · ", count: 8) + "北区"
            store.createFolder(name: longFolder)
            try capture("group-editor", FolderStylePickerContent.iconGridWidth + 32, 320,
                        SidebarFolderStyleSheet(store: store, folderName: longFolder))
            try capture("groups-min", 540, 420, FolderManagerSheet(store: store))
            try capture("group-new-session", 460, 400, SessionEditModal(session: nil, initialFolder: longFolder, onSave: { _ in }))
            try capture("edit-session", 580, 590, SessionEditModal(session: session, onSave: { _ in }))
            try capture("clone-session", 580, 590, SessionEditModal(session: session, isCloning: true, onSave: { _ in }))
            let config = temp.appendingPathComponent("config")
            try "Host demo\n HostName example.invalid\n User demo\n".write(to: config, atomically: true, encoding: .utf8)
            try capture("ssh-import", 560, 440, SSHConfigImportSheet(store: store, configURL: config))
            try capture("sync-diff", 640, 500, iCloudConflictDiffSheet(diff: nil, errorMessage: "离线预览", onApplyStrategy: { _ in }))
            let lock = AppLockManager(userDefaults: InMemoryTestUserDefaults())
            lock.lockNow()
            try capture("lock", 600, 400, AppLockOverlayView(lockManager: lock))
            try capture("tunnel-popover", 360, 250, WorkspaceTunnelPopoverContent(tunnelManager: .shared, store: store,
                        activeSessionID: nil, onOpenFullManager: {}))
            try capture("sync-popover", 320, 480, SyncStatusTitlebarPill().popoverContent(isManualSyncing: false))
            try capture("external", 360, 280, SFTPExternalEditPopover(manager: .shared, sessions: [], onError: { _ in }, onClose: {}))
            try capture("metrics", 300, 500, MetricDetailView(historyStore: ObservableMetricsHistory(), monitoringEnabled: true,
                        connectionActive: false, connectionConnecting: false, isPinned: true, sessionLabel: "demo",
                        onTogglePin: {}, onDismiss: {}))
            let history = ObservableMetricsHistory()
            for index in 0..<12 {
                history.append(ServerMetricsSnapshot(
                    timestamp: Date().addingTimeInterval(Double(index - 12)), cpuUsagePercent: Double(index * 4),
                    cpuCores: 16, cpuModel: "Example CPU with a long model description",
                    memoryTotalBytes: 64 << 30, memoryUsedBytes: 32 << 30, swapTotalBytes: 8 << 30,
                    networkRxBytesPerSec: 1024, networkTxBytesPerSec: 4096,
                    diskTotalBytes: 1024 << 30, diskUsedBytes: 900 << 30,
                    topProcesses: [ProcessMetricItem(pid: 123, user: "demo", cpuPercent: 15, memPercent: 8, command: "sample")]
                ))
            }
            for width: CGFloat in [160, 240, 372] {
                try capture("metrics-\(Int(width))", width, 750, ScrollView {
                    MetricDetailView(historyStore: history, monitoringEnabled: true, connectionActive: true,
                                     connectionConnecting: false, isPinned: true, sessionLabel: "Development • West",
                                     serverHost: "example.invalid", serverPort: 22, onTogglePin: {}, onDismiss: {})
                })
            }
            try capture("trigger-editor", 480, 470, TriggerRuleEditorSheet(existingTrigger: nil, availableGroups: [], onSave: { _ in }))
            try capture("command-editor", 460, 350, AddSnippetSheet(isEditing: false, title: .constant(""),
                        command: .constant(""), category: .constant(""), autoExecute: .constant(false), onSave: {}, onCancel: {}))
            try capture("variables", 480, 360, VariableInputSheet(snippet: Snippet(title: "预览", command: "echo {{message}}"),
                        variableValues: .constant([:]), onConfirm: { _ in }, onCancel: {}))
            try capture("commands", 460, 50, QuickCommandBarView(store: store, isVisible: .constant(true), onExecuteCommand: { _ in }))
            try capture("broadcast", 460, 66, BroadcastBar(isBroadcastActive: .constant(true), targetCount: 2, onBroadcastSubmit: { _ in }))
            let service = SystemdServiceItem(name: "demo", activeState: "active")
            try capture("services", 520, 460, SystemdAllServicesSheet(services: [service], onSelectService: { _ in }))
            try capture("service-log", 720, 500, RemoteLogViewerSheet(target: .systemd(service), sshClient: nil, onServiceMutated: {}))
            try capture("k8s", 720, 460, KubernetesOpsView(sshClient: nil, onOpenPodShell: { _ in }))
            let pod = KubernetesPodItem(name: "demo", namespace: "example", phase: "Running")
            try capture("pod-log", 740, 520, KubernetesPodLogsSheet(pod: pod, sshClient: nil))
            let tunnel = SSHTunnel(name: "Demo", type: .local, sessionId: session.id, bindPort: 8080, targetPort: 80)
            try capture("tunnel-editor", 520, 520, AddOrEditTunnelSheet(existingTunnel: tunnel, initialAutoReconnect: false,
                        sessions: store.sessions, onSave: { _, _ in }, onCancel: {}))
            try capture("tunnel-log", 620, 420, TunnelLogViewerSheet(tunnel: tunnel, tunnelManager: .shared))
            try capture("tunnel-diagnosis", 560, 420, TunnelDiagnosticsSheet(tunnel: tunnel, session: nil,
                        availableSessions: [], tunnelManager: .shared))
            let item = SFTPItem(name: "demo.log", path: "/demo.log", isDirectory: false, size: 10, permissions: 0o644)
            try capture("inspector", 540, 540, SFTPFileInspectorSheet(item: item, session: nil))
            try capture("tail", 760, 520, RemoteLogTailSheet(item: item, session: nil))
            try capture("diff", 800, 560, QuickEditorDiffSheet(fileName: item.name, snapshot: .build(localText: "a", remoteText: "b"), onUseRemote: {}))
            try capture("compare", 880, 600, SFTPFolderCompareSheet(initialLocalPath: temp.path, remotePath: "/",
                        remoteItems: [item], includeHiddenFiles: false, session: nil, onSyncCompleted: { _ in }))
            try capture("dir-diff", 760, 520, SFTPDirectoryDiffSheet(localDirectory: temp.path, remoteDirectory: "/",
                        entries: [], onUploadItems: { _ in }, onDownloadItems: { _ in }))
            let updater = UpdateManager.shared
            let savedStatus = updater.status
            defer { updater.status = savedStatus }
            let savedRelease = updater.latestRelease
            defer { updater.latestRelease = savedRelease }
            let sample = ReleaseInfo(version: "2.1.0", releaseDate: "2026-12-28", title: "AetherTerm",
                                     notes: String(repeating: "### 体验优化\n- **终端分屏** 支持在窄窗口内调整分隔条。\n", count: 12),
                                     downloadUrl: "https://example.invalid", packageSize: 9_800_000)
            updater.latestRelease = sample
            let states: [(String, UpdateCheckStatus)] = [
                ("available", .updateAvailable(sample)), ("installed", .upToDate(currentVersion: sample.version)),
                ("idle", .idle), ("checking", .checking), ("current", .upToDate(currentVersion: "2.0.0")),
                ("progress", .downloading(progress: 0.42, totalBytes: 10000, receivedBytes: 4200)),
                ("install", .preparing(message: "正在校验签名与解压更新包…")),
                ("restart", .readyToRestart(version: sample.version, stagingAppURL: temp)),
                ("failure", .failed(String(repeating: "更新服务暂时无法连接。", count: 18)))
            ]
            for (name, state) in states {
                updater.status = state
                try capture("update-" + name, UpdateSheetView.sheetWidth, UpdateSheetView.sheetHeight, UpdateSheetView())
            }
            updater.status = savedStatus
            updater.latestRelease = savedRelease
            for tab in 0..<6 {
                try capture("settings-\(tab)", SettingsView.contentWidth, 512, SettingsView(initialTab: tab))
            }
        }
    }
}
