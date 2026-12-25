import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ApexCore
import ApexSSH
import ApexTerminal

extension WorkspaceView {
    public static func isUnsavedQuickConnectSession(_ session: Session, savedSessions: [Session]) -> Bool {
        guard !session.isLocal else { return false }
        return !savedSessions.contains(where: { $0.id == session.id })
    }

    @discardableResult
    public static func saveTemporarySession(_ session: Session, to store: SessionStore) -> Session {
        if let existing = store.sessions.first(where: { $0.id == session.id }) {
            return existing
        }
        var toSave = session
        toSave.updatedAt = Date()
        store.addSession(toSave)
        return toSave
    }

    func syncConnectedSessionsState() {
        var connectedIDs: Set<UUID> = []
        var activeConnectedTabIDs: Set<UUID> = []
        for tab in activeTabs where !tab.session.isLocal {
            let isTabConnected = tab.panes.contains(where: { $0.connectionState == .connected })
            if isTabConnected {
                connectedIDs.insert(tab.session.id)
                activeConnectedTabIDs.insert(tab.id)
                if !markedConnectedTabIDs.contains(tab.id) {
                    markedConnectedTabIDs.insert(tab.id)
                    store.markConnected(sessionID: tab.session.id)
                }
            }
        }
        markedConnectedTabIDs = markedConnectedTabIDs.intersection(activeConnectedTabIDs)
        let merged = WorkspaceConnectedSessionsRegistry.shared.update(
            windowID: workspaceInstanceID,
            sessionIDs: connectedIDs
        )
        NotificationCenter.default.post(
            name: SidebarView.connectedSessionsChangedNotification,
            object: nil,
            userInfo: ["sessionIDs": merged]
        )
    }

    @discardableResult
    public static func moveTab(fromID: UUID, toID: UUID, in tabs: inout [TerminalTabItem]) -> Bool {
        guard fromID != toID,
              let fromIdx = tabs.firstIndex(where: { $0.id == fromID }),
              let toIdx = tabs.firstIndex(where: { $0.id == toID }) else {
            return false
        }
        let moved = tabs.remove(at: fromIdx)
        tabs.insert(moved, at: toIdx)
        return true
    }

    @discardableResult
    public static func moveTab(id: UUID, by delta: Int, in tabs: inout [TerminalTabItem]) -> Bool {
        guard delta != 0,
              tabs.count > 1,
              let idx = tabs.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let targetIdx = min(max(0, idx + delta), tabs.count - 1)
        guard targetIdx != idx else { return false }
        let moved = tabs.remove(at: idx)
        tabs.insert(moved, at: targetIdx)
        return true
    }

    func moveActiveTab(by delta: Int) {
        guard let current = currentTab else { return }
        withAnimation(ApexStyle.springSnappy) {
            _ = Self.moveTab(id: current.id, by: delta, in: &activeTabs)
        }
    }

    func handleCommandPaletteHistoryAction(_ action: CommandPaletteHistoryAction) {
        guard let tab = currentTab, let pane = tab.activePane ?? tab.panes.first else { return }
        switch action {
        case .rerun(let record):
            guard let cmd = record.commandText?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty else {
                showHUDToast("该记录缺少可重新运行的命令文本", isWarning: true)
                return
            }
            sendRawCommandPayload(cmd + "\n", tab: tab)
        case .copyOutput(let record):
            let output = pane.ringBuffer.extractOSC133CommandOutput(for: record)
                ?? record.commandText
            if let output, !output.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(output, forType: .string)
                showHUDToast("已复制命令输出 (\(output.count) 字符)")
            } else {
                showHUDToast("未找到该命令的输出内容", isWarning: true)
            }
        case .saveAsSnippet(let record):
            guard let cmd = record.commandText?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty else {
                showHUDToast("该记录缺少命令文本，无法保存为快捷命令", isWarning: true)
                return
            }
            if store.snippets.contains(where: { $0.command.trimmingCharacters(in: .whitespacesAndNewlines) == cmd }) {
                showHUDToast("快捷命令库中已存在相同命令")
                return
            }
            let title = cmd.count > 36 ? String(cmd.prefix(36)) + "…" : cmd
            let snippet = Snippet(title: title, command: cmd, category: "历史收藏")
            store.addSnippet(snippet)
            showHUDToast("已保存为快捷命令「\(title)」")
        }
    }

    var broadcastTargetItems: [BroadcastTargetItem] {
        Self.makeBroadcastTargetItems(for: activeTabs, selectedTabIDs: includedBroadcastTabIDs)
    }

    var selectedBroadcastTabIDs: Set<UUID> {
        BroadcastBar.selectedTargetIDs(from: broadcastTargetItems)
    }

    /// Propagates saved `SessionStore` edits into open terminal tabs, split panes, and pinned monitor headers.
    public static func syncActiveTabs(_ tabs: [TerminalTabItem], with sessions: [Session]) {
        let sessionsByID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        for tab in tabs where !tab.session.isLocal {
            if let updated = sessionsByID[tab.session.id] {
                tab.applySessionUpdate(updated)
            }
        }
    }

    public static func makeSnapshot(
        name: String,
        tabs: [TerminalTabItem],
        selectedTabId: UUID?,
        isSFTPVisible: Bool,
        filesSplitRatio: Double
    ) -> WorkspaceSnapshot {
        let tabSnapshots = tabs.map { tab -> WorkspaceTabSnapshot in
            let snapSplitMode: WorkspaceSnapshotSplitMode
            switch tab.layoutPreset {
            case .single: snapSplitMode = .single
            case .twoColumns: snapSplitMode = .vertical
            case .twoRows: snapSplitMode = .horizontal
            case .mainPlusTwo: snapSplitMode = .mainPlusTwo
            case .grid2x2: snapSplitMode = .grid2x2
            }
            return WorkspaceTabSnapshot(
                sessionID: tab.session.isLocal ? nil : tab.session.id,
                isLocal: tab.session.isLocal,
                customTitle: tab.customTitle,
                splitMode: snapSplitMode,
                paneCount: tab.panes.count,
                paneSplitRatio: Double(tab.paneSplitRatio),
                isPaneMaximized: tab.isPaneMaximized,
                currentRemotePath: tab.currentRemotePath,
                isDirectoryLinkageEnabled: tab.isDirectoryLinkageEnabled
            )
        }
        let selectedIndex = selectedTabId.flatMap { id in tabs.firstIndex(where: { $0.id == id }) }
        return WorkspaceSnapshot(
            name: name,
            tabs: tabSnapshots,
            selectedTabIndex: selectedIndex,
            isSFTPVisible: isSFTPVisible,
            filesSplitRatio: filesSplitRatio
        )
    }

    public static func restoreSnapshot(
        _ snapshot: WorkspaceSnapshot,
        store: SessionStore,
        activeTabs: inout [TerminalTabItem],
        selectedTabId: inout UUID?
    ) -> (isSFTPVisible: Bool, filesSplitRatio: Double, restoredCount: Int) {
        let resolved = snapshot.resolvedTabs(using: store.sessions)
        for existing in activeTabs {
            existing.tearDown()
        }
        activeTabs.removeAll()

        let sessionsByID = Dictionary(store.sessions.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var newTabs: [TerminalTabItem] = []

        for tabSnap in resolved {
            let session: Session
            if tabSnap.isLocal {
                session = Session.local()
            } else if let sid = tabSnap.sessionID, let matched = sessionsByID[sid] {
                session = matched
            } else {
                continue
            }

            let client = SSHClientFactory.makeClient(for: session)
            let tab = TerminalTabItem(session: session, sshClient: client)
            tab.customTitle = tabSnap.customTitle
            tab.currentRemotePath = tabSnap.currentRemotePath
            tab.isDirectoryLinkageEnabled = tabSnap.isDirectoryLinkageEnabled
            tab.connect()

            let targetPreset: PaneLayoutPreset = {
                switch tabSnap.splitMode {
                case .single:
                    return tabSnap.paneCount >= 4 ? .grid2x2 : (tabSnap.paneCount == 3 ? .mainPlusTwo : (tabSnap.paneCount == 2 ? .twoColumns : .single))
                case .vertical:
                    return tabSnap.paneCount >= 4 ? .grid2x2 : (tabSnap.paneCount == 3 ? .mainPlusTwo : .twoColumns)
                case .horizontal:
                    return .twoRows
                case .mainPlusTwo:
                    return .mainPlusTwo
                case .grid2x2:
                    return .grid2x2
                }
            }()
            if targetPreset != .single {
                tab.applyLayoutPreset(targetPreset)
            }
            tab.paneSplitRatio = CGFloat(min(max(tabSnap.paneSplitRatio, 0.15), 0.85))
            if tab.panes.count > 1 {
                tab.isPaneMaximized = tabSnap.isPaneMaximized
            }
            newTabs.append(tab)
        }

        activeTabs = newTabs
        if let idx = snapshot.selectedTabIndex, newTabs.indices.contains(idx) {
            selectedTabId = newTabs[idx].id
        } else {
            selectedTabId = newTabs.first?.id
        }
        return (snapshot.isSFTPVisible, snapshot.filesSplitRatio, newTabs.count)
    }
    

    func handleOpenDetectedFilePathNotification(_ notif: Notification) {
        guard let rawPath = notif.userInfo?["path"] as? String, !rawPath.isEmpty else { return }
        let line = notif.userInfo?["line"] as? Int
        let workingDirectory = notif.userInfo?["workingDirectory"] as? String

        let sourceTerminal = notif.object as? NativeTerminalView
        let matchedTab: TerminalTabItem?
        let matchedPane: TerminalPaneItem?
        if let sourceBuffer = sourceTerminal?.ringBuffer,
           let tabMatch = activeTabs.first(where: { tab in tab.panes.contains(where: { $0.ringBuffer === sourceBuffer }) }) {
            matchedTab = tabMatch
            matchedPane = tabMatch.panes.first(where: { $0.ringBuffer === sourceBuffer })
        } else {
            matchedTab = currentTab
            matchedPane = currentTab?.activePane ?? currentTab?.panes.first
        }

        guard let tab = matchedTab else { return }
        let resolvedPath = Self.resolveDetectedPath(
            rawPath,
            workingDirectory: workingDirectory,
            fallbackDirectory: tab.currentRemotePath,
            isLocal: tab.session.isLocal
        )

        if tab.session.isLocal {
            let url = URL(fileURLWithPath: resolvedPath)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
                showHUDToast("未找到本地路径: \(resolvedPath)", isWarning: true)
                return
            }
            if isDir.boolValue {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else {
                let bundleID = ExternalEditSessionManager.shared.preferredEditorBundleID
                if !bundleID.isEmpty, let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                    NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
                } else {
                    NSWorkspace.shared.open(url)
                }
            }
            return
        }

        let targetPane = matchedPane ?? tab.activePane ?? tab.panes.first
        guard targetPane?.connectionState == .connected else {
            showHUDToast("会话未连接，无法打开远端文件: \(resolvedPath)", isWarning: true)
            return
        }

        selectedTabId = tab.id
        if tab.activePaneId != targetPane?.id, let pid = targetPane?.id {
            tab.activePaneId = pid
        }

        let wasSFTPVisible = isSFTPVisible
        if !wasSFTPVisible {
            isSFTPVisible = true
        }
        var info: [AnyHashable: Any] = ["tabId": tab.id, "path": resolvedPath]
        if let line {
            info["line"] = line
        }

        if wasSFTPVisible {
            NotificationCenter.default.post(name: SFTPView.openDetectedRemoteFileNotification, object: nil, userInfo: info)
        } else {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(100))
                NotificationCenter.default.post(name: SFTPView.openDetectedRemoteFileNotification, object: nil, userInfo: info)
            }
        }
    }

    public static func resolveDetectedPath(
        _ rawPath: String,
        workingDirectory: String?,
        fallbackDirectory: String,
        isLocal: Bool
    ) -> String {
        if rawPath.hasPrefix("/") {
            return (rawPath as NSString).standardizingPath
        }
        if rawPath == "~" || rawPath.hasPrefix("~/") {
            return isLocal ? (rawPath as NSString).expandingTildeInPath : rawPath
        }
        let cleanRel = rawPath.hasPrefix("./") ? String(rawPath.dropFirst(2)) : rawPath
        let baseRaw: String = {
            if let wd = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !wd.isEmpty {
                return wd
            }
            let fb = fallbackDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            if !fb.isEmpty {
                return fb
            }
            return isLocal ? FileManager.default.homeDirectoryForCurrentUser.path : "~"
        }()
        let base = isLocal ? (baseRaw as NSString).expandingTildeInPath : baseRaw
        let joined = (base as NSString).appendingPathComponent(cleanRel)
        return (joined as NSString).standardizingPath
    }

    func saveCurrentWorkspaceSnapshot(named rawName: String) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? "工作区快照" : trimmed
        let snap = Self.makeSnapshot(
            name: name,
            tabs: activeTabs,
            selectedTabId: selectedTabId,
            isSFTPVisible: isSFTPVisible,
            filesSplitRatio: storedSplitRatio
        )
        WorkspaceSnapshotStore.shared.saveSnapshot(snap)
        showHUDToast("已保存工作区快照「\(snap.name)」")
    }

    func applyWorkspaceSnapshot(_ snapshot: WorkspaceSnapshot) {
        let result = Self.restoreSnapshot(
            snapshot,
            store: store,
            activeTabs: &activeTabs,
            selectedTabId: &selectedTabId
        )
        isSFTPVisible = result.isSFTPVisible
        storedSplitRatio = result.filesSplitRatio
        includedBroadcastTabIDs.removeAll()
        isBroadcastActive = false
        isBroadcastBarVisible = false
        showHUDToast("已切换至工作区快照「\(snapshot.name)」（\(result.restoredCount) 个标签页）")
    }

    func handleFocusTabNotification(_ notif: Notification) {
        guard !AppLockManager.shared.isLocked else { return }
        let targetTabID: UUID?
        if let direct = notif.object as? UUID {
            targetTabID = direct
        } else if let infoID = notif.userInfo?["tabID"] as? UUID {
            targetTabID = infoID
        } else if let str = notif.userInfo?["tabID"] as? String {
            targetTabID = UUID(uuidString: str)
        } else {
            targetTabID = nil
        }
        guard let targetTabID,
              activeTabs.contains(where: { $0.id == targetTabID }) else {
            return
        }
        selectedTabId = targetTabID
        NSApp?.activate(ignoringOtherApps: true)
        if let window = windowReference.window ?? NSApp?.windows.first(where: { $0.isVisible || $0.isMiniaturized }) ?? NSApp?.mainWindow {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
        }
    }

    func handleOpenBatchOperationsNotification(_ notif: Notification) {
        guard !AppLockManager.shared.isLocked else { return }
        let ids: [UUID]
        if let direct = notif.userInfo?["sessionIDs"] as? [UUID] {
            ids = direct
        } else if let setIDs = notif.userInfo?["sessionIDs"] as? Set<UUID> {
            ids = Array(setIDs)
        } else if let strings = notif.userInfo?["sessionIDs"] as? [String] {
            ids = strings.compactMap(UUID.init(uuidString:))
        } else {
            ids = []
        }
        let folderName = (notif.userInfo?["folderName"] as? String)
            ?? (notif.userInfo?["folder"] as? String)
        batchOperationsRequest = BatchOperationsRequest(
            sessionIDs: Set(ids),
            folderName: folderName
        )
    }

    public static func suggestedTranscriptFileName(
        for sessionName: String,
        includeANSI: Bool,
        date: Date = Date()
    ) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let sanitized = sessionName
            .components(separatedBy: forbidden)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = sanitized.isEmpty ? "terminal" : sanitized
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let ext = includeANSI ? "ansi" : "txt"
        return "\(base)-\(fmt.string(from: date)).\(ext)"
    }

    public static func buildTranscriptExportData(
        from ringBuffer: TerminalRingBuffer,
        includeANSI: Bool
    ) -> Data {
        let text = ringBuffer.exportTranscript(includeANSI: includeANSI)
        return Data(text.utf8)
    }

    func exportActiveTerminalTranscript() {
        guard let tab = currentTab, let pane = tab.activePane ?? tab.panes.first else {
            showHUDToast("当前没有打开的终端可导出", isWarning: true)
            return
        }

        let panel = NSSavePanel()
        panel.title = "导出终端内容"
        panel.prompt = "导出"
        panel.canCreateDirectories = true
        let ansiType = UTType(filenameExtension: "ansi") ?? .plainText
        panel.allowedContentTypes = [.plainText, ansiType]
        let sessionName = resolvedSession(for: tab).name
        panel.nameFieldStringValue = Self.suggestedTranscriptFileName(for: sessionName, includeANSI: false)

        let formatPopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 220, height: 26), pullsDown: false)
        formatPopup.addItems(withTitles: ["纯文本 (.txt，不含 ANSI 转义码)", "原始 ANSI (.ansi，保留颜色序列)"])
        formatPopup.selectItem(at: 0)

        @MainActor
        final class TranscriptFormatAccessoryTarget: NSObject {
            weak var panel: NSSavePanel?
            let sessionName: String
            let ansiType: UTType
            init(panel: NSSavePanel, sessionName: String, ansiType: UTType) {
                self.panel = panel
                self.sessionName = sessionName
                self.ansiType = ansiType
            }
            @objc func formatChanged(_ sender: NSPopUpButton) {
                guard let panel else { return }
                let includeANSI = sender.indexOfSelectedItem == 1
                panel.allowedContentTypes = includeANSI ? [ansiType, .plainText] : [.plainText, ansiType]
                let currentName = panel.nameFieldStringValue
                let nsName = currentName as NSString
                let base = nsName.deletingPathExtension
                let ext = includeANSI ? "ansi" : "txt"
                panel.nameFieldStringValue = base.isEmpty
                    ? WorkspaceView.suggestedTranscriptFileName(for: sessionName, includeANSI: includeANSI)
                    : "\(base).\(ext)"
            }
        }

        let accessoryTarget = TranscriptFormatAccessoryTarget(panel: panel, sessionName: sessionName, ansiType: ansiType)
        formatPopup.target = accessoryTarget
        formatPopup.action = #selector(TranscriptFormatAccessoryTarget.formatChanged(_:))

        let accessoryContainer = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 36))
        let label = NSTextField(labelWithString: "导出格式:")
        label.frame = NSRect(x: 8, y: 9, width: 64, height: 18)
        formatPopup.frame = NSRect(x: 76, y: 5, width: 236, height: 26)
        accessoryContainer.addSubview(label)
        accessoryContainer.addSubview(formatPopup)
        panel.accessoryView = accessoryContainer

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            // Keep accessoryTarget alive until modal closes.
            withExtendedLifetime(accessoryTarget) {
                guard response == .OK, let url = panel.url else { return }
                let includeANSI = formatPopup.indexOfSelectedItem == 1 || url.pathExtension.lowercased() == "ansi"
                let data = Self.buildTranscriptExportData(from: pane.ringBuffer, includeANSI: includeANSI)
                do {
                    try data.write(to: url, options: .atomic)
                    self.showHUDToast("已导出终端内容至 \(url.lastPathComponent)")
                } catch {
                    self.showHUDToast("导出终端内容失败：\(error.localizedDescription)", isWarning: true)
                }
            }
        }

        if let window = windowReference.window ?? NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(panel.runModal())
        }
    }

    func copyLastCommandOutput() {
        guard let tab = currentTab, let active = tab.activePane else { return }
        if let oscOutput = active.ringBuffer.extractLastOSC133CommandOutput() {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(oscOutput, forType: .string)
            showHUDToast("已复制上一条命令输出 (\(oscOutput.count) 字符)")
            return
        }
        let lines = active.ringBuffer.allLines()
        if let output = CommandBoundaryDetector.extractLastCommandOutput(from: lines) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(output, forType: .string)
            showHUDToast("已复制上一条命令输出 (\(output.count) 字符)")
        } else {
            showHUDToast("未检测到上一条命令输出", isWarning: true)
        }
    }
    
    func showHUDToast(_ message: String, isWarning: Bool = false) {
        let token = UUID()
        hudToastToken = token
        hudToastIsWarning = isWarning || message.hasPrefix("未检测到")
        hudToastMessage = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if self.hudToastToken == token {
                self.hudToastMessage = nil
            }
        }
    }

    public func connectToSession(_ session: Session) {
        let client = SSHClientFactory.makeClient(for: session)
        let newTab = TerminalTabItem(session: session, sshClient: client)
        activeTabs.append(newTab)
        selectedTabId = newTab.id
        newTab.connect()
    }

    func openExecShellTab(from hostSession: Session, execCommand: String, titleSuffix: String) {
        var execSession = hostSession
        execSession.initialWorkingDirectory = nil
        execSession.startupCommand = execCommand
        let client = SSHClientFactory.makeClient(for: execSession)
        let newTab = TerminalTabItem(session: execSession, sshClient: client)
        newTab.customTitle = "\(hostSession.name) · \(titleSuffix)"
        activeTabs.append(newTab)
        selectedTabId = newTab.id
        newTab.connect()
    }

    func clearActiveTerminalScrollback() {
        guard let tab = currentTab, let pane = tab.activePane ?? tab.panes.first else { return }
        guard !pane.ringBuffer.isInAlternateScreen else {
            showHUDToast("全屏应用模式 (Alternate Screen) 下已跳过清屏", isWarning: true)
            return
        }
        let hadContent = pane.ringBuffer.totalCommittedCount > 0 || !pane.ringBuffer.currentActiveLine.isEmpty
        NotificationCenter.default.post(
            name: Self.clearTerminalScreenNotification,
            object: pane.id,
            userInfo: ["tabId": tab.id, "paneId": pane.id]
        )
        // Fallback when no active NativeTerminalView handled the notification synchronously
        if hadContent && (pane.ringBuffer.totalCommittedCount > 0 || !pane.ringBuffer.currentActiveLine.isEmpty) {
            pane.ringBuffer.clear()
            Task { try? await pane.sshClient.sendInput(Data([0x0C])) }
        }
    }

    public func duplicateTab(_ tab: TerminalTabItem) {
        let session = tab.session
        let client = SSHClientFactory.makeClient(for: session)
        
        let newTab = TerminalTabItem(session: session, sshClient: client)
        newTab.currentRemotePath = tab.currentRemotePath
        newTab.isDirectoryLinkageEnabled = tab.isDirectoryLinkageEnabled
        
        if let idx = activeTabs.firstIndex(where: { $0.id == tab.id }) {
            activeTabs.insert(newTab, at: idx + 1)
        } else {
            activeTabs.append(newTab)
        }
        selectedTabId = newTab.id
        newTab.connect()
    }
    
    public func openLocalTerminal() {
        let local = Session.local()
        let client = SSHClientFactory.makeClient(for: local)
        let newTab = TerminalTabItem(session: local, sshClient: client)
        activeTabs.append(newTab)
        selectedTabId = newTab.id
        newTab.connect()
    }
    
    func requestClosePane(in tab: TerminalTabItem, paneID: UUID) {
        if let pane = tab.panes.first(where: { $0.id == paneID }) {
            let summary = Self.paneCloseGuardSummary(for: pane)
            if summary.requiresConfirmation {
                pendingCloseRequest = .closePane(tab, paneID, summary)
                return
            }
        }
        tab.closePane(id: paneID)
    }

    func closeCurrentTabOrPane() {
        guard let current = currentTab else { return }
        if current.panes.count > 1, let activeId = current.activePaneId {
            requestClosePane(in: current, paneID: activeId)
        } else {
            closeTab(current)
        }
    }

    func closeTab(_ tab: TerminalTabItem) {
        let summary = Self.closeGuardSummary(
            for: [tab],
            externalEditSessions: ExternalEditSessionManager.shared.activeSessions
        )
        if summary.requiresConfirmation {
            pendingCloseRequest = .closeTab(tab, tab.displayTitle, summary)
        } else {
            performCloseTab(tab)
        }
    }
    
    func closeOtherTabs(_ tab: TerminalTabItem) {
        let toClose = Self.otherTabs(excluding: tab.id, in: activeTabs)
        guard !toClose.isEmpty else { return }
        let summary = Self.closeGuardSummary(
            for: toClose,
            externalEditSessions: ExternalEditSessionManager.shared.activeSessions
        )
        if summary.requiresConfirmation {
            pendingCloseRequest = .closeOtherTabs(tab, summary)
        } else {
            performCloseOtherTabs(tab)
        }
    }

    func closeTabsToTheLeft(_ tab: TerminalTabItem) {
        let toClose = Self.tabsToTheLeft(of: tab.id, in: activeTabs)
        guard !toClose.isEmpty else { return }
        let summary = Self.closeGuardSummary(
            for: toClose,
            externalEditSessions: ExternalEditSessionManager.shared.activeSessions
        )
        if summary.requiresConfirmation {
            pendingCloseRequest = .closeTabsToTheLeft(tab, summary)
        } else {
            performCloseTabsToTheLeft(tab)
        }
    }
    
    func closeTabsToTheRight(_ tab: TerminalTabItem) {
        let toClose = Self.tabsToTheRight(of: tab.id, in: activeTabs)
        guard !toClose.isEmpty else { return }
        let summary = Self.closeGuardSummary(
            for: toClose,
            externalEditSessions: ExternalEditSessionManager.shared.activeSessions
        )
        if summary.requiresConfirmation {
            pendingCloseRequest = .closeTabsToTheRight(tab, summary)
        } else {
            performCloseTabsToTheRight(tab)
        }
    }

    func closeAllTabs() {
        guard !activeTabs.isEmpty else { return }
        let summary = Self.closeGuardSummary(
            for: activeTabs,
            externalEditSessions: ExternalEditSessionManager.shared.activeSessions
        )
        if summary.requiresConfirmation {
            pendingCloseRequest = .closeAllTabs(summary)
        } else {
            performCloseAllTabs()
        }
    }

    func executePendingClose(_ req: PendingCloseRequest) {
        switch req {
        case .closeTab(let tab, _, _):
            performCloseTab(tab)
        case .closeOtherTabs(let tab, _):
            performCloseOtherTabs(tab)
        case .closeTabsToTheLeft(let tab, _):
            performCloseTabsToTheLeft(tab)
        case .closeTabsToTheRight(let tab, _):
            performCloseTabsToTheRight(tab)
        case .closeAllTabs:
            performCloseAllTabs()
        case .closePane(let tab, let paneID, _):
            tab.closePane(id: paneID)
        }
    }

    func performCloseTab(_ tab: TerminalTabItem) {
        tab.tearDown()
        activeTabs.removeAll(where: { $0.id == tab.id })
        if selectedTabId == tab.id {
            selectedTabId = activeTabs.first?.id
        }
    }

    func performCloseOtherTabs(_ tab: TerminalTabItem) {
        let toClose = Self.otherTabs(excluding: tab.id, in: activeTabs)
        for t in toClose {
            t.tearDown()
        }
        activeTabs = [tab]
        selectedTabId = tab.id
    }

    func performCloseTabsToTheLeft(_ tab: TerminalTabItem) {
        guard let idx = activeTabs.firstIndex(where: { $0.id == tab.id }), idx > 0 else { return }
        let toClose = Array(activeTabs.prefix(upTo: idx))
        for t in toClose {
            t.tearDown()
        }
        activeTabs.removeSubrange(0..<idx)
        if !activeTabs.contains(where: { $0.id == selectedTabId }) {
            selectedTabId = tab.id
        }
    }

    func performCloseTabsToTheRight(_ tab: TerminalTabItem) {
        guard let idx = activeTabs.firstIndex(where: { $0.id == tab.id }), idx + 1 < activeTabs.count else { return }
        let toClose = Array(activeTabs.suffix(from: idx + 1))
        for t in toClose {
            t.tearDown()
        }
        activeTabs.removeSubrange((idx + 1)...)
        if !activeTabs.contains(where: { $0.id == selectedTabId }) {
            selectedTabId = tab.id
        }
    }

    func performCloseAllTabs() {
        let toClose = activeTabs
        for t in toClose {
            t.tearDown()
        }
        activeTabs.removeAll()
        selectedTabId = nil
        isBroadcastActive = false
        isBroadcastBarVisible = false
        includedBroadcastTabIDs.removeAll()
    }
    
    public func selectNextTab() {
        guard activeTabs.count > 1 else { return }
        let curIdx = activeTabs.firstIndex(where: { $0.id == selectedTabId }) ?? 0
        let nextIdx = (curIdx + 1) % activeTabs.count
        selectedTabId = activeTabs[nextIdx].id
    }
    
    public func selectPreviousTab() {
        guard activeTabs.count > 1 else { return }
        let curIdx = activeTabs.firstIndex(where: { $0.id == selectedTabId }) ?? 0
        let prevIdx = (curIdx - 1 + activeTabs.count) % activeTabs.count
        selectedTabId = activeTabs[prevIdx].id
    }
}
