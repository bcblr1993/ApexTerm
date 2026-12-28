import SwiftUI
import ApexCore

/// Shared non-clipping icon and accent color picker used by `FolderManagerSheet` popovers and `SidebarFolderStyleSheet`.
public struct FolderStylePickerContent: View {
    @ObservedObject private var themeSettings = AppSettings.shared

    public static let iconColumns: Int = 6
    public static let iconTileSize: CGFloat = 34
    public static let iconGridSpacing: CGFloat = 6
    public static let iconGridWidth: CGFloat =
        CGFloat(iconColumns) * iconTileSize + CGFloat(iconColumns - 1) * iconGridSpacing

    public static let colorSwatchHitSize: CGFloat = 24
    public static let colorRowSpacing: CGFloat = 6
    public static var colorRowWidth: CGFloat {
        let count = max(1, SessionFolder.presetColors.count)
        return CGFloat(count) * colorSwatchHitSize + CGFloat(count - 1) * colorRowSpacing
    }

    public static let horizontalPadding: CGFloat = 14
    public static let popoverWidth: CGFloat =
        max(iconGridWidth, colorRowWidth) + horizontalPadding * 2

    let defaultIcon: String
    let selectedIcon: String?
    let selectedColorHex: String?
    let showsResetButton: Bool
    let includesPadding: Bool
    let onSelect: (String?, String?) -> Void
    let onReset: () -> Void

    public init(
        defaultIcon: String,
        selectedIcon: String?,
        selectedColorHex: String?,
        showsResetButton: Bool = true,
        includesPadding: Bool = true,
        onSelect: @escaping (String?, String?) -> Void,
        onReset: @escaping () -> Void
    ) {
        self.defaultIcon = defaultIcon
        self.selectedIcon = selectedIcon
        self.selectedColorHex = selectedColorHex
        self.showsResetButton = showsResetButton
        self.includesPadding = includesPadding
        self.onSelect = onSelect
        self.onReset = onReset
    }

    private var effectiveIcon: String {
        selectedIcon ?? defaultIcon
    }

    private var previewAccent: Color {
        selectedColorHex.flatMap(Color.init(hex:)) ?? ApexStyle.accent
    }

    private var hasCustomStyle: Bool {
        selectedIcon != nil || selectedColorHex != nil
    }

    private var contentWidth: CGFloat {
        max(Self.iconGridWidth, Self.colorRowWidth)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("选择分组图标")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(ApexStyle.secondary)

            LazyVGrid(
                columns: Array(
                    repeating: GridItem(.fixed(Self.iconTileSize), spacing: Self.iconGridSpacing),
                    count: Self.iconColumns
                ),
                spacing: Self.iconGridSpacing
            ) {
                ForEach(SessionFolder.presetIcons, id: \.symbol) { item in
                    let isSelected = effectiveIcon == item.symbol
                    Button {
                        onSelect(item.symbol, selectedColorHex)
                    } label: {
                        Image(systemName: item.symbol)
                            .font(.system(size: 14, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? previewAccent : ApexStyle.primary.opacity(0.85))
                            .frame(width: Self.iconTileSize, height: Self.iconTileSize)
                            .background(
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(isSelected ? previewAccent.opacity(0.15) : ApexStyle.primary.opacity(0.045))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .stroke(
                                        isSelected ? previewAccent.opacity(0.65) : ApexStyle.border.opacity(0.45),
                                        lineWidth: isSelected ? 1 : 0.5
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .help(item.label)
                    .accessibilityLabel("图标 \(item.label)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .frame(width: Self.iconGridWidth)

            Divider()
                .frame(width: contentWidth)

            Text("选择强调色")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(ApexStyle.secondary)

            HStack(spacing: Self.colorRowSpacing) {
                ForEach(SessionFolder.presetColors, id: \.hex) { swatch in
                    let isSelected = selectedColorHex?.caseInsensitiveCompare(swatch.hex) == .orderedSame
                    let color = Color(hex: swatch.hex) ?? ApexStyle.accent
                    Button {
                        onSelect(selectedIcon, swatch.hex)
                    } label: {
                        ZStack {
                            if isSelected {
                                Circle()
                                    .stroke(color, lineWidth: 1.5)
                                    .frame(width: Self.colorSwatchHitSize - 1, height: Self.colorSwatchHitSize - 1)
                            }
                            Circle()
                                .fill(color)
                                .frame(width: 18, height: 18)
                                .overlay(
                                    Circle()
                                        .stroke(Color.black.opacity(0.10), lineWidth: 0.5)
                                )
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .frame(width: Self.colorSwatchHitSize, height: Self.colorSwatchHitSize)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(swatch.label)
                    .accessibilityLabel("强调色 \(swatch.label)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .frame(width: Self.colorRowWidth)

            if showsResetButton {
                HStack {
                    Spacer()
                    Button(action: onReset) {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 10, weight: .medium))
                            Text("恢复默认样式")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(hasCustomStyle ? ApexStyle.accent : ApexStyle.secondary.opacity(0.5))
                    }
                    .buttonStyle(.plain)
                    .disabled(!hasCustomStyle)
                }
                .padding(.top, 2)
            }
        }
        .frame(width: contentWidth, alignment: .leading)
        .padding(includesPadding ? Self.horizontalPadding : 0)
        .frame(width: includesPadding ? Self.popoverWidth : contentWidth, alignment: .leading)
    }
}

/// Dedicated sheet for creating, reordering, renaming, merging, styling, and deleting single-level session folders.
public struct FolderManagerSheet: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @ObservedObject var store: SessionStore
    var onFoldersChanged: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    @State private var newFolderName = ""
    @State private var newFolderIcon: String? = nil
    @State private var newFolderColorHex: String? = nil
    @State private var showingNewFolderStylePopover = false

    @State private var stylePopoverFolder: String? = nil
    @State private var folderToRename: String? = nil
    @State private var renameText = ""
    @State private var pendingMergeRename: (oldName: String, targetName: String)? = nil
    @State private var folderToDelete: String? = nil
    @State private var feedbackMessage: String? = nil
    @State private var isFeedbackWarning = false

    public init(
        store: SessionStore,
        onFoldersChanged: ((String) -> Void)? = nil
    ) {
        self.store = store
        self.onFoldersChanged = onFoldersChanged
    }

    private var orderedFolders: [String] {
        SidebarView.orderedFolderNames(
            sessions: store.sessions,
            folderRecords: store.folderRecords,
            extraFolders: store.folders
        )
    }

    private func sessionCount(in folder: String) -> Int {
        store.sessions.filter {
            SidebarView.normalizedFolder(of: $0).caseInsensitiveCompare(folder) == .orderedSame
        }.count
    }

    private var emptyCustomFolderCount: Int {
        orderedFolders.filter { folder in
            !SessionFolder.isProtectedDefaultFolder(folder) && sessionCount(in: folder) == 0
        }.count
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerView
            Divider()
            createFolderBar
            Divider()
            folderListView
            Divider()
            footerView
        }
        .frame(minWidth: 540, idealWidth: 600, maxWidth: 700, minHeight: 420, idealHeight: 500, maxHeight: 620)
        .background(ApexStyle.surface)
        .onExitCommand { dismiss() }
        .background(
            Button("") { dismiss() }
                .keyboardShortcut("w", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        )
        .alert(
            "重命名分组",
            isPresented: Binding(
                get: { folderToRename != nil },
                set: { if !$0 { folderToRename = nil } }
            )
        ) {
            TextField("新的分组名称", text: $renameText)
            Button("确定") {
                submitRename()
            }
            Button("取消", role: .cancel) {
                folderToRename = nil
            }
        } message: {
            if let old = folderToRename {
                Text("将重命名分组「\(old)」并同步更新其包含的 \(sessionCount(in: old)) 台主机。")
            }
        }
        .confirmationDialog(
            "目标分组已存在，是否合并？",
            isPresented: Binding(
                get: { pendingMergeRename != nil },
                set: { if !$0 { pendingMergeRename = nil } }
            )
        ) {
            if let merge = pendingMergeRename {
                Button("合并「\(merge.oldName)」到「\(merge.targetName)」") {
                    let result = store.renameFolder(from: merge.oldName, to: merge.targetName, allowMerge: true)
                    pendingMergeRename = nil
                    handleMutationFeedback(result)
                }
            }
            Button("取消", role: .cancel) {
                pendingMergeRename = nil
            }
        } message: {
            if let merge = pendingMergeRename {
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
                let count = sessionCount(in: target)
                Button("仅删除分组（将 \(count) 台主机移至「\(L10n.generalFolder)」）") {
                    let result = store.deleteFolder(named: target, mode: .moveSessionsToDefault)
                    folderToDelete = nil
                    handleMutationFeedback(result)
                }
                Button("同时删除组内 \(count) 台主机", role: .destructive) {
                    let result = store.deleteFolder(named: target, mode: .deleteSessions)
                    folderToDelete = nil
                    handleMutationFeedback(result)
                }
            }
            Button("取消", role: .cancel) {
                folderToDelete = nil
            }
        } message: {
            if let target = folderToDelete {
                let members = store.sessions.filter {
                    SidebarView.normalizedFolder(of: $0).caseInsensitiveCompare(target) == .orderedSame
                }
                let prodCount = members.filter { $0.environmentTier == .prod }.count
                let suffix = prodCount > 0 ? "（包含 \(prodCount) 台 [PROD] 生产主机）" : ""
                Text("分组「\(target)」当前包含 \(members.count) 台主机\(suffix)。可以选择保留主机到「\(L10n.generalFolder)」，或连同主机及其关联 SSH 隧道一并删除。")
            }
        }
    }

    @ViewBuilder
    private var headerView: some View {
        HStack(spacing: 12) {
            Image(systemName: "folder.badge.gearshape")
                .apexHeaderIcon()
            VStack(alignment: .leading, spacing: 2) {
                Text("管理会话分组")
                    .apexHeaderTitle()
                Text("共 \(orderedFolders.count) 个分组 · 用箭头排序，点画笔设置图标和颜色")
                    .font(.caption)
                    .foregroundStyle(ApexStyle.secondary)
                    .lineLimit(1)
            }
            Spacer()
            ApexIconButton(icon: "xmark", label: "关闭 (Esc)", size: 26, iconSize: 11) {
                dismiss()
            }
        }
        .padding(ApexStyle.s4)
        .background(ApexStyle.surface)
    }

    @ViewBuilder
    private var createFolderBar: some View {
        HStack(spacing: ApexStyle.s2) {
            Button {
                showingNewFolderStylePopover.toggle()
            } label: {
                let iconName = newFolderIcon ?? SessionFolder.defaultIcon(for: newFolderName)
                let iconColor = newFolderColorHex.flatMap(Color.init(hex:)) ?? (showingNewFolderStylePopover ? ApexStyle.accent : ApexStyle.secondary)
                Image(systemName: iconName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(iconColor)
                    .frame(width: 28, height: 28)
                    .background(
                        showingNewFolderStylePopover ? ApexStyle.accent.opacity(0.12) : ApexStyle.subtleSurface,
                        in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                            .stroke(
                                showingNewFolderStylePopover ? ApexStyle.accent.opacity(0.55) : ApexStyle.border.opacity(0.75),
                                lineWidth: 0.75
                            )
                    )
            }
            .buttonStyle(.plain)
            .help("选择新分组图标与颜色")
            .accessibilityLabel("选择新分组图标与颜色")
            .popover(isPresented: $showingNewFolderStylePopover, arrowEdge: .bottom) {
                FolderStylePickerContent(
                    defaultIcon: SessionFolder.defaultIcon(for: newFolderName),
                    selectedIcon: newFolderIcon,
                    selectedColorHex: newFolderColorHex,
                    onSelect: { icon, hex in
                        newFolderIcon = icon
                        newFolderColorHex = hex
                    },
                    onReset: {
                        newFolderIcon = nil
                        newFolderColorHex = nil
                        showingNewFolderStylePopover = false
                    }
                )
                .apexTheme()
                .onExitCommand { showingNewFolderStylePopover = false }
            }

            TextField("输入新分组名称（例如：阿里云华东、核心库）", text: $newFolderName)
                .textFieldStyle(.roundedBorder)
                .onSubmit { createNewFolder() }
                .accessibilityLabel("新分组名称")

            ApexActionButton(
                "新建分组",
                icon: "plus",
                tint: ApexStyle.accent,
                size: .regular,
                isProminent: true
            ) {
                createNewFolder()
            }
            .disabled(SessionFolder.normalizedName(newFolderName).isEmpty)
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, 10)
        .background(ApexStyle.subtleSurface.opacity(0.45))
    }

    @ViewBuilder
    private var folderListView: some View {
        let folders = orderedFolders
        if folders.isEmpty {
            ContentUnavailableView(
                "暂无自定义分组",
                systemImage: "folder",
                description: Text("在上方输入名称即可创建首个分组，也可直接在编辑会话时指定分组。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: ApexStyle.s2) {
                    ForEach(Array(folders.enumerated()), id: \.element) { index, folder in
                        folderRow(folder: folder, index: index, allFolders: folders)
                    }
                }
                .padding(ApexStyle.s4)
            }
        }
    }

    @ViewBuilder
    private func folderRow(folder: String, index: Int, allFolders: [String]) -> some View {
        let meta = store.folderMetadata(for: folder)
        let isProtected = SessionFolder.isProtectedDefaultFolder(folder)
        let count = sessionCount(in: folder)
        let iconName = meta?.icon ?? SessionFolder.defaultIcon(for: folder)
        let tintColor = meta?.colorHex.flatMap(Color.init(hex:)) ?? ApexStyle.secondary

        HStack(spacing: 10) {
            Image(systemName: iconName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tintColor)
                .frame(width: 26, height: 26)
                .background(tintColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(folder)
                        .font(ApexStyle.headlineFont)
                        .truncationMode(.middle)
                        .help(folder)
                        .foregroundStyle(ApexStyle.primary)
                        .lineLimit(1)
                    if isProtected {
                        Text("默认")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(ApexStyle.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(ApexStyle.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                    }
                    if count == 0 {
                        Text("空")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(ApexStyle.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(ApexStyle.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                    }
                }
                Text("\(count) 台主机")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(ApexStyle.secondary)
            }

            Spacer()

            let showMergeColumn = allFolders.count > 1
            let managementSlotCount = showMergeColumn ? 3 : 2
            let managementColumnWidth = CGFloat(managementSlotCount) * 24 + CGFloat(managementSlotCount - 1) * 4

            HStack(spacing: 4) {
                ApexIconButton(icon: "chevron.up", label: "上移分组 \(folder)", size: 24, iconSize: 10) {
                    moveFolder(at: index, offset: -1, in: allFolders)
                }
                .disabled(index == 0)

                ApexIconButton(icon: "chevron.down", label: "下移分组 \(folder)", size: 24, iconSize: 10) {
                    moveFolder(at: index, offset: 1, in: allFolders)
                }
                .disabled(index == allFolders.count - 1)

                ApexIconButton(
                    icon: "paintbrush",
                    label: "自定义图标与颜色 \(folder)",
                    size: 24,
                    iconSize: 10,
                    isSelected: stylePopoverFolder == folder
                ) {
                    stylePopoverFolder = (stylePopoverFolder == folder ? nil : folder)
                }
                .popover(
                    isPresented: Binding(
                        get: { stylePopoverFolder == folder },
                        set: { if !$0 && stylePopoverFolder == folder { stylePopoverFolder = nil } }
                    ),
                    arrowEdge: .bottom
                ) {
                    FolderStylePickerContent(
                        defaultIcon: SessionFolder.defaultIcon(for: folder),
                        selectedIcon: meta?.icon,
                        selectedColorHex: meta?.colorHex,
                        onSelect: { icon, hex in
                            store.updateFolderStyle(name: folder, icon: icon, colorHex: hex)
                        },
                        onReset: {
                            store.updateFolderStyle(name: folder, icon: nil, colorHex: nil)
                            stylePopoverFolder = nil
                        }
                    )
                    .apexTheme()
                    .onExitCommand { stylePopoverFolder = nil }
                }

                Rectangle()
                    .fill(ApexStyle.border.opacity(isProtected ? 0 : 0.5))
                    .frame(width: 1, height: 14)
                    .padding(.horizontal, 3)

                if !isProtected {
                    HStack(spacing: 4) {
                        ApexIconButton(icon: "pencil", label: "重命名分组 \(folder)", size: 24, iconSize: 10) {
                            folderToRename = folder
                            renameText = folder
                        }

                        if showMergeColumn {
                            let mergeTargets = allFolders.filter { $0.caseInsensitiveCompare(folder) != .orderedSame }
                            Menu {
                                ForEach(mergeTargets, id: \.self) { target in
                                    Button("合并到「\(target)」") {
                                        stylePopoverFolder = nil
                                        let result = store.mergeFolder(from: folder, into: target)
                                        handleMutationFeedback(result)
                                    }
                                }
                            } label: {
                                ApexMenuTrigger(icon: "arrow.triangle.merge", label: "合并分组 \(folder)", size: 24, iconSize: 10)
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .tint(ApexStyle.secondary)
                            .fixedSize()
                            .help("将此分组合并到其他分组")
                        }

                        ApexIconButton(icon: "trash", label: "删除分组 \(folder)", size: 24, iconSize: 10, tint: ApexStyle.error) {
                            if stylePopoverFolder == folder {
                                stylePopoverFolder = nil
                            }
                            if count == 0 {
                                let result = store.deleteFolder(named: folder, mode: .moveSessionsToDefault)
                                handleMutationFeedback(result)
                            } else {
                                folderToDelete = folder
                            }
                        }
                    }
                    .frame(width: managementColumnWidth, alignment: .trailing)
                } else {
                    Color.clear
                        .frame(width: managementColumnWidth, height: 24)
                        .accessibilityHidden(true)
                }
            }
        }
        .padding(.horizontal, ApexStyle.s3)
        .padding(.vertical, ApexStyle.sRow)
        .background(ApexStyle.subtleSurface.opacity(0.6), in: RoundedRectangle(cornerRadius: ApexStyle.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: ApexStyle.cardRadius)
                .strokeBorder(ApexStyle.border.opacity(0.55), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private var footerView: some View {
        HStack(spacing: ApexStyle.s2) {
            ApexActionButton(
                "\(L10n.pruneEmptyFoldersAction) (\(emptyCustomFolderCount))",
                icon: "sparkles",
                tint: ApexStyle.secondary,
                size: .regular
            ) {
                stylePopoverFolder = nil
                let removed = store.pruneEmptyFolders()
                if removed > 0 {
                    setFeedback("已清理 \(removed) 个空分组", warning: false)
                } else {
                    setFeedback("没有可清理的空分组", warning: false)
                }
            }
            .disabled(emptyCustomFolderCount == 0)

            if let msg = feedbackMessage {
                Text(msg)
                    .help(msg)
                    .font(.caption)
                    .foregroundStyle(isFeedbackWarning ? ApexStyle.warning : ApexStyle.success)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer()

            ApexActionButton(
                "完成",
                icon: "checkmark",
                tint: ApexStyle.accent,
                size: .regular,
                isProminent: true
            ) {
                dismiss()
            }
        }
        .padding(ApexStyle.s4)
        .background(ApexStyle.surface)
    }

    private func createNewFolder() {
        let result = store.createFolder(name: newFolderName, icon: newFolderIcon, colorHex: newFolderColorHex)
        switch result {
        case .created(let record):
            newFolderName = ""
            newFolderIcon = nil
            newFolderColorHex = nil
            setFeedback("已创建分组「\(record.name)」", warning: false)
            onFoldersChanged?("已创建分组「\(record.name)」")
        case .alreadyExists(let existing):
            setFeedback("分组「\(existing)」已存在", warning: true)
        case .invalidName:
            setFeedback("请输入有效的分组名称", warning: true)
        default:
            break
        }
    }

    private func submitRename() {
        guard let old = folderToRename else { return }
        let newName = SessionFolder.normalizedName(renameText)
        folderToRename = nil
        guard !newName.isEmpty else {
            setFeedback("分组名称不能为空", warning: true)
            return
        }
        if let target = store.renameFolderWouldMerge(from: old, to: newName) {
            pendingMergeRename = (old, target)
            return
        }
        let result = store.renameFolder(from: old, to: newName, allowMerge: false)
        handleMutationFeedback(result)
    }

    private func moveFolder(at index: Int, offset: Int, in folders: [String]) {
        let targetIndex = index + offset
        guard folders.indices.contains(index), folders.indices.contains(targetIndex) else { return }
        var reordered = folders
        let item = reordered.remove(at: index)
        reordered.insert(item, at: targetIndex)
        store.reorderFolders(reordered)
        setFeedback("已更新分组排序", warning: false)
    }

    private func handleMutationFeedback(_ result: FolderMutationResult) {
        switch result {
        case .created(let record):
            setFeedback("已创建分组「\(record.name)」", warning: false)
            onFoldersChanged?("已创建分组「\(record.name)」")
        case .renamed(_, let to, let count, let merged):
            let msg = merged ? "已将原分组合并至「\(to)」（\(count) 台主机）" : "已重命名为「\(to)」（\(count) 台主机）"
            setFeedback(msg, warning: false)
            onFoldersChanged?(msg)
        case .merged(let from, let into, let count):
            let msg = "已将「\(from)」合并至「\(into)」（移动 \(count) 台主机）"
            setFeedback(msg, warning: false)
            onFoldersChanged?(msg)
        case .deleted(let name, let count, let mode):
            let msg: String
            if count == 0 {
                msg = "已删除空分组「\(name)」"
            } else if mode == .moveSessionsToDefault {
                msg = "已删除分组「\(name)」，\(count) 台主机已移至「\(L10n.generalFolder)」"
            } else {
                msg = "已删除分组「\(name)」及其内 \(count) 台主机"
            }
            setFeedback(msg, warning: false)
            onFoldersChanged?(msg)
        case .protectedFolder:
            setFeedback("默认分组「\(L10n.generalFolder)」受保护，不可重命名或删除", warning: true)
        case .alreadyExists(let existing):
            setFeedback("分组「\(existing)」已存在", warning: true)
        case .invalidName:
            setFeedback("分组名称无效", warning: true)
        case .notFound:
            setFeedback("未找到指定分组", warning: true)
        }
    }

    private func setFeedback(_ msg: String, warning: Bool) {
        feedbackMessage = msg
        isFeedbackWarning = warning
    }
}
