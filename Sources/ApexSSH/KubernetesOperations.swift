import Foundation
import ApexCore

/// Result of probing `kubectl` availability and initial cluster contexts/namespaces on a remote host.
public struct KubernetesDiscoveryResult: Sendable, Equatable {
    public let isAvailable: Bool
    public let unavailableReason: KubernetesUnavailableReason?
    public let message: String?
    public let clientVersion: String?
    public let contexts: [KubernetesContextSummary]
    public let namespaces: [String]

    public init(
        isAvailable: Bool,
        unavailableReason: KubernetesUnavailableReason? = nil,
        message: String? = nil,
        clientVersion: String? = nil,
        contexts: [KubernetesContextSummary] = [],
        namespaces: [String] = []
    ) {
        self.isAvailable = isAvailable
        self.unavailableReason = unavailableReason
        self.message = message
        self.clientVersion = clientVersion
        self.contexts = contexts
        self.namespaces = namespaces
    }
}

/// Result of a pod log fetch or pod lifecycle mutation (`delete` / `restart`).
public struct KubernetesOperationResult: Sendable, Equatable {
    public let succeeded: Bool
    public let output: String
    public let blockedByGuardrail: Bool

    public init(succeeded: Bool, output: String, blockedByGuardrail: Bool = false) {
        self.succeeded = succeeded
        self.output = output
        self.blockedByGuardrail = blockedByGuardrail
    }
}

/// Result of listing Kubernetes pods over an SSH session.
public struct KubernetesPodsResult: Sendable, Equatable {
    public let pods: [KubernetesPodItem]
    public let unavailableReason: KubernetesUnavailableReason?
    public let errorMessage: String?

    public init(
        pods: [KubernetesPodItem],
        unavailableReason: KubernetesUnavailableReason? = nil,
        errorMessage: String? = nil
    ) {
        self.pods = pods
        self.unavailableReason = unavailableReason
        self.errorMessage = errorMessage
    }
}

/// Agentless Kubernetes Pod & cluster discovery operations executed over `SSHSessionProtocol`.
public enum KubernetesOperations: Sendable {

    // MARK: - Discovery

    public static func discover(
        client: SSHSessionProtocol?,
        context: String? = nil
    ) async -> KubernetesDiscoveryResult {
        guard let client, client.isConnected else {
            return KubernetesDiscoveryResult(
                isAvailable: false,
                unavailableReason: .disconnected,
                message: "当前未连接到远程主机"
            )
        }

        do {
            let probe = try await client.executeCommandWithResult(KubernetesCommandBuilder.discoveryProbeCommand)
            let combined = mergedOutput(probe)

            if combined.contains(KubernetesCommandBuilder.noKubectlSentinel)
                || isKubectlMissingText(combined) {
                return KubernetesDiscoveryResult(
                    isAvailable: false,
                    unavailableReason: .kubectlNotInstalled,
                    message: "未在远端检测到 kubectl"
                )
            }

            if combined.contains(KubernetesCommandBuilder.noKubeconfigSentinel)
                || isMissingKubeconfigText(combined) {
                return KubernetesDiscoveryResult(
                    isAvailable: false,
                    unavailableReason: .noKubeconfig,
                    message: "未检测到可用的 kubeconfig 配置"
                )
            }

            let clientVersion = extractClientVersion(from: probe.stdout)

            async let contextsTask = fetchContexts(client: client)
            let contextsResult = await contextsTask
            let effectiveContext = context ?? contextsResult.contexts.first(where: { $0.isCurrent })?.name

            let namespacesResult = await fetchNamespaces(client: client, context: effectiveContext)

            if let nsErr = namespacesResult.errorMessage, isMissingKubeconfigText(nsErr) {
                return KubernetesDiscoveryResult(
                    isAvailable: false,
                    unavailableReason: .noKubeconfig,
                    message: "未检测到可用的 kubeconfig 配置",
                    clientVersion: clientVersion,
                    contexts: contextsResult.contexts
                )
            }

            return KubernetesDiscoveryResult(
                isAvailable: true,
                unavailableReason: nil,
                message: namespacesResult.errorMessage,
                clientVersion: clientVersion,
                contexts: contextsResult.contexts,
                namespaces: namespacesResult.namespaces
            )
        } catch {
            return KubernetesDiscoveryResult(
                isAvailable: false,
                unavailableReason: .clusterUnreachable,
                message: "探测 kubectl 失败: \(error.localizedDescription)"
            )
        }
    }

    // MARK: - Contexts & Namespaces

    public static func fetchContexts(
        client: SSHSessionProtocol?
    ) async -> (contexts: [KubernetesContextSummary], errorMessage: String?) {
        guard let client, client.isConnected else {
            return ([], "当前未连接到远程主机")
        }

        do {
            let res = try await client.executeCommandWithResult(KubernetesCommandBuilder.listContextsCommand())
            let combined = mergedOutput(res)
            if isKubectlMissingText(combined) || isMissingKubeconfigText(combined) {
                return ([], nil)
            }
            let contexts = KubernetesCommandBuilder.parseContextsOutput(res.stdout)
            if contexts.isEmpty && res.exitCode != 0 && !combined.isEmpty {
                return ([], combined)
            }
            return (contexts, nil)
        } catch {
            return ([], "获取 kubeconfig 上下文失败: \(error.localizedDescription)")
        }
    }

    public static func fetchNamespaces(
        client: SSHSessionProtocol?,
        context: String? = nil
    ) async -> (namespaces: [String], errorMessage: String?) {
        guard let client, client.isConnected else {
            return ([], "当前未连接到远程主机")
        }
        guard let cmd = KubernetesCommandBuilder.listNamespacesCommand(context: context) else {
            return ([], "无效的上下文名称，已阻止不安全的命令执行")
        }

        do {
            let res = try await client.executeCommandWithResult(cmd)
            let combined = mergedOutput(res)
            if res.exitCode != 0 {
                return ([], combined.isEmpty ? "获取命名空间失败 (退出码 \(res.exitCode))" : combined)
            }
            let namespaces = KubernetesCommandBuilder.parseNamespacesOutput(res.stdout)
            return (namespaces, nil)
        } catch {
            return ([], "获取命名空间失败: \(error.localizedDescription)")
        }
    }

    // MARK: - Pod Listing

    public static func fetchPods(
        client: SSHSessionProtocol?,
        context: String? = nil,
        namespace: String? = nil,
        allNamespaces: Bool = false
    ) async -> KubernetesPodsResult {
        guard let client, client.isConnected else {
            return KubernetesPodsResult(
                pods: [],
                unavailableReason: .disconnected,
                errorMessage: "当前未连接到远程主机"
            )
        }

        guard let cmd = KubernetesCommandBuilder.listPodsCommand(
            context: context,
            namespace: namespace,
            allNamespaces: allNamespaces
        ) else {
            return KubernetesPodsResult(
                pods: [],
                errorMessage: "命名空间或上下文名称非法，已阻止命令执行"
            )
        }

        do {
            let res = try await client.executeCommandWithResult(cmd)
            let combined = mergedOutput(res)

            if isKubectlMissingText(combined) {
                return KubernetesPodsResult(
                    pods: [],
                    unavailableReason: .kubectlNotInstalled,
                    errorMessage: "未在远端检测到 kubectl"
                )
            }
            if isMissingKubeconfigText(combined) {
                return KubernetesPodsResult(
                    pods: [],
                    unavailableReason: .noKubeconfig,
                    errorMessage: "未检测到可用的 kubeconfig 配置"
                )
            }

            let fallbackNS = (namespace?.isEmpty == false && namespace != KubernetesCommandBuilder.allNamespacesSentinel)
                ? namespace!
                : "default"
            let pods = KubernetesCommandBuilder.parsePodsOutput(res.stdout, defaultNamespace: fallbackNS)

            if pods.isEmpty && res.exitCode != 0 {
                let reason = classifyErrorReason(combined)
                return KubernetesPodsResult(
                    pods: [],
                    unavailableReason: reason,
                    errorMessage: combined.isEmpty ? "获取 Pod 列表失败 (退出码 \(res.exitCode))" : combined
                )
            }

            return KubernetesPodsResult(pods: pods)
        } catch {
            return KubernetesPodsResult(
                pods: [],
                unavailableReason: .clusterUnreachable,
                errorMessage: "获取 Pod 列表失败: \(error.localizedDescription)"
            )
        }
    }

    // MARK: - Pod Logs (Fetch & Live Streaming)

    public static func fetchPodLogs(
        client: SSHSessionProtocol?,
        pod: String,
        namespace: String,
        context: String? = nil,
        container: String? = nil,
        tail: Int = 200,
        previous: Bool = false,
        sinceSeconds: Int? = nil
    ) async -> KubernetesOperationResult {
        guard let client, client.isConnected else {
            return KubernetesOperationResult(succeeded: false, output: "当前处于离线状态或会话未连接。")
        }

        guard let cmd = KubernetesCommandBuilder.logsCommand(
            pod: pod,
            namespace: namespace,
            context: context,
            container: container,
            tail: tail,
            follow: false,
            previous: previous,
            sinceSeconds: sinceSeconds
        ) else {
            return KubernetesOperationResult(
                succeeded: false,
                output: "Pod / 命名空间 / 容器名包含非法字符，已阻止命令执行。"
            )
        }

        do {
            let res = try await client.executeCommandWithResult(cmd)
            let combined = mergedOutput(res)
            if res.exitCode == 0 {
                return KubernetesOperationResult(succeeded: true, output: combined)
            }
            let message = combined.isEmpty ? "拉取 Pod 日志失败 (退出码 \(res.exitCode))" : combined
            return KubernetesOperationResult(succeeded: false, output: message)
        } catch {
            return KubernetesOperationResult(succeeded: false, output: "拉取 Pod 日志失败: \(error.localizedDescription)")
        }
    }

    /// Streams live Pod log snapshots over `SSHSessionProtocol` until the consuming task cancels or disconnects.
    public static func streamPodLogs(
        client: SSHSessionProtocol?,
        pod: String,
        namespace: String,
        context: String? = nil,
        container: String? = nil,
        tail: Int = 200,
        previous: Bool = false,
        pollIntervalSeconds: Double = 2.0
    ) -> AsyncStream<KubernetesOperationResult> {
        let intervalNs = UInt64(max(0.5, min(pollIntervalSeconds, 30.0)) * 1_000_000_000)

        return AsyncStream { continuation in
            let task = Task {
                var lastResult: KubernetesOperationResult?

                while !Task.isCancelled {
                    let current = await fetchPodLogs(
                        client: client,
                        pod: pod,
                        namespace: namespace,
                        context: context,
                        container: container,
                        tail: tail,
                        previous: previous
                    )
                    if Task.isCancelled { break }

                    if lastResult == nil || lastResult != current {
                        lastResult = current
                        continuation.yield(current)
                    }

                    guard let client, client.isConnected else { break }
                    do {
                        try await Task.sleep(nanoseconds: intervalNs)
                    } catch {
                        break
                    }
                }
                continuation.finish()
            }

            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }

    // MARK: - Safe Delete & Restart

    public static func deletePod(
        client: SSHSessionProtocol?,
        pod: String,
        namespace: String,
        context: String? = nil,
        force: Bool = false
    ) async -> KubernetesOperationResult {
        if KubernetesCommandBuilder.isProtectedSystemNamespace(namespace) {
            return KubernetesOperationResult(
                succeeded: false,
                output: "系统保护命名空间 (\(namespace)) 禁止删除 Pod。",
                blockedByGuardrail: true
            )
        }

        guard let client, client.isConnected else {
            return KubernetesOperationResult(succeeded: false, output: "会话未连接，无法删除 Pod。")
        }

        guard let cmd = KubernetesCommandBuilder.deletePodCommand(
            pod: pod,
            namespace: namespace,
            context: context,
            force: force
        ) else {
            return KubernetesOperationResult(
                succeeded: false,
                output: "Pod 或命名空间名称非法，已阻止命令执行。"
            )
        }

        return await executeMutation(client: client, command: cmd, defaultSuccess: "已删除 Pod \(namespace)/\(pod)")
    }

    public static func restartPod(
        client: SSHSessionProtocol?,
        pod: String,
        namespace: String,
        context: String? = nil
    ) async -> KubernetesOperationResult {
        if KubernetesCommandBuilder.isProtectedSystemNamespace(namespace) {
            return KubernetesOperationResult(
                succeeded: false,
                output: "系统保护命名空间 (\(namespace)) 禁止重启 Pod。",
                blockedByGuardrail: true
            )
        }

        guard let client, client.isConnected else {
            return KubernetesOperationResult(succeeded: false, output: "会话未连接，无法重启 Pod。")
        }

        guard let cmd = KubernetesCommandBuilder.restartPodCommand(
            pod: pod,
            namespace: namespace,
            context: context
        ) else {
            return KubernetesOperationResult(
                succeeded: false,
                output: "Pod 或命名空间名称非法，已阻止命令执行。"
            )
        }

        return await executeMutation(client: client, command: cmd, defaultSuccess: "已触发重建 Pod \(namespace)/\(pod)")
    }

    // MARK: - Helpers

    private static func executeMutation(
        client: SSHSessionProtocol,
        command: String,
        defaultSuccess: String
    ) async -> KubernetesOperationResult {
        do {
            let res = try await client.executeCommandWithResult(command)
            let combined = mergedOutput(res)
            if res.exitCode == 0 {
                return KubernetesOperationResult(
                    succeeded: true,
                    output: combined.isEmpty ? defaultSuccess : combined
                )
            }
            return KubernetesOperationResult(
                succeeded: false,
                output: combined.isEmpty ? "操作失败 (退出码 \(res.exitCode))" : combined
            )
        } catch {
            return KubernetesOperationResult(succeeded: false, output: "操作失败: \(error.localizedDescription)")
        }
    }

    private static func mergedOutput(_ result: SSHCommandResult) -> String {
        [result.stdout, result.stderr]
            .map { $0.trimmingCharacters(in: .newlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private static func extractClientVersion(from stdout: String) -> String? {
        for line in stdout.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == KubernetesCommandBuilder.kubectlAvailableSentinel {
                continue
            }
            return trimmed
        }
        return nil
    }

    private static func isKubectlMissingText(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("kubectl: command not found")
            || lower.contains("kubectl: not found")
            || lower.contains("command not found: kubectl")
    }

    private static func isMissingKubeconfigText(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("no configuration has been provided")
            || lower.contains("invalid configuration")
            || lower.contains("kubeconfig") && lower.contains("no such file")
    }

    private static func classifyErrorReason(_ text: String) -> KubernetesUnavailableReason? {
        let lower = text.lowercased()
        if lower.contains("forbidden") || lower.contains("unauthorized") || lower.contains("permission denied") {
            return .permissionDenied
        }
        if lower.contains("connection refused") || lower.contains("unable to connect to the server") || lower.contains("timed out") {
            return .clusterUnreachable
        }
        return nil
    }
}
