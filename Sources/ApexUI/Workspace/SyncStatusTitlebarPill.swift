import SwiftUI
import ApexCore

/// Notification posted when the user clicks "打开同步设置" in `SyncStatusTitlebarPill`
/// and no explicit `onOpenSyncSettings` closure was supplied.
public extension Notification.Name {
    static let aetherTermOpenCloudSyncSettings = Notification.Name("AetherTermOpenCloudSyncSettings")
}

/// Compact top-titlebar sync status pill with interactive detail Popover.
/// Uses pure-SwiftUI `ApexMiniSpinner` (zero `AppKitProgressView` scale faults).
public struct SyncStatusTitlebarPill: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @ObservedObject private var syncManager: iCloudSyncManager

    public let onOpenSyncSettings: (() -> Void)?

    @State private var isPopoverPresented = false
    @State private var isHovered = false
    @State private var isManualSyncing = false

    public init(
        syncManager: iCloudSyncManager = .shared,
        onOpenSyncSettings: (() -> Void)? = nil
    ) {
        self.syncManager = syncManager
        self.onOpenSyncSettings = onOpenSyncSettings
    }

    private enum VisualState {
        case disabled
        case syncing
        case successPulse
        case conflict
        case error(count: Int)
        case unavailable
        case idleSynced
        case idleUnsynced
    }

    private var visualState: VisualState {
        if !syncManager.isSyncEnabled || !syncManager.hasAnyEnabledSource {
            return .disabled
        }
        if case .syncing = syncManager.syncStatus {
            return .syncing
        }
        if syncManager.showSuccessPulse {
            return .successPulse
        }
        if syncManager.hasConflict {
            return .conflict
        }
        if case .error = syncManager.syncStatus {
            return .error(count: max(1, syncManager.consecutiveFailureCount))
        }
        if syncManager.consecutiveFailureCount > 0 {
            return .error(count: syncManager.consecutiveFailureCount)
        }
        if case .unavailable = syncManager.syncStatus {
            return .unavailable
        }
        if syncManager.lastSyncDate != nil {
            return .idleSynced
        }
        return .idleUnsynced
    }

    public var body: some View {
        Button {
            isPopoverPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                pillLeadingIcon
                if let label = pillText {
                    Text(label)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .foregroundStyle(pillForegroundColor)
            .padding(.horizontal, pillText == nil ? 7 : 9)
            .frame(height: 24)
            .background(
                Capsule()
                    .fill(pillBackgroundColor)
            )
            .overlay(
                Capsule()
                    .stroke(pillBorderColor, lineWidth: 0.75)
            )
            .contentShape(Capsule())
            .fixedSize()
        }
        .buttonStyle(.plain)
        .transaction { $0.animation = nil }
        .onHover { hovering in
            isHovered = hovering
        }
        .help(tooltipText)
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityIdentifier("titlebar.syncStatusPill")
        .popover(isPresented: $isPopoverPresented, arrowEdge: .bottom) {
            popoverContent
                .apexTheme()
        }
    }

    @ViewBuilder
    private var pillLeadingIcon: some View {
        switch visualState {
        case .disabled:
            Image(systemName: "icloud.slash")
                .font(.system(size: 10.5, weight: .medium))
        case .syncing:
            ApexMiniSpinner(size: 10, lineWidth: 1.5, tint: ApexStyle.accent)
        case .successPulse:
            Image(systemName: "checkmark.icloud.fill")
                .font(.system(size: 11, weight: .semibold))
        case .conflict:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10.5, weight: .semibold))
        case .error:
            Image(systemName: "exclamationmark.icloud.fill")
                .font(.system(size: 11, weight: .semibold))
        case .unavailable:
            Image(systemName: "icloud.slash")
                .font(.system(size: 10.5, weight: .medium))
        case .idleSynced:
            Image(systemName: "checkmark.icloud")
                .font(.system(size: 11, weight: .medium))
        case .idleUnsynced:
            Image(systemName: syncManager.sourceConfiguration.sourceType.iconName)
                .font(.system(size: 10.5, weight: .medium))
        }
    }

    private var pillText: String? {
        switch visualState {
        case .disabled:
            return nil
        case .syncing:
            return "同步中"
        case .successPulse:
            return syncManager.lastSyncSuccessBanner ?? "已同步"
        case .conflict:
            return "同步冲突"
        case .error(let count):
            return count > 1 ? "同步失败 \(count)" : "同步失败"
        case .unavailable:
            return "未就绪"
        case .idleSynced, .idleUnsynced:
            return nil
        }
    }

    private var pillForegroundColor: Color {
        switch visualState {
        case .disabled:
            return isHovered ? ApexStyle.primary : ApexStyle.secondary.opacity(0.75)
        case .syncing:
            return ApexStyle.accent
        case .successPulse:
            return ApexStyle.success
        case .conflict, .unavailable:
            return ApexStyle.warning
        case .error:
            return ApexStyle.error
        case .idleSynced:
            return isHovered ? ApexStyle.primary : ApexStyle.secondary
        case .idleUnsynced:
            return isHovered ? ApexStyle.primary : ApexStyle.secondary
        }
    }

    private var pillBackgroundColor: Color {
        switch visualState {
        case .disabled:
            return isHovered ? ApexStyle.primary.opacity(0.08) : Color.clear
        case .syncing:
            return ApexStyle.accent.opacity(isHovered ? 0.20 : 0.14)
        case .successPulse:
            return ApexStyle.success.opacity(isHovered ? 0.22 : 0.15)
        case .conflict, .unavailable:
            return ApexStyle.warning.opacity(isHovered ? 0.22 : 0.14)
        case .error:
            return ApexStyle.error.opacity(isHovered ? 0.22 : 0.14)
        case .idleSynced, .idleUnsynced:
            return isHovered ? ApexStyle.primary.opacity(0.08) : Color.clear
        }
    }

    private var pillBorderColor: Color {
        switch visualState {
        case .disabled:
            return isHovered ? ApexStyle.border.opacity(0.7) : Color.clear
        case .syncing:
            return ApexStyle.accent.opacity(0.38)
        case .successPulse:
            return ApexStyle.success.opacity(0.45)
        case .conflict, .unavailable:
            return ApexStyle.warning.opacity(0.42)
        case .error:
            return ApexStyle.error.opacity(0.45)
        case .idleSynced, .idleUnsynced:
            return isHovered ? ApexStyle.border.opacity(0.7) : Color.clear
        }
    }

    private var tooltipText: String {
        if !syncManager.isSyncEnabled {
            return "云端同步总开关已关闭（点击可快速开启或调整同步源）"
        }
        if !syncManager.hasAnyEnabledSource {
            return "尚未启用任何同步源（点击可开启同步源开关）"
        }
        if let summary = syncManager.lastSyncSummary {
            return "\(syncManager.activeSourceDisplayName) · \(summary)"
        }
        return "云端同步：\(syncManager.activeSourceDisplayName)（点击查看状态与立即同步）"
    }

    private var accessibilityLabelText: String {
        if !syncManager.isSyncEnabled {
            return "云端同步状态：总开关已关闭"
        }
        if let label = pillText {
            return "云端同步状态：\(label)，同步源 \(syncManager.activeSourceDisplayName)"
        }
        return "云端同步状态：\(syncManager.activeSourceDisplayName)"
    }

    // MARK: - Detail Popover

    private var popoverContent: some View {
        VStack(alignment: .leading, spacing: ApexStyle.s3) {
            // Header
            HStack(spacing: ApexStyle.s2) {
                Image(systemName: syncManager.sourceConfiguration.sourceType.iconName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(ApexStyle.accent)
                    .frame(width: 28, height: 28)
                    .background(ApexStyle.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))

                VStack(alignment: .leading, spacing: 1) {
                    Text(syncManager.activeSourceDisplayName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(ApexStyle.primary)
                        .lineLimit(1)
                    Text(popoverSubtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(ApexStyle.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Toggle("", isOn: $syncManager.isSyncEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel("开启云端同步总开关")
                    .accessibilityIdentifier("titlebar.syncMasterToggle")
            }

            // Per-source quick switch strip
            VStack(spacing: 4) {
                ForEach(SyncSourceType.allCases) { source in
                    let isOn = syncManager.isSourceEnabled(source)
                    HStack(spacing: 6) {
                        Image(systemName: source.iconName)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(syncManager.isSyncEnabled && isOn ? ApexStyle.accent : ApexStyle.secondary)
                            .frame(width: 16)
                        Text(source.displayName)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(syncManager.isSyncEnabled ? ApexStyle.primary : ApexStyle.secondary)
                            .lineLimit(1)
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { syncManager.isSourceEnabled(source) },
                            set: { enabled in
                                syncManager.setSourceEnabled(source, enabled: enabled)
                            }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .disabled(!syncManager.isSyncEnabled)
                        .accessibilityLabel("启用 \(source.displayName) 同步")
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                }
            }
            .padding(.vertical, 4)
            .background(ApexStyle.subtleSurface.opacity(0.6), in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
            .overlay(
                RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                    .stroke(ApexStyle.border.opacity(0.5), lineWidth: 0.75)
            )
            .opacity(syncManager.isSyncEnabled ? 1.0 : 0.65)

            // Current summary / error card
            VStack(alignment: .leading, spacing: 4) {
                if !syncManager.isSyncEnabled {
                    Text("云端同步总开关已关闭，所有自动与定时同步已暂停。")
                        .font(.system(size: 11))
                        .foregroundStyle(ApexStyle.secondary)
                } else if !syncManager.hasAnyEnabledSource {
                    Text("请在上方开启至少一个同步源开关。")
                        .font(.system(size: 11))
                        .foregroundStyle(ApexStyle.warning)
                } else {
                    if let summary = syncManager.lastSyncSummary {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(ApexStyle.success)
                            Text(summary)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(ApexStyle.primary)
                        }
                    }

                    if let errorDetail = activeErrorMessage {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: syncManager.hasConflict ? "exclamationmark.triangle.fill" : "xmark.octagon.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(syncManager.hasConflict ? ApexStyle.warning : ApexStyle.error)
                                .padding(.top, 1)
                            Text(errorDetail)
                                .font(.system(size: 11))
                                .foregroundStyle(syncManager.hasConflict ? ApexStyle.warning : ApexStyle.error)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else if syncManager.lastSyncSummary == nil {
                        Text("尚未执行过同步，点击下方按钮立即同步配置。")
                            .font(.system(size: 11))
                            .foregroundStyle(ApexStyle.secondary)
                    }
                }
            }
            .padding(ApexStyle.s2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
            .overlay(
                RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                    .stroke(ApexStyle.border.opacity(0.6), lineWidth: 0.75)
            )

            // Recent activity log
            if !syncManager.recentActivityLog.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("近期同步记录")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(ApexStyle.secondary)

                    ForEach(syncManager.recentActivityLog.prefix(5)) { entry in
                        HStack(alignment: .top, spacing: 6) {
                            Circle()
                                .fill(entry.isSuccess ? ApexStyle.success : ApexStyle.error)
                                .frame(width: 6, height: 6)
                                .padding(.top, 4)

                            VStack(alignment: .leading, spacing: 1) {
                                HStack {
                                    Text(entry.summary)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(ApexStyle.primary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(Self.timeFormatter.string(from: entry.timestamp))
                                        .font(.system(size: 10, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(ApexStyle.secondary)
                                }
                                if let detail = entry.detail, !detail.isEmpty, !entry.isSuccess {
                                    Text(detail)
                                        .font(.system(size: 10))
                                        .foregroundStyle(ApexStyle.error)
                                        .lineLimit(2)
                                }
                            }
                        }
                    }
                }
            }

            Divider()

            // Footer Actions
            HStack(spacing: ApexStyle.s2) {
                ApexActionButton(
                    "立即同步",
                    icon: "arrow.triangle.2.circlepath",
                    tint: ApexStyle.accent,
                    size: .small,
                    isProminent: true,
                    isLoading: isManualSyncing || isCurrentlySyncing
                ) {
                    triggerSyncNow()
                }
                .disabled(isManualSyncing || isCurrentlySyncing || !syncManager.isSyncEnabled || !syncManager.hasAnyEnabledSource)

                Spacer()

                ApexActionButton(
                    "打开同步设置",
                    icon: "gearshape",
                    tint: ApexStyle.secondary,
                    size: .small
                ) {
                    isPopoverPresented = false
                    if let onOpenSyncSettings {
                        onOpenSyncSettings()
                    } else {
                        NotificationCenter.default.post(name: .aetherTermOpenCloudSyncSettings, object: nil)
                    }
                }
            }
        }
        .padding(ApexStyle.s3)
        .frame(width: 320)
    }

    private var isCurrentlySyncing: Bool {
        if case .syncing = syncManager.syncStatus { return true }
        return false
    }

    private var popoverSubtitle: String {
        if let date = syncManager.lastSyncDate {
            return "上次同步：\(Self.fullFormatter.string(from: date))"
        }
        return "尚未同步"
    }

    private var activeErrorMessage: String? {
        switch syncManager.syncStatus {
        case .error(let msg): return msg
        case .unavailable(let reason): return reason
        default: return nil
        }
    }

    private func triggerSyncNow() {
        isManualSyncing = true
        Task {
            _ = try? await syncManager.syncNow()
            await MainActor.run {
                isManualSyncing = false
            }
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let fullFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()
}
