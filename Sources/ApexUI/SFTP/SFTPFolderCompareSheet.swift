import SwiftUI
import AppKit
import ApexCore
import ApexSSH

/// Testable view model driving `SFTPFolderCompareSheet`: loads local folder entries, runs `SFTPDirectoryComparator`,
/// manages sync preset & per-row selection toggles, and enqueues non-destructive uploads/downloads via `TransferManager`.
@MainActor
public final class SFTPFolderCompareViewModel: ObservableObject {
    @Published public var localPath: String
    @Published public var remotePath: String
    @Published public var remoteItems: [SFTPItem]
    @Published public var includeHiddenFiles: Bool {
        didSet {
            if oldValue != includeHiddenFiles {
                recomputeDiff()
            }
        }
    }
    @Published public var preset: SFTPSyncDirectionPreset = .bidirectionalNewer {
        didSet {
            if oldValue != preset {
                applyPresetSelection()
            }
        }
    }
    @Published public var filter: SFTPCompareFilter = .allDifferences

    @Published public private(set) var localItems: [SFTPItem] = []
    @Published public private(set) var entries: [SFTPComparedEntry] = []
    @Published public private(set) var summary: SFTPDirectoryCompareSummary = .empty
    @Published public private(set) var selectedActions: [String: SFTPSyncAction] = [:]
    @Published public private(set) var loadError: String? = nil
    @Published public private(set) var isSyncing: Bool = false
    private var activeSyncCompletion: ((SFTPBatchTracker.Snapshot) -> Void)? = nil

    public init(
        initialLocalPath: String,
        remotePath: String,
        remoteItems: [SFTPItem],
        includeHiddenFiles: Bool = true
    ) {
        self.localPath = Self.expandLocalPath(initialLocalPath)
        self.remotePath = remotePath
        self.remoteItems = remoteItems
        self.includeHiddenFiles = includeHiddenFiles
    }

    public var filteredEntries: [SFTPComparedEntry] {
        SFTPDirectoryComparator.filter(entries, by: filter)
    }

    public var selectedUploadCount: Int {
        entries.reduce(into: 0) { acc, entry in
            if canSelectRow(entry), selectedActions[entry.name] == .upload {
                acc += 1
            }
        }
    }

    public var selectedDownloadCount: Int {
        entries.reduce(into: 0) { acc, entry in
            if canSelectRow(entry), selectedActions[entry.name] == .download {
                acc += 1
            }
        }
    }

    public var totalSelectedCount: Int {
        selectedUploadCount + selectedDownloadCount
    }

    private var reloadTask: Task<Void, Never>?

    /// Asynchronously reads local directory entries off `@MainActor` and refreshes comparison + preset selections.
    public func reloadLocalAndCompareAsync() {
        let expanded = Self.expandLocalPath(localPath)
        localPath = expanded
        reloadTask?.cancel()
        reloadTask = Task { @MainActor [weak self] in
            let outcome: Result<[SFTPItem], Error> = await Task.detached(priority: .userInitiated) {
                Result { try Self.readLocalDirectoryItems(atPath: expanded) }
            }.value
            guard !Task.isCancelled, let self else { return }
            switch outcome {
            case .success(let items):
                self.localItems = items
                self.loadError = nil
            case .failure(let error):
                self.localItems = []
                self.loadError = error.localizedDescription
            }
            self.recomputeDiff()
        }
    }

    /// Reads local directory entries from `localPath` and refreshes comparison + preset selections.
    public func reloadLocalAndCompare() {
        let expanded = Self.expandLocalPath(localPath)
        localPath = expanded
        do {
            localItems = try Self.readLocalDirectoryItems(atPath: expanded)
            loadError = nil
        } catch {
            localItems = []
            loadError = error.localizedDescription
        }
        recomputeDiff()
    }

    /// Updates remote directory items and recomputes differences.
    public func updateRemoteItems(_ items: [SFTPItem], remotePath: String) {
        self.remoteItems = items
        self.remotePath = remotePath
        recomputeDiff()
    }

    public func recomputeDiff() {
        let result = SFTPDirectoryComparator.compare(
            localItems: localItems,
            remoteItems: remoteItems,
            includeHidden: includeHiddenFiles
        )
        entries = result.entries
        summary = result.summary
        applyPresetSelection()
    }

    public func applyPresetSelection() {
        selectedActions = SFTPDirectoryComparator.recommendedActions(for: entries, preset: preset)
    }

    public func canSelectRow(_ entry: SFTPComparedEntry) -> Bool {
        guard entry.status != .identical,
              entry.status != .typeMismatch,
              SFTPDirectoryComparator.isSafeSyncEntryName(entry.name) else {
            return false
        }
        return true
    }

    public func isRowSelected(_ name: String) -> Bool {
        guard let action = selectedActions[name] else { return false }
        return action.isTransfer
    }

    public func selectedAction(for name: String) -> SFTPSyncAction {
        selectedActions[name] ?? .skip
    }

    public func toggleRowSelection(_ name: String) {
        guard let entry = entries.first(where: { $0.name == name }),
              canSelectRow(entry) else {
            return
        }
        if isRowSelected(name) {
            selectedActions[name] = .skip
            return
        }
        let recommended = SFTPDirectoryComparator.recommendedAction(for: entry, preset: preset)
        if recommended.isTransfer {
            selectedActions[name] = recommended
        } else {
            switch entry.status {
            case .onlyLocal:
                selectedActions[name] = .upload
            case .onlyRemote:
                selectedActions[name] = .download
            case .modified:
                switch preset {
                case .mirrorRemoteToLocal:
                    selectedActions[name] = .download
                case .mirrorLocalToRemote:
                    selectedActions[name] = .upload
                case .bidirectionalNewer:
                    selectedActions[name] = (entry.newerSide == .remoteNewer) ? .download : .upload
                }
            case .typeMismatch, .identical:
                selectedActions[name] = .skip
            }
        }
    }

    public func setExplicitAction(for name: String, action: SFTPSyncAction) {
        guard let entry = entries.first(where: { $0.name == name }),
              canSelectRow(entry) else {
            return
        }
        switch entry.status {
        case .onlyLocal:
            selectedActions[name] = (action == .upload) ? .upload : .skip
        case .onlyRemote:
            selectedActions[name] = (action == .download) ? .download : .skip
        case .modified:
            selectedActions[name] = action
        case .typeMismatch, .identical:
            selectedActions[name] = .skip
        }
    }

    public func selectAllVisibleSyncable() {
        for entry in filteredEntries where canSelectRow(entry) {
            if !isRowSelected(entry.name) {
                toggleRowSelection(entry.name)
            }
        }
    }

    public func clearAllSelections() {
        for entry in entries where canSelectRow(entry) {
            selectedActions[entry.name] = .skip
        }
    }

    /// Enqueues all selected uploads and downloads through `TransferManager` without performing destructive deletes.
    @discardableResult
    public func enqueueSelectedTransfers(
        session: any SSHSessionProtocol,
        transferManager: TransferManager = .shared,
        tabID: UUID? = nil,
        onComplete: ((SFTPBatchTracker.Snapshot) -> Void)? = nil
    ) -> Int {
        guard loadError == nil else { return 0 }
        let localDirURL = URL(fileURLWithPath: Self.expandLocalPath(localPath), isDirectory: true)
        let normalizedRemoteDir = remotePath == "/"
            ? ""
            : (remotePath.hasSuffix("/") ? String(remotePath.dropLast()) : remotePath)

        enum PlannedJob {
            case upload(localURL: URL, remoteDestPath: String)
            case download(remotePath: String, localDestURL: URL, totalBytes: Int64)
        }

        var jobs: [PlannedJob] = []
        for entry in entries where canSelectRow(entry) {
            guard let action = selectedActions[entry.name], action.isTransfer else { continue }
            switch action {
            case .upload:
                guard let localItem = entry.localItem else { continue }
                let localURL = URL(fileURLWithPath: localItem.path)
                let remoteDest = "\(normalizedRemoteDir)/\(entry.name)"
                jobs.append(.upload(localURL: localURL, remoteDestPath: remoteDest))

            case .download:
                guard let remoteItem = entry.remoteItem else { continue }
                let destURL = localDirURL.appendingPathComponent(entry.name, isDirectory: remoteItem.isDirectory)
                guard destURL.standardizedFileURL.deletingLastPathComponent().path == localDirURL.standardizedFileURL.path else {
                    continue
                }
                let bytes: Int64 = remoteItem.isDirectory ? 0 : Int64(clamping: remoteItem.size)
                jobs.append(.download(remotePath: remoteItem.path, localDestURL: destURL, totalBytes: bytes))

            case .skip, .conflict:
                continue
            }
        }

        guard !jobs.isEmpty else { return 0 }
        isSyncing = true
        activeSyncCompletion = onComplete
        final class MainActorCompletionBox: @unchecked Sendable {
            var callback: ((SFTPBatchTracker.Snapshot) -> Void)?
            init(_ callback: ((SFTPBatchTracker.Snapshot) -> Void)?) {
                self.callback = callback
            }
        }
        let completionBox = MainActorCompletionBox(onComplete)
        let tracker = SFTPBatchTracker(total: jobs.count)

        for job in jobs {
            switch job {
            case .upload(let localURL, let remoteDestPath):
                transferManager.enqueueUpload(
                    session: session,
                    localURL: localURL,
                    remotePath: remoteDestPath,
                    tabID: tabID,
                    onResult: { [weak self] result in
                        let outcome: SFTPBatchTracker.Outcome = switch result {
                        case .success: .succeeded
                        case .failure(let err): err is CancellationError ? .cancelled : .failed
                        }
                        let snapshot = tracker.record(outcome)
                        if snapshot.isDone {
                            Task { @MainActor [weak self] in
                                if let self {
                                    self.completeSyncBatch(snapshot)
                                } else {
                                    // Sheet dismissed before batch finished: still invoke caller completion
                                    // so remote SFTP refreshes and the completion toast displays.
                                    let cb = completionBox.callback
                                    completionBox.callback = nil
                                    cb?(snapshot)
                                }
                            }
                        }
                    }
                )

            case .download(let remoteFilePath, let localDestURL, let totalBytes):
                transferManager.enqueueDownload(
                    session: session,
                    remotePath: remoteFilePath,
                    localURL: localDestURL,
                    totalBytes: totalBytes,
                    onCompleted: nil,
                    onResult: { [weak self] result in
                        let outcome: SFTPBatchTracker.Outcome = switch result {
                        case .success: .succeeded
                        case .failure(let err): err is CancellationError ? .cancelled : .failed
                        }
                        let snapshot = tracker.record(outcome)
                        if snapshot.isDone {
                            Task { @MainActor [weak self] in
                                if let self {
                                    self.completeSyncBatch(snapshot)
                                } else {
                                    let cb = completionBox.callback
                                    completionBox.callback = nil
                                    cb?(snapshot)
                                }
                            }
                        }
                    }
                )
            }
        }

        return jobs.count
    }

    private func completeSyncBatch(_ snapshot: SFTPBatchTracker.Snapshot) {
        isSyncing = false
        let callback = activeSyncCompletion
        activeSyncCompletion = nil
        callback?(snapshot)
    }

    // MARK: - Local Filesystem Listing Helper

    nonisolated public static func expandLocalPath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return FileManager.default.homeDirectoryForCurrentUser.path
        }
        return (trimmed as NSString).expandingTildeInPath
    }

    nonisolated public static func readLocalDirectoryItems(atPath rawPath: String) throws -> [SFTPItem] {
        let target = expandLocalPath(rawPath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: target, isDirectory: &isDir), isDir.boolValue else {
            throw NSError(
                domain: "ApexUI.SFTPFolderCompare",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "本地目录不存在或不可访问：\(target)"]
            )
        }

        let names = try fm.contentsOfDirectory(atPath: target)
        var items: [SFTPItem] = []
        items.reserveCapacity(names.count)

        for name in names where name != "." && name != ".." {
            let fullPath = (target as NSString).appendingPathComponent(name)
            if let attrs = try? fm.attributesOfItem(atPath: fullPath) {
                let type = attrs[.type] as? FileAttributeType
                let isDirectory = (type == .typeDirectory)
                let isSymlink = (type == .typeSymbolicLink)
                let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                let perms = (attrs[.posixPermissions] as? NSNumber)?.uint32Value ?? (isDirectory ? 0o755 : 0o644)
                let modDate = (attrs[.modificationDate] as? Date) ?? Date()
                items.append(SFTPItem(
                    name: name,
                    path: fullPath,
                    isDirectory: isDirectory,
                    isSymlink: isSymlink,
                    size: size,
                    permissions: perms,
                    modificationDate: modDate
                ))
            } else {
                items.append(SFTPItem(
                    name: name,
                    path: fullPath,
                    isDirectory: false
                ))
            }
        }
        return items
    }
}

/// Native SwiftUI modal sheet for comparing a local folder against the current remote SFTP folder
/// and selectively enqueuing uploads/downloads via `TransferManager`.
public struct SFTPFolderCompareSheet: View {
    public let session: (any SSHSessionProtocol)?
    public let tabID: UUID?
    public let onSyncCompleted: (SFTPBatchTracker.Snapshot) -> Void

    @StateObject private var viewModel: SFTPFolderCompareViewModel
    @Environment(\.dismiss) private var dismiss

    public init(
        initialLocalPath: String,
        remotePath: String,
        remoteItems: [SFTPItem],
        includeHiddenFiles: Bool,
        session: (any SSHSessionProtocol)?,
        tabID: UUID? = nil,
        onSyncCompleted: @escaping (SFTPBatchTracker.Snapshot) -> Void
    ) {
        self._viewModel = StateObject(wrappedValue: SFTPFolderCompareViewModel(
            initialLocalPath: initialLocalPath,
            remotePath: remotePath,
            remoteItems: remoteItems,
            includeHiddenFiles: includeHiddenFiles
        ))
        self.session = session
        self.tabID = tabID
        self.onSyncCompleted = onSyncCompleted
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            folderAndPresetControls
            Divider()
            summaryAndFilterBar
            Divider()
            entriesContent
            Divider()
            footerBar
        }
        .frame(minWidth: 780, idealWidth: 880, minHeight: 520, idealHeight: 600)
        .background(ApexStyle.surface)
        .onAppear {
            viewModel.reloadLocalAndCompareAsync()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.left.arrow.right.square.fill")
                .apexHeaderIcon()

            VStack(alignment: .leading, spacing: 2) {
                Text("目录对比与选择性同步")
                    .apexHeaderTitle()
                Text("远端目录：\(viewModel.remotePath)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(ApexStyle.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            ApexIconButton(icon: "xmark", label: "关闭目录对比同步", size: 24, iconSize: 11) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, 10)
        .background(ApexStyle.surface)
    }

    private var folderAndPresetControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(ApexStyle.accent)
                Text("本地目录:")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(ApexStyle.secondary)

                Text(viewModel.localPath)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(ApexStyle.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
                    .overlay(
                        RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                            .stroke(ApexStyle.border.opacity(0.6), lineWidth: 0.75)
                    )

                ApexActionButton("选择文件夹…", icon: "folder.badge.gearshape", tint: ApexStyle.accent, size: .small) {
                    chooseLocalFolder()
                }

                ApexIconButton(icon: "arrow.clockwise", label: "重新扫描对比", size: 24, iconSize: 11) {
                    viewModel.reloadLocalAndCompareAsync()
                }
            }

            HStack(spacing: 12) {
                Text("同步策略:")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(ApexStyle.secondary)

                Picker("同步策略", selection: $viewModel.preset) {
                    ForEach(SFTPSyncDirectionPreset.allCases) { p in
                        Text(p.displayTitle).tag(p)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(maxWidth: 340)

                Text(viewModel.preset.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(ApexStyle.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Toggle("包含隐藏文件", isOn: $viewModel.includeHiddenFiles)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))
            }
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, 10)
        .background(ApexStyle.subtleSurface.opacity(0.45))
    }

    private var summaryAndFilterBar: some View {
        HStack(spacing: 8) {
            Picker("差异筛选", selection: $viewModel.filter) {
                ForEach(SFTPCompareFilter.allCases) { f in
                    Text(f.rawValue).tag(f)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)

            Spacer(minLength: 8)

            summaryPill("仅本地 \(viewModel.summary.onlyLocalCount)", color: ApexStyle.accent)
            summaryPill("仅远端 \(viewModel.summary.onlyRemoteCount)", color: ApexStyle.success)
            summaryPill("内容差异 \(viewModel.summary.modifiedCount)", color: ApexStyle.warning)
            if viewModel.summary.typeMismatchCount > 0 {
                summaryPill("类型冲突 \(viewModel.summary.typeMismatchCount)", color: ApexStyle.error)
            }
            summaryPill("一致 \(viewModel.summary.identicalCount)", color: ApexStyle.secondary)
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, 8)
        .background(ApexStyle.surface)
    }

    @ViewBuilder
    private var entriesContent: some View {
        if let err = viewModel.loadError {
            ContentUnavailableView {
                Label("无法读取本地文件夹", systemImage: "folder.badge.questionmark")
            } description: {
                Text(err)
            } actions: {
                Button("重新选择本地目录…") {
                    chooseLocalFolder()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.filteredEntries.isEmpty {
            ContentUnavailableView(
                viewModel.filter == .identical ? "没有一致的文件项" : "当前筛选下无差异文件",
                systemImage: "checkmark.seal",
                description: Text("本地目录与远端目录在该分类下已完全对齐")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(viewModel.filteredEntries) { entry in
                        compareRow(entry)
                    }
                }
                .padding(.horizontal, ApexStyle.s4)
                .padding(.vertical, 10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            Button("全选当前可同步项") {
                viewModel.selectAllVisibleSyncable()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(ApexStyle.accent)

            Text("·")
                .foregroundStyle(ApexStyle.secondary)

            Button("清空选择") {
                viewModel.clearAllSelections()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(ApexStyle.secondary)

            Spacer()

            Text("已选 \(viewModel.totalSelectedCount) 项（↑ 上传 \(viewModel.selectedUploadCount) · ↓ 下载 \(viewModel.selectedDownloadCount)）")
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(ApexStyle.secondary)

            ApexActionButton("取消", tint: ApexStyle.secondary, size: .small) {
                dismiss()
            }

            ApexActionButton(
                "开始同步所选文件",
                icon: "arrow.triangle.2.circlepath",
                tint: ApexStyle.accent,
                size: .small,
                isProminent: true
            ) {
                startSync()
            }
            .disabled(session == nil || viewModel.totalSelectedCount == 0 || viewModel.isSyncing)
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, 10)
        .background(ApexStyle.surface)
    }

    private func summaryPill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background(color.opacity(0.12), in: Capsule())
            .fixedSize(horizontal: true, vertical: false)
    }

    private func compareRow(_ entry: SFTPComparedEntry) -> some View {
        let tint = statusColor(for: entry.status)
        let isSelectable = viewModel.canSelectRow(entry)
        let isSelected = viewModel.isRowSelected(entry.name)
        let action = viewModel.selectedAction(for: entry.name)

        return HStack(spacing: 10) {
            Button {
                viewModel.toggleRowSelection(entry.name)
            } label: {
                Image(systemName: isSelected ? "checkmark.square.fill" : (entry.status == .typeMismatch ? "exclamationmark.triangle.fill" : "square"))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(
                        entry.status == .typeMismatch
                            ? ApexStyle.error
                            : (isSelected ? ApexStyle.accent : ApexStyle.secondary.opacity(isSelectable ? 0.85 : 0.35))
                    )
            }
            .buttonStyle(.plain)
            .disabled(!isSelectable)

            Image(systemName: entry.isDirectoryOnEitherSide ? "folder.fill" : "doc.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(tint)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.name)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(ApexStyle.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text(entry.status.displayTitle)
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(tint)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))

                    if let newer = entry.newerSide {
                        let newerColor: Color = newer == .localNewer ? ApexStyle.accent : (newer == .remoteNewer ? ApexStyle.success : ApexStyle.warning)
                        Text(newer.displayTitle)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(newerColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(newerColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                    }
                }

                Text(entry.detailText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(entry.status == .typeMismatch ? ApexStyle.error : ApexStyle.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 2) {
                Text("本地: \(entry.localItem.map { "\($0.formattedSize) · \(SFTPView.formatRowDate($0.modificationDate))" } ?? "—")")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(ApexStyle.secondary)
                Text("远端: \(entry.remoteItem.map { "\($0.formattedSize) · \(SFTPView.formatRowDate($0.modificationDate))" } ?? "—")")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(ApexStyle.secondary)
            }

            if entry.status == .modified {
                Menu {
                    Button {
                        viewModel.setExplicitAction(for: entry.name, action: .upload)
                    } label: {
                        Label("上传本地覆盖远端 (↑)", systemImage: "arrow.up.circle")
                    }
                    Button {
                        viewModel.setExplicitAction(for: entry.name, action: .download)
                    } label: {
                        Label("下载远端覆盖本地 (↓)", systemImage: "arrow.down.circle")
                    }
                    Divider()
                    Button {
                        viewModel.setExplicitAction(for: entry.name, action: .skip)
                    } label: {
                        Label("跳过此文件", systemImage: "minus.circle")
                    }
                } label: {
                    actionBadge(action)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .fixedSize()
            } else {
                actionBadge(action)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isSelected ? ApexStyle.accent.opacity(0.07) : ApexStyle.subtleSurface.opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(isSelected ? ApexStyle.accent.opacity(0.45) : ApexStyle.border.opacity(0.45), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private func actionBadge(_ action: SFTPSyncAction) -> some View {
        switch action {
        case .upload:
            Text("↑ 上传")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(ApexStyle.accent)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(ApexStyle.accent.opacity(0.14), in: Capsule())
                .frame(minWidth: 58)
        case .download:
            Text("↓ 下载")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(ApexStyle.success)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(ApexStyle.success.opacity(0.14), in: Capsule())
                .frame(minWidth: 58)
        case .conflict:
            Text("冲突跳过")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(ApexStyle.error)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(ApexStyle.error.opacity(0.14), in: Capsule())
                .frame(minWidth: 58)
        case .skip:
            Text("跳过")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(ApexStyle.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(ApexStyle.subtleSurface, in: Capsule())
                .frame(minWidth: 58)
        }
    }

    private func statusColor(for status: SFTPDiffStatus) -> Color {
        switch status {
        case .onlyLocal: return ApexStyle.accent
        case .onlyRemote: return ApexStyle.success
        case .modified: return ApexStyle.warning
        case .typeMismatch: return ApexStyle.error
        case .identical: return ApexStyle.secondary
        }
    }

    private func chooseLocalFolder() {
        let panel = NSOpenPanel()
        panel.title = "选择用于对比同步的本地文件夹"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "选择文件夹"
        panel.directoryURL = URL(fileURLWithPath: SFTPFolderCompareViewModel.expandLocalPath(viewModel.localPath), isDirectory: true)
        if panel.runModal() == .OK, let picked = panel.url {
            if DistributionChannel.current == .appStore {
                try? FileAccessStore.shared.remember(picked, isDirectory: true)
            }
            viewModel.localPath = picked.path
            viewModel.reloadLocalAndCompareAsync()
        }
    }

    private func startSync() {
        guard let session else { return }
        let count = viewModel.enqueueSelectedTransfers(
            session: session,
            transferManager: .shared,
            tabID: tabID,
            onComplete: onSyncCompleted
        )
        if count > 0 {
            dismiss()
        }
    }
}
