import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ApexCore
import ApexSSH

extension SFTPView {
    /// Resolve a configured destination and retain its grant through queue construction.
    func downloadDirectoryAccess() throws -> FileAccessLease {
        let configured = URL(fileURLWithPath: NativeSSHSession.expandPath(AppSettings.shared.defaultDownloadDirectory))
        if DistributionChannel.current != .appStore {
            let access = try FileAccessStore.shared.acquire(configured)
            guard FileManager.default.isWritableFile(atPath: access.url.path) else {
                access.close()
                throw CocoaError(.fileWriteNoPermission)
            }
            return access
        }
        // A writable Downloads URL in App Sandbox can be inside the hidden
        // container. User documents must always have an explicit destination.
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "选择下载文件的保存目录"
        panel.prompt = "选择目录"
        guard panel.runModal() == .OK, let url = panel.url else { throw CancellationError() }
        try FileAccessStore.shared.remember(url, isDirectory: true)
        let access = try FileAccessStore.shared.acquire(url)
        guard FileManager.default.isWritableFile(atPath: access.url.path) else {
            access.close()
            throw CocoaError(.fileWriteNoPermission)
        }
        AppSettings.shared.defaultDownloadDirectory = access.url.path
        return access
    }

    func downloadDestinationAccess(_ item: SFTPItem) throws -> FileAccessLease {
        if DistributionChannel.current == .appStore && !item.isDirectory {
            let panel = NSSavePanel()
            panel.title = "保存下载文件"
            panel.message = "选择下载文件的保存位置"
            panel.nameFieldStringValue = item.name
            panel.canCreateDirectories = true
            panel.prompt = "保存"
            guard panel.runModal() == .OK, let url = panel.url else { throw CancellationError() }
            // A new file has no persistent bookmark yet. Retain the panel's
            // transient grant until the asynchronous transfer has finished.
            return try FileAccessStore.shared.prepareSelectedSave(url)
        }
        let directory = try downloadDirectoryAccess()
        defer { directory.close() }
        let destination = TransferManager.shared.availableDownloadURL(in: directory.url, fileName: item.name)
        return try FileAccessStore.shared.acquire(destination)
    }

    func dismissFilterBar() {
        isFilterFocused = false
        isFilterVisible = false
        searchFilter = ""
        Task { @MainActor in
            await Task.yield()
            guard let window = windowReference.window else { return }
            @MainActor func fileTable(in view: NSView) -> NSTableView? {
                if let table = view as? NSTableView, table.tableColumns.count == 4 { return table }
                for child in view.subviews {
                    if let table = fileTable(in: child) { return table }
                }
                return nil
            }
            if let content = window.contentView, let table = fileTable(in: content) {
                window.makeFirstResponder(table)
            }
        }
    }

    func clearNotice() {
        transferNotice = nil
        transferNoticeKind = .info
        transferNoticeIsTransferOutcome = false
        creationFailureNotice = nil
    }

    func setNotice(
        _ message: String,
        kind: SFTPNoticeKind,
        isTransferOutcome: Bool = false,
        autoDismissAfter seconds: TimeInterval? = nil
    ) {
        if creationFailureNotice != message {
            creationFailureNotice = nil
        }
        let token = UUID()
        transferNoticeToken = token
        transferNotice = message
        transferNoticeKind = kind
        transferNoticeIsTransferOutcome = isTransferOutcome
        if let seconds {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                if self.transferNoticeToken == token {
                    self.clearNotice()
                }
            }
        }
    }

    func downloadBatchAction(_ targetItems: [SFTPItem], targetDirectory: URL? = nil) {
        guard let s = session, Self.shouldLoadDirectory(for: connectionState), !targetItems.isEmpty else { return }
        let access: FileAccessLease
        do {
            if let targetDirectory {
                access = try FileAccessStore.shared.acquire(targetDirectory)
                guard FileManager.default.isWritableFile(atPath: access.url.path) else {
                    access.close()
                    throw CocoaError(.fileWriteNoPermission)
                }
            } else {
                access = try downloadDirectoryAccess()
            }
        }
        catch is CancellationError { return }
        catch {
            setNotice("无法访问下载目录：\(error.localizedDescription)", kind: .error)
            return
        }
        let downloads = access.url
        clearNotice()
        let tracker = SFTPBatchTracker(total: targetItems.count)
        tracker.addCompletionHandler {
            access.close()
        }
        for item in targetItems {
            let localURL = TransferManager.shared.availableDownloadURL(in: downloads, fileName: item.name)
            TransferManager.shared.enqueueDownload(
                session: s,
                remotePath: item.path,
                localURL: localURL,
                totalBytes: item.isDirectory ? 0 : Int64(clamping: item.size),
                onCompleted: nil,
                onResult: { result in
                    let outcome: SFTPBatchTracker.Outcome = switch result {
                    case .success: .succeeded
                    case .failure(let error): error is CancellationError ? .cancelled : .failed
                    }
                    let snapshot = tracker.record(outcome)
                    Task { @MainActor in
                        if snapshot.isDone {
                            if snapshot.failed > 0 {
                                let cancelSuffix = snapshot.cancelled > 0 ? "，取消 \(snapshot.cancelled)" : ""
                                self.setNotice(
                                    "批量下载部分失败（成功 \(snapshot.succeeded)，失败 \(snapshot.failed)\(cancelSuffix)）",
                                    kind: .error,
                                    isTransferOutcome: true
                                )
                            } else if snapshot.cancelled > 0 {
                                self.setNotice(
                                    snapshot.succeeded > 0
                                        ? "批量下载已取消部分项目（成功 \(snapshot.succeeded)，取消 \(snapshot.cancelled)）"
                                        : "已取消下载: \(item.name)",
                                    kind: snapshot.succeeded > 0 ? .warning : .cancelled,
                                    isTransferOutcome: true
                                )
                            } else {
                                self.setNotice(
                                    "批量下载完成 (\(tracker.total) 个文件)",
                                    kind: .success,
                                    isTransferOutcome: true,
                                    autoDismissAfter: 3.0
                                )
                            }
                        } else if case .failure(let error) = result {
                            self.setNotice(
                                error is CancellationError
                                    ? "已取消下载: \(item.name)"
                                    : "下载失败: \(error.localizedDescription)",
                                kind: error is CancellationError ? .cancelled : .error,
                                isTransferOutcome: true
                            )
                        }
                    }
                }
            )
        }
    }

    func performBatchDelete(_ targetItems: [SFTPItem]) {
        let safeItems = targetItems.filter(\.isModifiableRemoteItem)
        guard let s = session, Self.shouldLoadDirectory(for: connectionState), !safeItems.isEmpty else { return }
        let pathsToRemove = Set(safeItems.map(\.path))
        withAnimation {
            self.items.removeAll { pathsToRemove.contains($0.path) && $0.isModifiableRemoteItem }
            self.updateDisplayItems()
        }
        Task {
            var failed: [String] = []
            for item in safeItems {
                do {
                    if item.isDirectory {
                        try await s.removeDirectory(remotePath: item.path, recursive: true)
                    } else {
                        try await s.removeFile(remotePath: item.path)
                    }
                } catch {
                    failed.append(item.name)
                }
            }
            await MainActor.run {
                if failed.isEmpty {
                    self.setNotice("已成功删除 \(safeItems.count) 个项目", kind: .success, autoDismissAfter: 3.0)
                } else {
                    self.setNotice("部分项目删除失败 (\(failed.joined(separator: ", ")))", kind: .error)
                }
                self.loadDirectory(path: self.currentPath)
            }
        }
    }

    func performDelete(_ item: SFTPItem) {
        guard let s = session, Self.shouldLoadDirectory(for: connectionState), item.isModifiableRemoteItem else { return }
        withAnimation {
            self.items.removeAll { $0.path == item.path }
            self.updateDisplayItems()
        }
        Task {
            do {
                if item.isDirectory {
                    try await s.removeDirectory(remotePath: item.path, recursive: true)
                } else {
                    try await s.removeFile(remotePath: item.path)
                }
                await MainActor.run {
                    self.setNotice("已删除: \(item.name)", kind: .success, autoDismissAfter: 3.0)
                    self.loadDirectory(path: self.currentPath)
                }
            } catch {
                await MainActor.run {
                    self.setNotice("删除失败: \(error.localizedDescription)", kind: .error)
                    self.loadDirectory(path: self.currentPath)
                }
            }
        }
    }
    
    func showCreationFailure(operation: String, target: String, error: Error) {
        let remoteError = error.localizedDescription
        let reason: String
        if remoteError.localizedCaseInsensitiveContains("Permission denied") {
            reason = "当前用户没有目标文件或目录的写入权限，请联系管理员授权或选择可写目录。"
        } else if remoteError.localizedCaseInsensitiveContains("Read-only file system") {
            reason = "目标文件系统为只读，请选择可写目录。"
        } else {
            reason = remoteError
        }
        let notice = "\(operation)失败：\(reason)"
        creationFailureNotice = notice
        creationFailureDetails = "\(reason)\n\n目标：\(target)\n\n远端错误：\(remoteError)"
        setNotice(notice, kind: .error)
    }

    func performCreateFolder(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SFTPRemoteOperations.isSafeRelativeName(trimmed) else {
            setNotice("文件夹名称无效（不能包含 / 或为 . / ..）", kind: .warning)
            return
        }
        guard let s = session, Self.shouldLoadDirectory(for: connectionState) else { return }
        let target = currentPath.hasSuffix("/") ? "\(currentPath)\(trimmed)" : "\(currentPath)/\(trimmed)"
        Task {
            do {
                try await s.createDirectory(remotePath: target)
                await MainActor.run {
                    self.setNotice("已新建文件夹: \(trimmed)", kind: .success, autoDismissAfter: 3.0)
                    self.loadDirectory(path: self.currentPath)
                }
            } catch {
                await MainActor.run {
                    self.showCreationFailure(operation: "新建文件夹", target: target, error: error)
                }
            }
        }
    }
    
    func performCreateFile(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SFTPRemoteOperations.isSafeRelativeName(trimmed) else {
            setNotice("文件名无效（不能包含 / 或为 . / ..）", kind: .warning)
            return
        }
        guard let s = session, Self.shouldLoadDirectory(for: connectionState) else { return }
        let target = currentPath.hasSuffix("/") ? "\(currentPath)\(trimmed)" : "\(currentPath)/\(trimmed)"
        Task {
            do {
                try await s.createFile(remotePath: target)
                await MainActor.run {
                    self.setNotice("已新建文件: \(trimmed)", kind: .success, autoDismissAfter: 3.0)
                    self.loadDirectory(path: self.currentPath)
                }
            } catch {
                await MainActor.run {
                    self.showCreationFailure(operation: "新建文件", target: target, error: error)
                }
            }
        }
    }
    
    func performRename(item: SFTPItem, newName: String, confirmedOverwrite: Bool = false) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SFTPRemoteOperations.isSafeRelativeName(trimmed) else {
            setNotice("新名称无效（不能包含 / 或为 . / ..）", kind: .warning)
            return
        }
        guard trimmed != item.name, let s = session, Self.shouldLoadDirectory(for: connectionState) else { return }
        if !confirmedOverwrite, let existing = items.first(where: { $0.name == trimmed && $0.path != item.path }) {
            if existing.isDirectory {
                setNotice("目标位置已存在同名目录「\(trimmed)」，无法重命名覆盖", kind: .warning)
                return
            }
            pendingRenameOverwrite = PendingRenameOverwrite(item: item, newName: trimmed)
            return
        }
        let parent = (item.path as NSString).deletingLastPathComponent
        let target = parent == "/" ? "/\(trimmed)" : "\(parent)/\(trimmed)"
        Task {
            do {
                try await s.rename(oldPath: item.path, newPath: target)
                await MainActor.run {
                    self.setNotice("已重命名为: \(trimmed)", kind: .success, autoDismissAfter: 3.0)
                    self.loadDirectory(path: self.currentPath)
                }
            } catch {
                await MainActor.run {
                    self.setNotice("重命名失败: \(error.localizedDescription)", kind: .error)
                }
            }
        }
    }

    func performChmod(targetPath: String, mode: String, recursive: Bool = false) {
        let trimmed = mode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SFTPRemoteOperations.isValidOctalPermissions(trimmed) else {
            setNotice("权限格式无效，请输入 3~4 位八进制权限码（如 755、0644）", kind: .warning)
            return
        }
        guard let s = session, Self.shouldLoadDirectory(for: connectionState) else { return }
        Task {
            do {
                if recursive {
                    guard let cmd = SFTPRemoteOperations.chmodRecursiveCommand(remotePath: targetPath, permissions: trimmed) else {
                        await MainActor.run {
                            self.setNotice("修改权限失败: 目标路径或权限格式无效", kind: .warning)
                        }
                        return
                    }
                    let result = try await s.executeCommandWithResult(cmd)
                    if let failure = SFTPRemoteOperations.formatCommandFailure(result) {
                        await MainActor.run {
                            self.setNotice("修改权限失败: \(failure)", kind: .error)
                        }
                        return
                    }
                } else {
                    try await s.changePermissions(remotePath: targetPath, permissions: trimmed)
                }
                await MainActor.run {
                    self.setNotice("已修改权限为: \(trimmed)\(recursive ? " (递归)" : "")", kind: .success, autoDismissAfter: 3.0)
                    self.loadDirectory(path: self.currentPath)
                }
            } catch {
                await MainActor.run {
                    self.setNotice("修改权限失败: \(error.localizedDescription)", kind: .error)
                }
            }
        }
    }

    func performCreateSymlink(targetItem: SFTPItem, linkName: String) {
        let trimmed = linkName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SFTPRemoteOperations.isSafeRelativeName(trimmed) else {
            setNotice("链接名称无效（不能包含 / 或为 . / ..）", kind: .warning)
            return
        }
        guard let s = session, Self.shouldLoadDirectory(for: connectionState) else { return }
        let parent = (targetItem.path as NSString).deletingLastPathComponent
        let linkPath = parent == "/" ? "/\(trimmed)" : "\(parent)/\(trimmed)"
        guard let cmd = SFTPRemoteOperations.createSymlinkCommand(targetPath: targetItem.path, linkPath: linkPath) else {
            setNotice("创建软链接失败: 目标路径或链接路径不合法", kind: .warning)
            return
        }
        Task {
            do {
                let result = try await s.executeCommandWithResult(cmd)
                if let failure = SFTPRemoteOperations.formatCommandFailure(result) {
                    await MainActor.run {
                        self.setNotice("创建软链接失败: \(failure)", kind: .error)
                    }
                    return
                }
                await MainActor.run {
                    self.setNotice("已创建软链接: \(trimmed)", kind: .success, autoDismissAfter: 3.0)
                    self.loadDirectory(path: self.currentPath)
                }
            } catch {
                await MainActor.run {
                    self.setNotice("创建软链接失败: \(error.localizedDescription)", kind: .error)
                }
            }
        }
    }

    func performServerSideDuplicate(_ item: SFTPItem) {
        guard item.isModifiableRemoteItem, let s = session, Self.shouldLoadDirectory(for: connectionState) else { return }
        let existingNames = Set(items.map(\.name))
        let dupName = SFTPInspectorHelper.defaultDuplicateName(
            for: item.name,
            isDirectory: item.isDirectory,
            existingNames: existingNames
        )
        let parent = (item.path as NSString).deletingLastPathComponent
        let destPath = parent == "/" ? "/\(dupName)" : "\(parent)/\(dupName)"
        guard let cmd = SFTPRemoteOperations.duplicateCommand(sourcePath: item.path, destinationPath: destPath) else {
            setNotice("创建副本失败: 源路径或目标路径不合法", kind: .warning)
            return
        }
        Task {
            do {
                let result = try await s.executeCommandWithResult(cmd)
                if let failure = SFTPRemoteOperations.formatCommandFailure(result) {
                    await MainActor.run {
                        self.setNotice("创建副本失败: \(failure)", kind: .error)
                    }
                    return
                }
                await MainActor.run {
                    self.setNotice("已创建副本: \(dupName)", kind: .success, autoDismissAfter: 3.0)
                    self.loadDirectory(path: self.currentPath)
                }
            } catch {
                await MainActor.run {
                    self.setNotice("创建副本失败: \(error.localizedDescription)", kind: .error)
                }
            }
        }
    }

    func handleKeyboardOpenSelection() {
        guard selectedPaths.count == 1,
              let path = selectedPaths.first,
              let item = items.first(where: { $0.path == path }) else { return }
        handleDoubleClick(item)
    }

    func handleKeyboardDeleteSelection() {
        let targets = SFTPItem.modifiableSelection(from: items, selectedPaths: selectedPaths)
        guard !targets.isEmpty else { return }
        if targets.count == 1 {
            itemToDelete = targets[0]
        } else {
            batchItemsToDelete = targets
        }
    }

    func handleKeyboardInspectSelection() {
        guard selectedPaths.count == 1,
              let path = selectedPaths.first,
              let item = items.first(where: { $0.path == path }),
              !item.isParentNavigationEntry else { return }
        inspectingItem = item
    }

    // MARK: - Native Quick Look (`Space` & Context Menu) & Folder Compare Completion (v1.37.0)

    public static func shouldTriggerSpaceQuickLook(
        selectedCount: Int,
        isEditingPath: Bool,
        isFilterFocused: Bool,
        isRemoteSearchFocused: Bool,
        hasActiveModalPrompt: Bool
    ) -> Bool {
        selectedCount == 1
            && !isEditingPath
            && !isFilterFocused
            && !isRemoteSearchFocused
            && !hasActiveModalPrompt
    }

    private var hasActiveQuickLookBlockingModal: Bool {
        isShowingRenameAlert
            || isShowingNewFolderAlert
            || isShowingNewFileAlert
            || isShowingSymlinkAlert
            || isShowingArchiveAlert
            || isShowingChmodAlert
            || isShowingFolderCompareSheet
            || editingFile != nil
            || inspectingItem != nil
            || tailingLogItem != nil
            || itemToDelete != nil
            || batchItemsToDelete != nil
    }

    func handleKeyboardQuickLookSelection() {
        guard Self.shouldTriggerSpaceQuickLook(
            selectedCount: selectedPaths.count,
            isEditingPath: isEditingPathActive,
            isFilterFocused: isFilterFocused,
            isRemoteSearchFocused: isRemoteSearchFocused,
            hasActiveModalPrompt: hasActiveQuickLookBlockingModal
        ),
        let path = selectedPaths.first,
        let item = items.first(where: { $0.path == path }),
        !item.isParentNavigationEntry else {
            return
        }
        triggerQuickLook(for: item)
    }

    func triggerQuickLook(for item: SFTPItem) {
        guard let session, Self.shouldLoadDirectory(for: connectionState) else {
            setNotice("会话尚未连接，无法快速预览远程文件", kind: .warning)
            return
        }
        let qlSessionID = quickLookSessionID
        if SFTPQuickLookController.shared.toggleCloseIfShowing(remotePath: item.path, sessionId: qlSessionID) {
            return
        }

        switch SFTPQuickLookController.shared.validate(item: item) {
        case .allowed:
            break
        case .rejectedParentEntry:
            return
        case .rejectedDirectory(let message):
            setNotice(message, kind: .info, autoDismissAfter: 3.0)
            return
        case .rejectedOversized(_, _, let message),
             .rejectedUnsafeName(let message):
            setNotice(message, kind: .warning, autoDismissAfter: 4.5)
            return
        }

        Task {
            if item.isSymlink {
                let targetKind = await Self.probeSymlinkTarget(for: item, session: session)
                await MainActor.run {
                    self.symlinkTargetKinds[item.path] = targetKind
                }
                if targetKind == .directory {
                    await MainActor.run {
                        self.setNotice("「\(item.name)」是指向目录的符号链接，不支持快速预览", kind: .info, autoDismissAfter: 3.5)
                    }
                    return
                }
                if targetKind == .broken {
                    await MainActor.run {
                        self.setNotice("符号链接「\(item.name)」指向的目标不存在或已失效", kind: .warning)
                    }
                    return
                }
            }
            do {
                _ = try await SFTPQuickLookController.shared.previewRemoteItem(
                    item,
                    session: session,
                    sessionId: qlSessionID
                )
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    self.setNotice("快速预览失败：\(error.localizedDescription)", kind: .error)
                }
            }
        }
    }

    func handleFolderCompareSyncCompletion(_ snapshot: SFTPBatchTracker.Snapshot) {
        loadDirectory(path: currentPath)
        if snapshot.failed > 0 {
            let cancelNote = snapshot.cancelled > 0 ? "，取消 \(snapshot.cancelled)" : ""
            setNotice(
                "目录同步部分失败（成功 \(snapshot.succeeded)，失败 \(snapshot.failed)\(cancelNote)）",
                kind: .error,
                isTransferOutcome: true
            )
        } else if snapshot.cancelled > 0 {
            setNotice(
                snapshot.succeeded > 0
                    ? "目录同步已取消部分任务（成功 \(snapshot.succeeded)，取消 \(snapshot.cancelled)）"
                    : "已取消目录同步任务",
                kind: snapshot.succeeded > 0 ? .warning : .cancelled,
                isTransferOutcome: true
            )
        } else {
            setNotice(
                "目录同步完成（共同步 \(snapshot.succeeded) 个项目）",
                kind: .success,
                isTransferOutcome: true,
                autoDismissAfter: 3.5
            )
        }
    }

    static func probeSymlinkTarget(
        for item: SFTPItem,
        session: SSHSessionProtocol
    ) async -> SFTPRemoteOperations.SFTPSymlinkTargetKind {
        guard item.isSymlink else {
            return item.isDirectory ? .directory : .regularFile
        }
        if let cmd = SFTPRemoteOperations.symlinkProbeCommand(remotePath: item.path),
           let result = try? await session.executeCommandWithResult(cmd) {
            let parsed = SFTPRemoteOperations.parseSymlinkProbeOutput(result.stdout)
            if parsed != .unknown {
                return parsed
            }
        }
        if (try? await session.listDirectory(path: item.path)) != nil {
            return .directory
        }
        return .unknown
    }

    var tabExternalEditSessions: [ExternalEditSessionManager.ActiveEditSession] {
        externalEditManager.sessions(forTabID: tabID)
    }

    @ViewBuilder
    func externalEditToolbarButton(compact: Bool) -> some View {
        let sessions = tabExternalEditSessions
        let hasError = sessions.contains(where: { $0.status.isError })
        let isBusy = sessions.contains(where: { $0.status.isBusy })
        let chipTint: Color = hasError ? ApexStyle.error : ApexStyle.accent
        let iconName = hasError
            ? "exclamationmark.triangle.fill"
            : (isBusy ? "arrow.triangle.2.circlepath" : "square.and.pencil")
        let title = "外编 (\(sessions.count))"

        SFTPToolbarChip(
            title: title,
            compact: compact,
            isHighlighted: isShowingExternalEditPopover || isBusy || hasError,
            tint: chipTint
        ) {
            isShowingExternalEditPopover.toggle()
        } icon: {
            Image(systemName: iconName)
                .font(.system(size: 11, weight: .medium))
        }
        .accessibilityLabel("外部编辑同步状态，当前 \(sessions.count) 个文件")
        .accessibilityAddTraits(isShowingExternalEditPopover ? .isSelected : [])
        .help("查看或管理当前标签页的外部编辑器实时同步任务")
        .popover(isPresented: $isShowingExternalEditPopover, arrowEdge: .bottom) {
            SFTPExternalEditPopover(
                manager: externalEditManager,
                sessions: sessions,
                onError: { message in
                    setNotice(message, kind: .error)
                },
                onClose: { isShowingExternalEditPopover = false }
            )
            .apexTheme()
            .onExitCommand { isShowingExternalEditPopover = false }
        }
    }

    func openInExternalEditor(
        _ item: SFTPItem,
        editorBundleID: String?,
        editorAppURL: URL?,
        confirmedLargeFile: Bool = false
    ) {
        guard let session, Self.shouldLoadDirectory(for: connectionState) else { return }
        if !confirmedLargeFile && item.size > 50 * 1024 * 1024 {
            pendingLargeExternalEdit = PendingExternalEditRequest(
                item: item,
                editorBundleID: editorBundleID,
                editorAppURL: editorAppURL
            )
            return
        }
        let sessionName = session.session.name
        let currentTabID = tabID
        Task {
            if item.isSymlink {
                let targetKind = await Self.probeSymlinkTarget(for: item, session: session)
                await MainActor.run {
                    self.symlinkTargetKinds[item.path] = targetKind
                }
                if targetKind == .directory {
                    await MainActor.run {
                        self.setNotice("「\(item.name)」是指向目录的符号链接，无法使用外部编辑器打开", kind: .warning)
                    }
                    return
                }
                if targetKind == .broken {
                    await MainActor.run {
                        self.setNotice("符号链接「\(item.name)」指向的目标不存在或已失效", kind: .warning)
                    }
                    return
                }
            }
            do {
                let active = try await externalEditManager.openInExternalEditor(
                    session: session,
                    tabID: currentTabID,
                    sessionName: sessionName,
                    remotePath: item.path,
                    editorBundleID: editorBundleID,
                    editorAppURL: editorAppURL
                )
                self.setNotice(
                    "已在 \(active.editorName) 中打开「\(item.name)」，保存将自动同步",
                    kind: .info,
                    autoDismissAfter: 3.0
                )
            } catch {
                self.setNotice(
                    "外部编辑器打开失败：\(error.localizedDescription)",
                    kind: .error
                )
            }
        }
    }

    func chooseExternalEditorAndOpen(_ item: SFTPItem) {
        let panel = NSOpenPanel()
        panel.title = "选择外部编辑器"
        panel.message = "选择用于编辑「\(item.name)」的应用程序"
        panel.allowedContentTypes = [.applicationBundle, .application]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        if panel.runModal() == .OK, let appURL = panel.url {
            let bundleID = Bundle(url: appURL)?.bundleIdentifier
            openInExternalEditor(item, editorBundleID: bundleID, editorAppURL: appURL)
        }
    }

    private static func isLogFileName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".log") || lower.contains(".log.")
    }

    public static let openDetectedRemoteFileNotification = Notification.Name("ApexTermSFTPOpenDetectedRemoteFile")

    func openDetectedRemotePath(_ remotePath: String, lineNumber: Int?) {
        guard let session, Self.shouldLoadDirectory(for: connectionState) else {
            setNotice("会话未连接，无法打开远端文件", kind: .warning)
            return
        }
        let normalizedPath: String
        if remotePath == "~" || remotePath.hasPrefix("~/") {
            normalizedPath = remotePath
        } else {
            let ns = (remotePath as NSString).standardizingPath
            normalizedPath = ns.isEmpty ? remotePath : ns
        }
        let parentDir = (normalizedPath as NSString).deletingLastPathComponent
        let fileName = (normalizedPath as NSString).lastPathComponent

        Task {
            let listed = (try? await session.listDirectory(path: parentDir.isEmpty ? "." : parentDir)) ?? []
            let matchedItem = listed.first(where: { $0.path == normalizedPath || $0.name == fileName })
                ?? SFTPItem(name: fileName.isEmpty ? normalizedPath : fileName, path: normalizedPath, isDirectory: false)

            await MainActor.run {
                if !parentDir.isEmpty && currentPath != parentDir {
                    currentPath = parentDir
                }
                if matchedItem.isDirectory {
                    currentPath = matchedItem.path
                    return
                }
                if matchedItem.size <= 1_000_000 {
                    openEditor(matchedItem, lineNumber: lineNumber)
                } else if Self.isLogFileName(matchedItem.name) {
                    pendingLargeLogTailPrompt = matchedItem
                } else {
                    let bundleID = externalEditManager.preferredEditorBundleID.isEmpty
                        ? nil
                        : externalEditManager.preferredEditorBundleID
                    openInExternalEditor(matchedItem, editorBundleID: bundleID, editorAppURL: nil)
                }
            }
        }
    }

    func openEditor(_ item: SFTPItem, lineNumber: Int? = nil) {
        guard !isOpeningEditor else { return }
        guard item.size <= 1_000_000 else {
            if Self.isLogFileName(item.name) && connectionState == .connected {
                pendingLargeLogTailPrompt = item
            } else {
                setNotice("文件超过 1 MB，请先下载后编辑", kind: .warning)
            }
            return
        }
        guard let session, Self.shouldLoadDirectory(for: connectionState) else { return }
        isOpeningEditor = true
        editorInitialLine = lineNumber
        Task {
            let localURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: localURL) }
            do {
                if item.isSymlink {
                    let targetKind = await Self.probeSymlinkTarget(for: item, session: session)
                    await MainActor.run {
                        self.symlinkTargetKinds[item.path] = targetKind
                    }
                    if targetKind == .directory {
                        setNotice("「\(item.name)」是指向目录的符号链接，无法作为文件编辑", kind: .warning)
                        isOpeningEditor = false
                        return
                    }
                    if targetKind == .broken {
                        setNotice("符号链接「\(item.name)」指向的目标不存在或已失效", kind: .warning)
                        isOpeningEditor = false
                        return
                    }
                }
                try await session.downloadFile(remotePath: item.path, localURL: localURL, progress: { _ in })
                let data = try Data(contentsOf: localURL)
                let decoded = try QuickEditorTextCodec.decode(data)
                editorDocumentMeta = decoded.meta
                editorContent = decoded.text
                editingFile = item
            } catch QuickEditorCodecError.binaryFileDetected {
                setNotice("不支持在线编辑二进制文件「\(item.name)」：请下载后使用专用工具查看", kind: .warning)
            } catch {
                setNotice("读取失败：\(error.localizedDescription)", kind: .error)
            }
            isOpeningEditor = false
        }
    }

    // MARK: - Remote Search & Archive Operations (v1.24.0)

    @ViewBuilder
    private func remoteSearchActionControls(compact: Bool) -> some View {
        HStack(spacing: 6) {
            if isSearchingRemote {
                ApexMiniSpinner(size: 12, lineWidth: 1.6, tint: ApexStyle.accent)
                    .frame(width: 16, height: 16)
                if compact {
                    ApexIconButton(icon: "stop.circle", label: "取消搜索", size: 24, iconSize: 11) {
                        remoteSearchTask?.cancel()
                        remoteSearchTask = nil
                        isSearchingRemote = false
                    }
                } else {
                    ApexActionButton("取消", tint: ApexStyle.secondary, size: .small) {
                        remoteSearchTask?.cancel()
                        remoteSearchTask = nil
                        isSearchingRemote = false
                    }
                }
            } else if compact {
                ApexIconButton(icon: "magnifyingglass", label: "搜索", size: 24, iconSize: 11, tint: ApexStyle.accent) {
                    performRemoteSearch()
                }
                .disabled(remoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || connectionState != .connected)
            } else {
                ApexActionButton("搜索", icon: "magnifyingglass", tint: ApexStyle.accent, size: .small) {
                    performRemoteSearch()
                }
                .disabled(remoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || connectionState != .connected)
            }

            ApexIconButton(icon: "xmark", label: "关闭远端搜索", size: 24, iconSize: 10) {
                closeRemoteSearch()
            }
        }
        .fixedSize()
    }

    var remoteSearchBar: some View {
        let isNarrow = toolbarWidth > 0 && toolbarWidth < 460
        let isUltraNarrow = toolbarWidth > 0 && toolbarWidth < 270
        let searchLayout = isNarrow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 8))

        return VStack(spacing: 0) {
            searchLayout {
                HStack(spacing: 6) {
                    Picker("搜索模式", selection: $remoteSearchMode) {
                        ForEach(SFTPSearchMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .pickerStyle(.segmented)
                    .fixedSize(horizontal: true, vertical: false)

                    if isNarrow {
                        Spacer(minLength: 4)
                        remoteSearchActionControls(compact: isUltraNarrow)
                    }
                }

                HStack(spacing: 4) {
                    TextField(
                        remoteSearchMode == .filename ? "在 \(currentPath) 搜索文件名 (find)..." : "在 \(currentPath) 搜索文件内容 (grep -F)...",
                        text: $remoteSearchQuery
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .focused($isRemoteSearchFocused)
                    .frame(maxWidth: .infinity)
                    .onSubmit {
                        performRemoteSearch()
                    }
                    .onExitCommand {
                        closeRemoteSearch()
                    }

                    if !remoteSearchQuery.isEmpty {
                        ApexIconButton(
                            icon: "xmark.circle.fill",
                            label: "清除远端搜索内容",
                            size: 18,
                            iconSize: 11
                        ) {
                            remoteSearchQuery = ""
                            isRemoteSearchFocused = true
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
                        .stroke(isRemoteSearchFocused ? ApexStyle.accent.opacity(0.85) : ApexStyle.border.opacity(0.65), lineWidth: isRemoteSearchFocused ? 1.25 : 0.75)
                )
                .contentShape(Rectangle())
                .onTapGesture {
                    isRemoteSearchFocused = true
                }

                if !isNarrow {
                    remoteSearchActionControls(compact: false)
                }
            }
            .padding(.horizontal, ApexStyle.s4)
            .padding(.vertical, 6)
            .background(ApexStyle.subtleSurface)

            if let err = remoteSearchError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(ApexStyle.error)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(ApexStyle.error)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    ApexIconButton(icon: "xmark", label: "关闭错误提示", size: 18, iconSize: 8.5, tint: ApexStyle.error) {
                        remoteSearchError = nil
                    }
                }
                .padding(.horizontal, ApexStyle.s4)
                .padding(.bottom, 6)
                .background(ApexStyle.subtleSurface)
            } else if remoteSearchDidReturnEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(ApexStyle.secondary)
                    Text("未找到匹配结果（深度上限 5 层，最多 200 条）")
                        .font(.caption)
                        .foregroundStyle(ApexStyle.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    ApexIconButton(icon: "xmark", label: "关闭空结果提示", size: 18, iconSize: 8.5) {
                        remoteSearchDidReturnEmpty = false
                    }
                }
                .padding(.horizontal, ApexStyle.s4)
                .padding(.bottom, 6)
                .background(ApexStyle.subtleSurface)
            } else if !remoteSearchHits.isEmpty {
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(remoteSearchHits.enumerated()), id: \.element.id) { index, hit in
                            if index > 0 {
                                Divider()
                            }
                            Button {
                                handleRemoteSearchHitClick(hit)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: hit.lineNumber != nil ? "doc.text" : "doc.viewfinder")
                                        .font(.system(size: 11))
                                        .foregroundColor(ApexStyle.accent)
                                    Text(hit.path)
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .foregroundColor(ApexStyle.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if let line = hit.lineNumber {
                                        Text(":\(line)")
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundColor(ApexStyle.accent)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(ApexStyle.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                                    }
                                    if let snippet = hit.snippet, !snippet.isEmpty {
                                        Text(snippet)
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundColor(ApexStyle.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, ApexStyle.s4)
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 165)
                .background(ApexStyle.surface)
            }
            Divider()
        }
    }

    func closeRemoteSearch() {
        remoteSearchTask?.cancel()
        remoteSearchTask = nil
        isSearchingRemote = false
        remoteSearchError = nil
        remoteSearchDidReturnEmpty = false
        isRemoteSearchFocused = false
        isRemoteSearchVisible = false
    }

    func performRemoteSearch() {
        let query = remoteSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty,
              let s = session,
              Self.shouldLoadDirectory(for: connectionState),
              let cmd = SFTPRemoteOperations.searchCommand(basePath: currentPath, query: query, mode: remoteSearchMode) else {
            return
        }
        remoteSearchTask?.cancel()
        isSearchingRemote = true
        remoteSearchError = nil
        remoteSearchDidReturnEmpty = false
        let mode = remoteSearchMode
        remoteSearchTask = Task {
            do {
                let raw = try await s.executeCommand(cmd)
                guard !Task.isCancelled else { return }
                let hits = SFTPRemoteOperations.parseSearchOutput(raw, mode: mode)
                await MainActor.run {
                    self.remoteSearchHits = hits
                    self.isSearchingRemote = false
                    self.remoteSearchDidReturnEmpty = hits.isEmpty
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.isSearchingRemote = false
                    self.remoteSearchError = "搜索失败: \(error.localizedDescription)"
                }
            }
        }
    }

    func handleRemoteSearchHitClick(_ hit: SFTPSearchHit) {
        let parentDir = hit.parentDirectory
        if parentDir != currentPath {
            currentPath = parentDir
        }
        let targetItem = items.first(where: { $0.path == hit.path })
            ?? SFTPItem(name: hit.fileName, path: hit.path, isDirectory: false, isSymlink: false, size: 0, permissions: 0o644, modificationDate: Date())
        if hit.lineNumber != nil {
            openEditor(targetItem, lineNumber: hit.lineNumber)
        } else {
            selectedPaths = [hit.path]
        }
    }

    func performArchive(items targetItems: [SFTPItem], format: SFTPArchiveFormat, archiveName: String) {
        guard let s = session, Self.shouldLoadDirectory(for: connectionState) else { return }
        let names = targetItems.map(\.name)
        guard let cmd = SFTPRemoteOperations.archiveCommand(
            items: names,
            inDirectory: currentPath,
            format: format,
            archiveName: archiveName
        ) else {
            setNotice("归档名称或选中项无效", kind: .warning)
            return
        }
        setNotice("正在压缩 \(archiveName)...", kind: .info)
        Task {
            do {
                let result = try await s.executeCommandWithResult(cmd)
                await MainActor.run {
                    if let failure = SFTPRemoteOperations.formatCommandFailure(result) {
                        self.setNotice("压缩失败: \(failure)", kind: .error)
                    } else {
                        self.setNotice("已压缩生成 \(archiveName)", kind: .success, autoDismissAfter: 3.0)
                        self.loadDirectory(path: self.currentPath)
                    }
                }
            } catch {
                await MainActor.run {
                    self.setNotice("压缩失败: \(error.localizedDescription)", kind: .error)
                }
            }
        }
    }

    func performExtract(_ item: SFTPItem) {
        guard let s = session, Self.shouldLoadDirectory(for: connectionState) else { return }
        guard let cmd = SFTPRemoteOperations.extractCommand(archivePath: item.path, targetDirectory: currentPath) else {
            setNotice("不支持该压缩包格式", kind: .warning)
            return
        }
        setNotice("正在解压 \(item.name)...", kind: .info)
        Task {
            do {
                let result = try await s.executeCommandWithResult(cmd)
                await MainActor.run {
                    if let failure = SFTPRemoteOperations.formatCommandFailure(result) {
                        self.setNotice("解压失败: \(failure)", kind: .error)
                    } else {
                        self.setNotice("已解压 \(item.name) 至当前目录", kind: .success, autoDismissAfter: 3.0)
                        self.loadDirectory(path: self.currentPath)
                    }
                }
            } catch {
                await MainActor.run {
                    self.setNotice("解压失败: \(error.localizedDescription)", kind: .error)
                }
            }
        }
    }

    func saveEditedFileAsync(_ item: SFTPItem, content: String) async throws {
        guard let session else { return }
        let localURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: localURL) }
        let encoded = try QuickEditorTextCodec.encode(content, meta: editorDocumentMeta)
        try encoded.write(to: localURL, options: .atomic)
        try await session.uploadFile(localURL: localURL, remotePath: item.path, progress: { _ in })
        await MainActor.run {
            self.loadDirectory(path: self.currentPath)
        }
    }

    func reloadFileContentAsync(_ item: SFTPItem) async throws -> String {
        guard let session else { return "" }
        let localURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: localURL) }
        try await session.downloadFile(remotePath: item.path, localURL: localURL, progress: { _ in })
        let data = try Data(contentsOf: localURL)
        let decoded = try QuickEditorTextCodec.decode(data)
        await MainActor.run {
            self.editorDocumentMeta = decoded.meta
        }
        return decoded.text
    }

    func handleUploadResult(_ result: Result<String, Error>, fileName: String, targetDirectory: String) {
        DispatchQueue.main.async {
            switch result {
            case .success:
                self.setNotice("上传成功: \(fileName)", kind: .success, isTransferOutcome: true, autoDismissAfter: 3.0)
                self.loadDirectory(path: self.currentPath)
            case .failure(let error):
                if error is CancellationError {
                    self.setNotice("已取消上传: \(fileName)", kind: .cancelled, isTransferOutcome: true)
                    return
                }
                let desc = error.localizedDescription
                if desc.localizedCaseInsensitiveContains("Permission denied") || desc.contains("dest open") {
                    self.setNotice("上传失败：权限不足 (Permission denied)，当前目录无写入权限", kind: .error, isTransferOutcome: true)
                } else {
                    self.setNotice("上传失败: \(desc)", kind: .error, isTransferOutcome: true)
                }
            }
        }
    }

    func uploadAction() {
        guard Self.shouldLoadDirectory(for: connectionState) else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            requestBatchUpload(panel.urls, targetDirectory: currentPath)
        }
    }

    private enum UploadConflictStrategy {
        case replace
        case skip
        case keepBoth
    }

    func requestBatchUpload(_ urls: [URL], targetDirectory: String) {
        guard let session, Self.shouldLoadDirectory(for: connectionState), !urls.isEmpty else { return }
        let currentTabID = tabID
        Task { @MainActor in
            var accesses: [FileAccessLease] = []
            var handedOffToTracker = false
            defer {
                if !handedOffToTracker {
                    accesses.forEach { $0.close() }
                }
            }
            do {
                if DistributionChannel.current == .appStore {
                    for url in urls { accesses.append(try FileAccessStore.shared.acquire(url)) }
                }
                let urls = accesses.isEmpty ? urls : accesses.map(\.url)
                let existing = (try? await session.listDirectory(path: targetDirectory)) ?? []
                let existingByName = Dictionary(existing.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
                var takenNames = Set(existing.map(\.name))
                let conflicts = urls.filter { takenNames.contains($0.lastPathComponent) }

                var strategy: UploadConflictStrategy = .replace
                if !conflicts.isEmpty {
                    guard let window = windowReference.window ?? NSApp.keyWindow ?? NSApp.mainWindow else {
                        setNotice("无法弹出文件冲突确认框，已中止上传以防止误覆盖", kind: .warning)
                        return
                    }
                    let alert = NSAlert()
                    alert.messageText = "目标目录已存在同名项目"
                    if conflicts.count == 1 {
                        alert.informativeText = "「\(conflicts[0].lastPathComponent)」已存在于目标目录。替换会覆盖远端内容。"
                        alert.addButton(withTitle: "取消")
                        alert.addButton(withTitle: "替换")
                        alert.addButton(withTitle: "保留两者 (自动重命名)")
                    } else {
                        alert.informativeText = "检测到 \(conflicts.count) 个同名项目（如「\(conflicts[0].lastPathComponent)」等）。请选择处理方式："
                        alert.addButton(withTitle: "取消")
                        alert.addButton(withTitle: "全部替换")
                        alert.addButton(withTitle: "跳过同名文件")
                        alert.addButton(withTitle: "保留两者 (自动重命名)")
                    }
                    let response = await withCheckedContinuation { continuation in
                        alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
                    }
                    if conflicts.count == 1 {
                        switch response {
                        case .alertSecondButtonReturn:
                            strategy = .replace
                        case .alertThirdButtonReturn:
                            strategy = .keepBoth
                        default:
                            return
                        }
                    } else {
                        switch response {
                        case .alertSecondButtonReturn:
                            strategy = .replace
                        case .alertThirdButtonReturn:
                            strategy = .skip
                        case NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1):
                            strategy = .keepBoth
                        default:
                            return
                        }
                    }
                }

                struct PlannedUpload {
                    let localURL: URL
                    let remoteName: String
                    let destinationPath: String
                    let shouldRemoveExistingDirectoryFirst: Bool
                }

                var plannedUploads: [PlannedUpload] = []
                for localURL in urls {
                    let originalName = localURL.lastPathComponent
                    let isLocalDirectory = (try? localURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                    let remoteName: String
                    var shouldRemoveExistingDir = false

                    if takenNames.contains(originalName) {
                        switch strategy {
                        case .skip:
                            continue
                        case .keepBoth:
                            remoteName = SFTPRemoteOperations.availableRemoteName(
                                for: originalName,
                                isDirectory: isLocalDirectory,
                                existingNames: takenNames
                            )
                            takenNames.insert(remoteName)
                        case .replace:
                            remoteName = originalName
                            if isLocalDirectory,
                               let existingItem = existingByName[originalName],
                               existingItem.isDirectory,
                               existingItem.isModifiableRemoteItem {
                                shouldRemoveExistingDir = true
                            }
                        }
                    } else {
                        remoteName = originalName
                        takenNames.insert(remoteName)
                    }

                    let destination = targetDirectory.hasSuffix("/")
                        ? "\(targetDirectory)\(remoteName)"
                        : "\(targetDirectory)/\(remoteName)"
                    plannedUploads.append(
                        PlannedUpload(
                            localURL: localURL,
                            remoteName: remoteName,
                            destinationPath: destination,
                            shouldRemoveExistingDirectoryFirst: shouldRemoveExistingDir
                        )
                    )
                }

                guard !plannedUploads.isEmpty else { return }

                clearNotice()

                let tracker = SFTPBatchTracker(total: plannedUploads.count)
                let retainedAccesses = accesses
                handedOffToTracker = true
                tracker.addCompletionHandler {
                    retainedAccesses.forEach { $0.close() }
                }

                for plan in plannedUploads {
                    if plan.shouldRemoveExistingDirectoryFirst {
                        guard let rmCmd = SFTPRemoteOperations.removeDirectoryCommand(remotePath: plan.destinationPath) else {
                            let snapshot = tracker.record(.failed)
                            if snapshot.isDone {
                                setNotice("上传失败：目标目录路径不安全，已中止替换", kind: .error, isTransferOutcome: true)
                            }
                            continue
                        }
                        do {
                            let rmResult = try await session.executeCommandWithResult(rmCmd)
                            if let failure = SFTPRemoteOperations.formatCommandFailure(rmResult) {
                                let snapshot = tracker.record(.failed)
                                if snapshot.isDone {
                                    setNotice("替换远端目录失败：\(failure)", kind: .error, isTransferOutcome: true)
                                }
                                continue
                            }
                        } catch {
                            let snapshot = tracker.record(.failed)
                            if snapshot.isDone {
                                setNotice("替换远端目录失败：\(error.localizedDescription)", kind: .error, isTransferOutcome: true)
                            }
                            continue
                        }
                    }

                    TransferManager.shared.enqueueUpload(
                        session: session,
                        localURL: plan.localURL,
                        remotePath: plan.destinationPath,
                        tabID: currentTabID,
                        onResult: { result in
                            let outcome: SFTPBatchTracker.Outcome = switch result {
                            case .success: .succeeded
                            case .failure(let error): error is CancellationError ? .cancelled : .failed
                            }
                            let snapshot = tracker.record(outcome)
                            Task { @MainActor in
                                if snapshot.isDone {
                                    if snapshot.succeeded > 0 {
                                        self.loadDirectory(path: self.currentPath)
                                    }
                                    if snapshot.failed > 0 {
                                        let cancelSuffix = snapshot.cancelled > 0 ? "，取消 \(snapshot.cancelled)" : ""
                                        if tracker.total == 1, case .failure(let error) = result {
                                            self.setNotice("上传失败: \(error.localizedDescription)", kind: .error, isTransferOutcome: true)
                                        } else {
                                            self.setNotice("批量上传部分失败（成功 \(snapshot.succeeded)，失败 \(snapshot.failed)\(cancelSuffix)）", kind: .error, isTransferOutcome: true)
                                        }
                                    } else if snapshot.cancelled > 0 {
                                        self.setNotice(
                                            snapshot.succeeded > 0
                                                ? "批量上传已取消部分项目（成功 \(snapshot.succeeded)，取消 \(snapshot.cancelled)）"
                                                : "已取消上传: \(plan.remoteName)",
                                            kind: snapshot.succeeded > 0 ? .warning : .cancelled,
                                            isTransferOutcome: true
                                        )
                                    } else {
                                        self.setNotice(
                                            tracker.total == 1
                                                ? "上传成功: \(plan.remoteName)"
                                                : "批量上传完成 (\(tracker.total) 个文件)",
                                            kind: .success,
                                            isTransferOutcome: true,
                                            autoDismissAfter: 3.0
                                        )
                                    }
                                } else if case .failure(let error) = result {
                                    if error is CancellationError {
                                        self.setNotice("已取消上传: \(plan.remoteName)", kind: .cancelled, isTransferOutcome: true)
                                    } else {
                                        self.setNotice("上传失败: \(error.localizedDescription)", kind: .error, isTransferOutcome: true)
                                    }
                                }
                            }
                        }
                    )
                }
            } catch {
                setNotice("上传失败：\(error.localizedDescription)", kind: .error, isTransferOutcome: true)
            }
        }
    }


    func downloadAction(_ item: SFTPItem) {
        guard let s = session else { return }
        let access: FileAccessLease
        do { access = try downloadDestinationAccess(item) }
        catch is CancellationError { return }
        catch {
            setNotice("无法访问保存位置：\(error.localizedDescription)", kind: .error)
            return
        }
        let localURL = access.url
        clearNotice()
        TransferManager.shared.enqueueDownload(
            session: s,
            remotePath: item.path,
            localURL: localURL,
            totalBytes: item.isDirectory ? 0 : Int64(clamping: item.size),
            onCompleted: nil,
            onResult: { result in
                access.close()
                Task { @MainActor in
                    switch result {
                    case .success:
                        self.setNotice("下载完成: \(item.name)", kind: .success, isTransferOutcome: true, autoDismissAfter: 3.0)
                    case .failure(let error):
                        self.setNotice(
                            error is CancellationError ? "已取消下载: \(item.name)" : "下载失败: \(error.localizedDescription)",
                            kind: error is CancellationError ? .cancelled : .error,
                            isTransferOutcome: true
                        )
                    }
                }
            }
        )
    }

    /// Handle local file drop from Finder / Desktop
    func handleDropUpload(providers: [NSItemProvider]) {
        guard session != nil, Self.shouldLoadDirectory(for: connectionState) else { return }
        let targetDirectory = currentPath
        Task {
            var droppedURLs: [URL] = []
            for provider in providers {
                if let url = await loadDroppedURL(from: provider) {
                    droppedURLs.append(url)
                }
            }
            guard !droppedURLs.isEmpty else { return }
            await MainActor.run {
                requestBatchUpload(droppedURLs, targetDirectory: targetDirectory)
            }
        }
    }

    private func loadDroppedURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    if let url = item as? URL {
                        continuation.resume(returning: url)
                    } else if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                        continuation.resume(returning: url)
                    } else if let str = item as? String, let url = URL(string: str) {
                        continuation.resume(returning: url)
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            } else {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    continuation.resume(returning: url)
                }
            }
        }
    }

    /// Returns true for active transfer progress notices already surfaced by TransferInlineProgressBar / TransferDrawer.
    public static func shouldSuppressInlineNotice(_ notice: String) -> Bool {
        notice.hasPrefix("正在上传") ||
        notice.hasPrefix("正在批量上传") ||
        notice.hasPrefix("正在下载")
    }

    func applyDragExportNotice(_ notice: String) {
        if Self.shouldSuppressInlineNotice(notice) {
            clearNotice()
            return
        }
        if notice.hasPrefix("拖拽导出完成:") {
            setNotice(notice, kind: .success, isTransferOutcome: true, autoDismissAfter: 3.0)
        } else if notice.hasPrefix("拖拽下载已取消:") {
            setNotice(notice, kind: .cancelled, isTransferOutcome: true)
        } else if notice.hasPrefix("拖拽下载失败:") {
            setNotice(notice, kind: .error, isTransferOutcome: true)
        } else {
            setNotice(notice, kind: .info, isTransferOutcome: true)
        }
    }

    /// Handle dragging a remote file item to download to Finder / Desktop / Any local directory
    func handleDragDownload(for item: SFTPItem) -> NSItemProvider {
        SFTPDragExportHelper.makeItemProvider(for: item, session: session) { [self] notice in
            self.applyDragExportNotice(notice)
        }
    }

    func fileIcon(for item: SFTPItem) -> String {
        if item.name == ".." { return "arrow.turn.up.left" }
        if item.isDirectory { return "folder.fill" }
        if item.isSymlink { return "arrow.triangle.turn.up.right.diamond.fill" }
        let ext = (item.name as NSString).pathExtension.lowercased()
        switch ext {
        case "log", "txt": return "doc.text.fill"
        case "sh", "bash", "zsh": return "terminal.fill"
        case "conf", "yaml", "yml", "json", "toml", "ini": return "slider.horizontal.3"
        case "tar", "gz", "zip", "bz2": return "doc.zipper"
        case "py", "swift", "rs", "go", "js", "ts", "c", "cpp": return "chevron.left.forwardslash.chevron.right"
        default: return "doc.fill"
        }
    }

    var activeThemePalette: ThemePalette {
        if themeSettings.followsSystemAppearance {
            let isDark: Bool
            if let scheme = ApexStyle.systemColorScheme {
                isDark = (scheme == .dark)
            } else {
                isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            }
            return (isDark ? TerminalThemePreset.modern : .nativeLight).palette
        }
        return themeSettings.themePreset.palette
    }

    func calibratedThemeColor(ansiIndex: Int, fallback: Color) -> Color {
        let palette = activeThemePalette
        let index = max(0, min(palette.ansi.count - 1, ansiIndex))
        let hex = ThemePalette.readable(palette.ansi[index], on: [palette.surface, palette.selection])
        return Color(hex: hex) ?? fallback
    }

    func fileColor(for item: SFTPItem) -> Color {
        if item.isDirectory { return ApexStyle.accent }
        if item.isSymlink { return calibratedThemeColor(ansiIndex: 6, fallback: ApexStyle.accent) }
        let ext = (item.name as NSString).pathExtension.lowercased()
        switch ext {
        case "sh", "bash", "zsh": return ApexStyle.success
        case "log": return ApexStyle.warning
        case "tar", "gz", "zip", "bz2": return ApexStyle.warning
        case "conf", "yaml", "yml", "json", "toml", "ini": return calibratedThemeColor(ansiIndex: 5, fallback: ApexStyle.accent)
        default: return ApexStyle.secondary
        }
    }

    private static let rowDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    public static func formatRowDate(_ date: Date) -> String {
        rowDateFormatter.string(from: date)
    }

    func formatDate(_ date: Date) -> String {
        Self.formatRowDate(date)
    }
}
