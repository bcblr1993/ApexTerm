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

private struct NewSessionInFolderRequest: Identifiable {
    let id = UUID()
    let folder: String
}

private struct FolderStyleEditorRequest: Identifiable {
    let id = UUID()
    let folder: String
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
    @State private var windowReference = WindowReference()
    @State private var quickConnectInput = ""
    @State private var quickConnectError: String?
    @State private var isQuickConnectVisible = false
    @FocusState private var isQuickConnectFocused: Bool
    @State private var liveConnectedSessionIDs: Set<UUID>
    @State private var showingAddSheet = false
    @State private var showingImportSheet = false
    @State private var exportRequest: GroupShareExportRequest?
    @State private var shareImportRequest: GroupShareImportRequest?
    @State private var isDropTargeted = false
    @State private var editingSession: Session?
    @State private var cloningSession: Session?
    @State private var diagnosingSession: Session?
    @State private var sessionToDelete: Session?
    @AppStorage("sidebar.collapsedFoldersJSON") private var collapsedFoldersJSON: String = "[]"
    @State private var collapsedFoldersCache: Set<String>
    @State private var showingFolderManager = false
    @State private var newSessionInFolderRequest: NewSessionInFolderRequest?
    @State private var folderStyleRequest: FolderStyleEditorRequest?
    @State private var showingCreateFolderAlert = false
    @State private var newFolderNameInput = ""
    @State private var moveNewFolderTargetSession: Session?
    @State private var folderToRename: String?
    @State private var renameFolderInput = ""
    @State private var pendingRenameMerge: (oldName: String, targetName: String)?
    @State private var folderToDelete: String?
    @State private var dropTargetedFolder: String?
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    @State private var isToastSuccess = true

    /// Stable identity for the virtual local-terminal row in `List(selection:)`.
    public static let sidebarLocalRowID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    public static let focusQuickConnectNotification = Notification.Name("ApexTermFocusQuickConnect")
    public static let connectedSessionsChangedNotification = Notification.Name("ApexTermConnectedSessionsChanged")
    public static let openFolderManagerNotification = Notification.Name("ApexTermOpenFolderManager")
    public static let createNewFolderNotification = Notification.Name("ApexTermCreateNewFolder")
    nonisolated public static let dragSessionPrefix = "apexterm-session:"

    nonisolated public static func parseDraggedSessionID(from payload: String) -> UUID? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(dragSessionPrefix) else { return nil }
        let rawUUID = String(trimmed.dropFirst(dragSessionPrefix.count))
        return UUID(uuidString: rawUUID)
    }
    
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
        let initialConnected = initialConnectedSessionIDs.isEmpty
            ? WorkspaceConnectedSessionsRegistry.shared.mergedSessionIDs
            : initialConnectedSessionIDs
        self._liveConnectedSessionIDs = State(initialValue: initialConnected)
        let savedJSON = UserDefaults.standard.string(forKey: "sidebar.collapsedFoldersJSON") ?? "[]"
        self._collapsedFoldersCache = State(initialValue: Self.decodeCollapsedFolders(from: savedJSON))
    }

    private struct DisplayBuckets {
        let orderedFolders: [String]
        let sessionsByLowerFolder: [String: [Session]]
        let filterCounts: [SidebarSmartFilter: Int]

        func sessions(for folder: String) -> [Session] {
            sessionsByLowerFolder[folder.lowercased()] ?? []
        }

        func count(for filter: SidebarSmartFilter) -> Int? {
            guard filter != .all, let c = filterCounts[filter], c > 0 else { return nil }
            return c
        }
    }

    private static func decodeCollapsedFolders(from json: String) -> Set<String> {
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(decoded)
    }

    private static func buildDisplayBuckets(
        sessions: [Session],
        folderRecords: [SessionFolder],
        extraFolders: [String],
        searchFilter: String,
        smartFilter: SidebarSmartFilter,
        connectedSessionIDs: Set<UUID>
    ) -> DisplayBuckets {
        var counts: [SidebarSmartFilter: Int] = [:]
        var matching: [Session] = []
        matching.reserveCapacity(sessions.count)

        let query = searchFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        for session in sessions {
            if session.isPinned { counts[.pinned, default: 0] += 1 }
            if session.lastConnectedAt != nil { counts[.recent, default: 0] += 1 }
            if connectedSessionIDs.contains(session.id) { counts[.online, default: 0] += 1 }
            if let tier = session.environmentTier {
                switch tier {
                case .prod: counts[.prod, default: 0] += 1
                case .staging: counts[.staging, default: 0] += 1
                case .dev: counts[.dev, default: 0] += 1
                }
            }
            if (query.isEmpty || matchesSearch(session, filter: query)) &&
                matchesSmartFilter(session, filter: smartFilter, connectedSessionIDs: connectedSessionIDs) {
                matching.append(session)
            }
        }

        var canonicalByLower: [String: String] = [:]
        var rawBuckets: [String: [Session]] = [:]
        for session in matching {
            let folderName = normalizedFolder(of: session)
            let key = folderName.lowercased()
            if canonicalByLower[key] == nil {
                canonicalByLower[key] = folderName
            }
            rawBuckets[key, default: []].append(session)
        }

        let isUnfiltered = query.isEmpty && smartFilter == .all
        if isUnfiltered {
            for extra in extraFolders {
                let clean = SessionFolder.normalizedName(extra)
                if !clean.isEmpty {
                    let key = clean.lowercased()
                    if canonicalByLower[key] == nil {
                        canonicalByLower[key] = clean
                    }
                }
            }
        }

        var orderMap: [String: Int] = [:]
        var canonicalRecordMap: [String: String] = [:]
        for record in folderRecords {
            let clean = SessionFolder.normalizedName(record.name)
            guard !clean.isEmpty else { continue }
            let key = clean.lowercased()
            orderMap[key] = record.sortOrder
            canonicalRecordMap[key] = clean
            if isUnfiltered && canonicalByLower[key] == nil {
                canonicalByLower[key] = clean
            }
        }

        let orderedFolders = canonicalByLower.map { key, fallback in
            canonicalRecordMap[key] ?? fallback
        }.sorted { lhs, rhs in
            let lOrder = orderMap[lhs.lowercased()]
            let rOrder = orderMap[rhs.lowercased()]
            switch (lOrder, rOrder) {
            case (.some(let l), .some(let r)) where l != r:
                return l < r
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            default:
                return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
            }
        }

        var sortedBuckets: [String: [Session]] = [:]
        sortedBuckets.reserveCapacity(rawBuckets.count)
        for (key, list) in rawBuckets {
            sortedBuckets[key] = sortedSessions(list, filter: smartFilter, connectedSessionIDs: connectedSessionIDs)
        }

        return DisplayBuckets(
            orderedFolders: orderedFolders,
            sessionsByLowerFolder: sortedBuckets,
            filterCounts: counts
        )
    }
    
    public var body: some View {
        let buckets = Self.buildDisplayBuckets(
            sessions: store.sessions,
            folderRecords: store.folderRecords,
            extraFolders: store.folders,
            searchFilter: searchFilter,
            smartFilter: smartFilter,
            connectedSessionIDs: liveConnectedSessionIDs
        )
        let collapsedFolders = collapsedFoldersCache
        VStack(spacing: 0) {
            // 1. Clean Top Header Bar
            HStack(spacing: ApexStyle.s1) {
                Text("会话")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(ApexStyle.primary)

                Text("\(store.sessions.count)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(ApexStyle.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(ApexStyle.primary.opacity(0.07), in: Capsule())

                Spacer(minLength: 4)

                ApexIconButton(
                    icon: "bolt.horizontal",
                    label: "快速直连 (user@host[:port])",
                    size: 24,
                    iconSize: 11,
                    isSelected: isQuickConnectVisible
                ) {
                    withAnimation(ApexStyle.springSnappy) {
                        isQuickConnectVisible.toggle()
                        if isQuickConnectVisible {
                            isQuickConnectFocused = true
                        } else {
                            quickConnectError = nil
                        }
                    }
                }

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

                    Divider()

                    Button {
                        moveNewFolderTargetSession = nil
                        newFolderNameInput = ""
                        showingCreateFolderAlert = true
                    } label: {
                        Label(L10n.newFolderAction, systemImage: "folder.badge.plus")
                    }

                    Button {
                        showingFolderManager = true
                    } label: {
                        Label(L10n.manageFoldersAction, systemImage: "folder.badge.gearshape")
                    }
                } label: {
                    ApexMenuTrigger(
                        icon: "ellipsis.circle",
                        label: "导入、导出与分组管理",
                        size: 24,
                        iconSize: 12
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .tint(ApexStyle.secondary)
                .fixedSize()
                .help("导入、导出与分组管理")
                .accessibilityLabel("导入与导出连接")

                ApexIconButton(
                    icon: "plus",
                    label: L10n.addSessionHelp,
                    size: 24,
                    iconSize: 11.5,
                    tint: ApexStyle.accent
                ) {
                    showingAddSheet = true
                }
            }
            .padding(.horizontal, ApexStyle.s3)
            .padding(.top, ApexStyle.s2)
            .padding(.bottom, ApexStyle.s2)

            // 2. Full-Width Native-Style Search Field
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(ApexStyle.secondary)
                TextField(L10n.searchPlaceholder, text: $searchFilter)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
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
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(ApexStyle.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(ApexStyle.border.opacity(0.45), lineWidth: 0.75)
            )
            .padding(.horizontal, ApexStyle.s3)
            .padding(.bottom, ApexStyle.s2)

            // 3. On-Demand Quick Connect Bar
            if isQuickConnectVisible || !quickConnectInput.isEmpty || quickConnectError != nil {
                quickConnectBar
                    .padding(.horizontal, ApexStyle.s3)
                    .padding(.bottom, ApexStyle.s2)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            // 4. Compact Filter Strip
            smartFilterBar(buckets: buckets)
                .padding(.horizontal, ApexStyle.s3)
                .padding(.bottom, ApexStyle.sRow)

            Divider()
                .opacity(0.6)
                .padding(.horizontal, ApexStyle.s3)
                .padding(.bottom, ApexStyle.s1)
            
            if store.sessions.isEmpty && store.folderRecords.isEmpty && store.folders.isEmpty && searchFilter.isEmpty && smartFilter == .all {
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
                let hasAnyMatchingRemote = !buckets.orderedFolders.isEmpty
                List(selection: selectedSessionID) {
                    if matchesLocalRow {
                        Section(header: Text("本地环境")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(ApexStyle.secondary)) {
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
                        .collapsible(false)
                    }
                    
                    Section(header: sessionsSectionHeader(folders: buckets.orderedFolders, collapsedFolders: collapsedFolders)) {
                        ForEach(buckets.orderedFolders, id: \.self) { folder in
                            let folderSessions = buckets.sessions(for: folder)
                            DisclosureGroup(
                                isExpanded: Binding(
                                    get: { !collapsedFolders.contains(folder) || !searchFilter.isEmpty || smartFilter != .all },
                                    set: { expanded in
                                        updateCollapsedFolders { set in
                                            if expanded { set.remove(folder) }
                                            else { set.insert(folder) }
                                        }
                                    }
                                ),
                                content: {
                                    ForEach(folderSessions) { session in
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
                                        .onDrag {
                                            NSItemProvider(object: (Self.dragSessionPrefix + session.id.uuidString) as NSString)
                                        }
                                        .contextMenu {
                                            Button(L10n.connectAction) {
                                                onConnect(session)
                                            }
                                            if !session.isLocal {
                                                Button("连接诊断…") {
                                                    diagnosingSession = session
                                                }
                                            }
                                            Button(session.isPinned ? "取消置顶" : "置顶会话") {
                                                store.togglePin(sessionID: session.id)
                                            }
                                            Button(L10n.editSessionAction) {
                                                editingSession = session
                                            }
                                            moveToFolderContextMenu(for: session)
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
                                    let folderMeta = store.folderMetadata(for: folder)
                                    let iconTint = folderMeta?.colorHex.flatMap(Color.init(hex:)) ?? ApexStyle.secondary
                                    let isDropHover = dropTargetedFolder == folder
                                    HStack {
                                        Image(systemName: folderMeta?.icon ?? folderIcon(for: folder))
                                            .foregroundColor(iconTint)
                                        Text(folder)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundColor(ApexStyle.primary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Spacer(minLength: ApexStyle.s1)
                                        Text("\(folderSessions.count)")
                                            .font(.system(size: 10, weight: .medium))
                                            .monospacedDigit()
                                            .foregroundColor(ApexStyle.secondary)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(ApexStyle.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: ApexStyle.badgeRadius))
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                    .padding(.vertical, 2)
                                    .padding(.horizontal, 4)
                                    .background(
                                        RoundedRectangle(cornerRadius: ApexStyle.badgeRadius)
                                            .fill(isDropHover ? ApexStyle.accent.opacity(0.14) : Color.clear)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: ApexStyle.badgeRadius)
                                            .stroke(isDropHover ? ApexStyle.accent.opacity(0.6) : Color.clear, lineWidth: 1)
                                    )
                                    .contentShape(Rectangle())
                                    .onDrop(
                                        of: [.plainText],
                                        isTargeted: Binding(
                                            get: { dropTargetedFolder == folder },
                                            set: { targeted in
                                                if targeted {
                                                    dropTargetedFolder = folder
                                                } else if dropTargetedFolder == folder {
                                                    dropTargetedFolder = nil
                                                }
                                            }
                                        )
                                    ) { providers in
                                        handleSessionDrop(providers: providers, toFolder: folder)
                                    }
                                    .contextMenu {
                                        Button(L10n.newSessionInFolderAction) {
                                            newSessionInFolderRequest = NewSessionInFolderRequest(folder: folder)
                                        }

                                        Divider()

                                        if !SessionFolder.isProtectedDefaultFolder(folder) {
                                            Button(L10n.renameFolderAction) {
                                                folderToRename = folder
                                                renameFolderInput = folder
                                            }

                                            let mergeTargets = allAvailableFoldersForMove.filter {
                                                $0.caseInsensitiveCompare(folder) != .orderedSame
                                            }
                                            if !mergeTargets.isEmpty {
                                                Menu(L10n.mergeFolderAction) {
                                                    ForEach(mergeTargets, id: \.self) { target in
                                                        Button("合并到「\(target)」") {
                                                            let result = store.mergeFolder(from: folder, into: target)
                                                            handleFolderMutationToast(result)
                                                        }
                                                    }
                                                }
                                            }
                                        }

                                        Button(L10n.customizeFolderStyleAction) {
                                            folderStyleRequest = FolderStyleEditorRequest(folder: folder)
                                        }

                                        Divider()

                                        Button("向该分组批量执行 / 分发...") {
                                            let targetIDs = folderSessions
                                                .filter { !$0.isLocal }
                                                .map(\.id)
                                            CommandPaletteItem.postOpenBatchOperations(sessionIDs: targetIDs, folder: folder)
                                        }
                                        .disabled(folderSessions.allSatisfy { $0.isLocal })

                                        Divider()

                                        Button("导出该分组...") {
                                            exportRequest = GroupShareExportRequest(folder: folder, sessionIDs: nil)
                                        }
                                        .disabled(allSessions(in: folder).isEmpty)

                                        Button("导出为 OpenSSH Config...") {
                                            exportFolderOpenSSHConfig(folder)
                                        }
                                        .disabled(allSessions(in: folder).isEmpty)

                                        if !SessionFolder.isProtectedDefaultFolder(folder) {
                                            Divider()
                                            Button(L10n.deleteFolderAction, role: .destructive) {
                                                let count = allSessions(in: folder).count
                                                if count == 0 {
                                                    let result = store.deleteFolder(named: folder, mode: .moveSessionsToDefault)
                                                    handleFolderMutationToast(result)
                                                } else {
                                                    folderToDelete = folder
                                                }
                                            }
                                        }
                                    }
                                }
                            )
                        }
                    }
                    .collapsible(false)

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
                updateCollapsedFolders { $0.subtract(result.importedFolderNames) }
                showToast(result.summaryText, isSuccess: true)
            }
            .id(request.id)
            .apexTheme()
        }
        .sheet(isPresented: $showingFolderManager) {
            FolderManagerSheet(store: store) { message in
                showToast(message, isSuccess: true)
            }
            .apexTheme()
        }
        .sheet(item: $newSessionInFolderRequest) { req in
            SessionEditModal(session: nil, initialFolder: req.folder) { newSession in
                store.addSession(newSession)
                updateCollapsedFolders { $0.remove(Self.normalizedFolder(of: newSession)) }
            }
            .id(req.id)
            .apexTheme()
        }
        .sheet(item: $folderStyleRequest) { req in
            SidebarFolderStyleSheet(store: store, folderName: req.folder)
                .id(req.id)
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
        .sheet(item: $diagnosingSession) { targetSession in
            ConnectionDoctorSheet(
                session: targetSession,
                availableSessions: store.sessions
            )
            .id(targetSession.id)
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
            Group {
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
            .animation(.easeOut(duration: 0.2), value: toastMessage)
        }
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
                diagnosingSession = nil
                sessionToDelete = nil
                showingFolderManager = false
                newSessionInFolderRequest = nil
                folderStyleRequest = nil
                showingCreateFolderAlert = false
                moveNewFolderTargetSession = nil
                folderToRename = nil
                pendingRenameMerge = nil
                folderToDelete = nil
            } else if let pendingURL = shareCoordinator.consumePendingImportURL() {
                shareImportRequest = GroupShareImportRequest(fileURL: pendingURL)
            }
        }
        .background(WindowReferenceView(reference: windowReference).frame(width: 0, height: 0))
        .onChange(of: collapsedFoldersJSON) { _, newJSON in
            collapsedFoldersCache = Self.decodeCollapsedFolders(from: newJSON)
        }
        .onChange(of: shareCoordinator.openImportTrigger) { _, _ in
            guard !lockManager.isLocked, windowReference.isKeyWindow else { return }
            let url = shareCoordinator.consumePendingImportURL()
            shareImportRequest = GroupShareImportRequest(fileURL: url)
        }
        .onChange(of: shareCoordinator.openExportTrigger) { _, _ in
            guard !lockManager.isLocked, windowReference.isKeyWindow else { return }
            exportRequest = GroupShareExportRequest(folder: nil, sessionIDs: nil)
        }
        .onChange(of: store.sessions) { _, updated in
            if let sel = selectedSession, !sel.isLocal, !updated.contains(where: { $0.id == sel.id }) {
                selectedSession = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.focusQuickConnectNotification)) { _ in
            guard !lockManager.isLocked, windowReference.isKeyWindow else { return }
            withAnimation(ApexStyle.springSnappy) {
                isQuickConnectVisible = true
            }
            isQuickConnectFocused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.connectedSessionsChangedNotification)) { notif in
            if let ids = notif.userInfo?["sessionIDs"] as? Set<UUID> {
                liveConnectedSessionIDs = ids
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.openFolderManagerNotification)) { _ in
            guard !lockManager.isLocked, windowReference.isKeyWindow else { return }
            showingFolderManager = true
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.createNewFolderNotification)) { _ in
            guard !lockManager.isLocked, windowReference.isKeyWindow else { return }
            moveNewFolderTargetSession = nil
            newFolderNameInput = ""
            showingCreateFolderAlert = true
        }
        .alert(
            moveNewFolderTargetSession == nil ? "新建分组" : "新建分组并移入",
            isPresented: $showingCreateFolderAlert
        ) {
            TextField("分组名称", text: $newFolderNameInput)
            Button("确定") {
                submitCreateFolderAlert()
            }
            Button("取消", role: .cancel) {
                moveNewFolderTargetSession = nil
            }
        } message: {
            if let moving = moveNewFolderTargetSession {
                Text("输入新分组名称，创建后将「\(moving.name)」移入该分组。")
            } else {
                Text("创建一个单层会话分组，用于整理和快速筛选主机。")
            }
        }
        .alert(
            "重命名分组",
            isPresented: Binding(
                get: { folderToRename != nil },
                set: { if !$0 { folderToRename = nil } }
            )
        ) {
            TextField("新的分组名称", text: $renameFolderInput)
            Button("确定") {
                submitSidebarFolderRename()
            }
            Button("取消", role: .cancel) {
                folderToRename = nil
            }
        } message: {
            if let old = folderToRename {
                Text("将重命名分组「\(old)」并同步更新其包含的 \(allSessions(in: old).count) 台主机。")
            }
        }
        .confirmationDialog(
            "目标分组已存在，是否合并？",
            isPresented: Binding(
                get: { pendingRenameMerge != nil },
                set: { if !$0 { pendingRenameMerge = nil } }
            )
        ) {
            if let merge = pendingRenameMerge {
                Button("合并「\(merge.oldName)」到「\(merge.targetName)」") {
                    let result = store.renameFolder(from: merge.oldName, to: merge.targetName, allowMerge: true)
                    if case .renamed(let from, let to, _, _) = result {
                        updateCollapsedFolders { set in
                            if set.remove(from) != nil { set.insert(to) }
                        }
                    }
                    pendingRenameMerge = nil
                    handleFolderMutationToast(result)
                }
            }
            Button("取消", role: .cancel) {
                pendingRenameMerge = nil
            }
        } message: {
            if let merge = pendingRenameMerge {
                Text("分组「\(merge.targetName)」已存在。合并后会将「\(merge.oldName)」内的全部主机移入「\(merge.targetName)」并移除原分组。")
            }
        }
        .confirmationDialog(
            "删除分组「\(folderToDelete ?? "")」？",
            isPresented: Binding(
                get: { folderToDelete != nil },
                set: { if !$0 { folderToDelete = nil } }
            )
        ) {
            if let target = folderToDelete {
                let count = allSessions(in: target).count
                Button("仅删除分组（将 \(count) 台主机移至「\(L10n.generalFolder)」）") {
                    let result = store.deleteFolder(named: target, mode: .moveSessionsToDefault)
                    updateCollapsedFolders { $0.remove(target) }
                    folderToDelete = nil
                    handleFolderMutationToast(result)
                }
                Button("同时删除组内 \(count) 台主机", role: .destructive) {
                    let deletedIDs = Set(allSessions(in: target).map(\.id))
                    let result = store.deleteFolder(named: target, mode: .deleteSessions)
                    if let sel = selectedSession, deletedIDs.contains(sel.id) {
                        selectedSession = nil
                    }
                    updateCollapsedFolders { $0.remove(target) }
                    folderToDelete = nil
                    handleFolderMutationToast(result)
                }
            }
            Button("取消", role: .cancel) {
                folderToDelete = nil
            }
        } message: {
            if let target = folderToDelete {
                let members = allSessions(in: target)
                let prodCount = members.filter { $0.environmentTier == .prod }.count
                let suffix = prodCount > 0 ? "（包含 \(prodCount) 台 [PROD] 生产主机）" : ""
                Text("分组「\(target)」当前包含 \(members.count) 台主机\(suffix)。可以选择保留主机到「\(L10n.generalFolder)」，或连同主机及其关联 SSH 隧道一并删除。")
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
        let groupSessions = allSessions(in: folder)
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
    
    private var collapsedFoldersSet: Set<String> {
        collapsedFoldersCache
    }

    private func updateCollapsedFolders(_ mutate: (inout Set<String>) -> Void) {
        var next = collapsedFoldersCache
        mutate(&next)
        collapsedFoldersCache = next
        if let data = try? JSONEncoder().encode(Array(next).sorted()),
           let encoded = String(data: data, encoding: .utf8) {
            collapsedFoldersJSON = encoded
        }
    }

    private var allAvailableFoldersForMove: [String] {
        var names = Self.orderedFolderNames(
            sessions: store.sessions,
            folderRecords: store.folderRecords,
            extraFolders: store.folders
        )
        if !names.contains(where: { SessionFolder.isProtectedDefaultFolder($0) }) {
            names.append(L10n.generalFolder)
        }
        return names
    }

    @ViewBuilder
    private func sessionsSectionHeader(folders: [String], collapsedFolders: Set<String>) -> some View {
        HStack(spacing: 4) {
            Text(L10n.sessionsHeader)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ApexStyle.secondary)
            Spacer(minLength: 4)
            if !folders.isEmpty {
                let allCollapsed = folders.allSatisfy { collapsedFolders.contains($0) }
                ApexIconButton(
                    icon: allCollapsed ? "chevron.down.square" : "chevron.up.square",
                    label: allCollapsed ? L10n.expandAllFoldersAction : L10n.collapseAllFoldersAction,
                    size: 18,
                    iconSize: 10
                ) {
                    updateCollapsedFolders { set in
                        if allCollapsed {
                            set.subtract(folders)
                        } else {
                            set.formUnion(folders)
                        }
                    }
                }
            }
            ApexIconButton(
                icon: "folder.badge.gearshape",
                label: L10n.manageFoldersAction,
                size: 18,
                iconSize: 10
            ) {
                showingFolderManager = true
            }
        }
        .padding(.trailing, 4)
    }

    @ViewBuilder
    private func moveToFolderContextMenu(for session: Session) -> some View {
        Menu(L10n.moveToFolderAction) {
            let currentFolder = Self.normalizedFolder(of: session)
            ForEach(allAvailableFoldersForMove, id: \.self) { targetFolder in
                Button {
                    if store.moveSession(id: session.id, toFolder: targetFolder) {
                        updateCollapsedFolders { $0.remove(targetFolder) }
                        showToast("已将「\(session.name)」移至「\(targetFolder)」", isSuccess: true)
                    }
                } label: {
                    HStack {
                        Text(targetFolder)
                        if currentFolder.caseInsensitiveCompare(targetFolder) == .orderedSame {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                .disabled(currentFolder.caseInsensitiveCompare(targetFolder) == .orderedSame)
            }
            Divider()
            Button("新建分组并移入...") {
                moveNewFolderTargetSession = session
                newFolderNameInput = ""
                showingCreateFolderAlert = true
            }
        }
    }

    private func handleSessionDrop(providers: [NSItemProvider], toFolder folder: String) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
            let payload: String?
            if let str = item as? String {
                payload = str
            } else if let data = item as? Data {
                payload = String(data: data, encoding: .utf8)
            } else {
                payload = nil
            }
            guard let payload, let sessionID = Self.parseDraggedSessionID(from: payload) else {
                return
            }
            Task { @MainActor in
                if let moving = store.sessions.first(where: { $0.id == sessionID }),
                   Self.normalizedFolder(of: moving).caseInsensitiveCompare(folder) != .orderedSame,
                   store.moveSession(id: sessionID, toFolder: folder) {
                    updateCollapsedFolders { $0.remove(folder) }
                    showToast("已将「\(moving.name)」移至「\(folder)」", isSuccess: true)
                }
            }
        }
        return true
    }

    private func submitCreateFolderAlert() {
        let trimmed = SessionFolder.normalizedName(newFolderNameInput)
        let pendingMove = moveNewFolderTargetSession
        moveNewFolderTargetSession = nil
        guard !trimmed.isEmpty else {
            showToast("请输入有效的分组名称", isSuccess: false)
            return
        }
        let result = store.createFolder(name: trimmed)
        if let moving = pendingMove {
            let targetName: String
            switch result {
            case .created(let record): targetName = record.name
            case .alreadyExists(let existing): targetName = existing
            default: targetName = trimmed
            }
            if store.moveSession(id: moving.id, toFolder: targetName) {
                updateCollapsedFolders { $0.remove(targetName) }
                showToast("已将「\(moving.name)」移至「\(targetName)」", isSuccess: true)
            }
            return
        }
        handleFolderMutationToast(result)
    }

    private func submitSidebarFolderRename() {
        guard let old = folderToRename else { return }
        let cleanNew = SessionFolder.normalizedName(renameFolderInput)
        folderToRename = nil
        guard !cleanNew.isEmpty else {
            showToast("分组名称不能为空", isSuccess: false)
            return
        }
        if let target = store.renameFolderWouldMerge(from: old, to: cleanNew) {
            pendingRenameMerge = (old, target)
            return
        }
        let result = store.renameFolder(from: old, to: cleanNew, allowMerge: false)
        if case .renamed(let from, let to, _, _) = result {
            updateCollapsedFolders { set in
                if set.remove(from) != nil { set.insert(to) }
            }
        }
        handleFolderMutationToast(result)
    }

    private func handleFolderMutationToast(_ result: FolderMutationResult) {
        switch result {
        case .created(let record):
            showToast("已创建分组「\(record.name)」", isSuccess: true)
        case .alreadyExists(let existing):
            showToast("分组「\(existing)」已存在", isSuccess: false)
        case .invalidName:
            showToast("分组名称无效", isSuccess: false)
        case .renamed(_, let to, let count, let merged):
            showToast(merged ? "已合并至「\(to)」（\(count) 台主机）" : "已重命名为「\(to)」（\(count) 台主机）", isSuccess: true)
        case .merged(let from, let into, let count):
            showToast("已将「\(from)」合并至「\(into)」（\(count) 台主机）", isSuccess: true)
        case .deleted(let name, let count, let mode):
            if count == 0 {
                showToast("已删除空分组「\(name)」", isSuccess: true)
            } else if mode == .moveSessionsToDefault {
                showToast("已删除分组「\(name)」，\(count) 台主机已移至「\(L10n.generalFolder)」", isSuccess: true)
            } else {
                showToast("已删除分组「\(name)」及其内 \(count) 台主机", isSuccess: true)
            }
        case .protectedFolder:
            showToast("默认分组「\(L10n.generalFolder)」不可重命名或删除", isSuccess: false)
        case .notFound:
            showToast("未找到指定分组", isSuccess: false)
        }
    }

    private var groupedFolders: [String] {
        Self.orderedFolderNames(
            sessions: store.sessions,
            folderRecords: store.folderRecords,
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

    /// Returns all sessions belonging to `folder` regardless of active search/smart filters.
    private func allSessions(in folder: String) -> [Session] {
        store.sessions.filter {
            Self.normalizedFolder(of: $0).caseInsensitiveCompare(folder) == .orderedSame
        }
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
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(
                        quickConnectError != nil
                            ? ApexStyle.error.opacity(0.75)
                            : (isQuickConnectFocused ? ApexStyle.accent.opacity(0.6) : ApexStyle.border.opacity(0.6)),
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
    private func smartFilterBar(buckets: DisplayBuckets) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 2) {
                ForEach(SidebarSmartFilter.primaryFilters) { filter in
                    SidebarFilterPillButton(
                        filter: filter,
                        isSelected: smartFilter == filter,
                        count: buckets.count(for: filter)
                    ) {
                        withAnimation(ApexStyle.springSnappy) {
                            smartFilter = filter
                        }
                    }
                }
            }
            .padding(2)
            .frame(maxWidth: .infinity)
            .frame(height: 26)
            .background(ApexStyle.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))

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
                    let envCount = buckets.count(for: envFilter)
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
                }
                .foregroundStyle(isEnvActive ? activeTint : ApexStyle.secondary)
                .padding(.horizontal, 7)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(isEnvActive ? activeTint.opacity(0.14) : ApexStyle.primary.opacity(0.055))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(isEnvActive ? activeTint.opacity(0.4) : Color.clear, lineWidth: 0.75)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .tint(ApexStyle.secondary)
            .fixedSize(horizontal: true, vertical: false)
            .help("按环境等级筛选 (PROD / STAGING / DEV)")
            .accessibilityLabel("按环境筛选会话")
        }
        .frame(height: 26)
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
        let clean = SessionFolder.normalizedName(session.folder ?? "")
        return clean.isEmpty ? L10n.generalFolder : clean
    }

    public static func matchesSearch(_ session: Session, filter: String) -> Bool {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return session.name.localizedCaseInsensitiveContains(query) ||
            session.host.localizedCaseInsensitiveContains(query) ||
            session.tags.contains(where: { $0.localizedCaseInsensitiveContains(query) }) ||
            (session.environmentTier?.badgeText.localizedCaseInsensitiveContains(query) == true) ||
            (session.notes?.localizedCaseInsensitiveContains(query) == true)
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
        var canonicalByLower: [String: String] = [:]
        for session in matching {
            let name = normalizedFolder(of: session)
            let key = name.lowercased()
            if canonicalByLower[key] == nil {
                canonicalByLower[key] = name
            }
        }
        if searchFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && smartFilter == .all {
            for f in extraFolders {
                let clean = SessionFolder.normalizedName(f)
                if !clean.isEmpty {
                    let key = clean.lowercased()
                    if canonicalByLower[key] == nil {
                        canonicalByLower[key] = clean
                    }
                }
            }
        }
        return Array(canonicalByLower.values).sorted()
    }

    /// Returns folders sorted by explicit `SessionFolder.sortOrder` first, then alphabetically for implicit groups.
    public static func orderedFolderNames(
        sessions: [Session],
        folderRecords: [SessionFolder],
        extraFolders: [String] = [],
        searchFilter: String = "",
        smartFilter: SidebarSmartFilter = .all,
        connectedSessionIDs: Set<UUID> = []
    ) -> [String] {
        let base = folderNames(
            sessions: sessions,
            extraFolders: extraFolders,
            searchFilter: searchFilter,
            smartFilter: smartFilter,
            connectedSessionIDs: connectedSessionIDs
        )
        var orderMap: [String: Int] = [:]
        var canonicalMap: [String: String] = [:]
        for record in folderRecords {
            let clean = SessionFolder.normalizedName(record.name)
            guard !clean.isEmpty else { continue }
            let key = clean.lowercased()
            orderMap[key] = record.sortOrder
            canonicalMap[key] = clean
        }

        let isUnfiltered = searchFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && smartFilter == .all
        var combined: [String] = []
        var seenLower: Set<String> = []
        for item in base {
            let key = item.lowercased()
            if seenLower.insert(key).inserted {
                combined.append(canonicalMap[key] ?? item)
            }
        }
        if isUnfiltered {
            for record in folderRecords {
                let clean = SessionFolder.normalizedName(record.name)
                let key = clean.lowercased()
                if !clean.isEmpty && seenLower.insert(key).inserted {
                    combined.append(clean)
                }
            }
        }

        return combined.sorted { lhs, rhs in
            let lOrder = orderMap[lhs.lowercased()]
            let rOrder = orderMap[rhs.lowercased()]
            switch (lOrder, rOrder) {
            case (.some(let l), .some(let r)) where l != r:
                return l < r
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            default:
                return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
            }
        }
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
            normalizedFolder(of: $0).caseInsensitiveCompare(folder) == .orderedSame &&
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
        SessionFolder.defaultIcon(for: folder)
    }
}

private struct SidebarFilterPillButton: View {
    let filter: SidebarSmartFilter
    let isSelected: Bool
    let count: Int?
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if filter == .online, (count ?? 0) > 0 {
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
                RoundedRectangle(cornerRadius: 5.5)
                    .fill(
                        isSelected
                            ? ApexStyle.surface
                            : (isHovered ? ApexStyle.primary.opacity(0.05) : Color.clear)
                    )
                    .shadow(color: isSelected ? Color.black.opacity(0.08) : .clear, radius: 1.5, x: 0, y: 0.5)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5.5)
                    .stroke(isSelected ? ApexStyle.border.opacity(0.45) : Color.clear, lineWidth: 0.5)
            )
            .foregroundStyle(
                isSelected
                    ? ApexStyle.primary
                    : (isHovered ? ApexStyle.primary : ApexStyle.secondary)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(count.map { "\(filter.rawValue) (\($0))" } ?? filter.rawValue)
        .accessibilityLabel("筛选会话：\(filter.rawValue)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct SidebarFolderStyleSheet: View {
    @ObservedObject var store: SessionStore
    let folderName: String
    @Environment(\.dismiss) private var dismiss

    @State private var selectedIcon: String?
    @State private var selectedColorHex: String?

    init(store: SessionStore, folderName: String) {
        self.store = store
        self.folderName = folderName
        let meta = store.folderMetadata(for: folderName)
        self._selectedIcon = State(initialValue: meta?.icon)
        self._selectedColorHex = State(initialValue: meta?.colorHex)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("分组样式：\(folderName)")
                    .font(.headline)
                Spacer()
                ApexIconButton(icon: "xmark", label: "关闭", size: 22, iconSize: 10) {
                    dismiss()
                }
            }

            Text("图标")
                .font(.caption.weight(.semibold))
                .foregroundStyle(ApexStyle.secondary)

            LazyVGrid(columns: Array(repeating: GridItem(.fixed(32), spacing: 8), count: 6), spacing: 8) {
                ForEach(SessionFolder.presetIcons, id: \.symbol) { item in
                    let isSelected = selectedIcon == item.symbol
                    Button {
                        selectedIcon = item.symbol
                    } label: {
                        Image(systemName: item.symbol)
                            .font(.system(size: 14))
                            .foregroundStyle(isSelected ? ApexStyle.accent : ApexStyle.primary)
                            .frame(width: 32, height: 32)
                            .background(
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(isSelected ? ApexStyle.accent.opacity(0.16) : ApexStyle.subtleSurface)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(item.label)
                    .accessibilityLabel("图标 \(item.label)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }

            Text("强调色")
                .font(.caption.weight(.semibold))
                .foregroundStyle(ApexStyle.secondary)

            HStack(spacing: 10) {
                ForEach(SessionFolder.presetColors, id: \.hex) { swatch in
                    let isSelected = selectedColorHex?.caseInsensitiveCompare(swatch.hex) == .orderedSame
                    let color = Color(hex: swatch.hex) ?? ApexStyle.accent
                    Button {
                        selectedColorHex = swatch.hex
                    } label: {
                        Circle()
                            .fill(color)
                            .frame(width: 20, height: 20)
                            .padding(2)
                            .overlay(
                                Circle()
                                    .stroke(isSelected ? ApexStyle.primary : Color.clear, lineWidth: 1.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(swatch.label)
                    .accessibilityLabel("强调色 \(swatch.label)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }

            HStack {
                Button("恢复默认") {
                    store.updateFolderStyle(name: folderName, icon: nil, colorHex: nil)
                    dismiss()
                }
                .buttonStyle(.link)
                Spacer()
                ApexActionButton("取消", tint: ApexStyle.secondary, size: .regular) {
                    dismiss()
                }
                ApexActionButton("保存", icon: "checkmark", tint: ApexStyle.accent, size: .regular, isProminent: true) {
                    store.updateFolderStyle(name: folderName, icon: selectedIcon, colorHex: selectedColorHex)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 280)
        .background(ApexStyle.surface)
        .onExitCommand { dismiss() }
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
