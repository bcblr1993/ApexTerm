import SwiftUI
import AppKit
import Combine
import ApexCore
import ApexSSH
import ApexTerminal

public enum PaneSplitMode: String, Sendable {
    case single
    case vertical
    case horizontal
}

public enum PaneLayoutPreset: String, CaseIterable, Codable, Sendable, Equatable, Hashable {
    case single = "1x1"
    case twoColumns = "1x2"
    case twoRows = "2x1"
    case mainPlusTwo = "1+2"
    case grid2x2 = "2x2"

    public var displayName: String {
        switch self {
        case .single: return "单窗格 (1×1)"
        case .twoColumns: return "左右双栏 (1×2)"
        case .twoRows: return "上下双栏 (2×1)"
        case .mainPlusTwo: return "主次三栏 (1+2)"
        case .grid2x2: return "四宫格 (2×2)"
        }
    }

    public var iconName: String {
        switch self {
        case .single: return "rectangle"
        case .twoColumns: return "rectangle.split.2x1"
        case .twoRows: return "rectangle.split.1x2"
        case .mainPlusTwo: return "rectangle.split.1x2.fill"
        case .grid2x2: return "rectangle.split.2x2"
        }
    }

    public var targetPaneCount: Int {
        switch self {
        case .single: return 1
        case .twoColumns, .twoRows: return 2
        case .mainPlusTwo: return 3
        case .grid2x2: return 4
        }
    }
}

@MainActor
public final class TerminalPaneItem: Identifiable, ObservableObject {
    public let id = UUID()
    @Published public var session: Session
    public let sshClient: SSHSessionProtocol
    public let ringBuffer = TerminalRingBuffer(maxLines: AppSettings.shared.scrollbackMaxLines)
    @Published public var title: String
    @Published public var dynamicTerminalTitle: String? = nil {
        didSet {
            let normalized = TerminalDynamicTitleFormatter.resolvedDisplayTitle(
                rawDynamicTitle: dynamicTerminalTitle,
                sessionTitle: session.name,
                customTabTitle: nil,
                paneTitle: title,
                isEnabled: true
            )
            if normalized != dynamicTerminalTitle {
                dynamicTerminalTitle = normalized
            }
        }
    }
    @Published public var hasEverConnected: Bool = false
    @Published public var isAutoReconnecting: Bool = false
    @Published public var autoReconnectAttempt: Int = 0
    private var autoReconnectTask: Task<Void, Never>?
    private var connectAttemptId = UUID()
    private var connectTask: Task<Void, Never>?
    private var disconnectTask: Task<Void, Never>?
    private var disconnectToken: UUID?
    public var onAutoReconnectRequested: ((TerminalPaneItem) -> Void)?
    @Published public var connectionState: SSHConnectionState {
        didSet {
            if oldValue != connectionState {
                isConnectionBannerDismissed = false
            }
            if case .connected = connectionState {
                hasEverConnected = true
                isAutoReconnecting = false
                autoReconnectAttempt = 0
                autoReconnectTask?.cancel()
                autoReconnectTask = nil
            }
            if oldValue != connectionState {
                onConnectionStateChanged?(connectionState)
                if (oldValue == .connected) != (connectionState == .connected) {
                    NotificationCenter.default.post(name: TerminalTabItem.connectionStateDidChangeNotification, object: nil)
                }
            }
        }
    }
    public var onConnectionStateChanged: ((SSHConnectionState) -> Void)?
    public private(set) var logger: SessionLogger?
    public private(set) var isTornDown: Bool = false
    @Published public var pendingOSC52Request: OSC52WriteRequest? = nil
    @Published public var isOSC52SessionAllowed: Bool = false
    @Published public var dropTransferNotice: String? = nil
    @Published public var dropTransferIsError: Bool = false
    @Published public var isConnectionBannerDismissed: Bool = false
    @Published public var zmodemProgress: ZmodemTransferProgress? = nil
    @Published public var lastCompletedCommand: CommandExecutionRecord? = nil
    @Published public var lastLatencyMs: Int? = nil
    private var latencyCancellable: AnyCancellable?
    public var onZmodemToast: ((String, Bool) -> Void)?
    public var onZmodemSendFilePicker: ((@escaping ([URL]?) -> Void) -> Void)?
    public static let zmodemToastNotification = Notification.Name("ApexTermZmodemToast")
    public var onWriteClipboard: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    public func effectiveDynamicTerminalTitle(
        customTabTitle: String? = nil,
        isEnabled: Bool = AppSettings.shared.showDynamicTerminalTitle
    ) -> String? {
        TerminalDynamicTitleFormatter.resolvedDisplayTitle(
            rawDynamicTitle: dynamicTerminalTitle,
            sessionTitle: session.name,
            customTabTitle: customTabTitle,
            paneTitle: title,
            isEnabled: isEnabled
        )
    }

    public func startZmodemUpload(files: [URL]) throws {
        guard !isTornDown, let nativeSSH = sshClient as? NativeSSHSession else { return }
        try nativeSSH.startZmodemUpload(files: files)
    }

    public func cancelZmodemTransfer() {
        guard !isTornDown else { return }
        if let nativeSSH = sshClient as? NativeSSHSession {
            nativeSSH.cancelZmodemTransfer()
        }
        zmodemProgress = nil
    }

    public func handleZmodemProgress(_ progress: ZmodemTransferProgress) {
        guard !isTornDown else { return }
        switch progress.phase {
        case .idle:
            zmodemProgress = nil
        case .awaitingFiles, .handshaking, .transferring:
            zmodemProgress = progress
        case .completed:
            zmodemProgress = nil
            let summary = Self.formatZmodemCompletedSummary(progress)
            let message = progress.direction == .receive
                ? String(format: L10n.zmodemReceiveCompletedFormat, summary)
                : String(format: L10n.zmodemSendCompletedFormat, summary)
            emitZmodemToast(message, isError: false)
        case .cancelled:
            zmodemProgress = nil
            emitZmodemToast(L10n.zmodemCancelledToast, isError: true)
        case .failed(let reason):
            zmodemProgress = nil
            emitZmodemToast(String(format: L10n.zmodemFailedFormat, reason), isError: true)
        }
    }

    public func handleZmodemReceiveRequested() {
        guard !isTornDown, let nativeSSH = sshClient as? NativeSSHSession else { return }
        guard !AppLockManager.shared.isLocked else {
            nativeSSH.rejectPendingZmodemReceive()
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "远端主机请求通过 ZMODEM 发送文件"
        alert.informativeText = "会话「\(session.name)」(\(session.username)@\(session.host)) 发起了 ZMODEM 下载请求。仅在您主动执行了 `sz` 命令时允许接收，文件将保存至下载目录并标记系统安全隔离属性。"
        alert.addButton(withTitle: "允许接收")
        alert.addButton(withTitle: "拒绝")
        let response = alert.runModal()
        guard !isTornDown else { return }
        if response == .alertFirstButtonReturn {
            nativeSSH.approvePendingZmodemReceive()
        } else {
            nativeSSH.rejectPendingZmodemReceive()
        }
    }

    public func handleZmodemSendRequested(_ header: ZmodemHeader) {
        guard !isTornDown else { return }
        let completion: ([URL]?) -> Void = { [weak self] selectedURLs in
            guard let self, !self.isTornDown else { return }
            guard let urls = selectedURLs, !urls.isEmpty else {
                self.cancelZmodemTransfer()
                return
            }
            do {
                try self.startZmodemUpload(files: urls)
            } catch {
                let message = String(format: L10n.zmodemFailedFormat, error.localizedDescription)
                self.emitZmodemToast(message, isError: true)
                self.cancelZmodemTransfer()
            }
        }
        if let customPicker = onZmodemSendFilePicker {
            customPicker(completion)
        } else {
            Self.presentDefaultZmodemOpenPanel(completion: completion)
        }
    }

    private func emitZmodemToast(_ message: String, isError: Bool) {
        onZmodemToast?(message, isError)
        NotificationCenter.default.post(
            name: Self.zmodemToastNotification,
            object: self.id,
            userInfo: ["paneId": self.id, "message": message, "isWarning": isError]
        )
    }

    private static func formatZmodemCompletedSummary(_ progress: ZmodemTransferProgress) -> String {
        let count = progress.completedFiles.count
        if count <= 1 {
            return progress.completedFiles.first?.filename
                ?? progress.currentFileName
                ?? "文件"
        }
        let firstName = progress.completedFiles.first?.filename ?? "文件"
        return String(format: L10n.zmodemCompletedMultiFileFormat, firstName, count)
    }

    private static func presentDefaultZmodemOpenPanel(completion: @escaping ([URL]?) -> Void) {
        guard NSApp != nil else {
            completion(nil)
            return
        }
        let panel = NSOpenPanel()
        panel.title = L10n.zmodemOpenPanelTitle
        panel.prompt = L10n.zmodemOpenPanelPrompt
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = true

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            if response == .OK, !panel.urls.isEmpty {
                completion(panel.urls)
            } else {
                completion(nil)
            }
        }

        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(panel.runModal())
        }
    }

    public func handleOSC52WriteRequest(
        _ request: OSC52WriteRequest,
        policy: OSC52ClipboardPolicy = AppSettings.shared.osc52ClipboardPolicy
    ) {
        guard !isTornDown else { return }
        switch policy {
        case .deny:
            pendingOSC52Request = nil
        case .allow:
            onWriteClipboard(request.text)
        case .ask:
            if isOSC52SessionAllowed {
                onWriteClipboard(request.text)
            } else {
                pendingOSC52Request = request
            }
        }
    }

    public func allowPendingOSC52Once() {
        guard let req = pendingOSC52Request else { return }
        onWriteClipboard(req.text)
        pendingOSC52Request = nil
    }

    public func allowPendingOSC52ForSession() {
        isOSC52SessionAllowed = true
        allowPendingOSC52Once()
    }

    public func denyPendingOSC52() {
        pendingOSC52Request = nil
    }
    
    public func cancelAutoReconnect() {
        autoReconnectTask?.cancel()
        autoReconnectTask = nil
        isAutoReconnecting = false
        autoReconnectAttempt = 0
    }

    func beginConnectAttempt() -> UUID {
        connectTask?.cancel()
        connectTask = nil
        let attemptId = UUID()
        connectAttemptId = attemptId
        return attemptId
    }

    func setConnectTask(_ task: Task<Void, Never>, for attemptId: UUID) {
        guard connectAttemptId == attemptId else {
            task.cancel()
            return
        }
        connectTask = task
    }

    func finishConnectAttempt(_ attemptId: UUID) {
        if connectAttemptId == attemptId {
            connectTask = nil
        }
    }

    func isCurrentConnectAttempt(_ attemptId: UUID) -> Bool {
        connectAttemptId == attemptId
    }

    func waitForPendingDisconnect() async {
        guard let pending = disconnectTask, let token = disconnectToken else { return }
        await pending.value
        if disconnectToken == token {
            disconnectTask = nil
            disconnectToken = nil
        }
    }

    public func cancelCurrentConnection() {
        guard !isTornDown else { return }
        cancelAutoReconnect()
        connectAttemptId = UUID()
        connectTask?.cancel()
        connectTask = nil
        connectionState = .disconnected
        let client = sshClient
        let prevDisconnect = disconnectTask
        let token = UUID()
        disconnectToken = token
        disconnectTask = Task { @MainActor [weak self] in
            await prevDisconnect?.value
            await client.disconnect()
            if self?.disconnectToken == token {
                self?.disconnectTask = nil
                self?.disconnectToken = nil
            }
        }
    }
    
    /// Explicitly tears down the pane, cancelling pending auto-reconnect timers, closing audit logs,
    /// clearing scrollback memory, detaching SSH callbacks, and disconnecting the underlying session.
    public func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        cancelAutoReconnect()
        connectAttemptId = UUID()
        connectTask?.cancel()
        connectTask = nil
        disconnectTask?.cancel()
        disconnectTask = nil
        disconnectToken = nil
        onAutoReconnectRequested = nil
        onConnectionStateChanged = nil
        sshClient.setOutputHandler { _ in }
        sshClient.setStateChangeHandler { _ in }
        sshClient.setDirectoryChangeHandler { _ in }
        sshClient.setMetricsHandler { _ in }
        ringBuffer.onUpdate = nil
        ringBuffer.onOSC52WriteRequest = nil
        ringBuffer.onDesktopNotification = nil
        ringBuffer.onTriggerSendResponse = nil
        ringBuffer.onTerminalQueryResponse = nil
        ringBuffer.onWindowTitleChanged = nil
        ringBuffer.isTriggerAutoResponseEnabled = nil
        ringBuffer.shellIntegration.onCommandCompleted = nil
        pendingOSC52Request = nil
        dynamicTerminalTitle = nil
        CommandBlockBookmarkStore.shared.clearScope(id)
        dropTransferNotice = nil
        dropTransferIsError = false
        zmodemProgress = nil
        onZmodemToast = nil
        onZmodemSendFilePicker = nil
        latencyCancellable?.cancel()
        latencyCancellable = nil
        lastLatencyMs = nil
        if let nativeSSH = sshClient as? NativeSSHSession {
            nativeSSH.setZmodemProgressHandler(nil)
            nativeSSH.setZmodemSendRequestHandler(nil)
            nativeSSH.setZmodemReceiveRequestHandler(nil)
            nativeSSH.cancelZmodemTransfer()
        }
        ringBuffer.finishStream()
        ringBuffer.clear()
        logger?.close()
        logger = nil
        let client = sshClient
        Task { await client.disconnect() }
    }
    
    private func scheduleAutoReconnect() {
        guard !isTornDown else { return }
        autoReconnectTask?.cancel()
        autoReconnectAttempt += 1
        isAutoReconnecting = true
        isConnectionBannerDismissed = false
        let attempt = autoReconnectAttempt
        let delays: [UInt64] = [1_500_000_000, 3_000_000_000, 5_000_000_000, 8_000_000_000, 12_000_000_000]
        let delayNs = delays[min(max(attempt - 1, 0), delays.count - 1)]
        autoReconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard let self = self, !Task.isCancelled, !self.isTornDown, self.isAutoReconnecting else { return }
            self.onAutoReconnectRequested?(self)
        }
    }
    
    public init(session: Session, sshClient: SSHSessionProtocol, title: String, initialState: SSHConnectionState = .connecting(step: "正在连接")) {
        self.session = session
        self.sshClient = sshClient
        self.title = title
        self.connectionState = initialState
        
        if AppSettings.shared.isSessionLoggingEnabled {
            let config = SessionLogConfig(
                autoLoggingEnabled: true,
                logDirectoryPath: AppSettings.shared.sessionLogDirectory,
                format: AppSettings.shared.sessionLogFormat,
                maxFileSizeMB: AppSettings.shared.sessionLogMaxFileSizeMB,
                redactSecrets: AppSettings.shared.redactSecrets
            )
            self.logger = SessionLogger(session: session, config: config)
        }
        
        let ringBuffer = self.ringBuffer
        let sessionLogger = self.logger
        ringBuffer.onOSC52WriteRequest = { [weak self] request in
            Task { @MainActor [weak self] in
                self?.handleOSC52WriteRequest(request)
            }
        }
        ringBuffer.onWindowTitleChanged = { [weak self] newTitle in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self, !self.isTornDown else { return }
                    self.dynamicTerminalTitle = newTitle
                }
            } else {
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.dynamicTerminalTitle = newTitle
                }
            }
        }
        ringBuffer.onTerminalQueryResponse = { [weak self] response in
            guard let data = response.data(using: .utf8) else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self, !self.isTornDown else { return }
                    self.sshClient.sendInputSync(data)
                }
            } else {
                Task { @MainActor [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.sshClient.sendInputSync(data)
                }
            }
        }
        if let nativeSSH = self.sshClient as? NativeSSHSession {
            self.lastLatencyMs = nativeSSH.lastLatencyMs
            self.latencyCancellable = nativeSSH.$lastLatencyMs
                .receive(on: DispatchQueue.main)
                .sink { [weak self] ms in
                    guard let self, !self.isTornDown else { return }
                    if self.lastLatencyMs != ms {
                        self.lastLatencyMs = ms
                    }
                }
            nativeSSH.setZmodemProgressHandler { [weak self] progress in
                Task { @MainActor [weak self] in
                    self?.handleZmodemProgress(progress)
                }
            }
            nativeSSH.setZmodemSendRequestHandler { [weak self] header in
                Task { @MainActor [weak self] in
                    self?.handleZmodemSendRequested(header)
                }
            }
            nativeSSH.setZmodemReceiveRequestHandler { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleZmodemReceiveRequested()
                }
            }
        }
        self.sshClient.setOutputHandler { data in
            ringBuffer.appendData(data)
            sessionLogger?.appendData(data)
        }

        self.sshClient.setStateChangeHandler { [weak self] state in
            if case .disconnected = state {
                ringBuffer.finishStream()
                sessionLogger?.close()
            }
            if case .failed = state {
                ringBuffer.finishStream()
                sessionLogger?.close()
            }
            Task { @MainActor [weak self] in
                guard let self = self, !self.isTornDown else { return }
                if self.disconnectTask != nil {
                    if self.connectTask != nil || state != .disconnected {
                        return
                    }
                }
                self.connectionState = state
                if case .disconnected = state,
                   self.hasEverConnected,
                   !self.session.isLocal,
                   !self.sshClient.wasUserInitiatedDisconnect,
                   AppSettings.shared.isAutoReconnectEnabled,
                   self.autoReconnectAttempt < 5 {
                    self.scheduleAutoReconnect()
                }
            }
        }
    }
}

@MainActor
public final class TerminalTabItem: Identifiable, ObservableObject {
    public static let connectionStateDidChangeNotification = Notification.Name("ApexTermConnectionStateDidChange")
    public let id = UUID()
    @Published public var session: Session
    public private(set) var sshClient: SSHSessionProtocol
    public let metricsHistory = ObservableMetricsHistory()
    @Published public var currentRemotePath: String {
        didSet { UserDefaults.standard.set(currentRemotePath, forKey: "workspace.remotePath.\(session.id.uuidString)") }
    }
    @Published public var isDirectoryLinkageEnabled: Bool
    @Published public var connectionState: SSHConnectionState = .connecting(step: "正在连接") {
        didSet {
            // Keep primary pane's connectionState in sync if single pane
            if let first = panes.first, panes.count == 1, first.connectionState != connectionState {
                first.connectionState = connectionState
            }
        }
    }
    @Published public var customTitle: String? = nil
    /// TERM the remote host lacks a terminfo entry for; drives the warning banner
    @Published public var terminfoWarning: TerminalType? = nil
    private var terminfoProbeTask: Task<Void, Never>? = nil
    @Published public var paneSplitRatio: CGFloat = 0.5
    @Published public var secondaryPaneSplitRatio: CGFloat = 0.5
    
    public var displayTitle: String {
        customTitle ?? session.name
    }
    
    // Split Panes
    @Published public var panes: [TerminalPaneItem] = []
    @Published public var activePaneId: UUID? {
        didSet {
            if let active = activePane {
                self.connectionState = active.connectionState
            }
        }
    }
    @Published public var splitMode: PaneSplitMode = .single
    @Published public var layoutPreset: PaneLayoutPreset = .single
    @Published public var isPaneMaximized: Bool = false
    public private(set) var isTornDown: Bool = false
    
    private lazy var fallbackRingBuffer = TerminalRingBuffer(maxLines: 1)
    private var hasCreatedFallbackRingBuffer = false
    
    /// Explicitly tears down the tab and all its split panes, cancelling background tasks and reclaiming memory.
    public func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        terminfoProbeTask?.cancel()
        terminfoProbeTask = nil
        linkageRefreshTask?.cancel()
        linkageRefreshTask = nil
        metricsHistory.clear()
        if hasCreatedFallbackRingBuffer {
            fallbackRingBuffer.clear()
        }
        for pane in panes {
            pane.tearDown()
        }
        ExternalEditSessionManager.shared.stopAll(forTabID: id)
    }
    public var ringBuffer: TerminalRingBuffer {
        if let active = activePane?.ringBuffer ?? panes.first?.ringBuffer {
            return active
        }
        hasCreatedFallbackRingBuffer = true
        return fallbackRingBuffer
    }
    
    public var activePane: TerminalPaneItem? {
        panes.first(where: { $0.id == activePaneId }) ?? panes.first
    }
    
    public init(session: Session, sshClient: SSHSessionProtocol) {
        self.session = session
        self.sshClient = sshClient
        let defaultRemoteDir: String = {
            if let initDir = session.initialWorkingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !initDir.isEmpty {
                return initDir
            }
            return "~"
        }()
        self.currentRemotePath = UserDefaults.standard.string(forKey: "workspace.remotePath.\(session.id.uuidString)")
            ?? defaultRemoteDir
        self.isDirectoryLinkageEnabled = session.sftpAutoSyncEnabled
        self.connectionState = .connecting(step: "正在连接")
        
        let primaryPane = TerminalPaneItem(session: session, sshClient: sshClient, title: session.name, initialState: .connecting(step: "正在连接"))
        self.panes = [primaryPane]
        self.activePaneId = primaryPane.id
        
        primaryPane.onConnectionStateChanged = { [weak self, weak primaryPane] newState in
            guard let self = self, let primaryPane = primaryPane else { return }
            if self.activePaneId == primaryPane.id && self.connectionState != newState {
                self.connectionState = newState
            }
        }
        primaryPane.onAutoReconnectRequested = { [weak self] pane in
            self?.connect(pane: pane)
        }

        attachMetricsHandler(to: self.sshClient)
        attachNotificationHandlers(to: primaryPane)
        
        registerDirectoryLinkage(for: self.sshClient, paneId: primaryPane.id)
    }

    private func attachNotificationHandlers(to pane: TerminalPaneItem) {
        let tabID = self.id
        pane.ringBuffer.isTriggerAutoResponseEnabled = {
            if Thread.isMainThread {
                return MainActor.assumeIsolated {
                    NativeTerminalView.isTriggerAutoResponseEnabled()
                }
            }
            return AppSettings.isTriggerAutoResponseEnabledSync
        }
        pane.ringBuffer.onTriggerSendResponse = { [weak pane] responseText in
            Task { @MainActor [weak pane] in
                guard let pane,
                      !pane.isTornDown,
                      pane.connectionState == .connected,
                      NativeTerminalView.isTriggerAutoResponseEnabled(),
                      let data = responseText.data(using: .utf8) else {
                    return
                }
                pane.sshClient.sendInputSync(data)
            }
        }
        pane.ringBuffer.shellIntegration.onCommandCompleted = { [weak self, weak pane] record in
            Task { @MainActor [weak self, weak pane] in
                guard let self, !self.isTornDown else { return }
                pane?.lastCompletedCommand = record
                DesktopNotificationManager.shared.handleCommandCompleted(
                    record: record,
                    tabID: tabID,
                    sessionTitle: self.displayTitle
                )
            }
        }
        pane.ringBuffer.onDesktopNotification = { [weak self] title, body in
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                DesktopNotificationManager.shared.handleOSCNotification(
                    title: title,
                    body: body,
                    tabID: tabID,
                    sessionTitle: self.displayTitle
                )
            }
        }
    }

    private func attachMetricsHandler(to client: SSHSessionProtocol) {
        let metricsHistory = self.metricsHistory
        client.setMetricsHandler { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self = self, !self.isTornDown else { return }
                metricsHistory.append(snapshot)
            }
        }
    }

    private var linkageRefreshTask: Task<Void, Never>? = nil

    public func scheduleDirectoryLinkageRefresh() {
        linkageRefreshTask?.cancel()
        linkageRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard let self = self, !self.isTornDown, self.isDirectoryLinkageEnabled, !Task.isCancelled else { return }
            NotificationCenter.default.post(
                name: NSNotification.Name("SFTPDirectoryRefreshNeeded"),
                object: self.currentRemotePath,
                userInfo: ["tabId": self.id]
            )
        }
    }

    public func registerDirectoryLinkage(for client: SSHSessionProtocol, paneId: UUID? = nil) {
        client.setDirectoryChangeHandler { [weak self] path in
            Task { @MainActor [weak self] in
                guard let self = self, !self.isTornDown else { return }
                if let paneId, let activeId = self.activePaneId ?? self.panes.first?.id, activeId != paneId {
                    return
                }
                if self.isDirectoryLinkageEnabled {
                    if self.currentRemotePath != path {
                        self.linkageRefreshTask?.cancel()
                        self.currentRemotePath = path
                    } else {
                        self.scheduleDirectoryLinkageRefresh()
                    }
                    return
                }
                if self.currentRemotePath == "~", path.hasPrefix("/") {
                    self.linkageRefreshTask?.cancel()
                    self.currentRemotePath = path
                } else if self.currentRemotePath.hasPrefix("~/"), path.hasPrefix("/") {
                    let suffix = String(self.currentRemotePath.dropFirst(2))
                    let trimmedBase = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
                    let resolved = trimmedBase == "/" ? "/\(suffix)" : "\(trimmedBase)/\(suffix)"
                    if self.currentRemotePath != resolved {
                        self.linkageRefreshTask?.cancel()
                        self.currentRemotePath = resolved
                    }
                }
            }
        }
    }
    
    public func connect(pane: TerminalPaneItem? = nil) {
        let targetPane = pane ?? activePane ?? panes.first
        guard let p = targetPane else { return }
        let isPrimaryPane = p.id == panes.first?.id
        if isPrimaryPane {
            terminfoProbeTask?.cancel()
            terminfoWarning = nil
        }
        let attemptId = p.beginConnectAttempt()
        p.connectionState = .connecting(step: "正在连接")
        if p.id == (activePane?.id ?? panes.first?.id) {
            self.connectionState = .connecting(step: "正在连接")
        }
        let task = Task { @MainActor in
            defer { p.finishConnectAttempt(attemptId) }
            do {
                await p.waitForPendingDisconnect()
                guard p.isCurrentConnectAttempt(attemptId), !p.isTornDown, !self.isTornDown else { return }
                let shouldRunStartupBootstrap = !p.hasEverConnected
                try await p.sshClient.connect()
                guard p.isCurrentConnectAttempt(attemptId), !p.isTornDown, !self.isTornDown else { return }
                let dims = p.ringBuffer.dimensions
                try? await p.sshClient.resizeTerminal(columns: dims.columns, rows: dims.rows)
                p.connectionState = p.sshClient.connectionState
                if p.id == (self.activePane?.id ?? self.panes.first?.id) {
                    self.connectionState = p.sshClient.connectionState
                }
                guard p.connectionState == .connected else { return }
                if isPrimaryPane {
                    self.probeTerminfo(client: p.sshClient)
                }
                if shouldRunStartupBootstrap,
                   let bootstrap = SessionStartupHelper.buildBootstrapCommand(
                       for: self.session,
                       includeWorkingDirectory: !self.session.isLocal,
                       includeEnvExports: !self.session.isLocal
                   ),
                   let data = (bootstrap + "\n").data(using: .utf8) {
                    try? await p.sshClient.sendInput(data)
                }
                
                // Auto-start configured tunnels for this session
                let autoTunnels = SSHTunnelManager.shared.tunnels(for: self.session.id).filter { $0.autoStart }
                let jumpChain = SSHArgumentBuilder.resolveJumpChain(
                    for: self.session,
                    availableSessions: SessionStore.shared.sessions
                ).hops
                for t in autoTunnels {
                    if !SSHTunnelManager.shared.state(for: t.id).isRunning {
                        let pw = await SSHTunnelManager.resolveSecret(for: self.session)
                        guard p.isCurrentConnectAttempt(attemptId), !p.isTornDown, !self.isTornDown else { return }
                        let sshpass = (p.sshClient as? NativeSSHSession)?.sshpassExecutablePath
                            ?? (self.sshClient as? NativeSSHSession)?.sshpassExecutablePath
                        try? SSHTunnelManager.shared.startTunnel(
                            id: t.id,
                            session: self.session,
                            password: pw,
                            privateKeyPath: self.session.privateKeyPath,
                            sshpassPath: sshpass,
                            jumpChain: jumpChain
                        )
                    }
                }
            } catch is CancellationError {
                guard p.isCurrentConnectAttempt(attemptId), !p.isTornDown, !self.isTornDown else { return }
                p.connectionState = .disconnected
                if p.id == (self.activePane?.id ?? self.panes.first?.id) {
                    self.connectionState = .disconnected
                }
            } catch {
                guard p.isCurrentConnectAttempt(attemptId), !p.isTornDown, !self.isTornDown else { return }
                let nextState: SSHConnectionState = p.sshClient.wasUserInitiatedDisconnect ? .disconnected : .failed(error.localizedDescription)
                p.connectionState = nextState
                if p.id == (self.activePane?.id ?? self.panes.first?.id) {
                    self.connectionState = nextState
                }
            }
        }
        p.setConnectTask(task, for: attemptId)
    }
    
    public func reconnect(pane: TerminalPaneItem) {
        pane.cancelAutoReconnect()
        connect(pane: pane)
    }

    /// Silently checks the remote terminfo database over the one-shot command channel.
    private func probeTerminfo(client: SSHSessionProtocol) {
        guard !session.isLocal else { return }
        let type = client.terminalType
        terminfoProbeTask = Task { @MainActor [weak self] in
            let result = await TerminfoProbe.run(on: client)
            guard let self = self, !Task.isCancelled, result == .missing else { return }
            self.terminfoWarning = type
        }
    }

    /// Persists the fallback TERM for this session and reconnects every pane with it.
    public func applyTerminfoFallback(store: SessionStore = .shared) {
        guard let missing = terminfoWarning else { return }
        let target = missing.fallback
        terminfoWarning = nil
        if var saved = store.sessions.first(where: { $0.id == session.id }) {
            saved.terminalType = target
            store.updateSession(saved)
        }
        for pane in panes {
            pane.sshClient.setTerminalType(target)
        }
        reconnectAll()
    }

    public func reconnectAll() {
        for pane in panes {
            reconnect(pane: pane)
        }
    }
    
    public func split(mode: PaneSplitMode, sshClient customClient: SSHSessionProtocol? = nil) {
        if panes.count >= 2 {
            self.splitMode = mode
            if panes.count == 2 {
                self.layoutPreset = (mode == .horizontal ? .twoRows : .twoColumns)
            }
            self.isPaneMaximized = false
            return
        }
        let newPane = appendSplitPane(sshClient: customClient)
        self.activePaneId = newPane.id
        self.splitMode = mode
        self.layoutPreset = (mode == .horizontal ? .twoRows : .twoColumns)
        self.paneSplitRatio = 0.5
        self.secondaryPaneSplitRatio = 0.5
        self.isPaneMaximized = false
        connect(pane: newPane)
    }

    public func applyLayoutPreset(_ preset: PaneLayoutPreset, sshClientFactory: (() -> SSHSessionProtocol)? = nil) {
        let targetCount = preset.targetPaneCount
        while panes.count < targetCount {
            let newPane = appendSplitPane(sshClient: sshClientFactory?())
            connect(pane: newPane)
        }
        while panes.count > targetCount, let last = panes.last {
            let wasActive = (activePaneId == last.id)
            last.tearDown()
            panes.removeLast()
            if wasActive {
                activePaneId = panes.last?.id ?? panes.first?.id
            }
        }
        self.layoutPreset = preset
        switch preset {
        case .single:
            self.splitMode = .single
        case .twoRows:
            self.splitMode = .horizontal
        case .twoColumns, .mainPlusTwo, .grid2x2:
            self.splitMode = .vertical
        }
        if panes.count <= 1 {
            self.activePaneId = panes.first?.id
        }
        self.paneSplitRatio = 0.5
        self.secondaryPaneSplitRatio = 0.5
        self.isPaneMaximized = false
    }

    private func appendSplitPane(sshClient customClient: SSHSessionProtocol? = nil) -> TerminalPaneItem {
        let newClient = customClient ?? SSHClientFactory.makeClient(for: session)
        let inheritedTerminalType = (activePane ?? panes.first)?.sshClient.terminalType ?? sshClient.terminalType
        newClient.setTerminalType(inheritedTerminalType)

        let newPane = TerminalPaneItem(session: session, sshClient: newClient, title: "\(session.name) (分屏)", initialState: .connecting(step: "连接中"))
        newPane.onConnectionStateChanged = { [weak self, weak newPane] newState in
            guard let self = self, let newPane = newPane else { return }
            if self.activePaneId == newPane.id && self.connectionState != newState {
                self.connectionState = newState
            }
        }
        newPane.onAutoReconnectRequested = { [weak self] pane in
            self?.connect(pane: pane)
        }
        self.panes.append(newPane)
        attachNotificationHandlers(to: newPane)
        registerDirectoryLinkage(for: newClient, paneId: newPane.id)
        return newPane
    }
    
    public func closePane(id: UUID) {
        guard let idx = panes.firstIndex(where: { $0.id == id }) else { return }
        let wasPrimary = idx == 0
        if wasPrimary {
            terminfoProbeTask?.cancel()
            terminfoProbeTask = nil
            terminfoWarning = nil
        }
        let pane = panes[idx]
        pane.tearDown()
        panes.remove(at: idx)
        paneSplitRatio = 0.5
        secondaryPaneSplitRatio = 0.5
        switch panes.count {
        case 0, 1:
            splitMode = .single
            layoutPreset = .single
            isPaneMaximized = false
        case 2:
            if layoutPreset == .mainPlusTwo || layoutPreset == .grid2x2 {
                layoutPreset = .twoColumns
                splitMode = .vertical
            } else {
                splitMode = (layoutPreset == .twoRows) ? .horizontal : .vertical
            }
        case 3:
            layoutPreset = .mainPlusTwo
            splitMode = .vertical
        default:
            layoutPreset = .grid2x2
            splitMode = .vertical
        }
        if let remaining = panes.first {
            remaining.title = session.name
            if panes.count == 1 || activePaneId == id {
                activePaneId = remaining.id
            }
            if wasPrimary {
                self.sshClient = remaining.sshClient
                attachMetricsHandler(to: remaining.sshClient)
            }
        }
    }
    
    public func toggleMaximizeActivePane() {
        guard panes.count > 1 else {
            isPaneMaximized = false
            return
        }
        isPaneMaximized.toggle()
    }

    /// Synchronizes live session metadata (title, badge color, connection display fields) from `SessionStore`
    /// while preserving any explicit user-chosen per-tab title override.
    public func applySessionUpdate(_ updated: Session) {
        guard !updated.isLocal, updated.id == session.id, updated != session else { return }
        let oldName = session.name
        session = updated
        if customTitle == oldName {
            customTitle = nil
        }
        for pane in panes {
            pane.session = updated
            pane.sshClient.setTerminalType(updated.terminalType)
            pane.sshClient.setShellIntegrationEnabled(updated.shellIntegrationEnabled)
            (pane.sshClient as? NativeSSHSession)?.setTmuxSessionName(updated.tmuxSessionName)
            if pane.title == oldName {
                pane.title = updated.name
            } else if pane.title == "\(oldName) (分屏)" {
                pane.title = "\(updated.name) (分屏)"
            }
        }
    }
    
    public func focusNextPane() {
        guard panes.count > 1 else { return }
        if let curId = activePaneId, let idx = panes.firstIndex(where: { $0.id == curId }) {
            let nextIdx = (idx + 1) % panes.count
            activePaneId = panes[nextIdx].id
        } else {
            activePaneId = panes.first?.id
        }
    }
    
    public func focusPreviousPane() {
        guard panes.count > 1 else { return }
        if let curId = activePaneId, let idx = panes.firstIndex(where: { $0.id == curId }) {
            let prevIdx = (idx - 1 + panes.count) % panes.count
            activePaneId = panes[prevIdx].id
        } else {
            activePaneId = panes.last?.id
        }
    }
}
