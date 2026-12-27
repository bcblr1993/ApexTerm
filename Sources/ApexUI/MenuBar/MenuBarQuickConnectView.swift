import SwiftUI
import AppKit
import ApexCore
import ApexSSH

/// Native macOS Menu Bar Extra window content providing instant host search,
/// 1-click SSH & local terminal launch, SSH tunnel toggles, and cloud sync control.
public struct MenuBarQuickConnectView: View {
    @ObservedObject private var store: SessionStore
    @ObservedObject private var tunnelManager: SSHTunnelManager
    @ObservedObject private var syncManager: iCloudSyncManager
    @ObservedObject private var lockManager: AppLockManager
    @ObservedObject private var settings: AppSettings
    @Environment(\.openSettings) private var openSettings

    public let onShowMainWindow: () -> Void

    @State private var searchQuery: String = ""
    @State private var tunnelErrorMessage: String?
    @State private var isManualSyncing: Bool = false
    @State private var hoveredSessionID: UUID?

    public init(
        store: SessionStore = .shared,
        tunnelManager: SSHTunnelManager = .shared,
        syncManager: iCloudSyncManager = .shared,
        lockManager: AppLockManager = .shared,
        settings: AppSettings = .shared,
        onShowMainWindow: @escaping () -> Void
    ) {
        self.store = store
        self.tunnelManager = tunnelManager
        self.syncManager = syncManager
        self.lockManager = lockManager
        self.settings = settings
        self.onShowMainWindow = onShowMainWindow
    }

    private var categorizedSessions: (pinned: [Session], recent: [Session]) {
        MenuBarQuickConnectModel.categorizedQuickSessions(
            from: store.sessions,
            searchQuery: searchQuery,
            maxCount: MenuBarQuickConnectModel.defaultMaxQuickHosts
        )
    }

    private var orderedTunnels: [SSHTunnel] {
        MenuBarQuickConnectModel.orderedTunnels(
            tunnelManager.tunnels,
            states: tunnelManager.activeStates
        )
    }

    private var activeTunnelCount: Int {
        MenuBarQuickConnectModel.activeTunnelCount(
            tunnelManager.tunnels,
            states: tunnelManager.activeStates
        )
    }

    private var syncSummary: (text: String, isSyncing: Bool, isErrorOrWarning: Bool) {
        MenuBarQuickConnectModel.syncStatusSummary(
            sourceName: syncManager.activeSourceDisplayName,
            status: syncManager.syncStatus,
            lastSyncSummary: syncManager.lastSyncSummary,
            hasConflict: syncManager.hasConflict
        )
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
            Divider()

            if lockManager.isLocked {
                lockedContent
            } else {
                unlockedContent
            }

            Divider()
            footerActionsBar
        }
        .frame(width: 352)
        .background(ApexStyle.surface)
        .apexTheme()
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: ApexStyle.s2) {
            Image(systemName: "terminal.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(ApexStyle.accent)
                .frame(width: 26, height: 26)
                .background(ApexStyle.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))

            VStack(alignment: .leading, spacing: 1) {
                Text("AetherTerm")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(ApexStyle.primary)
                Text(headerSubtitle)
                    .font(.system(size: 10.5))
                    .foregroundColor(ApexStyle.secondary)
                    .lineLimit(1)
            }

            Spacer()

            if !lockManager.isLocked {
                ApexActionButton(
                    "新建本地终端",
                    icon: "laptopcomputer",
                    tint: ApexStyle.accent,
                    size: .small,
                    isProminent: true
                ) {
                    triggerNewLocalTerminal()
                }
                .accessibilityIdentifier("menubar.newLocalTerminalButton")
            }
        }
        .padding(.horizontal, ApexStyle.s3)
        .padding(.vertical, 10)
    }

    private var headerSubtitle: String {
        if lockManager.isLocked {
            return "应用已锁定 · 请先解锁主窗口"
        }
        let hostCount = store.sessions.filter { !$0.isLocal }.count
        if activeTunnelCount > 0 {
            return "\(hostCount) 台主机 · \(activeTunnelCount) 条隧道运行中"
        }
        return "\(hostCount) 台已存主机 · 菜单栏快捷连接"
    }

    // MARK: - Locked State (Zero Sensitive Info Leak)

    private var lockedContent: some View {
        VStack(spacing: ApexStyle.s3) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 28))
                .foregroundColor(ApexStyle.accent)

            VStack(spacing: 4) {
                Text("AetherTerm 已锁定")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(ApexStyle.primary)
                Text("解锁后可从菜单栏快速连接主机与控制 SSH 隧道。")
                    .font(.system(size: 11))
                    .foregroundColor(ApexStyle.secondary)
                    .multilineTextAlignment(.center)
            }

            ApexActionButton(
                "显示并解锁主窗口",
                icon: "lock.open.fill",
                tint: ApexStyle.accent,
                size: .regular,
                isProminent: true
            ) {
                activateAndShowMainWindow()
            }
        }
        .padding(ApexStyle.s4)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Unlocked Content

    private var unlockedContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Instant Search Field
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(ApexStyle.secondary)

                TextField("搜索主机、IP、分组或标签…", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .onSubmit {
                        let split = categorizedSessions
                        if let first = split.pinned.first ?? split.recent.first {
                            triggerConnect(first)
                        }
                    }
                    .accessibilityIdentifier("menubar.searchField")

                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundColor(ApexStyle.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
            .overlay(
                RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                    .stroke(ApexStyle.border.opacity(0.75), lineWidth: 0.75)
            )
            .padding(.horizontal, ApexStyle.s3)
            .padding(.top, 10)
            .padding(.bottom, 8)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 10) {
                    quickHostsSection

                    if !orderedTunnels.isEmpty {
                        Divider()
                        tunnelsSection
                    }

                    Divider()
                    cloudSyncSection
                }
                .padding(.horizontal, ApexStyle.s3)
                .padding(.bottom, 10)
            }
            .frame(maxHeight: 380)
        }
    }

    // MARK: - Hosts Section

    @ViewBuilder
    private var quickHostsSection: some View {
        let split = categorizedSessions
        if split.pinned.isEmpty && split.recent.isEmpty {
            VStack(spacing: 4) {
                Text(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "暂无已保存的 SSH 主机" : "未找到匹配的主机")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(ApexStyle.secondary)
                if searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("可在主窗口侧边栏新建或导入 ~/.ssh/config 主机。")
                        .font(.system(size: 10.5))
                        .foregroundColor(ApexStyle.secondary.opacity(0.85))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
        } else {
            if !split.pinned.isEmpty {
                sectionHeader("置顶收藏", icon: "pin.fill")
                VStack(spacing: 3) {
                    ForEach(split.pinned) { session in
                        hostRow(session)
                    }
                }
            }

            if !split.recent.isEmpty {
                sectionHeader(split.pinned.isEmpty ? "快捷连接" : "最近与常用主机", icon: "clock.arrow.circlepath")
                VStack(spacing: 3) {
                    ForEach(split.recent) { session in
                        hostRow(session)
                    }
                }
            }
        }
    }

    private func sectionHeader(_ title: String, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundColor(ApexStyle.secondary)
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(ApexStyle.secondary)
            Spacer()
        }
        .padding(.top, 2)
    }

    private func hostRow(_ session: Session) -> some View {
        let isHovered = hoveredSessionID == session.id
        let dotColor = session.colorHex.flatMap { Color(hex: $0) } ?? ApexStyle.accent
        let endpoint = session.port == 22
            ? "\(session.username)@\(session.host)"
            : "\(session.username)@\(session.host):\(session.port)"

        return Button {
            triggerConnect(session)
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)

                VStack(alignment: .leading, spacing: 1.5) {
                    HStack(spacing: 5) {
                        Text(session.name)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(ApexStyle.primary)
                            .lineLimit(1)

                        if let tier = session.environmentTier {
                            let tierColor = Color(hex: tier.colorHex) ?? ApexStyle.warning
                            Text(tier.badgeText)
                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                .foregroundColor(tierColor)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(tierColor.opacity(0.14), in: Capsule())
                        }

                        if let folder = session.folder?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !folder.isEmpty {
                            Text(folder)
                                .font(.system(size: 9.5))
                                .foregroundColor(ApexStyle.secondary)
                                .lineLimit(1)
                        }
                    }

                    Text(endpoint)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(ApexStyle.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                Image(systemName: "arrow.up.right.square")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(isHovered ? ApexStyle.accent : ApexStyle.secondary.opacity(0.65))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                    .fill(isHovered ? ApexStyle.accent.opacity(0.11) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredSessionID = hovering ? session.id : (hoveredSessionID == session.id ? nil : hoveredSessionID)
        }
        .accessibilityIdentifier("menubar.host.\(session.id.uuidString)")
    }

    // MARK: - SSH Tunnels Section

    private var tunnelsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionHeader("SSH 端口转发 (\(activeTunnelCount)/\(orderedTunnels.count))", icon: "arrow.triangle.swap")
                Spacer()
            }

            if let err = tunnelErrorMessage {
                Text(err)
                    .font(.system(size: 10.5))
                    .foregroundColor(ApexStyle.error)
                    .lineLimit(2)
            }

            ForEach(orderedTunnels.prefix(5)) { tunnel in
                tunnelRow(tunnel)
            }
        }
    }

    private func tunnelRow(_ tunnel: SSHTunnel) -> some View {
        let state = tunnelManager.state(for: tunnel.id)
        let isRunning = state.canStop
        let dotColor: Color = {
            switch state {
            case .active: return ApexStyle.success
            case .starting: return ApexStyle.warning
            case .failed: return ApexStyle.error
            case .stopped: return ApexStyle.secondary.opacity(0.55)
            }
        }()

        return HStack(spacing: 8) {
            Circle()
                .fill(dotColor)
                .frame(width: 6.5, height: 6.5)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(tunnel.name)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(ApexStyle.primary)
                        .lineLimit(1)
                    Text(tunnel.type.shortLabel)
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundColor(ApexStyle.accent)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 0.5)
                        .background(ApexStyle.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                }
                Text(tunnel.openSSHSpecifier)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(ApexStyle.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            ApexActionButton(
                isRunning ? "停止" : "启动",
                icon: isRunning ? "stop.fill" : "play.fill",
                tint: isRunning ? ApexStyle.error : ApexStyle.accent,
                size: .small
            ) {
                toggleTunnel(tunnel)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(ApexStyle.subtleSurface.opacity(0.7), in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
    }

    // MARK: - Cloud Sync Section

    private var cloudSyncSection: some View {
        let info = syncSummary
        return HStack(spacing: 8) {
            Image(systemName: syncManager.sourceConfiguration.sourceType.iconName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(info.isErrorOrWarning ? ApexStyle.warning : ApexStyle.accent)

            Text(info.text)
                .font(.system(size: 11))
                .foregroundColor(info.isErrorOrWarning ? ApexStyle.warning : ApexStyle.secondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            ApexActionButton(
                "立即同步",
                icon: "arrow.triangle.2.circlepath",
                tint: ApexStyle.accent,
                size: .small,
                isLoading: isManualSyncing || info.isSyncing
            ) {
                triggerSyncNow()
            }
            .disabled(isManualSyncing || info.isSyncing)
            .accessibilityIdentifier("menubar.syncNowButton")
        }
        .padding(.top, 2)
    }

    // MARK: - Footer Bar

    private var footerActionsBar: some View {
        HStack(spacing: 6) {
            Button {
                activateAndShowMainWindow()
            } label: {
                Label("显示主窗口", systemImage: "macwindow")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.borderless)
            .foregroundColor(ApexStyle.primary)
            .accessibilityIdentifier("menubar.showMainWindowButton")

            Spacer()

            Button {
                openPreferences()
            } label: {
                Label("偏好设置…", systemImage: "gearshape")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.borderless)
            .foregroundColor(ApexStyle.secondary)
            .disabled(lockManager.isLocked)
            .accessibilityIdentifier("menubar.preferencesButton")

            Divider()
                .frame(height: 12)

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Label("退出", systemImage: "power")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.borderless)
            .foregroundColor(ApexStyle.secondary)
            .accessibilityIdentifier("menubar.quitButton")
        }
        .padding(.horizontal, ApexStyle.s3)
        .padding(.vertical, 9)
        .background(ApexStyle.subtleSurface.opacity(0.55))
    }

    // MARK: - Actions

    private func activateAndShowMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        onShowMainWindow()
    }

    private func triggerConnect(_ session: Session) {
        activateAndShowMainWindow()
        guard !lockManager.isLocked else { return }
        let requestID = MenuBarQuickConnectDispatcher.shared.enqueueConnectSession(session)
        NotificationCenter.default.post(
            name: .aetherTermMenuBarConnectSession,
            object: session,
            userInfo: [MenuBarQuickConnectDispatcher.requestIDUserInfoKey: requestID]
        )
    }

    private func triggerNewLocalTerminal() {
        activateAndShowMainWindow()
        guard !lockManager.isLocked else { return }
        let requestID = MenuBarQuickConnectDispatcher.shared.enqueueNewLocalTerminal()
        NotificationCenter.default.post(
            name: .aetherTermMenuBarNewLocalTerminal,
            object: nil,
            userInfo: [MenuBarQuickConnectDispatcher.requestIDUserInfoKey: requestID]
        )
    }

    private func openPreferences() {
        guard !lockManager.isLocked else {
            activateAndShowMainWindow()
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        openSettings()
    }

    private func triggerSyncNow() {
        guard !lockManager.isLocked else { return }
        isManualSyncing = true
        Task { @MainActor in
            _ = try? await syncManager.syncNow()
            isManualSyncing = false
        }
    }

    private func toggleTunnel(_ tunnel: SSHTunnel) {
        let state = tunnelManager.state(for: tunnel.id)
        if state.canStop {
            tunnelManager.stopTunnel(id: tunnel.id)
            tunnelErrorMessage = nil
            return
        }
        guard let session = store.sessions.first(where: { $0.id == tunnel.sessionId }) else {
            tunnelErrorMessage = "未找到隧道关联的主机会话"
            return
        }
        Task { @MainActor in
            let pw = await SSHTunnelManager.resolveSecret(for: session)
            let keyPath = session.privateKeyPath
            let sshpassPath = (SSHClientFactory.makeClient(for: session) as? NativeSSHSession)?.sshpassExecutablePath
            let jumpChain = SSHArgumentBuilder.resolveJumpChain(for: session, availableSessions: store.sessions).hops
            do {
                try tunnelManager.startTunnel(
                    id: tunnel.id,
                    session: session,
                    password: pw,
                    privateKeyPath: keyPath,
                    sshpassPath: sshpassPath,
                    jumpChain: jumpChain
                )
                tunnelErrorMessage = nil
            } catch {
                tunnelErrorMessage = error.localizedDescription
            }
        }
    }
}
