import Foundation

/// Classification of an entry when comparing a local directory against a remote SFTP directory.
public enum SFTPDiffStatus: String, CaseIterable, Sendable, Equatable, Hashable, Identifiable {
    case onlyLocal
    case onlyRemote
    case modified
    case typeMismatch
    case identical

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .onlyLocal: return "仅本地"
        case .onlyRemote: return "仅远端"
        case .modified: return "内容差异"
        case .typeMismatch: return "类型冲突"
        case .identical: return "一致"
        }
    }
}

/// Indicates which side has the newer modification timestamp for a `.modified` entry.
public enum SFTPNewerSide: String, Sendable, Equatable, Hashable {
    case localNewer
    case remoteNewer
    case sameTimestamp

    public var displayTitle: String {
        switch self {
        case .localNewer: return "本地较新"
        case .remoteNewer: return "远端较新"
        case .sameTimestamp: return "时间相近（大小不同）"
        }
    }
}

/// High-level sync preset controlling default upload/download selection without destructive deletes.
public enum SFTPSyncDirectionPreset: String, CaseIterable, Sendable, Equatable, Hashable, Identifiable {
    case bidirectionalNewer
    case mirrorLocalToRemote
    case mirrorRemoteToLocal

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .bidirectionalNewer: return "双向较新合并"
        case .mirrorLocalToRemote: return "本地 → 远端"
        case .mirrorRemoteToLocal: return "远端 → 本地"
        }
    }

    public var subtitle: String {
        switch self {
        case .bidirectionalNewer:
            return "上传仅本地与本地较新项，下载仅远端与远端较新项（无删除，冲突自动跳过）"
        case .mirrorLocalToRemote:
            return "仅将本地新增与本地较新文件上传至远端（不删除远端独有文件）"
        case .mirrorRemoteToLocal:
            return "仅将远端新增与远端较新文件下载至本地（不删除本地独有文件）"
        }
    }
}

/// Planned transfer action for a single compared directory entry.
public enum SFTPSyncAction: String, Sendable, Equatable, Hashable {
    case upload
    case download
    case skip
    case conflict

    public var isTransfer: Bool {
        self == .upload || self == .download
    }
}

/// UI filter category for directory comparison results.
public enum SFTPCompareFilter: String, CaseIterable, Sendable, Equatable, Hashable, Identifiable {
    case allDifferences = "全部差异"
    case onlyLocal = "仅本地"
    case onlyRemote = "仅远端"
    case modified = "内容差异"
    case identical = "一致"

    public var id: String { rawValue }
}

/// A single entry produced by `SFTPDirectoryComparator.compare`.
public struct SFTPComparedEntry: Identifiable, Sendable, Equatable, Hashable {
    public var id: String { name }
    public let name: String
    public let status: SFTPDiffStatus
    public let newerSide: SFTPNewerSide?
    public let sizeDiffers: Bool
    public let timestampDeltaSeconds: TimeInterval?
    public let localItem: SFTPItem?
    public let remoteItem: SFTPItem?

    public init(
        name: String,
        status: SFTPDiffStatus,
        newerSide: SFTPNewerSide? = nil,
        sizeDiffers: Bool = false,
        timestampDeltaSeconds: TimeInterval? = nil,
        localItem: SFTPItem? = nil,
        remoteItem: SFTPItem? = nil
    ) {
        self.name = name
        self.status = status
        self.newerSide = newerSide
        self.sizeDiffers = sizeDiffers
        self.timestampDeltaSeconds = timestampDeltaSeconds
        self.localItem = localItem
        self.remoteItem = remoteItem
    }

    public var isDirectoryOnEitherSide: Bool {
        (localItem?.isDirectory ?? false) || (remoteItem?.isDirectory ?? false)
    }

    public var detailText: String {
        switch status {
        case .onlyLocal:
            return "仅存在于本地目录"
        case .onlyRemote:
            return "仅存在于远端目录"
        case .typeMismatch:
            let localKind = Self.describeItemKind(localItem)
            let remoteKind = Self.describeItemKind(remoteItem)
            return "类型不一致（本地: \(localKind) / 远端: \(remoteKind)），已安全隔离跳过"
        case .modified:
            var reasons: [String] = []
            if sizeDiffers, let l = localItem, let r = remoteItem {
                reasons.append("大小 \(l.formattedSize) vs \(r.formattedSize)")
            }
            if let newerSide {
                reasons.append(newerSide.displayTitle)
            }
            return reasons.isEmpty ? "内容存在差异" : reasons.joined(separator: " · ")
        case .identical:
            return "大小与修改时间一致"
        }
    }

    private static func describeItemKind(_ item: SFTPItem?) -> String {
        guard let item else { return "缺失" }
        if item.isSymlink { return "符号链接" }
        return item.isDirectory ? "目录" : "文件"
    }
}

/// Aggregated statistics for a local vs remote directory comparison.
public struct SFTPDirectoryCompareSummary: Sendable, Equatable {
    public let onlyLocalCount: Int
    public let onlyRemoteCount: Int
    public let modifiedCount: Int
    public let typeMismatchCount: Int
    public let identicalCount: Int

    public static let empty = SFTPDirectoryCompareSummary(
        onlyLocalCount: 0,
        onlyRemoteCount: 0,
        modifiedCount: 0,
        typeMismatchCount: 0,
        identicalCount: 0
    )

    public init(
        onlyLocalCount: Int,
        onlyRemoteCount: Int,
        modifiedCount: Int,
        typeMismatchCount: Int,
        identicalCount: Int
    ) {
        self.onlyLocalCount = onlyLocalCount
        self.onlyRemoteCount = onlyRemoteCount
        self.modifiedCount = modifiedCount
        self.typeMismatchCount = typeMismatchCount
        self.identicalCount = identicalCount
    }

    public var differenceCount: Int {
        onlyLocalCount + onlyRemoteCount + modifiedCount + typeMismatchCount
    }

    public var totalCount: Int {
        differenceCount + identicalCount
    }
}

/// Complete comparison output pairing sorted entries with their summary counts.
public struct SFTPDirectoryCompareResult: Sendable, Equatable {
    public let entries: [SFTPComparedEntry]
    public let summary: SFTPDirectoryCompareSummary

    public init(entries: [SFTPComparedEntry], summary: SFTPDirectoryCompareSummary) {
        self.entries = entries
        self.summary = summary
    }
}

/// O(N) dictionary-keyed local vs remote SFTP directory comparator and non-destructive sync planner.
public enum SFTPDirectoryComparator: Sendable {
    public static let defaultTimestampTolerance: TimeInterval = 2.0

    /// Validates that an entry name is a single safe basename with no path separators, NULs, or `.` / `..` traversal.
    public static func isSafeSyncEntryName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        for scalar in name.unicodeScalars {
            if scalar == "/" || scalar == "\\" || scalar == "\0" || scalar == "\r" || scalar == "\n" {
                return false
            }
        }
        return true
    }

    /// Performs an O(N + M) dictionary-keyed diff between `localItems` and `remoteItems`.
    public static func compare(
        localItems: [SFTPItem],
        remoteItems: [SFTPItem],
        includeHidden: Bool = true,
        timestampTolerance: TimeInterval = defaultTimestampTolerance
    ) -> SFTPDirectoryCompareResult {
        let tolerance = max(0, timestampTolerance)

        var localByName: [String: SFTPItem] = [:]
        localByName.reserveCapacity(localItems.count)
        for item in localItems {
            let name = item.name
            if name.isEmpty || name == "." || name == ".." || item.isParentNavigationEntry { continue }
            if !includeHidden && name.hasPrefix(".") { continue }
            if localByName[name] == nil {
                localByName[name] = item
            }
        }

        var remoteByName: [String: SFTPItem] = [:]
        remoteByName.reserveCapacity(remoteItems.count)
        for item in remoteItems {
            let name = item.name
            if name.isEmpty || name == "." || name == ".." || item.isParentNavigationEntry { continue }
            if !includeHidden && name.hasPrefix(".") { continue }
            if remoteByName[name] == nil {
                remoteByName[name] = item
            }
        }

        var allNames = Set<String>()
        allNames.reserveCapacity(localByName.count + remoteByName.count)
        for key in localByName.keys { allNames.insert(key) }
        for key in remoteByName.keys { allNames.insert(key) }

        var entries: [SFTPComparedEntry] = []
        entries.reserveCapacity(allNames.count)

        var onlyLocalCount = 0
        var onlyRemoteCount = 0
        var modifiedCount = 0
        var typeMismatchCount = 0
        var identicalCount = 0

        for name in allNames {
            let local = localByName[name]
            let remote = remoteByName[name]

            switch (local, remote) {
            case (.some(let l), .none):
                onlyLocalCount += 1
                entries.append(SFTPComparedEntry(
                    name: name,
                    status: .onlyLocal,
                    localItem: l,
                    remoteItem: nil
                ))

            case (.none, .some(let r)):
                onlyRemoteCount += 1
                entries.append(SFTPComparedEntry(
                    name: name,
                    status: .onlyRemote,
                    localItem: nil,
                    remoteItem: r
                ))

            case (.some(let l), .some(let r)):
                if l.isDirectory != r.isDirectory || l.isSymlink != r.isSymlink {
                    typeMismatchCount += 1
                    entries.append(SFTPComparedEntry(
                        name: name,
                        status: .typeMismatch,
                        localItem: l,
                        remoteItem: r
                    ))
                } else if l.isDirectory && r.isDirectory {
                    identicalCount += 1
                    entries.append(SFTPComparedEntry(
                        name: name,
                        status: .identical,
                        localItem: l,
                        remoteItem: r
                    ))
                } else {
                    let sizeDiff = l.size != r.size
                    let delta = l.modificationDate.timeIntervalSince(r.modificationDate)
                    let timeDiff = abs(delta) > tolerance

                    if sizeDiff || timeDiff {
                        modifiedCount += 1
                        let newer: SFTPNewerSide
                        if delta > tolerance {
                            newer = .localNewer
                        } else if delta < -tolerance {
                            newer = .remoteNewer
                        } else {
                            newer = .sameTimestamp
                        }
                        entries.append(SFTPComparedEntry(
                            name: name,
                            status: .modified,
                            newerSide: newer,
                            sizeDiffers: sizeDiff,
                            timestampDeltaSeconds: delta,
                            localItem: l,
                            remoteItem: r
                        ))
                    } else {
                        identicalCount += 1
                        entries.append(SFTPComparedEntry(
                            name: name,
                            status: .identical,
                            timestampDeltaSeconds: delta,
                            localItem: l,
                            remoteItem: r
                        ))
                    }
                }

            case (.none, .none):
                break
            }
        }

        entries.sort { lhs, rhs in
            let r1 = sortRank(lhs.status)
            let r2 = sortRank(rhs.status)
            if r1 != r2 { return r1 < r2 }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        let summary = SFTPDirectoryCompareSummary(
            onlyLocalCount: onlyLocalCount,
            onlyRemoteCount: onlyRemoteCount,
            modifiedCount: modifiedCount,
            typeMismatchCount: typeMismatchCount,
            identicalCount: identicalCount
        )
        return SFTPDirectoryCompareResult(entries: entries, summary: summary)
    }

    /// Computes the non-destructive recommended sync action for a single compared entry under `preset`.
    public static func recommendedAction(
        for entry: SFTPComparedEntry,
        preset: SFTPSyncDirectionPreset
    ) -> SFTPSyncAction {
        guard isSafeSyncEntryName(entry.name) else {
            return .conflict
        }
        switch entry.status {
        case .typeMismatch:
            return .conflict
        case .identical:
            return .skip
        case .onlyLocal:
            switch preset {
            case .mirrorLocalToRemote, .bidirectionalNewer:
                return .upload
            case .mirrorRemoteToLocal:
                return .skip
            }
        case .onlyRemote:
            switch preset {
            case .mirrorRemoteToLocal, .bidirectionalNewer:
                return .download
            case .mirrorLocalToRemote:
                return .skip
            }
        case .modified:
            switch preset {
            case .mirrorLocalToRemote:
                return entry.newerSide == .localNewer ? .upload : .skip
            case .mirrorRemoteToLocal:
                return entry.newerSide == .remoteNewer ? .download : .skip
            case .bidirectionalNewer:
                switch entry.newerSide {
                case .localNewer: return .upload
                case .remoteNewer: return .download
                case .sameTimestamp, .none: return .skip
                }
            }
        }
    }

    /// Computes a dictionary mapping `entry.name` to its recommended `SFTPSyncAction` under `preset`.
    public static func recommendedActions(
        for entries: [SFTPComparedEntry],
        preset: SFTPSyncDirectionPreset
    ) -> [String: SFTPSyncAction] {
        var map: [String: SFTPSyncAction] = [:]
        map.reserveCapacity(entries.count)
        for entry in entries {
            map[entry.name] = recommendedAction(for: entry, preset: preset)
        }
        return map
    }

    /// Filters compared entries for presentation.
    public static func filter(
        _ entries: [SFTPComparedEntry],
        by filter: SFTPCompareFilter
    ) -> [SFTPComparedEntry] {
        switch filter {
        case .allDifferences:
            return entries.filter { $0.status != .identical }
        case .onlyLocal:
            return entries.filter { $0.status == .onlyLocal }
        case .onlyRemote:
            return entries.filter { $0.status == .onlyRemote }
        case .modified:
            return entries.filter { $0.status == .modified || $0.status == .typeMismatch }
        case .identical:
            return entries.filter { $0.status == .identical }
        }
    }

    private static func sortRank(_ status: SFTPDiffStatus) -> Int {
        switch status {
        case .typeMismatch: return 0
        case .modified: return 1
        case .onlyLocal: return 2
        case .onlyRemote: return 3
        case .identical: return 4
        }
    }
}
