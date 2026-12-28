import SwiftUI
import AppKit
import ApexCore

/// Selectable target tab chip descriptor used by `BroadcastBar`.
public struct BroadcastTargetItem: Identifiable, Equatable, Sendable {
    public let tabID: UUID
    public let title: String
    public let environmentTier: EnvironmentTier?
    public var isSelected: Bool

    public var id: UUID { tabID }

    public init(
        tabID: UUID,
        title: String,
        environmentTier: EnvironmentTier? = nil,
        isSelected: Bool = false
    ) {
        self.tabID = tabID
        self.title = title
        self.environmentTier = environmentTier
        self.isSelected = isSelected
    }
}

/// SecureCRT-style multi-session broadcast input bar with per-tab targeting and Chinese localization
public struct BroadcastBar: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @Binding public var isBroadcastActive: Bool
    public let targetCount: Int
    public let remoteTargetCount: Int
    public let targetTabs: [BroadcastTargetItem]
    public let onToggleTargetTab: ((UUID) -> Void)?
    public let onSelectAllTargets: (() -> Void)?
    public let onDeselectAllTargets: (() -> Void)?
    public let onDismiss: (() -> Void)?
    public let onBroadcastSubmit: (String) -> Void
    
    @State private var broadcastText = ""
    @State private var isConfirmingEnable = false
    @State private var isConfirmingSelectAllProd = false
    @State private var pendingProdTargetToEnable: BroadcastTargetItem? = nil
    
    public init(
        isBroadcastActive: Binding<Bool>,
        targetCount: Int,
        remoteTargetCount: Int? = nil,
        targetTabs: [BroadcastTargetItem] = [],
        onToggleTargetTab: ((UUID) -> Void)? = nil,
        onSelectAllTargets: (() -> Void)? = nil,
        onDeselectAllTargets: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil,
        onBroadcastSubmit: @escaping (String) -> Void
    ) {
        self._isBroadcastActive = isBroadcastActive
        self.targetCount = targetCount
        self.remoteTargetCount = remoteTargetCount ?? targetCount
        self.targetTabs = targetTabs
        self.onToggleTargetTab = onToggleTargetTab
        self.onSelectAllTargets = onSelectAllTargets
        self.onDeselectAllTargets = onDeselectAllTargets
        self.onDismiss = onDismiss
        self.onBroadcastSubmit = onBroadcastSubmit
    }

    public static func hasProdTarget(in items: [BroadcastTargetItem]) -> Bool {
        items.contains { $0.isSelected && $0.environmentTier == .prod }
    }

    public static func requiresEnableConfirmation(remoteTargetCount: Int, hasProdTarget: Bool = false) -> Bool {
        remoteTargetCount >= 2 || hasProdTarget
    }

    public static func selectedTargetIDs(from items: [BroadcastTargetItem]) -> Set<UUID> {
        Set(items.filter(\.isSelected).map(\.tabID))
    }

    public static func togglingTarget(_ tabID: UUID, in items: [BroadcastTargetItem]) -> [BroadcastTargetItem] {
        items.map { item in
            guard item.tabID == tabID else { return item }
            var updated = item
            updated.isSelected.toggle()
            return updated
        }
    }

    public static func effectiveTargetCount(targetCount: Int, targetTabs: [BroadcastTargetItem]) -> Int {
        targetTabs.isEmpty ? targetCount : targetTabs.filter(\.isSelected).count
    }

    private var resolvedTargetCount: Int {
        Self.effectiveTargetCount(targetCount: targetCount, targetTabs: targetTabs)
    }

    private var selectedProdTargets: [BroadcastTargetItem] {
        targetTabs.filter { $0.isSelected && $0.environmentTier == .prod }
    }

    private var hasSelectedProdTarget: Bool {
        !selectedProdTargets.isEmpty
    }

    private var activeToggleForeground: Color {
        guard let rgb = NSColor(ApexStyle.error).usingColorSpace(.sRGB) else { return .white }
        func channel(_ c: CGFloat) -> Double {
            let v = Double(c)
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * channel(rgb.redComponent) + 0.7152 * channel(rgb.greenComponent) + 0.0722 * channel(rgb.blueComponent)
        let contrastWithWhite = 1.05 / (luminance + 0.05)
        return contrastWithWhite >= 4.5 ? .white : Color.black.opacity(0.85)
    }

    private var toggleBinding: Binding<Bool> {
        Binding(
            get: { isBroadcastActive },
            set: { nextValue in
                if nextValue && !isBroadcastActive && Self.requiresEnableConfirmation(remoteTargetCount: remoteTargetCount, hasProdTarget: hasSelectedProdTarget) {
                    isConfirmingEnable = true
                } else {
                    isBroadcastActive = nextValue
                }
            }
        )
    }
    
    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Toggle(isOn: toggleBinding) {
                    HStack(spacing: 4) {
                        Image(systemName: isBroadcastActive ? "exclamationmark.triangle.fill" : "antenna.radiowaves.left.and.right")
                            .foregroundStyle(isBroadcastActive ? activeToggleForeground : ApexStyle.secondary)
                        Text(String(format: isBroadcastActive ? L10n.broadcastActiveFormat : L10n.broadcastEnableFormat, resolvedTargetCount))
                            .font(.system(size: 11, weight: .semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                            .foregroundStyle(isBroadcastActive ? activeToggleForeground : ApexStyle.primary)
                    }
                }
                .toggleStyle(.button)
                .buttonStyle(.plain)
                .padding(.horizontal, ApexStyle.s2)
                .frame(height: 24)
                .background(isBroadcastActive ? ApexStyle.error : ApexStyle.surface,
                            in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
                .fixedSize()
                .disabled(resolvedTargetCount == 0 && !isBroadcastActive)
                .help(isBroadcastActive ? "关闭多终端命令广播模式" : "开启后将输入实时广播到 \(resolvedTargetCount) 个已选会话")
                .accessibilityLabel(isBroadcastActive ? "关闭多终端命令广播模式，当前目标 \(resolvedTargetCount) 个会话" : "开启多终端命令广播模式，将广播至 \(resolvedTargetCount) 个会话")
                .accessibilityHint("开启后键盘输入与快捷命令将同步发送到所有选中的已连接目标会话")
                
                if isBroadcastActive {
                    TextField(L10n.broadcastPlaceholder, text: $broadcastText, onCommit: {
                        submitBroadcastIfValid()
                    })
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(minWidth: 100)
                    .accessibilityLabel("广播命令输入框，发送到 \(resolvedTargetCount) 个已选会话")
                    
                    ApexActionButton(
                        L10n.broadcastSend,
                        icon: "paperplane.fill",
                        tint: ApexStyle.error,
                        size: .small,
                        isProminent: true
                    ) {
                        submitBroadcastIfValid()
                    }
                    .fixedSize()
                    .disabled(broadcastText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || resolvedTargetCount == 0)
                    .help("将当前命令发送至所有已选中的终端会话")
                    .accessibilityLabel("发送广播命令")
                } else {
                    Text(resolvedTargetCount == 0 ? L10n.broadcastSelectTargetsHint : L10n.broadcastReadyToEnableHint)
                        .font(.system(size: 11))
                        .foregroundStyle(ApexStyle.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if let onDismiss {
                    ApexIconButton(icon: "xmark", label: "关闭广播栏", size: 20, iconSize: 9, action: onDismiss)
                }
            }

            if !targetTabs.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: ApexStyle.sCompact) {
                        Text("目标标签:")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(ApexStyle.secondary)

                        ForEach(targetTabs) { item in
                            targetChip(item)
                        }

                        if targetTabs.count > 1 {
                            if let onSelectAllTargets {
                                Button("全选") {
                                    if isBroadcastActive && targetTabs.contains(where: { !$0.isSelected && $0.environmentTier == .prod }) {
                                        isConfirmingSelectAllProd = true
                                    } else {
                                        onSelectAllTargets()
                                    }
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(ApexStyle.accent)
                            }
                            if let onDeselectAllTargets {
                                Button("全不选") { onDeselectAllTargets() }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(ApexStyle.secondary)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isBroadcastActive ? ApexStyle.error.opacity(0.12) : ApexStyle.subtleSurface.opacity(0.6))
        .overlay(alignment: .bottom) { Divider() }
        .confirmationDialog(
            hasSelectedProdTarget ? "⚠️ 警告：广播目标包含 [PROD] 生产环境主机" : "开启多终端命令广播模式？",
            isPresented: $isConfirmingEnable
        ) {
            Button(
                hasSelectedProdTarget
                    ? "我已确认风险，开启广播（含 \(selectedProdTargets.count) 个 PROD 目标）"
                    : "确认开启广播（影响 \(remoteTargetCount) 台远程主机）",
                role: .destructive
            ) {
                isBroadcastActive = true
            }
            Button("取消", role: .cancel) {}
        } message: {
            if hasSelectedProdTarget {
                let prodList = selectedProdTargets.map(\.title).joined(separator: "、")
                Text("当前已选广播目标包含生产环境 [PROD] 标签页（\(prodList)），共 \(resolvedTargetCount) 个目标会话。所有按键输入与快捷命令将同步下发至生产主机，请务必谨慎确认。")
            } else {
                Text("开启后，您在终端中的按键输入以及通过快捷命令/命令面板执行的操作，将同时发送到全部 \(resolvedTargetCount) 个已选终端（含 \(remoteTargetCount) 台远程主机）。请确认操作安全。")
            }
        }
        .confirmationDialog(
            "将 [PROD] 生产环境主机加入当前广播？",
            isPresented: Binding(
                get: { pendingProdTargetToEnable != nil },
                set: { if !$0 { pendingProdTargetToEnable = nil } }
            ),
            presenting: pendingProdTargetToEnable
        ) { item in
            Button("确认加入广播目标 [PROD]", role: .destructive) {
                pendingProdTargetToEnable = nil
                onToggleTargetTab?(item.tabID)
            }
            Button("取消", role: .cancel) {
                pendingProdTargetToEnable = nil
            }
        } message: { item in
            Text("「\(item.title)」标记为生产环境 [PROD]。当前多终端广播模式处于激活状态，加入后广播命令将立即同步发送至该生产主机。")
        }
        .confirmationDialog(
            "将所有标签页（含 [PROD] 生产主机）加入当前广播？",
            isPresented: $isConfirmingSelectAllProd
        ) {
            Button("确认全选并加入广播目标", role: .destructive) {
                onSelectAllTargets?()
            }
            Button("取消", role: .cancel) {}
        } message: {
            let prodNames = targetTabs.filter { !$0.isSelected && $0.environmentTier == .prod }.map(\.title).joined(separator: "、")
            Text("未选中的标签页包含生产环境 [PROD] 主机（\(prodNames)）。当前广播模式已激活，全选后命令将立即同步发送至这些生产主机。")
        }
    }

    public static func canSubmitBroadcast(text: String, targetCount: Int) -> Bool {
        targetCount > 0 && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submitBroadcastIfValid() {
        guard Self.canSubmitBroadcast(text: broadcastText, targetCount: resolvedTargetCount) else { return }
        onBroadcastSubmit(broadcastText + "\n")
        broadcastText = ""
    }

    @ViewBuilder
    private func targetChip(_ item: BroadcastTargetItem) -> some View {
        let tierColor: Color = item.environmentTier.flatMap { Color(hex: $0.colorHex) } ?? ApexStyle.accent
        let chipTint: Color = item.isSelected ? (item.environmentTier == .prod ? ApexStyle.error : ApexStyle.accent) : ApexStyle.secondary

        Button {
            if isBroadcastActive && !item.isSelected && item.environmentTier == .prod {
                pendingProdTargetToEnable = item
            } else {
                onToggleTargetTab?(item.tabID)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: item.isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(item.isSelected ? chipTint : ApexStyle.secondary)

                if let tier = item.environmentTier {
                    Text(tier.badgeText)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(tierColor)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(tierColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
                        .fixedSize()
                }

                Text(item.title)
                    .font(.system(size: 11, weight: item.isSelected ? .semibold : .regular))
                    .foregroundStyle(item.isSelected ? ApexStyle.primary : ApexStyle.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(item.isSelected ? chipTint.opacity(0.14) : ApexStyle.surface.opacity(0.65))
            )
            .overlay(
                Capsule()
                    .stroke(item.isSelected ? chipTint.opacity(0.45) : ApexStyle.border.opacity(0.6), lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(item.title)\(item.environmentTier.map { " [\($0.badgeText)]" } ?? "")，\(item.isSelected ? "已选为广播目标" : "未选中")")
    }
}
