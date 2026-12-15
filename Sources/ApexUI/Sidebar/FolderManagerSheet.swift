import SwiftUI
import ApexCore

private struct FolderStyleTarget: Identifiable {
    let id = UUID()
    let folderName: String
}

/// Dedicated sheet for creating, reordering, renaming, merging, styling, and deleting single-level session folders.
public struct FolderManagerSheet: View {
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
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(ApexStyle.accent)
                .frame(width: 40, height: 40)
                .background(ApexStyle.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 2) {
                Text("管理会话分组")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(ApexStyle.primary)
                Text("单层平级分组管理：支持新建、重命名、合并、调整排序及自定义图标颜色")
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
                let iconColor = newFolderColorHex.flatMap(Color.init(hex:)) ?? ApexStyle.accent
                Image(systemName: iconName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(iconColor)
                    .frame(width: 28, height: 28)
                    .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
                    .overlay(
                        RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                            .stroke(ApexStyle.border.opacity(0.75), lineWidth: 0.75)
                    )
            }
            .buttonStyle(.plain)
            .help("选择新分组图标与颜色")
            .accessibilityLabel("选择新分组图标与颜色")
            .popover(isPresented: $showingNewFolderStylePopover) {
                stylePickerView(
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
                LazyVStack(spacing: 6) {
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
                        .font(.system(size: 13, weight: .semibold))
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

            HStack(spacing: 4) {
                ApexIconButton(icon: "chevron.up", label: "上移分组 \(folder)", size: 24, iconSize: 10) {
                    moveFolder(at: index, offset: -1, in: allFolders)
                }
                .disabled(index == 0)

                ApexIconButton(icon: "chevron.down", label: "下移分组 \(folder)", size: 24, iconSize: 10) {
                    moveFolder(at: index, offset: 1, in: allFolders)
                }
                .disabled(index == allFolders.count - 1)

                ApexIconButton(icon: "paintbrush", label: "自定义图标与颜色 \(folder)", size: 24, iconSize: 10) {
                    stylePopoverFolder = folder
                }
                .popover(
                    isPresented: Binding(
                        get: { stylePopoverFolder == folder },
                        set: { if !$0 && stylePopoverFolder == folder { stylePopoverFolder = nil } }
                    )
                ) {
                    stylePickerView(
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
                }

                if !isProtected {
                    ApexIconButton(icon: "pencil", label: "重命名分组 \(folder)", size: 24, iconSize: 10) {
                        folderToRename = folder
                        renameText = folder
                    }

                    let mergeTargets = allFolders.filter { $0.caseInsensitiveCompare(folder) != .orderedSame }
                    if !mergeTargets.isEmpty {
                        Menu {
                            ForEach(mergeTargets, id: \.self) { target in
                                Button("合并到「\(target)」") {
                                    let result = store.mergeFolder(from: folder, into: target)
                                    handleMutationFeedback(result)
                                }
                            }
                        } label: {
                            ApexMenuTrigger(icon: "arrow.triangle.merge", label: "合并分组 \(folder)", size: 24, iconSize: 10)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("将此分组合并到其他分组")
                    }

                    ApexIconButton(icon: "trash", label: "删除分组 \(folder)", size: 24, iconSize: 10, tint: ApexStyle.error) {
                        if count == 0 {
                            let result = store.deleteFolder(named: folder, mode: .moveSessionsToDefault)
                            handleMutationFeedback(result)
                        } else {
                            folderToDelete = folder
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(ApexStyle.subtleSurface.opacity(0.6), in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
        .overlay(
            RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                .stroke(ApexStyle.border.opacity(0.55), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private func stylePickerView(
        selectedIcon: String?,
        selectedColorHex: String?,
        onSelect: @escaping (String?, String?) -> Void,
        onReset: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("选择分组图标")
                .font(.caption.weight(.semibold))
                .foregroundStyle(ApexStyle.secondary)

            LazyVGrid(columns: Array(repeating: GridItem(.fixed(28), spacing: 6), count: 6), spacing: 6) {
                ForEach(SessionFolder.presetIcons, id: \.symbol) { item in
                    let isSelected = selectedIcon == item.symbol
                    Button {
                        onSelect(item.symbol, selectedColorHex)
                    } label: {
                        Image(systemName: item.symbol)
                            .font(.system(size: 13))
                            .foregroundStyle(isSelected ? ApexStyle.accent : ApexStyle.primary)
                            .frame(width: 28, height: 28)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(isSelected ? ApexStyle.accent.opacity(0.16) : ApexStyle.subtleSurface)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(item.label)
                    .accessibilityLabel("图标 \(item.label)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }

            Divider()

            Text("选择强调色")
                .font(.caption.weight(.semibold))
                .foregroundStyle(ApexStyle.secondary)

            HStack(spacing: 8) {
                ForEach(SessionFolder.presetColors, id: \.hex) { swatch in
                    let isSelected = selectedColorHex?.caseInsensitiveCompare(swatch.hex) == .orderedSame
                    let color = Color(hex: swatch.hex) ?? ApexStyle.accent
                    Button {
                        onSelect(selectedIcon, swatch.hex)
                    } label: {
                        Circle()
                            .fill(color)
                            .frame(width: 18, height: 18)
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
                Spacer()
                Button("恢复默认样式", action: onReset)
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
        .padding(12)
        .frame(width: 230)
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
