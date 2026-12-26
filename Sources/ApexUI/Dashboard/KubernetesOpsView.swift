import SwiftUI
import AppKit
import ApexCore
import ApexSSH

/// Native SwiftUI Kubernetes Pod operations panel designed to plug into `ProcessInspectorView`.
public struct KubernetesOpsView: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    public let sshClient: SSHSessionProtocol?
    public let searchText: String
    public let onOpenPodShell: (String) -> Void
    public var onStatusFeedback: ((String) -> Void)?

    @State private var discovery: KubernetesDiscoveryResult? = nil
    @State private var contexts: [KubernetesContextSummary] = []
    @State private var selectedContext: String = ""
    @State private var namespaces: [String] = []
    @State private var selectedNamespace: String = KubernetesCommandBuilder.allNamespacesSentinel
    @State private var pods: [KubernetesPodItem] = []
    @State private var isLoading: Bool = false
    @State private var errorMessage: String? = nil
    @State private var unavailableReason: KubernetesUnavailableReason? = nil

    @State private var activeLogsPod: KubernetesPodItem? = nil
    @State private var pendingPodAction: (pod: KubernetesPodItem, kind: PodMutationKind)? = nil
    @State private var showPodActionConfirm: Bool = false
    @State private var loadTask: Task<Void, Never>? = nil
    @State private var mutationTask: Task<Void, Never>? = nil
    @State private var isSyncingSelection: Bool = false

    private enum PodMutationKind: String {
        case restart
        case delete

        var title: String {
            switch self {
            case .restart: return "重启 Pod"
            case .delete: return "删除 Pod"
            }
        }
    }

    public init(
        sshClient: SSHSessionProtocol?,
        searchText: String = "",
        onOpenPodShell: @escaping (String) -> Void,
        onStatusFeedback: ((String) -> Void)? = nil
    ) {
        self.sshClient = sshClient
        self.searchText = searchText
        self.onOpenPodShell = onOpenPodShell
        self.onStatusFeedback = onStatusFeedback
    }

    private var activeContextArgument: String? {
        selectedContext.isEmpty ? nil : selectedContext
    }

    private var filteredPods: [KubernetesPodItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return pods }
        return pods.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.namespace.localizedCaseInsensitiveContains(query)
                || $0.phase.localizedCaseInsensitiveContains(query)
                || $0.nodeName.localizedCaseInsensitiveContains(query)
                || $0.podIP.localizedCaseInsensitiveContains(query)
                || $0.containers.contains(where: { $0.localizedCaseInsensitiveContains(query) })
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            contextNamespaceBar
            Divider()
            podTableHeader
            Divider()
            contentBody
        }
        .background(ApexStyle.surface)
        .onAppear {
            bootstrapAndLoad()
        }
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
            mutationTask?.cancel()
            mutationTask = nil
        }
        .confirmationDialog(
            pendingPodAction?.kind.title ?? "Pod 操作确认",
            isPresented: $showPodActionConfirm,
            presenting: pendingPodAction
        ) { req in
            Button(
                req.kind == .delete ? "确认删除 \(req.pod.name)" : "确认重启 \(req.pod.name)",
                role: req.kind == .delete ? .destructive : .none
            ) {
                executePodMutation(req.pod, kind: req.kind)
            }
            Button("取消", role: .cancel) {}
        } message: { req in
            switch req.kind {
            case .restart:
                Text("将触发重建命名空间 \(req.pod.namespace) 下的 Pod \(req.pod.name)（由控制器自动拉起新实例）。")
            case .delete:
                Text("确定要删除命名空间 \(req.pod.namespace) 下的 Pod \(req.pod.name) 吗？此操作不可撤销。")
            }
        }
        .sheet(item: $activeLogsPod) { pod in
            KubernetesPodLogsSheet(
                pod: pod,
                context: activeContextArgument,
                sshClient: sshClient
            )
            .apexTheme()
        }
    }

    // MARK: - Context & Namespace Picker Bar

    private var contextNamespaceBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(ApexStyle.accent)
                    .accessibilityHidden(true)

                Text("上下文")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(ApexStyle.secondary)

                Picker("上下文", selection: $selectedContext) {
                    if contexts.isEmpty || selectedContext.isEmpty {
                        Text("默认上下文").tag("")
                    }
                    ForEach(contexts) { ctx in
                        Text(ctx.isCurrent ? "\(ctx.name) (当前)" : ctx.name)
                            .tag(ctx.name)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 210)
                .disabled(contexts.isEmpty || isLoading)
                .onChange(of: selectedContext) { _, newValue in
                    guard !isSyncingSelection, !newValue.isEmpty else { return }
                    reloadForContextChange()
                }
            }

            HStack(spacing: 6) {
                Text("命名空间")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(ApexStyle.secondary)

                Picker("命名空间", selection: $selectedNamespace) {
                    Text("全部命名空间").tag(KubernetesCommandBuilder.allNamespacesSentinel)
                    ForEach(namespaces, id: \.self) { ns in
                        Text(ns).tag(ns)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 180)
                .disabled(isLoading || unavailableReason != nil)
                .onChange(of: selectedNamespace) { _, _ in
                    guard !isSyncingSelection else { return }
                    refreshPodsOnly()
                }
            }

            Spacer()

            if isLoading {
                ApexMiniSpinner(size: 13, lineWidth: 1.8, tint: ApexStyle.accent)
            }

            Text("\(filteredPods.count) Pods")
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundColor(ApexStyle.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(ApexStyle.subtleSurface, in: Capsule())

            ApexIconButton(
                icon: "arrow.clockwise",
                label: "刷新 Pod 列表",
                size: 24,
                iconSize: 11
            ) {
                if discovery?.isAvailable == true {
                    refreshPodsOnly()
                } else {
                    bootstrapAndLoad()
                }
            }
            .help("刷新 Kubernetes Pod 列表")
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, 8)
        .background(ApexStyle.surface)
    }

    // MARK: - Table Header

    private var podTableHeader: some View {
        HStack(spacing: 8) {
            Text("Pod / 命名空间")
                .frame(minWidth: 170, maxWidth: .infinity, alignment: .leading)
            Text("阶段")
                .frame(width: 96, alignment: .leading)
            Text("就绪")
                .frame(width: 48, alignment: .leading)
            Text("重启")
                .frame(width: 46, alignment: .trailing)
            Text("节点")
                .frame(width: 105, alignment: .leading)
            Text("Pod IP")
                .frame(width: 104, alignment: .leading)
            Text("存活")
                .frame(width: 48, alignment: .trailing)
            Text("操作")
                .frame(width: 112, alignment: .trailing)
        }
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundColor(ApexStyle.secondary)
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, 6)
        .background(ApexStyle.subtleSurface.opacity(0.6))
    }

    // MARK: - Main Body & Empty States

    @ViewBuilder
    private var contentBody: some View {
        if let reason = unavailableReason, filteredPods.isEmpty {
            unavailableStateView(reason: reason, message: errorMessage)
        } else if let err = errorMessage, !err.isEmpty, filteredPods.isEmpty {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 28))
                    .foregroundColor(ApexStyle.warning)
                Text(err)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(ApexStyle.error)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
                ApexActionButton("重试", icon: "arrow.clockwise", tint: ApexStyle.accent, size: .small) {
                    bootstrapAndLoad()
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredPods.isEmpty {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 28))
                    .foregroundColor(ApexStyle.secondary.opacity(0.5))
                Text(isLoading ? "正在加载 Kubernetes Pod..." : (pods.isEmpty ? "当前命名空间下暂无 Pod" : "未找到匹配的 Pod"))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(ApexStyle.secondary)
                if !isLoading && pods.isEmpty {
                    Text("可切换顶部上下文或命名空间，或点击右上角刷新。")
                        .font(.system(size: 11))
                        .foregroundColor(ApexStyle.secondary.opacity(0.8))
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(filteredPods) { pod in
                        KubernetesPodRowView(
                            pod: pod,
                            onExecShell: { container in
                                if let cmd = KubernetesCommandBuilder.execCommand(
                                    pod: pod.name,
                                    namespace: pod.namespace,
                                    context: activeContextArgument,
                                    container: container
                                ) {
                                    onOpenPodShell(cmd)
                                } else {
                                    onStatusFeedback?("Pod 或容器名称非法，已阻止终端打开")
                                }
                            },
                            onViewLogs: {
                                activeLogsPod = pod
                            },
                            onRestartPod: {
                                pendingPodAction = (pod, .restart)
                                showPodActionConfirm = true
                            },
                            onDeletePod: {
                                pendingPodAction = (pod, .delete)
                                showPodActionConfirm = true
                            }
                        )
                        Divider()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func unavailableStateView(reason: KubernetesUnavailableReason, message: String?) -> some View {
        let icon: String = {
            switch reason {
            case .disconnected: return "bolt.slash"
            case .kubectlNotInstalled: return "terminal"
            case .noKubeconfig: return "doc.badge.gearshape"
            case .permissionDenied: return "lock.shield"
            case .clusterUnreachable: return "network.slash"
            }
        }()
        let title: String = {
            switch reason {
            case .disconnected: return "未连接到远程主机"
            case .kubectlNotInstalled: return "未检测到 kubectl"
            case .noKubeconfig: return "未检测到 Kubeconfig 配置"
            case .permissionDenied: return "Kubernetes 集群权限不足"
            case .clusterUnreachable: return "无法连接到 Kubernetes 集群"
            }
        }()
        let detail: String = {
            if let message, !message.isEmpty {
                return message
            }
            switch reason {
            case .disconnected: return "请先建立 SSH 会话连接后再查看 Kubernetes Pod。"
            case .kubectlNotInstalled: return "当前远程主机未安装 kubectl，无需代理的 K8s 管理面板处于未激活状态。"
            case .noKubeconfig: return "未找到 ~/.kube/config 或有效的 $KUBECONFIG，配置后点击重试即可。"
            case .permissionDenied: return "当前 kubeconfig 凭据缺少读取 Pod 的 RBAC 权限。"
            case .clusterUnreachable: return "请检查远程主机网络连通性及集群 API Server 状态。"
            }
        }()

        VStack(spacing: 10) {
            Spacer()
            Image(systemName: icon)
                .font(.system(size: 28))
                .foregroundColor(ApexStyle.secondary.opacity(0.55))
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(ApexStyle.primary)
            Text(detail)
                .font(.system(size: 11.5))
                .foregroundColor(ApexStyle.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            if reason != .disconnected {
                ApexActionButton("重新检测", icon: "arrow.clockwise", tint: ApexStyle.accent, size: .small) {
                    bootstrapAndLoad()
                }
                .padding(.top, 4)
            }
            Spacer()
        }
        .padding(ApexStyle.s4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Async Data Loading & Actions

    private func bootstrapAndLoad() {
        loadTask?.cancel()
        isLoading = true
        errorMessage = nil
        unavailableReason = nil

        loadTask = Task {
            let result = await KubernetesOperations.discover(
                client: sshClient,
                context: activeContextArgument
            )
            guard !Task.isCancelled else { return }

            let chosenContext: String = {
                if !selectedContext.isEmpty && result.contexts.contains(where: { $0.name == selectedContext }) {
                    return selectedContext
                }
                return result.contexts.first(where: { $0.isCurrent })?.name ?? result.contexts.first?.name ?? ""
            }()

            let podsResult: KubernetesPodsResult
            if result.isAvailable {
                let allNS = (selectedNamespace == KubernetesCommandBuilder.allNamespacesSentinel)
                podsResult = await KubernetesOperations.fetchPods(
                    client: sshClient,
                    context: chosenContext.isEmpty ? nil : chosenContext,
                    namespace: allNS ? nil : selectedNamespace,
                    allNamespaces: allNS
                )
            } else {
                podsResult = KubernetesPodsResult(
                    pods: [],
                    unavailableReason: result.unavailableReason,
                    errorMessage: result.message
                )
            }
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard !Task.isCancelled else { return }
                self.isSyncingSelection = true
                defer { self.isSyncingSelection = false }
                self.discovery = result
                self.contexts = result.contexts
                if !chosenContext.isEmpty && self.selectedContext != chosenContext {
                    self.selectedContext = chosenContext
                }
                self.namespaces = result.namespaces
                if self.selectedNamespace != KubernetesCommandBuilder.allNamespacesSentinel
                    && !result.namespaces.contains(self.selectedNamespace) {
                    self.selectedNamespace = KubernetesCommandBuilder.allNamespacesSentinel
                }
                self.pods = podsResult.pods
                self.unavailableReason = podsResult.unavailableReason ?? result.unavailableReason
                self.errorMessage = podsResult.errorMessage ?? result.message
                self.isLoading = false
            }
        }
    }

    private func reloadForContextChange() {
        loadTask?.cancel()
        isLoading = true
        errorMessage = nil
        unavailableReason = nil

        let ctx = activeContextArgument
        loadTask = Task {
            let nsResult = await KubernetesOperations.fetchNamespaces(client: sshClient, context: ctx)
            guard !Task.isCancelled else { return }
            let allNS = (selectedNamespace == KubernetesCommandBuilder.allNamespacesSentinel)
            let effectiveNS = (allNS || !nsResult.namespaces.contains(selectedNamespace))
                ? KubernetesCommandBuilder.allNamespacesSentinel
                : selectedNamespace
            let podsResult = await KubernetesOperations.fetchPods(
                client: sshClient,
                context: ctx,
                namespace: effectiveNS == KubernetesCommandBuilder.allNamespacesSentinel ? nil : effectiveNS,
                allNamespaces: effectiveNS == KubernetesCommandBuilder.allNamespacesSentinel
            )
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard !Task.isCancelled else { return }
                self.isSyncingSelection = true
                defer { self.isSyncingSelection = false }
                self.namespaces = nsResult.namespaces
                self.selectedNamespace = effectiveNS
                self.pods = podsResult.pods
                self.unavailableReason = podsResult.unavailableReason
                self.errorMessage = podsResult.errorMessage ?? nsResult.errorMessage
                self.isLoading = false
            }
        }
    }

    private func refreshPodsOnly() {
        loadTask?.cancel()
        isLoading = true
        errorMessage = nil

        let ctx = activeContextArgument
        let ns = selectedNamespace
        let allNS = (ns == KubernetesCommandBuilder.allNamespacesSentinel)

        loadTask = Task {
            let podsResult = await KubernetesOperations.fetchPods(
                client: sshClient,
                context: ctx,
                namespace: allNS ? nil : ns,
                allNamespaces: allNS
            )
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard !Task.isCancelled else { return }
                self.pods = podsResult.pods
                self.unavailableReason = podsResult.unavailableReason
                self.errorMessage = podsResult.errorMessage
                self.isLoading = false
            }
        }
    }

    private func executePodMutation(_ pod: KubernetesPodItem, kind: PodMutationKind) {
        let ctx = activeContextArgument
        isLoading = true

        mutationTask?.cancel()
        mutationTask = Task {
            let result: KubernetesOperationResult
            switch kind {
            case .restart:
                result = await KubernetesOperations.restartPod(
                    client: sshClient,
                    pod: pod.name,
                    namespace: pod.namespace,
                    context: ctx
                )
            case .delete:
                result = await KubernetesOperations.deletePod(
                    client: sshClient,
                    pod: pod.name,
                    namespace: pod.namespace,
                    context: ctx
                )
            }
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard !Task.isCancelled else { return }
                self.isLoading = false
                self.onStatusFeedback?(result.output)
                if result.succeeded {
                    self.refreshPodsOnly()
                }
            }
        }
    }
}

// MARK: - Pod Row View

private struct KubernetesPodRowView: View {
    let pod: KubernetesPodItem
    let onExecShell: (String?) -> Void
    let onViewLogs: () -> Void
    let onRestartPod: () -> Void
    let onDeletePod: () -> Void

    @State private var isHovered = false

    private var phaseColor: Color {
        switch pod.phaseKind {
        case .running:
            return ApexStyle.success
        case .pending, .terminating:
            return ApexStyle.warning
        case .failed:
            return ApexStyle.error
        case .succeeded, .unknown:
            return ApexStyle.secondary
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(pod.name)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(ApexStyle.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if pod.hasMultipleContainers {
                        Text("\(pod.containers.count) 容器")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundColor(ApexStyle.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(ApexStyle.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                            .fixedSize()
                    }
                }
                HStack(spacing: 5) {
                    Text(pod.namespace)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(ApexStyle.secondary)
                        .lineLimit(1)
                    if pod.isInProtectedNamespace {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8.5))
                            .foregroundColor(ApexStyle.secondary)
                            .help("系统保护命名空间")
                    }
                }
            }
            .frame(minWidth: 170, maxWidth: .infinity, alignment: .leading)
            .help("\(pod.namespace)/\(pod.name)")

            HStack(spacing: 5) {
                Circle()
                    .fill(phaseColor)
                    .frame(width: 6, height: 6)
                Text(pod.phase)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(phaseColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(phaseColor.opacity(0.12), in: Capsule())
            .frame(width: 96, alignment: .leading)
            .help(pod.phase)

            Text(pod.ready)
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundColor(ApexStyle.primary)
                .frame(width: 48, alignment: .leading)

            Text("\(pod.restarts)")
                .font(.system(size: 11, weight: pod.restarts > 0 ? .semibold : .regular, design: .monospaced))
                .monospacedDigit()
                .foregroundColor(pod.restarts > 0 ? ApexStyle.warning : ApexStyle.secondary)
                .frame(width: 46, alignment: .trailing)

            Text(pod.nodeName)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(ApexStyle.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 105, alignment: .leading)
                .help(pod.nodeName)

            Text(pod.podIP)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(ApexStyle.secondary)
                .lineLimit(1)
                .frame(width: 104, alignment: .leading)
                .help(pod.podIP)

            Text(pod.age)
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundColor(ApexStyle.secondary)
                .frame(width: 48, alignment: .trailing)

            HStack(spacing: 4) {
                execButton

                ApexIconButton(
                    icon: "doc.text.magnifyingglass",
                    label: "查看 Pod 日志",
                    size: 24,
                    iconSize: 11
                ) {
                    onViewLogs()
                }
                .help("查看与实时跟踪 Pod 日志 (--tail=200)")

                ApexIconButton(
                    icon: "arrow.clockwise",
                    label: "重启 Pod",
                    size: 24,
                    iconSize: 11,
                    tint: ApexStyle.warning
                ) {
                    onRestartPod()
                }
                .disabled(pod.isInProtectedNamespace)
                .help(pod.isInProtectedNamespace ? "系统保护命名空间 (\(pod.namespace)) 禁止重启 Pod" : "重建/重启 Pod")

                ApexIconButton(
                    icon: "trash",
                    label: "删除 Pod",
                    size: 24,
                    iconSize: 10.5,
                    tint: ApexStyle.error
                ) {
                    onDeletePod()
                }
                .disabled(pod.isInProtectedNamespace)
                .help(pod.isInProtectedNamespace ? "系统保护命名空间 (\(pod.namespace)) 禁止删除 Pod" : "删除 Pod")
            }
            .frame(width: 112, alignment: .trailing)
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, 6)
        .background(isHovered ? ApexStyle.primary.opacity(0.04) : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(ApexStyle.hoverTransition) {
                isHovered = hovering
            }
        }
    }

    @ViewBuilder
    private var execButton: some View {
        if pod.hasMultipleContainers {
            Menu {
                ForEach(pod.containers, id: \.self) { containerName in
                    Button("进入容器: \(containerName)") {
                        onExecShell(containerName)
                    }
                }
            } label: {
                Image(systemName: "terminal")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(pod.isRunning ? ApexStyle.accent : ApexStyle.secondary)
                    .frame(width: 24, height: 24)
                    .background(ApexStyle.accent.opacity(pod.isRunning ? 0.12 : 0.05), in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 24, height: 24)
            .disabled(!pod.isRunning)
            .accessibilityLabel("选择容器并进入 Pod 终端")
            .help(pod.isRunning ? "选择容器执行 kubectl exec -it" : "Pod 未运行，无法进入终端")
        } else {
            ApexIconButton(
                icon: "terminal",
                label: "进入 Pod 终端",
                size: 24,
                iconSize: 11,
                tint: ApexStyle.accent
            ) {
                onExecShell(pod.defaultContainer)
            }
            .disabled(!pod.isRunning)
            .help(pod.isRunning ? "打开新标签页执行 kubectl exec -it" : "Pod 未运行，无法进入终端")
        }
    }
}

// MARK: - Live Pod Logs Sheet

/// Modal sheet displaying live/tail Kubernetes Pod logs with container selector, streaming toggle, and keyword filter.
public struct KubernetesPodLogsSheet: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    public let pod: KubernetesPodItem
    public let context: String?
    public let sshClient: SSHSessionProtocol?

    @Environment(\.dismiss) private var dismiss

    @State private var selectedContainer: String
    @State private var rawLogs: String = ""
    @State private var filterText: String = ""
    @State private var isLoading: Bool = false
    @State private var isStreaming: Bool = true
    @State private var showPrevious: Bool = false
    @State private var actionFeedback: String? = nil
    @State private var logTask: Task<Void, Never>? = nil

    public init(
        pod: KubernetesPodItem,
        context: String? = nil,
        sshClient: SSHSessionProtocol?
    ) {
        self.pod = pod
        self.context = context
        self.sshClient = sshClient
        _selectedContainer = State(initialValue: pod.defaultContainer ?? "")
    }

    private var filteredLogLines: String {
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return rawLogs }
        let matched = rawLogs.components(separatedBy: .newlines).filter {
            $0.localizedCaseInsensitiveContains(query)
        }
        return matched.isEmpty ? "（无匹配日志行）" : matched.joined(separator: "\n")
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "doc.plaintext")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(ApexStyle.accent)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Pod 日志 · \(pod.name)")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(ApexStyle.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("命名空间: \(pod.namespace) · 状态: \(pod.phase) · 节点: \(pod.nodeName)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(ApexStyle.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer()

                if isLoading {
                    ApexMiniSpinner(size: 12, lineWidth: 1.6, tint: ApexStyle.accent)
                }

                ApexIconButton(
                    icon: "arrow.clockwise",
                    label: "刷新日志",
                    size: 26,
                    iconSize: 12
                ) {
                    restartLogLoader()
                }
                .help("重新拉取 Pod 日志")

                ApexIconButton(
                    icon: "xmark",
                    label: "关闭",
                    size: 26,
                    iconSize: 11
                ) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, ApexStyle.s4)
            .padding(.vertical, 10)
            .background(ApexStyle.subtleSurface)

            Divider()

            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundColor(ApexStyle.secondary)
                    TextField("过滤日志关键字...", text: $filterText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                    if !filterText.isEmpty {
                        ApexIconButton(
                            icon: "xmark.circle.fill",
                            label: "清空过滤",
                            size: 18,
                            iconSize: 10
                        ) {
                            filterText = ""
                        }
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(ApexStyle.border, lineWidth: 1))
                .frame(maxWidth: 230)

                if pod.hasMultipleContainers {
                    Picker("容器", selection: $selectedContainer) {
                        ForEach(pod.containers, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 145)
                    .onChange(of: selectedContainer) { _, _ in
                        restartLogLoader()
                    }
                }

                Toggle("实时跟踪", isOn: $isStreaming)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                    .onChange(of: isStreaming) { _, _ in
                        restartLogLoader()
                    }

                Toggle("上一次实例", isOn: $showPrevious)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                    .onChange(of: showPrevious) { _, _ in
                        restartLogLoader()
                    }

                Spacer()

                ApexActionButton("复制全部", icon: "doc.on.doc", tint: ApexStyle.secondary, size: .small) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(filteredLogLines, forType: .string)
                    actionFeedback = "已复制日志到剪贴板"
                }
            }
            .padding(.horizontal, ApexStyle.s4)
            .padding(.vertical, 8)
            .background(ApexStyle.surface)

            Divider()

            ScrollView {
                Text(rawLogs.isEmpty ? (isLoading ? "正在拉取 Pod 日志..." : "（暂无日志输出）") : filteredLogLines)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(ApexStyle.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(ApexStyle.s4)
            }
            .background(ApexStyle.subtleSurface.opacity(0.45))

            Divider()

            HStack {
                let footerText = actionFeedback ?? (isStreaming ? "实时跟踪模式 (--tail=200) · 每 2 秒增量刷新" : "单次快照模式 (--tail=200)")
                Text(footerText)
                    .font(.system(size: 11))
                    .foregroundColor(actionFeedback == nil ? ApexStyle.secondary : ApexStyle.accent)
                    .lineLimit(1)
                Spacer()
                ApexActionButton("关闭", tint: ApexStyle.secondary, size: .regular) {
                    dismiss()
                }
            }
            .padding(.horizontal, ApexStyle.s4)
            .padding(.vertical, 10)
            .background(ApexStyle.subtleSurface.opacity(0.6))
        }
        .frame(width: 740, height: 520)
        .background(ApexStyle.surface)
        .onAppear {
            restartLogLoader()
        }
        .onDisappear {
            logTask?.cancel()
            logTask = nil
        }
    }

    private func restartLogLoader() {
        logTask?.cancel()
        let containerArg = selectedContainer.isEmpty ? nil : selectedContainer
        let podName = pod.name
        let namespace = pod.namespace
        let ctx = context
        let previous = showPrevious
        let streaming = isStreaming

        isLoading = true
        logTask = Task {
            if streaming {
                let stream = KubernetesOperations.streamPodLogs(
                    client: sshClient,
                    pod: podName,
                    namespace: namespace,
                    context: ctx,
                    container: containerArg,
                    tail: 200,
                    previous: previous,
                    pollIntervalSeconds: 2.0
                )
                for await result in stream {
                    if Task.isCancelled { break }
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        self.rawLogs = result.output
                        self.isLoading = false
                    }
                }
                if !Task.isCancelled {
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        self.isLoading = false
                    }
                }
            } else {
                let result = await KubernetesOperations.fetchPodLogs(
                    client: sshClient,
                    pod: podName,
                    namespace: namespace,
                    context: ctx,
                    container: containerArg,
                    tail: 200,
                    previous: previous
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.rawLogs = result.output
                    self.isLoading = false
                }
            }
        }
    }
}
