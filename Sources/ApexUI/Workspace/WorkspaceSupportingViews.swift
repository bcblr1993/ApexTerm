import SwiftUI
import AppKit
import ApexCore
import ApexSSH

struct WorkspaceSplitToolbarMenu: View {
    @ObservedObject var tab: TerminalTabItem

    var body: some View {
        Menu {
            Button("左右双栏 (1×2)", systemImage: "rectangle.split.2x1") {
                tab.applyLayoutPreset(.twoColumns)
            }
            Button("上下双栏 (2×1)", systemImage: "rectangle.split.1x2") {
                tab.applyLayoutPreset(.twoRows)
            }
            Button("主次三栏 (1+2)", systemImage: "rectangle.split.1x2.fill") {
                tab.applyLayoutPreset(.mainPlusTwo)
            }
            Button("四宫格 (2×2)", systemImage: "rectangle.split.2x2") {
                tab.applyLayoutPreset(.grid2x2)
            }
            if tab.panes.count > 1 {
                Divider()
                Button(tab.isPaneMaximized ? "恢复分屏布局 (⌘⇧↵)" : "放大当前窗格 (⌘⇧↵)", systemImage: "arrow.up.left.and.arrow.down.right") {
                    tab.toggleMaximizeActivePane()
                }
                Button("还原为单窗格 (1×1)", systemImage: "rectangle") {
                    tab.applyLayoutPreset(.single)
                }
            }
        } label: {
            Label("分屏", systemImage: tab.layoutPreset.iconName)
        }
        .menuIndicator(.hidden)
        .help("分屏布局预设 (⌘D / ⌘⇧D · 1×2 / 2×1 / 1+2 / 2×2)")
    }
}

struct WorkspaceCloseSessionMenuItems: View {
    let canCloseLeft: Bool
    let canCloseRight: Bool
    let canCloseOthers: Bool
    let onCloseCurrent: () -> Void
    let onCloseLeft: () -> Void
    let onCloseRight: () -> Void
    let onCloseOthers: () -> Void
    let onCloseAll: () -> Void

    var body: some View {
        Button {
            onCloseCurrent()
        } label: {
            Label("\(L10n.menuCloseCurrentSession) (⌘W)", systemImage: "xmark")
        }

        Button {
            onCloseLeft()
        } label: {
            Label(L10n.menuCloseLeftSessions, systemImage: "arrow.left.to.line")
        }
        .disabled(!canCloseLeft)

        Button {
            onCloseRight()
        } label: {
            Label(L10n.menuCloseRightSessions, systemImage: "arrow.right.to.line")
        }
        .disabled(!canCloseRight)

        Button {
            onCloseOthers()
        } label: {
            Label(L10n.menuCloseOtherSessions, systemImage: "xmark.circle")
        }
        .disabled(!canCloseOthers)

        Divider()

        Button(role: .destructive) {
            onCloseAll()
        } label: {
            Label(L10n.menuCloseAllSessions, systemImage: "xmark.circle.fill")
        }
    }
}

struct WorkspaceCloseSessionToolbarMenu: View {
    let canCloseLeft: Bool
    let canCloseRight: Bool
    let canCloseOthers: Bool
    let onCloseCurrent: () -> Void
    let onCloseLeft: () -> Void
    let onCloseRight: () -> Void
    let onCloseOthers: () -> Void
    let onCloseAll: () -> Void

    var body: some View {
        Menu {
            WorkspaceCloseSessionMenuItems(
                canCloseLeft: canCloseLeft,
                canCloseRight: canCloseRight,
                canCloseOthers: canCloseOthers,
                onCloseCurrent: onCloseCurrent,
                onCloseLeft: onCloseLeft,
                onCloseRight: onCloseRight,
                onCloseOthers: onCloseOthers,
                onCloseAll: onCloseAll
            )
        } label: {
            Label(L10n.menuCloseSessionsSubmenu, systemImage: "xmark.square")
        }
        .menuIndicator(.hidden)
        .help("关闭当前 / 左侧 / 右侧 / 其他 / 所有打开会话")
    }
}

struct WorkspaceMetricsToolbarHost: View {
    @ObservedObject var tab: TerminalTabItem
    let presentation: MetricsDetailPresentation

    var body: some View {
        if let primaryPane = tab.panes.first {
            WorkspaceMetricsView(
                pane: primaryPane,
                historyStore: tab.metricsHistory,
                monitoringEnabled: tab.session.agentlessMonitorEnabled,
                serverHost: tab.session.isLocal ? nil : tab.session.host,
                serverPort: tab.session.port,
                presentation: presentation
            )
        }
    }
}

struct WorkspaceSyncStatusToolbarHost: View {
    var body: some View {
        SyncStatusTitlebarPill()
    }
}

struct WorkspaceMetricsDetailHost: View {
    let presentation: MetricsDetailPresentation
    @ObservedObject var tab: TerminalTabItem
    let containerSize: CGSize

    var body: some View {
        if let primaryPane = tab.panes.first {
            MetricsDetailOverlay(
                presentation: presentation,
                tab: tab,
                pane: primaryPane,
                historyStore: tab.metricsHistory,
                monitoringEnabled: tab.session.agentlessMonitorEnabled,
                containerSize: containerSize
            )
        }
    }
}

struct WorkspaceMetricsView: View {
    @ObservedObject var pane: TerminalPaneItem
    let historyStore: ObservableMetricsHistory
    let monitoringEnabled: Bool
    let serverHost: String?
    let serverPort: Int
    @ObservedObject var presentation: MetricsDetailPresentation

    var body: some View {
        MetricCapsuleView(
            historyStore: historyStore,
            compact: true,
            monitoringEnabled: monitoringEnabled,
            connectionActive: pane.connectionState == .connected,
            connectionConnecting: isConnecting,
            isDetailPresented: $presentation.isPresented,
            isPinned: presentation.isPinned,
            serverHost: serverHost,
            serverPort: serverPort,
            onToggleDetail: {
                presentation.toggleFromToolbar()
            }
        )
    }

    private var isConnecting: Bool {
        if case .connecting = pane.connectionState { return true }
        return false
    }
}

@MainActor
public final class MetricsDetailPresentation: ObservableObject {
    private let defaults: UserDefaults
    private let storageKey: String

    @Published public var isPresented: Bool = false
    @Published public var isPinned: Bool {
        didSet {
            defaults.set(isPinned, forKey: storageKey)
        }
    }

    public init(defaults: UserDefaults = .standard, storageKey: String = "workspace.metricsPanelPinned") {
        self.defaults = defaults
        self.storageKey = storageKey
        self.isPinned = defaults.bool(forKey: storageKey)
    }

    public var showsFloatingOverlay: Bool {
        isPresented && !isPinned
    }

    public var showsDockedPanel: Bool {
        isPinned
    }

    public func toggleFromToolbar() {
        if isPinned {
            isPinned = false
            isPresented = false
        } else {
            isPresented.toggle()
        }
    }

    public func togglePin() {
        if isPinned {
            isPinned = false
            isPresented = true
        } else {
            isPinned = true
            isPresented = false
        }
    }

    public func dismissFloating() {
        isPresented = false
    }

    public func closeDocked() {
        isPinned = false
        isPresented = false
    }

    public func handleTabChanged() {
        if !isPinned {
            isPresented = false
        }
    }
}

public struct WorkspaceMainAreaWithMetricsDock: View {
    nonisolated public static let minDockedMetricsWidth: CGFloat = 310
    nonisolated public static let defaultDockedMetricsWidth: CGFloat = 372
    nonisolated public static let maxDockedMetricsWidth: CGFloat = 480
    nonisolated public static let minTerminalWidthAlongsideDockedMetrics: CGFloat = 240

    @ObservedObject var store: SessionStore
    @ObservedObject var tab: TerminalTabItem
    let activeTabs: [TerminalTabItem]
    let isBroadcastActive: Bool
    var selectedBroadcastTabIDs: Set<UUID>? = nil
    var onRequestClosePane: ((UUID) -> Void)? = nil
    @Binding var isSFTPVisible: Bool
    @Binding var splitRatio: CGFloat
    @Binding var splitDragStartRatio: CGFloat?
    @ObservedObject var metricsPresentation: MetricsDetailPresentation
    @Binding var metricsDockWidth: CGFloat
    @Binding var metricsDockDragStartWidth: CGFloat?
    let transferPresentation: TransferDrawerPresentation
    var isTabActive: Bool = true
    @State private var stagedMetricsDockWidth: CGFloat?

    nonisolated public static func clampedDockedWidth(preferred: CGFloat, availableTotalWidth: CGFloat) -> CGFloat {
        let dividerWidth: CGFloat = 8
        let maxAllowed = max(0, availableTotalWidth - minTerminalWidthAlongsideDockedMetrics - dividerWidth)
        if maxAllowed < 240 {
            return max(0, min(preferred, floor((availableTotalWidth - dividerWidth) * 0.48)))
        }
        let upper = min(maxDockedMetricsWidth, maxAllowed)
        let lower = min(minDockedMetricsWidth, upper)
        return min(max(preferred, lower), upper)
    }

    public var body: some View {
        GeometryReader { geo in
            let preferredDockWidth = stagedMetricsDockWidth ?? metricsDockWidth
            let effectiveDockedWidth = metricsPresentation.showsDockedPanel
                ? Self.clampedDockedWidth(preferred: preferredDockWidth, availableTotalWidth: geo.size.width)
                : 0
            HStack(spacing: 0) {
                WorkspaceActiveTabSplitView(
                    store: store,
                    tab: tab,
                    activeTabs: activeTabs,
                    isBroadcastActive: isBroadcastActive,
                    selectedBroadcastTabIDs: selectedBroadcastTabIDs,
                    onRequestClosePane: onRequestClosePane,
                    isSFTPVisible: $isSFTPVisible,
                    splitRatio: $splitRatio,
                    splitDragStartRatio: $splitDragStartRatio,
                    transferPresentation: transferPresentation,
                    isTabActive: isTabActive
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if metricsPresentation.showsDockedPanel && effectiveDockedWidth > 0 {
                    ApexSplitDividerHandle(isVertical: true)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("右侧监控面板宽度")
                        .accessibilityValue("\(Int(effectiveDockedWidth))pt")
                        .accessibilityAdjustableAction { direction in
                            switch direction {
                            case .increment:
                                metricsDockWidth = Self.clampedDockedWidth(
                                    preferred: effectiveDockedWidth + 20,
                                    availableTotalWidth: geo.size.width
                                )
                            case .decrement:
                                metricsDockWidth = Self.clampedDockedWidth(
                                    preferred: effectiveDockedWidth - 20,
                                    availableTotalWidth: geo.size.width
                                )
                            @unknown default:
                                break
                            }
                        }
                        .gesture(
                            DragGesture()
                                .onChanged { value in
                                    let start = metricsDockDragStartWidth ?? effectiveDockedWidth
                                    if metricsDockDragStartWidth == nil {
                                        metricsDockDragStartWidth = start
                                    }
                                    let proposed = start - value.translation.width
                                    stagedMetricsDockWidth = Self.clampedDockedWidth(
                                        preferred: proposed,
                                        availableTotalWidth: geo.size.width
                                    )
                                }
                                .onEnded { _ in
                                    if let finalWidth = stagedMetricsDockWidth {
                                        metricsDockWidth = finalWidth
                                    }
                                    stagedMetricsDockWidth = nil
                                    metricsDockDragStartWidth = nil
                                }
                        )

                    WorkspaceDockedMetricsPanel(
                        presentation: metricsPresentation,
                        tab: tab
                    )
                    .frame(width: effectiveDockedWidth)
                    .frame(maxHeight: .infinity)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
        }
    }
}

private struct WorkspaceDockedMetricsPanel: View {
    @ObservedObject var presentation: MetricsDetailPresentation
    @ObservedObject var tab: TerminalTabItem

    var body: some View {
        if let primaryPane = tab.panes.first {
            DockedMetricsPanelContent(
                presentation: presentation,
                tab: tab,
                pane: primaryPane
            )
        }
    }
}

private struct DockedMetricsPanelContent: View {
    @ObservedObject var presentation: MetricsDetailPresentation
    @ObservedObject var tab: TerminalTabItem
    @ObservedObject var pane: TerminalPaneItem

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            MetricDetailView(
                historyStore: tab.metricsHistory,
                monitoringEnabled: tab.session.agentlessMonitorEnabled,
                connectionActive: pane.connectionState == .connected,
                connectionConnecting: isConnecting,
                isPinned: true,
                sessionLabel: tab.displayTitle,
                serverHost: tab.session.isLocal ? nil : tab.session.host,
                serverPort: tab.session.port,
                onTogglePin: {
                    withAnimation(ApexStyle.springSnappy) {
                        presentation.togglePin()
                    }
                },
                onDismiss: {
                    withAnimation(ApexStyle.springSnappy) {
                        presentation.closeDocked()
                    }
                }
            )
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ApexStyle.surface)
        .overlay(alignment: .leading) {
            Rectangle()
                .frame(width: 0.75)
                .foregroundColor(ApexStyle.border.opacity(0.6))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("metrics.dockedPanel")
    }

    private var isConnecting: Bool {
        if case .connecting = pane.connectionState { return true }
        return false
    }
}

/// Consumes a plain Escape key press in its own window while mounted.
struct EscapeKeyInterceptor: NSViewRepresentable {
    let onEscape: () -> Void

    func makeNSView(context: Context) -> InterceptorView {
        let view = InterceptorView()
        view.onEscape = onEscape
        return view
    }

    func updateNSView(_ nsView: InterceptorView, context: Context) {
        nsView.onEscape = onEscape
    }

    static func dismantleNSView(_ nsView: InterceptorView, coordinator: ()) {
        nsView.removeMonitor()
    }

    final class InterceptorView: NSView {
        var onEscape: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      event.keyCode == 53,
                      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
                    return event
                }
                self.onEscape?()
                return nil
            }
        }

        func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

struct SFTPTransferBoundView: View {
    @ObservedObject var presentation: TransferDrawerPresentation
    @Binding var currentPath: String
    @Binding var isLinkageEnabled: Bool
    let session: SSHSessionProtocol?
    let connectionState: SSHConnectionState
    let tabID: UUID?
    let paneID: UUID?
    let isTabActive: Bool

    var body: some View {
        SFTPView(
            currentPath: $currentPath,
            isLinkageEnabled: $isLinkageEnabled,
            session: session,
            connectionState: connectionState,
            tabID: tabID,
            paneID: paneID,
            isTabActive: isTabActive,
            isTransferDrawerExpanded: $presentation.isPresented
        )
    }
}

struct WorkspaceTransferOverlayHost: View {
    @ObservedObject var presentation: TransferDrawerPresentation
    let containerSize: CGSize

    var body: some View {
        if presentation.isPresented {
            let cardWidth = containerSize.width > 0
                ? min(560, max(320, containerSize.width - 24))
                : 540
            let cardHeight = containerSize.height > 0
                ? min(268, max(180, containerSize.height - 84))
                : 260
            TransferDrawer(isExpanded: $presentation.isPresented)
                .frame(width: cardWidth, height: cardHeight)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(ApexStyle.border.opacity(0.6), lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
                .padding(.trailing, 12)
                .padding(.bottom, 40)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("transfer.floatingCard")
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

struct StatusBarTransferIndicator: View {
    @ObservedObject private var transferManager = TransferManager.shared
    @ObservedObject var presentation: TransferDrawerPresentation
    let showsInlineProgress: Bool
    var isCompact: Bool = false

    var body: some View {
        if !transferManager.tasks.isEmpty {
            Divider().frame(height: 12)

            if showsInlineProgress,
               let summary = TransferProgressSummary.make(
                   from: transferManager.tasks,
                   formattedTotalSpeed: transferManager.formattedTotalSpeed
               ) {
                let directionTint = summary.primaryTask.direction == .upload ? ApexStyle.accent : ApexStyle.success
                let directionIcon = summary.primaryTask.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill"

                HStack(spacing: 6) {
                    Button {
                        withAnimation(ApexStyle.springSnappy) {
                            presentation.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: directionIcon)
                                .font(.system(size: 10.5))
                                .foregroundColor(directionTint)

                            Text(summary.primaryTask.fileName)
                                .font(.caption.monospaced())
                                .foregroundColor(ApexStyle.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 120, alignment: .leading)

                            if summary.otherActiveCount > 0 {
                                Text("+\(summary.otherActiveCount)")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .fixedSize()
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(ApexStyle.accent.opacity(0.14), in: Capsule())
                                    .foregroundColor(ApexStyle.accent)
                            }

                            ApexTransferProgressTrack(
                                fraction: summary.progressFraction,
                                tint: directionTint,
                                height: 5
                            )
                            .frame(width: 60)

                            Text(summary.percentText)
                                .font(.caption.monospaced())
                                .monospacedDigit()
                                .lineLimit(1)
                                .fixedSize()
                                .foregroundColor(directionTint)

                            if !summary.speedText.isEmpty {
                                Text(summary.speedText)
                                    .font(.caption.monospaced())
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .fixedSize()
                                    .foregroundColor(ApexStyle.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .help(presentation.isPresented ? "收起传输任务面板" : "点击展开传输任务面板")
                    .accessibilityIdentifier("statusBar.transferInlineProgress")

                    ApexIconButton(
                        icon: "xmark",
                        label: "取消传输 \(summary.primaryTask.fileName)",
                        size: 16,
                        iconSize: 8
                    ) {
                        transferManager.cancelTask(id: summary.primaryTask.id)
                    }
                }
            } else {
                Button {
                    withAnimation(ApexStyle.springSnappy) {
                        presentation.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: transferManager.activeCount > 0 ? "arrow.triangle.2.circlepath" : "arrow.up.arrow.down")
                            .font(.system(size: 10))
                            .foregroundColor((transferManager.activeCount > 0 || presentation.isPresented) ? ApexStyle.accent : ApexStyle.secondary)
                        if let summary = TransferProgressSummary.make(
                            from: transferManager.tasks,
                            formattedTotalSpeed: transferManager.formattedTotalSpeed
                        ) {
                            let compactText: String = {
                                if isCompact {
                                    return summary.percentText
                                }
                                let speedSuffix = summary.speedText.isEmpty ? "" : " · \(summary.speedText)"
                                return "传输中 \(summary.activeCount) 项 · \(summary.percentText)\(speedSuffix)"
                            }()
                            Text(compactText)
                                .font(.caption.monospaced())
                                .monospacedDigit()
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundColor(ApexStyle.accent)
                        } else {
                            Text(isCompact ? "\(transferManager.tasks.count) 项" : "传输记录 \(transferManager.tasks.count) 项")
                                .font(.caption.monospaced())
                                .monospacedDigit()
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundColor(presentation.isPresented ? ApexStyle.accent : ApexStyle.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
                .help(presentation.isPresented ? "收起传输任务面板" : "点击查看文件传输记录")
                .accessibilityIdentifier("statusBar.transferButton")
            }
        }
    }
}

struct StatusBarLinkageChip: View {
    @Binding var isLinked: Bool
    let compact: Bool
    @State private var isHovered = false

    var body: some View {
        Button {
            isLinked.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "link")
                    .font(.system(size: 10.5, weight: .medium))
                    .opacity(isLinked ? 1.0 : 0.45)
                if !compact {
                    Text(isLinked ? L10n.linkageOn : L10n.linkageOff)
                        .font(.system(size: 11, weight: isLinked ? .semibold : .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .foregroundStyle(isLinked ? ApexStyle.accent : ApexStyle.primary)
            .padding(.horizontal, compact ? 6 : 8)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                    .fill(
                        isLinked
                            ? ApexStyle.accent.opacity(isHovered ? 0.20 : 0.14)
                            : (isHovered ? ApexStyle.primary.opacity(0.06) : ApexStyle.subtleSurface)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                    .stroke(
                        isLinked
                            ? ApexStyle.accent.opacity(isHovered ? 0.55 : 0.40)
                            : ApexStyle.border.opacity(isHovered ? 0.95 : 0.70),
                        lineWidth: 0.75
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(ApexStyle.hoverTransition) {
                isHovered = hovering
            }
        }
        .accessibilityLabel(isLinked ? L10n.linkageOn : L10n.linkageOff)
        .accessibilityAddTraits(isLinked ? .isSelected : [])
        .help(isLinked ? L10n.linkageHelpOn : L10n.linkageHelpOff)
    }
}

/// Formatted summary and safe local URL / proxy command helpers for workspace SSH tunnel status.
public struct WorkspaceTunnelStatusSummary: Equatable, Sendable {
    public enum Severity: Equatable, Sendable {
        case none
        case idle
        case active
        case reconnecting
        case failed
    }

    public let totalCount: Int
    public let activeCount: Int
    public let startingCount: Int
    public let failedCount: Int
    public let reconnectingCount: Int
    public let severity: Severity
    public let badgeText: String

    public static func make(
        tunnels: [SSHTunnel],
        states: [UUID: SSHTunnelState],
        reconnectAttempts: [UUID: Int] = [:]
    ) -> WorkspaceTunnelStatusSummary {
        var active = 0
        var starting = 0
        var failed = 0
        var reconnecting = 0

        for tunnel in tunnels {
            let state = states[tunnel.id] ?? .stopped
            let attempts = reconnectAttempts[tunnel.id] ?? 0
            switch state {
            case .active:
                active += 1
            case .starting:
                starting += 1
                if attempts > 0 { reconnecting += 1 }
            case .failed:
                failed += 1
                if attempts > 0 { reconnecting += 1 }
            case .stopped:
                if attempts > 0 { reconnecting += 1 }
            }
        }

        let severity: Severity
        let badgeText: String
        if tunnels.isEmpty {
            severity = .none
            badgeText = "隧道"
        } else if failed > 0 {
            severity = .failed
            badgeText = active > 0 ? "隧道 \(active) 活跃 · \(failed) 异常" : "隧道 \(failed) 异常"
        } else if reconnecting > 0 || starting > 0 {
            severity = .reconnecting
            badgeText = active > 0 ? "隧道 \(active) 活跃 · 重连中" : "隧道连接中"
        } else if active > 0 {
            severity = .active
            badgeText = "隧道 \(active) 活跃"
        } else {
            severity = .idle
            badgeText = "隧道 \(tunnels.count)"
        }

        return WorkspaceTunnelStatusSummary(
            totalCount: tunnels.count,
            activeCount: active,
            startingCount: starting,
            failedCount: failed,
            reconnectingCount: reconnecting,
            severity: severity,
            badgeText: badgeText
        )
    }

    /// Builds a safe `http` or `https` local URL for `.local` (-L) tunnels only.
    public static func localHTTPURL(for tunnel: SSHTunnel, useHTTPS: Bool = false) -> URL? {
        guard tunnel.type == .local, tunnel.isValid else { return nil }
        let scheme = useHTTPS ? "https" : "http"
        let host = normalizedLocalHost(tunnel.bindHost)
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = tunnel.bindPort
        guard let url = components.url,
              let resolvedScheme = url.scheme?.lowercased(),
              resolvedScheme == "http" || resolvedScheme == "https" else {
            return nil
        }
        return url
    }

    /// Formats `export ALL_PROXY=socks5://...` for `.dynamic` (-D) SOCKS5 proxy tunnels only.
    public static func proxyExportCommand(for tunnel: SSHTunnel) -> String? {
        guard tunnel.type == .dynamic, tunnel.isValid else { return nil }
        let host = normalizedLocalHost(tunnel.bindHost)
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "export ALL_PROXY=socks5://\(formattedHost):\(tunnel.bindPort)"
    }

    private static func normalizedLocalHost(_ rawBindHost: String) -> String {
        let trimmed = rawBindHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "0.0.0.0" || trimmed == "::" || trimmed == "[::]" || trimmed == "*" {
            return "127.0.0.1"
        }
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count > 2 {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }
}

struct StatusBarTunnelCapsule: View {
    @ObservedObject private var tunnelManager = SSHTunnelManager.shared
    @ObservedObject var store: SessionStore
    let activeSessionID: UUID?
    let isCompact: Bool
    let onOpenFullManager: () -> Void

    @State private var isPopoverPresented: Bool = false
    @State private var isHovered: Bool = false

    private var summary: WorkspaceTunnelStatusSummary {
        WorkspaceTunnelStatusSummary.make(
            tunnels: tunnelManager.tunnels,
            states: tunnelManager.activeStates,
            reconnectAttempts: tunnelManager.reconnectAttempts
        )
    }

    private var tint: Color {
        switch summary.severity {
        case .failed: return ApexStyle.error
        case .reconnecting: return ApexStyle.warning
        case .active: return ApexStyle.success
        case .idle, .none: return ApexStyle.secondary
        }
    }

    private var iconName: String {
        switch summary.severity {
        case .failed: return "exclamationmark.triangle.fill"
        case .reconnecting: return "arrow.triangle.2.circlepath"
        case .active, .idle, .none: return "arrow.triangle.swap"
        }
    }

    var body: some View {
        Button {
            isPopoverPresented.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: iconName)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(tint)
                if isCompact {
                    if summary.activeCount > 0 || summary.failedCount > 0 {
                        Text(summary.failedCount > 0 ? "!\(summary.failedCount)" : "\(summary.activeCount)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundColor(tint)
                    }
                } else {
                    Text(summary.badgeText)
                        .font(.system(size: 11, weight: summary.severity == .idle || summary.severity == .none ? .medium : .semibold))
                        .monospacedDigit()
                        .foregroundColor(summary.severity == .idle || summary.severity == .none ? ApexStyle.secondary : tint)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, isCompact ? 6 : 8)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                    .fill(
                        summary.severity == .none || summary.severity == .idle
                            ? (isHovered ? ApexStyle.primary.opacity(0.06) : ApexStyle.subtleSurface)
                            : tint.opacity(isHovered ? 0.20 : 0.14)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                    .stroke(
                        summary.severity == .none || summary.severity == .idle
                            ? ApexStyle.border.opacity(isHovered ? 0.9 : 0.65)
                            : tint.opacity(isHovered ? 0.55 : 0.38),
                        lineWidth: 0.75
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(ApexStyle.hoverTransition) {
                isHovered = hovering
            }
        }
        .help("SSH 隧道实时状态与快捷控制 (⌘⌥T)")
        .accessibilityLabel("SSH 隧道状态：\(summary.badgeText)")
        .popover(isPresented: $isPopoverPresented, arrowEdge: .top) {
            WorkspaceTunnelPopoverContent(
                tunnelManager: tunnelManager,
                store: store,
                activeSessionID: activeSessionID,
                onOpenFullManager: {
                    isPopoverPresented = false
                    onOpenFullManager()
                }
            )
            .apexTheme()
        }
    }
}

private struct WorkspaceTunnelPopoverContent: View {
    @ObservedObject var tunnelManager: SSHTunnelManager
    @ObservedObject var store: SessionStore
    let activeSessionID: UUID?
    let onOpenFullManager: () -> Void

    @State private var actionError: String?

    private var orderedTunnels: [SSHTunnel] {
        tunnelManager.tunnels.sorted { lhs, rhs in
            let lCurrent = lhs.sessionId == activeSessionID
            let rCurrent = rhs.sessionId == activeSessionID
            if lCurrent != rCurrent { return lCurrent && !rCurrent }
            let lRunning = tunnelManager.state(for: lhs.id).canStop
            let rRunning = tunnelManager.state(for: rhs.id).canStop
            if lRunning != rRunning { return lRunning && !rRunning }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ApexStyle.s2) {
            HStack(spacing: ApexStyle.s2) {
                Image(systemName: "arrow.triangle.swap")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(ApexStyle.accent)
                    .accessibilityHidden(true)
                Text("SSH 隧道快捷控制")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(ApexStyle.primary)
                Spacer()
                ApexActionButton("管理全部...", icon: "slider.horizontal.3", tint: ApexStyle.accent, size: .small) {
                    onOpenFullManager()
                }
            }

            if let err = actionError {
                Text(err)
                    .font(.caption)
                    .foregroundColor(ApexStyle.error)
                    .lineLimit(2)
            }

            Divider()

            if orderedTunnels.isEmpty {
                VStack(spacing: ApexStyle.s2) {
                    Text("暂无配置的 SSH 端口转发隧道")
                        .font(.caption)
                        .foregroundColor(ApexStyle.secondary)
                    ApexActionButton("新建 SSH 隧道", icon: "plus", tint: ApexStyle.accent, size: .small, isProminent: true) {
                        onOpenFullManager()
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, ApexStyle.s3)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(orderedTunnels) { tunnel in
                            popoverTunnelRow(tunnel)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .padding(ApexStyle.s3)
        .frame(width: 360)
        .background(ApexStyle.surface)
    }

    private func popoverTunnelRow(_ tunnel: SSHTunnel) -> some View {
        let state = tunnelManager.state(for: tunnel.id)
        let isRunning = state.canStop
        let dotColor: Color = {
            switch state {
            case .active: return ApexStyle.success
            case .starting: return ApexStyle.warning
            case .failed: return ApexStyle.error
            case .stopped: return ApexStyle.secondary.opacity(0.6)
            }
        }()

        return HStack(spacing: 8) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(tunnel.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(ApexStyle.primary)
                        .lineLimit(1)
                    Text(tunnel.type.shortLabel)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundColor(ApexStyle.accent)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(ApexStyle.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                        .fixedSize()
                }
                Text(tunnel.openSSHSpecifier)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(ApexStyle.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if case .failed(let msg) = state, !msg.isEmpty {
                    Text(msg)
                        .font(.system(size: 10))
                        .foregroundColor(ApexStyle.error)
                        .lineLimit(1)
                } else if let note = tunnelManager.reconnectStatusNotes[tunnel.id], !note.isEmpty {
                    Text(note)
                        .font(.system(size: 10))
                        .foregroundColor(ApexStyle.warning)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if tunnel.type == .local, let httpURL = WorkspaceTunnelStatusSummary.localHTTPURL(for: tunnel) {
                Menu {
                    Button("用 HTTP 打开 (\(httpURL.absoluteString))") {
                        NSWorkspace.shared.open(httpURL)
                    }
                    if let httpsURL = WorkspaceTunnelStatusSummary.localHTTPURL(for: tunnel, useHTTPS: true) {
                        Button("用 HTTPS 打开 (\(httpsURL.absoluteString))") {
                            NSWorkspace.shared.open(httpsURL)
                        }
                    }
                } label: {
                    ApexMenuTrigger(icon: "safari", label: "在浏览器中打开本地映射 URL", size: 22, iconSize: 11)
                } primaryAction: {
                    NSWorkspace.shared.open(httpURL)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("打开 \(httpURL.absoluteString)")
                .accessibilityLabel("在浏览器打开 \(httpURL.absoluteString)")
            }

            if tunnel.type == .dynamic, let proxyCmd = WorkspaceTunnelStatusSummary.proxyExportCommand(for: tunnel) {
                ApexIconButton(
                    icon: "terminal",
                    label: "复制代理环境变量 \(proxyCmd)",
                    size: 22,
                    iconSize: 10.5,
                    tint: ApexStyle.accent
                ) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(proxyCmd, forType: .string)
                    NotificationCenter.default.post(
                        name: NSNotification.Name("ShowStatusToast"),
                        object: "已复制代理环境变量：\(proxyCmd)"
                    )
                }
                .help("复制 \(proxyCmd)")
            }

            ApexIconButton(
                icon: isRunning ? "stop.fill" : "play.fill",
                label: isRunning ? "停止隧道 \(tunnel.name)" : "启动隧道 \(tunnel.name)",
                size: 22,
                iconSize: 10,
                isSelected: isRunning,
                tint: isRunning ? ApexStyle.error : ApexStyle.success
            ) {
                toggleTunnel(tunnel)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
        .overlay(
            RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                .stroke(ApexStyle.border.opacity(0.55), lineWidth: 0.75)
        )
    }

    private func toggleTunnel(_ tunnel: SSHTunnel) {
        if tunnelManager.state(for: tunnel.id).canStop {
            tunnelManager.stopTunnel(id: tunnel.id)
            actionError = nil
            return
        }
        guard let session = store.sessions.first(where: { $0.id == tunnel.sessionId }) else {
            actionError = "未找到隧道关联的主机会话"
            return
        }
        Task { @MainActor in
            let pw = await SSHTunnelManager.resolveSecret(for: session)
            let sshpassPath = (SSHClientFactory.makeClient(for: session) as? NativeSSHSession)?.sshpassExecutablePath
            let jumpChain = SSHArgumentBuilder.resolveJumpChain(for: session, availableSessions: store.sessions).hops
            do {
                try tunnelManager.startTunnel(
                    id: tunnel.id,
                    session: session,
                    password: pw,
                    privateKeyPath: session.privateKeyPath,
                    sshpassPath: sshpassPath,
                    jumpChain: jumpChain
                )
                actionError = nil
            } catch {
                actionError = error.localizedDescription
            }
        }
    }
}

struct ConnectionStatusView: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @ObservedObject var tab: TerminalTabItem
    @ObservedObject var pane: TerminalPaneItem

    var body: some View {
        HStack(spacing: 6) {
            if case .connecting = pane.connectionState {
                ApexMiniSpinner(size: 9, lineWidth: 1.5, tint: ApexStyle.warning)
            } else {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                    .shadow(color: statusColor.opacity(0.6), radius: 2)
            }
            Text("\(statusText) · \(tab.session.username)@\(tab.session.host):\(tab.session.port)")
                .font(.caption.monospaced())
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.middle)
                .help(helpText)
        }
    }

    private var statusText: String {
        switch pane.connectionState {
        case .disconnected: return "已断开"
        case .connecting: return "正在连接"
        case .connected: return "已连接"
        case .failed(let message): return "连接失败：\(message)"
        }
    }

    private var helpText: String {
        switch pane.connectionState {
        case .connecting(let step) where !step.isEmpty:
            return step
        default:
            return statusText
        }
    }

    private var statusColor: Color {
        switch pane.connectionState {
        case .disconnected: return ApexStyle.secondary
        case .connecting: return ApexStyle.warning
        case .connected: return ApexStyle.success
        case .failed: return ApexStyle.error
        }
    }
}

struct TabButton: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @ObservedObject var tab: TerminalTabItem
    let isSelected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    let onDuplicate: () -> Void
    let onRename: () -> Void
    let onReconnect: () -> Void
    let onSplitVertical: () -> Void
    let onSplitHorizontal: () -> Void
    let canCloseLeft: Bool
    let canCloseRight: Bool
    let canCloseOthers: Bool
    let onCloseLeft: () -> Void
    let onCloseOthers: () -> Void
    let onCloseRight: () -> Void
    let onCloseAll: () -> Void
    var isDropTarget: Bool = false
    
    @State private var isHovered: Bool = false
    @State private var isCloseHovered: Bool = false
    
    private var dotColor: Color {
        switch tab.connectionState {
        case .connected:
            return Color(hex: tab.session.colorHex ?? "#0A84FF") ?? ApexStyle.accent
        case .connecting:
            return ApexStyle.warning
        case .disconnected:
            return ApexStyle.secondary.opacity(0.55)
        case .failed:
            return ApexStyle.error
        }
    }
    
    private var connectionStatusAccessibilityLabel: String {
        switch tab.connectionState {
        case .connected: return "已连接"
        case .connecting: return "正在连接"
        case .disconnected: return "已断开"
        case .failed: return "连接失败"
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            HStack(spacing: 7) {
                if case .connecting = tab.connectionState {
                    ApexMiniSpinner(size: 8, lineWidth: 1.4, tint: ApexStyle.warning)
                } else {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                        .shadow(color: dotColor.opacity(isSelected ? 0.6 : 0.2), radius: isSelected ? 3 : 1)
                }

                if let tier = tab.session.environmentTier {
                    EnvironmentTierBadgeView(tier: tier, compact: true)
                }
                
                Text(tab.displayTitle)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .foregroundColor(isSelected ? ApexStyle.primary : (isHovered ? ApexStyle.primary.opacity(0.85) : ApexStyle.secondary))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("标签页 \(tab.displayTitle)\(tab.session.environmentTier.map { " [\($0.badgeText)]" } ?? "")，\(connectionStatusAccessibilityLabel)")
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
            .accessibilityAction { onSelect() }
            
            Button(action: onClose) {
                ZStack {
                    Circle()
                        .fill(isCloseHovered ? ApexStyle.primary.opacity(0.12) : Color.clear)
                        .frame(width: 16, height: 16)
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundColor(isCloseHovered ? ApexStyle.primary : ApexStyle.secondary)
                }
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .opacity(isSelected || isHovered ? 1.0 : 0.0)
            .allowsHitTesting(isSelected || isHovered)
            .accessibilityHidden(!(isSelected || isHovered))
            .animation(ApexStyle.hoverTransition, value: isHovered)
            .animation(ApexStyle.hoverTransition, value: isSelected)
            .onHover { closeHovering in
                isCloseHovered = closeHovering
            }
            .help("关闭标签页 (⌘W)")
            .accessibilityLabel("关闭标签页 \(tab.displayTitle)")
        }
        .accessibilityElement(children: .contain)
        .padding(.horizontal, 10)
        .frame(height: 26)
        .frame(maxWidth: 230)
        .help(tab.displayTitle)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(
                    isSelected
                        ? (themeSettings.followsSystemAppearance ? Color(nsColor: .windowBackgroundColor) : ApexStyle.accent.opacity(0.14))
                        : (isHovered ? ApexStyle.primary.opacity(0.06) : Color.clear)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(
                    isDropTarget
                        ? ApexStyle.accent
                        : (isSelected
                            ? (themeSettings.followsSystemAppearance ? ApexStyle.border : ApexStyle.accent.opacity(0.35))
                            : (isHovered ? ApexStyle.border.opacity(0.5) : Color.clear)),
                    lineWidth: isDropTarget ? 1.5 : 0.75
                )
        )
        .overlay(alignment: .leading) {
            if isDropTarget {
                Capsule()
                    .fill(ApexStyle.accent)
                    .frame(width: 3, height: 18)
                    .offset(x: -3)
                    .transition(.opacity)
            }
        }
        .shadow(color: isSelected ? Color.black.opacity(0.06) : Color.clear, radius: 3, x: 0, y: 1)
        .scaleEffect(isHovered && !isSelected ? 1.015 : 1.0)
        .animation(ApexStyle.springSnappy, value: isHovered)
        .contentShape(Rectangle())
        .onTapGesture {
            onSelect()
        }
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                onRename()
            }
        )
        .onHover { hovering in
            withAnimation(ApexStyle.hoverTransition) {
                isHovered = hovering
            }
        }
        .animation(ApexStyle.springSnappy, value: isSelected)
        .contextMenu {
            Button {
                onReconnect()
            } label: {
                Label("重新连接 (⌘R)", systemImage: "arrow.clockwise")
            }
            
            Button {
                onRename()
            } label: {
                Label("重命名标签页...", systemImage: "pencil")
            }
            
            Button {
                onDuplicate()
            } label: {
                Label("复制会话", systemImage: "plus.square.on.square")
            }
            
            Divider()
            
            Button {
                onSplitVertical()
            } label: {
                Label("垂直分屏 (⌘D)", systemImage: "rectangle.split.2x1")
            }
            
            Button {
                onSplitHorizontal()
            } label: {
                Label("水平分屏 (⌘⇧D)", systemImage: "rectangle.split.1x2")
            }
            
            Divider()
            
            WorkspaceCloseSessionMenuItems(
                canCloseLeft: canCloseLeft,
                canCloseRight: canCloseRight,
                canCloseOthers: canCloseOthers,
                onCloseCurrent: onClose,
                onCloseLeft: onCloseLeft,
                onCloseRight: onCloseRight,
                onCloseOthers: onCloseOthers,
                onCloseAll: onCloseAll
            )
        }
    }
}

struct EnvironmentTierBadgeView: View {
    let tier: EnvironmentTier
    var compact: Bool = false

    var body: some View {
        let tierColor = Color(hex: tier.colorHex) ?? ApexStyle.accent
        Text(tier.badgeText)
            .font(.system(size: compact ? 8.5 : 9.5, weight: .bold, design: .monospaced))
            .foregroundColor(tierColor)
            .padding(.horizontal, compact ? 4 : 5)
            .padding(.vertical, 1)
            .background(tierColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .stroke(tierColor.opacity(0.35), lineWidth: 0.6)
            )
            .fixedSize()
    }
}

/// Compact popover button displaying a session's host notes / runbook from the workspace header.
struct SessionNotesPopoverButton: View {
    let sessionName: String
    let notes: String
    var compact: Bool = false

    @State private var isPopoverPresented: Bool = false
    @State private var isHovered: Bool = false

    var body: some View {
        Button {
            isPopoverPresented.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "note.text")
                    .font(.system(size: compact ? 10 : 10.5, weight: .semibold))
                if !compact {
                    Text("备注")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(isPopoverPresented ? ApexStyle.accent : ApexStyle.secondary)
            .padding(.horizontal, compact ? 5 : 8)
            .padding(.vertical, compact ? 2 : 4)
            .background(
                Capsule()
                    .fill(isPopoverPresented ? ApexStyle.accent.opacity(0.14) : (isHovered ? ApexStyle.primary.opacity(0.06) : ApexStyle.surface.opacity(0.65)))
            )
            .overlay(
                Capsule()
                    .stroke(isPopoverPresented ? ApexStyle.accent.opacity(0.45) : ApexStyle.border.opacity(0.6), lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering in
            withAnimation(ApexStyle.hoverTransition) {
                isHovered = hovering
            }
        }
        .help("查看主机备注 / 运维手册")
        .accessibilityLabel("查看 \(sessionName) 主机备注")
        .accessibilityIdentifier("workspace.sessionNotesButton")
        .popover(isPresented: $isPopoverPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: ApexStyle.s2) {
                HStack(spacing: ApexStyle.s2) {
                    Image(systemName: "note.text")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(ApexStyle.accent)
                        .accessibilityHidden(true)
                    Text("\(sessionName) · 主机备注")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(ApexStyle.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer()
                    ApexIconButton(icon: "doc.on.doc", label: "复制备注内容", size: 22, iconSize: 10.5) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(notes, forType: .string)
                        NotificationCenter.default.post(
                            name: NSNotification.Name("ShowStatusToast"),
                            object: "已复制主机备注"
                        )
                    }
                }
                Divider()
                ScrollView {
                    Text(notes)
                        .font(.system(size: 12))
                        .foregroundColor(ApexStyle.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
            }
            .padding(ApexStyle.s3)
            .frame(width: 320)
            .background(ApexStyle.surface)
            .apexTheme()
        }
    }
}

/// Compact live SSH RTT pill shown in the bottom status bar when passive latency samples exist.
struct StatusBarLatencyPillView: View {
    @ObservedObject var pane: TerminalPaneItem
    let isRemoteSSH: Bool

    var body: some View {
        if isRemoteSSH,
           pane.connectionState == .connected,
           let ms = pane.lastLatencyMs,
           let text = WorkspaceView.formatLatencyPill(ms: ms) {
            let tint: Color = ms < 80 ? ApexStyle.success : (ms <= 200 ? ApexStyle.warning : ApexStyle.error)
            HStack(spacing: 3) {
                Circle()
                    .fill(tint)
                    .frame(width: 5, height: 5)
                Text(text)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(tint)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(tint.opacity(0.12), in: Capsule())
            .overlay(Capsule().stroke(tint.opacity(0.32), lineWidth: 0.6))
            .help("当前 SSH 会话实时往返延迟 (RTT: \(text))")
            .accessibilityLabel("SSH 实时延迟 \(text)")
            .accessibilityIdentifier("statusBar.latencyPill")
        }
    }
}

/// Compact, truncated secondary badge displaying the remote terminal's `OSC 0 / OSC 2` dynamic title
/// when enabled in `AppSettings` and distinct from the session/tab/pane title.
struct DynamicTerminalTitleBadgeView: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject var pane: TerminalPaneItem
    var customTabTitle: String? = nil
    var compact: Bool = false

    var body: some View {
        if let resolved = pane.effectiveDynamicTerminalTitle(
            customTabTitle: customTabTitle,
            isEnabled: settings.showDynamicTerminalTitle
        ) {
            HStack(spacing: 4) {
                Image(systemName: "terminal")
                    .font(.system(size: compact ? 8.5 : 9.5, weight: .medium))
                    .foregroundColor(ApexStyle.secondary)
                    .accessibilityHidden(true)
                Text(resolved)
                    .font(.system(size: compact ? 10 : 10.5, weight: .medium, design: .monospaced))
                    .foregroundColor(ApexStyle.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: compact ? 140 : 190, alignment: .leading)
            }
            .padding(.horizontal, compact ? 5 : 6)
            .frame(height: compact ? 17 : 18)
            .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.badgeRadius))
            .overlay(
                RoundedRectangle(cornerRadius: ApexStyle.badgeRadius)
                    .stroke(ApexStyle.border.opacity(0.55), lineWidth: 0.6)
            )
            .help("终端动态标题 (OSC 0/2)：\(resolved)")
            .accessibilityLabel("终端动态标题 \(resolved)")
            .accessibilityIdentifier("terminal.dynamicTitleBadge")
        }
    }
}
