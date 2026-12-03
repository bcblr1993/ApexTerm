import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ApexCore

/// Smart filter presets for the session sidebar.
public enum SidebarSmartFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case pinned = "置顶"
    case recent = "最近"
    case online = "在线"
    case prod = "PROD"
    case staging = "STAGING"
    case dev = "DEV"

    public static let primaryFilters: [SidebarSmartFilter] = [.all, .pinned, .recent, .online]
    public static let environmentFilters: [SidebarSmartFilter] = [.prod, .staging, .dev]

    public var id: String { rawValue }

    public var isEnvironmentFilter: Bool {
        Self.environmentFilters.contains(self)
    }

    var shortLabel: String {
        switch self {
        case .prod: return "PROD"
        case .staging: return "STG"
        case .dev: return "DEV"
        default: return rawValue
        }
    }

    @MainActor
    var tintColor: Color {
        switch self {
        case .prod: return ApexStyle.error
        case .staging: return ApexStyle.warning
        case .dev: return ApexStyle.accent
        default: return ApexStyle.accent
        }
    }
}

private struct GroupShareExportRequest: Identifiable {
    let id = UUID()
    let folder: String?
    let sessionIDs: Set<UUID>?
}

private struct GroupShareImportRequest: Identifiable {
    let id = UUID()
    let fileURL: URL?
}

/// Native macOS Sidebar with session tree, folders, tags, quick snippets, and full Chinese localization
public struct SidebarView: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @ObservedObject private var shareCoordinator = IncomingShareCoordinator.shared
    @ObservedObject private var lockManager = AppLockManager.shared
    @ObservedObject var store: SessionStore
    @Binding var selectedSession: Session?
    let onConnect: (Session) -> Void
    let onRunSnippet: ((Snippet) -> Void)?
    
    @State private var searchFilter = ""
    @State private var smartFilter: SidebarSmartFilter = .all
    @State private var hoveredSmartFilter: SidebarSmartFilter?
    @State private var quickConnectInput = ""
    @State private var quickConnectError: String?
    @FocusState private var isQuickConnectFocused: Bool
    @State private var liveConnectedSessionIDs: Set<UUID>
    @State private var showingAddSheet = false
    @State private var showingImportSheet = false
    @State private var exportRequest: GroupShareExportRequest?
    @State private var shareImportRequest: GroupShareImportRequest?
    @State private var isDropTargeted = false
    @State private var editingSession: Session?
    @State private var cloningSession: Session?
    @State private var sessionToDelete: Session?
    @State private var collapsedFolders: Set<String> = []
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    @State private var isToastSuccess = true

    /// Stable identity for the virtual local-terminal row in `List(selection:)`.
    public static let sidebarLocalRowID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    public static let focusQuickConnectNotification = Notification.Name("ApexTermFocusQuickConnect")
    public static let connectedSessionsChangedNotification = Notification.Name("ApexTermConnectedSessionsChanged")
    
    public init(
        store: SessionStore,
        selectedSession: Binding<Session?>,
        onConnect: @escaping (Session) -> Void,
        onRunSnippet: ((Snippet) -> Void)? = nil,
        initialConnectedSessionIDs: Set<UUID> = []
    ) {
        self.store = store
        self._selectedSession = selectedSession
        self.onConnect = onConnect
        self.onRunSnippet = onRunSnippet
        self._liveConnectedSessionIDs = State(initialValue: initialConnectedSessionIDs)
    }
    
    public var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("会话")
                    .font(.headline)
                    .fontWeight(.bold)
                    .foregroundColor(ApexStyle.primary)
                Spacer()
                Text("\(store.sessions.count) 台主机")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(ApexStyle.secondary)
            }
            .padding(.horizontal, ApexStyle.s4)
            .padding(.top, ApexStyle.s3)
            .padding(.bottom, ApexStyle.sRow)

            HStack(spacing: ApexStyle.sCompact) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundColor(ApexStyle.secondary)
                    TextField(L10n.searchPlaceholder, text: $searchFilter)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                        .accessibilityLabel(L10n.searchPlaceholder)
                    if !searchFilter.isEmpty {
                        ApexIconButton(
                            icon: "xmark.circle.fill",
                            label: "清空搜索",
                            size: 16,
                            iconSize: 10
                        ) {
                            searchFilter = ""
                        }
                    }
                }
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
                .overlay(
                    RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                        .stroke(ApexStyle.border.opacity(0.7), lineWidth: 0.75)
                )
                
                Menu {
                    Button {
                        shareImportRequest = GroupShareImportRequest(fileURL: nil)
                    } label: {
                        Label("导入连接分享包 (.aetherpack / .json)...", systemImage: "shippingbox")
                    }

                    Button {
                        showingImportSheet = true
                    } label: {
                        Label("从 ~/.ssh/config 导入主机...", systemImage: "doc.text")
                    }

                    Divider()

                    Button {
                        exportRequest = GroupShareExportRequest(folder: nil, sessionIDs: nil)
                    } label: {
                        Label("导出连接分组 (.aetherpack)...", systemImage: "square.and.arrow.up")
                    }
                    .disabled(!store.sessions.contains(where: { !$0.isLocal }))
                } label: {
                    ApexMenuTrigger(
                        icon: "square.and.arrow.down",
                        label: "导入与导出连接",
                        size: 24,
                        iconSize: 11
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("导入或导出连接分组")
                .accessibilityLabel("导入与导出连接")
                
                ApexIconButton(
                    icon: "plus",
                    label: L10n.addSessionHelp,
                    size: 24,
                    iconSize: 11,
                    tint: ApexStyle.accent
                ) {
                    showingAddSheet = true
                }
            }
            .padding(.horizontal, ApexStyle.s4)
            .padding(.bottom, ApexStyle.s2)

            quickConnectBar
                .padding(.horizontal, ApexStyle.s4)
                .padding(.bottom, ApexStyle.s2)

            smartFilterBar
                .padding(.horizontal, ApexStyle.s4)
                .padding(.bottom, ApexStyle.s2)
            
            Divider()
                .padding(.horizontal, ApexStyle.s4)
                .padding(.bottom, ApexStyle.s1)
            
            if store.sessions.isEmpty && searchFilter.isEmpty && smartFilter == .all {
                VStack(spacing: 16) {
                    Spacer()
                    Image(systemName: "server.rack")
                        .font(.system(size: 38))
                        .foregroundStyle(.tertiary)
                    
                    VStack(spacing: 6) {
                        Text(L10n.emptySessionTitle)
                            .font(.headline)
                            .foregroundColor(ApexStyle.primary)
                        
                        Text(L10n.emptySessionSubtitle)
                            .font(.subheadline)
                            .foregroundStyle(ApexStyle.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, ApexStyle.s4)
                    }
                    
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            emptyStateButtons
                        }
                        VStack(spacing: 8) {
                            emptyStateButtons
                        }
                    }
                    .padding(.horizontal, ApexStyle.s4)
                    
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // Session tree
                let matchesLocalRow = smartFilter == .all && (searchFilter.isEmpty || "本地终端".localizedCaseInsensitiveContains(searchFilter) || "local".localizedCaseInsensitiveContains(searchFilter))
                let hasAnyMatchingRemote = !groupedFolders.isEmpty
                List(selection: selectedSessionID) {
                    if matchesLocalRow {
                        Section(header: Label("本地环境", systemImage: "laptopcomputer").font(.caption).fontWeight(.semibold)) {
                            let local = Session.local(id: Self.sidebarLocalRowID)
                            SessionRow(
                                session: local,
                                isSelected: selectedSession?.id == local.id,
                                onConnect: { onConnect(Session.local()) }
                            )
                            .tag(local.id)
                            .simultaneousGesture(
                                TapGesture(count: 2).onEnded {
                                    selectedSession = local
                                    onConnect(Session.local())
                                }
                            )
                        }
                    }
                    
                    Section(header: Label(L10n.sessionsHeader, systemImage: "server.rack").font(.caption).fontWeight(.semibold)) {
                        ForEach(groupedFolders, id: \.self) { folder in
                            DisclosureGroup(
                                isExpanded: Binding(
                                    get: { !collapsedFolders.contains(folder) || !searchFilter.isEmpty || smartFilter != .all },
                                    set: { expanded in
                                        if expanded { collapsedFolders.remove(folder) }
                                        else { collapsedFolders.insert(folder) }
                                    }
                                ),
                                content: {
                                    ForEach(sessionsInFolder(folder)) { session in
                                        let rowSelected = selectedSession?.id == session.id
                                        SessionRow(
                                            session: session,
                                            isSelected: rowSelected,
                                            isOnline: liveConnectedSessionIDs.contains(session.id),
                                            onConnect: { onConnect(session) }
                                        )
                                        .fontWeight(rowSelected ? .semibold : .regular)
                                        .tag(session.id)
                                        .simultaneousGesture(
                                            TapGesture(count: 2).onEnded {
                                                selectedSession = session
                                                onConnect(session)
                                            }
                                        )
                                        .contextMenu {
                                            Button(L10n.connectAction) {
                                                onConnect(session)
                                            }
                                            Button(session.isPinned ? "取消置顶" : "置顶会话") {
                                                store.togglePin(sessionID: session.id)
                                            }
                                            Button(L10n.editSessionAction) {
                                                editingSession = session
                                            }
                                            Divider()
                                            Button(L10n.copySessionInfoAction) {
                                                copySessionInfo(session)
                                            }
                                            Button(L10n.cloneSessionAction) {
                                                cloningSession = session
                                            }
                                            Button("导出此会话...") {
                                                exportRequest = GroupShareExportRequest(folder: Self.normalizedFolder(of: session), sessionIDs: [session.id])
                                            }
                                            Divider()
                                            Button(L10n.deleteSessionAction, role: .destructive) {
                                                sessionToDelete = session
                                            }
                                        }
                                    }
                                },
                                label: {
                                    HStack {
                                        Image(systemName: folderIcon(for: folder))
                                            .foregroundColor(ApexStyle.secondary)
                                        Text(folder)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundColor(ApexStyle.primary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Spacer(minLength: ApexStyle.s1)
                                        Text("\(sessionsInFolder(folder).count)")
                                            .font(.system(size: 10, weight: .medium))
                                            .monospacedDigit()
                                            .foregroundColor(ApexStyle.secondary)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(ApexStyle.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: ApexStyle.badgeRadius))
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                    .contentShape(Rectangle())
                                    .contextMenu {
                                        Button("向该分组批量执行 / 分发...") {
                                            let targetIDs = sessionsInFolder(folder)
                                                .filter { !$0.isLocal }
                                                .map(\.id)
                                            CommandPaletteItem.postOpenBatchOperations(sessionIDs: targetIDs, folder: folder)
                                        }
                                        .disabled(sessionsInFolder(folder).allSatisfy { $0.isLocal })

                                        Divider()

                                        Button("导出该分组...") {
                                            exportRequest = GroupShareExportRequest(folder: folder, sessionIDs: nil)
                                        }
                                        .disabled(sessionsInFolder(folder).isEmpty)

                                        Button("导出为 OpenSSH Config...") {
                                            exportFolderOpenSSHConfig(folder)
                                        }
                                        .disabled(sessionsInFolder(folder).isEmpty)
                                    }
                                }
                            )
                        }
                    }

                    if (!searchFilter.isEmpty || smartFilter != .all) && !matchesLocalRow && !hasAnyMatchingRemote {
                        ContentUnavailableView("未找到匹配会话", systemImage: "magnifyingglass",
                                               description: Text("尝试切换筛选标签、检查主机名称或清空搜索重试。"))
                    }
                }
                .listStyle(.sidebar)
                .foregroundStyle(Color.primary)
                .tint(ApexStyle.buttonAccent)
            }
        }
        .sheet(isPresented: $showingAddSheet) {
            SessionEditModal(session: nil) { newSession in
                store.addSession(newSession)
            }
            .apexTheme()
        }
        .sheet(isPresented: $showingImportSheet) {
            SSHConfigImportSheet(store: store)
                .apexTheme()
        }
        .sheet(item: $exportRequest) { request in
            GroupShareExportSheet(
                store: store,
                initialFolder: request.folder,
                initialSessionIDs: request.sessionIDs
            ) { summary in
                showToast(summary, isSuccess: true)
            }
            .id(request.id)
            .apexTheme()
        }
        .sheet(item: $shareImportRequest) { request in
            GroupShareImportSheet(
                store: store,
                initialFileURL: request.fileURL
            ) { result in
                collapsedFolders.subtract(result.importedFolderNames)
                showToast(result.summaryText, isSuccess: true)
            }
            .id(request.id)
            .apexTheme()
        }
        .sheet(item: $editingSession) { session in
            SessionEditModal(session: session) { updated in
                store.updateSession(updated)
            }
            .apexTheme()
        }
        .sheet(item: $cloningSession) { sourceSession in
            SessionEditModal(session: sourceSession, isCloning: true) { clonedSession in
                store.addSession(clonedSession)
                selectedSession = clonedSession
                showToast("已克隆会话：\(clonedSession.name)", isSuccess: true)
            }
            .apexTheme()
        }
        .confirmationDialog("删除会话？", isPresented: Binding(
            get: { sessionToDelete != nil },
            set: { if !$0 { sessionToDelete = nil } }
        )) {
            Button("删除 \(sessionToDelete?.name ?? "会话")", role: .destructive) {
                if let sessionToDelete {
                    store.deleteSession(id: sessionToDelete.id)
                    if selectedSession?.id == sessionToDelete.id { selectedSession = nil }
                }
                sessionToDelete = nil
            }
        } message: {
            Text("删除后无法从应用内恢复。")
        }
        .overlay(alignment: .bottom) {
            if let toast = toastMessage {
                HStack(spacing: 8) {
                    Image(systemName: isToastSuccess ? "checkmark.circle.fill" : "info.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(isToastSuccess ? ApexStyle.success : ApexStyle.warning)
                    Text(toast)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(ApexStyle.primary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .apexGlassCard(cornerRadius: 14, material: .regularMaterial, borderColor: ApexStyle.border.opacity(0.55), shadowRadius: 8)
                .padding(.bottom, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .allowsHitTesting(false)
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: toastMessage)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: ApexStyle.radius)
                    .strokeBorder(ApexStyle.accent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(ApexStyle.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: ApexStyle.radius))
                    .overlay(alignment: .bottom) {
                        Text("释放以导入 .aetherpack 连接分享包")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(ApexStyle.accent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .apexGlassCard(cornerRadius: 12, material: .regularMaterial, shadowRadius: 4)
                            .padding(.bottom, 16)
                    }
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleSidebarDrop(providers: providers)
        }
        .task {
            if !lockManager.isLocked, let pendingURL = shareCoordinator.consumePendingImportURL() {
                shareImportRequest = GroupShareImportRequest(fileURL: pendingURL)
            }
        }
        .onChange(of: lockManager.isLocked) { _, isLocked in
            if isLocked {
                showingAddSheet = false
                showingImportSheet = false
                exportRequest = nil
                shareImportRequest = nil
                editingSession = nil
                cloningSession = nil
                sessionToDelete = nil
            } else if let pendingURL = shareCoordinator.consumePendingImportURL() {
                shareImportRequest = GroupShareImportRequest(fileURL: pendingURL)
            }
        }
        .onChange(of: shareCoordinator.openImportTrigger) { _, _ in
            guard !lockManager.isLocked else { return }
            let url = shareCoordinator.consumePendingImportURL()
            shareImportRequest = GroupShareImportRequest(fileURL: url)
        }
        .onChange(of: shareCoordinator.openExportTrigger) { _, _ in
            guard !lockManager.isLocked else { return }
            exportRequest = GroupShareExportRequest(folder: nil, sessionIDs: nil)
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.focusQuickConnectNotification)) { _ in
            guard !lockManager.isLocked else { return }
            isQuickConnectFocused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.connectedSessionsChangedNotification)) { notif in
            if let ids = notif.userInfo?["sessionIDs"] as? Set<UUID> {
                liveConnectedSessionIDs = ids
            }
        }
    }

    // MARK: - Group Share Helpers

    private func handleSidebarDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let resolvedURL: URL?
            if let data = item as? Data {
                resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
            } else if let url = item as? URL {
                resolvedURL = url
            } else {
                resolvedURL = nil
            }
            guard let fileURL = resolvedURL, SessionBundleExporter.isSupportedShareFileURL(fileURL) else {
                return
            }
            Task { @MainActor in
                shareImportRequest = GroupShareImportRequest(fileURL: fileURL)
            }
        }
        return true
    }

    private func exportFolderOpenSSHConfig(_ folder: String) {
        let groupSessions = sessionsInFolder(folder)
        guard !groupSessions.isEmpty else { return }

        let savePanel = NSSavePanel()
        savePanel.nameFieldStringValue = "\(folder)-ssh_config"
        savePanel.prompt = "导出 OpenSSH Config"
        if savePanel.runModal() == .OK, let url = savePanel.url {
            do {
                let text = SessionBundleExporter.generateOpenSSHConfig(from: groupSessions)
                try text.write(to: url, atomically: true, encoding: .utf8)
                showToast("已导出分组 [\(folder)] 的 OpenSSH Config", isSuccess: true)
            } catch {
                showToast("导出失败：\(error.localizedDescription)", isSuccess: false)
            }
        }
    }

    // MARK: - Credential & Info Copy Actions

    private func copySessionInfo(_ session: Session) {
        Task {
            let secret = await SessionCopyHelper.resolveSecret(for: session)
            if let secret, !secret.isEmpty, AppLockManager.shared.requireAuthForSensitiveActions {
                let authorized = await AppLockManager.shared.authorizeSensitiveAction(
                    reason: "验证身份以复制包含密码或私钥口令的会话信息"
                )
                guard authorized else {
                    await MainActor.run {
                        showToast(AppLockManager.shared.lastErrorMessage ?? "未通过身份验证，已取消复制会话信息", isSuccess: false)
                    }
                    return
                }
            }
            let formatted = SessionCopyHelper.formatSessionInfo(session: session, password: secret)
            await MainActor.run {
                if let secret, !secret.isEmpty {
                    SensitivePasteboardHelper.shared.copySecret(formatted)
                } else {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(formatted, forType: .string)
                }
                showToast(L10n.copiedSessionInfoToast, isSuccess: true)
            }
        }
    }

    private func showToast(_ message: String, isSuccess: Bool = true) {
        let token = UUID()
        toastToken = token
        toastMessage = message
        isToastSuccess = isSuccess
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if self.toastToken == token {
                withAnimation(.easeOut(duration: 0.2)) {
                    self.toastMessage = nil
                }
            }
        }
    }

    private var selectedSessionID: Binding<UUID?> {
        Binding(
            get: { selectedSession?.id },
            set: { id in
                if id == Self.sidebarLocalRowID {
                    selectedSession = Session.local(id: Self.sidebarLocalRowID)
                } else {
                    selectedSession = store.sessions.first(where: { $0.id == id })
                }
            }
        )
    }
    
    private var groupedFolders: [String] {
        Self.folderNames(
            sessions: store.sessions,
            extraFolders: store.folders,
            searchFilter: searchFilter,
            smartFilter: smartFilter,
            connectedSessionIDs: liveConnectedSessionIDs
        )
    }
    
    private func sessionsInFolder(_ folder: String) -> [Session] {
        Self.sessions(
            in: folder,
            from: store.sessions,
            searchFilter: searchFilter,
            smartFilter: smartFilter,
            connectedSessionIDs: liveConnectedSessionIDs
        )
    }

    // MARK: - Quick Connect & Smart Filters

    @ViewBuilder
    private var quickConnectBar: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: "bolt.horizontal.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(ApexStyle.accent)
                    .accessibilityHidden(true)

                TextField("快速直连 user@host[:port]", text: $quickConnectInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, design: .monospaced))
                    .focused($isQuickConnectFocused)
                    .accessibilityLabel("快速直连 SSH 输入框")
                    .onChange(of: quickConnectInput) { _, _ in
                        quickConnectError = nil
                    }
                    .onSubmit {
                        triggerQuickConnect()
                    }

                if !quickConnectInput.isEmpty {
                    ApexIconButton(
                        icon: "xmark.circle.fill",
                        label: "清空快速直连输入",
                        size: 16,
                        iconSize: 10
                    ) {
                        quickConnectInput = ""
                        quickConnectError = nil
                    }
                }

                ApexIconButton(
                    icon: "arrow.right.circle.fill",
                    label: "快速直连",
                    size: 20,
                    iconSize: 12,
                    tint: ApexStyle.accent
                ) {
                    triggerQuickConnect()
                }
                .disabled(quickConnectInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 7)
            .frame(height: 24)
            .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
            .overlay(
                RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                    .stroke(
                        quickConnectError != nil
                            ? ApexStyle.error.opacity(0.75)
                            : (isQuickConnectFocused ? ApexStyle.accent.opacity(0.6) : ApexStyle.border.opacity(0.7)),
                        lineWidth: 0.75
                    )
            )

            if let err = quickConnectError {
                Text(err)
                    .font(.system(size: 10))
                    .foregroundColor(ApexStyle.error)
                    .lineLimit(2)
            }
        }
    }

    @ViewBuilder
    private var smartFilterBar: some View {
        HStack(spacing: ApexStyle.sCompact) {
            HStack(spacing: 2) {
                ForEach(SidebarSmartFilter.primaryFilters) { filter in
                    let isSelected = smartFilter == filter
                    let isHovered = hoveredSmartFilter == filter
                    let filterCount = countForSmartFilter(filter)
                    Button {
                        withAnimation(ApexStyle.springSnappy) {
                            smartFilter = filter
                        }
                    } label: {
                        HStack(spacing: 3) {
                            if filter == .online, (filterCount ?? 0) > 0 {
                                Circle()
                                    .fill(ApexStyle.success)
                                    .frame(width: 5, height: 5)
                            }
                            Text(filter.rawValue)
                                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .background(
                            RoundedRectangle(cornerRadius: max(4, ApexStyle.controlRadius - 2))
                                .fill(
                                    isSelected
                                        ? ApexStyle.accent.opacity(0.16)
                                        : (isHovered ? ApexStyle.primary.opacity(0.06) : Color.clear)
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: max(4, ApexStyle.controlRadius - 2))
                                .stroke(isSelected ? ApexStyle.accent.opacity(0.35) : Color.clear, lineWidth: 0.75)
                        )
                        .foregroundColor(
                            isSelected
                                ? ApexStyle.accent
                                : (isHovered ? ApexStyle.primary : ApexStyle.secondary)
                        )
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        hoveredSmartFilter = hovering ? filter : (hoveredSmartFilter == filter ? nil : hoveredSmartFilter)
                    }
                    .help(filterCount.map { "\(filter.rawValue) (\($0))" } ?? filter.rawValue)
                    .accessibilityLabel("筛选会话：\(filter.rawValue)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(2)
            .frame(maxWidth: .infinity)
            .frame(height: 24)
            .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
            .overlay(
                RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                    .stroke(ApexStyle.border.opacity(0.7), lineWidth: 0.75)
            )

            Menu {
                Button {
                    withAnimation(ApexStyle.springSnappy) {
                        if smartFilter.isEnvironmentFilter {
                            smartFilter = .all
                        }
                    }
                } label: {
                    HStack {
                        Text("全部环境")
                        if !smartFilter.isEnvironmentFilter {
                            Image(systemName: "checkmark")
                        }
                    }
                }

                Divider()

                ForEach(SidebarSmartFilter.environmentFilters) { envFilter in
                    let envCount = countForSmartFilter(envFilter)
                    Button {
                        withAnimation(ApexStyle.springSnappy) {
                            smartFilter = envFilter
                        }
                    } label: {
                        HStack {
                            if smartFilter == envFilter {
                                Image(systemName: "checkmark")
                            }
                            Text(envCount.map { "\(envFilter.rawValue) (\($0))" } ?? envFilter.rawValue)
                        }
                    }
                }
            } label: {
                let isEnvActive = smartFilter.isEnvironmentFilter
                let activeTint = smartFilter.tintColor
                HStack(spacing: 3) {
                    if isEnvActive {
                        Circle()
                            .fill(activeTint)
                            .frame(width: 5, height: 5)
                        Text(smartFilter.shortLabel)
                            .font(.system(size: 10.5, weight: .semibold))
                            .lineLimit(1)
                    } else {
                        Image(systemName: "line.3.horizontal.decrease")
                            .font(.system(size: 9.5, weight: .medium))
                        Text("环境")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7.5, weight: .semibold))
                        .opacity(0.75)
                }
                .foregroundColor(isEnvActive ? activeTint : ApexStyle.secondary)
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                        .fill(isEnvActive ? activeTint.opacity(0.14) : ApexStyle.subtleSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                        .stroke(isEnvActive ? activeTint.opacity(0.45) : ApexStyle.border.opacity(0.7), lineWidth: 0.75)
                )
                .contentShape(RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: true, vertical: false)
            .help("按环境等级筛选 (PROD / STAGING / DEV)")
            .accessibilityLabel("按环境筛选会话")
        }
        .frame(height: 24)
    }

    private func countForSmartFilter(_ filter: SidebarSmartFilter) -> Int? {
        switch filter {
        case .all:
            return nil
        case .pinned, .recent, .online, .prod, .staging, .dev:
            let count = store.sessions.filter {
                Self.matchesSmartFilter($0, filter: filter, connectedSessionIDs: liveConnectedSessionIDs)
            }.count
            return count > 0 ? count : nil
        }
    }

    private func triggerQuickConnect() {
        let trimmed = quickConnectInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let session = Self.buildQuickConnectSession(from: trimmed) else {
            quickConnectError = "格式无效，请使用 user@host[:port] 或 ssh [-p port] [-i key] user@host"
            return
        }
        quickConnectInput = ""
        quickConnectError = nil
        onConnect(session)
        showToast("正在直连 \(session.username)@\(session.host):\(session.port)", isSuccess: true)
    }

    public static func buildQuickConnectSession(from rawInput: String) -> Session? {
        SessionStore.parseQuickConnect(rawInput)?.toSession()
    }

    /// Blank or padded folder names group under the same trimmed key the tree renders.
    public static func normalizedFolder(of session: Session) -> String {
        let trimmed = (session.folder ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L10n.generalFolder : trimmed
    }

    public static func matchesSearch(_ session: Session, filter: String) -> Bool {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return session.name.localizedCaseInsensitiveContains(query) ||
            session.host.localizedCaseInsensitiveContains(query) ||
            session.tags.contains(where: { $0.localizedCaseInsensitiveContains(query) }) ||
            (session.environmentTier?.badgeText.localizedCaseInsensitiveContains(query) == true)
    }

    public static func matchesSmartFilter(
        _ session: Session,
        filter: SidebarSmartFilter,
        connectedSessionIDs: Set<UUID> = []
    ) -> Bool {
        switch filter {
        case .all:
            return true
        case .pinned:
            return session.isPinned
        case .recent:
            return session.lastConnectedAt != nil
        case .online:
            return connectedSessionIDs.contains(session.id)
        case .prod:
            return session.environmentTier == .prod
        case .staging:
            return session.environmentTier == .staging
        case .dev:
            return session.environmentTier == .dev
        }
    }

    public static func sortedSessions(
        _ sessions: [Session],
        filter: SidebarSmartFilter = .all,
        connectedSessionIDs: Set<UUID> = []
    ) -> [Session] {
        sessions.enumerated().sorted { lhs, rhs in
            if lhs.element.isPinned != rhs.element.isPinned {
                return lhs.element.isPinned && !rhs.element.isPinned
            }
            if filter == .recent {
                let lDate = lhs.element.lastConnectedAt ?? .distantPast
                let rDate = rhs.element.lastConnectedAt ?? .distantPast
                if lDate != rDate {
                    return lDate > rDate
                }
            }
            let lOnline = connectedSessionIDs.contains(lhs.element.id)
            let rOnline = connectedSessionIDs.contains(rhs.element.id)
            if lOnline != rOnline {
                return lOnline && !rOnline
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// While searching, folders without a matching session are hidden instead of rendering empty groups.
    public static func folderNames(sessions: [Session], extraFolders: [String], searchFilter: String) -> [String] {
        folderNames(sessions: sessions, extraFolders: extraFolders, searchFilter: searchFilter, smartFilter: .all, connectedSessionIDs: [])
    }

    public static func folderNames(
        sessions: [Session],
        extraFolders: [String],
        searchFilter: String,
        smartFilter: SidebarSmartFilter,
        connectedSessionIDs: Set<UUID> = []
    ) -> [String] {
        let matching = sessions.filter {
            matchesSearch($0, filter: searchFilter) &&
                matchesSmartFilter($0, filter: smartFilter, connectedSessionIDs: connectedSessionIDs)
        }
        var set = Set(matching.map(normalizedFolder(of:)))
        if searchFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && smartFilter == .all {
            for f in extraFolders {
                let trimmed = f.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { set.insert(trimmed) }
            }
        }
        return Array(set).sorted()
    }

    public static func sessions(in folder: String, from sessions: [Session], searchFilter: String) -> [Session] {
        self.sessions(in: folder, from: sessions, searchFilter: searchFilter, smartFilter: .all, connectedSessionIDs: [])
    }

    public static func sessions(
        in folder: String,
        from sessions: [Session],
        searchFilter: String,
        smartFilter: SidebarSmartFilter,
        connectedSessionIDs: Set<UUID> = []
    ) -> [Session] {
        let filtered = sessions.filter {
            normalizedFolder(of: $0) == folder &&
                matchesSearch($0, filter: searchFilter) &&
                matchesSmartFilter($0, filter: smartFilter, connectedSessionIDs: connectedSessionIDs)
        }
        return sortedSessions(filtered, filter: smartFilter, connectedSessionIDs: connectedSessionIDs)
    }
    
    @ViewBuilder
    private var emptyStateButtons: some View {
        ApexActionButton(
            L10n.openLocalTerminal,
            icon: "laptopcomputer",
            tint: ApexStyle.secondary,
            size: .regular
        ) {
            onConnect(Session.local())
        }

        ApexActionButton(
            L10n.addFirstSessionButton,
            icon: "plus",
            tint: ApexStyle.accent,
            size: .regular,
            isProminent: true
        ) {
            showingAddSheet = true
        }
    }

    private func folderIcon(for folder: String) -> String {
        switch folder {
        case "生产环境", "Production": return "flame.fill"
        case "测试环境", "Staging": return "testtube.2"
        case "数据库", "Database": return "cylinder.split.1x2.fill"
        default: return "folder.fill"
        }
    }
}

struct SessionRow: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    let session: Session
    let isSelected: Bool
    var isOnline: Bool = false
    let onConnect: () -> Void
    
    @State private var isHovered = false
    
    private var dotColor: Color {
        if isOnline {
            return ApexStyle.success
        }
        return Color(hex: session.colorHex ?? (session.isLocal ? "#34C759" : "#0A84FF")) ?? .blue
    }
    
    var body: some View {
        HStack(spacing: ApexStyle.s2) {
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)
                .overlay(
                    Circle()
                        .stroke(Color.primary.opacity(isSelected ? 0.5 : 0), lineWidth: 1)
                )
                .shadow(color: dotColor.opacity(isOnline || isHovered ? 0.65 : 0.35), radius: isOnline || isHovered ? 3.5 : 2)
                .scaleEffect(isHovered ? 1.15 : 1.0)
            
            VStack(alignment: .leading, spacing: ApexStyle.sMicro) {
                HStack(spacing: 5) {
                    if session.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(isSelected ? .primary : ApexStyle.accent)
                            .accessibilityLabel("已置顶")
                    }

                    Text(session.name)
                        .font(.subheadline)
                        .foregroundColor(isSelected ? .primary : ApexStyle.primary)
                        .lineLimit(1)

                    if let tier = session.environmentTier,
                       let tierColor = Color(hex: tier.colorHex) {
                        Text(tier.badgeText)
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundColor(tierColor)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(tierColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
                            .overlay(
                                RoundedRectangle(cornerRadius: 3)
                                    .stroke(tierColor.opacity(0.35), lineWidth: 0.5)
                            )
                    }
                }
                
                Text(session.isLocal ? "\(L10n.localTerminalSubtitle) (\(session.username))" : "\(session.username)@\(session.host)")
                    .font(.caption.monospaced())
                    .foregroundColor(isSelected ? .secondary : ApexStyle.secondary)
                    .lineLimit(1)
            }
            
            Spacer(minLength: ApexStyle.s1)

            ApexIconButton(
                icon: "arrow.up.right",
                label: "连接到 \(session.name)",
                size: 22,
                iconSize: 10,
                tint: isSelected ? .primary : (isHovered ? ApexStyle.accent : nil)
            ) {
                onConnect()
            }
            .opacity(isSelected || isHovered ? 1.0 : 0.75)
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 4)
        .background(
            RoundedRectangle(cornerRadius: ApexStyle.badgeRadius)
                .fill(isSelected ? Color.clear : (isHovered ? ApexStyle.primary.opacity(0.04) : Color.clear))
        )
        .contentShape(Rectangle())
        .onHover { h in
            withAnimation(ApexStyle.hoverTransition) {
                isHovered = h
            }
        }
    }
}

extension Color {
    init?(hex: String) {
        var clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("#") { clean.removeFirst() }
        guard clean.count == 6, let rgb = UInt64(clean, radix: 16) else { return nil }
        let r = Double((rgb >> 16) & 0xFF) / 255.0
        let g = Double((rgb >> 8) & 0xFF) / 255.0
        let b = Double(rgb & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}
