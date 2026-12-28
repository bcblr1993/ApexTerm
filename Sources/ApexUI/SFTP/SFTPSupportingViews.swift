import SwiftUI
import ApexCore
import ApexSSH

// MARK: - Unified 24pt Toolbar Chip & Transfer Trigger
struct SFTPToolbarChip<Icon: View>: View {
    let title: String?
    let compact: Bool
    let isHighlighted: Bool
    let tint: Color
    let action: () -> Void
    @ViewBuilder let icon: () -> Icon

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    init(
        title: String?,
        compact: Bool = false,
        isHighlighted: Bool = false,
        tint: Color = ApexStyle.accent,
        action: @escaping () -> Void,
        @ViewBuilder icon: @escaping () -> Icon
    ) {
        self.title = title
        self.compact = compact
        self.isHighlighted = isHighlighted
        self.tint = tint
        self.action = action
        self.icon = icon
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                icon()
                if !compact, let title {
                    Text(title)
                        .font(.system(size: 11, weight: isHighlighted ? .semibold : .medium))
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
            .foregroundStyle(isHighlighted ? tint : ApexStyle.primary)
            .padding(.horizontal, compact ? 6 : 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                    .fill(
                        isHighlighted
                            ? tint.opacity(isHovered && isEnabled ? 0.20 : 0.14)
                            : (isHovered && isEnabled ? ApexStyle.primary.opacity(0.06) : ApexStyle.subtleSurface)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                    .stroke(
                        isHighlighted
                            ? tint.opacity(isHovered && isEnabled ? 0.55 : 0.40)
                            : ApexStyle.border.opacity(isHovered && isEnabled ? 0.95 : 0.70),
                        lineWidth: 0.75
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
            .opacity(isEnabled ? 1.0 : 0.45)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(ApexStyle.hoverTransition) {
                isHovered = hovering
            }
        }
    }
}

struct SFTPExternalEditPopover: View {
    @ObservedObject var manager: ExternalEditSessionManager
    let sessions: [ExternalEditSessionManager.ActiveEditSession]
    let onError: (String) -> Void
    let onClose: () -> Void

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "square.and.pencil")
                    .apexHeaderIcon(compact: true)
                Text("外部编辑实时同步 (\(sessions.count))")
                    .font(.system(size: 12.5, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                Spacer(minLength: 8)
                Toggle("自动上传", isOn: $manager.autoUploadOnSave)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.system(size: 11))
                    .help("开启后，外部编辑器保存文件且内容变化时将自动回传至服务器")
            }
            .padding(.horizontal, ApexStyle.s4)
            .padding(.vertical, 10)
            .background(ApexStyle.subtleSurface)

            Divider()

            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(Array(sessions.enumerated()), id: \.element.id) { index, editSession in
                        if index > 0 {
                            Divider()
                        }
                        sessionRow(editSession)
                    }
                }
            }
            .frame(maxHeight: 240)
            .overlay {
                if sessions.isEmpty {
                    VStack(spacing: ApexStyle.s2) {
                        Image(systemName: "square.and.pencil").apexHeaderIcon()
                        Text("暂无外部编辑任务").font(ApexStyle.headlineFont)
                        Text("用外部编辑器打开远端文件后，可在这里查看同步状态。")
                            .font(ApexStyle.captionFont)
                            .foregroundStyle(ApexStyle.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(ApexStyle.s4)
                }
            }

            Divider()

            HStack(spacing: 8) {
                Text("SHA-256 校验 · 保存后自动同步")
                    .font(.caption2)
                    .foregroundStyle(ApexStyle.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if sessions.count > 1 {
                    ApexActionButton("全部停止", tint: ApexStyle.error, size: .small) {
                        for item in sessions {
                            manager.stopSession(id: item.id)
                        }
                        onClose()
                    }
                }
                ApexActionButton("关闭", tint: ApexStyle.secondary, size: .small) {
                    onClose()
                }
            }
            .padding(.horizontal, ApexStyle.s4)
            .padding(.vertical, 8)
            .background(ApexStyle.subtleSurface)
        }
        .frame(width: 360)
        .background(ApexStyle.surface)
    }

    @ViewBuilder
    private func sessionRow(_ editSession: ExternalEditSessionManager.ActiveEditSession) -> some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(editSession.fileName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(ApexStyle.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text("\(editSession.editorName) · \(editSession.remotePath)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(ApexStyle.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(editSession.remotePath)

                statusLabel(for: editSession)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
                if editSession.status.isConflict {
                    ApexActionButton("拉取远端", tint: ApexStyle.accent, size: .small) {
                        Task {
                            await manager.resolveConflictReloadRemote(id: editSession.id)
                        }
                    }
                    ApexActionButton("强制覆盖", tint: ApexStyle.warning, size: .small) {
                        Task {
                            await manager.resolveConflictForceOverwrite(id: editSession.id)
                        }
                    }
                } else {
                    ApexIconButton(
                        icon: "arrow.up.circle",
                        label: "立即上传同步",
                        size: 24,
                        iconSize: 12,
                        tint: editSession.status.isError ? ApexStyle.error : ApexStyle.accent
                    ) {
                        Task {
                            await manager.triggerManualUpload(id: editSession.id)
                        }
                    }
                    .disabled(editSession.status.isBusy)
                }

                ApexIconButton(
                    icon: "arrow.up.forward.app",
                    label: "在外部编辑器中打开",
                    size: 24,
                    iconSize: 11
                ) {
                    Task {
                        do {
                            try await manager.reopenInEditor(id: editSession.id)
                        } catch {
                            await MainActor.run {
                                onError("无法在外部编辑器中打开「\(editSession.fileName)」：\(error.localizedDescription)")
                            }
                        }
                    }
                }

                ApexIconButton(
                    icon: "stop.circle",
                    label: "停止监听并清理临时文件",
                    size: 24,
                    iconSize: 12,
                    tint: ApexStyle.secondary
                ) {
                    manager.stopSession(id: editSession.id)
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func statusLabel(for editSession: ExternalEditSessionManager.ActiveEditSession) -> some View {
        switch editSession.status {
        case .downloading:
            Text("正在下载到本地临时区…")
                .font(.caption2)
                .foregroundStyle(ApexStyle.accent)
        case .watching:
            Text(manager.autoUploadOnSave ? "监听修改中" : "已暂停自动上传（可手动同步）")
                .font(.caption2)
                .foregroundStyle(manager.autoUploadOnSave ? ApexStyle.secondary : ApexStyle.warning)
        case .uploading:
            Text("正在同步上传…")
                .font(.caption2)
                .foregroundStyle(ApexStyle.accent)
        case .synced:
            let timeText = editSession.lastSyncedAt.map { " · \(Self.timeFormatter.string(from: $0))" } ?? ""
            Text("已同步\(timeText)")
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(ApexStyle.success)
        case .conflict:
            Text("远端文件已变更（已暂停自动上传，请选择覆盖或拉取）")
                .font(.caption2)
                .foregroundStyle(ApexStyle.warning)
                .lineLimit(2)
        case .error(let message):
            Text("同步失败：\(message)")
                .font(.caption2)
                .foregroundStyle(ApexStyle.error)
                .lineLimit(2)
                .help(message)
        }
    }
}

struct TransferToolbarButton: View {
    @ObservedObject private var transferManager = TransferManager.shared
    @Binding var isExpanded: Bool
    var compact = false

    private var title: String {
        if transferManager.activeCount > 0 { return "传输中 (\(transferManager.activeCount))" }
        if !transferManager.tasks.isEmpty { return "传输记录 (\(transferManager.tasks.count))" }
        return "传输记录"
    }

    var body: some View {
        let isHighlighted = isExpanded || transferManager.activeCount > 0
        SFTPToolbarChip(
            title: title,
            compact: compact,
            isHighlighted: isHighlighted
        ) {
            withAnimation(ApexStyle.springSnappy) {
                isExpanded.toggle()
            }
        } icon: {
            TransferActivitySymbol(
                isActive: transferManager.activeCount > 0,
                inactiveSystemName: "arrow.up.arrow.down.circle"
            )
        }
        .accessibilityLabel(title)
        .accessibilityAddTraits(isExpanded ? .isSelected : [])
        .help(isExpanded ? "收起传输记录面板" : "展开传输记录面板")
    }
}
