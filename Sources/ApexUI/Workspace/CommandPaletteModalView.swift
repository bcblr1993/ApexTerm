import SwiftUI
import AppKit
import ApexCore
import ApexTerminal

extension CommandExecutionRecord: CommandBlockInspectable {}

public enum CommandPaletteHistoryAction: Sendable {
    case rerun(CommandExecutionRecord)
    case copyOutput(CommandExecutionRecord)
    case saveAsSnippet(CommandExecutionRecord)
}

/// Spotlight-style Command Palette modal overlay for quick fuzzy navigation and action triggering
public struct CommandPaletteModalView: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @ObservedObject private var snapshotStore = WorkspaceSnapshotStore.shared
    @ObservedObject private var bookmarkStore = CommandBlockBookmarkStore.shared
    @ObservedObject public var store: SessionStore
    @Binding public var isPresented: Bool
    public let onSelectAction: (CommandPaletteAction) -> Void
    public let commandHistory: [CommandExecutionRecord]
    public let paneScopeID: UUID?
    public let hostLabel: String
    public let outputPreviewProvider: ((CommandExecutionRecord) -> String?)?
    public let onCommandHistoryAction: ((CommandPaletteHistoryAction) -> Void)?
    public let onCopyMarkdownReport: ((CommandExecutionRecord) -> Void)?
    
    @State private var searchQuery: String = ""
    @State private var historyStatusFilter: CommandBlockStatusFilter = .all
    @State private var selectedIndex: Int = 0
    @State private var cachedOutputPreviews: [UUID: String] = [:]
    @FocusState private var isInputFocused: Bool
    
    public init(
        store: SessionStore,
        isPresented: Binding<Bool>,
        commandHistory: [CommandExecutionRecord] = [],
        paneScopeID: UUID? = nil,
        hostLabel: String = "本地终端",
        outputPreviewProvider: ((CommandExecutionRecord) -> String?)? = nil,
        onSelectAction: @escaping (CommandPaletteAction) -> Void,
        onCommandHistoryAction: ((CommandPaletteHistoryAction) -> Void)? = nil,
        onCopyMarkdownReport: ((CommandExecutionRecord) -> Void)? = nil
    ) {
        self.store = store
        self._isPresented = isPresented
        self.commandHistory = commandHistory
        self.paneScopeID = paneScopeID
        self.hostLabel = hostLabel
        self.outputPreviewProvider = outputPreviewProvider
        self.onSelectAction = onSelectAction
        self.onCommandHistoryAction = onCommandHistoryAction
        self.onCopyMarkdownReport = onCopyMarkdownReport
    }
    
    private var allItems: [CommandPaletteItem] {
        Self.buildItems(store: store, snapshots: snapshotStore.snapshots)
    }

    public static func buildItems(
        store: SessionStore,
        snapshots: [WorkspaceSnapshot] = WorkspaceSnapshotStore.shared.snapshots
    ) -> [CommandPaletteItem] {
        var items: [CommandPaletteItem] = []
        
        // 1. App Actions
        for action in CommandPaletteAppAction.allCases {
            let subtitle: String = {
                switch action {
                case .openBatchOperations:
                    return CommandPaletteItem.batchOperationsSubtitle
                case .manageTriggers:
                    return "配置实时正则高亮、告警通知与自动响应规则"
                case .manageFolders:
                    return "新建、重命名、合并、排序及自定义会话分组图标配色"
                case .newFolder:
                    return "在侧边栏新建一个平级会话分组"
                case .quickConnect:
                    return "聚焦侧边栏快速直连输入框 (user@host[:port])"
                case .exportTranscript:
                    return "将当前终端缓冲区导出为纯文本 (.txt) 或原始 ANSI (.ansi)"
                default:
                    return ""
                }
            }()
            items.append(
                CommandPaletteItem(
                    id: CommandPaletteItem.stableID(for: "action.\(action.rawValue)"),
                    title: action.title,
                    subtitle: subtitle,
                    category: .action,
                    iconName: action.iconName,
                    shortcutHint: action.shortcutHint,
                    action: .executeAppAction(action)
                )
            )
        }
        
        // 2. Sessions
        for s in store.sessions {
            let baseSub = s.isLocal ? "本机 Shell (\(s.username))" : "\(s.username)@\(s.host):\(s.port)"
            let trimmedNote = s.notes?
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let sub: String
            if let trimmedNote, !trimmedNote.isEmpty {
                sub = "\(baseSub) · \(trimmedNote)"
            } else {
                sub = baseSub
            }
            items.append(
                CommandPaletteItem(
                    id: CommandPaletteItem.stableID(for: "session.\(s.id.uuidString)"),
                    title: s.name,
                    subtitle: sub,
                    category: .session,
                    iconName: s.isLocal ? "laptopcomputer" : "server.rack",
                    shortcutHint: nil,
                    action: .connectSession(s.id)
                )
            )
        }
        
        // 3. SFTP Bookmarks
        for b in SFTPBookmarkManager.shared.allBookmarks {
            items.append(
                CommandPaletteItem(
                    id: CommandPaletteItem.stableID(for: "bookmark.\(b.id.uuidString)"),
                    title: b.name,
                    subtitle: b.path,
                    category: .bookmark,
                    iconName: b.iconName,
                    shortcutHint: nil,
                    action: .openBookmark(b.path)
                )
            )
        }
        
        // 4. Snippets
        for snip in store.snippets {
            items.append(
                CommandPaletteItem(
                    id: CommandPaletteItem.stableID(for: "snippet.\(snip.id.uuidString)"),
                    title: snip.title,
                    subtitle: snip.command,
                    category: .snippet,
                    iconName: "terminal",
                    shortcutHint: nil,
                    action: .runSnippet(snip)
                )
            )
        }

        // 5. Workspace Snapshots
        for snap in snapshots {
            items.append(
                CommandPaletteItem(
                    id: CommandPaletteItem.stableID(for: "snapshot.\(snap.id.uuidString)"),
                    title: "切换工作区快照: \(snap.name)",
                    subtitle: "\(snap.tabs.count) 个标签页 · \(snap.isSFTPVisible ? "含 SFTP" : "纯终端")",
                    category: .action,
                    iconName: "rectangle.3.group",
                    shortcutHint: nil,
                    action: .restoreWorkspaceSnapshot(snap.id)
                )
            )
        }
        
        return items
    }
    
    private var isHistoryMode: Bool {
        searchQuery.trimmingCharacters(in: .whitespaces).hasPrefix("!")
    }

    private var filteredItems: [CommandPaletteItem] {
        guard !isHistoryMode else { return [] }
        return CommandPaletteSearchEngine.search(items: allItems, query: searchQuery, maxResults: 40)
    }

    private var memoizedPreviewProvider: ((CommandExecutionRecord) -> String?)? {
        guard outputPreviewProvider != nil else { return nil }
        let cache = cachedOutputPreviews
        return { record in cache[record.id] }
    }

    private func populateOutputPreviewCache() {
        guard let provider = outputPreviewProvider else {
            cachedOutputPreviews = [:]
            return
        }
        var next: [UUID: String] = [:]
        next.reserveCapacity(commandHistory.count)
        for record in commandHistory {
            if let text = provider(record) {
                next[record.id] = text
            }
        }
        cachedOutputPreviews = next
    }

    private var filteredHistoryRecords: [CommandExecutionRecord] {
        guard isHistoryMode else { return [] }
        return bookmarkStore.model.filter(
            commandHistory,
            statusFilter: historyStatusFilter,
            query: searchQuery,
            scopeID: paneScopeID,
            outputPreviewProvider: memoizedPreviewProvider,
            maxResults: 50
        )
    }

    private var currentResultCount: Int {
        isHistoryMode ? filteredHistoryRecords.count : filteredItems.count
    }

    /// Filters OSC 133 command execution records when the Command Palette query starts with `!`.
    public static func filterCommandHistory(
        _ records: [CommandExecutionRecord],
        statusFilter: CommandBlockStatusFilter = .all,
        query: String,
        bookmarkedIDs: Set<UUID> = [],
        starredCommands: Set<String> = [],
        outputPreviewProvider: ((CommandExecutionRecord) -> String?)? = nil,
        maxResults: Int = 50
    ) -> [CommandExecutionRecord] {
        CommandBlockInspectorModel.filter(
            records,
            statusFilter: statusFilter,
            query: query,
            bookmarkedIDs: bookmarkedIDs,
            starredCommands: starredCommands,
            outputPreviewProvider: outputPreviewProvider,
            maxResults: maxResults
        )
    }

    private func filterCount(for filter: CommandBlockStatusFilter) -> Int {
        bookmarkStore.model.count(
            commandHistory,
            statusFilter: filter,
            query: searchQuery,
            scopeID: paneScopeID,
            outputPreviewProvider: memoizedPreviewProvider
        )
    }
    
    public var body: some View {
        GeometryReader { geo in
            let availableWidth = geo.size.width > 0 ? geo.size.width : 620
            let availableHeight = geo.size.height > 0 ? geo.size.height : 500
            let horizontalInset: CGFloat = availableWidth < 460 ? ApexStyle.s3 : ApexStyle.s4
            let modalWidth = min(620, max(260, availableWidth - horizontalInset * 2))
            let isCompactFooter = modalWidth < 500
            let headerReserve: CGFloat = isHistoryMode ? 86 : 50
            let footerReserve: CGFloat = isCompactFooter ? 60 : 38
            let maxListHeight = max(100, min(340, availableHeight - headerReserve - footerReserve))

            VStack(spacing: 0) {
                // Search Input Header
                HStack(spacing: ApexStyle.s3) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(ApexStyle.accent)
                        .accessibilityHidden(true)
                    
                    TextField("搜索会话、SFTP路径、快捷命令或功能... (输入 > @ / # ! 快速过滤)", text: $searchQuery)
                        .font(.system(size: 14))
                        .textFieldStyle(.plain)
                        .focused($isInputFocused)
                        .accessibilityLabel("命令面板搜索框")
                        .onChange(of: searchQuery) { _, newValue in
                            selectedIndex = 0
                            if !newValue.trimmingCharacters(in: .whitespaces).hasPrefix("!") && historyStatusFilter != .all {
                                historyStatusFilter = .all
                            }
                        }
                        .onSubmit {
                            executeCurrentSelection()
                        }
                    
                    if !searchQuery.isEmpty {
                        ApexIconButton(
                            icon: "xmark.circle.fill",
                            label: "清空搜索",
                            size: 20,
                            iconSize: 11
                        ) {
                            searchQuery = ""
                        }
                    }
                    
                    Text("⎋ ESC")
                        .apexKeycap()
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, ApexStyle.s4)
                .padding(.vertical, 12)
                
                Divider()

                if isHistoryMode {
                    historyFilterBar
                    Divider()
                }
                
                // Search Results List
                if isHistoryMode {
                    if filteredHistoryRecords.isEmpty {
                        VStack(spacing: ApexStyle.s2) {
                            Spacer()
                            Image(systemName: historyEmptyStateIcon)
                                .font(.system(size: 30))
                                .foregroundColor(ApexStyle.secondary.opacity(0.6))
                            Text(historyEmptyStateTitle)
                                .font(.subheadline)
                                .foregroundColor(ApexStyle.secondary)
                            if commandHistory.isEmpty {
                                Text("在支持 OSC 133 Shell 集成的终端执行命令后，将自动记录于此")
                                    .font(.caption)
                                    .foregroundColor(ApexStyle.secondary.opacity(0.8))
                            }
                            Spacer()
                        }
                        .frame(height: min(220, maxListHeight))
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(spacing: 2) {
                                    ForEach(Array(filteredHistoryRecords.enumerated()), id: \.element.id) { index, record in
                                        let isBookmarked = bookmarkStore.isBookmarked(record, scopeID: paneScopeID)
                                        HistoryRecordRowView(
                                            record: record,
                                            isSelected: index == selectedIndex,
                                            isBookmarked: isBookmarked,
                                            onRerun: {
                                                selectedIndex = index
                                                triggerHistoryAction(.rerun(record), dismissAfter: true)
                                            },
                                            onToggleBookmark: {
                                                _ = bookmarkStore.toggleBookmark(
                                                    for: record,
                                                    scopeID: paneScopeID,
                                                    persistCommand: true
                                                )
                                            },
                                            onCopyOutput: {
                                                triggerHistoryAction(.copyOutput(record), dismissAfter: true)
                                            },
                                            onCopyMarkdown: {
                                                copyIncidentMarkdownReport(for: record)
                                            },
                                            onSaveSnippet: {
                                                triggerHistoryAction(.saveAsSnippet(record), dismissAfter: true)
                                            }
                                        )
                                        .id(record.id)
                                    }
                                }
                                .padding(.vertical, 6)
                                .padding(.horizontal, 6)
                            }
                            .frame(maxHeight: maxListHeight)
                            .onChange(of: selectedIndex) { _, newIndex in
                                if filteredHistoryRecords.indices.contains(newIndex) {
                                    withAnimation(.easeInOut(duration: 0.1)) {
                                        proxy.scrollTo(filteredHistoryRecords[newIndex].id, anchor: .center)
                                    }
                                }
                            }
                        }
                    }
                } else if filteredItems.isEmpty {
                    VStack(spacing: ApexStyle.s2) {
                        Spacer()
                        Image(systemName: "text.magnifyingglass")
                            .font(.system(size: 32))
                            .foregroundColor(ApexStyle.secondary.opacity(0.6))
                        Text("未找到匹配项")
                            .font(.subheadline)
                            .foregroundColor(ApexStyle.secondary)
                        Spacer()
                    }
                    .frame(height: min(220, maxListHeight))
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(Array(filteredItems.enumerated()), id: \.element.id) { index, item in
                                    ItemRowView(
                                        item: item,
                                        isSelected: index == selectedIndex,
                                        onSelect: {
                                            selectedIndex = index
                                            executeCurrentSelection()
                                        }
                                    )
                                    .id(item.id)
                                }
                            }
                            .padding(.vertical, 6)
                            .padding(.horizontal, 6)
                        }
                        .frame(maxHeight: maxListHeight)
                        .onChange(of: selectedIndex) { _, newIndex in
                            if filteredItems.indices.contains(newIndex) {
                                withAnimation(.easeInOut(duration: 0.1)) {
                                    proxy.scrollTo(filteredItems[newIndex].id, anchor: .center)
                                }
                            }
                        }
                    }
                }
                
                Divider()
                
                // Footer Hints
                footerBar(isCompact: isCompactFooter)
            }
            .frame(width: modalWidth)
            .apexGlassCard(
                cornerRadius: 14,
                material: .regularMaterial,
                borderColor: ApexStyle.border.opacity(0.6),
                shadowRadius: 28
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .onAppear {
            isInputFocused = true
            selectedIndex = 0
            DispatchQueue.main.async {
                isInputFocused = true
            }
        }
        .onChange(of: currentResultCount) { _, newCount in
            if newCount == 0 {
                selectedIndex = 0
            } else if selectedIndex >= newCount {
                selectedIndex = newCount - 1
            }
        }
        .onAppear {
            populateOutputPreviewCache()
        }
        .onChange(of: commandHistory.count) { _, _ in
            populateOutputPreviewCache()
        }
        .background(
            // Key listeners for Up / Down / Esc
            Group {
                Button("") { moveSelection(by: -1) }
                    .keyboardShortcut(.upArrow, modifiers: [])
                Button("") { moveSelection(by: 1) }
                    .keyboardShortcut(.downArrow, modifiers: [])
                Button("") { isPresented = false }
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        )
    }

    private var historyEmptyStateIcon: String {
        switch historyStatusFilter {
        case .all: return "clock.arrow.circlepath"
        case .failedOnly: return "checkmark.shield"
        case .bookmarked: return "star.slash"
        }
    }

    private var historyEmptyStateTitle: String {
        if commandHistory.isEmpty {
            return "当前窗格暂无 OSC 133 命令执行记录"
        }
        switch historyStatusFilter {
        case .all:
            return "未找到匹配的命令历史"
        case .failedOnly:
            return "暂无失败命令记录"
        case .bookmarked:
            return "暂无已收藏的命令块"
        }
    }

    private var historyFilterBar: some View {
        HStack(spacing: 6) {
            ForEach(CommandBlockStatusFilter.allCases) { filter in
                let isSelected = historyStatusFilter == filter
                let pillTint: Color = {
                    switch filter {
                    case .all: return ApexStyle.accent
                    case .failedOnly: return ApexStyle.error
                    case .bookmarked: return ApexStyle.warning
                    }
                }()
                let count = filterCount(for: filter)

                Button {
                    historyStatusFilter = filter
                    selectedIndex = 0
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: filter.iconName)
                            .font(.system(size: 10, weight: .semibold))
                        Text(filter.displayName)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        Text("\(count)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(
                                Capsule().fill(isSelected ? pillTint.opacity(0.22) : ApexStyle.primary.opacity(0.06))
                            )
                    }
                    .foregroundColor(isSelected ? pillTint : ApexStyle.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule().fill(isSelected ? pillTint.opacity(0.14) : ApexStyle.subtleSurface)
                    )
                    .overlay(
                        Capsule().stroke(
                            isSelected ? pillTint.opacity(0.45) : ApexStyle.border.opacity(0.6),
                            lineWidth: 0.75
                        )
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("命令历史筛选：\(filter.displayName)，\(count) 条")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("commandPalette.historyFilter.\(filter.rawValue)")
            }

            Spacer(minLength: 4)

            Text("支持命令 / 目录 / 输出关键字检索")
                .font(.caption2)
                .foregroundColor(ApexStyle.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, 7)
        .background(ApexStyle.subtleSurface.opacity(0.45))
    }

    @ViewBuilder
    private func footerBar(isCompact: Bool) -> some View {
        let navHints = HStack(spacing: ApexStyle.s3) {
            HStack(spacing: 4) {
                Text("↑↓").apexKeycap()
                Text("选择").font(.caption2).foregroundColor(ApexStyle.secondary).lineLimit(1)
            }
            HStack(spacing: 4) {
                Text("↵").apexKeycap()
                Text(isHistoryMode ? "重新运行" : "确认执行").font(.caption2).foregroundColor(ApexStyle.secondary).lineLimit(1)
            }
        }
        let prefixHints = HStack(spacing: 6) {
            Text("> 功能").apexKeycap()
            Text("@ 主机").apexKeycap()
            Text("/ 目录").apexKeycap()
            Text("# 命令").apexKeycap()
            Text("! 历史").apexKeycap()
        }
        let countText = Text("共 \(currentResultCount) 条结果")
            .font(.caption2)
            .monospacedDigit()
            .foregroundColor(ApexStyle.secondary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)

        Group {
            if isCompact {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: ApexStyle.s2) {
                        navHints
                        Spacer(minLength: 4)
                        countText
                    }
                    prefixHints
                }
            } else {
                HStack(spacing: ApexStyle.s3) {
                    navHints
                    prefixHints
                    Spacer(minLength: 4)
                    countText
                }
            }
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, 8)
    }
    
    private func moveSelection(by delta: Int) {
        let count = currentResultCount
        guard count > 0 else { return }
        let next = selectedIndex + delta
        if next < 0 {
            selectedIndex = count - 1
        } else if next >= count {
            selectedIndex = 0
        } else {
            selectedIndex = next
        }
    }
    
    private func executeCurrentSelection() {
        if isHistoryMode {
            guard filteredHistoryRecords.indices.contains(selectedIndex) else { return }
            let record = filteredHistoryRecords[selectedIndex]
            triggerHistoryAction(.rerun(record), dismissAfter: true)
            return
        }
        guard filteredItems.indices.contains(selectedIndex) else { return }
        let item = filteredItems[selectedIndex]
        isPresented = false
        onSelectAction(item.action)
    }

    private func triggerHistoryAction(_ action: CommandPaletteHistoryAction, dismissAfter: Bool) {
        if dismissAfter {
            isPresented = false
        }
        onCommandHistoryAction?(action)
    }

    private func copyIncidentMarkdownReport(for record: CommandExecutionRecord) {
        isPresented = false
        if let onCopyMarkdownReport {
            onCopyMarkdownReport(record)
            return
        }
        let output = outputPreviewProvider?(record)
        let report = CommandBlockInspectorModel.formatMarkdownReport(
            for: record,
            hostLabel: hostLabel,
            output: output,
            redactSecrets: themeSettings.redactSecrets
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        NotificationCenter.default.post(
            name: NSNotification.Name("ShowStatusToast"),
            object: "已复制排障 Markdown 报告"
        )
    }
}

private struct HistoryRecordRowView: View {
    let record: CommandExecutionRecord
    let isSelected: Bool
    let isBookmarked: Bool
    let onRerun: () -> Void
    let onToggleBookmark: () -> Void
    let onCopyOutput: () -> Void
    let onCopyMarkdown: () -> Void
    let onSaveSnippet: () -> Void
    @State private var isHovered: Bool = false

    private var statusColor: Color {
        if record.isFailed { return ApexStyle.error }
        if record.exitCode == 0 { return ApexStyle.success }
        return ApexStyle.accent
    }

    private var statusIcon: String {
        if record.isFailed { return "xmark.circle.fill" }
        if record.exitCode == 0 { return "checkmark.circle.fill" }
        return "clock.arrow.circlepath"
    }

    private var statusBadgeText: String {
        if record.isFailed { return "Exit \(record.exitCode ?? 1)" }
        if record.exitCode == 0 { return "Exit 0" }
        return "历史"
    }

    private var commandDisplay: String {
        let trimmed = (record.commandText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Shell 命令" : trimmed
    }

    private var hasCommandText: Bool {
        !(record.commandText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    var body: some View {
        HStack(spacing: ApexStyle.s2) {
            Button(action: onRerun) {
                HStack(spacing: ApexStyle.s3) {
                    Image(systemName: statusIcon)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(statusColor)
                        .frame(width: 26, height: 26)
                        .background(statusColor.opacity(0.12), in: RoundedRectangle(cornerRadius: ApexStyle.badgeRadius))

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(commandDisplay)
                                .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular, design: .monospaced))
                                .foregroundColor(ApexStyle.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            Text(statusBadgeText)
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(statusColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
                                .foregroundColor(statusColor)

                            if isBookmarked {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 9))
                                    .foregroundColor(ApexStyle.warning)
                                    .accessibilityHidden(true)
                            }
                        }

                        HStack(spacing: 8) {
                            Text(record.formattedDuration)
                                .font(.system(size: 10.5, design: .monospaced))
                                .monospacedDigit()
                                .foregroundColor(ApexStyle.secondary)

                            if let cwd = record.workingDirectory, !cwd.isEmpty {
                                Text(cwd)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundColor(ApexStyle.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!hasCommandText)

            HStack(spacing: 4) {
                ApexIconButton(
                    icon: isBookmarked ? "star.fill" : "star",
                    label: isBookmarked ? "取消收藏此命令块" : "收藏此命令块",
                    size: 22,
                    iconSize: 10,
                    isSelected: isBookmarked,
                    tint: isBookmarked ? ApexStyle.warning : ApexStyle.secondary,
                    action: onToggleBookmark
                )
                .help(isBookmarked ? "取消收藏此命令块" : "收藏此命令块")

                if hasCommandText {
                    ApexIconButton(
                        icon: "play.fill",
                        label: "重新运行此命令",
                        size: 22,
                        iconSize: 9.5,
                        tint: ApexStyle.accent,
                        action: onRerun
                    )
                }

                ApexIconButton(
                    icon: "doc.on.doc",
                    label: "复制此命令输出",
                    size: 22,
                    iconSize: 10,
                    action: onCopyOutput
                )

                ApexIconButton(
                    icon: "doc.text.magnifyingglass",
                    label: "复制排障 Markdown",
                    size: 22,
                    iconSize: 10,
                    tint: record.isFailed ? ApexStyle.error : ApexStyle.accent,
                    action: onCopyMarkdown
                )
                .help("复制排障 Markdown")

                if hasCommandText {
                    ApexIconButton(
                        icon: "bookmark.fill",
                        label: "保存为快捷命令",
                        size: 22,
                        iconSize: 9.5,
                        tint: ApexStyle.success,
                        action: onSaveSnippet
                    )
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            isSelected ? ApexStyle.accent.opacity(0.15) : (isHovered ? ApexStyle.subtleSurface : Color.clear),
            in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
        )
        .overlay(
            RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                .stroke(isSelected ? ApexStyle.accent.opacity(0.4) : Color.clear, lineWidth: 0.75)
        )
        .animation(ApexStyle.hoverTransition, value: isHovered)
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("命令历史：\(commandDisplay)，\(statusBadgeText)\(isBookmarked ? "，已收藏" : "")，耗时 \(record.formattedDuration)")
    }
}

private struct ItemRowView: View {
    let item: CommandPaletteItem
    let isSelected: Bool
    let onSelect: () -> Void
    @State private var isHovered: Bool = false
    
    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: ApexStyle.s3) {
                // Category Icon
                Image(systemName: item.iconName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(categoryTint)
                    .frame(width: 26, height: 26)
                    .background(categoryTint.opacity(0.12), in: RoundedRectangle(cornerRadius: ApexStyle.badgeRadius))
                    .shadow(color: isSelected ? categoryTint.opacity(0.35) : .clear, radius: 4)
                
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.title)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                            .foregroundColor(ApexStyle.primary)
                            .lineLimit(1)
                        
                        Text(item.category.rawValue)
                            .font(.system(size: 9, weight: .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(categoryTint.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
                            .foregroundColor(categoryTint)
                    }
                    
                    if !item.subtitle.isEmpty {
                        Text(item.subtitle)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(ApexStyle.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                
                Spacer()
                
                if let hint = item.shortcutHint {
                    Text(hint)
                        .apexKeycap()
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                isSelected ? ApexStyle.accent.opacity(0.15) : (isHovered ? ApexStyle.subtleSurface : Color.clear),
                in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
            )
            .overlay(
                RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                    .stroke(isSelected ? ApexStyle.accent.opacity(0.4) : Color.clear, lineWidth: 0.75)
            )
            .animation(ApexStyle.hoverTransition, value: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.category.rawValue)：\(item.title)\(item.subtitle.isEmpty ? "" : "，\(item.subtitle)")\(item.shortcutHint.map { "，快捷键 \($0)" } ?? "")")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
    
    private var categoryTint: Color {
        switch item.category {
        case .session, .action: return ApexStyle.accent
        case .bookmark: return ApexStyle.warning
        case .snippet: return ApexStyle.success
        }
    }
}
