import Foundation

/// Persistent single-level folder (group) metadata for organizing SSH sessions.
public struct SessionFolder: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var icon: String?
    public var colorHex: String?
    public var sortOrder: Int
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        icon: String? = nil,
        colorHex: String? = nil,
        sortOrder: Int = 0,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = Self.normalizedName(name)
        self.icon = icon
        self.colorHex = colorHex
        self.sortOrder = sortOrder
        self.updatedAt = updatedAt
    }

    /// Preset SF Symbols curated for server/ops folders.
    public static let presetIcons: [(symbol: String, label: String)] = [
        ("folder.fill", "默认文件夹"),
        ("flame.fill", "生产环境"),
        ("testtube.2", "测试环境"),
        ("cylinder.split.1x2.fill", "数据库"),
        ("cloud.fill", "云端集群"),
        ("server.rack", "物理机房"),
        ("network", "网络网关"),
        ("cpu", "算力节点"),
        ("lock.shield.fill", "堡垒安全"),
        ("shippingbox.fill", "容器镜像"),
        ("terminal.fill", "运维工具"),
        ("star.fill", "重点关注")
    ]

    /// Preset hex accent colors matching `SessionEditModal` & `ApexStyle`.
    public static let presetColors: [(hex: String, label: String)] = [
        ("#0A84FF", "海洋蓝"),
        ("#34C759", "翡翠绿"),
        ("#FF9F0A", "琥珀橙"),
        ("#FF453A", "警戒红"),
        ("#BF5AF2", "极光紫"),
        ("#64D2FF", "天青蓝"),
        ("#FF375F", "玫瑰红"),
        ("#8E8E93", "中性灰")
    ]

    /// Trims surrounding whitespace/newlines and collapses internal line breaks.
    public static func normalizedName(_ raw: String) -> String {
        let collapsed = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The built-in fallback group (`常用会话`) cannot be renamed or deleted.
    public static func isProtectedDefaultFolder(_ name: String) -> Bool {
        normalizedName(name).caseInsensitiveCompare(L10n.generalFolder) == .orderedSame
    }

    /// Default SF Symbol when no custom icon has been selected for a folder name.
    public static func defaultIcon(for name: String) -> String {
        switch normalizedName(name) {
        case "生产环境", "Production":
            return "flame.fill"
        case "测试环境", "Staging":
            return "testtube.2"
        case "数据库", "Database":
            return "cylinder.split.1x2.fill"
        default:
            return "folder.fill"
        }
    }
}
