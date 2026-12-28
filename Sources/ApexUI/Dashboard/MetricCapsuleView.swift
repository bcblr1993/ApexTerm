import SwiftUI
import AppKit
import Charts
import ApexCore

/// FinalShell-style live performance monitoring capsule (CPU, RAM, Network, Disk) with Chinese localization
public struct MetricCapsuleView: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @ObservedObject public var historyStore: ObservableMetricsHistory
    @State private var localShowingDetail = false
    @State private var isCapsuleHovered = false
    @State private var isMetricStale = false
    private let externalShowingDetail: Binding<Bool>?
    private let compact: Bool
    private let monitoringEnabled: Bool
    private let connectionActive: Bool
    private let connectionConnecting: Bool
    private let isPinned: Bool
    private let serverHost: String?
    private let serverPort: Int
    private let onToggleDetail: (() -> Void)?

    /// Pass `isDetailPresented` when the capsule lives in a toolbar: the host then presents the
    /// detail itself. SwiftUI rebuilds toolbar item hosts on unrelated state changes, which
    /// tears down a popover anchored there (it closes or re-presents as a non-key window).
    public init(
        historyStore: ObservableMetricsHistory,
        compact: Bool = false,
        monitoringEnabled: Bool = true,
        connectionActive: Bool = true,
        connectionConnecting: Bool = false,
        isDetailPresented: Binding<Bool>? = nil,
        isPinned: Bool = false,
        serverHost: String? = nil,
        serverPort: Int = 22,
        onToggleDetail: (() -> Void)? = nil
    ) {
        self.historyStore = historyStore
        self.compact = compact
        self.monitoringEnabled = monitoringEnabled
        self.connectionActive = connectionActive
        self.connectionConnecting = connectionConnecting
        self.externalShowingDetail = isDetailPresented
        self.isPinned = isPinned
        self.serverHost = serverHost
        self.serverPort = serverPort
        self.onToggleDetail = onToggleDetail
    }

    private var showingDetail: Binding<Bool> {
        externalShowingDetail ?? $localShowingDetail
    }

    public var body: some View {
        capsule(isStale: isMetricStale)
            .task(id: latest?.timestamp) {
                isMetricStale = false
                guard let ts = latest?.timestamp else { return }
                let remaining = max(0, 30.0 - Date().timeIntervalSince(ts))
                if remaining > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                }
                guard !Task.isCancelled else { return }
                if let currentTS = latest?.timestamp, Date().timeIntervalSince(currentTS) > 30 {
                    isMetricStale = true
                }
            }
    }

    private func capsule(isStale: Bool) -> some View {
        return Button(action: {
            withAnimation(ApexStyle.springSnappy) {
                if let onToggleDetail {
                    onToggleDetail()
                } else {
                    showingDetail.wrappedValue.toggle()
                }
            }
        }) {
            HStack(spacing: compact ? 6 : 12) {
                if monitoringEnabled && connectionConnecting {
                    ApexMiniSpinner(size: 10, lineWidth: 1.5, tint: ApexStyle.accent)
                    Text("监控连接中")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .foregroundStyle(ApexStyle.secondary)
                } else if monitoringEnabled && !connectionActive {
                    Image(systemName: "network.slash")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ApexStyle.secondary)
                    Text("监控连接已中断")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .foregroundStyle(ApexStyle.secondary)
                } else if latest == nil {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ApexStyle.accent)
                    Text(monitoringEnabled ? "监控待命" : "监控已关闭")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .foregroundStyle(ApexStyle.secondary)
                } else if isStale {
                    Image(systemName: "clock.badge.exclamationmark")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ApexStyle.warning)
                    Text("监控已过期")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .foregroundStyle(ApexStyle.secondary)
                } else if compact, let snapshot = latest {
                    let selectedFields = themeSettings.metricCapsuleFields
                    let summary = MetricCapsuleDisplayFormatter.formatSummary(snapshot: snapshot, fields: selectedFields)
                    let alertLevel = MetricCapsuleDisplayFormatter.highestAlertLevel(snapshot: snapshot, fields: selectedFields)
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(alertColor(for: alertLevel))
                    Text(summary)
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundColor(ApexStyle.primary)
                } else {
                    // CPU indicator
                    HStack(spacing: 5) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(cpuColor)

                    Text(L10n.cpuMetric)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(ApexStyle.secondary)

                    Text(String(format: "%.1f%%", latest?.cpuUsagePercent ?? 0))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundColor(ApexStyle.primary)
                    }

                    Divider().frame(height: 12)

                    // Memory indicator
                    HStack(spacing: 5) {
                        Image(systemName: "memorychip")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(ApexStyle.accent)

                        Text(formattedMemory)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundColor(ApexStyle.primary)
                    }

                    Divider().frame(height: 12)

                    // Disk indicator with SSD badge
                    HStack(spacing: 5) {
                        Image(systemName: "internaldrive")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(diskColor)

                        Text(L10n.diskMetric)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(ApexStyle.secondary)

                        Text(formattedDisk)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundColor(ApexStyle.primary)

                        if let badge = latest?.diskBadgeText {
                            Text(badge)
                                .font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background((latest?.isSSD ?? true) ? ApexStyle.accent.opacity(0.18) : ApexStyle.warning.opacity(0.18))
                                .foregroundColor((latest?.isSSD ?? true) ? ApexStyle.accent : ApexStyle.warning)
                                .clipShape(RoundedRectangle(cornerRadius: 3))
                        }
                    }
                }

                Image(systemName: isPinned ? "pin.fill" : "chevron.down")
                    .font(.system(size: isPinned ? 10 : 9, weight: .semibold))
                    .foregroundColor(isPinned ? ApexStyle.accent : ApexStyle.secondary)
            }
            .padding(.horizontal, compact ? 9 : 10)
            .frame(minWidth: compact ? 74 : nil, minHeight: compact ? 24 : nil, maxHeight: compact ? 24 : nil)
            .padding(.vertical, compact ? 0 : 4)
            .background(
                Capsule()
                    .fill(
                        isPinned
                            ? ApexStyle.accent.opacity(isCapsuleHovered ? 0.18 : 0.12)
                            : (isCapsuleHovered ? ApexStyle.subtleSurface : ApexStyle.subtleSurface.opacity(0.75))
                    )
            )
            .overlay(
                Capsule()
                    .stroke(
                        isPinned
                            ? ApexStyle.accent.opacity(0.55)
                            : (isCapsuleHovered ? ApexStyle.accent.opacity(0.5) : ApexStyle.border.opacity(0.6)),
                        lineWidth: 0.75
                    )
            )
            .contentShape(Capsule())
            .fixedSize()
        }
        .buttonStyle(.plain)
        .transaction { $0.animation = nil }
        .onHover { isCapsuleHovered = $0 }
        .contextMenu {
            MetricCapsuleFieldMenuContent(settings: themeSettings)
        }
        .accessibilityIdentifier("metrics.summary")
        .accessibilityAddTraits(isPinned ? .isSelected : [])
        .help(isPinned ? "已钉住性能监控面板（请在右侧面板右上角取消钉住或关闭）" : (isStale ? "超过 30 秒未收到新指标，详情为最后一次采样" : "查看服务器性能（右键可自定义显示指标）"))
        .modifier(InlineDetailPopover(isEnabled: externalShowingDetail == nil, isPresented: $localShowingDetail) {
            MetricDetailView(
                historyStore: historyStore,
                monitoringEnabled: monitoringEnabled,
                connectionActive: connectionActive,
                connectionConnecting: connectionConnecting,
                serverHost: serverHost,
                serverPort: serverPort
            )
        })
    }

    private var latest: ServerMetricsSnapshot? {
        monitoringEnabled ? historyStore.latest : nil
    }

    private func alertColor(for level: MetricCapsuleAlertLevel) -> Color {
        switch level {
        case .normal: return ApexStyle.success
        case .warning: return ApexStyle.warning
        case .critical: return ApexStyle.error
        }
    }

    private var cpuColor: Color {
        let cpu = latest?.cpuUsagePercent ?? 0
        if cpu > 80 { return ApexStyle.error }
        if cpu > 50 { return ApexStyle.warning }
        return ApexStyle.success
    }

    private var diskColor: Color {
        let usage = latest?.diskUsagePercent ?? 0
        if usage > 85 { return ApexStyle.error }
        if usage > 70 { return ApexStyle.warning }
        return ApexStyle.accent
    }

    private var formattedMemory: String {
        guard let m = latest, m.memoryTotalBytes > 0 else { return "--" }
        let usedGB = Double(m.memoryUsedBytes) / 1_073_741_824.0
        let totalGB = Double(m.memoryTotalBytes) / 1_073_741_824.0
        return String(format: "%.1f/%.0fG (%.0f%%)", usedGB, totalGB, m.memoryUsagePercent)
    }

    private var formattedDisk: String {
        guard let d = latest, d.diskTotalBytes > 0 else { return "--" }
        let usedGB = Double(d.diskUsedBytes) / 1_073_741_824.0
        let totalGB = Double(d.diskTotalBytes) / 1_073_741_824.0
        return String(format: "%.0f/%.0fG", usedGB, totalGB)
    }

}

/// Observable wrapper for SwiftUI reactivity
@MainActor
public final class ObservableMetricsHistory: ObservableObject {
    public let store = MetricsHistoryStore(maxEntries: 40)
    @Published public var snapshots: [ServerMetricsSnapshot] = []

    public init() {}

    public var latest: ServerMetricsSnapshot? {
        snapshots.last
    }

    public func append(_ snapshot: ServerMetricsSnapshot) {
        store.append(snapshot)
        self.snapshots = store.allSnapshots
    }

    public func clear() {
        store.clear()
        self.snapshots.removeAll(keepingCapacity: false)
    }
}

/// Standalone capsules (outside a toolbar) keep presenting their own popover.
private struct InlineDetailPopover<Detail: View>: ViewModifier {
    let isEnabled: Bool
    @Binding var isPresented: Bool
    @ViewBuilder let detail: () -> Detail

    func body(content: Content) -> some View {
        if isEnabled {
            content.popover(isPresented: $isPresented, arrowEdge: .bottom) {
                detail()
                    .frame(width: 416)
                    .apexTheme()
                    .onExitCommand { isPresented = false }
            }
        } else {
            content
        }
    }
}

/// Smooth native capsule progress bar with high-contrast track in both Light and Dark themes
private struct ApexMetricProgressBar: View {
    let percentage: Double
    let tint: Color

    private var clampedFraction: CGFloat {
        CGFloat(min(max(percentage, 0), 100) / 100.0)
    }

    var body: some View {
        GeometryReader { geo in
            let fullWidth = max(0, geo.size.width)
            let fillWidth = clampedFraction > 0 ? max(6, fullWidth * clampedFraction) : 0
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(ApexStyle.primary.opacity(0.08))
                    .overlay(
                        Capsule()
                            .stroke(ApexStyle.border.opacity(0.45), lineWidth: 0.5)
                    )

                if fillWidth > 0 {
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [tint.opacity(0.85), tint],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: min(fullWidth, fillWidth))
                        .shadow(color: tint.opacity(0.25), radius: 2, x: 0, y: 0)
                        .animation(.easeOut(duration: 0.2), value: clampedFraction)
                }
            }
        }
        .frame(height: 6)
    }
}

/// Shared menu items for customizing which metrics appear in the collapsed top-toolbar capsule.
private struct MetricCapsuleFieldMenuContent: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        Section("顶部胶囊显示指标") {
            ForEach(MetricCapsuleField.allCases) { field in
                let isSelected = settings.metricCapsuleFields.contains(field)
                let isOnlySelected = isSelected && settings.metricCapsuleFields.count <= 1
                Toggle(isOn: Binding(
                    get: { settings.metricCapsuleFields.contains(field) },
                    set: { _ in settings.toggleMetricCapsuleField(field) }
                )) {
                    Label(field.displayName, systemImage: field.symbolName)
                }
                .disabled(isOnlySelected)
            }
        }

        Divider()

        Section("快捷预设") {
            ForEach(MetricCapsulePreset.allPresets) { preset in
                Button {
                    settings.setMetricCapsuleFields(preset.fields)
                } label: {
                    if settings.metricCapsuleFields == preset.fields {
                        Label(preset.title, systemImage: "checkmark")
                    } else {
                        Text(preset.title)
                    }
                }
            }
        }
    }
}

/// Native metric details are rendered only while the popover is visible.
public struct MetricDetailView: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var historyStore: ObservableMetricsHistory
    let monitoringEnabled: Bool
    let connectionActive: Bool
    let connectionConnecting: Bool
    let isPinned: Bool
    let sessionLabel: String?
    let serverHost: String?
    let serverPort: Int
    var onTogglePin: (() -> Void)?
    /// Hosts that present the detail outside a popover supply their own close action.
    var onDismiss: (() -> Void)?
    @State private var copiedServerAddress = false
    @State private var isCapsuleMenuHovered = false
    @State private var isIPCopyHovered = false
    @State private var copyFeedbackTask: Task<Void, Never>?

    public init(
        historyStore: ObservableMetricsHistory,
        monitoringEnabled: Bool,
        connectionActive: Bool,
        connectionConnecting: Bool,
        isPinned: Bool = false,
        sessionLabel: String? = nil,
        serverHost: String? = nil,
        serverPort: Int = 22,
        onTogglePin: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.historyStore = historyStore
        self.monitoringEnabled = monitoringEnabled
        self.connectionActive = connectionActive
        self.connectionConnecting = connectionConnecting
        self.isPinned = isPinned
        self.sessionLabel = sessionLabel
        self.serverHost = serverHost
        self.serverPort = serverPort
        self.onTogglePin = onTogglePin
        self.onDismiss = onDismiss
    }

    public var body: some View {
        details(at: Date())
            .onDisappear {
                copyFeedbackTask?.cancel()
                copyFeedbackTask = nil
            }
    }

    @ViewBuilder
    private func cpuModelBadge(_ cpuModel: String) -> some View {
        Text(cpuModel)
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .foregroundColor(ApexStyle.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(ApexStyle.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(ApexStyle.border.opacity(0.45), lineWidth: 0.5)
            )
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .lineLimit(1)
            .truncationMode(.middle)
    }

    private func details(at date: Date) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "gauge.with.needle.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(ApexStyle.accent)
                Text(L10n.serverPerformance)
                    .accessibilityIdentifier("metrics.detail.title")
                    .font(.system(size: 12, weight: .bold))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                capsuleCustomizationMenuButton

                if let onTogglePin {
                    ApexIconButton(
                        icon: isPinned ? "pin.fill" : "pin",
                        label: isPinned ? L10n.unpinMonitorPanel : L10n.pinMonitorPanel,
                        size: 22,
                        iconSize: 10.5,
                        isSelected: isPinned,
                        tint: isPinned ? ApexStyle.accent : nil
                    ) {
                        onTogglePin()
                    }
                    .accessibilityIdentifier("metrics.detail.pinButton")
                }

                if let onDismiss {
                    ApexIconButton(
                        icon: "xmark",
                        label: L10n.closeMonitorPanel,
                        size: 22,
                        iconSize: 9.5
                    ) {
                        onDismiss()
                    }
                    .accessibilityIdentifier("metrics.detail.closeButton")
                }
            }

            if (sessionLabel?.isEmpty == false) || (latest?.cpuModel.isEmpty == false) || latest?.uptimeSeconds != nil {
                ViewThatFits(in: .horizontal) {
                    metadataSubheaderSingleLine
                    metadataSubheaderCompact
                }
            }

            if let endpointDisplay = MetricCapsuleDisplayFormatter.formatEndpointDisplay(host: serverHost, port: serverPort),
               let copyableAddress = MetricCapsuleDisplayFormatter.copyableAddress(host: serverHost) {
                serverEndpointCopyRow(endpointDisplay: endpointDisplay, copyableAddress: copyableAddress)
            }

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 6) {
                    statusSummaryView(at: date)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 6)
                    loadSummaryView(fixedWidth: true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    statusSummaryView(at: date)
                    loadSummaryView(fixedWidth: false)
                }
            }

            Divider()

            if latest == nil {
                VStack(spacing: 8) {
                    if monitoringEnabled && (connectionActive || connectionConnecting) { ApexMiniSpinner(size: 12, lineWidth: 1.6, tint: ApexStyle.accent) }
                    Text(!monitoringEnabled ? "监控已关闭，可在会话设置中开启" : connectionConnecting ? "正在连接，等待监控数据…" : connectionActive ? "等待监控数据…" : "连接已中断，暂无监控数据")
                        .font(.caption)
                        .foregroundColor(ApexStyle.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                // Core Resource Gauges (CPU, Memory, Swap, Disk)
                ViewThatFits(in: .horizontal) {
                    VStack(spacing: 6) {
                        coreGauges(compact: false)
                    }
                    VStack(spacing: 6) {
                        coreGauges(compact: true)
                    }
                }
                .padding(.vertical, 2)

                // Additional Mounted Disk Partitions (hidden when only root `/` is present)
                if let extraDisks = latest?.disks.filter({ $0.mountPoint != (latest?.diskMountPoint ?? "/") }), !extraDisks.isEmpty {
                    additionalDiskPartitionsSection(extraDisks)
                }

                // Real-Time Disk I/O Throughput (hidden when unavailable)
                if let diskIO = latest?.diskIO {
                    diskIOSection(diskIO)
                }

                // Optional NVIDIA GPU Telemetry (hidden when unavailable)
                if let gpus = latest?.gpus, !gpus.isEmpty {
                    gpuMetricsSection(gpus)
                }

                // Real-Time Network Throughput Card & Smooth Curve
                VStack(alignment: .leading, spacing: 6) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            networkHeaderLabel
                                .fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 6)
                            networkRatePills(compact: false)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            networkHeaderLabel
                            networkRatePills(compact: true)
                        }
                    }

                    if chartSnapshots.count >= 2 {
                        let netPeak = networkChartUpperBound
                        Chart {
                            ForEach(chartSnapshots) { snapshot in
                                AreaMark(
                                    x: .value("时间", snapshot.timestamp),
                                    y: .value("速率", snapshot.networkRxBytesPerSec),
                                    series: .value("方向", "下载"),
                                    stacking: .unstacked
                                )
                                .interpolationMethod(.monotone)
                                .foregroundStyle(
                                    LinearGradient(
                                        colors: [ApexStyle.success.opacity(0.24), ApexStyle.success.opacity(0.02)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )

                                LineMark(
                                    x: .value("时间", snapshot.timestamp),
                                    y: .value("速率", snapshot.networkRxBytesPerSec),
                                    series: .value("方向", "下载")
                                )
                                .interpolationMethod(.monotone)
                                .lineStyle(StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                                .foregroundStyle(ApexStyle.success)

                                AreaMark(
                                    x: .value("时间", snapshot.timestamp),
                                    y: .value("速率", snapshot.networkTxBytesPerSec),
                                    series: .value("方向", "上传"),
                                    stacking: .unstacked
                                )
                                .interpolationMethod(.monotone)
                                .foregroundStyle(
                                    LinearGradient(
                                        colors: [ApexStyle.accent.opacity(0.20), ApexStyle.accent.opacity(0.02)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )

                                LineMark(
                                    x: .value("时间", snapshot.timestamp),
                                    y: .value("速率", snapshot.networkTxBytesPerSec),
                                    series: .value("方向", "上传")
                                )
                                .interpolationMethod(.monotone)
                                .lineStyle(StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                                .foregroundStyle(ApexStyle.accent)
                            }

                            if let last = chartSnapshots.last {
                                PointMark(
                                    x: .value("时间", last.timestamp),
                                    y: .value("速率", last.networkRxBytesPerSec)
                                )
                                .symbolSize(20)
                                .foregroundStyle(ApexStyle.success)

                                PointMark(
                                    x: .value("时间", last.timestamp),
                                    y: .value("速率", last.networkTxBytesPerSec)
                                )
                                .symbolSize(20)
                                .foregroundStyle(ApexStyle.accent)
                            }
                        }
                        .chartYScale(domain: 0...netPeak)
                        .chartPlotStyle { plotArea in
                            plotArea.clipped()
                        }
                        .chartYAxis {
                            AxisMarks(position: .trailing, values: [0, netPeak * 0.5, netPeak]) { value in
                                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 2]))
                                    .foregroundStyle(ApexStyle.border.opacity(0.45))
                                AxisValueLabel(anchor: .leading) {
                                    if let v = value.as(Double.self) {
                                        Text(formatCompactAxisRate(v))
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundColor(ApexStyle.secondary)
                                    }
                                }
                            }
                        }
                        .chartXAxis(.hidden)
                        .chartLegend(.hidden)
                        .frame(height: 62)
                        .transaction { $0.animation = nil }
                        .accessibilityIdentifier("metrics.network.chart")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
                .background(ApexStyle.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(ApexStyle.border.opacity(0.45), lineWidth: 0.75)
                )

                // CPU, Memory & Swap History Chart
                if historyStore.snapshots.count >= 2 {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("CPU / 内存 / 交换 历史 (%)")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(ApexStyle.secondary)
                            Spacer()
                            HStack(spacing: 10) {
                                HStack(spacing: 4) {
                                    Circle().fill(ApexStyle.accent).frame(width: 6, height: 6)
                                    Text("CPU").font(.system(size: 10)).foregroundColor(ApexStyle.secondary)
                                }
                                HStack(spacing: 4) {
                                    Circle().fill(ApexStyle.success).frame(width: 6, height: 6)
                                    Text("内存").font(.system(size: 10)).foregroundColor(ApexStyle.secondary)
                                }
                                if (latest?.swapTotalBytes ?? 0) > 0 {
                                    HStack(spacing: 4) {
                                        Circle().fill(ApexStyle.warning).frame(width: 6, height: 6)
                                        Text("交换").font(.system(size: 10)).foregroundColor(ApexStyle.secondary)
                                    }
                                }
                            }
                        }

                        let xAxisTimestamps = Self.chartXAxisTimestamps(for: historyStore.snapshots)
                        Chart(historyStore.snapshots) { snapshot in
                            AreaMark(
                                x: .value("采样时间", snapshot.timestamp),
                                y: .value("使用率", snapshot.cpuUsagePercent),
                                stacking: .unstacked
                            )
                            .interpolationMethod(.monotone)
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [ApexStyle.accent.opacity(0.18), ApexStyle.accent.opacity(0.01)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )

                            LineMark(
                                x: .value("采样时间", snapshot.timestamp),
                                y: .value("使用率", snapshot.cpuUsagePercent)
                            )
                            .interpolationMethod(.monotone)
                            .foregroundStyle(by: .value("指标", "CPU"))
                            .lineStyle(StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))

                            LineMark(
                                x: .value("采样时间", snapshot.timestamp),
                                y: .value("使用率", snapshot.memoryUsagePercent)
                            )
                            .interpolationMethod(.monotone)
                            .foregroundStyle(by: .value("指标", "内存"))
                            .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))

                            if snapshot.swapTotalBytes > 0 {
                                LineMark(
                                    x: .value("采样时间", snapshot.timestamp),
                                    y: .value("使用率", snapshot.swapUsagePercent)
                                )
                                .interpolationMethod(.monotone)
                                .foregroundStyle(by: .value("指标", "交换"))
                                .lineStyle(StrokeStyle(lineWidth: 1.4, dash: [2, 2]))
                            }
                        }
                        .chartYScale(domain: 0...100)
                        .chartPlotStyle { plotArea in
                            plotArea.clipped()
                        }
                        .chartYAxis {
                            AxisMarks(position: .trailing, values: [0, 25, 50, 75, 100]) { value in
                                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 2]))
                                    .foregroundStyle(ApexStyle.border.opacity(0.45))
                                AxisValueLabel(anchor: .leading) {
                                    if let v = value.as(Int.self) {
                                        Text("\(v)")
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundColor(ApexStyle.secondary)
                                    }
                                }
                            }
                        }
                        .chartXAxis {
                            AxisMarks(values: xAxisTimestamps) { value in
                                let anchor: UnitPoint = {
                                    if value.index == 0 { return .topLeading }
                                    if value.index == value.count - 1 { return .topTrailing }
                                    return .top
                                }()
                                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 2]))
                                    .foregroundStyle(ApexStyle.border.opacity(0.35))
                                AxisValueLabel(anchor: anchor) {
                                    if let date = value.as(Date.self) {
                                        Text(date.formatted(date: .omitted, time: .standard))
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .monospacedDigit()
                                            .lineLimit(1)
                                            .fixedSize()
                                            .foregroundColor(ApexStyle.secondary)
                                    }
                                }
                            }
                        }
                        .chartForegroundStyleScale(["CPU": ApexStyle.accent, "内存": ApexStyle.success, "交换": ApexStyle.warning])
                        .chartLegend(.hidden)
                        .frame(height: 82)
                        .transaction { $0.animation = nil }
                        .accessibilityIdentifier("metrics.history.chart")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(ApexStyle.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(ApexStyle.border.opacity(0.4), lineWidth: 0.75)
                    )
                }

                // Top 3 Processes
                if let procs = latest?.topProcesses, !procs.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            Text("Top 进程占用")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(ApexStyle.secondary)
                                .lineLimit(1)
                            ApexIconButton(
                                icon: "arrow.up.right.square",
                                label: "打开进程与服务监视中心 (⌘⌥K)",
                                size: 20,
                                iconSize: 10
                            ) {
                                // Close the popover first so the inspector sheet is not stacked under it.
                                if !isPinned {
                                    if let onDismiss { onDismiss() } else { dismiss() }
                                }
                                NotificationCenter.default.post(name: NSNotification.Name("TriggerProcessInspector"), object: nil)
                            }
                            Spacer()
                        }

                        ViewThatFits(in: .horizontal) {
                            topProcessesTable(procs, compact: false)
                            topProcessesTable(procs, compact: true)
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(isPinned ? ApexStyle.surface : Color.clear)
    }

    @ViewBuilder
    private var metadataSubheaderSingleLine: some View {
        HStack(alignment: .center, spacing: 6) {
            if let sessionLabel, !sessionLabel.isEmpty {
                sessionLabelPill(sessionLabel)
                    .fixedSize(horizontal: true, vertical: false)
            }
            if let cpuModel = latest?.cpuModel, !cpuModel.isEmpty {
                cpuModelBadge(cpuModel)
                    .fixedSize(horizontal: true, vertical: false)
            }
            Spacer(minLength: 4)
            if let uptime = latest?.uptimeSeconds {
                Text(formatUptime(uptime))
                    .font(.system(size: 10.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(ApexStyle.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    @ViewBuilder
    private var metadataSubheaderCompact: some View {
        VStack(alignment: .leading, spacing: 3) {
            if (sessionLabel?.isEmpty == false) || latest?.uptimeSeconds != nil {
                HStack(alignment: .center, spacing: 6) {
                    if let sessionLabel, !sessionLabel.isEmpty {
                        sessionLabelPill(sessionLabel)
                    }
                    Spacer(minLength: 4)
                    if let uptime = latest?.uptimeSeconds {
                        Text(formatUptime(uptime))
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundColor(ApexStyle.secondary)
                            .lineLimit(1)
                    }
                }
            }
            if let cpuModel = latest?.cpuModel, !cpuModel.isEmpty {
                cpuModelBadge(cpuModel)
            }
        }
    }

    /// Computes 2 or 3 evenly spaced non-overlapping X-axis timestamps for narrow docked monitor charts.
    nonisolated public static func chartXAxisTimestamps(for snapshots: [ServerMetricsSnapshot]) -> [Date] {
        guard let first = snapshots.first?.timestamp,
              let last = snapshots.last?.timestamp else {
            return []
        }
        let span = last.timeIntervalSince(first)
        if span <= 0.001 {
            return [first]
        }
        if snapshots.count >= 3 && span >= 4.0 {
            return [first, first.addingTimeInterval(span / 2.0), last]
        }
        return [first, last]
    }

    private func sessionLabelPill(_ label: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "server.rack")
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(ApexStyle.accent)
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(ApexStyle.primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .accessibilityIdentifier("metrics.detail.sessionLabel")
    }

    private var capsuleCustomizationMenuButton: some View {
        Menu {
            MetricCapsuleFieldMenuContent(settings: themeSettings)
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                    .fill(isCapsuleMenuHovered ? ApexStyle.primary.opacity(0.08) : Color.clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                            .stroke(isCapsuleMenuHovered ? ApexStyle.border.opacity(0.4) : Color.clear, lineWidth: 0.75)
                    )
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(isCapsuleMenuHovered ? ApexStyle.primary : ApexStyle.secondary)
            }
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovering in
            withAnimation(ApexStyle.hoverTransition) {
                isCapsuleMenuHovered = hovering
            }
        }
        .help("自定义胶囊显示指标")
        .accessibilityLabel("自定义胶囊显示指标")
        .accessibilityIdentifier("metrics.detail.capsuleFieldsMenu")
    }

    private func serverEndpointCopyRow(endpointDisplay: String, copyableAddress: String) -> some View {
        HStack(spacing: 6) {
            Button {
                copyServerAddress(copyableAddress)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "network")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(copiedServerAddress ? ApexStyle.success : ApexStyle.accent)
                    Text(endpointDisplay)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundColor(ApexStyle.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(
                    (copiedServerAddress
                        ? ApexStyle.success.opacity(0.10)
                        : (isIPCopyHovered ? ApexStyle.accent.opacity(0.09) : ApexStyle.primary.opacity(0.05))),
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .stroke(
                            copiedServerAddress
                                ? ApexStyle.success.opacity(0.45)
                                : (isIPCopyHovered ? ApexStyle.accent.opacity(0.45) : ApexStyle.border.opacity(0.45)),
                            lineWidth: 0.6
                        )
                )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                withAnimation(ApexStyle.hoverTransition) {
                    isIPCopyHovered = hovering
                }
            }
            .help("点击复制服务器地址：\(copyableAddress)")
            .accessibilityIdentifier("metrics.detail.serverEndpoint")

            Button {
                copyServerAddress(copyableAddress)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: copiedServerAddress ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 9.5, weight: .semibold))
                    if copiedServerAddress {
                        Text("已复制")
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                    }
                }
                .foregroundColor(copiedServerAddress ? ApexStyle.success : ApexStyle.secondary)
                .padding(.horizontal, copiedServerAddress ? 6 : 5)
                .padding(.vertical, 2.5)
                .background(
                    copiedServerAddress ? ApexStyle.success.opacity(0.12) : ApexStyle.primary.opacity(0.045),
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .stroke(
                            copiedServerAddress ? ApexStyle.success.opacity(0.4) : ApexStyle.border.opacity(0.4),
                            lineWidth: 0.6
                        )
                )
            }
            .buttonStyle(.plain)
            .help("一键复制服务器 IP / 地址")
            .accessibilityLabel(copiedServerAddress ? "已复制服务器地址" : "复制服务器地址")
            .accessibilityIdentifier("metrics.detail.copyServerIPButton")

            Spacer(minLength: 0)
        }
    }

    private func copyServerAddress(_ address: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(address, forType: .string)
        copyFeedbackTask?.cancel()
        withAnimation(ApexStyle.springSnappy) {
            copiedServerAddress = true
        }
        copyFeedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            withAnimation(ApexStyle.springSnappy) {
                copiedServerAddress = false
            }
        }
    }

    @ViewBuilder
    private func statusSummaryView(at date: Date) -> some View {
        if monitoringEnabled && connectionConnecting {
            Label("正在连接，等待新监控数据", systemImage: "network")
                .font(.caption)
                .foregroundStyle(ApexStyle.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        } else if monitoringEnabled && !connectionActive {
            Label("连接已中断，以下为最后一次采样", systemImage: "network.slash")
                .font(.caption)
                .foregroundStyle(ApexStyle.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        } else if let snapshot = latest {
            let stale = date.timeIntervalSince(snapshot.timestamp) > 30
            HStack(spacing: 5) {
                Circle()
                    .fill(stale ? ApexStyle.warning : ApexStyle.success)
                    .frame(width: 6, height: 6)
                    .shadow(color: (stale ? ApexStyle.warning : ApexStyle.success).opacity(0.45), radius: 2)
                Text(stale ? "数据已过期 · 最后采样 \(snapshot.timestamp.formatted(date: .omitted, time: .standard))" : "实时采样 · \(snapshot.timestamp.formatted(date: .omitted, time: .standard))")
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(ApexStyle.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    @ViewBuilder
    private func loadSummaryView(fixedWidth: Bool) -> some View {
        if let l1 = latest?.loadAvg1m, let l5 = latest?.loadAvg5m, let l15 = latest?.loadAvg15m {
            Text(String(format: "负载 %.2f · %.2f · %.2f", l1, l5, l15))
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .contentTransition(.numericText())
                .foregroundColor(ApexStyle.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .fixedSize(horizontal: fixedWidth, vertical: false)
        }
    }

    @ViewBuilder
    private func coreGauges(compact: Bool) -> some View {
        gaugeRow(icon: "bolt.fill", label: "CPU", tint: cpuColor, percentage: latest?.cpuUsagePercent ?? 0, compact: compact) {
            Text(String(format: "%.1f%% (%d核)", latest?.cpuUsagePercent ?? 0, latest?.cpuCores ?? 1))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .contentTransition(.numericText())
                .foregroundColor(ApexStyle.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }

        gaugeRow(icon: "memorychip", label: "内存", tint: memColor, percentage: latest?.memoryUsagePercent ?? 0, compact: compact) {
            Text(formattedMemoryShort)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .contentTransition(.numericText())
                .foregroundColor(ApexStyle.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }

        gaugeRow(icon: "arrow.triangle.2.circlepath", iconSize: 10.5, label: "交换", tint: swapColor, percentage: latest?.swapUsagePercent ?? 0, compact: compact) {
            Text(formattedSwapShort)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .contentTransition(.numericText())
                .foregroundColor((latest?.swapTotalBytes ?? 0) > 0 ? ApexStyle.primary : ApexStyle.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }

        gaugeRow(icon: "internaldrive.fill", label: "磁盘", tint: diskColor, percentage: latest?.diskUsagePercent ?? 0, compact: compact) {
            HStack(spacing: 4) {
                if let badge = latest?.diskBadgeText {
                    Text(badge)
                        .font(.system(size: 9.5, weight: .bold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background((latest?.isSSD ?? true) ? ApexStyle.accent.opacity(0.16) : ApexStyle.warning.opacity(0.18))
                        .foregroundColor((latest?.isSSD ?? true) ? ApexStyle.accent : ApexStyle.warning)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Text(formattedDiskShort)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundColor(ApexStyle.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
        }
    }

    @ViewBuilder
    private func gaugeRow<Value: View>(
        icon: String,
        iconSize: CGFloat = 11,
        label: String,
        tint: Color,
        percentage: Double,
        compact: Bool,
        @ViewBuilder value: () -> Value
    ) -> some View {
        let labelView = HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: iconSize, weight: .bold))
                .foregroundColor(tint)
                .frame(width: 12)
            Text(label)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .lineLimit(1)
        }
        .frame(width: 46, alignment: .leading)

        if compact {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    labelView
                    Spacer(minLength: 4)
                    value()
                }
                ApexMetricProgressBar(percentage: percentage, tint: tint)
            }
        } else {
            HStack(spacing: 8) {
                labelView
                ApexMetricProgressBar(percentage: percentage, tint: tint)
                    .frame(minWidth: 44)
                value()
                    .frame(width: 140, alignment: .trailing)
            }
        }
    }

    private var networkHeaderLabel: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundColor(ApexStyle.accent)
            Text("网络实时吞吐")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(ApexStyle.primary)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func networkRatePills(compact: Bool) -> some View {
        let rxPill = networkRatePill(
            arrow: "↓",
            rate: latest?.networkRxBytesPerSec ?? 0,
            color: ApexStyle.success,
            compact: compact
        )
        let txPill = networkRatePill(
            arrow: "↑",
            rate: latest?.networkTxBytesPerSec ?? 0,
            color: ApexStyle.accent,
            compact: compact
        )
        if compact {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    rxPill.fixedSize(horizontal: true, vertical: false)
                    txPill.fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 4) {
                    rxPill
                    txPill
                }
            }
        } else {
            HStack(spacing: 8) {
                rxPill
                txPill
            }
        }
    }

    private func networkRatePill(arrow: String, rate: Double, color: Color, compact: Bool) -> some View {
        HStack(spacing: 3) {
            Text(arrow)
                .font(.system(size: 10.5, weight: .bold))
                .foregroundColor(color)
            Text(formatRate(rate))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .contentTransition(.numericText())
                .foregroundColor(color)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .padding(.horizontal, compact ? 5 : 6)
        .padding(.vertical, 2)
        .background(color.opacity(0.10), in: Capsule())
    }

    @ViewBuilder
    private func topProcessesTable(_ procs: [ProcessMetricItem], compact: Bool) -> some View {
        let colSpacing: CGFloat = compact ? 4 : 6
        let cpuWidth: CGFloat = compact ? 46 : 56
        let memWidth: CGFloat = compact ? 36 : 42

        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: colSpacing) {
                if !compact {
                    Text("PID")
                        .frame(width: 58, alignment: .leading)
                }
                Text("进程")
                    .frame(minWidth: compact ? 0 : 48, maxWidth: .infinity, alignment: .leading)
                Text("CPU")
                    .frame(width: cpuWidth, alignment: .trailing)
                Text("内存")
                    .frame(width: memWidth, alignment: .trailing)
            }
            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
            .foregroundColor(ApexStyle.secondary.opacity(0.75))
            .padding(.horizontal, 8)

            VStack(spacing: 3) {
                ForEach(procs.prefix(3)) { p in
                    HStack(spacing: colSpacing) {
                        if !compact {
                            Text(String(p.pid))
                                .font(.system(size: 11, design: .monospaced))
                                .monospacedDigit()
                                .foregroundColor(ApexStyle.secondary)
                                .lineLimit(1)
                                .frame(width: 58, alignment: .leading)
                        }
                        Text(p.command)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help(compact ? "\(p.command) (PID \(p.pid))" : p.command)
                        Text(String(format: "%.1f%%", p.cpuPercent))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .foregroundColor(p.cpuPercent > 50 ? ApexStyle.error : (p.cpuPercent > 20 ? ApexStyle.warning : ApexStyle.primary))
                            .lineLimit(1)
                            .frame(width: cpuWidth, alignment: .trailing)
                        Text(String(format: "%.1f%%", p.memPercent))
                            .font(.system(size: 11, design: .monospaced))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .foregroundColor(ApexStyle.secondary)
                            .lineLimit(1)
                            .frame(width: memWidth, alignment: .trailing)
                    }
                    .padding(.vertical, 1)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(ApexStyle.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(ApexStyle.border.opacity(0.4), lineWidth: 0.75)
            )
        }
    }

    private var latest: ServerMetricsSnapshot? {
        monitoringEnabled ? historyStore.latest : nil
    }

    /// Ensures the network curve renders immediately on first open by synthesizing a 1.5s baseline point when needed.
    private var chartSnapshots: [ServerMetricsSnapshot] {
        let snaps = historyStore.snapshots
        if snaps.count == 1, let first = snaps.first {
            var baseline = first
            baseline.id = UUID()
            baseline.timestamp = first.timestamp.addingTimeInterval(-1.5)
            return [baseline, first]
        }
        return snaps
    }

    private var networkChartUpperBound: Double {
        let peak = chartSnapshots.reduce(0.0) { acc, snap in
            max(acc, snap.networkRxBytesPerSec, snap.networkTxBytesPerSec)
        }
        return max(peak * 1.25, 4096)
    }

    private var cpuColor: Color {
        let cpu = latest?.cpuUsagePercent ?? 0
        if cpu > 80 { return ApexStyle.error }
        if cpu > 50 { return ApexStyle.warning }
        return ApexStyle.success
    }

    private var memColor: Color {
        let mem = latest?.memoryUsagePercent ?? 0
        if mem > 85 { return ApexStyle.error }
        if mem > 70 { return ApexStyle.warning }
        return ApexStyle.accent
    }

    private var swapColor: Color {
        guard let s = latest, s.swapTotalBytes > 0 else { return ApexStyle.secondary.opacity(0.5) }
        let usage = s.swapUsagePercent
        if usage > 80 { return ApexStyle.error }
        if usage > 50 { return ApexStyle.warning }
        return ApexStyle.accent.opacity(0.85)
    }

    private var diskColor: Color {
        let usage = latest?.diskUsagePercent ?? 0
        if usage > 85 { return ApexStyle.error }
        if usage > 70 { return ApexStyle.warning }
        return ApexStyle.accent
    }

    private var formattedMemoryShort: String {
        guard let m = latest, m.memoryTotalBytes > 0 else { return "--" }
        let usedGB = Double(m.memoryUsedBytes) / 1073741824.0
        let totalGB = Double(m.memoryTotalBytes) / 1073741824.0
        return String(format: "%.1f/%.0fG (%.0f%%)", usedGB, totalGB, m.memoryUsagePercent)
    }

    private var formattedSwapShort: String {
        guard let s = latest else { return "--" }
        guard s.swapTotalBytes > 0 else { return "0.0/0G (未启用)" }
        let usedGB = Double(s.swapUsedBytes) / 1073741824.0
        let totalGB = Double(s.swapTotalBytes) / 1073741824.0
        if totalGB < 1.0 {
            let usedMB = Double(s.swapUsedBytes) / 1048576.0
            let totalMB = Double(s.swapTotalBytes) / 1048576.0
            return String(format: "%.0f/%.0fM (%.0f%%)", usedMB, totalMB, s.swapUsagePercent)
        }
        return String(format: "%.1f/%.1fG (%.0f%%)", usedGB, totalGB, s.swapUsagePercent)
    }

    private var formattedDiskShort: String {
        guard let d = latest, d.diskTotalBytes > 0 else { return "--" }
        let usedGB = Double(d.diskUsedBytes) / 1_073_741_824.0
        let totalGB = Double(d.diskTotalBytes) / 1_073_741_824.0
        return String(format: "%.0f/%.0fG", usedGB, totalGB)
    }

    private func formatRate(_ b: Double) -> String {
        if b < 1024 { return String(format: "%.0f B/s", b) }
        if b < 1024 * 1024 { return String(format: "%.1f KB/s", b / 1024) }
        return String(format: "%.2f MB/s", b / 1024 / 1024)
    }

    private func formatCompactAxisRate(_ b: Double) -> String {
        if b <= 0 { return "0" }
        if b < 1024 { return String(format: "%.0fB", b) }
        if b < 1024 * 1024 {
            let kb = b / 1024
            return kb >= 10 ? String(format: "%.0fK", kb) : String(format: "%.1fK", kb)
        }
        return String(format: "%.1fM", b / 1024 / 1024)
    }

    private func formatUptime(_ s: UInt64) -> String {
        let days = s / 86400
        let hours = (s % 86400) / 3600
        let mins = (s % 3600) / 60
        if days > 0 { return "运行 \(days)天 \(hours)时" }
        return "运行 \(hours)时 \(mins)分"
    }

    @ViewBuilder
    private func additionalDiskPartitionsSection(_ extraDisks: [DiskPartitionItem]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: "externaldrive.connected.to.line.below")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(ApexStyle.accent)
                Text("其他挂载分区 (\(extraDisks.count))")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(ApexStyle.secondary)
                    .monospacedDigit()
                Spacer()
            }

            ForEach(extraDisks.prefix(4)) { disk in
                let tint = disk.usagePercent > 85 ? ApexStyle.error : (disk.usagePercent > 70 ? ApexStyle.warning : ApexStyle.accent)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(disk.mountPoint)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundColor(ApexStyle.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(String(format: "%.0f/%.0fG (%.0f%%)",
                                    Double(disk.usedBytes) / 1_073_741_824.0,
                                    Double(disk.totalBytes) / 1_073_741_824.0,
                                    disk.usagePercent))
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundColor(ApexStyle.secondary)
                            .lineLimit(1)
                    }
                    ApexMetricProgressBar(percentage: disk.usagePercent, tint: tint)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(ApexStyle.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(ApexStyle.border.opacity(0.4), lineWidth: 0.75)
        )
        .accessibilityIdentifier("metrics.extraDisks")
    }

    @ViewBuilder
    private func diskIOSection(_ diskIO: DiskIOMetric) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                diskIOLabel(deviceCount: diskIO.deviceCount)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 6)
                HStack(spacing: 8) {
                    networkRatePill(arrow: "读", rate: diskIO.readBytesPerSec, color: ApexStyle.success, compact: false)
                    networkRatePill(arrow: "写", rate: diskIO.writeBytesPerSec, color: ApexStyle.warning, compact: false)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 4) {
                diskIOLabel(deviceCount: diskIO.deviceCount)
                HStack(spacing: 6) {
                    networkRatePill(arrow: "读", rate: diskIO.readBytesPerSec, color: ApexStyle.success, compact: true)
                    networkRatePill(arrow: "写", rate: diskIO.writeBytesPerSec, color: ApexStyle.warning, compact: true)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(ApexStyle.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(ApexStyle.border.opacity(0.45), lineWidth: 0.75)
        )
        .help(String(format: "IOPS: 读 %.0f/s · 写 %.0f/s", diskIO.readIOPS, diskIO.writeIOPS))
        .accessibilityIdentifier("metrics.diskIO")
    }

    private func diskIOLabel(deviceCount: Int) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "internaldrive")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundColor(ApexStyle.warning)
            Text("磁盘 I/O (\(deviceCount))")
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(ApexStyle.primary)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func gpuMetricsSection(_ gpus: [GPUMetricItem]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "cpu.fill")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundColor(ApexStyle.accent)
                Text("GPU 加速卡 (\(gpus.count))")
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
                    .foregroundColor(ApexStyle.primary)
                Spacer()
            }

            ForEach(gpus.prefix(4)) { gpu in
                let tint = gpu.utilizationPercent > 85 ? ApexStyle.error : (gpu.utilizationPercent > 60 ? ApexStyle.warning : ApexStyle.success)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("#\(gpu.index) \(gpu.name)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundColor(ApexStyle.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        if let temp = gpu.temperatureCelsius {
                            Text(String(format: "%.0f°C", temp))
                                .font(.system(size: 10, design: .monospaced))
                                .monospacedDigit()
                                .foregroundColor(temp > 82 ? ApexStyle.error : ApexStyle.secondary)
                        }
                        if let power = gpu.powerDrawWatts {
                            Text(String(format: "%.0fW", power))
                                .font(.system(size: 10, design: .monospaced))
                                .monospacedDigit()
                                .foregroundColor(ApexStyle.secondary)
                        }
                        Text(String(format: "%.0f%%", gpu.utilizationPercent))
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundColor(tint)
                    }
                    ApexMetricProgressBar(percentage: gpu.utilizationPercent, tint: tint)
                    HStack {
                        Text("显存")
                            .font(.system(size: 10))
                            .foregroundColor(ApexStyle.secondary)
                        Spacer()
                        Text(formatVRAM(usedMB: gpu.memoryUsedMB, totalMB: gpu.memoryTotalMB))
                            .font(.system(size: 10, design: .monospaced))
                            .monospacedDigit()
                            .foregroundColor(ApexStyle.secondary)
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(ApexStyle.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(ApexStyle.border.opacity(0.45), lineWidth: 0.75)
        )
        .accessibilityIdentifier("metrics.gpu")
    }

    private func formatVRAM(usedMB: Double, totalMB: Double) -> String {
        if totalMB >= 1024 {
            return String(format: "%.1f/%.1f GB", usedMB / 1024.0, totalMB / 1024.0)
        }
        return String(format: "%.0f/%.0f MB", usedMB, totalMB)
    }
}
