import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ApexCore
import ApexSSH
import os


/// High-performance integrated SFTP file manager (electerm-style with OSC 7 sync and drag-and-drop upload/download)
public struct SFTPView: View {
    @ObservedObject var themeSettings = AppSettings.shared
    @Binding public var currentPath: String
    @Binding public var isLinkageEnabled: Bool
    public let session: SSHSessionProtocol?
    public let connectionState: SSHConnectionState
    public let tabID: UUID?
    public let paneID: UUID?
    public let isTabActive: Bool

    struct PendingExternalEditRequest: Identifiable {
        let id = UUID()
        let item: SFTPItem
        let editorBundleID: String?
        let editorAppURL: URL?
    }

    struct PendingRenameOverwrite: Identifiable {
        let id = UUID()
        let item: SFTPItem
        let newName: String
    }

    public enum SFTPSortField: String, CaseIterable, Sendable {
        case name
        case size
        case date
    }

    public enum SFTPSortOrder: String, CaseIterable, Sendable {
        case ascending
        case descending
    }

    public enum SFTPNoticeKind: Sendable, Equatable {
        case success
        case info
        case warning
        case error
        case cancelled
    }

    @State var items: [SFTPItem] = []
    @State var isLoading = false
    @State var selectedPaths: Set<String> = []
    @State var batchItemsToDelete: [SFTPItem]? = nil
    @State var searchFilter = ""
    @State private var tableSortOrder = [KeyPathComparator(\SFTPItem.name)]
    @State private var displayItems: [SFTPItem] = []
    @State var isFilterVisible = false
    @State private var pathInput = ""
    @State private var isEditingPath = false
    @State private var isDualPaneEnabled = false
    @State private var localDualPanePath = FileManager.default.homeDirectoryForCurrentUser.path
    @State var tailingLogItem: SFTPItem? = nil
    @State var pendingLargeLogTailPrompt: SFTPItem? = nil
    @State private var lastDidBecomeActiveReloadAt: Date = .distantPast
    @State var windowReference = WindowReference()
    @FocusState private var isPathFocused: Bool
    @FocusState var isFilterFocused: Bool
    @State var editingFile: SFTPItem?
    @State var editorContent = ""
    @State var editorDocumentMeta = QuickEditorDocumentMeta()
    @State private var isDropTargeted = false
    @State var transferNotice: String?
    @State var transferNoticeToken = UUID()
    @State var transferNoticeKind: SFTPNoticeKind = .info
    @State var transferNoticeIsTransferOutcome = false
    @State var creationFailureDetails: String?
    @State var creationFailureNotice: String?
    @State var isShowingCreationFailure = false
    @State private var loadError: String?
    @State var isOpeningEditor = false
    @State private var localTransferDrawerExpanded = false
    private let externalTransferDrawerExpanded: Binding<Bool>?
    private var transferDrawerExpandedBinding: Binding<Bool> {
        externalTransferDrawerExpanded ?? $localTransferDrawerExpanded
    }
    @State private var loadTask: Task<Void, Never>?
    @State private var loadGeneration: Int = 0
    
    // Sort and visibility
    @State private var showHiddenFiles = AppSettings.shared.showHiddenFiles
    @ObservedObject private var bookmarkManager = SFTPBookmarkManager.shared
    @ObservedObject var externalEditManager = ExternalEditSessionManager.shared
    @State var isShowingExternalEditPopover = false
    @State private var installedEditors: [ExternalEditorApp] = []
    
    // File operations state
    @State var itemToDelete: SFTPItem?
    @State var itemToRename: SFTPItem?
    @State var renameText = ""
    @State var isShowingRenameAlert = false
    @State var itemToChmod: SFTPItem?
    @State var chmodText = "755"
    @State var chmodRecursive = false
    @State var isShowingChmodAlert = false
    @State var newFolderName = ""
    @State var isShowingNewFolderAlert = false
    @State var newFileName = ""
    @State var isShowingNewFileAlert = false
    @State var inspectingItem: SFTPItem? = nil
    @State var itemToSymlink: SFTPItem? = nil
    @State var symlinkNameText = ""
    @State var isShowingSymlinkAlert = false
    @State var pendingLargeExternalEdit: PendingExternalEditRequest? = nil
    @State var pendingRenameOverwrite: PendingRenameOverwrite? = nil
    @State private var conflictResolutionSession: ExternalEditSessionManager.ActiveEditSession? = nil
    @State private var lastExternalEditStatuses: [UUID: ExternalEditSessionManager.SyncStatus] = [:]
    @State var symlinkTargetKinds: [String: SFTPRemoteOperations.SFTPSymlinkTargetKind] = [:]

    // Remote search (find / grep -F) & Archive / Extract (v1.24.0)
    @State var isRemoteSearchVisible = false
    @State var remoteSearchMode: SFTPSearchMode = .filename
    @State var remoteSearchQuery = ""
    @State var remoteSearchHits: [SFTPSearchHit] = []
    @State var isSearchingRemote = false
    @State var remoteSearchError: String? = nil
    @State var remoteSearchDidReturnEmpty = false
    @State var remoteSearchTask: Task<Void, Never>? = nil
    @FocusState var isRemoteSearchFocused: Bool
    @State var editorInitialLine: Int? = nil

    @State var archiveTargetItems: [SFTPItem] = []
    @State var archiveFormat: SFTPArchiveFormat = .tarGz
    @State var archiveOutputName: String = ""
    @State var isShowingArchiveAlert = false
    @State var itemToExtract: SFTPItem? = nil
    @State var isShowingExtractConfirm = false

    // v1.37.0 Native Quick Look & Directory Compare/Sync
    @State var isShowingFolderCompareSheet = false
    @State var quickLookFallbackSessionID = UUID()

    var quickLookSessionID: UUID {
        session?.session.id ?? tabID ?? quickLookFallbackSessionID
    }
    var isEditingPathActive: Bool { isEditingPath || isPathFocused }
    var isDualPaneActive: Bool { isDualPaneEnabled }
    var currentLocalDualPanePath: String { localDualPanePath }
    var currentShowHiddenFiles: Bool { showHiddenFiles }

    public init(
        currentPath: Binding<String>,
        isLinkageEnabled: Binding<Bool> = .constant(true),
        session: SSHSessionProtocol?,
        connectionState: SSHConnectionState = .connected,
        tabID: UUID? = nil,
        paneID: UUID? = nil,
        isTabActive: Bool = true,
        isTransferDrawerExpanded: Binding<Bool>? = nil
    ) {
        self._currentPath = currentPath
        self._isLinkageEnabled = isLinkageEnabled
        self.session = session
        self.connectionState = connectionState
        self.tabID = tabID
        self.paneID = paneID
        self.isTabActive = isTabActive
        self.externalTransferDrawerExpanded = isTransferDrawerExpanded
    }

    private var pathControls: some View {
        HStack(alignment: .center, spacing: 6) {
            // Folder icon & Interactive Path Breadcrumbs
            ApexIconButton(
                icon: "folder.fill",
                label: "前往文件夹 (⌘L)",
                size: 24,
                iconSize: 12
            ) {
                // Only suppress the ⌘L keyboard shortcut when focus is inside a terminal view;
                // explicit mouse clicks on the button must always open remote path editing.
                if NSApp.currentEvent?.type == .keyDown,
                   let responder = NSApp.keyWindow?.firstResponder,
                   String(describing: type(of: responder)).contains("NativeTerminalView") {
                    return
                }
                pathInput = currentPath
                isEditingPath = true
                isPathFocused = true
            }
            .keyboardShortcut("l", modifiers: .command)

            SFTPPathBreadcrumbBar(
                currentPath: $currentPath,
                pathInput: $pathInput,
                isEditingPath: $isEditingPath,
                isFocused: $isPathFocused,
                placeholder: L10n.remotePath
            ) { target in
                if target != currentPath {
                    currentPath = target
                }
            }

            // SFTP Quick Bookmarks & Directory Presets Menu
            let trimmedCurrentPath = currentPath.trimmingCharacters(in: .whitespacesAndNewlines)
            let isCustomBookmarked = bookmarkManager.customBookmarks.contains(where: { $0.path == trimmedCurrentPath })
            Menu {
                Section("系统常用目录预设") {
                    ForEach(SFTPBookmarkManager.defaultPresets) { bookmark in
                        Button {
                            currentPath = bookmark.path
                            pathInput = bookmark.path
                        } label: {
                            Label(bookmark.name, systemImage: bookmark.iconName)
                        }
                    }
                }
                
                if !bookmarkManager.customBookmarks.isEmpty {
                    Section("我的书签收藏") {
                        ForEach(bookmarkManager.customBookmarks) { bookmark in
                            Button {
                                currentPath = bookmark.path
                                pathInput = bookmark.path
                            } label: {
                                Label(bookmark.name, systemImage: bookmark.iconName)
                            }
                        }
                    }
                }
                
                Divider()
                
                if isCustomBookmarked {
                    Button(role: .destructive) {
                        if let b = bookmarkManager.customBookmarks.first(where: { $0.path == trimmedCurrentPath }) {
                            bookmarkManager.removeCustomBookmark(id: b.id)
                        }
                    } label: {
                        Label("取消收藏当前路径", systemImage: "star.slash")
                    }
                } else if !trimmedCurrentPath.isEmpty {
                    Button {
                        bookmarkManager.addCustomBookmark(name: trimmedCurrentPath, path: trimmedCurrentPath)
                    } label: {
                        Label("收藏当前路径到书签", systemImage: "star")
                    }
                }
            } label: {
                ApexMenuTrigger(
                    icon: isCustomBookmarked ? "star.fill" : "bookmark",
                    label: "常用目录预设与书签快速跳转",
                    size: 24,
                    iconSize: 11,
                    tint: isCustomBookmarked ? ApexStyle.warning : nil
                )
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("常用目录预设与书签快速跳转")

            ApexIconButton(
                icon: "doc.on.doc",
                label: "复制当前路径",
                size: 24,
                iconSize: 11
            ) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(currentPath, forType: .string)
            }
            .disabled(currentPath.isEmpty)
        }
    }

    private func fileActions(compact: Bool) -> some View {
        HStack(alignment: .center, spacing: compact ? 4 : 6) {
            SFTPToolbarChip(
                title: isLinkageEnabled ? L10n.linkageOn : L10n.linkageOff,
                compact: compact,
                isHighlighted: isLinkageEnabled
            ) {
                isLinkageEnabled.toggle()
            } icon: {
                Image(systemName: "link")
                    .font(.system(size: 11, weight: .medium))
                    .opacity(isLinkageEnabled ? 1.0 : 0.45)
            }
            .accessibilityLabel(isLinkageEnabled ? L10n.linkageOn : L10n.linkageOff)
            .accessibilityAddTraits(isLinkageEnabled ? .isSelected : [])
            .help(isLinkageEnabled ? L10n.linkageHelpOn : L10n.linkageHelpOff)

            Divider().frame(height: 14)

            // Actions
            ApexIconButton(
                icon: "arrow.up",
                label: L10n.parentDirectory,
                size: 24,
                iconSize: 11
            ) {
                navigateUp()
            }
            .disabled(connectionState != .connected)

            if isLoading {
                ApexMiniSpinner(size: 12, lineWidth: 1.6, tint: ApexStyle.accent)
                    .frame(width: 24, height: 24)
            } else {
                ApexIconButton(
                    icon: "arrow.clockwise",
                    label: L10n.refreshDirectory,
                    size: 24,
                    iconSize: 11
                ) {
                    loadDirectory(path: currentPath)
                }
                .disabled(connectionState != .connected)
            }

            Divider().frame(height: 14)

            SFTPToolbarChip(
                title: L10n.uploadFile,
                compact: compact,
                isHighlighted: false
            ) {
                uploadAction()
            } icon: {
                Image(systemName: "arrow.up.doc")
                    .font(.system(size: 11, weight: .medium))
            }
            .accessibilityLabel(L10n.uploadFile)
            .help(L10n.uploadFile)
            .disabled(connectionState != .connected)

            Menu {
                Button("新建文件夹", systemImage: "folder.badge.plus") {
                    newFolderName = ""
                    isShowingNewFolderAlert = true
                }
                .disabled(connectionState != .connected)
                Button("新建文件", systemImage: "doc.badge.plus") {
                    newFileName = ""
                    isShowingNewFileAlert = true
                }
                .disabled(connectionState != .connected)
                Divider()
                Button("目录对比同步…", systemImage: "arrow.left.arrow.right.square") {
                    isShowingFolderCompareSheet = true
                }
                .disabled(connectionState != .connected)
                Divider()
                Toggle("显示隐藏文件", isOn: $showHiddenFiles)
            } label: {
                ApexMenuTrigger(
                    icon: "ellipsis",
                    label: "新建文件、文件夹及隐藏文件",
                    size: 24,
                    iconSize: 11
                )
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("新建文件、文件夹及隐藏文件")
            .accessibilityIdentifier("ellipsis")

            ApexIconButton(
                icon: "line.3.horizontal.decrease",
                label: "筛选当前文件夹",
                size: 24,
                iconSize: 11,
                isSelected: isFilterVisible
            ) {
                isFilterVisible.toggle()
            }
            .accessibilityLabel("筛选文件")

            ApexIconButton(
                icon: "doc.text.magnifyingglass",
                label: "远端搜索 (⌘⇧F)",
                size: 24,
                iconSize: 11,
                isSelected: isRemoteSearchVisible
            ) {
                if isRemoteSearchVisible {
                    closeRemoteSearch()
                } else {
                    isRemoteSearchVisible = true
                    isRemoteSearchFocused = true
                }
            }
            .help("在远端目录按文件名或内容搜索 (⌘⇧F)")
            .disabled(connectionState != .connected)

            SFTPToolbarChip(
                title: "双栏",
                compact: compact,
                isHighlighted: isDualPaneEnabled
            ) {
                withAnimation(ApexStyle.springSnappy) {
                    isDualPaneEnabled.toggle()
                }
            } icon: {
                Image(systemName: "rectangle.split.2x1")
                    .font(.system(size: 11, weight: .medium))
            }
            .accessibilityLabel("切换本地与远端双栏对比视图")
            .accessibilityAddTraits(isDualPaneEnabled ? .isSelected : [])
            .help("显示或隐藏本地目录侧边对比栏")

            ApexIconButton(
                icon: "arrow.left.arrow.right.square",
                label: "目录对比同步…",
                size: 24,
                iconSize: 11,
                isSelected: isShowingFolderCompareSheet
            ) {
                isShowingFolderCompareSheet = true
            }
            .help("目录对比同步…")
            .disabled(connectionState != .connected)

            Divider().frame(height: 14)

            if !tabExternalEditSessions.isEmpty {
                externalEditToolbarButton(compact: compact)
            }

            // Transfer records drawer toggle button
            TransferToolbarButton(isExpanded: transferDrawerExpandedBinding, compact: compact)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func fileBrowser(toolbarWidth: CGFloat) -> some View {
        VStack(spacing: 0) {
            // AnyLayout preserves the editable path control and its focus as
            // the window crosses the single-row / two-row boundary.
            let layout = toolbarWidth < 680
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 8))
            layout {
                pathControls
                if toolbarWidth < 680 {
                    ViewThatFits(in: .horizontal) {
                        fileActions(compact: true)
                        ScrollView(.horizontal, showsIndicators: false) {
                            fileActions(compact: true)
                        }
                        .frame(height: 26)
                    }
                } else {
                    fileActions(compact: toolbarWidth < 880)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, ApexStyle.s4)
            .padding(.vertical, 8)
            .background(ApexStyle.surface)
            .background {
                Group {
                    Button("") { showHiddenFiles.toggle() }
                        .keyboardShortcut(".", modifiers: [.command, .shift])
                        .accessibilityHidden(true)
                    Button("") {
                        if isRemoteSearchVisible {
                            closeRemoteSearch()
                        } else if connectionState == .connected {
                            isRemoteSearchVisible = true
                            isRemoteSearchFocused = true
                        }
                    }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                    .accessibilityHidden(true)
                }
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
            }

            Divider()

            if let notice = transferNotice {
                let isFailure = transferNoticeKind == .error
                let noticeTint: Color = {
                    switch transferNoticeKind {
                    case .success: return ApexStyle.success
                    case .info: return ApexStyle.accent
                    case .warning: return ApexStyle.warning
                    case .error: return ApexStyle.error
                    case .cancelled: return ApexStyle.secondary
                    }
                }()
                let noticeIcon: String = {
                    switch transferNoticeKind {
                    case .success: return "checkmark.circle.fill"
                    case .info: return "arrow.triangle.2.circlepath"
                    case .warning: return "exclamationmark.circle.fill"
                    case .error: return "exclamationmark.triangle.fill"
                    case .cancelled: return "minus.circle.fill"
                    }
                }()
                let isCreationFailure = (creationFailureNotice == notice && creationFailureDetails != nil)
                let isTransferOutcome = !isCreationFailure && transferNoticeIsTransferOutcome

                HStack(spacing: 8) {
                    Image(systemName: noticeIcon)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(noticeTint)
                        .frame(width: 14, alignment: .center)

                    Text(notice)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(isFailure ? ApexStyle.error : ApexStyle.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(notice)

                    Spacer(minLength: 8)

                    if isCreationFailure {
                        Button("查看详情") {
                            isShowingCreationFailure = true
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(ApexStyle.error)
                        .fixedSize(horizontal: true, vertical: false)
                        .help("点击查看创建失败原因与完整远端错误")
                    } else if isTransferOutcome {
                        Button("查看传输记录") {
                            withAnimation(ApexStyle.springSnappy) {
                                transferDrawerExpandedBinding.wrappedValue = true
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ApexStyle.accent)
                        .fixedSize(horizontal: true, vertical: false)
                        .help("点击打开传输任务记录抽屉")
                    }

                    ApexIconButton(
                        icon: "xmark",
                        label: "关闭提示",
                        size: 20,
                        iconSize: 9.5
                    ) {
                        clearNotice()
                    }
                }
                .padding(.horizontal, ApexStyle.s4)
                .frame(height: 30)
                .background {
                    ZStack {
                        ApexStyle.subtleSurface
                        noticeTint.opacity(0.08)
                    }
                }
                .transition(.opacity)

                Divider()
            }

            if let conflictSession = tabExternalEditSessions.first(where: { $0.status.isConflict }) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(ApexStyle.warning)
                    Text("外部编辑冲突：\(conflictSession.fileName) 在服务器上已被修改，自动上传已暂停")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(ApexStyle.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button("解决冲突") {
                        conflictResolutionSession = conflictSession
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ApexStyle.warning)
                    .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, ApexStyle.s4)
                .frame(height: 30)
                .background {
                    ZStack {
                        ApexStyle.subtleSurface
                        ApexStyle.warning.opacity(0.10)
                    }
                }

                Divider()
            }

            // Search filter bar
            if isFilterVisible || !searchFilter.isEmpty {
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        TextField(L10n.filterFiles, text: $searchFilter)
                            .focused($isFilterFocused)
                            .onExitCommand {
                                dismissFilterBar()
                            }
                            .task {
                                await Task.yield()
                                if isFilterVisible { isFilterFocused = true }
                            }
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .frame(maxWidth: .infinity)

                        if !searchFilter.isEmpty {
                            ApexIconButton(
                                icon: "xmark.circle.fill",
                                label: "清除文件筛选",
                                size: 18,
                                iconSize: 11
                            ) {
                                searchFilter = ""
                                isFilterFocused = true
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(minWidth: 80, maxWidth: .infinity, minHeight: 24, maxHeight: 24, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                            .fill(ApexStyle.subtleSurface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                            .stroke(isFilterFocused ? ApexStyle.accent.opacity(0.85) : ApexStyle.border.opacity(0.65), lineWidth: isFilterFocused ? 1.25 : 0.75)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        isFilterFocused = true
                    }

                    ApexIconButton(
                        icon: "xmark",
                        label: "关闭文件筛选",
                        size: 24,
                        iconSize: 10
                    ) {
                        dismissFilterBar()
                    }
                }
                .padding(.horizontal, ApexStyle.s4)
                .padding(.vertical, 6)
                .background(ApexStyle.subtleSurface)

                Divider()
            }

            if isRemoteSearchVisible {
                remoteSearchBar(toolbarWidth: toolbarWidth)
            }
            // Files table with Drag & Drop upload & download + non-blocking embedded transfer drawer
            GeometryReader { contentGeo in
                let drawerMode = SFTPTransferDrawerLayout.resolve(
                    isExpanded: transferDrawerExpandedBinding.wrappedValue,
                    availableHeight: contentGeo.size.height
                )
                ZStack(alignment: .bottom) {
                    VStack(spacing: 0) {
                        Group {
                            if isDualPaneEnabled {
                                SFTPDualPaneLayout(
                                    local: LocalDualPaneView(
                                        localPath: $localDualPanePath,
                                        remotePath: currentPath,
                                        remoteItems: items,
                                        isRemoteConnected: connectionState == .connected,
                                        hasSelectedRemoteItems: !SFTPItem.modifiableSelection(from: items, selectedPaths: selectedPaths).isEmpty,
                                        onUploadURLs: { urls in
                                            requestBatchUpload(urls, targetDirectory: currentPath)
                                        },
                                        onDownloadSelectedRemoteToLocal: { localDir in
                                            let selected = SFTPItem.modifiableSelection(from: items, selectedPaths: selectedPaths)
                                            downloadBatchAction(selected, targetDirectory: localDir)
                                        },
                                        onDownloadRemoteItemsToLocal: { remoteTargets, localDir in
                                            downloadBatchAction(remoteTargets, targetDirectory: localDir)
                                        }
                                    ),
                                    remote: fileTableContainer
                                )
                            } else {
                                fileTableContainer
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        if case .dockedSplit(let drawerHeight) = drawerMode {
                            Divider()
                            TransferDrawer(isExpanded: transferDrawerExpandedBinding)
                                .frame(maxWidth: .infinity)
                                .frame(height: drawerHeight)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }

                    if case .fillSFTPArea = drawerMode {
                        TransferDrawer(isExpanded: transferDrawerExpandedBinding)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ApexStyle.surface)

            if !transferDrawerExpandedBinding.wrappedValue {
                TransferInlineProgressBar(isDrawerExpanded: transferDrawerExpandedBinding)
            }
        }
    }

    // A short split pane only has room for a single status line. Keep retry accessible there too.
    private func filePanelStatus(_ title: String, icon: String? = nil, detail: String? = nil,
                                 retry: (() -> Void)? = nil) -> some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: ApexStyle.s2) {
                if let icon {
                    Image(systemName: icon).apexHeaderIcon()
                } else {
                    ApexMiniSpinner(size: 18, lineWidth: 2, tint: ApexStyle.accent)
                }
                Text(title).font(ApexStyle.headlineFont)
                if let detail {
                    Text(verbatim: detail)
                        .font(ApexStyle.captionFont)
                        .foregroundStyle(ApexStyle.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                }
                if let retry { ApexActionButton("重试", action: retry) }
            }
            .padding(ApexStyle.s3)
            HStack(spacing: ApexStyle.s2) {
                if let icon {
                    Image(systemName: icon).foregroundStyle(ApexStyle.accent)
                } else {
                    ApexMiniSpinner(size: 12, lineWidth: 1.5, tint: ApexStyle.accent)
                }
                Text(title).font(ApexStyle.captionFont).lineLimit(1)
                if let retry { ApexActionButton("重试", action: retry) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .help(detail ?? title)
    }

    private var fileTableContainer: some View {
        ZStack {
                if connectionState != .connected {
                    Group {
                        if case .connecting = connectionState {
                            filePanelStatus("正在等待会话连接…")
                        } else {
                            filePanelStatus("会话尚未连接", icon: "network.slash", detail: "SSH 连接建立后将自动加载远程目录")
                        }
                    }
                    .contentShape(Rectangle())
                } else if let loadError {
                    filePanelStatus("无法读取远程文件", icon: "wifi.exclamationmark", detail: loadError) {
                        loadDirectory(path: currentPath)
                    }
                    .contentShape(Rectangle())
                    .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                        handleDropUpload(providers: providers)
                        return true
                    }
                } else if filteredItems.isEmpty {
                    // Finder can activate the app mid-drag. Preserve one native
                    // destination across refreshes until the directory has rows.
                    ZStack {
                        if items.isEmpty && isLoading {
                            filePanelStatus(L10n.loadingFiles)
                        } else {
                            filePanelStatus(searchFilter.isEmpty ? "文件夹为空" : "没有匹配的文件",
                                            icon: searchFilter.isEmpty ? "folder" : "magnifyingglass")
                        }
                    }
                    .opacity(isDropTargeted ? 0 : 1)
                    .overlay {
                        SFTPFileDropTarget(targeted: $isDropTargeted) { urls in
                            requestBatchUpload(urls, targetDirectory: currentPath)
                        }
                        .accessibilityHidden(true)
                    }
                } else {
                    Table(of: SFTPItem.self, selection: $selectedPaths, sortOrder: $tableSortOrder) {
                        TableColumn("名称", value: \.name) { item in
                            HStack(spacing: 6) {
                                Image(systemName: fileIcon(for: item))
                                    .font(.system(size: 12))
                                    .frame(width: 16, alignment: .center)
                                    .foregroundStyle(selectedPaths.contains(item.path) ? Color.primary : fileColor(for: item))
                                Text(item.name)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }.help(item.path)
                        }
                        .width(min: 120, ideal: 280)
                        TableColumn("权限") { item in
                            Text(item.permissionString).font(.caption.monospaced())
                        }.width(min: 65, ideal: 90, max: 120)
                        TableColumn("大小", value: \.size) { item in
                            Text(item.formattedSize).font(.caption.monospacedDigit())
                        }.width(min: 55, ideal: 85, max: 120)
                        TableColumn("修改时间", value: \.modificationDate) { item in
                            Text(formatDate(item.modificationDate)).font(.caption.monospacedDigit())
                        }.width(min: 110, ideal: 145, max: 180)
                    } rows: {
                        ForEach(filteredItems) { item in
                            if item.name == ".." {
                                TableRow(item)
                            } else {
                                TableRow(item).itemProvider { handleDragDownload(for: item) }
                            }
                        }
                    }
                    // Keep the system's semantic selection foreground instead of inheriting a theme's fixed text color.
                    .foregroundStyle(Color.primary)
                    .background(
                        SFTPOutlineViewDragDropBridge(
                            items: filteredItems,
                            session: session,
                            acceptsDrops: connectionState == .connected,
                            onDropURLs: { urls in
                                requestBatchUpload(urls, targetDirectory: currentPath)
                            },
                            onStatusChange: { notice in
                                self.applyDragExportNotice(notice)
                            },
                            onOpenSelected: {
                                handleKeyboardOpenSelection()
                            },
                            onNavigateUp: {
                                navigateUp()
                            },
                            onDeleteSelected: {
                                handleKeyboardDeleteSelection()
                            },
                            onRefresh: {
                                loadDirectory(path: currentPath)
                            },
                            onQuickInspect: {
                                handleKeyboardQuickLookSelection()
                            }
                        )
                        .frame(width: 0, height: 0)
                    )
                    .contextMenu(forSelectionType: String.self) { ids in
                        if ids.count == 1, let path = ids.first, let item = items.first(where: { $0.path == path }) {
                            fileContextActions(item)
                        } else if ids.count > 1 {
                            batchContextActions(for: ids)
                        }
                    } primaryAction: { ids in
                        if let path = ids.first, let item = items.first(where: { $0.path == path }) {
                            handleDoubleClick(item)
                        }
                    }
                    .contextMenu {
                        Button("新建文件夹") {
                            newFolderName = ""
                            isShowingNewFolderAlert = true
                        }
                        Button("新建文件") {
                            newFileName = ""
                            isShowingNewFileAlert = true
                        }
                        Divider()
                        Button("目录对比同步…") {
                            isShowingFolderCompareSheet = true
                        }
                        .disabled(connectionState != .connected)
                        Button("修改当前目录权限 (chmod)...") {
                            itemToChmod = nil
                            chmodText = "755"
                            chmodRecursive = false
                            isShowingChmodAlert = true
                        }
                        Divider()
                        Button(action: { showHiddenFiles.toggle() }) {
                            Label(showHiddenFiles ? "隐藏点文件 (⌘⇧.)" : "显示点文件 (⌘⇧.)", systemImage: showHiddenFiles ? "eye.fill" : "eye.slash")
                        }
                        Button(action: { loadDirectory(path: currentPath) }) {
                            Label("刷新目录", systemImage: "arrow.clockwise")
                        }
                    }
                }

                // Visual overlay when dragging local file into SFTP panel
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(ApexStyle.accent, lineWidth: 3)
                        .background(ApexStyle.accent.opacity(0.12))
                        .overlay(
                            VStack(spacing: 8) {
                                Image(systemName: "arrow.down.doc.fill")
                                    .font(.system(size: 36))
                                    .foregroundColor(ApexStyle.accent)
                                Text("松开鼠标上传至当前目录 (\(currentPath))")
                                    .font(.headline)
                                    .foregroundColor(ApexStyle.accent)
                            }
                        )
                        .allowsHitTesting(false)
                }
                if isOpeningEditor {
                    ZStack {
                        Color.black.opacity(0.08)
                        VStack(spacing: 8) {
                            ApexMiniSpinner(size: 18, lineWidth: 2, tint: ApexStyle.accent)
                            Text("正在读取远程文件…")
                                .font(.caption)
                                .foregroundStyle(ApexStyle.secondary)
                        }
                        .padding(18)
                        .apexPanel()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }


            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ApexStyle.surface)
    }

    private var observedFileBrowser: some View {
        GeometryReader { available in
            fileBrowser(toolbarWidth: available.size.width)
        }
        .background(WindowReferenceView(reference: windowReference).frame(width: 0, height: 0))
        .alert("创建失败", isPresented: $isShowingCreationFailure) {
            Button("好", role: .cancel) {}
        } message: {
            Text(creationFailureDetails ?? "")
        }
        .onChange(of: isFilterVisible) { _, visible in
            if !visible { isFilterFocused = false; searchFilter = "" }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("TriggerSFTPFind"))) { _ in
            guard let window = windowReference.window, window === NSApp.keyWindow else { return }
            let tableHasFocus = (window.firstResponder as? NSTableView)?.tableColumns.count == 4
            guard isPathFocused || isFilterFocused || tableHasFocus else { return }
            let alreadyVisible = isFilterVisible
            isPathFocused = false
            isFilterVisible = true
            if alreadyVisible { isFilterFocused = true }
        }
        .onChange(of: items) { _, _ in updateDisplayItems() }
        .onChange(of: searchFilter) { _, _ in updateDisplayItems() }
        .onChange(of: showHiddenFiles) { _, newValue in
            if themeSettings.showHiddenFiles != newValue {
                themeSettings.showHiddenFiles = newValue
            }
            updateDisplayItems()
        }
        .onChange(of: themeSettings.showHiddenFiles) { _, newValue in
            if showHiddenFiles != newValue {
                showHiddenFiles = newValue
            }
        }
        .onChange(of: tableSortOrder) { _, _ in updateDisplayItems() }
        .onDisappear {
            loadGeneration &+= 1
            loadTask?.cancel()
            remoteSearchTask?.cancel()
            remoteSearchTask = nil
            SFTPQuickLookController.shared.cleanupSessionCache(sessionId: quickLookSessionID)
        }
        .onAppear {
            showHiddenFiles = themeSettings.showHiddenFiles
            pathInput = currentPath
            if installedEditors.isEmpty {
                installedEditors = ExternalEditSessionManager.installedEditors()
            }
            lastExternalEditStatuses = Dictionary(uniqueKeysWithValues: tabExternalEditSessions.map { ($0.id, $0.status) })
            lastDidBecomeActiveReloadAt = Date()
            updateDisplayItems()
            loadDirectory(path: currentPath)
        }
        .onChange(of: tabExternalEditSessions) { _, sessions in
            for editSession in sessions {
                let previous = lastExternalEditStatuses[editSession.id]
                if previous != editSession.status {
                    switch editSession.status {
                    case .error(let message):
                        setNotice("外部编辑同步失败（\(editSession.fileName)）：\(message)", kind: .error)
                    case .conflict:
                        setNotice("检测到远端冲突（\(editSession.fileName)）：服务器文件已被修改，已暂停自动上传", kind: .warning)
                        if conflictResolutionSession == nil {
                            conflictResolutionSession = editSession
                        }
                    default:
                        break
                    }
                }
            }
            lastExternalEditStatuses = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0.status) })
            if sessions.isEmpty {
                isShowingExternalEditPopover = false
                conflictResolutionSession = nil
            } else if let currentConflict = conflictResolutionSession,
                      let updated = sessions.first(where: { $0.id == currentConflict.id }) {
                if updated.status.isConflict {
                    conflictResolutionSession = updated
                } else {
                    conflictResolutionSession = nil
                }
            }
        }
        .onChange(of: paneID) { _, _ in
            symlinkTargetKinds.removeAll()
            loadDirectory(path: currentPath)
        }
        .onChange(of: isTabActive) { _, active in
            if active && isLinkageEnabled {
                loadDirectory(path: currentPath)
            }
        }
        .onChange(of: selectedPaths) { _, paths in
            guard paths.count == 1,
                  let path = paths.first,
                  let item = items.first(where: { $0.path == path }),
                  item.isSymlink,
                  symlinkTargetKinds[item.path] == nil,
                  let session,
                  Self.shouldLoadDirectory(for: connectionState) else { return }
            Task {
                let kind = await Self.probeSymlinkTarget(for: item, session: session)
                await MainActor.run {
                    self.symlinkTargetKinds[item.path] = kind
                }
            }
        }
        .onChange(of: currentPath) { oldPath, newPath in
            // Focus alone is not an edit: follow directory changes until a draft differs.
            if !isPathFocused || pathInput == oldPath { pathInput = newPath }
            symlinkTargetKinds.removeAll()
            loadDirectory(path: newPath)
        }
        .onChange(of: connectionState == .connected) { wasConnected, isNowConnected in
            if isNowConnected && !wasConnected {
                loadDirectory(path: currentPath)
            } else if !isNowConnected {
                loadGeneration &+= 1
                loadTask?.cancel()
                remoteSearchTask?.cancel()
                remoteSearchTask = nil
                isSearchingRemote = false
                remoteSearchHits = []
                remoteSearchError = nil
                remoteSearchDidReturnEmpty = false
                isLoading = false
                if !items.isEmpty { items = [] }
                if !displayItems.isEmpty { displayItems = [] }
                if !selectedPaths.isEmpty { selectedPaths = [] }
                if !symlinkTargetKinds.isEmpty { symlinkTargetKinds.removeAll() }
                isDropTargeted = false
                SFTPQuickLookController.shared.cleanupSessionCache(sessionId: quickLookSessionID)
            }
        }
        .onChange(of: {
            if case .connecting = connectionState { return true }
            return false
        }()) { _, isConnecting in
            if isConnecting && loadError != nil {
                loadError = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("SFTPDirectoryRefreshNeeded"))) { notification in
            if let myTabID = tabID, let notifTabID = notification.userInfo?["tabId"] as? UUID {
                guard myTabID == notifTabID else { return }
            }
            if let path = notification.object as? String, !path.isEmpty {
                let parent = (path as NSString).deletingLastPathComponent
                let normalizedPath = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
                let normalizedCurrent = currentPath.hasSuffix("/") && currentPath.count > 1 ? String(currentPath.dropLast()) : currentPath
                let normalizedParent = parent.hasSuffix("/") && parent.count > 1 ? String(parent.dropLast()) : parent
                guard normalizedPath == normalizedCurrent || normalizedParent == normalizedCurrent || path == "~" else { return }
            }
            loadDirectory(path: currentPath)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !isDropTargeted && isLinkageEnabled && isTabActive && Date().timeIntervalSince(lastDidBecomeActiveReloadAt) >= 5.0 {
                lastDidBecomeActiveReloadAt = Date()
                loadDirectory(path: currentPath)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AppLockManager.appDidLockNotification)) { _ in
            editingFile = nil
            tailingLogItem = nil
            inspectingItem = nil
            isShowingFolderCompareSheet = false
            isShowingChmodAlert = false
            pendingLargeLogTailPrompt = nil
            isShowingExternalEditPopover = false
            conflictResolutionSession = nil
            isShowingRenameAlert = false
            isShowingNewFolderAlert = false
            isShowingNewFileAlert = false
            isShowingSymlinkAlert = false
            isShowingArchiveAlert = false
            itemToDelete = nil
            batchItemsToDelete = []
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.openDetectedRemoteFileNotification)) { notification in
            guard let notifTabID = notification.userInfo?["tabId"] as? UUID else { return }
            if let myTabID = tabID, myTabID != notifTabID { return }
            guard let path = notification.userInfo?["path"] as? String, !path.isEmpty else { return }
            let line = notification.userInfo?["line"] as? Int
            openDetectedRemotePath(path, lineNumber: line)
        }
    }

    public var body: some View {
        observedFileBrowser
        .sheet(item: $editingFile) { item in
            QuickEditorView(
                item: item,
                content: $editorContent,
                documentMeta: $editorDocumentMeta,
                initialLine: editorInitialLine,
                onSave: { newContent in
                    try await saveEditedFileAsync(item, content: newContent)
                },
                onReload: {
                    try await reloadFileContentAsync(item)
                }
            )
            .apexTheme()
        }
        .sheet(item: $tailingLogItem) { item in
            RemoteLogTailSheet(item: item, session: session)
                .apexTheme()
        }
        .confirmationDialog(
            "日志文件超过 1 MB，暂不支持直接在线编辑",
            isPresented: isShowingLargeLogTailPrompt,
            presenting: pendingLargeLogTailPrompt
        ) { item in
            Button("实时追踪日志") {
                pendingLargeLogTailPrompt = nil
                tailingLogItem = item
            }
            Button(DistributionChannel.current == .appStore ? "下载并保存…" : L10n.downloadToDownloads) {
                pendingLargeLogTailPrompt = nil
                downloadAction(item)
            }
            Button("取消", role: .cancel) {
                pendingLargeLogTailPrompt = nil
            }
        } message: { item in
            Text("「\(item.name)」大小为 \(item.formattedSize)（超过 1 MB）。您可以直接使用实时追踪日志 (tail -f) 查看最新输出，或下载到本地查看。")
        }
        .confirmationDialog(
            "文件较大，确定使用外部编辑器打开？",
            isPresented: isShowingLargeExternalEditConfirmation,
            presenting: pendingLargeExternalEdit
        ) { request in
            Button("继续下载并打开 (\(request.item.formattedSize))") {
                pendingLargeExternalEdit = nil
                openInExternalEditor(
                    request.item,
                    editorBundleID: request.editorBundleID,
                    editorAppURL: request.editorAppURL,
                    confirmedLargeFile: true
                )
            }
            Button("取消", role: .cancel) {
                pendingLargeExternalEdit = nil
            }
        } message: { request in
            Text("「\(request.item.name)」大小为 \(request.item.formattedSize)（超过 50 MB），下载与保存同步将占用较多时间与本地临时磁盘空间。")
        }
        .confirmationDialog(
            "目标文件已存在，确定覆盖？",
            isPresented: isShowingRenameOverwriteConfirmation,
            presenting: pendingRenameOverwrite
        ) { request in
            Button("覆盖「\(request.newName)」", role: .destructive) {
                pendingRenameOverwrite = nil
                performRename(item: request.item, newName: request.newName, confirmedOverwrite: true)
            }
            Button("取消", role: .cancel) {
                pendingRenameOverwrite = nil
            }
        } message: { request in
            Text("当前目录中已存在名为「\(request.newName)」的文件，重命名将会覆盖其内容。")
        }
        .confirmationDialog(
            "检测到远端文件冲突",
            isPresented: isShowingConflictResolutionDialog,
            presenting: conflictResolutionSession
        ) { conflictSession in
            Button("拉取远端最新版本") {
                conflictResolutionSession = nil
                Task {
                    await externalEditManager.resolveConflictReloadRemote(id: conflictSession.id)
                }
            }
            Button("强制覆盖远端", role: .destructive) {
                conflictResolutionSession = nil
                Task {
                    await externalEditManager.resolveConflictForceOverwrite(id: conflictSession.id)
                }
            }
            Button("稍后处理", role: .cancel) {
                conflictResolutionSession = nil
            }
        } message: { conflictSession in
            Text("「\(conflictSession.fileName)」在您本地编辑期间已被服务器上的其他进程修改。请选择拉取远端最新版本或用本地版本强制覆盖。")
        }
        .alert(archiveFormat.menuTitle, isPresented: $isShowingArchiveAlert) {
            TextField("归档文件名", text: $archiveOutputName)
                .autocorrectionDisabled()
            Button("压缩") {
                performArchive(items: archiveTargetItems, format: archiveFormat, archiveName: archiveOutputName)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将在 \(currentPath) 中把选中的 \(archiveTargetItems.count) 个项目打包为 \(archiveFormat.fileExtension)")
        }
        .confirmationDialog(
            "解压到当前目录？",
            isPresented: $isShowingExtractConfirm,
            presenting: itemToExtract
        ) { item in
            Button("解压「\(item.name)」到 \(currentPath)") {
                performExtract(item)
            }
            Button("取消", role: .cancel) {
                itemToExtract = nil
            }
        } message: { item in
            Text("将把「\(item.name)」解压至 \(currentPath)（同名文件可能被覆盖）。")
        }
        .sheet(item: $inspectingItem) { item in
            SFTPFileInspectorSheet(item: item, session: session)
                .apexTheme()
        }
        .sheet(isPresented: $isShowingFolderCompareSheet) {
            SFTPFolderCompareSheet(
                initialLocalPath: isDualPaneEnabled
                    ? localDualPanePath
                    : NativeSSHSession.expandPath(AppSettings.shared.defaultDownloadDirectory),
                remotePath: currentPath,
                remoteItems: items,
                includeHiddenFiles: showHiddenFiles,
                session: session,
                tabID: tabID
            ) { snapshot in
                handleFolderCompareSyncCompletion(snapshot)
            }
            .apexTheme()
        }
        .alert("创建软链接 (ln -s)", isPresented: $isShowingSymlinkAlert) {
            TextField("链接名称", text: $symlinkNameText)
                .autocorrectionDisabled()
            Button("创建") {
                if let item = itemToSymlink {
                    performCreateSymlink(targetItem: item, linkName: symlinkNameText)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("在当前目录创建指向「\(itemToSymlink?.name ?? "")」的符号链接")
        }
        .confirmationDialog(
            "确定删除？",
            isPresented: isShowingDeleteConfirmation,
            presenting: itemToDelete
        ) { item in
            Button("永久删除「\(item.name)」", role: .destructive) {
                performDelete(item)
            }
            Button("取消", role: .cancel) {
                itemToDelete = nil
            }
        } message: { item in
            Text("将从远程服务器永久删除「\(item.name)」\(item.isDirectory ? "及其内部所有文件" : "")，此操作不可撤销。")
        }
        .confirmationDialog(
            "确定批量删除？",
            isPresented: isShowingBatchDeleteConfirmation,
            presenting: batchItemsToDelete
        ) { targetItems in
            Button("永久删除选中的 \(targetItems.count) 个项目", role: .destructive) {
                performBatchDelete(targetItems)
            }
            Button("取消", role: .cancel) {
                batchItemsToDelete = nil
            }
        } message: { targetItems in
            Text("将从远程服务器永久删除选中的 \(targetItems.count) 个项目及其内部所有内容，此操作不可撤销。")
        }
        .alert("新建文件夹", isPresented: $isShowingNewFolderAlert) {
            TextField("文件夹名称", text: $newFolderName)
                .autocorrectionDisabled()
            Button("创建") {
                performCreateFolder(name: newFolderName)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("在当前目录 (\(currentPath)) 下创建新文件夹")
        }
        .alert("新建空白文件", isPresented: $isShowingNewFileAlert) {
            TextField("文件名 (例如 test.sh)", text: $newFileName)
                .autocorrectionDisabled()
            Button("创建") {
                performCreateFile(name: newFileName)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("在当前目录 (\(currentPath)) 下创建空白文件")
        }
        .alert("重命名", isPresented: $isShowingRenameAlert) {
            TextField("新名称", text: $renameText)
                .autocorrectionDisabled()
            Button("确定") {
                if let item = itemToRename {
                    performRename(item: item, newName: renameText)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("输入「\(itemToRename?.name ?? "")」的新名称")
        }
        .sheet(isPresented: $isShowingChmodAlert) {
            let trimmedMode = chmodText.trimmingCharacters(in: .whitespacesAndNewlines)
            let isValidMode = SFTPRemoteOperations.isValidOctalPermissions(trimmedMode)
            let supportsRecursive = (itemToChmod?.isDirectory ?? true)
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: ApexStyle.s3) {
                    Image(systemName: "lock.doc").apexHeaderIcon()
                    Text("修改权限 (chmod)").apexHeaderTitle()
                }

                Text(itemToChmod.map { "修改「\($0.name)」的访问权限（例如：文件夹推荐 755，普通文件推荐 644）" }
                     ?? "修改当前目录 (\(currentPath)) 的访问权限（推荐 755 赋予读写与遍历权限）")
                    .font(.caption)
                    .foregroundColor(ApexStyle.secondary)

                TextField("八进制权限代码 (如 755, 0644, 1777)", text: $chmodText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13, design: .monospaced))
                    .autocorrectionDisabled()

                if !trimmedMode.isEmpty && !isValidMode {
                    Text("请输入 3~4 位有效八进制权限码（每位 0-7，如 755 或 0644）")
                        .font(.caption)
                        .foregroundColor(ApexStyle.error)
                }

                if supportsRecursive {
                    Toggle("递归应用到子目录和文件 (chmod -R)", isOn: $chmodRecursive)
                        .font(.subheadline)
                }

                HStack {
                    Spacer()
                    ApexActionButton("取消", tint: ApexStyle.secondary, size: .regular) {
                        isShowingChmodAlert = false
                    }
                    .keyboardShortcut(.cancelAction)
                    ApexActionButton("应用权限", icon: "checkmark", size: .regular, isProminent: true) {
                        let target = itemToChmod?.path ?? currentPath
                        let recursive = supportsRecursive && chmodRecursive
                        isShowingChmodAlert = false
                        performChmod(targetPath: target, mode: chmodText, recursive: recursive)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValidMode)
                }
            }
            .padding(ApexStyle.s4)
            .frame(minWidth: 380, idealWidth: 420)
            .apexTheme()
        }
    }

    private var isShowingLargeLogTailPrompt: Binding<Bool> {
        Binding<Bool>(
            get: { pendingLargeLogTailPrompt != nil },
            set: { if !$0 { pendingLargeLogTailPrompt = nil } }
        )
    }

    private var isShowingLargeExternalEditConfirmation: Binding<Bool> {
        Binding<Bool>(
            get: { pendingLargeExternalEdit != nil },
            set: { if !$0 { pendingLargeExternalEdit = nil } }
        )
    }

    private var isShowingRenameOverwriteConfirmation: Binding<Bool> {
        Binding<Bool>(
            get: { pendingRenameOverwrite != nil },
            set: { if !$0 { pendingRenameOverwrite = nil } }
        )
    }

    private var isShowingConflictResolutionDialog: Binding<Bool> {
        Binding<Bool>(
            get: { conflictResolutionSession != nil },
            set: { if !$0 { conflictResolutionSession = nil } }
        )
    }

    private var isShowingDeleteConfirmation: Binding<Bool> {
        Binding<Bool>(
            get: { itemToDelete != nil },
            set: { isPresented in if !isPresented { itemToDelete = nil } }
        )
    }

    private var isShowingBatchDeleteConfirmation: Binding<Bool> {
        Binding<Bool>(
            get: { batchItemsToDelete != nil },
            set: { isPresented in if !isPresented { batchItemsToDelete = nil } }
        )
    }

    private var filteredItems: [SFTPItem] { displayItems }

    func updateDisplayItems() {
        displayItems = items.filter {
            (showHiddenFiles || !$0.name.hasPrefix(".") || $0.name == "..") &&
            (searchFilter.isEmpty || $0.name.localizedCaseInsensitiveContains(searchFilter))
        }.sorted { a, b in
            if a.name == ".." || b.name == ".." { return a.name == ".." && b.name != ".." }
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            for comparator in tableSortOrder {
                let result = comparator.compare(a, b)
                if result != .orderedSame { return result == .orderedAscending }
            }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    @ViewBuilder
    private func fileContextActions(_ item: SFTPItem) -> some View {
        if item.isParentNavigationEntry {
            Button("返回上级目录") {
                navigateUp()
            }
            Divider()
            Button(L10n.copyRemotePath) {
                selectedPaths = [item.path]
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.path, forType: .string)
            }
        } else {
            Button(DistributionChannel.current == .appStore ? "下载并保存…" : L10n.downloadToDownloads) {
                selectedPaths = [item.path]
                downloadAction(item)
            }
            if !item.isDirectory {
                let knownSymlinkKind = item.isSymlink ? symlinkTargetKinds[item.path] : nil
                let symlinkBlocksFileEdit = (knownSymlinkKind == .directory || knownSymlinkKind == .broken)
                Button {
                    selectedPaths = [item.path]
                    triggerQuickLook(for: item)
                } label: {
                    Label("快速预览 (Quick Look)", systemImage: "eye")
                }
                .disabled(connectionState != .connected || symlinkBlocksFileEdit)
                Button(L10n.quickViewEdit) {
                    selectedPaths = [item.path]
                    openEditor(item)
                }
                .disabled(symlinkBlocksFileEdit)
                Button("实时追踪日志 (tail -f)") {
                    selectedPaths = [item.path]
                    tailingLogItem = item
                }
                .disabled(connectionState != .connected || symlinkBlocksFileEdit)
                Menu("使用外部编辑器打开") {
                    Button {
                        selectedPaths = [item.path]
                        openInExternalEditor(item, editorBundleID: "", editorAppURL: nil)
                    } label: {
                        Label("系统默认应用", systemImage: "arrow.up.forward.app")
                    }

                    let editors = installedEditors.isEmpty ? ExternalEditSessionManager.installedEditors() : installedEditors
                    if !editors.isEmpty {
                        Divider()
                        ForEach(editors) { editor in
                            let isPreferred = externalEditManager.preferredEditorBundleID == editor.bundleID
                            Button {
                                selectedPaths = [item.path]
                                openInExternalEditor(item, editorBundleID: editor.bundleID, editorAppURL: editor.appURL)
                            } label: {
                                Label(
                                    isPreferred ? "\(editor.name)（首选）" : editor.name,
                                    systemImage: isPreferred ? "checkmark.circle" : "app"
                                )
                            }
                        }
                    }

                    Divider()
                    Button {
                        selectedPaths = [item.path]
                        chooseExternalEditorAndOpen(item)
                    } label: {
                        Label("选择应用...", systemImage: "folder")
                    }
                }
                .disabled(connectionState != .connected || symlinkBlocksFileEdit)
            }
            Button("属性与校验和 (SHA-256)...") {
                selectedPaths = [item.path]
                inspectingItem = item
            }
            if item.isModifiableRemoteItem {
                Divider()
                Button("重命名...") {
                    selectedPaths = [item.path]
                    itemToRename = item
                    renameText = item.name
                    isShowingRenameAlert = true
                }
                Button("修改权限 (chmod)...") {
                    selectedPaths = [item.path]
                    itemToChmod = item
                    chmodText = item.isDirectory ? "755" : "644"
                    chmodRecursive = false
                    isShowingChmodAlert = true
                }
                Button("创建副本") {
                    selectedPaths = [item.path]
                    performServerSideDuplicate(item)
                }
                Button("创建软链接…") {
                    selectedPaths = [item.path]
                    itemToSymlink = item
                    symlinkNameText = "\(item.name)-link"
                    isShowingSymlinkAlert = true
                }
                Divider()
                Menu("压缩 / 解压") {
                    Button(SFTPArchiveFormat.tarGz.menuTitle) {
                        archiveTargetItems = [item]
                        archiveFormat = .tarGz
                        archiveOutputName = "\(item.name).tar.gz"
                        isShowingArchiveAlert = true
                    }
                    Button(SFTPArchiveFormat.zip.menuTitle) {
                        archiveTargetItems = [item]
                        archiveFormat = .zip
                        archiveOutputName = "\(item.name).zip"
                        isShowingArchiveAlert = true
                    }
                    if !item.isDirectory && SFTPRemoteOperations.isSupportedArchiveName(item.name) {
                        Divider()
                        Button("解压到当前目录...") {
                            itemToExtract = item
                            isShowingExtractConfirm = true
                        }
                    }
                }
                Button(role: .destructive) {
                    selectedPaths = [item.path]
                    itemToDelete = item
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
            Divider()
            Button(L10n.copyRemotePath) {
                selectedPaths = [item.path]
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.path, forType: .string)
            }
        }
    }

    @ViewBuilder
    private func batchContextActions(for ids: Set<String>) -> some View {
        let selectedItems = SFTPItem.modifiableSelection(from: items, selectedPaths: ids)
        if !selectedItems.isEmpty {
            Button("下载选中的 \(selectedItems.count) 个项目") {
                downloadBatchAction(selectedItems)
            }
            Menu("压缩选中的 \(selectedItems.count) 个项目") {
                Button(SFTPArchiveFormat.tarGz.menuTitle) {
                    archiveTargetItems = selectedItems
                    archiveFormat = .tarGz
                    archiveOutputName = "archive.tar.gz"
                    isShowingArchiveAlert = true
                }
                Button(SFTPArchiveFormat.zip.menuTitle) {
                    archiveTargetItems = selectedItems
                    archiveFormat = .zip
                    archiveOutputName = "archive.zip"
                    isShowingArchiveAlert = true
                }
            }
            Divider()
            Button(role: .destructive) {
                batchItemsToDelete = selectedItems
            } label: {
                Label("删除选中的 \(selectedItems.count) 个项目", systemImage: "trash")
            }
            Divider()
        }
        Button("复制所有选中远程路径") {
            let paths = items.filter { ids.contains($0.path) && !$0.isParentNavigationEntry }.map(\.path)
            let joined = paths.joined(separator: "\n")
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(joined, forType: .string)
        }
    }



    static func shouldLoadDirectory(for state: SSHConnectionState) -> Bool {
        state == .connected
    }

    func loadDirectory(path: String) {
        guard let s = session else { return }
        guard Self.shouldLoadDirectory(for: connectionState) else {
            loadGeneration &+= 1
            loadTask?.cancel()
            isLoading = false
            if case .connecting = connectionState {
                loadError = nil
            }
            return
        }
        loadGeneration &+= 1
        let generation = loadGeneration
        isLoading = true
        loadError = nil
        selectedPaths = []
        loadTask?.cancel()
        loadTask = Task {
            do {
                let fetched = try await s.listDirectory(path: path)
                await MainActor.run {
                    guard !Task.isCancelled,
                          generation == self.loadGeneration,
                          Self.shouldLoadDirectory(for: self.connectionState) else { return }
                    self.items = fetched
                    self.updateDisplayItems()
                    self.isLoading = false
                }
            } catch {
                await MainActor.run {
                    guard !Task.isCancelled,
                          generation == self.loadGeneration,
                          Self.shouldLoadDirectory(for: self.connectionState) else { return }
                    self.items = []
                    self.updateDisplayItems()
                    self.loadError = error.localizedDescription
                    self.isLoading = false
                }
            }
        }
    }

    func navigateUp() {
        let p = (currentPath as NSString).deletingLastPathComponent
        currentPath = p.isEmpty ? "/" : p
    }

    func handleDoubleClick(_ item: SFTPItem) {
        if item.isParentNavigationEntry {
            navigateUp()
        } else if item.isDirectory {
            currentPath = item.path
        } else if item.isSymlink {
            Task {
                if let s = session, (try? await s.listDirectory(path: item.path)) != nil {
                    await MainActor.run {
                        currentPath = item.path
                    }
                } else {
                    await MainActor.run {
                        openEditor(item)
                    }
                }
            }
        } else {
            openEditor(item)
        }
    }

}

// A narrow window must not push the remote table outside the accessible viewport.
struct SFTPDualPaneLayout<Local: View, Remote: View>: View {
    let local: Local
    let remote: Remote

    var body: some View {
        GeometryReader { available in
            let localMinimum: CGFloat = 280 // Breadcrumb, title and four toolbar buttons.
            let remoteMinimum: CGFloat = 260
            let dividerAllowance: CGFloat = 10
            ScrollView(.horizontal) {
                HSplitView {
                    local.frame(minWidth: localMinimum, idealWidth: 300)
                    remote.frame(minWidth: remoteMinimum, maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(width: max(available.size.width, localMinimum + remoteMinimum + dividerAllowance))
                .frame(maxHeight: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
    }
}
