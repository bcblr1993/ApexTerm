import SwiftUI
import ApexCore

/// Spotlight-style Command Palette modal overlay for quick fuzzy navigation and action triggering
public struct CommandPaletteModalView: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @ObservedObject private var snapshotStore = WorkspaceSnapshotStore.shared
    @ObservedObject public var store: SessionStore
    @Binding public var isPresented: Bool
    public let onSelectAction: (CommandPaletteAction) -> Void
    
    @State private var searchQuery: String = ""
    @State private var selectedIndex: Int = 0
    @FocusState private var isInputFocused: Bool
    
    public init(
        store: SessionStore,
        isPresented: Binding<Bool>,
        onSelectAction: @escaping (CommandPaletteAction) -> Void
    ) {
        self.store = store
        self._isPresented = isPresented
        self.onSelectAction = onSelectAction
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
                default:
                    return "功能操作"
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
            let sub = s.isLocal ? "本机 Shell (\(s.username))" : "\(s.username)@\(s.host):\(s.port)"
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
    
    private var filteredItems: [CommandPaletteItem] {
        CommandPaletteSearchEngine.search(items: allItems, query: searchQuery, maxResults: 40)
    }
    
    public var body: some View {
        GeometryReader { geo in
            let availableWidth = geo.size.width > 0 ? geo.size.width : 620
            let availableHeight = geo.size.height > 0 ? geo.size.height : 500
            let horizontalInset: CGFloat = availableWidth < 460 ? ApexStyle.s3 : ApexStyle.s4
            let modalWidth = min(620, max(260, availableWidth - horizontalInset * 2))
            let isCompactFooter = modalWidth < 500
            let headerReserve: CGFloat = 50
            let footerReserve: CGFloat = isCompactFooter ? 60 : 38
            let maxListHeight = max(100, min(340, availableHeight - headerReserve - footerReserve))

            VStack(spacing: 0) {
                // Search Input Header
                HStack(spacing: ApexStyle.s3) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(ApexStyle.accent)
                        .accessibilityHidden(true)
                    
                    TextField("搜索会话、SFTP路径、快捷命令或功能... (可输入 > @ / # 快速过滤)", text: $searchQuery)
                        .font(.system(size: 14))
                        .textFieldStyle(.plain)
                        .focused($isInputFocused)
                        .accessibilityLabel("命令面板搜索框")
                        .onChange(of: searchQuery) { _, _ in
                            selectedIndex = 0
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
                
                // Search Results List
                if filteredItems.isEmpty {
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
        .onChange(of: filteredItems.count) { _, newCount in
            if newCount == 0 {
                selectedIndex = 0
            } else if selectedIndex >= newCount {
                selectedIndex = newCount - 1
            }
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

    @ViewBuilder
    private func footerBar(isCompact: Bool) -> some View {
        let navHints = HStack(spacing: ApexStyle.s3) {
            HStack(spacing: 4) {
                Text("↑↓").apexKeycap()
                Text("选择").font(.caption2).foregroundColor(ApexStyle.secondary).lineLimit(1)
            }
            HStack(spacing: 4) {
                Text("↵").apexKeycap()
                Text("确认执行").font(.caption2).foregroundColor(ApexStyle.secondary).lineLimit(1)
            }
        }
        let prefixHints = HStack(spacing: 6) {
            Text("> 功能").apexKeycap()
            Text("@ 主机").apexKeycap()
            Text("/ 目录").apexKeycap()
            Text("# 命令").apexKeycap()
        }
        let countText = Text("共 \(filteredItems.count) 条结果")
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
        guard !filteredItems.isEmpty else { return }
        let next = selectedIndex + delta
        if next < 0 {
            selectedIndex = filteredItems.count - 1
        } else if next >= filteredItems.count {
            selectedIndex = 0
        } else {
            selectedIndex = next
        }
    }
    
    private func executeCurrentSelection() {
        guard filteredItems.indices.contains(selectedIndex) else { return }
        let item = filteredItems[selectedIndex]
        isPresented = false
        onSelectAction(item.action)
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
            .offset(x: isSelected ? 2 : 0)
            .animation(ApexStyle.springSnappy, value: isSelected)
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
