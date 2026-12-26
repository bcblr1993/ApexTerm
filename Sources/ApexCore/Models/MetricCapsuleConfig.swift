import Foundation

/// Selectable telemetry fields displayed inside the collapsed top-toolbar metric capsule.
public enum MetricCapsuleField: String, Codable, CaseIterable, Sendable, Identifiable {
    case cpu = "cpu"
    case memory = "memory"
    case disk = "disk"
    case network = "network"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .cpu: return "CPU"
        case .memory: return "内存"
        case .disk: return "磁盘"
        case .network: return "网络"
        }
    }

    public var symbolName: String {
        switch self {
        case .cpu: return "cpu"
        case .memory: return "memorychip"
        case .disk: return "internaldrive"
        case .network: return "arrow.up.arrow.down"
        }
    }

    /// Canonical display order for the collapsed metric capsule.
    public static let canonicalOrder: [MetricCapsuleField] = [.cpu, .memory, .disk, .network]

    /// Deduplicates, sorts into canonical order, and guarantees at least one field (`[.cpu]`) remains active.
    public static func normalized(_ fields: [MetricCapsuleField]) -> [MetricCapsuleField] {
        let selected = Set(fields)
        let ordered = canonicalOrder.filter { selected.contains($0) }
        return ordered.isEmpty ? [.cpu] : ordered
    }
}

/// Quick preset combinations offered in the capsule customization menu.
public struct MetricCapsulePreset: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let fields: [MetricCapsuleField]

    public init(id: String, title: String, fields: [MetricCapsuleField]) {
        self.id = id
        self.title = title
        self.fields = MetricCapsuleField.normalized(fields)
    }

    public static let allPresets: [MetricCapsulePreset] = [
        MetricCapsulePreset(id: "cpu-only", title: "仅 CPU", fields: [.cpu]),
        MetricCapsulePreset(id: "memory-only", title: "仅内存", fields: [.memory]),
        MetricCapsulePreset(id: "cpu-memory", title: "CPU + 内存", fields: [.cpu, .memory]),
        MetricCapsulePreset(id: "cpu-memory-disk", title: "CPU + 内存 + 磁盘", fields: [.cpu, .memory, .disk])
    ]
}

/// Severity level derived from currently displayed capsule metrics.
public enum MetricCapsuleAlertLevel: Int, Comparable, Sendable, Equatable {
    case normal = 0
    case warning = 1
    case critical = 2

    public static func < (lhs: MetricCapsuleAlertLevel, rhs: MetricCapsuleAlertLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Pure, fast formatter for collapsed toolbar metric capsules and server IP endpoint pills.
public struct MetricCapsuleDisplayFormatter: Sendable {
    public struct FormattedSegment: Sendable, Equatable {
        public let field: MetricCapsuleField
        public let text: String
        public let alertLevel: MetricCapsuleAlertLevel

        public init(field: MetricCapsuleField, text: String, alertLevel: MetricCapsuleAlertLevel) {
            self.field = field
            self.text = text
            self.alertLevel = alertLevel
        }
    }

    /// Formats a byte-per-second throughput rate using compact units (`B/s`, `K/s`, `M/s`, `G/s`).
    public static func formatCompactNetworkRate(_ bytesPerSec: Double) -> String {
        guard bytesPerSec.isFinite, bytesPerSec > 0 else { return "0B/s" }

        let kib = 1024.0
        let mib = kib * 1024.0
        let gib = mib * 1024.0

        if bytesPerSec < kib {
            return String(format: "%.0fB/s", bytesPerSec)
        }
        if bytesPerSec < mib {
            let value = bytesPerSec / kib
            return value >= 10.0 ? String(format: "%.0fK/s", value) : String(format: "%.1fK/s", value)
        }
        if bytesPerSec < gib {
            let value = bytesPerSec / mib
            return value >= 10.0 ? String(format: "%.0fM/s", value) : String(format: "%.1fM/s", value)
        }
        let value = bytesPerSec / gib
        return value >= 10.0 ? String(format: "%.0fG/s", value) : String(format: "%.1fG/s", value)
    }

    /// Formats a single metric capsule segment with tabular-friendly short labels.
    public static func segment(for field: MetricCapsuleField, snapshot: ServerMetricsSnapshot) -> String {
        switch field {
        case .cpu:
            let pct = clampedPercent(snapshot.cpuUsagePercent)
            return String(format: "CPU %.0f%%", pct)
        case .memory:
            guard snapshot.memoryTotalBytes > 0 else { return "内存 --" }
            let pct = clampedPercent(snapshot.memoryUsagePercent)
            return String(format: "内存 %.0f%%", pct)
        case .disk:
            guard snapshot.diskTotalBytes > 0 else { return "磁盘 --" }
            let pct = clampedPercent(snapshot.diskUsagePercent)
            return String(format: "磁盘 %.0f%%", pct)
        case .network:
            let rx = formatCompactNetworkRate(snapshot.networkRxBytesPerSec)
            let tx = formatCompactNetworkRate(snapshot.networkTxBytesPerSec)
            return "↓\(rx) ↑\(tx)"
        }
    }

    /// Computes alert severity for a single metric field.
    public static func alertLevel(for field: MetricCapsuleField, snapshot: ServerMetricsSnapshot) -> MetricCapsuleAlertLevel {
        switch field {
        case .cpu:
            let pct = clampedPercent(snapshot.cpuUsagePercent)
            if pct > 80 { return .critical }
            if pct > 50 { return .warning }
            return .normal
        case .memory:
            guard snapshot.memoryTotalBytes > 0 else { return .normal }
            let pct = clampedPercent(snapshot.memoryUsagePercent)
            if pct > 85 { return .critical }
            if pct > 70 { return .warning }
            return .normal
        case .disk:
            guard snapshot.diskTotalBytes > 0 else { return .normal }
            let pct = clampedPercent(snapshot.diskUsagePercent)
            if pct > 85 { return .critical }
            if pct > 70 { return .warning }
            return .normal
        case .network:
            return .normal
        }
    }

    /// Produces ordered, formatted segments for the selected capsule fields.
    public static func segments(snapshot: ServerMetricsSnapshot, fields: [MetricCapsuleField]) -> [FormattedSegment] {
        let normalizedFields = MetricCapsuleField.normalized(fields)
        return normalizedFields.map { field in
            FormattedSegment(
                field: field,
                text: segment(for: field, snapshot: snapshot),
                alertLevel: alertLevel(for: field, snapshot: snapshot)
            )
        }
    }

    /// Produces the single-line collapsed toolbar capsule summary joined by `" · "`.
    public static func formatSummary(snapshot: ServerMetricsSnapshot, fields: [MetricCapsuleField]) -> String {
        segments(snapshot: snapshot, fields: fields)
            .map(\.text)
            .joined(separator: " · ")
    }

    /// Computes the highest alert severity across ONLY the currently selected capsule fields.
    public static func highestAlertLevel(snapshot: ServerMetricsSnapshot, fields: [MetricCapsuleField]) -> MetricCapsuleAlertLevel {
        let normalizedFields = MetricCapsuleField.normalized(fields)
        return normalizedFields
            .map { alertLevel(for: $0, snapshot: snapshot) }
            .max() ?? .normal
    }

    /// Returns a clean, trimmed address suitable for clipboard copy (strips surrounding IPv6 brackets if present).
    public static func copyableAddress(host: String?) -> String? {
        guard let raw = host else { return nil }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count > 2 {
            trimmed = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Formats the display string for the performance panel endpoint pill.
    /// Appends `:port` when `port != 22` and wraps bare IPv6 literals in brackets when a custom port is shown.
    public static func formatEndpointDisplay(host: String?, port: Int = 22) -> String? {
        guard let cleanHost = copyableAddress(host: host) else { return nil }
        let effectivePort = (1...65535).contains(port) ? port : 22
        guard effectivePort != 22 else { return cleanHost }
        if cleanHost.contains(":") {
            return "[\(cleanHost)]:\(effectivePort)"
        }
        return "\(cleanHost):\(effectivePort)"
    }

    private static func clampedPercent(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 100)
    }
}
