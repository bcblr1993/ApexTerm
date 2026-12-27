import SwiftUI
import ApexCore
import ApexSSH
import ApexTerminal


struct BatchOperationsRequest: Identifiable {
    let id = UUID()
    let sessionIDs: Set<UUID>
    let folderName: String?
}

private struct OpenConnectionDoctorActionKey: EnvironmentKey {
    static let defaultValue: (@MainActor (Session) -> Void)? = nil
}

private extension EnvironmentValues {
    var openConnectionDoctorAction: (@MainActor (Session) -> Void)? {
        get { self[OpenConnectionDoctorActionKey.self] }
        set { self[OpenConnectionDoctorActionKey.self] = newValue }
    }
}

/// Central workspace view with tabs, terminal, SFTP split, and FinalShell live dashboard
public struct WorkspaceView: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @ObservedObject public var store: SessionStore
    @Binding public var activeTabs: [TerminalTabItem]
    @Binding public var selectedTabId: UUID?
    
    @State var isBroadcastActive = false
    @State var isBroadcastBarVisible = false
    @State var includedBroadcastTabIDs: Set<UUID> = []
    @State private var isShowingSaveSnapshotAlert = false
    @State private var snapshotNameText = ""
    @AppStorage("workspace.filesSplitRatio") var storedSplitRatio: Double = 0.70
    private var splitRatioBinding: Binding<CGFloat> {
        Binding(get: { CGFloat(min(max(storedSplitRatio, 0.2), 0.85)) },
                set: { storedSplitRatio = Double(min(max($0, 0.2), 0.85)) })
    }
    @State private var splitDragStartRatio: CGFloat?
    @AppStorage("workspace.filesVisible") var isSFTPVisible = true
    @State private var isQuickCommandBarVisible: Bool = false
    @State private var isCommandPalettePresented: Bool = false
    @State private var isTunnelModalPresented: Bool = false
    @State private var isProcessInspectorPresented: Bool = false
    @State private var isTriggerManagerPresented: Bool = false
    @State private var isNewSessionSheetPresented: Bool = false
    @State private var isSSHConfigImportPresented: Bool = false
    @State private var connectionDoctorSession: Session? = nil
    @State private var isConfirmingBroadcastEnable: Bool = false
    @State var batchOperationsRequest: BatchOperationsRequest?
    @State private var dismissedQuickConnectBannerTabIDs: Set<UUID> = []
    @State var markedConnectedTabIDs: Set<UUID> = []
    /// Owned here, not by the toolbar-hosted capsule, so the popover survives toolbar rebuilds.
    /// Held without observation: toggling it must not re-evaluate the toolbar, which would tear
    /// down the popover's anchor and re-present it as a non-key window that ignores Escape.
    @State private var metricsDetail = MetricsDetailPresentation()
    @AppStorage("workspace.metricsDockWidth") private var storedMetricsDockWidth: Double = Double(WorkspaceMainAreaWithMetricsDock.defaultDockedMetricsWidth)
    private var metricsDockWidthBinding: Binding<CGFloat> {
        Binding(
            get: { CGFloat(storedMetricsDockWidth) },
            set: { storedMetricsDockWidth = Double($0) }
        )
    }
    @State private var metricsDockDragStartWidth: CGFloat?
    /// Owned here without observation so toggling the transfer drawer never triggers toolbar rebuilds.
    @State private var transferDrawer = TransferDrawerPresentation()
    @State private var workspaceContentSize: CGSize = .zero
    @State var windowReference = WindowReference()
    @State var workspaceInstanceID = UUID()
    @State private var draggedTabID: UUID?
    @State private var dropTargetTabID: UUID?
    @State var hudToastMessage: String?
    @State var hudToastToken = UUID()
    @State var hudToastIsWarning: Bool = false
    @State private var pendingSnippetForVariables: Snippet? = nil
    @State private var pendingSnippetVariables: [String: String] = [:]
    @State var pendingCloseRequest: PendingCloseRequest? = nil
    
    public static let executeSnippetNotification = NSNotification.Name("ExecuteSnippetInWorkspace")
    public static let clearTerminalScreenNotification = Notification.Name("ApexTermClearTerminalScreen")
    public static let requestCloseCurrentTabNotification = Notification.Name("ApexTermRequestCloseCurrentTab")
    public static let requestCloseAllTabsNotification = Notification.Name("ApexTermRequestCloseAllTabs")
    public static let requestCloseTabsToTheLeftNotification = Notification.Name("ApexTermRequestCloseTabsToTheLeft")
    public static let requestCloseTabsToTheRightNotification = Notification.Name("ApexTermRequestCloseTabsToTheRight")
    public static let requestCloseOtherTabsNotification = Notification.Name("ApexTermRequestCloseOtherTabs")
    public static let moveActiveTabLeftNotification = Notification.Name("ApexTermMoveActiveTabLeft")
    public static let moveActiveTabRightNotification = Notification.Name("ApexTermMoveActiveTabRight")
    public static let exportTranscriptNotification = Notification.Name("ApexTermExportTranscript")
    public static let toggleSFTPNotification = Notification.Name("TriggerToggleSFTP")
    public static let toggleBroadcastBarNotification = Notification.Name("TriggerToggleBroadcastBar")
    public static let openConnectionDoctorNotification = Notification.Name("ApexTermOpenConnectionDoctor")

    /// Computes the subtle corner watermark label for a terminal pane based on user preference and session tier.
    nonisolated public static func environmentWatermarkText(
        for tier: EnvironmentTier?,
        enabled: Bool
    ) -> String? {
        guard enabled, let tier else { return nil }
        switch tier {
        case .prod: return "PROD"
        case .staging: return "STAGING"
        case .dev: return nil
        }
    }

    /// Formats a passive SSH RTT measurement for the compact status bar latency pill.
    nonisolated public static func formatLatencyPill(ms: Int?) -> String? {
        guard let ms, ms > 0 else { return nil }
        return "\(ms)ms"
    }
    
    // Tab Rename
    @State private var tabToRename: TerminalTabItem?
    @State private var tabRenameText: String = ""
    @State private var isShowingTabRenameAlert: Bool = false

    public struct TabCloseGuardSummary: Equatable, Sendable {
        public let activeExternalEditsCount: Int
        public let activeExternalEditFiles: [String]
        public let liveTUICount: Int
        public let runningCommandCount: Int

        public var requiresConfirmation: Bool {
            activeExternalEditsCount > 0 || liveTUICount > 0 || runningCommandCount > 0
        }

        public var confirmationMessage: String {
            var reasons: [String] = []
            if activeExternalEditsCount > 0 {
                let sample = activeExternalEditFiles.prefix(3).joined(separator: "、")
                let suffix = activeExternalEditFiles.count > 3 ? " 等 \(activeExternalEditsCount) 个文件" : ""
                reasons.append("存在未关闭的外部编辑器实时同步文件（\(sample)\(suffix)）")
            }
            if liveTUICount > 0 {
                reasons.append("检测到 \(liveTUICount) 个窗格正在运行全屏交互程序（如 Vim/htop/tmux）")
            }
            if runningCommandCount > 0 {
                reasons.append("检测到 \(runningCommandCount) 个正在运行的前台命令")
            }
            return reasons.joined(separator: "；") + "。关闭后将立即终止对应连接并清理临时编辑状态。"
        }
    }

    enum PendingCloseRequest {
        case closeTab(TerminalTabItem, String, TabCloseGuardSummary)
        case closeOtherTabs(TerminalTabItem, TabCloseGuardSummary)
        case closeTabsToTheLeft(TerminalTabItem, TabCloseGuardSummary)
        case closeTabsToTheRight(TerminalTabItem, TabCloseGuardSummary)
        case closeAllTabs(TabCloseGuardSummary)
        case closePane(TerminalTabItem, UUID, TabCloseGuardSummary)

        var summary: TabCloseGuardSummary {
            switch self {
            case .closeTab(_, _, let s), .closeOtherTabs(_, let s), .closeTabsToTheLeft(_, let s), .closeTabsToTheRight(_, let s), .closeAllTabs(let s), .closePane(_, _, let s):
                return s
            }
        }

        var title: String {
            switch self {
            case .closeTab(_, let tabTitle, _): return "确认关闭标签页「\(tabTitle)」？"
            case .closeOtherTabs: return "确认关闭其他标签页？"
            case .closeTabsToTheLeft: return "确认关闭左侧会话？"
            case .closeTabsToTheRight: return "确认关闭右侧标签页？"
            case .closeAllTabs: return "确认关闭所有打开会话？"
            case .closePane: return "确认关闭当前分屏窗格？"
            }
        }
    }

    public static func tabsToTheLeft(of tabID: UUID, in tabs: [TerminalTabItem]) -> [TerminalTabItem] {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }), idx > 0 else { return [] }
        return Array(tabs.prefix(upTo: idx))
    }

    public static func tabsToTheRight(of tabID: UUID, in tabs: [TerminalTabItem]) -> [TerminalTabItem] {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }), idx + 1 < tabs.count else { return [] }
        return Array(tabs.suffix(from: idx + 1))
    }

    public static func otherTabs(excluding tabID: UUID, in tabs: [TerminalTabItem]) -> [TerminalTabItem] {
        tabs.filter { $0.id != tabID }
    }

    public static func hasTabsToTheLeft(of tabID: UUID, in tabs: [TerminalTabItem]) -> Bool {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return false }
        return idx > 0
    }

    public static func hasTabsToTheRight(of tabID: UUID, in tabs: [TerminalTabItem]) -> Bool {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return false }
        return idx + 1 < tabs.count
    }

    /// Selects at most one connected pane per tab so split panes never receive duplicate broadcast input.
    public static func broadcastTargetPane(for tab: TerminalTabItem) -> TerminalPaneItem? {
        if let active = tab.activePane, active.connectionState == .connected {
            return active
        }
        for p in tab.panes where p.connectionState == .connected {
            return p
        }
        return nil
    }

    public static func makeBroadcastTargetItems(
        for tabs: [TerminalTabItem],
        selectedTabIDs: Set<UUID>
    ) -> [BroadcastTargetItem] {
        tabs.compactMap { tab in
            guard broadcastTargetPane(for: tab) != nil else { return nil }
            return BroadcastTargetItem(
                tabID: tab.id,
                title: tab.displayTitle,
                environmentTier: tab.session.environmentTier,
                isSelected: selectedTabIDs.contains(tab.id)
            )
        }
    }

    public static func broadcastTargets(
        in tabs: [TerminalTabItem],
        selectedTabIDs: Set<UUID>? = nil
    ) -> [(tab: TerminalTabItem, pane: TerminalPaneItem)] {
        tabs.compactMap { tab in
            if let selectedTabIDs, !selectedTabIDs.contains(tab.id) {
                return nil
            }
            guard let target = broadcastTargetPane(for: tab) else { return nil }
            return (tab, target)
        }
    }

    public static func broadcastTargetCount(in tabs: [TerminalTabItem], selectedTabIDs: Set<UUID>? = nil) -> Int {
        broadcastTargets(in: tabs, selectedTabIDs: selectedTabIDs).count
    }

    public static func broadcastRemoteTargetCount(in tabs: [TerminalTabItem], selectedTabIDs: Set<UUID>? = nil) -> Int {
        broadcastTargets(in: tabs, selectedTabIDs: selectedTabIDs).filter { !$0.tab.session.isLocal }.count
    }

    public static func dispatchInputPayload(
        _ data: Data,
        activePane: TerminalPaneItem,
        activeTab: TerminalTabItem,
        allTabs: [TerminalTabItem],
        isBroadcastActive: Bool,
        selectedBroadcastTabIDs: Set<UUID>? = nil
    ) {
        let shouldRefreshLinkage = data.contains(13) || data.contains(10)
        if isBroadcastActive {
            for target in broadcastTargets(in: allTabs, selectedTabIDs: selectedBroadcastTabIDs) {
                target.pane.sshClient.sendInputSync(data)
                if shouldRefreshLinkage && target.tab.isDirectoryLinkageEnabled {
                    target.tab.scheduleDirectoryLinkageRefresh()
                }
            }
        } else {
            activePane.sshClient.sendInputSync(data)
            if shouldRefreshLinkage && activeTab.isDirectoryLinkageEnabled {
                activeTab.scheduleDirectoryLinkageRefresh()
            }
        }
    }

    public static func closeGuardSummary(
        for tabs: [TerminalTabItem],
        externalEditSessions: [ExternalEditSessionManager.ActiveEditSession]
    ) -> TabCloseGuardSummary {
        let tabIDs = Set(tabs.map(\.id))
        let matchingEdits = externalEditSessions.filter { edit in
            guard let tid = edit.tabID else { return false }
            return tabIDs.contains(tid)
        }
        var liveTUIs = 0
        var runningCommands = 0
        for tab in tabs {
            for pane in tab.panes where pane.connectionState == .connected {
                if pane.ringBuffer.isInAlternateScreen {
                    liveTUIs += 1
                } else if pane.ringBuffer.shellIntegration.inFlightRecord != nil {
                    runningCommands += 1
                }
            }
        }
        return TabCloseGuardSummary(
            activeExternalEditsCount: matchingEdits.count,
            activeExternalEditFiles: matchingEdits.map(\.fileName),
            liveTUICount: liveTUIs,
            runningCommandCount: runningCommands
        )
    }

    public static func paneCloseGuardSummary(for pane: TerminalPaneItem) -> TabCloseGuardSummary {
        let isLiveTUI = pane.connectionState == .connected && pane.ringBuffer.isInAlternateScreen
        let isRunningCmd = pane.connectionState == .connected && !isLiveTUI && pane.ringBuffer.shellIntegration.inFlightRecord != nil
        return TabCloseGuardSummary(
            activeExternalEditsCount: 0,
            activeExternalEditFiles: [],
            liveTUICount: isLiveTUI ? 1 : 0,
            runningCommandCount: isRunningCmd ? 1 : 0
        )
    }
    
    public init(
        store: SessionStore,
        activeTabs: Binding<[TerminalTabItem]>,
        selectedTabId: Binding<UUID?>
    ) {
        self.store = store
        self._activeTabs = activeTabs
        self._selectedTabId = selectedTabId
    }
    
    var currentTab: TerminalTabItem? {
        activeTabs.first(where: { $0.id == selectedTabId }) ?? activeTabs.first
    }

    private var batchConnectionStates: [UUID: SSHConnectionState] {
        var states: [UUID: SSHConnectionState] = [:]
        for tab in activeTabs where !tab.session.isLocal {
            let state = tab.activePane?.connectionState ?? tab.connectionState
            if states[tab.session.id] == nil || state == .connected {
                states[tab.session.id] = state
            }
        }
        return states
    }

    func resolvedSession(for tab: TerminalTabItem) -> Session {
        guard !tab.session.isLocal else { return tab.session }
        return store.sessions.first(where: { $0.id == tab.session.id }) ?? tab.session
    }


    public var body: some View {
        applyWorkspaceSheetsAndOverlays(
            applyWorkspaceNotificationsAndAlerts(
                workspaceBaseView
            )
        )
    }

    private var workspaceBaseView: some View {
        VStack(spacing: 0) {

            if !activeTabs.isEmpty {
                HStack(spacing: 8) {
                    ScrollViewReader { tabProxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                ForEach(activeTabs) { tab in
                                    TabButton(
                                        tab: tab,
                                        isSelected: tab.id == currentTab?.id,
                                        onSelect: { selectedTabId = tab.id },
                                        onClose: { closeTab(tab) },
                                        onDuplicate: { duplicateTab(tab) },
                                        onRename: {
                                            tabToRename = tab
                                            tabRenameText = tab.customTitle ?? tab.session.name
                                            isShowingTabRenameAlert = true
                                        },
                                        onReconnect: {
                                            tab.reconnectAll()
                                        },
                                        onSplitVertical: { tab.split(mode: .vertical) },
                                        onSplitHorizontal: { tab.split(mode: .horizontal) },
                                        canCloseLeft: Self.hasTabsToTheLeft(of: tab.id, in: activeTabs),
                                        canCloseRight: Self.hasTabsToTheRight(of: tab.id, in: activeTabs),
                                        canCloseOthers: activeTabs.count > 1,
                                        onCloseLeft: { closeTabsToTheLeft(tab) },
                                        onCloseOthers: { closeOtherTabs(tab) },
                                        onCloseRight: { closeTabsToTheRight(tab) },
                                        onCloseAll: { closeAllTabs() },
                                        isDropTarget: dropTargetTabID == tab.id && draggedTabID != tab.id
                                    )
                                    .id(tab.id)
                                    .draggable(tab.id.uuidString) {
                                        Text(tab.displayTitle)
                                            .font(.system(size: 12, weight: .semibold))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: 7))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 7)
                                                    .stroke(ApexStyle.accent.opacity(0.6), lineWidth: 1)
                                            )
                                            .onAppear {
                                                draggedTabID = tab.id
                                            }
                                            .onDisappear {
                                                if draggedTabID == tab.id {
                                                    draggedTabID = nil
                                                    dropTargetTabID = nil
                                                }
                                            }
                                    }
                                    .dropDestination(for: String.self) { items, _ in
                                        defer {
                                            draggedTabID = nil
                                            dropTargetTabID = nil
                                        }
                                        guard let rawID = items.first,
                                              let sourceID = UUID(uuidString: rawID),
                                              sourceID != tab.id else {
                                            return false
                                        }
                                        withAnimation(ApexStyle.springSnappy) {
                                            _ = Self.moveTab(fromID: sourceID, toID: tab.id, in: &activeTabs)
                                        }
                                        return true
                                    } isTargeted: { targeted in
                                        if targeted {
                                            dropTargetTabID = tab.id
                                        } else if dropTargetTabID == tab.id {
                                            dropTargetTabID = nil
                                        }
                                    }
                                }
                                
                                // + Button to duplicate current session or open new tab
                                ApexIconButton(
                                    icon: "plus",
                                    label: "复制当前会话 / 新建标签页 (⌘T)",
                                    size: 26,
                                    iconSize: 11
                                ) {
                                    if let cur = currentTab {
                                        duplicateTab(cur)
                                    } else if let first = store.sessions.first {
                                        let client = SSHClientFactory.makeClient(for: first)
                                        let newTab = TerminalTabItem(session: first, sshClient: client)
                                        activeTabs.append(newTab)
                                        selectedTabId = newTab.id
                                        newTab.connect()
                                    } else {
                                        openLocalTerminal()
                                    }
                                }
                                
                                // Dedicated Local Terminal button
                                ApexIconButton(
                                    icon: "laptopcomputer",
                                    label: "新建本地终端 (⇧⌘T)",
                                    size: 26,
                                    iconSize: 11
                                ) {
                                    openLocalTerminal()
                                }
                            }
                            .padding(.horizontal, ApexStyle.s4)
                            .padding(.vertical, 4)
                        }
                        .onChange(of: currentTab?.id) { _, newId in
                            guard let newId else { return }
                            withAnimation(ApexStyle.springSnappy) {
                                tabProxy.scrollTo(newId, anchor: .center)
                            }
                        }
                    }

                    if let tab = currentTab,
                       let rawNotes = resolvedSession(for: tab).notes?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !rawNotes.isEmpty {
                        SessionNotesPopoverButton(
                            sessionName: resolvedSession(for: tab).name,
                            notes: rawNotes,
                            compact: false
                        )
                        .padding(.trailing, activeTabs.count > 1 ? 0 : ApexStyle.s4)
                    }

                    if activeTabs.count > 1 {
                        broadcastBarTogglePill
                            .padding(.trailing, ApexStyle.s4)
                    }
                }
                .frame(height: 38)
                .background(ApexStyle.subtleSurface.opacity(0.55))
                .overlay(alignment: .bottom) { Divider() }

                if activeTabs.count > 1 && isBroadcastBarVisible {
                    let targetItems = broadcastTargetItems
                    let selectedIDs = BroadcastBar.selectedTargetIDs(from: targetItems)
                    let broadcastTargetCount = Self.broadcastTargetCount(in: activeTabs, selectedTabIDs: selectedIDs)
                    let broadcastRemoteCount = Self.broadcastRemoteTargetCount(in: activeTabs, selectedTabIDs: selectedIDs)
                    BroadcastBar(
                        isBroadcastActive: $isBroadcastActive,
                        targetCount: broadcastTargetCount,
                        remoteTargetCount: broadcastRemoteCount,
                        targetTabs: targetItems,
                        onToggleTargetTab: { tabID in
                            if includedBroadcastTabIDs.contains(tabID) {
                                includedBroadcastTabIDs.remove(tabID)
                            } else {
                                includedBroadcastTabIDs.insert(tabID)
                            }
                            if isBroadcastActive && selectedBroadcastTabIDs.isEmpty {
                                isBroadcastActive = false
                            }
                        },
                        onSelectAllTargets: {
                            includedBroadcastTabIDs = Set(broadcastTargetItems.map(\.tabID))
                        },
                        onDeselectAllTargets: {
                            includedBroadcastTabIDs.removeAll()
                            isBroadcastActive = false
                        },
                        onDismiss: {
                            dismissBroadcastBar()
                        },
                        onBroadcastSubmit: { cmd in
                            guard !selectedBroadcastTabIDs.isEmpty,
                                  let data = cmd.data(using: .utf8),
                                  let activeTab = currentTab,
                                  let activePane = activeTab.activePane ?? activeTab.panes.first else {
                                return
                            }
                            Self.dispatchInputPayload(
                                data,
                                activePane: activePane,
                                activeTab: activeTab,
                                allTabs: activeTabs,
                                isBroadcastActive: true,
                                selectedBroadcastTabIDs: selectedBroadcastTabIDs
                            )
                        }
                    )
                }
            }
            
            // Hidden buttons for split and reconnect keyboard shortcuts
            Group {
                ForEach(1...9, id: \.self) { number in
                    Button("") {
                        guard activeTabs.indices.contains(number - 1) else { return }
                        selectedTabId = activeTabs[number - 1].id
                    }
                    .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
                }
                Button("") { currentTab?.split(mode: .vertical) }
                    .keyboardShortcut("d", modifiers: .command)
                Button("") { currentTab?.split(mode: .horizontal) }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                Button("") { openLocalTerminal() }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                Button("") {
                    if let cur = currentTab, let active = cur.activePane {
                        cur.reconnect(pane: active)
                    }
                }
                .keyboardShortcut("r", modifiers: .command)
                Button("") { selectNextTab() }
                    .keyboardShortcut("]", modifiers: [.command, .shift])
                Button("") { selectPreviousTab() }
                    .keyboardShortcut("[", modifiers: [.command, .shift])
                Button("") { moveActiveTab(by: -1) }
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .control])
                Button("") { moveActiveTab(by: 1) }
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .control])
                Button("") { currentTab?.toggleMaximizeActivePane() }
                    .keyboardShortcut(.return, modifiers: [.command, .shift])
                Button("") { currentTab?.focusNextPane() }
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                Button("") { currentTab?.focusPreviousPane() }
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                Button("") { currentTab?.focusNextPane() }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                Button("") { currentTab?.focusPreviousPane() }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Button("") { isCommandPalettePresented.toggle() }
                    .keyboardShortcut("p", modifiers: .command)
                Button("") { isQuickCommandBarVisible.toggle() }
                    .keyboardShortcut("b", modifiers: [.command, .shift])
                Button("") {
                    guard currentTab != nil else { return }
                    isSFTPVisible.toggle()
                }
                    .keyboardShortcut("s", modifiers: [.command, .option])
                    .disabled(currentTab == nil)
                Button("") { isTunnelModalPresented.toggle() }
                    .keyboardShortcut("t", modifiers: [.command, .option])
                Button("") {
                    batchOperationsRequest = BatchOperationsRequest(sessionIDs: [], folderName: nil)
                }
                    .keyboardShortcut("b", modifiers: [.command, .option])
                Button("") {
                    guard currentTab != nil else { return }
                    isProcessInspectorPresented.toggle()
                }
                    .keyboardShortcut("k", modifiers: [.command, .option])
                    .disabled(currentTab == nil)
                Button("") { copyLastCommandOutput() }
                    .keyboardShortcut("c", modifiers: [.command, .option])
                Button("") { exportActiveTerminalTranscript() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(currentTab == nil)
            }
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
            
            // Workspace Split: Terminal on Top, SFTP on Bottom (electerm layout), optional right-docked Metrics panel
            if let tab = currentTab {
                if Self.isUnsavedQuickConnectSession(tab.session, savedSessions: store.sessions),
                   !dismissedQuickConnectBannerTabIDs.contains(tab.id) {
                    quickConnectSaveBanner(for: tab)
                }

                WorkspaceMainAreaWithMetricsDock(
                    store: store,
                    tab: tab,
                    activeTabs: activeTabs,
                    isBroadcastActive: isBroadcastActive,
                    selectedBroadcastTabIDs: selectedBroadcastTabIDs,
                    onRequestClosePane: { paneID in
                        requestClosePane(in: tab, paneID: paneID)
                    },
                    isSFTPVisible: $isSFTPVisible,
                    splitRatio: splitRatioBinding,
                    splitDragStartRatio: $splitDragStartRatio,
                    metricsPresentation: metricsDetail,
                    metricsDockWidth: metricsDockWidthBinding,
                    metricsDockDragStartWidth: $metricsDockDragStartWidth,
                    transferPresentation: transferDrawer,
                    isTabActive: tab.id == selectedTabId
                )
                
                if isQuickCommandBarVisible {
                    QuickCommandBarView(
                        store: store,
                        isVisible: $isQuickCommandBarVisible,
                        sessionContext: QuickCommandBarView.context(for: resolvedSession(for: tab)),
                        onExecuteCommand: { cmd in
                            sendRawCommandPayload(cmd, tab: tab)
                        }
                    )
                }
            } else {
                GeometryReader { emptyGeo in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 16) {
                            Spacer(minLength: ApexStyle.s4)
                            VStack(spacing: 16) {
                                Image(systemName: "terminal.fill")
                                    .font(.system(size: 44))
                                    .foregroundColor(ApexStyle.accent)
                                    .frame(width: 84, height: 84)
                                    .background(ApexStyle.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 22))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 22)
                                            .stroke(ApexStyle.accent.opacity(0.25), lineWidth: 1)
                                    )
                                    .shadow(color: ApexStyle.accent.opacity(0.18), radius: 12, x: 0, y: 4)
                                
                                VStack(spacing: 6) {
                                    Text("从会话开始")
                                        .font(.system(size: 18, weight: .semibold))
                                        .foregroundColor(ApexStyle.primary)
                                        .multilineTextAlignment(.center)
                                    Text("在左侧选择主机连接，或者直接新建本地终端")
                                        .font(.system(size: 13))
                                        .foregroundColor(ApexStyle.secondary)
                                        .multilineTextAlignment(.center)
                                }
                                
                                ApexActionButton(
                                    L10n.openLocalTerminal,
                                    icon: "laptopcomputer",
                                    tint: ApexStyle.accent,
                                    size: .regular,
                                    isProminent: true
                                ) {
                                    openLocalTerminal()
                                }
                                .padding(.top, 4)
                            }
                            .padding(.horizontal, emptyGeo.size.width < 380 ? ApexStyle.s4 : 36)
                            .padding(.vertical, 28)
                            .apexGlassCard(cornerRadius: 20, material: .ultraThinMaterial, borderColor: ApexStyle.border.opacity(0.7), shadowRadius: 14)
                            
                            HStack(spacing: 16) {
                                HStack(spacing: 5) {
                                    Text("⌘P").apexKeycap()
                                    Text("命令面板").font(.system(size: 11)).foregroundColor(ApexStyle.secondary).lineLimit(1)
                                }
                                HStack(spacing: 5) {
                                    Text("⌘⌥T").apexKeycap()
                                    Text("端口转发").font(.system(size: 11)).foregroundColor(ApexStyle.secondary).lineLimit(1)
                                }
                            }
                            .padding(.top, 6)
                            
                            Spacer(minLength: ApexStyle.s4)
                        }
                        .padding(.horizontal, ApexStyle.s4)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: emptyGeo.size.height)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            
            Divider()
            
            // Bottom Status Bar
            if let tab = currentTab {
                WorkspaceBottomStatusBar(
                    store: store,
                    tab: tab,
                    showsDirectoryControls: !isSFTPVisible,
                    transferPresentation: transferDrawer,
                    onOpenTunnelModal: { isTunnelModalPresented = true }
                )
            } else {
                HStack(spacing: 10) {
                    Text(L10n.readyStatus)
                        .font(.system(size: 11))
                        .foregroundColor(ApexStyle.secondary)
                        .lineLimit(1)
                    StatusBarTunnelCapsule(
                        store: store,
                        activeSessionID: nil,
                        isCompact: false,
                        onOpenFullManager: { isTunnelModalPresented = true }
                    )
                    Spacer()
                }
                .padding(.horizontal, ApexStyle.s4)
                .frame(height: 34)
                .background(ApexStyle.surface)
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
            if abs(newSize.width - workspaceContentSize.width) > 4 || abs(newSize.height - workspaceContentSize.height) > 4 {
                workspaceContentSize = newSize
            }
        }
        .navigationTitle(currentTab.map { tab in
            tab.customTitle ?? resolvedSession(for: tab).name
        } ?? L10n.appName)
        .navigationSubtitle(currentTab.map { tab in
            let s = resolvedSession(for: tab)
            return s.isLocal ? "本机 Shell (\(s.username))" : "\(s.username)@\(s.host)"
        } ?? "SSH 与文件工作台")
        .toolbarTitleMenu {
            if let tab = currentTab {
                WorkspaceCloseSessionMenuItems(
                    canCloseLeft: Self.hasTabsToTheLeft(of: tab.id, in: activeTabs),
                    canCloseRight: Self.hasTabsToTheRight(of: tab.id, in: activeTabs),
                    canCloseOthers: activeTabs.count > 1,
                    onCloseCurrent: { closeTab(tab) },
                    onCloseLeft: { closeTabsToTheLeft(tab) },
                    onCloseRight: { closeTabsToTheRight(tab) },
                    onCloseOthers: { closeOtherTabs(tab) },
                    onCloseAll: { closeAllTabs() }
                )
            }
        }
        .background(WindowReferenceView(reference: windowReference).frame(width: 0, height: 0))
        .onAppear {
            Self.syncActiveTabs(activeTabs, with: store.sessions)
            DesktopNotificationManager.shared.trackedActiveTabID = currentTab?.id
            syncConnectedSessionsState()
            consumePendingMenuBarRequestsIfUnlocked()
        }
        .onDisappear {
            let merged = WorkspaceConnectedSessionsRegistry.shared.remove(windowID: workspaceInstanceID)
            NotificationCenter.default.post(
                name: SidebarView.connectedSessionsChangedNotification,
                object: nil,
                userInfo: ["sessionIDs": merged]
            )
        }
        .onChange(of: activeTabs.map { "\($0.id.uuidString):\($0.panes.contains(where: { $0.connectionState == .connected }) ? 1 : 0)" }) { _, _ in
            syncConnectedSessionsState()
        }
        .onReceive(NotificationCenter.default.publisher(for: TerminalTabItem.connectionStateDidChangeNotification)) { _ in
            syncConnectedSessionsState()
        }
        .toolbar { workspaceToolbar }
        .overlay(alignment: .topTrailing) {
            if let tab = currentTab {
                WorkspaceMetricsDetailHost(
                    presentation: metricsDetail,
                    tab: tab,
                    containerSize: workspaceContentSize
                )
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if currentTab != nil && !isSFTPVisible {
                WorkspaceTransferOverlayHost(
                    presentation: transferDrawer,
                    containerSize: workspaceContentSize
                )
            }
        }
        .onChange(of: selectedTabId) { _, _ in
            metricsDetail.handleTabChanged()
            DesktopNotificationManager.shared.trackedActiveTabID = currentTab?.id
        }
        .onChange(of: activeTabs.map(\.id)) { _, ids in
            DesktopNotificationManager.shared.trackedActiveTabID = currentTab?.id
            let validIDs = Set(ids)
            includedBroadcastTabIDs = includedBroadcastTabIDs.intersection(validIDs)
            if isBroadcastActive && selectedBroadcastTabIDs.isEmpty {
                isBroadcastActive = false
            }
        }
        .onChange(of: activeTabs.count) { _, count in
            if count < 2 {
                isBroadcastActive = false
                isBroadcastBarVisible = false
                includedBroadcastTabIDs.removeAll()
            }
            if count == 0 { isProcessInspectorPresented = false }
        }
    }

    @ViewBuilder
    private func applyWorkspaceNotificationsAndAlerts<Content: View>(_ content: Content) -> some View {
        content
            .alert("重命名标签页", isPresented: $isShowingTabRenameAlert) {
            TextField("标签页名称", text: $tabRenameText)
            Button("确定") {
                if let tab = tabToRename {
                    let trimmed = tabRenameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    tab.customTitle = (trimmed.isEmpty || trimmed == tab.session.name) ? nil : trimmed
                }
                tabToRename = nil
            }
            Button("恢复默认名称", role: .destructive) {
                tabToRename?.customTitle = nil
                tabToRename = nil
            }
            Button("取消", role: .cancel) {
                tabToRename = nil
            }
        } message: {
            Text("自定义该标签页的显示名称，输入留空或恢复默认将恢复为服务器名称。")
        }
        .onReceive(NotificationCenter.default.publisher(for: AppLockManager.appDidLockNotification)) { _ in
            dismissModalsOnLock()
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.requestCloseCurrentTabNotification)) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow else { return }
            closeCurrentTabOrPane()
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.requestCloseAllTabsNotification)) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow else { return }
            closeAllTabs()
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.requestCloseTabsToTheLeftNotification)) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow, let current = currentTab else { return }
            closeTabsToTheLeft(current)
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.requestCloseTabsToTheRightNotification)) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow, let current = currentTab else { return }
            closeTabsToTheRight(current)
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.requestCloseOtherTabsNotification)) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow, let current = currentTab else { return }
            closeOtherTabs(current)
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.moveActiveTabLeftNotification)) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow else { return }
            moveActiveTab(by: -1)
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.moveActiveTabRightNotification)) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow else { return }
            moveActiveTab(by: 1)
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.exportTranscriptNotification)) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow else { return }
            exportActiveTerminalTranscript()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("ApexTermOpenNewSessionModal"))) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow else { return }
            isNewSessionSheetPresented = true
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("ApexTermOpenSSHConfigImport"))) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow else { return }
            isSSHConfigImportPresented = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("TriggerCommandPalette"))) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow else { return }
            isCommandPalettePresented = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("TriggerSSHTunnels"))) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow else { return }
            isTunnelModalPresented = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("TriggerQuickCommandBar"))) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow else { return }
            isQuickCommandBarVisible.toggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.toggleSFTPNotification)) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow, currentTab != nil else { return }
            isSFTPVisible.toggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.toggleBroadcastBarNotification)) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow else { return }
            toggleBroadcastBarVisibility()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("TriggerProcessInspector"))) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow, currentTab != nil else { return }
            isProcessInspectorPresented = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("TriggerCopyLastCommandOutput"))) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow else { return }
            copyLastCommandOutput()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ShowStatusToast"))) { notif in
            guard windowReference.isKeyWindow else { return }
            if let msg = notif.object as? String {
                showHUDToast(msg)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: TerminalPaneItem.zmodemToastNotification)) { notif in
            if let paneID = notif.userInfo?["paneId"] as? UUID {
                guard activeTabs.contains(where: { $0.panes.contains(where: { $0.id == paneID }) }) else { return }
            } else {
                guard windowReference.isKeyWindow else { return }
            }
            if let message = notif.userInfo?["message"] as? String {
                let isWarning = (notif.userInfo?["isWarning"] as? Bool) ?? false
                showHUDToast(message, isWarning: isWarning)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.executeSnippetNotification)) { notif in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow else { return }
            if let snippet = notif.object as? Snippet {
                executeSnippet(snippet)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: DesktopNotificationManager.focusTabNotification)) { notif in
            handleFocusTabNotification(notif)
        }
        .onReceive(NotificationCenter.default.publisher(for: CommandPaletteItem.openBatchOperationsNotification)) { notif in
            guard windowReference.isKeyWindow else { return }
            handleOpenBatchOperationsNotification(notif)
        }
        .onReceive(NotificationCenter.default.publisher(for: NativeTerminalView.openDetectedFilePathNotification)) { notif in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow else { return }
            handleOpenDetectedFilePathNotification(notif)
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("ApexTermOpenTriggerManager"))) { _ in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow else { return }
            isTriggerManagerPresented = true
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.openConnectionDoctorNotification)) { notif in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow else { return }
            if let target = notif.object as? Session, !target.isLocal {
                connectionDoctorSession = store.sessions.first(where: { $0.id == target.id }) ?? target
            } else if let tab = currentTab, !tab.session.isLocal {
                connectionDoctorSession = resolvedSession(for: tab)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: IncomingURLRouter.rejectedURLNotification)) { notif in
            guard !AppLockManager.shared.isLocked, windowReference.isKeyWindow else { return }
            let reason = (notif.userInfo?["reason"] as? String) ?? (notif.object as? String) ?? "无效的 URL 请求"
            showHUDToast("URL 连接被安全拦截：\(reason)", isWarning: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: .aetherTermMenuBarConnectSession)) { notif in
            handleMenuBarConnectSessionNotification(notif)
        }
        .onReceive(NotificationCenter.default.publisher(for: .aetherTermMenuBarNewLocalTerminal)) { notif in
            handleMenuBarNewLocalTerminalNotification(notif)
        }
        .alert("保存当前工作区快照", isPresented: $isShowingSaveSnapshotAlert) {
            TextField("快照名称", text: $snapshotNameText)
            Button("保存") {
                saveCurrentWorkspaceSnapshot(named: snapshotNameText)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将保存当前打开的标签页、分屏布局、自定义标题与 SFTP 目录路径（不包含任何密码或私钥凭据）。")
        }
    }

    @ViewBuilder
    private func applyWorkspaceSheetsAndOverlays<Content: View>(_ content: Content) -> some View {
        content
        .environment(\.openConnectionDoctorAction, { target in
            guard !AppLockManager.shared.isLocked, !target.isLocal else { return }
            connectionDoctorSession = store.sessions.first(where: { $0.id == target.id }) ?? target
        })
        .sheet(item: $connectionDoctorSession) { doctorTarget in
            ConnectionDoctorSheet(
                session: doctorTarget,
                availableSessions: store.sessions
            )
            .id(doctorTarget.id)
            .apexTheme()
        }
        .sheet(item: $pendingSnippetForVariables) { snippet in
            VariableInputSheet(
                snippet: snippet,
                variableValues: $pendingSnippetVariables,
                onConfirm: { resolved in
                    sendSnippetCommand(resolved, autoExecute: true)
                    pendingSnippetForVariables = nil
                },
                onInsertCommand: { resolved in
                    sendSnippetCommand(resolved, autoExecute: false)
                    pendingSnippetForVariables = nil
                },
                onCancel: {
                    pendingSnippetForVariables = nil
                }
            )
            .apexTheme()
        }
        .sheet(isPresented: $isNewSessionSheetPresented) {
            SessionEditModal(session: nil) { newSession in
                store.addSession(newSession)
            }
            .apexTheme()
        }
        .sheet(isPresented: $isSSHConfigImportPresented) {
            SSHConfigImportSheet(store: store)
                .apexTheme()
        }
        .confirmationDialog(
            pendingCloseRequest?.title ?? "确认关闭？",
            isPresented: Binding(
                get: { pendingCloseRequest != nil },
                set: { if !$0 { pendingCloseRequest = nil } }
            )
        ) {
            Button("确认关闭", role: .destructive) {
                if let req = pendingCloseRequest {
                    pendingCloseRequest = nil
                    executePendingClose(req)
                }
            }
            Button("取消", role: .cancel) {
                pendingCloseRequest = nil
            }
        } message: {
            Text(pendingCloseRequest?.summary.confirmationMessage ?? "")
        }
        .confirmationDialog(
            BroadcastBar.hasProdTarget(in: broadcastTargetItems)
                ? "⚠️ 警告：广播目标包含 [PROD] 生产环境主机"
                : "开启多终端命令广播模式？",
            isPresented: $isConfirmingBroadcastEnable
        ) {
            let selectedIDs = selectedBroadcastTabIDs
            let remoteCount = Self.broadcastRemoteTargetCount(in: activeTabs, selectedTabIDs: selectedIDs)
            let hasProd = BroadcastBar.hasProdTarget(in: broadcastTargetItems)
            Button(
                hasProd
                    ? "我已确认风险，开启广播（含 PROD 生产主机）"
                    : "确认开启广播（影响 \(remoteCount) 台远程主机）",
                role: .destructive
            ) {
                isBroadcastBarVisible = true
                isBroadcastActive = true
            }
            Button("取消", role: .cancel) {}
        } message: {
            let selectedIDs = selectedBroadcastTabIDs
            let totalCount = Self.broadcastTargetCount(in: activeTabs, selectedTabIDs: selectedIDs)
            let remoteCount = Self.broadcastRemoteTargetCount(in: activeTabs, selectedTabIDs: selectedIDs)
            if BroadcastBar.hasProdTarget(in: broadcastTargetItems) {
                let prodNames = broadcastTargetItems.filter { $0.isSelected && $0.environmentTier == .prod }.map(\.title).joined(separator: "、")
                Text("当前已选广播目标包含生产环境 [PROD] 主机（\(prodNames)），共 \(totalCount) 个目标会话。开启后输入与快捷命令将同步发送至生产主机，请确认操作安全。")
            } else {
                Text("开启后，您在终端中的按键输入以及通过快捷命令/命令面板执行的操作，将同时发送到全部 \(totalCount) 个已选终端（含 \(remoteCount) 台远程主机）。请确认操作安全。")
            }
        }
        .sheet(isPresented: $isTunnelModalPresented) {
            SSHTunnelModalView(store: store).apexTheme()
        }
        .sheet(isPresented: $isTriggerManagerPresented) {
            TriggerManagerSheet(store: store, settings: themeSettings).apexTheme()
        }
        .sheet(item: $batchOperationsRequest) { req in
            BatchOperationsSheet(
                availableSessions: store.sessions,
                initialSelectedIDs: req.sessionIDs,
                initialFolder: req.folderName,
                activeConnectionStates: batchConnectionStates
            )
            .id(req.id)
            .apexTheme()
        }
        .sheet(isPresented: $isProcessInspectorPresented) {
            if let tab = currentTab {
                ProcessInspectorView(
                    session: tab.session,
                    sshClient: tab.activePane?.sshClient ?? tab.sshClient,
                    isPresented: $isProcessInspectorPresented,
                    onOpenContainerShell: { hostSession, execCommand in
                        openExecShellTab(from: hostSession, execCommand: execCommand, titleSuffix: "容器终端")
                    },
                    onOpenPodShell: { hostSession, execCommand in
                        openExecShellTab(from: hostSession, execCommand: execCommand, titleSuffix: L10n.k8sPodShellTabSuffix)
                    }
                )
                .apexTheme()
            } else {
                Color.clear
                    .frame(width: 1, height: 1)
                    .onAppear { isProcessInspectorPresented = false }
            }
        }
        .overlay {
            if isCommandPalettePresented {
                ZStack {
                    Color.black.opacity(0.35)
                        .ignoresSafeArea()
                        .onTapGesture {
                            isCommandPalettePresented = false
                        }
                    
                    let activePane = currentTab?.activePane ?? currentTab?.panes.first
                    let activeHistory = Array(
                        activePane?.ringBuffer.shellIntegration.allRecords().reversed() ?? []
                    )
                    let activeHostLabel: String = {
                        guard let tab = currentTab else { return "本地终端" }
                        let s = resolvedSession(for: tab)
                        return s.isLocal ? "本机 Shell (\(s.username))" : "\(s.username)@\(s.host):\(s.port)"
                    }()
                    CommandPaletteModalView(
                        store: store,
                        isPresented: $isCommandPalettePresented,
                        commandHistory: activeHistory,
                        paneScopeID: activePane?.id,
                        hostLabel: activeHostLabel,
                        outputPreviewProvider: { rec in
                            activePane?.ringBuffer.extractOSC133CommandOutput(for: rec)
                        },
                        onSelectAction: { action in
                            handleCommandPaletteAction(action)
                        },
                        onCommandHistoryAction: { historyAction in
                            handleCommandPaletteHistoryAction(historyAction)
                        },
                        onCopyMarkdownReport: { rec in
                            let rawOutput = activePane?.ringBuffer.extractOSC133CommandOutput(for: rec)
                            let report = CommandBlockInspectorModel.formatMarkdownReport(
                                for: rec,
                                hostLabel: activeHostLabel,
                                output: rawOutput,
                                redactSecrets: themeSettings.redactSecrets
                            )
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(report, forType: .string)
                            showHUDToast("已复制排障 Markdown 报告")
                        }
                    )
                    .padding(.top, workspaceContentSize.height > 0 && workspaceContentSize.height < 420 ? 12 : 36)
                    .padding(.bottom, 12)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
            
            if let toast = hudToastMessage {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        Image(systemName: hudToastIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(hudToastIsWarning ? ApexStyle.warning : ApexStyle.success)
                        Text(toast)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(ApexStyle.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, ApexStyle.s4)
                    .padding(.vertical, 9)
                    .apexGlassCard(
                        cornerRadius: 18,
                        material: .regularMaterial,
                        borderColor: (hudToastIsWarning ? ApexStyle.warning : ApexStyle.border).opacity(0.6),
                        shadowRadius: 10
                    )
                    .padding(.horizontal, ApexStyle.s4)
                    .padding(.bottom, 36)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                .allowsHitTesting(false)
            }
        }
    }
    
    @ViewBuilder
    private func quickConnectSaveBanner(for tab: TerminalTabItem) -> some View {
        HStack(spacing: ApexStyle.s2) {
            Image(systemName: "bolt.horizontal.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(ApexStyle.accent)
                .accessibilityHidden(true)

            Text("临时直连会话（\(tab.session.username)@\(tab.session.host):\(tab.session.port)）· 尚未保存至会话库")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(ApexStyle.primary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 4)

            ApexActionButton(
                "保存为会话",
                icon: "square.and.arrow.down",
                tint: ApexStyle.accent,
                size: .small,
                isProminent: true
            ) {
                let saved = Self.saveTemporarySession(tab.session, to: store)
                tab.applySessionUpdate(saved)
                showHUDToast("已保存会话「\(saved.name)」")
            }
            .fixedSize()

            ApexIconButton(icon: "xmark", label: "关闭保存提示", size: 20, iconSize: 9) {
                dismissedQuickConnectBannerTabIDs.insert(tab.id)
            }
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, 6)
        .background(ApexStyle.accent.opacity(0.08))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    @ToolbarContentBuilder
    private var workspaceToolbar: some ToolbarContent {
        if let tab = currentTab {
            ToolbarItemGroup(placement: .primaryAction) {
                Button(action: { duplicateTab(tab) }) {
                    Label("复制会话", systemImage: "plus.square.on.square")
                }
                .help("复制此会话到新标签页 (⌘T)")
                WorkspaceSplitToolbarMenu(tab: tab)

                WorkspaceCloseSessionToolbarMenu(
                    canCloseLeft: Self.hasTabsToTheLeft(of: tab.id, in: activeTabs),
                    canCloseRight: Self.hasTabsToTheRight(of: tab.id, in: activeTabs),
                    canCloseOthers: activeTabs.count > 1,
                    onCloseCurrent: { closeTab(tab) },
                    onCloseLeft: { closeTabsToTheLeft(tab) },
                    onCloseRight: { closeTabsToTheRight(tab) },
                    onCloseOthers: { closeOtherTabs(tab) },
                    onCloseAll: { closeAllTabs() }
                )
                
                Button(action: { isTunnelModalPresented = true }) {
                    Label("端口转发", systemImage: "arrow.triangle.swap")
                }
                .help("SSH 端口转发与隧道管理 (⌘⌥T)")
                
                Button(action: { isCommandPalettePresented = true }) {
                    Label("命令面板", systemImage: "command")
                }
                .help("全局快速搜索与命令面板 (⌘P)")
                
                Button(action: { isProcessInspectorPresented = true }) {
                    Label("进程监视", systemImage: "list.bullet.rectangle.portrait")
                }
                .help("Linux/macOS 远程进程与服务监视控制中心 (⌘⌥K)")
            }
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .primaryAction) {
                    WorkspaceMetricsToolbarHost(tab: tab, presentation: metricsDetail)
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .primaryAction) {
                    WorkspaceMetricsToolbarHost(tab: tab, presentation: metricsDetail)
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Toggle(isOn: $isQuickCommandBarVisible) {
                    Label("快捷命令", systemImage: isQuickCommandBarVisible ? "bolt.fill" : "bolt")
                }
                .toggleStyle(.button)
                .help(isQuickCommandBarVisible ? "隐藏底部快捷命令栏 (⌘⇧B)" : "显示底部快捷命令栏 (⌘⇧B)")

                Toggle(isOn: $isSFTPVisible) {
                    Label("文件面板", systemImage: isSFTPVisible ? "folder.fill" : "folder")
                }
                .toggleStyle(.button)
                .help(isSFTPVisible ? "隐藏文件面板 (⌘⌥S)" : "显示文件面板 (⌘⌥S)")
            }
        }
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .primaryAction) {
                WorkspaceSyncStatusToolbarHost()
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .primaryAction) {
                WorkspaceSyncStatusToolbarHost()
            }
        }
    }

    private var isPrimaryOrKeyWorkspaceWindow: Bool {
        if windowReference.isKeyWindow {
            return true
        }
        guard let win = windowReference.window else {
            return false
        }
        if win === NSApp.mainWindow || win.frameAutosaveName == "ApexTerm.MainWorkspace" {
            return true
        }
        let visibleWorkspaceWindows = NSApp.windows.filter {
            $0.isVisible && ($0.frameAutosaveName == "ApexTerm.MainWorkspace"
                || $0.identifier?.rawValue.hasPrefix("main-") == true)
        }
        return visibleWorkspaceWindows.first === win
    }

    private func consumePendingMenuBarRequestsIfUnlocked() {
        guard !AppLockManager.shared.isLocked else { return }
        for request in MenuBarQuickConnectDispatcher.shared.consumeAllPendingRequests() {
            switch request {
            case .connectSession(let session):
                let target = store.sessions.first(where: { $0.id == session.id }) ?? session
                connectToSession(target)
            case .newLocalTerminal:
                openLocalTerminal()
            }
        }
    }

    private func handleMenuBarConnectSessionNotification(_ notif: Notification) {
        guard !AppLockManager.shared.isLocked, isPrimaryOrKeyWorkspaceWindow else { return }
        if let requestID = notif.userInfo?[MenuBarQuickConnectDispatcher.requestIDUserInfoKey] as? UUID {
            guard case .connectSession(let queuedSession) = MenuBarQuickConnectDispatcher.shared.consumeRequest(id: requestID) else {
                return
            }
            let target = store.sessions.first(where: { $0.id == queuedSession.id }) ?? queuedSession
            connectToSession(target)
            return
        }
        if let session = notif.object as? Session {
            let target = store.sessions.first(where: { $0.id == session.id }) ?? session
            connectToSession(target)
        }
    }

    private func handleMenuBarNewLocalTerminalNotification(_ notif: Notification) {
        guard !AppLockManager.shared.isLocked, isPrimaryOrKeyWorkspaceWindow else { return }
        if let requestID = notif.userInfo?[MenuBarQuickConnectDispatcher.requestIDUserInfoKey] as? UUID {
            guard MenuBarQuickConnectDispatcher.shared.consumeRequest(id: requestID) == .newLocalTerminal else {
                return
            }
            openLocalTerminal()
            return
        }
        openLocalTerminal()
    }

    private func dismissModalsOnLock() {
        isCommandPalettePresented = false
        isTunnelModalPresented = false
        isTriggerManagerPresented = false
        batchOperationsRequest = nil
        isProcessInspectorPresented = false
        isNewSessionSheetPresented = false
        isSSHConfigImportPresented = false
        connectionDoctorSession = nil
        pendingSnippetForVariables = nil
        pendingCloseRequest = nil
        isConfirmingBroadcastEnable = false
        isShowingTabRenameAlert = false
        isShowingSaveSnapshotAlert = false
    }


    
    private func handleCommandPaletteAction(_ action: CommandPaletteAction) {
        switch action {
        case .connectSession(let id):
            if let session = store.sessions.first(where: { $0.id == id }) {
                connectToSession(session)
            }
        case .openBookmark(let path):
            if let tab = currentTab {
                tab.currentRemotePath = path
                isSFTPVisible = true
            }
        case .runSnippet(let snippet):
            executeSnippet(snippet)
        case .executeAppAction(let appAction):
            switch appAction {
            case .newLocalTerminal:
                openLocalTerminal()
            case .duplicateSession:
                if let cur = currentTab { duplicateTab(cur) }
            case .newSession:
                isNewSessionSheetPresented = true
            case .importSSHConfig:
                isSSHConfigImportPresented = true
            case .splitVertical:
                currentTab?.split(mode: .vertical)
            case .splitHorizontal:
                currentTab?.split(mode: .horizontal)
            case .toggleMaximize:
                currentTab?.toggleMaximizeActivePane()
            case .reconnectSession:
                if let cur = currentTab, let active = cur.activePane {
                    cur.reconnect(pane: active)
                }
            case .toggleBroadcast:
                requestToggleBroadcast()
            case .openTunnels:
                isTunnelModalPresented = true
            case .openProcessInspector:
                if currentTab != nil {
                    isProcessInspectorPresented = true
                } else {
                    showHUDToast("请先打开或连接一个终端会话", isWarning: true)
                }
            case .copyLastCommandOutput:
                copyLastCommandOutput()
            case .toggleQuickCommandBar:
                isQuickCommandBarVisible.toggle()
            case .toggleSFTP:
                if currentTab != nil {
                    isSFTPVisible.toggle()
                } else {
                    showHUDToast("请先打开或连接一个终端会话", isWarning: true)
                }
            case .openBatchOperations:
                batchOperationsRequest = BatchOperationsRequest(sessionIDs: [], folderName: nil)
            case .manageTriggers:
                isTriggerManagerPresented = true
            case .manageFolders:
                NotificationCenter.default.post(name: SidebarView.openFolderManagerNotification, object: nil)
            case .newFolder:
                NotificationCenter.default.post(name: SidebarView.createNewFolderNotification, object: nil)
            case .quickConnect:
                NotificationCenter.default.post(name: SidebarView.focusQuickConnectNotification, object: nil)
            case .clearScrollback:
                clearActiveTerminalScrollback()
            case .exportTranscript:
                exportActiveTerminalTranscript()
            case .lockApp:
                AppLockManager.shared.lockNow()
            case .openSettings:
                NotificationCenter.default.post(name: NSNotification.Name("OpenSettingsModal"), object: nil)
            case .checkForUpdates:
                Task { await UpdateManager.shared.checkForUpdates(manual: true) }
            case .openAbout:
                NotificationCenter.default.post(name: NSNotification.Name("OpenAboutModal"), object: nil)
            case .openShortcuts:
                NotificationCenter.default.post(name: NSNotification.Name("OpenShortcutsModal"), object: nil)
            case .saveWorkspaceSnapshot:
                guard !activeTabs.isEmpty else {
                    showHUDToast("当前没有打开的标签页可保存为快照", isWarning: true)
                    return
                }
                let fmt = DateFormatter()
                fmt.locale = Locale(identifier: "en_US_POSIX")
                fmt.dateFormat = "MM-dd HH:mm"
                snapshotNameText = "工作区 \(fmt.string(from: Date()))"
                isShowingSaveSnapshotAlert = true
            case .restoreLastWorkspaceSnapshot:
                if let snap = WorkspaceSnapshotStore.shared.loadLastWorkspace() ?? WorkspaceSnapshotStore.shared.snapshots.first {
                    applyWorkspaceSnapshot(snap)
                } else {
                    showHUDToast("暂无可恢复的工作区快照", isWarning: true)
                }
            }
        case .restoreWorkspaceSnapshot(let snapshotID):
            if let snap = WorkspaceSnapshotStore.shared.snapshot(id: snapshotID) {
                applyWorkspaceSnapshot(snap)
            } else {
                showHUDToast("未找到指定工作区快照", isWarning: true)
            }
        }
    }



    @ViewBuilder
    private var broadcastBarTogglePill: some View {
        let selectedCount = selectedBroadcastTabIDs.count
        Button(action: { toggleBroadcastBarVisibility() }) {
            HStack(spacing: 4) {
                Image(systemName: isBroadcastActive ? "exclamationmark.triangle.fill" : "antenna.radiowaves.left.and.right")
                    .font(.system(size: 10.5, weight: .semibold))
                Text(isBroadcastActive ? "广播中 (\(selectedCount))" : L10n.broadcastBarButton)
                    .font(.system(size: 11, weight: isBroadcastActive || isBroadcastBarVisible ? .semibold : .medium))
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .foregroundStyle(
                isBroadcastActive
                    ? ApexStyle.error
                    : (isBroadcastBarVisible ? ApexStyle.accent : ApexStyle.secondary)
            )
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(
                        isBroadcastActive
                            ? ApexStyle.error.opacity(0.14)
                            : (isBroadcastBarVisible ? ApexStyle.accent.opacity(0.14) : ApexStyle.surface.opacity(0.65))
                    )
            )
            .overlay(
                Capsule()
                    .stroke(
                        isBroadcastActive
                            ? ApexStyle.error.opacity(0.45)
                            : (isBroadcastBarVisible ? ApexStyle.accent.opacity(0.45) : ApexStyle.border.opacity(0.6)),
                        lineWidth: 0.75
                    )
            )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(
            isBroadcastActive
                ? "关闭多终端广播并隐藏广播栏"
                : (isBroadcastBarVisible ? "隐藏多终端广播栏" : "打开多终端广播栏（默认关闭，需手动勾选目标后开启）")
        )
        .accessibilityLabel(
            isBroadcastActive
                ? "多终端广播进行中，当前目标 \(selectedCount) 个会话，点击关闭并隐藏广播栏"
                : (isBroadcastBarVisible ? "隐藏多终端命令广播栏" : "显示多终端命令广播栏")
        )
    }

    private func dismissBroadcastBar() {
        isBroadcastActive = false
        isBroadcastBarVisible = false
    }

    private func toggleBroadcastBarVisibility() {
        guard activeTabs.count > 1 else {
            showHUDToast("至少打开 2 个终端标签页才可使用命令广播", isWarning: true)
            return
        }
        if isBroadcastBarVisible {
            dismissBroadcastBar()
        } else {
            isBroadcastBarVisible = true
        }
    }

    private func requestToggleBroadcast() {
        guard activeTabs.count > 1 else {
            showHUDToast("至少打开 2 个终端标签页才可启用命令广播", isWarning: true)
            return
        }
        if isBroadcastActive {
            isBroadcastActive = false
            return
        }
        isBroadcastBarVisible = true
        let targetItems = broadcastTargetItems
        let selectedIDs = BroadcastBar.selectedTargetIDs(from: targetItems)
        let targetCount = Self.broadcastTargetCount(in: activeTabs, selectedTabIDs: selectedIDs)
        guard targetCount > 0 else {
            showHUDToast("已打开广播栏，请先勾选目标标签页后再开启广播", isWarning: false)
            return
        }
        let remoteCount = Self.broadcastRemoteTargetCount(in: activeTabs, selectedTabIDs: selectedIDs)
        let hasProd = BroadcastBar.hasProdTarget(in: targetItems)
        if BroadcastBar.requiresEnableConfirmation(remoteTargetCount: remoteCount, hasProdTarget: hasProd) {
            isConfirmingBroadcastEnable = true
        } else {
            isBroadcastActive = true
        }
    }

    public func executeSnippet(_ snippet: Snippet) {
        guard let tab = currentTab else { return }
        let baseContext = QuickCommandBarView.context(for: resolvedSession(for: tab))
        let unresolved = snippet.unresolvedVariables(context: baseContext)
        if unresolved.isEmpty {
            let resolved = snippet.resolvedCommand(context: baseContext)
            sendSnippetCommand(resolved, autoExecute: snippet.autoExecute)
        } else {
            var initialValues = baseContext
            for v in unresolved {
                initialValues[v] = ""
            }
            pendingSnippetVariables = initialValues
            pendingSnippetForVariables = snippet
        }
    }

    private func sendSnippetCommand(_ command: String, autoExecute: Bool) {
        let payload = autoExecute ? (command + "\n") : command
        guard let tab = currentTab else { return }
        sendRawCommandPayload(payload, tab: tab)
    }

    func sendRawCommandPayload(_ payload: String, tab: TerminalTabItem) {
        guard let pane = tab.activePane ?? tab.panes.first,
              let data = payload.data(using: .utf8) else {
            return
        }
        Self.dispatchInputPayload(
            data,
            activePane: pane,
            activeTab: tab,
            allTabs: activeTabs,
            isBroadcastActive: isBroadcastActive,
            selectedBroadcastTabIDs: selectedBroadcastTabIDs
        )
    }
}

/// The metrics detail card, presented from the window content instead of a toolbar-anchored
/// popover so its lifetime never depends on the toolbar item host. Clicking outside the card or
/// pressing Escape closes it; the Escape interceptor exists only while the floating card is open so
/// terminal programs such as vim keep receiving Escape otherwise.
struct MetricsDetailOverlay: View {
    @ObservedObject var presentation: MetricsDetailPresentation
    @ObservedObject var tab: TerminalTabItem
    @ObservedObject var pane: TerminalPaneItem
    let historyStore: ObservableMetricsHistory
    let monitoringEnabled: Bool
    let containerSize: CGSize
    @State private var measuredContentHeight: CGFloat = 0

    var body: some View {
        if presentation.showsFloatingOverlay {
            let cardWidth: CGFloat = containerSize.width > 0
                ? min(416, max(280, containerSize.width - 24))
                : 416
            let maxCardHeight: CGFloat = containerSize.height > 0
                ? max(180, containerSize.height - 52)
                : 560
            let needsScroll = measuredContentHeight > maxCardHeight + 2
            let detailView = MetricDetailView(
                historyStore: historyStore,
                monitoringEnabled: monitoringEnabled,
                connectionActive: pane.connectionState == .connected,
                connectionConnecting: isConnecting,
                isPinned: false,
                sessionLabel: tab.displayTitle,
                serverHost: tab.session.isLocal ? nil : tab.session.host,
                serverPort: tab.session.port,
                onTogglePin: {
                    withAnimation(ApexStyle.springSnappy) {
                        presentation.togglePin()
                    }
                },
                onDismiss: {
                    withAnimation(ApexStyle.springSnappy) {
                        presentation.dismissFloating()
                    }
                }
            )

            ZStack(alignment: .topTrailing) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { presentation.dismissFloating() }
                    .accessibilityHidden(true)
                Group {
                    if needsScroll {
                        ScrollView(.vertical, showsIndicators: true) {
                            detailView
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(width: cardWidth, alignment: .topLeading)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                                    let quantized = ceil(newHeight)
                                    if abs(quantized - measuredContentHeight) > 2.0 {
                                        measuredContentHeight = quantized
                                    }
                                }
                        }
                        .frame(width: cardWidth, height: maxCardHeight, alignment: .top)
                    } else {
                        detailView
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: cardWidth, alignment: .topLeading)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                                let quantized = ceil(newHeight)
                                if abs(quantized - measuredContentHeight) > 2.0 {
                                    measuredContentHeight = quantized
                                }
                            }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(ApexStyle.border.opacity(0.6), lineWidth: 0.75))
                .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
                .padding(.top, 6)
                .padding(.trailing, 12)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("metrics.detail")
                // The terminal is usually first responder and consumes Escape in keyDown (it
                // forwards ESC to the PTY), so a SwiftUI cancel shortcut never fires. Intercept
                // Escape for this window only while the card is visible.
                EscapeKeyInterceptor { presentation.dismissFloating() }
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
            .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .topTrailing)))
        }
    }

    private var isConnecting: Bool {
        if case .connecting = pane.connectionState { return true }
        return false
    }
}

struct WorkspaceActiveTabSplitView: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @ObservedObject var store: SessionStore
    @ObservedObject var tab: TerminalTabItem
    let activeTabs: [TerminalTabItem]
    let isBroadcastActive: Bool
    var selectedBroadcastTabIDs: Set<UUID>? = nil
    var onRequestClosePane: ((UUID) -> Void)? = nil
    @Binding var isSFTPVisible: Bool
    @Binding var splitRatio: CGFloat
    @Binding var splitDragStartRatio: CGFloat?
    let transferPresentation: TransferDrawerPresentation
    let isTabActive: Bool
    @State private var stagedSplitRatio: CGFloat?
    @State private var stagedPaneSplitRatio: CGFloat?
    @State private var stagedSecondaryPaneSplitRatio: CGFloat?
    @State private var paneDragStartRatio: CGFloat?
    @State private var secondaryPaneDragStartRatio: CGFloat?

    private static func clampedSplitRatio(_ preferred: CGFloat, availableHeight: CGFloat) -> CGFloat {
        guard availableHeight > 8 else { return min(max(preferred, 0.2), 0.85) }
        let usable = availableHeight - 8
        let minTerminal = min(120, usable * 0.45)
        let minSFTP = min(120, usable * 0.45)
        let minRatio = minTerminal / availableHeight
        let maxRatio = max(minRatio, (usable - minSFTP) / availableHeight)
        return min(max(preferred, minRatio), maxRatio)
    }
    
    var body: some View {
        GeometryReader { geometry in
            let activeSplitRatio = stagedSplitRatio ?? splitRatio
            let renderedSplitRatio = isSFTPVisible
                ? Self.clampedSplitRatio(activeSplitRatio, availableHeight: geometry.size.height)
                : 1.0
            let terminalHeight = isSFTPVisible
                ? floor(geometry.size.height * renderedSplitRatio)
                : geometry.size.height
            let sftpHeight = max(0, geometry.size.height - terminalHeight - 8)

            VStack(spacing: 0) {
                // Terminal Area with Split Panes (stable structural identity preserves Find, scroll & banner state)
                GeometryReader { paneGeo in
                    let totalW = max(0, paneGeo.size.width)
                    let totalH = max(0, paneGeo.size.height)
                    let effectivePreset: PaneLayoutPreset = {
                        if tab.isPaneMaximized || tab.panes.count <= 1 {
                            return .single
                        }
                        if tab.panes.count >= 4 || tab.layoutPreset == .grid2x2 {
                            return tab.panes.count >= 4 ? .grid2x2 : (tab.panes.count == 3 ? .mainPlusTwo : .twoColumns)
                        }
                        if tab.panes.count == 3 || tab.layoutPreset == .mainPlusTwo {
                            return tab.panes.count >= 3 ? .mainPlusTwo : .twoColumns
                        }
                        return tab.splitMode == .horizontal ? .twoRows : .twoColumns
                    }()
                    let isSplit = effectivePreset != .single
                    let visiblePaneId = (tab.activePane ?? tab.panes.first)?.id
                    let activePaneSplitRatio = stagedPaneSplitRatio ?? tab.paneSplitRatio
                    let activeSecondaryPaneSplitRatio = stagedSecondaryPaneSplitRatio ?? tab.secondaryPaneSplitRatio

                    let usableW = max(0, totalW - 8)
                    let minPaneW = min(80, usableW / 2)
                    let leftW = min(max(minPaneW, usableW * activePaneSplitRatio), max(minPaneW, usableW - minPaneW))
                    let rightW = max(0, usableW - leftW)

                    let usableH = max(0, totalH - 8)
                    let minPaneH = min(60, usableH / 2)
                    let primaryH = min(max(minPaneH, usableH * activePaneSplitRatio), max(minPaneH, usableH - minPaneH))
                    let primaryBottomH = max(0, usableH - primaryH)
                    let secondaryTopH = min(max(minPaneH, usableH * activeSecondaryPaneSplitRatio), max(minPaneH, usableH - minPaneH))
                    let secondaryBottomH = max(0, usableH - secondaryTopH)

                    ZStack(alignment: .topLeading) {
                        ForEach(Array(tab.panes.enumerated()), id: \.element.id) { index, pane in
                            let isVisible = isSplit || pane.id == visiblePaneId
                            let rect: CGRect = {
                                guard isSplit else {
                                    return CGRect(x: 0, y: 0, width: totalW, height: totalH)
                                }
                                switch effectivePreset {
                                case .single:
                                    return CGRect(x: 0, y: 0, width: totalW, height: totalH)
                                case .twoColumns:
                                    return index == 0
                                        ? CGRect(x: 0, y: 0, width: leftW, height: totalH)
                                        : CGRect(x: leftW + 8, y: 0, width: rightW, height: totalH)
                                case .twoRows:
                                    return index == 0
                                        ? CGRect(x: 0, y: 0, width: totalW, height: primaryH)
                                        : CGRect(x: 0, y: primaryH + 8, width: totalW, height: primaryBottomH)
                                case .mainPlusTwo:
                                    switch index {
                                    case 0:
                                        return CGRect(x: 0, y: 0, width: leftW, height: totalH)
                                    case 1:
                                        return CGRect(x: leftW + 8, y: 0, width: rightW, height: secondaryTopH)
                                    default:
                                        return CGRect(x: leftW + 8, y: secondaryTopH + 8, width: rightW, height: secondaryBottomH)
                                    }
                                case .grid2x2:
                                    switch index {
                                    case 0:
                                        return CGRect(x: 0, y: 0, width: leftW, height: secondaryTopH)
                                    case 1:
                                        return CGRect(x: leftW + 8, y: 0, width: rightW, height: secondaryTopH)
                                    case 2:
                                        return CGRect(x: 0, y: secondaryTopH + 8, width: leftW, height: secondaryBottomH)
                                    default:
                                        return CGRect(x: leftW + 8, y: secondaryTopH + 8, width: rightW, height: secondaryBottomH)
                                    }
                                }
                            }()

                            PaneContainerView(
                                store: store,
                                pane: pane,
                                tab: tab,
                                activeTabs: activeTabs,
                                isBroadcastActive: isBroadcastActive,
                                selectedBroadcastTabIDs: selectedBroadcastTabIDs,
                                onRequestClosePane: onRequestClosePane
                            )
                            .frame(width: rect.width, height: rect.height)
                            .offset(x: rect.origin.x, y: rect.origin.y)
                            .opacity(isVisible ? 1 : 0)
                            .allowsHitTesting(isVisible)
                            .accessibilityHidden(!isVisible)
                        }

                        if isSplit {
                            if effectivePreset == .twoColumns || effectivePreset == .mainPlusTwo || effectivePreset == .grid2x2 {
                                ApexSplitDividerHandle(isVertical: true, background: .clear)
                                    .frame(width: 8, height: totalH)
                                    .offset(x: leftW, y: 0)
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel("左右终端分屏比例")
                                    .accessibilityValue("\(Int(tab.paneSplitRatio * 100))%")
                                    .accessibilityAdjustableAction { direction in
                                        switch direction {
                                        case .increment: tab.paneSplitRatio = min(0.85, tab.paneSplitRatio + 0.05)
                                        case .decrement: tab.paneSplitRatio = max(0.15, tab.paneSplitRatio - 0.05)
                                        @unknown default: break
                                        }
                                    }
                                    .gesture(
                                        DragGesture()
                                            .onChanged { val in
                                                let start = paneDragStartRatio ?? activePaneSplitRatio
                                                if paneDragStartRatio == nil { paneDragStartRatio = start }
                                                let newRatio = start + val.translation.width / max(usableW, 100)
                                                stagedPaneSplitRatio = min(max(newRatio, 0.15), 0.85)
                                            }
                                            .onEnded { _ in
                                                if let finalRatio = stagedPaneSplitRatio {
                                                    tab.paneSplitRatio = finalRatio
                                                }
                                                stagedPaneSplitRatio = nil
                                                paneDragStartRatio = nil
                                            }
                                    )
                            }
                            if effectivePreset == .twoRows {
                                ApexSplitDividerHandle(isVertical: false, background: .clear)
                                    .frame(width: totalW, height: 8)
                                    .offset(x: 0, y: primaryH)
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel("上下终端分屏比例")
                                    .accessibilityValue("\(Int(activePaneSplitRatio * 100))%")
                                    .accessibilityAdjustableAction { direction in
                                        switch direction {
                                        case .increment: tab.paneSplitRatio = min(0.85, tab.paneSplitRatio + 0.05)
                                        case .decrement: tab.paneSplitRatio = max(0.15, tab.paneSplitRatio - 0.05)
                                        @unknown default: break
                                        }
                                    }
                                    .gesture(
                                        DragGesture()
                                            .onChanged { val in
                                                let start = paneDragStartRatio ?? activePaneSplitRatio
                                                if paneDragStartRatio == nil { paneDragStartRatio = start }
                                                let newRatio = start + val.translation.height / max(usableH, 80)
                                                stagedPaneSplitRatio = min(max(newRatio, 0.15), 0.85)
                                            }
                                            .onEnded { _ in
                                                if let finalRatio = stagedPaneSplitRatio {
                                                    tab.paneSplitRatio = finalRatio
                                                }
                                                stagedPaneSplitRatio = nil
                                                paneDragStartRatio = nil
                                            }
                                    )
                            }
                            if effectivePreset == .mainPlusTwo || effectivePreset == .grid2x2 {
                                let hDividerX: CGFloat = effectivePreset == .mainPlusTwo ? (leftW + 8) : 0
                                let hDividerW: CGFloat = effectivePreset == .mainPlusTwo ? rightW : totalW
                                ApexSplitDividerHandle(isVertical: false, background: .clear)
                                    .frame(width: hDividerW, height: 8)
                                    .offset(x: hDividerX, y: secondaryTopH)
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel("上下子窗格比例")
                                    .accessibilityValue("\(Int(activeSecondaryPaneSplitRatio * 100))%")
                                    .accessibilityAdjustableAction { direction in
                                        switch direction {
                                        case .increment: tab.secondaryPaneSplitRatio = min(0.85, tab.secondaryPaneSplitRatio + 0.05)
                                        case .decrement: tab.secondaryPaneSplitRatio = max(0.15, tab.secondaryPaneSplitRatio - 0.05)
                                        @unknown default: break
                                        }
                                    }
                                    .gesture(
                                        DragGesture()
                                            .onChanged { val in
                                                let start = secondaryPaneDragStartRatio ?? activeSecondaryPaneSplitRatio
                                                if secondaryPaneDragStartRatio == nil { secondaryPaneDragStartRatio = start }
                                                let newRatio = start + val.translation.height / max(usableH, 80)
                                                stagedSecondaryPaneSplitRatio = min(max(newRatio, 0.15), 0.85)
                                            }
                                            .onEnded { _ in
                                                if let finalRatio = stagedSecondaryPaneSplitRatio {
                                                    tab.secondaryPaneSplitRatio = finalRatio
                                                }
                                                stagedSecondaryPaneSplitRatio = nil
                                                secondaryPaneDragStartRatio = nil
                                            }
                                    )
                            }
                        }
                    }
                }
                .frame(height: terminalHeight)
                
                if isSFTPVisible {
                    // Split Divider with draggable handle
                    ApexSplitDividerHandle(isVertical: false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("终端与文件面板比例")
                    .accessibilityValue("\(Int(renderedSplitRatio * 100))%")
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment:
                            splitRatio = Self.clampedSplitRatio(renderedSplitRatio + 0.05, availableHeight: geometry.size.height)
                        case .decrement:
                            splitRatio = Self.clampedSplitRatio(renderedSplitRatio - 0.05, availableHeight: geometry.size.height)
                        @unknown default: break
                        }
                    }
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                let start = splitDragStartRatio ?? renderedSplitRatio
                                if splitDragStartRatio == nil { splitDragStartRatio = start }
                                let newRatio = start + value.translation.height / max(geometry.size.height, 1)
                                stagedSplitRatio = Self.clampedSplitRatio(newRatio, availableHeight: geometry.size.height)
                            }
                            .onEnded { _ in
                                if let finalRatio = stagedSplitRatio {
                                    splitRatio = finalRatio
                                }
                                stagedSplitRatio = nil
                                splitDragStartRatio = nil
                            }
                    )
                    
                    // Integrated SFTP Panel with live observed bindings
                    let activeTargetPane = tab.activePane ?? tab.panes.first
                    SFTPTransferBoundView(
                        presentation: transferPresentation,
                        currentPath: $tab.currentRemotePath,
                        isLinkageEnabled: $tab.isDirectoryLinkageEnabled,
                        session: activeTargetPane?.sshClient ?? tab.sshClient,
                        connectionState: activeTargetPane?.connectionState ?? tab.connectionState,
                        tabID: tab.id,
                        paneID: activeTargetPane?.id,
                        isTabActive: isTabActive
                    )
                    .id(tab.id)
                    .frame(height: sftpHeight)
                }
            }
        }
    }
}

private struct PaneContainerView: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @Environment(\.openConnectionDoctorAction) private var openConnectionDoctorAction
    @ObservedObject var store: SessionStore
    @ObservedObject var pane: TerminalPaneItem
    @ObservedObject var tab: TerminalTabItem
    let activeTabs: [TerminalTabItem]
    let isBroadcastActive: Bool
    var selectedBroadcastTabIDs: Set<UUID>? = nil
    var onRequestClosePane: ((UUID) -> Void)? = nil
    
    var isFocused: Bool {
        tab.activePaneId == pane.id
    }

    private var isBroadcastTarget: Bool {
        guard isBroadcastActive else { return false }
        if let selectedBroadcastTabIDs, !selectedBroadcastTabIDs.contains(tab.id) {
            return false
        }
        return WorkspaceView.broadcastTargetPane(for: tab)?.id == pane.id
    }

    private var hasMaximizedPill: Bool {
        tab.isPaneMaximized && tab.panes.count > 1
    }

    @ViewBuilder
    private func terminalTopBanner<Content: View>(
        borderColor: Color,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .apexGlassCard(
                cornerRadius: 12,
                material: .regularMaterial,
                borderColor: borderColor,
                shadowRadius: 8
            )
            .transition(.opacity)
    }
    
    var body: some View {
        VStack(spacing: 0) {
            if tab.panes.count > 1 {
                HStack(spacing: 6) {
                    Button {
                        tab.activePaneId = pane.id
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(isFocused ? ApexStyle.accent : ApexStyle.secondary.opacity(0.5))
                                .frame(width: 6, height: 6)
                                .shadow(color: isFocused ? ApexStyle.accent.opacity(0.6) : .clear, radius: 3)
                            if let tier = pane.session.environmentTier {
                                EnvironmentTierBadgeView(tier: tier, compact: true)
                            }
                            Text(pane.title)
                                .font(.system(size: 11, weight: isFocused ? .semibold : .regular, design: .monospaced))
                                .foregroundColor(isFocused ? ApexStyle.primary : ApexStyle.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            DynamicTerminalTitleBadgeView(
                                pane: pane,
                                customTabTitle: tab.customTitle,
                                compact: true
                            )
                            Spacer(minLength: 4)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(pane.title)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("分屏窗格 \(pane.title)")
                    .accessibilityValue(isFocused ? "当前焦点" : "非活动")
                    .accessibilityAddTraits(isFocused ? .isSelected : [])

                    if let rawNotes = pane.session.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !rawNotes.isEmpty {
                        SessionNotesPopoverButton(sessionName: pane.session.name, notes: rawNotes, compact: true)
                    }

                    ApexIconButton(
                        icon: "xmark",
                        label: "关闭此分屏",
                        size: 18,
                        iconSize: 8
                    ) {
                        if let onRequestClosePane {
                            onRequestClosePane(pane.id)
                        } else {
                            tab.closePane(id: pane.id)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(isFocused ? ApexStyle.accent.opacity(0.12) : ApexStyle.subtleSurface)
            } else if let tier = pane.session.environmentTier {
                let tierColor = Color(hex: tier.colorHex) ?? ApexStyle.accent
                HStack(spacing: 6) {
                    EnvironmentTierBadgeView(tier: tier, compact: true)
                    Text(tier == .prod ? "生产环境 · 请谨慎执行变更操作" : (tier == .staging ? "预发环境" : "开发环境"))
                        .font(.system(size: 10.5, weight: tier == .prod ? .semibold : .medium))
                        .foregroundColor(tier == .prod ? tierColor : ApexStyle.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(tierColor.opacity(tier == .prod ? 0.10 : 0.06))
                .overlay(alignment: .bottom) {
                    Rectangle().fill(tierColor.opacity(0.28)).frame(height: 0.75)
                }
            }

            if isBroadcastTarget {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(ApexStyle.error)
                        .accessibilityHidden(true)
                    Text("广播模式已激活 — 输入与快捷命令将同步发送至多个终端")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(ApexStyle.error)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Text("危险操作保护")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(ApexStyle.warning)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(ApexStyle.warning.opacity(0.16), in: Capsule())
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(ApexStyle.error.opacity(0.12))
                .overlay(alignment: .bottom) {
                    Rectangle().fill(ApexStyle.warning.opacity(0.45)).frame(height: 0.75)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("警告：当前窗格处于多终端广播模式，所有输入将同步发送")
            }
            
            ZStack(alignment: .topTrailing) {
                TerminalRepresentable(
                    ringBuffer: pane.ringBuffer,
                    isFocused: isFocused,
                    onFocus: {
                        if tab.activePaneId != pane.id {
                            tab.activePaneId = pane.id
                        }
                    },
                    isCopyOnSelectEnabled: themeSettings.isCopyOnSelectEnabled,
                    triggers: store.triggers,
                    onResize: { cols, rows in
                        Task {
                            try? await pane.sshClient.resizeTerminal(columns: cols, rows: rows)
                        }
                    },
                    onFileDrop: { localURL in
                        if tab.session.isLocal {
                            let escapedPath = "'" + localURL.path.replacingOccurrences(of: "'", with: "'\\''") + "' "
                            if let data = escapedPath.data(using: .utf8) {
                                pane.sshClient.sendInputSync(data)
                            }
                            return
                        }
                        let targetDir = tab.currentRemotePath
                        let fileName = localURL.lastPathComponent
                        let dest = targetDir.hasSuffix("/") ? "\(targetDir)\(fileName)" : "\(targetDir)/\(fileName)"
                        pane.dropTransferIsError = false
                        pane.dropTransferNotice = "正在上传 \(fileName) 至 \(targetDir)…"
                        let tabID = tab.id
                        let targetPane = pane
                        TransferManager.shared.enqueueUpload(session: pane.sshClient, localURL: localURL, remotePath: dest, onResult: { [weak targetPane] result in
                            Task { @MainActor in
                                guard let pane = targetPane else { return }
                                switch result {
                                case .success:
                                    pane.dropTransferIsError = false
                                    pane.dropTransferNotice = "已上传 \(fileName) 至 \(targetDir)"
                                    NotificationCenter.default.post(
                                        name: NSNotification.Name("SFTPDirectoryRefreshNeeded"),
                                        object: dest,
                                        userInfo: ["tabId": tabID]
                                    )
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak pane] in
                                        if pane?.dropTransferNotice == "已上传 \(fileName) 至 \(targetDir)" {
                                            pane?.dropTransferNotice = nil
                                        }
                                    }
                                case .failure(let error):
                                    pane.dropTransferIsError = true
                                    if error is CancellationError {
                                        pane.dropTransferNotice = "已取消上传: \(fileName)"
                                    } else {
                                        pane.dropTransferNotice = "上传失败: \(error.localizedDescription)"
                                    }
                                }
                            }
                        })
                    },
                    onTriggerSendResponse: { responseText in
                        guard NativeTerminalView.isTriggerAutoResponseEnabled(),
                              !pane.isTornDown,
                              pane.connectionState == .connected,
                              let data = responseText.data(using: .utf8) else {
                            return
                        }
                        pane.sshClient.sendInputSync(data)
                    },
                    multilinePasteGuardEnabled: themeSettings.multilinePasteGuardEnabled,
                    prodPasteGuardEnabled: themeSettings.prodPasteGuardEnabled,
                    isProductionEnvironment: pane.session.environmentTier == .prod,
                    ligaturesEnabled: themeSettings.ligaturesEnabled,
                    lineHeightMultiple: CGFloat(themeSettings.lineHeightMultiple),
                    environmentWatermarkText: WorkspaceView.environmentWatermarkText(
                        for: pane.session.environmentTier,
                        enabled: themeSettings.environmentWatermarkEnabled
                    ),
                    onExportTranscript: {
                        NotificationCenter.default.post(name: WorkspaceView.exportTranscriptNotification, object: nil)
                    },
                    onCloseCurrentSession: {
                        NotificationCenter.default.post(name: WorkspaceView.requestCloseCurrentTabNotification, object: nil)
                    },
                    onCloseAllSessions: {
                        NotificationCenter.default.post(name: WorkspaceView.requestCloseAllTabsNotification, object: nil)
                    }
                ) { inputData in
                    WorkspaceView.dispatchInputPayload(
                        inputData,
                        activePane: pane,
                        activeTab: tab,
                        allTabs: activeTabs,
                        isBroadcastActive: isBroadcastActive,
                        selectedBroadcastTabIDs: selectedBroadcastTabIDs
                    )
                }
                
                // Stacked top banners so security/transfer alerts never get hidden behind terminfoWarning
                VStack(spacing: 8) {
                    if case .connecting(let step) = pane.connectionState, !tab.session.isLocal {
                        terminalTopBanner(borderColor: ApexStyle.warning.opacity(0.4)) {
                            HStack(spacing: 8) {
                                ApexMiniSpinner(size: 13, lineWidth: 1.8, tint: ApexStyle.accent)
                                Text(step.isEmpty || step == "正在连接" ? "正在连接 \(tab.session.username)@\(tab.session.host):\(tab.session.port)…" : step)
                                    .font(.system(size: 12, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundColor(ApexStyle.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Button("取消") {
                                    pane.cancelCurrentConnection()
                                }
                                .buttonStyle(.borderless)
                                .font(.system(size: 11))
                                .foregroundColor(ApexStyle.secondary)
                                .fixedSize()
                            }
                        }
                    } else if case .disconnected = pane.connectionState, !pane.isConnectionBannerDismissed {
                        terminalTopBanner(borderColor: (pane.isAutoReconnecting ? ApexStyle.warning : ApexStyle.secondary).opacity(0.35)) {
                            HStack(spacing: 8) {
                                Circle().fill(pane.isAutoReconnecting ? ApexStyle.warning : ApexStyle.secondary).frame(width: 8, height: 8)
                                    .shadow(color: (pane.isAutoReconnecting ? ApexStyle.warning : ApexStyle.secondary).opacity(0.5), radius: 3)
                                Text(pane.isAutoReconnecting ? "连接中断，正在自动重连 (\(pane.autoReconnectAttempt)/5)..." : "会话已断开")
                                    .font(.system(size: 12, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundColor(ApexStyle.primary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                ApexActionButton(
                                    pane.isAutoReconnecting ? "立即重连" : "重新连接 (⌘R)",
                                    tint: ApexStyle.accent,
                                    size: .small,
                                    isProminent: true
                                ) {
                                    tab.reconnect(pane: pane)
                                }
                                .fixedSize()
                                if pane.isAutoReconnecting {
                                    Button("停止") {
                                        pane.cancelAutoReconnect()
                                    }
                                    .buttonStyle(.borderless)
                                    .font(.system(size: 11))
                                    .foregroundColor(ApexStyle.secondary)
                                    .fixedSize()
                                }
                                ApexIconButton(icon: "xmark", label: "关闭提示", size: 20, iconSize: 9) {
                                    pane.isConnectionBannerDismissed = true
                                }
                            }
                        }
                    } else if case .failed(let err) = pane.connectionState, !pane.isConnectionBannerDismissed {
                        terminalTopBanner(borderColor: ApexStyle.error.opacity(0.4)) {
                            HStack(spacing: 8) {
                                Circle().fill(ApexStyle.error).frame(width: 8, height: 8)
                                    .shadow(color: ApexStyle.error.opacity(0.6), radius: 4)
                                Text("连接失败：\(err)")
                                    .font(.system(size: 12, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundColor(ApexStyle.error)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .help(err)
                                if !tab.session.isLocal {
                                    ApexActionButton(
                                        "连接诊断…",
                                        icon: "stethoscope",
                                        tint: ApexStyle.warning,
                                        size: .small
                                    ) {
                                        let target = store.sessions.first(where: { $0.id == pane.session.id }) ?? pane.session
                                        if let openConnectionDoctorAction {
                                            openConnectionDoctorAction(target)
                                        } else {
                                            NotificationCenter.default.post(
                                                name: WorkspaceView.openConnectionDoctorNotification,
                                                object: target
                                            )
                                        }
                                    }
                                    .fixedSize()
                                }
                                ApexActionButton(
                                    "重新连接 (⌘R)",
                                    tint: ApexStyle.accent,
                                    size: .small,
                                    isProminent: true
                                ) {
                                    tab.reconnect(pane: pane)
                                }
                                .fixedSize()
                                ApexIconButton(icon: "xmark", label: "关闭提示", size: 20, iconSize: 9) {
                                    pane.isConnectionBannerDismissed = true
                                }
                            }
                        }
                    }

                    if let missing = tab.terminfoWarning, pane.id == tab.panes.first?.id {
                        let terminfoMessage = "远端缺少 \(missing.rawValue) 终端描述，长命令无法自动换行"
                        terminalTopBanner(borderColor: ApexStyle.warning.opacity(0.4)) {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(ApexStyle.warning)
                                    .accessibilityHidden(true)
                                Text(terminfoMessage)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(ApexStyle.primary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .help(terminfoMessage)
                                ApexActionButton(
                                    "切换为 \(missing.fallback.rawValue) 并重连",
                                    tint: ApexStyle.accent,
                                    size: .small,
                                    isProminent: true
                                ) {
                                    tab.applyTerminfoFallback(store: store)
                                }
                                .fixedSize()
                                .accessibilityIdentifier("terminal.terminfoFallbackButton")
                                ApexIconButton(icon: "xmark", label: "关闭提示", size: 20, iconSize: 9) {
                                    tab.terminfoWarning = nil
                                }
                            }
                        }
                    }

                    if let osc52 = pane.pendingOSC52Request {
                        let preview = osc52.text
                            .replacingOccurrences(of: "\r", with: " ")
                            .replacingOccurrences(of: "\n", with: " ")
                        let truncated = preview.count > 80 ? String(preview.prefix(80)) + "…" : preview
                        let osc52Header = HStack(spacing: 8) {
                            Image(systemName: "doc.on.clipboard")
                                .foregroundColor(ApexStyle.accent)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(pane.session.name) 请求写入剪贴板 (\(osc52.byteCount) B)")
                                    .font(.system(size: 12, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundColor(ApexStyle.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(truncated)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(ApexStyle.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .help(truncated)
                            }
                        }
                        let osc52Buttons = HStack(spacing: 8) {
                            ApexActionButton("允许一次", tint: ApexStyle.accent, size: .small, isProminent: true) {
                                pane.allowPendingOSC52Once()
                            }
                            .fixedSize()
                            ApexActionButton("本次会话允许", tint: ApexStyle.secondary, size: .small) {
                                pane.allowPendingOSC52ForSession()
                            }
                            .fixedSize()
                            Button("拒绝") {
                                pane.denyPendingOSC52()
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: 11))
                            .foregroundColor(ApexStyle.secondary)
                            .fixedSize()
                        }
                        terminalTopBanner(borderColor: ApexStyle.accent.opacity(0.4)) {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 8) {
                                    osc52Header
                                    Spacer(minLength: 8)
                                    osc52Buttons
                                }
                                VStack(alignment: .leading, spacing: 8) {
                                    osc52Header
                                    HStack {
                                        Spacer(minLength: 0)
                                        osc52Buttons
                                    }
                                }
                            }
                        }
                    }

                    if let notice = pane.dropTransferNotice {
                        terminalTopBanner(borderColor: (pane.dropTransferIsError ? ApexStyle.error : ApexStyle.accent).opacity(0.4)) {
                            HStack(spacing: 8) {
                                Image(systemName: pane.dropTransferIsError ? "exclamationmark.triangle.fill" : (notice.hasPrefix("正在上传") ? "arrow.up.circle.fill" : "checkmark.circle.fill"))
                                    .foregroundColor(pane.dropTransferIsError ? ApexStyle.error : (notice.hasPrefix("正在上传") ? ApexStyle.accent : ApexStyle.success))
                                Text(notice)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(pane.dropTransferIsError ? ApexStyle.error : ApexStyle.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(notice)
                                ApexIconButton(icon: "xmark", label: "关闭提示", size: 20, iconSize: 9) {
                                    pane.dropTransferNotice = nil
                                }
                            }
                        }
                    }

                    if let zmodem = pane.zmodemProgress, !zmodem.phase.isTerminal {
                        terminalTopBanner(borderColor: ApexStyle.accent.opacity(0.45)) {
                            HStack(spacing: 10) {
                                Image(systemName: zmodem.direction == .receive ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                                    .foregroundColor(ApexStyle.accent)
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(Self.zmodemBannerTitle(for: zmodem))
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundColor(ApexStyle.primary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 4)
                                        Text(Self.zmodemBannerStats(for: zmodem))
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundColor(ApexStyle.secondary)
                                            .lineLimit(1)
                                    }
                                    if let total = zmodem.totalBytes, total > 0 {
                                        ApexLinearProgressBar(value: zmodem.fractionCompleted, tint: ApexStyle.accent, height: 5)
                                            .frame(minWidth: 160)
                                    } else {
                                        ApexIndeterminateProgressBar(tint: ApexStyle.accent, height: 5)
                                            .frame(minWidth: 160)
                                    }
                                }

                                ApexActionButton(
                                    L10n.cancel,
                                    tint: ApexStyle.error,
                                    size: .small
                                ) {
                                    pane.cancelZmodemTransfer()
                                }
                                .fixedSize()
                                .accessibilityLabel(L10n.zmodemCancelAction)
                            }
                        }
                    }
                }
                .padding(.horizontal, ApexStyle.s4)
                .padding(.top, hasMaximizedPill ? 48 : 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                if hasMaximizedPill {
                    Button {
                        tab.toggleMaximizeActivePane()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(ApexStyle.accent)
                            Text("分屏已放大")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(ApexStyle.primary)
                                .lineLimit(1)
                            Text("⌘⇧↵")
                                .apexKeycap()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                    }
                    .buttonStyle(.plain)
                    .apexGlassCard(cornerRadius: 16, material: .regularMaterial, borderColor: ApexStyle.accent.opacity(0.4), shadowRadius: 6)
                    .padding(10)
                    .help("还原分屏布局 (⌘⇧↵)")
                    .accessibilityLabel("还原分屏布局")
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(
                    isBroadcastTarget
                        ? AnyShapeStyle(LinearGradient(colors: [ApexStyle.error, ApexStyle.warning], startPoint: .leading, endPoint: .trailing))
                        : AnyShapeStyle(isFocused && tab.panes.count > 1 ? ApexStyle.accent.opacity(0.85) : Color.clear),
                    lineWidth: isBroadcastTarget ? 2.0 : 1.5
                )
        )
    }
    private static func zmodemBannerTitle(for progress: ZmodemTransferProgress) -> String {
        switch progress.phase {
        case .awaitingFiles:
            return L10n.zmodemAwaitingFileSelection
        case .handshaking:
            return L10n.zmodemHandshaking
        case .transferring:
            let prefix = progress.direction == .receive ? L10n.zmodemReceivingTitle : L10n.zmodemSendingTitle
            if let file = progress.currentFileName, !file.isEmpty {
                return "\(prefix)：\(file)"
            }
            return prefix
        default:
            return L10n.zmodemHandshaking
        }
    }

    private static func zmodemBannerStats(for progress: ZmodemTransferProgress) -> String {
        let transferred = ByteCountFormatter.string(fromByteCount: Int64(clamping: progress.bytesTransferred), countStyle: .file)
        if let total = progress.totalBytes, total > 0 {
            let totalStr = ByteCountFormatter.string(fromByteCount: Int64(clamping: total), countStyle: .file)
            let pct = Int((progress.fractionCompleted * 100.0).rounded())
            if progress.bytesPerSecond >= 1024 {
                let speed = ByteCountFormatter.string(fromByteCount: Int64(progress.bytesPerSecond), countStyle: .file)
                return "\(transferred) / \(totalStr) (\(pct)%) · \(speed)/s"
            }
            return "\(transferred) / \(totalStr) (\(pct)%)"
        }
        return transferred
    }
}

private struct WorkspaceBottomStatusBar: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @ObservedObject var store: SessionStore
    @ObservedObject var tab: TerminalTabItem
    let showsDirectoryControls: Bool
    let transferPresentation: TransferDrawerPresentation
    let onOpenTunnelModal: () -> Void
    @State private var barWidth: CGFloat = 800
    
    var body: some View {
        let isCompactLinkage = barWidth < 680
        let showsInlineTransfer = barWidth >= 740
        let isCompactTransfer = barWidth < 460
        let showsDirectoryPath = barWidth >= 480
        let isCompactTunnels = barWidth < 560
        let rowSpacing: CGFloat = barWidth < 460 ? 6 : (barWidth < 620 ? 8 : 12)

        HStack(spacing: rowSpacing) {
            if let pane = tab.activePane ?? tab.panes.first {
                ConnectionStatusView(tab: tab, pane: pane)
                    .frame(minWidth: 64, alignment: .leading)
                StatusBarLatencyPillView(pane: pane, isRemoteSSH: !tab.session.isLocal)
                if barWidth >= 500 {
                    DynamicTerminalTitleBadgeView(
                        pane: pane,
                        customTabTitle: tab.customTitle,
                        compact: barWidth < 680
                    )
                }
            }
            
            if barWidth >= 560 {
                Text("UTF-8")
                    .apexKeycap()
                    .lineLimit(1)
                    .fixedSize()
            }
            
            if let pane = tab.activePane ?? tab.panes.first {
                StatusBarLastCommandView(pane: pane)
            }
            
            if showsDirectoryControls {
                Divider().frame(height: 12)
                StatusBarLinkageChip(
                    isLinked: $tab.isDirectoryLinkageEnabled,
                    compact: isCompactLinkage
                )
            }

            if showsDirectoryControls {
                StatusBarTransferIndicator(
                    presentation: transferPresentation,
                    showsInlineProgress: showsInlineTransfer,
                    isCompact: isCompactTransfer
                )
            }

            Divider().frame(height: 12)
            StatusBarTunnelCapsule(
                store: store,
                activeSessionID: tab.session.isLocal ? nil : tab.session.id,
                isCompact: isCompactTunnels,
                onOpenFullManager: onOpenTunnelModal
            )
            
            Spacer(minLength: 4)
            
            if showsDirectoryControls && showsDirectoryPath {
                let activeState = (tab.activePane ?? tab.panes.first)?.connectionState ?? tab.connectionState
                let pathText: String = {
                    switch activeState {
                    case .connected:
                        return tab.currentRemotePath
                    case .connecting:
                        return "等待连接…"
                    case .disconnected, .failed:
                        return "—"
                    }
                }()
                Text("\(L10n.currentDirectory): \(pathText)")
                    .font(.caption.monospaced())
                    .foregroundColor(ApexStyle.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(-1)
            }
        }
        .padding(.horizontal, ApexStyle.s4)
        .frame(height: 34)
        .background(ApexStyle.surface)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            if abs(newWidth - barWidth) > 8 {
                barWidth = newWidth
            }
        }
    }
}

private struct StatusBarLastCommandView: View {
    @ObservedObject var pane: TerminalPaneItem

    var body: some View {
        if let lastRecord = pane.lastCompletedCommand ?? pane.ringBuffer.shellIntegration.lastCompletedRecord {
            Divider().frame(height: 12)
            Menu {
                let records = Array(pane.ringBuffer.shellIntegration.allRecords().suffix(10).reversed())
                ForEach(records) { rec in
                    let titleCmd = rec.commandText ?? "Shell 命令"
                    let statusBadge = rec.isFailed ? "✗ Exit \(rec.exitCode ?? 1)" : "✓"
                    Menu("\(statusBadge) \(titleCmd) (\(rec.formattedDuration))") {
                        if let cmd = rec.commandText, !cmd.isEmpty {
                            Button("复制命令文本") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(cmd, forType: .string)
                            }
                        }
                        Button("复制此命令输出") {
                            if let out = pane.ringBuffer.extractOSC133CommandOutput(for: rec) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(out, forType: .string)
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: lastRecord.isFailed ? "xmark.circle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundColor(lastRecord.isFailed ? ApexStyle.error : ApexStyle.success)
                    Text(lastRecord.isFailed ? "Exit \(lastRecord.exitCode ?? 1) · \(lastRecord.formattedDuration)" : lastRecord.formattedDuration)
                        .font(.caption.monospaced())
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundColor(lastRecord.isFailed ? ApexStyle.error : ApexStyle.secondary)
                }
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("OSC 133 Shell 集成：最近命令执行状态与耗时记录")

            if lastRecord.isFailed {
                Button {
                    let output = pane.ringBuffer.extractLastOSC133CommandOutput()
                        ?? CommandBoundaryDetector.extractLastCommandOutput(from: pane.ringBuffer.allLines())
                        ?? lastRecord.commandText
                    if let output, !output.isEmpty {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(output, forType: .string)
                        NotificationCenter.default.post(
                            name: NSNotification.Name("ShowStatusToast"),
                            object: "已复制失败命令输出 (\(output.count) 字符)"
                        )
                    }
                } label: {
                    Text("复制输出")
                        .font(.caption)
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundColor(ApexStyle.error)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ApexStyle.error.opacity(0.14), in: Capsule())
                        .overlay(Capsule().stroke(ApexStyle.error.opacity(0.35), lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .help("点击复制失败命令完整输出 (⌘⌥C)")
                .accessibilityLabel("复制失败命令输出")
            }
        }
    }
}
