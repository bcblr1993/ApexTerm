import SwiftUI
import AppKit
import ApexCore
import ApexSSH
import ApexUI
import ApexTerminal

@MainActor
final class VerificationAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct ThemeVerificationApp: App {
    @NSApplicationDelegateAdaptor(VerificationAppDelegate.self) private var appDelegate
    @ObservedObject private var settings = AppSettings.shared
    private let store: SessionStore
    @State private var tabs: [TerminalTabItem] = []
    @State private var selectedID: UUID?
    @State private var selectedSession: Session?
    @State private var scene = ProcessInfo.processInfo.environment["APEX_QA_SCENE"] ?? "main"

    // Exercise the file toolbar at both ends of the production sidebar range.
    // This controls only the starting QA geometry; tests still resize by mouse.
    private var fixedSidebarWidth: CGFloat? {
        guard let width = ProcessInfo.processInfo.environment["APEX_QA_INITIAL_SIDEBAR_WIDTH"].flatMap(Double.init),
              width.isFinite, (260...370).contains(width) else { return nil }
        return CGFloat(width)
    }
    @State private var editorContent = "# 示例配置\nserver=demo\nport=22\n"
    @State private var updatePresented = true
    @State private var editorPresented = true
    @State private var importPresented = true
    @State private var editorSaveAttempts = 0
    @State private var editorReloadAttempts = 0
    private let telemetry = QAProcessTelemetry()
    private let tab: TerminalTabItem
    private let importConfigURL: URL
    init() {
        let environment = ProcessInfo.processInfo.environment
        let bundleID = Bundle.main.bundleIdentifier ?? "verification"
        let testRun = environment["APEX_QA_UI_RUN_ID"].flatMap(UUID.init(uuidString:))
        if testRun != nil {
            precondition(bundleID.hasPrefix("com.apexterm.qa."), "Only isolated QA applications may reset test settings")
            AppSettings.shared.resetToDefaults()
            // Manual disconnect/reconnect must remain observable through the AX round trip.
            AppSettings.shared.isAutoReconnectEnabled = false
            if environment["APEX_QA_HIDE_DOTFILES"] == "1" {
                AppSettings.shared.showHiddenFiles = false
            }
            UserDefaults.standard.set(true, forKey: "workspace.filesVisible")
            UserDefaults.standard.set(0.70, forKey: "workspace.filesSplitRatio")
        }
        if let name = environment["APEX_QA_THEME"], let theme = TerminalThemePreset(rawValue: name) {
            AppSettings.shared.themePreset = theme
        }
        let directoryName = "store-" + bundleID + (testRun.map { "-" + $0.uuidString } ?? "")
        let directory = qaRepositoryRoot.appendingPathComponent("outputs/macos27/qa/" + directoryName)
        store = SessionStore(baseDirectory: directory)
        importConfigURL = directory.appendingPathComponent("ssh-config")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let importConfig = environment["APEX_QA_IMPORT_CONFIG"] == "empty" ? "# Empty acceptance configuration\n" : "Host qa-demo\n    HostName 192.0.2.10\n    User demo\n"
        try? importConfig.write(to: importConfigURL, atomically: true, encoding: .utf8)
        let realHost = environment["APEX_QA_REAL_HOST"]
        var session = Session(name: "主题验收 · 演示", host: realHost ?? "192.0.2.10", username: environment["APEX_QA_REAL_USER"] ?? "demo", authMethod: .password(keychainRef: ""), agentlessMonitorEnabled: environment["APEX_QA_MONITOR"] != "0")
        if environment["APEX_QA_SESSION_AUTH"] == "private-key" {
            session.authMethod = .privateKey(keychainRef: "synthetic-key-reference", passphraseRef: "synthetic-passphrase-reference")
            session.jumpServerId = UUID(uuidString: "00000000-0000-0000-0000-000000000123")
            session.keepAliveIntervalSeconds = 47
            session.createdAt = Date(timeIntervalSince1970: 1_700_000_000)
            session.lastConnectedAt = Date(timeIntervalSince1970: 1_700_000_100)
        }
        store.sessions = [session]
        #if !APEX_BASELINE
        if environment["APEX_QA_TRANSFER_RECORDS"] == "1" {
            let manager = TransferManager.shared
            let upload = manager.beginExternalTransfer(fileName: "ui-upload.txt", remotePath: "/ui-fixture/ui-upload.txt", localURL: directory.appendingPathComponent("ui-upload.txt"), direction: .upload, totalBytes: 128)
            manager.completeExternalTransfer(taskId: upload)
            let download = manager.beginExternalTransfer(fileName: "ui-download.txt", remotePath: "/ui-fixture/ui-download.txt", localURL: directory.appendingPathComponent("ui-download.txt"), direction: .download, totalBytes: 256)
            manager.failExternalTransfer(taskId: download, error: NSError(domain: "ApexTerm.QA", code: 54, userInfo: [NSLocalizedDescriptionKey: "受控传输中断"]))
        }
        if environment["APEX_QA_TRANSFER_RECORDS"] == "active" {
            for name in ["ui-cancel.txt", "ui-keep-active.txt"] {
                let id = TransferManager.shared.beginExternalTransfer(fileName: name, remotePath: "/ui-fixture/" + name, localURL: directory.appendingPathComponent(name), direction: .upload, totalBytes: 1024)
                TransferManager.shared.updateExternalProgress(taskId: id, fraction: 0.5, transferredBytes: 512)
            }
        }
        #endif
        let client: SSHSessionProtocol = realHost != nil
            ? NativeSSHSession(session: session)
            : environment["APEX_QA_FILES"].map { QAFileSession(session: session, mode: $0) } ?? MockSSHSession(session: session)
        tab = TerminalTabItem(session: session, sshClient: client)
        // Keep the controlled retry failure visible until the user requests retry.
        // Activation and the mock shell's directory notification otherwise refresh it.
        if environment["APEX_QA_FILES"] == "failure-once" {
            tab.isDirectoryLinkageEnabled = false
            tab.currentRemotePath = "/etc"
        }
        if let remotePath = environment["APEX_QA_REMOTE_PATH"] { tab.currentRemotePath = remotePath }
        _tabs = State(initialValue: [tab])
        _selectedID = State(initialValue: tab.id)
        _selectedSession = State(initialValue: session)
        let initialConnectionState: SSHConnectionState =
            (environment["APEX_QA_FILES"] == "failure-once" && environment["APEX_QA_CONNECT"] == "1")
            ? .disconnected
            : .connected
        tab.connectionState = initialConnectionState
        tab.panes[0].connectionState = initialConnectionState
        if environment["APEX_QA_SCENE"] == "metrics", !["waiting", "disabled", "connecting"].contains(environment["APEX_QA_METRICS_STATE"] ?? "live") {
            let end = environment["APEX_QA_METRICS_STATE"] == "stale" ? Date().addingTimeInterval(-60) : Date()
            for index in 0..<20 {
                tab.metricsHistory.append(ServerMetricsSnapshot(timestamp: end.addingTimeInterval(Double(index - 20) * 2), cpuUsagePercent: Double(15 + index % 8 * 4), memoryTotalBytes: 8_589_934_592, memoryUsedBytes: UInt64(2_000_000_000 + index * 40_000_000)))
            }
            tab.metricsHistory.append(ServerMetricsSnapshot(timestamp: environment["APEX_QA_METRICS_STATE"] == "stale" ? Date().addingTimeInterval(-60) : Date(), cpuUsagePercent: 24, cpuCores: 8, cpuModel: "示例服务器", memoryTotalBytes: 8_589_934_592, memoryUsedBytes: 3_221_225_472))
        }
        if let lines = ProcessInfo.processInfo.environment["APEX_QA_LINES"].flatMap(Int.init), lines > 0 {
            _editorContent = State(initialValue: (0..<lines).map { "配置行 \($0) = 示例内容" }.joined(separator: "\n"))
        }
        if environment["APEX_QA_WEBSITE_CAPTURE"] != nil {
            tab.ringBuffer.appendStream("""
            demo@web-01:~$ systemctl status nginx
            ● nginx.service — A high performance web server
               Loaded: loaded (/lib/systemd/system/nginx.service; enabled)
               Active: \u{1B}[32mactive (running)\u{1B}[0m
            demo@web-01:~$ tail -n 4 /var/log/app.log
            \u{1B}[32mINFO\u{1B}[0m  HTTP server listening on :8080
            \u{1B}[32mINFO\u{1B}[0m  Health check passed · 12 ms
            \u{1B}[33mWARN\u{1B}[0m  Retry scheduled for background task
            \u{1B}[32mINFO\u{1B}[0m  Deployment complete · all services healthy
            demo@web-01:~$ ls -lh
            drwxr-xr-x  4 demo demo 4.0K Oct  8 09:00 config
            drwxr-xr-x  6 demo demo 4.0K Oct  8 09:00 logs
            -rw-r--r--  1 demo demo  128 Oct  8 09:00 README.md
            demo@web-01:~$
            """)
        } else {
        tab.ringBuffer.appendStream("demo@host $ ls\n\u{1B}[31mERROR demo\u{1B}[0m\n\u{1B}[32mOK demo\u{1B}[0m\n\u{1B}[33mWARN demo\u{1B}[0m\n")
        }
    }
    var body: some Scene {
        WindowGroup("ApexTerm 主题验收 · " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Verification")) {
            Group {
            if scene == "editor" {
                QuickEditorView(item: SFTPItem(name: "demo.conf", path: "/demo.conf", isDirectory: false), content: $editorContent, onSave: { _ in try await Task.sleep(for: .seconds(8)) }, onReload: { "# 远端配置\nserver=demo\n" })
            } else if scene == "editor-sheet" {
                VStack {
                    Text("编辑器弹窗验收")
                    Button("显示编辑器") { editorPresented = true }
                }
                .frame(width: 900, height: 650)
                .sheet(isPresented: $editorPresented) {
                    QuickEditorView(item: SFTPItem(name: "demo.conf", path: "/demo.conf", isDirectory: false), content: $editorContent, onSave: { _ in
                        editorSaveAttempts += 1
                        let attempt = editorSaveAttempts
                        let requestedDelay = Double(ProcessInfo.processInfo.environment["APEX_QA_EDITOR_SAVE_DELAY"] ?? "") ?? 2
                        let delay = requestedDelay.isFinite ? min(15, max(0, requestedDelay)) : 2
                        try await Task.sleep(for: .seconds(delay))
                        let mode = ProcessInfo.processInfo.environment["APEX_QA_EDITOR_SAVE"]
                        if mode == "failure" || (mode == "failure-once" && attempt == 1) {
                            throw NSError(domain: "ApexTerm.QA", code: 13, userInfo: [NSLocalizedDescriptionKey: "验收模拟：远端写入权限不足"])
                        }
                    }, onReload: {
                        editorReloadAttempts += 1
                        if ProcessInfo.processInfo.environment["APEX_QA_EDITOR_RELOAD"] == "failure-once" && editorReloadAttempts == 1 {
                            throw NSError(domain: "ApexTerm.QA", code: 54, userInfo: [NSLocalizedDescriptionKey: "验收模拟：远端读取中断"])
                        }
                        return "# 远端配置\nserver=demo\n"
                    })
                    .apexTheme()
                }
            } else if scene == "settings" {
                SettingsView(initialTab: 1)
            } else if scene == "about" {
                AboutView()
            } else if scene == "update" {
                VStack {
                    Text("更新弹窗验收")
                    Button("显示更新弹窗") { updatePresented = true }
                }
                .frame(width: 560, height: 360)
                .sheet(isPresented: $updatePresented) { UpdateSheetView() }
            } else if scene == "shortcuts" {
                ShortcutsSheetView()
            } else if scene == "transfers" {
                TransferDrawer(isExpanded: .constant(true))
            } else if scene == "metrics" {
                MetricCapsuleView(historyStore: tab.metricsHistory, monitoringEnabled: !["disabled", "disabled-history"].contains(ProcessInfo.processInfo.environment["APEX_QA_METRICS_STATE"] ?? "live"), connectionActive: !["disconnected-history", "connecting", "connecting-history"].contains(ProcessInfo.processInfo.environment["APEX_QA_METRICS_STATE"] ?? "live"), connectionConnecting: ["connecting", "connecting-history"].contains(ProcessInfo.processInfo.environment["APEX_QA_METRICS_STATE"] ?? "live"))
            } else if scene == "import-sheet" {
                #if APEX_BASELINE
                Text("旧版导入界面请使用正式 App 验证")
                #else
                VStack {
                    Text("导入弹窗验收")
                    Button("显示导入弹窗") { importPresented = true }
                }
                .frame(width: 700, height: 550)
                .sheet(isPresented: $importPresented) {
                    SSHConfigImportSheet(store: store, configURL: importConfigURL)
                }
                #endif
            } else if scene == "import" {
                #if APEX_BASELINE
                Text("旧版导入界面请使用正式 App 验证")
                #else
                SSHConfigImportSheet(store: store, configURL: importConfigURL)
                #endif
            } else if scene == "session" {
                SessionEditModal(session: store.sessions.first, onSave: { saved in
                    guard ProcessInfo.processInfo.environment["APEX_QA_SESSION_AUTH"] == "private-key" else { return }
                    let resultURL = qaRepositoryRoot.appendingPathComponent("outputs/macos27/qa/session-private-key-saved.json")
                    do {
                        try JSONEncoder().encode(saved).write(to: resultURL, options: .atomic)
                    } catch {
                        NSLog("Unable to write synthetic session acceptance result: %@", error.localizedDescription)
                    }
                })
            } else {
            NavigationSplitView {
                SidebarView(store: store, selectedSession: $selectedSession, onConnect: { _ in }, onRunSnippet: { _ in })
                    .frame(minWidth: fixedSidebarWidth ?? 260,
                           idealWidth: fixedSidebarWidth ?? 290,
                           maxWidth: fixedSidebarWidth ?? 370)
            } detail: {
                WorkspaceView(store: store, activeTabs: $tabs, selectedTabId: $selectedID)
            }
            .navigationSplitViewStyle(.balanced)
            }
            }
            .apexTheme()
            .onReceive(tab.metricsHistory.$snapshots) { snapshots in
                if let path = ProcessInfo.processInfo.environment["APEX_QA_METRICS_RESULT"],
                   let latest = snapshots.last {
                    let record: [String: Any] = ["timestamp": latest.timestamp.timeIntervalSince1970,
                                                 "count": snapshots.count]
                    if let data = try? JSONSerialization.data(withJSONObject: record) {
                        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
                    }
                }
            }
            .frame(minWidth: scene == "main" ? 960 : 0, minHeight: scene == "main" ? 640 : 0)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                for activeTab in tabs {
                    for pane in activeTab.panes {
                        (pane.sshClient as? NativeSSHSession)?.terminatePTYProcess()
                    }
                }
            }
            .onChange(of: scene) { _, page in
                if page == "metrics" {
                    for index in 0..<20 {
                        tab.metricsHistory.append(ServerMetricsSnapshot(timestamp: Date().addingTimeInterval(Double(index - 20) * 2), cpuUsagePercent: Double(15 + index % 8 * 4), memoryTotalBytes: 8_589_934_592, memoryUsedBytes: UInt64(2_000_000_000 + index * 40_000_000)))
                    }
                    tab.metricsHistory.append(ServerMetricsSnapshot(cpuUsagePercent: 24, cpuCores: 8, cpuModel: "示例服务器", memoryTotalBytes: 8_589_934_592, memoryUsedBytes: 3_221_225_472))
                }
                let sizes: [String: NSSize] = ["main": NSSize(width: 1100, height: 760), "settings": NSSize(width: 720, height: 512), "session": NSSize(width: 580, height: 600), "about": NSSize(width: 520, height: 650), "shortcuts": NSSize(width: 580, height: 590), "editor": NSSize(width: 900, height: 650), "transfers": NSSize(width: 900, height: 420), "metrics": NSSize(width: 500, height: 300), "import": NSSize(width: 620, height: 500)]
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(100))
                    NSApplication.shared.windows.first(where: { $0.isVisible && $0.contentView != nil })?.setContentSize(sizes[page] ?? NSSize(width: 1100, height: 760))
                }
            }
            .task {
                if scene == "update" {
                    switch ProcessInfo.processInfo.environment["APEX_QA_UPDATE_STATE"] {
                    case "checking": UpdateManager.shared.status = .checking
                    case "failed": UpdateManager.shared.status = .failed("验收模拟：更新服务器暂时不可用，请稍后重试。")
                    case "available": UpdateManager.shared.status = .updateAvailable(ReleaseInfo(version: "9.9.9", releaseDate: "2026-09-27", title: "UI验收版本", notes: "UI验收更新说明：保留主题与会话设置。", downloadUrl: "https://example.com/apexterm-ui-fixture"))
                    default: UpdateManager.shared.status = .upToDate(currentVersion: "1.3.0")
                    }
                }
                // The initial scene does not trigger onChange, and restored window geometry
                // can be smaller than a fixed-size form. Apply its real content size once.
                if scene == "session" || scene == "shortcuts" {
                    try? await Task.sleep(for: .milliseconds(100))
                    NSApplication.shared.windows.first(where: { $0.isVisible && $0.contentView != nil })?.setContentSize(scene == "shortcuts" ? NSSize(width: 580, height: 590) : NSSize(width: 560, height: 560))
                }
                // A controlled starting width allows VM rendering checks without
                // substituting a fixture for the separate resize interaction tests.
                if scene == "main",
                   let width = ProcessInfo.processInfo.environment["APEX_QA_INITIAL_WINDOW_WIDTH"].flatMap(Double.init),
                   width.isFinite,
                   let window = NSApplication.shared.windows.first(where: { $0.isVisible && $0.contentView != nil }),
                   let screen = window.screen {
                    window.setContentSize(NSSize(width: min(max(960, width), screen.visibleFrame.width),
                                                 height: window.contentView?.bounds.height ?? 680))
                    window.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - window.frame.width / 2,
                                                  y: screen.visibleFrame.midY - window.frame.height / 2))
                }
                if let capturePath = ProcessInfo.processInfo.environment["APEX_QA_WEBSITE_CAPTURE"] {
                    await captureWebsiteScreens(to: URL(fileURLWithPath: capturePath))
                    return
                }
                telemetry.start()
                if let path = ProcessInfo.processInfo.environment["APEX_QA_IME_STATE_PATH"] {
                    Task { @MainActor in
                        while !Task.isCancelled {
                            let terminal = NSApp.keyWindow?.firstResponder as? NativeTerminalView
                            let state: [String: Any] = [
                                "focused": terminal != nil,
                                "marked": terminal?.hasMarkedText() ?? false,
                                "source": terminal?.inputContext?.selectedKeyboardInputSource ?? "none",
                                "alternate": terminal?.ringBuffer?.isInAlternateScreen ?? false
                            ]
                            if let data = try? JSONSerialization.data(withJSONObject: state) {
                                try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
                            }
                            do { try await Task.sleep(for: .milliseconds(100)) }
                            catch { return }
                        }
                    }
                }
                if ProcessInfo.processInfo.environment["APEX_QA_KEY_DIAGNOSTICS"] == "1" {
                    var observedTerminals = Set<ObjectIdentifier>()
                    NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                        let terminal = NSApp.keyWindow?.firstResponder as? NativeTerminalView
                        if let terminal, observedTerminals.insert(ObjectIdentifier(terminal)).inserted,
                           let originalInput = terminal.onInput {
                            terminal.onInput = { data in
                                let record = "QA_INPUT bytes=\(data.count) escapeBytes=\(data.filter { $0 == 27 }.count) carriageReturns=\(data.filter { $0 == 13 }.count)\n"
                                recordQAKeyDiagnostic(record)
                                originalInput(data)
                            }
                        }
                        let record = "QA_KEY code=\(event.keyCode) modifiers=\(event.modifierFlags.rawValue) terminal=\(terminal != nil) marked=\(terminal?.hasMarkedText() ?? false) input=\(terminal?.onInput != nil) bufferMatches=\(terminal?.ringBuffer === tab.ringBuffer) alternate=\(terminal?.ringBuffer?.isInAlternateScreen ?? false) source=\(terminal?.inputContext?.selectedKeyboardInputSource ?? "none")\n"
                        recordQAKeyDiagnostic(record)
                        if let terminal {
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(1))
                                let lines = tab.ringBuffer.tailLines(count: 20)
                                let bufferError = lines.contains { $0.contains("command not found") }
                                let viewError = terminal.string.contains("command not found")
                                let record = "QA_DISPLAY committed=\(tab.ringBuffer.committedLineCount) viewChars=\(terminal.string.utf16.count) commandErrorInBuffer=\(bufferError) commandErrorInView=\(viewError)\n"
                                FileHandle.standardError.write(Data(record.utf8))
                            }
                        }
                        return event
                    }
                }
                if let delay = ProcessInfo.processInfo.environment["APEX_QA_ACTIVATE_DELAY"].flatMap(Double.init) {
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(delay))
                        if let window = NSApplication.shared.windows.first(where: { $0.isVisible && $0.contentView != nil }) {
                            window.makeKeyAndOrderFront(nil)
                            @MainActor func terminal(in view: NSView) -> NativeTerminalView? {
                                if let terminal = view as? NativeTerminalView { return terminal }
                                for child in view.subviews { if let result = terminal(in: child) { return result } }
                                return nil
                            }
                            if let content = window.contentView, let terminal = terminal(in: content) { window.makeFirstResponder(terminal) }
                        }
                        NSApplication.shared.activate(ignoringOtherApps: true)
                    }
                }
                NSApplication.shared.setActivationPolicy(.regular)
                if ProcessInfo.processInfo.environment["APEX_QA_RAISE_WINDOW"] == "1" {
                    for _ in 0..<10 {
                        if NSApplication.shared.windows.contains(where: { $0.isVisible }) { break }
                        try? await Task.sleep(for: .milliseconds(20))
                    }
                    // Isolate QA input from unrelated floating review windows on the test desktop.
                    for window in NSApplication.shared.windows where window.isVisible {
                        // Finder drag acceptance must use production window ordering.
                        window.level = ProcessInfo.processInfo.environment["APEX_QA_SIDE_BY_SIDE"] == "1"
                            ? .normal : NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
                        if ProcessInfo.processInfo.environment["APEX_QA_SIDE_BY_SIDE"] == "1", let screen = window.screen {
                            let visible = screen.visibleFrame
                            window.setFrame(NSRect(x: visible.minX, y: visible.maxY - 700, width: max(960, visible.width / 2), height: 700), display: true)
                        }
                        window.makeKeyAndOrderFront(nil)
                    }
                }
                if ProcessInfo.processInfo.environment["APEX_QA_SOAK"] != "1" { NSApplication.shared.activate(ignoringOtherApps: true) }
                if ProcessInfo.processInfo.environment["APEX_QA_CONNECT"] == "1" || ProcessInfo.processInfo.environment["APEX_QA_SOAK"] == "1" {
                    try? await tab.sshClient.connect()
                    tab.connectionState = tab.sshClient.connectionState
                }
                if ProcessInfo.processInfo.environment["APEX_QA_SOAK"] == "1" {
                    await runSoak()
                }
            }
        }
        .windowToolbarStyle(.unifiedCompact(showsTitle: true))
        .commands {
            CommandGroup(after: .pasteboard) {
                Button("查找…") {
                    if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isEditable, !editor.isFieldEditor {
                        let action = NSMenuItem()
                        action.tag = NSTextFinder.Action.showFindInterface.rawValue
                        editor.performTextFinderAction(action)
                    } else {
                        NotificationCenter.default.post(name: NSNotification.Name("TriggerSFTPFind"), object: nil)
                        NotificationCenter.default.post(name: NSNotification.Name("TriggerTerminalFind"), object: nil)
                    }
                }
                .keyboardShortcut("f", modifiers: .command)
            }
            CommandMenu("验收页面") {
                ForEach(["main", "editor", "settings", "session", "about", "shortcuts", "transfers", "metrics", "import", "import-sheet"], id: \.self) { page in
                    Button(page) {
                        if page == "import-sheet" { importPresented = true }
                        scene = page
                    }
                }
            }
            CommandMenu("验收主题") {
                ForEach(TerminalThemePreset.selectablePresets, id: \.self) { theme in
                    Button(theme.rawValue) { settings.themePreset = theme }
                }
            }
            if ProcessInfo.processInfo.environment["APEX_QA_UI_RUN_ID"] != nil {
                CommandMenu("验收操作") {
                    Button("切换系统拼音") {
                        @MainActor func terminal(in view: NSView) -> NativeTerminalView? {
                            if let terminal = view as? NativeTerminalView { return terminal }
                            for child in view.subviews { if let result = terminal(in: child) { return result } }
                            return nil
                        }
                        if let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }),
                           let content = window.contentView, let terminal = terminal(in: content) {
                            window.makeFirstResponder(terminal)
                            terminal.inputContext?.activate()
                            terminal.inputContext?.selectedKeyboardInputSource = "com.apple.inputmethod.SCIM.ITABC"
                        }
                    }
                    .keyboardShortcut("p", modifiers: [.command, .option, .shift])
                    Button("断开测试终端") {
                        Task { @MainActor in
                            // Act on the displayed State-backed tabs, including split panes.
                            // The seed tab is not the authoritative live workspace collection.
                            for activeTab in tabs {
                                for pane in activeTab.panes {
                                    await pane.sshClient.disconnect()
                                    pane.connectionState = pane.sshClient.connectionState
                                }
                                activeTab.connectionState = activeTab.activePane?.connectionState ?? .disconnected
                            }
                        }
                    }
                    .keyboardShortcut("x", modifiers: [.command, .option, .shift])
                }
            }
        }
    }
    @MainActor
    private func captureWebsiteScreens(to directory: URL) async {
        guard Bundle.main.bundleIdentifier?.hasPrefix("com.apexterm.qa.") == true else { return }
        let themes: [(String, TerminalThemePreset)] = [
            ("classic", .nativeLight), ("modern", .modern), ("tokyo", .tokyo),
            ("mocha", .mocha), ("nord", .nord), ("dracula", .dracula),
            ("latte", .latte), ("onedark", .onedark), ("gruvbox", .gruvbox),
            ("everforest", .everforest), ("rosepine", .rosepine), ("solarized", .solarized),
        ]
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            UserDefaults.standard.set(true, forKey: "workspace.filesVisible")
            for (id, theme) in themes {
                settings.themePreset = theme
                for page in ["main", "editor", "settings", "about"] {
                    scene = page
                    editorPresented = true
                    try await Task.sleep(for: .milliseconds(800))
                    guard let window = NSApplication.shared.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.sheetParent == nil && $0.level == .normal }) else {
                        throw NSError(domain: "WebsiteCapture", code: 1)
                    }
                    if page == "main" { window.setContentSize(NSSize(width: 1100, height: 760)) }
                    let captureWindow = page == "editor" ? (window.attachedSheet ?? window) : window
                    window.title = "AetherTerm"
                    window.center()
                    window.makeKeyAndOrderFront(nil)
                    NSApplication.shared.activate(ignoringOtherApps: true)
                    window.displayIfNeeded()
                    try await Task.sleep(for: .milliseconds(400))
                    let capture = Process()
                    capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    capture.arguments = ["-x", "-o", "-l", String(captureWindow.windowNumber), directory.appendingPathComponent("\(id)-\(page).png").path]
                    try capture.run()
                    capture.waitUntilExit()
                    guard capture.terminationStatus == 0 else { throw NSError(domain: "WebsiteCapture", code: 2) }
                }
            }
            try "48 screenshots captured from native views using demo data.\n".write(to: directory.appendingPathComponent("capture-complete.txt"), atomically: true, encoding: .utf8)
        } catch {
            try? String(describing: error).write(to: directory.appendingPathComponent("capture-error.txt"), atomically: true, encoding: .utf8)
        }
        NSApplication.shared.terminate(nil)
    }

    @MainActor
    private func runSoak() async {
        let realSSH = ProcessInfo.processInfo.environment["APEX_QA_REAL_HOST"] != nil
        let remoteDirectory = ProcessInfo.processInfo.environment["APEX_QA_REMOTE_PATH"] ?? ""
        guard !realSSH || remoteDirectory.hasPrefix("/tmp/apexterm-soak-") else {
            NSLog("Real SSH soak requires its own /tmp/apexterm-soak- directory")
            NSApplication.shared.terminate(nil)
            return
        }
        let remotePayload = realSSH ? remoteDirectory + "/qa-payload.bin" : "/qa-payload.bin"
        let root = qaRepositoryRoot.appendingPathComponent("outputs/macos27/soak")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let upload = root.appendingPathComponent("payload.bin")
        let payload = Data(repeating: 0x5A, count: 256 * 1024)
        try? payload.write(to: upload)
        let start = ContinuousClock.now
        // Short diagnostics exercise the same shutdown path; final acceptance still uses 1800 seconds.
        let requestedSeconds = Int(ProcessInfo.processInfo.environment["APEX_QA_SOAK_SECONDS"] ?? "1800") ?? 1800
        let durationSeconds = min(max(requestedSeconds, 1), 1800)
        var cycle = 0
        var transfers = 0
        var echoes = 0
        var failures: [String] = []
        let manager = TransferManager.shared
        func report(completed: Bool, phase: String = "workload") {
            let data: [String: Any] = ["processIdentifier": ProcessInfo.processInfo.processIdentifier,
                "runIdentifier": ProcessInfo.processInfo.environment["APEX_QA_UI_RUN_ID"] ?? "",
                "completed": completed, "phase": phase, "requestedDurationSeconds": durationSeconds, "outputSource": realSSH ? "real SSH PTY output" : "synthetic RingBuffer load", "elapsed": start.duration(to: .now).description,
                "outputLines": cycle * 80, "committedLines": tab.ringBuffer.committedLineCount,
                "historyLimit": tab.ringBuffer.maxLines, "transferChecks": transfers,
                "transferRecords": manager.tasks.count, "inputChecks": echoes, "metricHistory": tab.metricsHistory.snapshots.count,
                "failures": failures]
            if let json = try? JSONSerialization.data(withJSONObject: data, options: [.sortedKeys, .prettyPrinted]) {
                try? json.write(to: root.appendingPathComponent("progress.json"), options: .atomic)
            }
        }
        report(completed: false, phase: "connected")
        while start.duration(to: .now) < .seconds(durationSeconds) && !Task.isCancelled {
            let logs = (0..<80).map { "[QA] cycle=\(cycle) row=\($0) status=OK simulated output for bounded scrollback\n" }.joined()
            if realSSH {
                let command = "for i in {0..79}; do printf '[QA] cycle=\(cycle) row=%s status=OK\\n' \"$i\"; done\r"
                do { try await tab.sshClient.sendInput(Data(command.utf8)) }
                catch { failures.append("Output command failed: \(error.localizedDescription)") }
            } else {
                tab.ringBuffer.appendStream(logs)
            }
            if cycle % 100 == 0 {
                let marker = "QA_INPUT_\(cycle)"
                do {
                    let input = realSSH ? "printf '%s\\n' '\(marker)'\r" : marker + "\n"
                    try await tab.sshClient.sendInput(Data(input.utf8))
                    func hasEcho() -> Bool {
                        tab.ringBuffer.tailLines(count: 200).contains {
                            realSSH ? $0.trimmingCharacters(in: .whitespacesAndNewlines) == marker : $0.contains(marker)
                        }
                    }
                    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                    while !hasEcho(),
                          ContinuousClock.now < deadline, !Task.isCancelled {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    if hasEcho() { echoes += 1 }
                    else { failures.append("Missing input marker at cycle \(cycle)") }
                } catch { failures.append("Input failed at cycle \(cycle): \(error.localizedDescription)") }
            }
            if cycle % 300 == 0 {
                // A fresh destination prevents stale bytes from passing a failed download.
                let download = root.appendingPathComponent("roundtrip-\(UUID().uuidString).bin")
                let uploadID = manager.enqueueUpload(session: tab.sshClient, localURL: upload, remotePath: remotePayload)
                while manager.activeCount > 0 && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
                let uploadSucceeded = manager.tasks.first(where: { $0.id == uploadID })?.status == .completed
                let downloadID = manager.enqueueDownload(session: tab.sshClient, remotePath: remotePayload, localURL: download, totalBytes: Int64(payload.count))
                while manager.activeCount > 0 && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
                let downloadSucceeded = manager.tasks.first(where: { $0.id == downloadID })?.status == .completed
                if uploadSucceeded && downloadSucceeded && (try? Data(contentsOf: download)) == payload { transfers += 1 }
                else { failures.append("Transfer task failed or contents mismatched at cycle \(cycle)") }
            }
            cycle += 1
            if cycle % 100 == 0 { report(completed: false) }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let workloadCompleted = !Task.isCancelled && start.duration(to: .now) >= .seconds(durationSeconds)
        report(completed: workloadCompleted, phase: "disconnecting")
        await tab.sshClient.disconnect()
        report(completed: workloadCompleted, phase: "disconnected")
        try? await Task.sleep(for: .seconds(30))
        report(completed: workloadCompleted, phase: "terminationRequested")
        NSApplication.shared.terminate(nil)
    }

}

private func recordQAKeyDiagnostic(_ record: String) {
    FileHandle.standardError.write(Data(record.utf8))
    guard let path = ProcessInfo.processInfo.environment["APEX_QA_KEY_TRACE_PATH"] else { return }
    if !FileManager.default.fileExists(atPath: path) {
        FileManager.default.createFile(atPath: path, contents: nil)
    }
    guard let handle = FileHandle(forWritingAtPath: path) else { return }
    defer { try? handle.close() }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: Data(record.utf8))
}
