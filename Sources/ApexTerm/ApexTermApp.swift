import SwiftUI
import AppKit
import Combine
import UserNotifications
import ApexCore
import ApexSSH
import ApexTerminal
import ApexUI

private struct WorkspaceCommandFocusKey: FocusedValueKey {
    typealias Value = Bool
}

private struct WorkspaceControllerFocusKey: FocusedValueKey {
    typealias Value = WorkspaceWindowController
}

private extension FocusedValues {
    var isWorkspaceWindow: Bool? {
        get { self[WorkspaceCommandFocusKey.self] }
        set { self[WorkspaceCommandFocusKey.self] = newValue }
    }

    var workspaceController: WorkspaceWindowController? {
        get { self[WorkspaceControllerFocusKey.self] }
        set { self[WorkspaceControllerFocusKey.self] = newValue }
    }
}

/// Per-window workspace state owned independently by each `WindowGroup(id: "main")` instance,
/// preventing multi-window `TerminalTabItem` / `TerminalRingBuffer` state corruption.
@MainActor
private final class WorkspaceWindowController: ObservableObject {
    @Published var activeTabs: [TerminalTabItem] = []
    @Published var selectedTabId: UUID?
    @Published var selectedSidebarSession: Session?
    @Published var isAboutPresented = false
    @Published var isShortcutsPresented = false
    var hasAttemptedSnapshotRestore = false

    func dismissAppLevelSheetsForLock() {
        isAboutPresented = false
        isShortcutsPresented = false
        UpdateManager.shared.isUpdateSheetPresented = false
    }

    func terminateAllPTYs() {
        for tab in activeTabs {
            for pane in tab.panes {
                (pane.sshClient as? NativeSSHSession)?.terminatePTYProcess()
                (pane.sshClient as? LocalTerminalSession)?.terminatePTYProcess()
            }
        }
    }

    func persistLastWorkspaceSnapshot() {
        let isSFTPVisible = UserDefaults.standard.object(forKey: "workspace.filesVisible") as? Bool ?? true
        let filesSplitRatio = UserDefaults.standard.object(forKey: "workspace.filesSplitRatio") as? Double ?? 0.70
        let snap = WorkspaceView.makeSnapshot(
            name: "上次工作区",
            tabs: activeTabs,
            selectedTabId: selectedTabId,
            isSFTPVisible: isSFTPVisible,
            filesSplitRatio: filesSplitRatio
        )
        WorkspaceSnapshotStore.shared.saveLastWorkspace(snap)
    }

    func restoreWorkspaceOnLaunchIfNeeded(sessionStore: SessionStore, settings: AppSettings, isLocked: Bool, isPrimaryWindow: Bool) {
        guard !hasAttemptedSnapshotRestore else { return }
        guard isPrimaryWindow, settings.restoreWorkspaceOnLaunch, !isLocked else { return }
        guard activeTabs.isEmpty else {
            hasAttemptedSnapshotRestore = true
            return
        }
        guard ProcessInfo.processInfo.environment["APEX_UI_TEST_REOPEN"] != "1" else {
            hasAttemptedSnapshotRestore = true
            return
        }
        hasAttemptedSnapshotRestore = true
        guard let snap = WorkspaceSnapshotStore.shared.loadLastWorkspace() ?? WorkspaceSnapshotStore.shared.snapshots.first,
              !snap.tabs.isEmpty else {
            return
        }
        let restored = WorkspaceView.restoreSnapshot(
            snap,
            store: sessionStore,
            activeTabs: &activeTabs,
            selectedTabId: &selectedTabId
        )
        UserDefaults.standard.set(restored.isSFTPVisible, forKey: "workspace.filesVisible")
        UserDefaults.standard.set(restored.filesSplitRatio, forKey: "workspace.filesSplitRatio")
    }

    func clearActiveTerminalScreen() {
        guard let current = activeTabs.first(where: { $0.id == selectedTabId }),
              let pane = current.activePane ?? current.panes.first else {
            return
        }
        guard !pane.ringBuffer.isInAlternateScreen else { return }
        let hadContent = pane.ringBuffer.totalCommittedCount > 0 || !pane.ringBuffer.currentActiveLine.isEmpty
        NotificationCenter.default.post(
            name: WorkspaceView.clearTerminalScreenNotification,
            object: pane.id,
            userInfo: ["tabId": current.id, "paneId": pane.id]
        )
        if hadContent && (pane.ringBuffer.totalCommittedCount > 0 || !pane.ringBuffer.currentActiveLine.isEmpty) {
            pane.ringBuffer.clear()
            Task { try? await pane.sshClient.sendInput(Data([0x0C])) }
        }
    }

    func duplicateCurrentSession() {
        guard let current = activeTabs.first(where: { $0.id == selectedTabId }) else { return }
        let session = current.session
        let client = SSHClientFactory.makeClient(for: session)
        let tab = TerminalTabItem(session: session, sshClient: client)
        tab.currentRemotePath = current.currentRemotePath
        tab.isDirectoryLinkageEnabled = current.isDirectoryLinkageEnabled
        if let idx = activeTabs.firstIndex(where: { $0.id == current.id }) {
            activeTabs.insert(tab, at: idx + 1)
        } else {
            activeTabs.append(tab)
        }
        selectedTabId = tab.id
        tab.connect()
    }

    func selectNextTab() {
        guard activeTabs.count > 1 else { return }
        let curIdx = activeTabs.firstIndex(where: { $0.id == selectedTabId }) ?? 0
        let nextIdx = (curIdx + 1) % activeTabs.count
        selectedTabId = activeTabs[nextIdx].id
    }

    func selectPreviousTab() {
        guard activeTabs.count > 1 else { return }
        let curIdx = activeTabs.firstIndex(where: { $0.id == selectedTabId }) ?? 0
        let prevIdx = (curIdx - 1 + activeTabs.count) % activeTabs.count
        selectedTabId = activeTabs[prevIdx].id
    }

    func connectToSession(_ session: Session) {
        let client = SSHClientFactory.makeClient(for: session)
        let tab = TerminalTabItem(session: session, sshClient: client)
        activeTabs.append(tab)
        selectedTabId = tab.id
        tab.connect()
    }

    func openLocalTerminal() {
        let local = Session.local()
        let client = SSHClientFactory.makeClient(for: local)
        let tab = TerminalTabItem(session: local, sshClient: client)
        activeTabs.append(tab)
        selectedTabId = tab.id
        tab.connect()
    }

    func dispatchPromptJump(_ direction: PromptJumpDirection, isLocked: Bool, isWorkspaceWindow: Bool) {
        if let textView = NSApp.keyWindow?.firstResponder as? NSTextView, textView.isEditable {
            switch direction {
            case .previous:
                textView.moveToBeginningOfDocument(nil)
            case .next:
                textView.moveToEndOfDocument(nil)
            }
            return
        }
        let hasEligibleKeyWindow = NSApp.keyWindow != nil
            && NSApp.keyWindow?.sheetParent == nil
            && NSApp.keyWindow?.attachedSheet == nil
        let current = activeTabs.first(where: { $0.id == selectedTabId })
        let pane = current?.activePane ?? current?.panes.first
        var userInfo: [AnyHashable: Any] = [:]
        if let tabID = current?.id {
            userInfo["tabId"] = tabID
        }
        if let paneID = pane?.id {
            userInfo["paneId"] = paneID
        }
        _ = PromptJumpDispatcher.postIfEligible(
            direction: direction,
            isLocked: isLocked,
            isWorkspaceWindow: isWorkspaceWindow,
            hasEligibleKeyWindow: hasEligibleKeyWindow && current != nil,
            userInfo: userInfo.isEmpty ? nil : userInfo
        )
    }
}

private struct SettingsOpenerBridge: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("OpenSettingsModal"))) { _ in
                guard !AppLockManager.shared.isLocked else { return }
                openSettings()
            }
            .onReceive(NotificationCenter.default.publisher(for: .aetherTermOpenCloudSyncSettings)) { _ in
                guard !AppLockManager.shared.isLocked else { return }
                SettingsView.requestTabSelection(SettingsView.backupTabIndex)
                openSettings()
            }
    }
}

@MainActor
private final class ApexTermAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    var reopenMainWindow: (() -> Void)?
    var onBeforeTerminate: (() -> Void)?
    private var activityEventMonitor: Any?
    private var idleLockTimer: Timer?
    private var resignActiveObserver: NSObjectProtocol?
    private var distributedActivateObserver: NSObjectProtocol?
    private var lockStateCancellable: AnyCancellable?
    private var deferredNotificationFocusUserInfo: [String: String]?
    private var deferredShareImportURL: URL?
    private var hasDeferredShareImportPicker: Bool = false
    private let windowControllers = NSHashTable<WorkspaceWindowController>.weakObjects()
    private var hasPerformedTerminationCleanup = false

    func registerWindowController(_ controller: WorkspaceWindowController) -> Bool {
        let isPrimary = windowControllers.allObjects.isEmpty
        if !windowControllers.contains(controller) {
            windowControllers.add(controller)
        }
        return isPrimary
    }

    var primaryWindowController: WorkspaceWindowController? {
        windowControllers.allObjects.first
    }

    func dismissAllWindowSheetsForLock() {
        for controller in windowControllers.allObjects {
            controller.dismissAppLevelSheetsForLock()
        }
    }

    func performGlobalBeforeTerminateCleanup() {
        guard !hasPerformedTerminationCleanup else { return }
        hasPerformedTerminationCleanup = true
        primaryWindowController?.persistLastWorkspaceSnapshot()
        SSHControlMasterPool.shared.closeAll(synchronous: true)
        SSHTunnelManager.shared.stopAll(synchronous: true)
        TransferManager.shared.cancelAllTasks()
        ExternalEditSessionManager.shared.stopAllSessions()
        SSHKeyVaultManager.cleanupMaterializedKeys()
        for controller in windowControllers.allObjects {
            controller.terminateAllPTYs()
        }
        NativeSSHSession.cleanupStaleConnectionLogs(olderThan: 0)
        SSHTunnelManager.cleanupStaleTunnelArtifacts(olderThan: 0)
        ChildProcessFileGrants.cleanupStaleGrantFiles()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        guard UpdateManager.shouldEnforceSingleInstance() else { return }

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apexterm.app")
        let runningSummary = running.map {
            (pid: $0.processIdentifier, bundleIdentifier: $0.bundleIdentifier, isTerminated: $0.isTerminated)
        }
        let otherPIDs = Set(UpdateManager.otherRunningInstancePIDs(
            bundleIdentifier: "com.apexterm.app",
            currentPID: currentPID,
            runningApps: runningSummary
        ))

        if let existing = running.first(where: { otherPIDs.contains($0.processIdentifier) }) {
            NSApp.setActivationPolicy(.prohibited)
            DistributedNotificationCenter.default().postNotificationName(
                NSNotification.Name(UpdateManager.activateMainWindowNotificationName),
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            existing.unhide()
            existing.activate(options: [.activateAllWindows])
            exit(0)
        }

        let canonicalURL = URL(fileURLWithPath: "/Applications/AetherTerm.app")
        if let redirectURL = UpdateManager.canonicalRedirectAppURL(
            currentBundleURL: Bundle.main.bundleURL,
            installedAppURL: canonicalURL,
            installedExists: FileManager.default.fileExists(atPath: canonicalURL.path)
        ) {
            NSApp.setActivationPolicy(.prohibited)
            let openProc = Process()
            openProc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            openProc.arguments = ["-a", redirectURL.path]
            try? openProc.run()
            exit(0)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        ChildProcessFileGrants.cleanupStaleGrantFiles()
        SSHKeyVaultManager.cleanupStaleMaterializedKeys()
        NativeSSHSession.cleanupStaleConnectionLogs()
        SSHTunnelManager.cleanupStaleTunnelArtifacts()
        UpdateManager.cleanupStaleStagingDirectories(excluding: UpdateManager.shared.currentStagedAppURL)
        SessionStore.shared.pruneStaleRemotePathDefaults()
        let syncConfig = SyncSourceConfiguration.load(from: .standard)
        let autoSyncEnabled = UserDefaults.standard.bool(forKey: "icloud.sync.autoEnabled")
        if autoSyncEnabled || syncConfig.pushOnChangeEnabled {
            let syncManager = iCloudSyncManager.shared
            if syncManager.isAutoSyncEnabled && ProcessInfo.processInfo.environment["APEX_UI_TEST_REOPEN"] != "1" {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    guard !AppLockManager.shared.isLocked, syncManager.isAutoSyncEnabled else { return }
                    _ = try? await syncManager.syncNow()
                }
            }
        }
        UpdateManager.shared.onBeforeTerminateForUpdate = { [weak self] in
            self?.performTerminationCleanup()
        }

        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().delegate = self
        }

        activityEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]
        ) { event in
            MainActor.assumeIsolated {
                AppLockManager.shared.recordUserActivity()
            }
            return event
        }

        let timer = Timer(timeInterval: 15, repeats: true) { _ in
            Task { @MainActor in
                AppLockManager.shared.checkIdleLock()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        idleLockTimer = timer

        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                AppLockManager.shared.handleAppDidResignActive()
            }
        }

        lockStateCancellable = AppLockManager.shared.$isLocked
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] isLocked in
                guard let self, !isLocked else { return }
                self.flushDeferredRequestsAfterUnlock()
            }

        distributedActivateObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(UpdateManager.activateMainWindowNotificationName),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.reopenMainWindow?()
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        idleLockTimer?.invalidate()
        idleLockTimer = nil
        lockStateCancellable?.cancel()
        lockStateCancellable = nil
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
        if let distributedActivateObserver {
            DistributedNotificationCenter.default().removeObserver(distributedActivateObserver)
            self.distributedActivateObserver = nil
        }
        if let monitor = activityEventMonitor {
            NSEvent.removeMonitor(monitor)
            activityEventMonitor = nil
        }
        performTerminationCleanup()
    }

    func performTerminationCleanup() {
        if let onBeforeTerminate {
            onBeforeTerminate()
        } else {
            SSHControlMasterPool.shared.closeAll(synchronous: true)
            SSHTunnelManager.shared.stopAll(synchronous: true)
            TransferManager.shared.cancelAllTasks()
            ExternalEditSessionManager.shared.stopAllSessions()
            SSHKeyVaultManager.cleanupMaterializedKeys()
            NativeSSHSession.cleanupStaleConnectionLogs(olderThan: 0)
            SSHTunnelManager.cleanupStaleTunnelArtifacts(olderThan: 0)
        }
    }

    func enqueueOrDispatchShareImport(url: URL?) {
        if AppLockManager.shared.isLocked {
            if let url {
                deferredShareImportURL = url
                hasDeferredShareImportPicker = false
            } else if deferredShareImportURL == nil {
                hasDeferredShareImportPicker = true
            }
            return
        }
        IncomingShareCoordinator.shared.requestImport(url: url)
    }

    func enqueueOrDispatchNotificationFocus(userInfo: [String: String]) {
        if AppLockManager.shared.isLocked {
            deferredNotificationFocusUserInfo = userInfo
            return
        }
        let postedInfo: [AnyHashable: Any] = userInfo
        NotificationCenter.default.post(
            name: DesktopNotificationManager.focusTabNotification,
            object: nil,
            userInfo: postedInfo
        )
    }

    private func flushDeferredRequestsAfterUnlock() {
        guard !AppLockManager.shared.isLocked else { return }
        if let userInfo = deferredNotificationFocusUserInfo {
            deferredNotificationFocusUserInfo = nil
            let postedInfo: [AnyHashable: Any] = userInfo
            NotificationCenter.default.post(
                name: DesktopNotificationManager.focusTabNotification,
                object: nil,
                userInfo: postedInfo
            )
        }
        if let url = deferredShareImportURL {
            deferredShareImportURL = nil
            hasDeferredShareImportPicker = false
            IncomingShareCoordinator.shared.requestImport(url: url)
        } else if hasDeferredShareImportPicker {
            hasDeferredShareImportPicker = false
            IncomingShareCoordinator.shared.requestImport(url: nil)
        }
        IncomingURLRouter.shared.flushPendingIfUnlocked(sessionStore: SessionStore.shared)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = Self.sendableUserInfo(from: response.notification.request.content.userInfo)
        Task { @MainActor in
            self.enqueueOrDispatchNotificationFocus(userInfo: userInfo)
            self.reopenMainWindow?()
            NSApp.activate(ignoringOtherApps: true)
        }
        completionHandler()
    }

    nonisolated private static func sendableUserInfo(from raw: [AnyHashable: Any]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in raw {
            let keyStr = (key as? String) ?? String(describing: key)
            result[keyStr] = (value as? String) ?? String(describing: value)
        }
        return result
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            reopenMainWindow?()
            return reopenMainWindow == nil
        }
        return true
    }

    private var lastHandledURL: (url: URL, at: Date)?

    func shouldHandleIncomingURL(_ url: URL, now: Date = Date()) -> Bool {
        if let last = lastHandledURL,
           last.url == url,
           now.timeIntervalSince(last.at) < 1.0 {
            return false
        }
        lastHandledURL = (url, now)
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let targetURL = urls.first(where: { SessionBundleExporter.isSupportedShareFileURL($0) }) {
            guard shouldHandleIncomingURL(targetURL) else { return }
            enqueueOrDispatchShareImport(url: targetURL)
            reopenMainWindow?()
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        if let routeURL = urls.first(where: { IncomingURLRouter.isSupportedURL($0) }) {
            guard shouldHandleIncomingURL(routeURL) else { return }
            if IncomingURLRouter.shared.handle(url: routeURL, sessionStore: SessionStore.shared) {
                reopenMainWindow?()
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }
}

/// Zero-size bridge isolating `UpdateManager.shared` observation from root `ApexTermApp`,
/// so startup/background update status transitions never rebuild the entire main WindowGroup.
private struct UpdateSheetPresenterBridge: View {
    @ObservedObject private var updateManager = UpdateManager.shared
    let onSheetPresented: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .sheet(isPresented: $updateManager.isUpdateSheetPresented) {
                UpdateSheetView().apexTheme()
            }
            .onChange(of: updateManager.isUpdateSheetPresented) { _, isPresented in
                if isPresented {
                    onSheetPresented()
                }
            }
    }
}

private struct WorkspaceWindowRootView: View {
    let appDelegate: ApexTermAppDelegate
    @ObservedObject var sessionStore: SessionStore
    @ObservedObject var settings: AppSettings
    @ObservedObject var lockManager: AppLockManager
    let showMainWindow: () -> Void
    let onRunSnippet: (Snippet) -> Void

    @StateObject private var controller = WorkspaceWindowController()
    @State private var isPrimaryWindow = false

    private func confirmExternalURLSessionIfNeeded(_ session: Session) -> Bool {
        let isSaved = sessionStore.sessions.contains(where: { $0.id == session.id })
        if isSaved { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "确认连接外部链接指定的 SSH 主机？"
        alert.informativeText = "外部链接请求连接未保存的远程主机 \(session.username)@\(session.host):\(session.port)。仅在您信任该链接来源时允许连接。"
        alert.addButton(withTitle: "允许连接")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    var body: some View {
        ZStack {
            NavigationSplitView {
                SidebarView(
                    store: sessionStore,
                    selectedSession: $controller.selectedSidebarSession,
                    onConnect: { session in
                        controller.connectToSession(session)
                    },
                    onRunSnippet: onRunSnippet
                )
                .navigationSplitViewColumnWidth(
                    min: ApexStyle.minSidebarWidth,
                    ideal: ApexStyle.idealSidebarWidth,
                    max: ApexStyle.maxSidebarWidth
                )
            } detail: {
                WorkspaceView(
                    store: sessionStore,
                    activeTabs: $controller.activeTabs,
                    selectedTabId: $controller.selectedTabId
                )
            }
            .disabled(lockManager.isLocked)

            if lockManager.isLocked {
                AppLockOverlayView(lockManager: lockManager)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
            }
        }
        .focusedSceneValue(\.isWorkspaceWindow, true)
        .focusedSceneValue(\.workspaceController, controller)
        .onReceive(NotificationCenter.default.publisher(for: AppLockManager.appDidLockNotification)) { _ in
            controller.dismissAppLevelSheetsForLock()
        }
        .onChange(of: lockManager.isLocked) { _, isLocked in
            if isLocked {
                controller.dismissAppLevelSheetsForLock()
            } else {
                controller.restoreWorkspaceOnLaunchIfNeeded(
                    sessionStore: sessionStore,
                    settings: settings,
                    isLocked: isLocked,
                    isPrimaryWindow: isPrimaryWindow
                )
            }
        }
        .onChange(of: settings.controlMasterPoolEnabled) { _, enabled in
            SSHControlMasterPool.isPoolEnabled = enabled
        }
        .onReceive(NotificationCenter.default.publisher(for: AppSettings.didResetToDefaultsNotification)) { _ in
            SSHControlMasterPool.isPoolEnabled = settings.controlMasterPoolEnabled
        }
        .onChange(of: controller.activeTabs.map(\.id)) { _, _ in
            if isPrimaryWindow {
                controller.persistLastWorkspaceSnapshot()
            }
        }
        .onChange(of: controller.selectedTabId) { _, _ in
            if isPrimaryWindow {
                controller.persistLastWorkspaceSnapshot()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            appDelegate.performGlobalBeforeTerminateCleanup()
        }
        .navigationSplitViewStyle(.balanced)
        .background {
            ZStack {
                WindowStateView()
                SettingsOpenerBridge()
                UpdateSheetPresenterBridge {
                    if controller.isAboutPresented {
                        controller.isAboutPresented = false
                    }
                }
            }
            .frame(width: 0, height: 0)
        }
        .apexTheme()
        .frame(minWidth: ApexStyle.minWindowWidth, minHeight: ApexStyle.minWindowHeight)
        .sheet(isPresented: $controller.isAboutPresented) {
            AboutView().apexTheme()
        }
        .sheet(isPresented: $controller.isShortcutsPresented) {
            ShortcutsSheetView().apexTheme()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("OpenAboutModal"))) { _ in
            guard !lockManager.isLocked, isPrimaryWindow else { return }
            controller.isAboutPresented = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("OpenShortcutsModal"))) { _ in
            guard !lockManager.isLocked, isPrimaryWindow else { return }
            controller.isShortcutsPresented = true
        }
        .onChange(of: sessionStore.sessions) { _, updatedSessions in
            WorkspaceView.syncActiveTabs(controller.activeTabs, with: updatedSessions)
            if let selected = controller.selectedSidebarSession {
                if let refreshed = updatedSessions.first(where: { $0.id == selected.id }) {
                    controller.selectedSidebarSession = refreshed
                } else if !selected.isLocal {
                    controller.selectedSidebarSession = nil
                }
            }
        }
        .onOpenURL { url in
            guard appDelegate.shouldHandleIncomingURL(url) else { return }
            if SessionBundleExporter.isSupportedShareFileURL(url) {
                appDelegate.enqueueOrDispatchShareImport(url: url)
                showMainWindow()
            } else if IncomingURLRouter.isSupportedURL(url) {
                if IncomingURLRouter.shared.handle(url: url, sessionStore: sessionStore) {
                    showMainWindow()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: IncomingURLRouter.connectSessionNotification)) { notif in
            guard !lockManager.isLocked else { return }
            guard isPrimaryWindow else { return }
            if let session = notif.object as? Session {
                guard confirmExternalURLSessionIfNeeded(session) else { return }
                controller.connectToSession(session)
                showMainWindow()
            }
        }
        .onAppear {
            isPrimaryWindow = appDelegate.registerWindowController(controller)
            SSHControlMasterPool.isPoolEnabled = settings.controlMasterPoolEnabled
            appDelegate.reopenMainWindow = { showMainWindow() }
            appDelegate.onBeforeTerminate = { appDelegate.performGlobalBeforeTerminateCleanup() }
            UpdateManager.shared.onBeforeTerminateForUpdate = { appDelegate.performGlobalBeforeTerminateCleanup() }
            lockManager.onDidLock = { appDelegate.dismissAllWindowSheetsForLock() }
            controller.restoreWorkspaceOnLaunchIfNeeded(
                sessionStore: sessionStore,
                settings: settings,
                isLocked: lockManager.isLocked,
                isPrimaryWindow: isPrimaryWindow
            )
        }
        .task {
            if isPrimaryWindow && UpdateManager.shared.distributionChannel == .direct && settings.checkForUpdatesOnLaunch && ProcessInfo.processInfo.environment["APEX_UI_TEST_REOPEN"] != "1" {
                await UpdateManager.shared.checkForUpdates(manual: false)
            }
        }
    }
}

@main
struct ApexTermApp: App {
    @NSApplicationDelegateAdaptor(ApexTermAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @StateObject private var sessionStore = SessionStore.shared
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var lockManager = AppLockManager.shared
    
    @FocusedValue(\.isWorkspaceWindow) private var isWorkspaceWindow
    @FocusedValue(\.workspaceController) private var focusedWorkspaceController

    private var activeController: WorkspaceWindowController? {
        focusedWorkspaceController ?? appDelegate.primaryWindowController
    }

    private var activeTabs: [TerminalTabItem] {
        activeController?.activeTabs ?? []
    }

    private var selectedTabId: UUID? {
        activeController?.selectedTabId
    }

    private var menuBarInsertionBinding: Binding<Bool> {
        Binding(
            get: {
                MenuBarQuickConnectModel.shouldInsertMenuBarExtra(
                    menuBarQuickAccessEnabled: settings.menuBarQuickAccessEnabled
                )
            },
            set: { newValue in
                guard let resolved = MenuBarQuickConnectModel.resolvedMenuBarInsertionWrite(
                    proposed: newValue,
                    menuBarQuickAccessEnabled: settings.menuBarQuickAccessEnabled
                ) else {
                    return
                }
                // Defer out of SwiftUI's AppGraph / NSStatusItem KVO transaction so genuine user
                // changes (e.g. ⌘-dragging the status item out of the menu bar) never publish
                // changes from within a view update.
                DispatchQueue.main.async {
                    if settings.menuBarQuickAccessEnabled != resolved {
                        settings.menuBarQuickAccessEnabled = resolved
                    }
                }
            }
        )
    }
    
    var body: some Scene {
        WindowGroup(id: "main") {
            WorkspaceWindowRootView(
                appDelegate: appDelegate,
                sessionStore: sessionStore,
                settings: settings,
                lockManager: lockManager,
                showMainWindow: { showMainWindow() },
                onRunSnippet: { runSnippet($0) }
            )
        }
        .windowToolbarStyle(.unifiedCompact(showsTitle: true))
        .defaultSize(width: ApexStyle.defaultWindowWidth, height: ApexStyle.defaultWindowHeight)
        .commands {
            CommandGroup(after: .toolbar) {
                Divider()

                Button("放大终端字体") {
                    guard !lockManager.isLocked else { return }
                    settings.increaseTerminalFontSize()
                }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(lockManager.isLocked || settings.fontSize >= AppSettings.maxTerminalFontSize)

                Button("缩小终端字体") {
                    guard !lockManager.isLocked else { return }
                    settings.decreaseTerminalFontSize()
                }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(lockManager.isLocked || settings.fontSize <= AppSettings.minTerminalFontSize)

                Button("重置终端字体") {
                    guard !lockManager.isLocked else { return }
                    settings.resetTerminalFontSize()
                }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(lockManager.isLocked || settings.fontSize == AppSettings.defaultTerminalFontSize)

                Divider()

                Button("上一条命令提示符") {
                    dispatchPromptJump(.previous)
                }
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(lockManager.isLocked || isWorkspaceWindow != true || !activeTabs.contains(where: { $0.id == selectedTabId }))

                Button("下一条命令提示符") {
                    dispatchPromptJump(.next)
                }
                .keyboardShortcut(.downArrow, modifiers: .command)
                .disabled(lockManager.isLocked || isWorkspaceWindow != true || !activeTabs.contains(where: { $0.id == selectedTabId }))
            }

            CommandGroup(after: .windowArrangement) {
                Button(L10n.menuShowMainWindow) {
                    showMainWindow()
                }
                .keyboardShortcut("0", modifiers: [.command, .shift])

                Button(L10n.menuLockAppAction) {
                    lockManager.lockNow()
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])
            }

            CommandGroup(replacing: .appInfo) {
                Button(L10n.menuAbout) {
                    guard !lockManager.isLocked else { return }
                    activeController?.isAboutPresented = true
                }
                .disabled(lockManager.isLocked)
                
                Button(L10n.menuCheckUpdates) {
                    guard !lockManager.isLocked else { return }
                    if UpdateManager.shared.distributionChannel == .appStore {
                        NSWorkspace.shared.open(DistributionChannel.appStoreURL)
                    } else {
                        Task {
                            await UpdateManager.shared.checkForUpdates(manual: true)
                        }
                    }
                }
                .disabled(lockManager.isLocked)
            }
            
            CommandGroup(replacing: .newItem) {
                Button(L10n.menuNewLocalTerminal) {
                    guard !lockManager.isLocked else { return }
                    openLocalTerminal()
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(lockManager.isLocked)
                
                Button(L10n.menuDuplicateOrNewTab) {
                    guard !lockManager.isLocked else { return }
                    if activeTabs.contains(where: { $0.id == selectedTabId }) {
                        activeController?.duplicateCurrentSession()
                    } else if let selected = activeController?.selectedSidebarSession ?? sessionStore.sessions.first {
                        activeController?.connectToSession(selected)
                    } else {
                        activeController?.openLocalTerminal()
                    }
                }
                .keyboardShortcut("t", modifiers: .command)
                .disabled(lockManager.isLocked)
                
                Divider()
                
                Button(L10n.menuExportSessions) {
                    guard !lockManager.isLocked else { return }
                    exportSessions()
                }
                .disabled(lockManager.isLocked)
                
                Button(L10n.menuImportSessions) {
                    guard !lockManager.isLocked else { return }
                    importSessions()
                }
                .disabled(lockManager.isLocked)
            }
            
            CommandGroup(after: .pasteboard) {
                Button(L10n.menuFind) {
                    guard !lockManager.isLocked else { return }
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
                .disabled(lockManager.isLocked)
            }
            
            CommandGroup(replacing: .saveItem) {
                Button(L10n.menuCloseCurrentPaneOrTab) {
                    guard !lockManager.isLocked else { return }
                    if isWorkspaceWindow == true, NSApp.keyWindow?.sheetParent == nil,
                       NSApp.keyWindow?.attachedSheet == nil,
                       activeTabs.contains(where: { $0.id == selectedTabId }) {
                        NotificationCenter.default.post(name: WorkspaceView.requestCloseCurrentTabNotification, object: nil)
                    } else {
                        NSApplication.shared.keyWindow?.performClose(nil)
                    }
                }
                .keyboardShortcut("w", modifiers: .command)
                .disabled(lockManager.isLocked)
            }

            CommandMenu(L10n.menuSession) {
                Button(L10n.menuDuplicateToNewTab) {
                    guard !lockManager.isLocked else { return }
                    duplicateCurrentSession()
                }
                .disabled(lockManager.isLocked || activeTabs.isEmpty)

                Button(L10n.menuReconnectSession) {
                    guard !lockManager.isLocked else { return }
                    if let current = activeTabs.first(where: { $0.id == selectedTabId }),
                       let active = current.activePane {
                        current.reconnect(pane: active)
                    }
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(lockManager.isLocked || !activeTabs.contains(where: { $0.id == selectedTabId }))
                
                Divider()
                
                Button(L10n.menuDisconnect) {
                    guard !lockManager.isLocked else { return }
                    NotificationCenter.default.post(name: WorkspaceView.requestCloseCurrentTabNotification, object: nil)
                }
                .disabled(lockManager.isLocked || !activeTabs.contains(where: { $0.id == selectedTabId }))

                let selectedIdx = activeTabs.firstIndex(where: { $0.id == selectedTabId })
                Menu(L10n.menuCloseSessionsSubmenu) {
                    Button(L10n.menuCloseCurrentSession) {
                        guard !lockManager.isLocked else { return }
                        NotificationCenter.default.post(name: WorkspaceView.requestCloseCurrentTabNotification, object: nil)
                    }
                    .disabled(lockManager.isLocked || selectedIdx == nil)

                    Button(L10n.menuCloseLeftSessions) {
                        guard !lockManager.isLocked else { return }
                        NotificationCenter.default.post(name: WorkspaceView.requestCloseTabsToTheLeftNotification, object: nil)
                    }
                    .disabled(lockManager.isLocked || (selectedIdx ?? 0) <= 0)

                    Button(L10n.menuCloseRightSessions) {
                        guard !lockManager.isLocked else { return }
                        NotificationCenter.default.post(name: WorkspaceView.requestCloseTabsToTheRightNotification, object: nil)
                    }
                    .disabled(lockManager.isLocked || selectedIdx == nil || (selectedIdx ?? 0) >= activeTabs.count - 1)

                    Button(L10n.menuCloseOtherSessions) {
                        guard !lockManager.isLocked else { return }
                        NotificationCenter.default.post(name: WorkspaceView.requestCloseOtherTabsNotification, object: nil)
                    }
                    .disabled(lockManager.isLocked || activeTabs.count <= 1 || selectedIdx == nil)

                    Divider()

                    Button(L10n.menuCloseAllSessions) {
                        guard !lockManager.isLocked else { return }
                        NotificationCenter.default.post(name: WorkspaceView.requestCloseAllTabsNotification, object: nil)
                    }
                    .disabled(lockManager.isLocked || activeTabs.isEmpty)
                }
                .disabled(lockManager.isLocked || activeTabs.isEmpty)
                
                Divider()
                
                Button(L10n.menuSplitVertical) {
                    guard !lockManager.isLocked else { return }
                    if let current = activeTabs.first(where: { $0.id == selectedTabId }) {
                        current.split(mode: .vertical)
                    }
                }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(lockManager.isLocked || !activeTabs.contains(where: { $0.id == selectedTabId }))
                
                Button(L10n.menuSplitHorizontal) {
                    guard !lockManager.isLocked else { return }
                    if let current = activeTabs.first(where: { $0.id == selectedTabId }) {
                        current.split(mode: .horizontal)
                    }
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(lockManager.isLocked || !activeTabs.contains(where: { $0.id == selectedTabId }))
                
                Button(L10n.menuToggleMaximizePane) {
                    guard !lockManager.isLocked else { return }
                    if let current = activeTabs.first(where: { $0.id == selectedTabId }) {
                        current.toggleMaximizeActivePane()
                    }
                }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(lockManager.isLocked || (activeTabs.first(where: { $0.id == selectedTabId })?.panes.count ?? 0) < 2)

                Button(L10n.menuNextPane) {
                    guard !lockManager.isLocked else { return }
                    if let current = activeTabs.first(where: { $0.id == selectedTabId }) {
                        current.focusNextPane()
                    }
                }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                .disabled(lockManager.isLocked || (activeTabs.first(where: { $0.id == selectedTabId })?.panes.count ?? 0) < 2)

                Button(L10n.menuPreviousPane) {
                    guard !lockManager.isLocked else { return }
                    if let current = activeTabs.first(where: { $0.id == selectedTabId }) {
                        current.focusPreviousPane()
                    }
                }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                .disabled(lockManager.isLocked || (activeTabs.first(where: { $0.id == selectedTabId })?.panes.count ?? 0) < 2)

                Button(L10n.menuNextPaneVertical) {
                    guard !lockManager.isLocked else { return }
                    if let current = activeTabs.first(where: { $0.id == selectedTabId }) {
                        current.focusNextPane()
                    }
                }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                .disabled(lockManager.isLocked || (activeTabs.first(where: { $0.id == selectedTabId })?.panes.count ?? 0) < 2)

                Button(L10n.menuPreviousPaneVertical) {
                    guard !lockManager.isLocked else { return }
                    if let current = activeTabs.first(where: { $0.id == selectedTabId }) {
                        current.focusPreviousPane()
                    }
                }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                .disabled(lockManager.isLocked || (activeTabs.first(where: { $0.id == selectedTabId })?.panes.count ?? 0) < 2)

                Divider()

                Button(L10n.menuNextTab) {
                    guard !lockManager.isLocked else { return }
                    selectNextTab()
                }
                .keyboardShortcut("]", modifiers: [.command, .shift])
                .disabled(lockManager.isLocked || activeTabs.count < 2)

                Button(L10n.menuPreviousTab) {
                    guard !lockManager.isLocked else { return }
                    selectPreviousTab()
                }
                .keyboardShortcut("[", modifiers: [.command, .shift])
                .disabled(lockManager.isLocked || activeTabs.count < 2)

                Button("向左移动标签页") {
                    guard !lockManager.isLocked else { return }
                    NotificationCenter.default.post(name: WorkspaceView.moveActiveTabLeftNotification, object: nil)
                }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .control])
                .disabled(lockManager.isLocked || activeTabs.count < 2)

                Button("向右移动标签页") {
                    guard !lockManager.isLocked else { return }
                    NotificationCenter.default.post(name: WorkspaceView.moveActiveTabRightNotification, object: nil)
                }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .control])
                .disabled(lockManager.isLocked || activeTabs.count < 2)

                Menu(L10n.menuSwitchTabSubmenu) {
                    ForEach(1...9, id: \.self) { number in
                        Button(L10n.menuSwitchToTab(number)) {
                            guard !lockManager.isLocked else { return }
                            guard let controller = activeController,
                                  controller.activeTabs.indices.contains(number - 1) else { return }
                            controller.selectedTabId = controller.activeTabs[number - 1].id
                        }
                        .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
                        .disabled(lockManager.isLocked || !activeTabs.indices.contains(number - 1))
                    }
                }
                .disabled(lockManager.isLocked || activeTabs.isEmpty)
                
                Divider()
                
                Button(L10n.menuClearScrollback) {
                    guard !lockManager.isLocked else { return }
                    clearActiveTerminalScreen()
                }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(lockManager.isLocked || !activeTabs.contains(where: { $0.id == selectedTabId }))

                Button("导出终端内容…") {
                    guard !lockManager.isLocked else { return }
                    NotificationCenter.default.post(name: WorkspaceView.exportTranscriptNotification, object: nil)
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(lockManager.isLocked || !activeTabs.contains(where: { $0.id == selectedTabId }))
                
                Divider()
                
                Button(L10n.menuCommandPalette) {
                    guard !lockManager.isLocked else { return }
                    NotificationCenter.default.post(name: NSNotification.Name("TriggerCommandPalette"), object: nil)
                }
                .keyboardShortcut("p", modifiers: .command)
                .disabled(lockManager.isLocked)
                
                Button(L10n.menuSSHTunnels) {
                    guard !lockManager.isLocked else { return }
                    NotificationCenter.default.post(name: NSNotification.Name("TriggerSSHTunnels"), object: nil)
                }
                .keyboardShortcut("t", modifiers: [.command, .option])
                .disabled(lockManager.isLocked)

                Button(L10n.menuBatchOperations) {
                    guard !lockManager.isLocked else { return }
                    CommandPaletteItem.postOpenBatchOperations(sessionIDs: [], folder: nil)
                }
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(lockManager.isLocked)

                Button(L10n.menuProcessInspector) {
                    guard !lockManager.isLocked else { return }
                    NotificationCenter.default.post(name: NSNotification.Name("TriggerProcessInspector"), object: nil)
                }
                .keyboardShortcut("k", modifiers: [.command, .option])
                .disabled(lockManager.isLocked || !activeTabs.contains(where: { $0.id == selectedTabId }))

                Button(L10n.menuToggleSFTP) {
                    guard !lockManager.isLocked else { return }
                    NotificationCenter.default.post(name: WorkspaceView.toggleSFTPNotification, object: nil)
                }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(lockManager.isLocked || !activeTabs.contains(where: { $0.id == selectedTabId }))
                
                Button(L10n.menuToggleQuickCommandBar) {
                    guard !lockManager.isLocked else { return }
                    NotificationCenter.default.post(name: NSNotification.Name("TriggerQuickCommandBar"), object: nil)
                }
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(lockManager.isLocked)

                Button(L10n.menuToggleBroadcastBar) {
                    guard !lockManager.isLocked else { return }
                    NotificationCenter.default.post(name: WorkspaceView.toggleBroadcastBarNotification, object: nil)
                }
                .disabled(lockManager.isLocked || activeTabs.count < 2)

                Button(L10n.menuCopyLastCommandOutput) {
                    guard !lockManager.isLocked else { return }
                    NotificationCenter.default.post(name: NSNotification.Name("TriggerCopyLastCommandOutput"), object: nil)
                }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(lockManager.isLocked || !activeTabs.contains(where: { $0.id == selectedTabId }))
            }
            
            CommandGroup(replacing: .help) {
                Button(L10n.menuShortcuts) {
                    guard !lockManager.isLocked else { return }
                    activeController?.isShortcutsPresented = true
                }
                .keyboardShortcut("/", modifiers: .command)
                .disabled(lockManager.isLocked)
                
                Divider()
                
                Button(L10n.menuDocumentation) {
                    guard !lockManager.isLocked else { return }
                    if let url = URL(string: "https://github.com/bcblr1993/ApexTerm#readme") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .disabled(lockManager.isLocked)
                
                Button(L10n.menuGitHubRepo) {
                    guard !lockManager.isLocked else { return }
                    if let url = URL(string: "https://github.com/bcblr1993/ApexTerm") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .disabled(lockManager.isLocked)
                
                Button(L10n.menuReportIssue) {
                    guard !lockManager.isLocked else { return }
                    if let url = URL(string: "https://github.com/bcblr1993/ApexTerm/issues/new") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .disabled(lockManager.isLocked)
            }
        }
        
        Settings {
            ZStack {
                SettingsView().apexTheme()
                    .disabled(lockManager.isLocked)

                if lockManager.isLocked {
                    AppLockOverlayView(lockManager: lockManager)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .apexTheme()
                }
            }
            .focusedSceneValue(\.isWorkspaceWindow, false)
        }

        MenuBarExtra(
            "AetherTerm",
            systemImage: "terminal.fill",
            isInserted: menuBarInsertionBinding
        ) {
            MenuBarQuickConnectView(
                store: sessionStore,
                onShowMainWindow: {
                    showMainWindow()
                }
            )
        }
        .menuBarExtraStyle(.window)
    }

    private func clearActiveTerminalScreen() {
        activeController?.clearActiveTerminalScreen()
    }

    private func showMainWindow() {
        let workspace = NSApp.windows.first(where: {
            $0.isVisible && ($0.frameAutosaveName == "ApexTerm.MainWorkspace"
                || $0.identifier?.rawValue.hasPrefix("main-") == true)
        }) ?? NSApp.windows.first(where: { $0.frameAutosaveName == "ApexTerm.MainWorkspace" })
        if let window = workspace {
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            openWindow(id: "main")
        }
    }
    
    private func exportSessions() {
        guard !lockManager.isLocked else { return }
        showMainWindow()
        IncomingShareCoordinator.shared.requestExport()
    }
    
    private func importSessions() {
        showMainWindow()
        appDelegate.enqueueOrDispatchShareImport(url: nil)
    }

    private func duplicateCurrentSession() {
        activeController?.duplicateCurrentSession()
    }

    private func selectNextTab() {
        activeController?.selectNextTab()
    }

    private func selectPreviousTab() {
        activeController?.selectPreviousTab()
    }

    private func openLocalTerminal() {
        activeController?.openLocalTerminal()
    }
    
    private func runSnippet(_ snippet: Snippet) {
        NotificationCenter.default.post(name: WorkspaceView.executeSnippetNotification, object: snippet)
    }

    private func dispatchPromptJump(_ direction: PromptJumpDirection) {
        activeController?.dispatchPromptJump(
            direction,
            isLocked: lockManager.isLocked,
            isWorkspaceWindow: isWorkspaceWindow == true
        )
    }
}
