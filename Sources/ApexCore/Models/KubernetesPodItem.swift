import Foundation

/// High-level normalized lifecycle category for a Kubernetes Pod phase or container waiting reason.
public enum KubernetesPodPhaseKind: String, Codable, Sendable, Equatable, Hashable {
    case running
    case pending
    case succeeded
    case failed
    case terminating
    case unknown
}

/// Reason why agentless Kubernetes operations are unavailable on the target host.
public enum KubernetesUnavailableReason: String, Codable, Sendable, Equatable, Hashable {
    case disconnected
    case kubectlNotInstalled
    case noKubeconfig
    case clusterUnreachable
    case permissionDenied
}

/// Summary of a kubeconfig context discovered via `kubectl config get-contexts`.
public struct KubernetesContextSummary: Identifiable, Codable, Sendable, Equatable, Hashable {
    public var id: String { name }
    public let name: String
    public let cluster: String
    public let user: String
    public let namespace: String
    public let isCurrent: Bool

    public init(
        name: String,
        cluster: String = "",
        user: String = "",
        namespace: String = "",
        isCurrent: Bool = false
    ) {
        self.name = name
        self.cluster = cluster
        self.user = user
        self.namespace = namespace
        self.isCurrent = isCurrent
    }
}

/// Represents a Kubernetes Pod discovered via agentless SSH `kubectl` probes.
public struct KubernetesPodItem: Identifiable, Codable, Sendable, Equatable, Hashable {
    public let id: String
    public let name: String
    public let namespace: String
    public let phase: String
    public let ready: String
    public let restarts: Int
    public let nodeName: String
    public let podIP: String
    public let age: String
    public let containers: [String]

    public var isRunning: Bool {
        phaseKind == .running
    }

    public var hasMultipleContainers: Bool {
        containers.count > 1
    }

    public var defaultContainer: String? {
        containers.first
    }

    public var isInProtectedNamespace: Bool {
        KubernetesCommandBuilder.isProtectedSystemNamespace(namespace)
    }

    public var phaseKind: KubernetesPodPhaseKind {
        let lower = phase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "running":
            return .running
        case "succeeded", "completed":
            return .succeeded
        case "terminating":
            return .terminating
        case "pending", "containercreating", "podinitializing":
            return .pending
        case "failed", "error", "crashloopbackoff", "oomkilled", "imagepullbackoff", "errimagepull", "evicted", "createcontainerconfigerror", "runcontainererror":
            return .failed
        default:
            if lower.hasPrefix("init:") {
                return .pending
            }
            if lower.contains("err") || lower.contains("fail") || lower.contains("backoff") || lower.contains("kill") {
                return .failed
            }
            return .unknown
        }
    }

    public init(
        id: String? = nil,
        name: String,
        namespace: String = "default",
        phase: String,
        ready: String = "0/0",
        restarts: Int = 0,
        nodeName: String = "",
        podIP: String = "",
        age: String = "",
        containers: [String] = []
    ) {
        let trimmedNS = namespace.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveNS = trimmedNS.isEmpty ? "default" : trimmedNS
        self.id = id ?? "\(effectiveNS)/\(name)"
        self.name = name
        self.namespace = effectiveNS
        self.phase = phase
        self.ready = ready
        self.restarts = max(0, restarts)
        self.nodeName = nodeName
        self.podIP = podIP
        self.age = age
        self.containers = containers
    }
}

/// Strict allowlist validation, output parsers, and safe `kubectl` command builders.
public enum KubernetesCommandBuilder: Sendable {
    public static let noKubectlSentinel = "---NO-KUBECTL---"
    public static let noKubeconfigSentinel = "---NO-KUBECONFIG---"
    public static let kubectlAvailableSentinel = "---KUBECTL-OK---"
    public static let allNamespacesSentinel = "__all__"

    /// Protected system namespaces where destructive Pod delete/restart operations are blocked.
    public static let protectedSystemNamespaces: Set<String> = [
        "kube-system",
        "kube-public",
        "kube-node-lease"
    ]

    private static let rfc1123LabelRegex = try! NSRegularExpression(
        pattern: "^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$"
    )
    private static let podNameRegex = try! NSRegularExpression(
        pattern: "^[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?$"
    )
    private static let contextNameRegex = try! NSRegularExpression(
        pattern: "^[A-Za-z0-9][A-Za-z0-9._:@/-]{0,255}$"
    )
    private static let shellPathRegex = try! NSRegularExpression(
        pattern: "^/[A-Za-z0-9._/-]{1,127}$"
    )

    // MARK: - Strict Allowlist Validation

    public static func isValidNamespaceName(_ name: String) -> Bool {
        matches(rfc1123LabelRegex, value: name)
    }

    public static func isValidPodName(_ name: String) -> Bool {
        guard !name.contains("..") else { return false }
        return matches(podNameRegex, value: name)
    }

    public static func isValidContainerName(_ name: String) -> Bool {
        matches(rfc1123LabelRegex, value: name)
    }

    public static func isValidContextName(_ name: String) -> Bool {
        guard !name.isEmpty, !name.hasPrefix("-"), !name.contains("..") else { return false }
        return matches(contextNameRegex, value: name)
    }

    public static func isProtectedSystemNamespace(_ namespace: String) -> Bool {
        protectedSystemNamespaces.contains(namespace.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    public static func posixSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func matches(_ regex: NSRegularExpression, value: String) -> Bool {
        guard !value.isEmpty else { return false }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return regex.firstMatch(in: value, options: [], range: range) != nil
    }

    private static func validatedContextFlag(_ context: String?) -> (valid: Bool, flag: String) {
        guard let rawContext = context?.trimmingCharacters(in: .whitespacesAndNewlines), !rawContext.isEmpty else {
            return (true, "")
        }
        guard isValidContextName(rawContext) else {
            return (false, "")
        }
        return (true, " --context \(posixSingleQuoted(rawContext))")
    }

    // MARK: - Probe & Query Command Builders

    /// Probes whether `kubectl` is installed and a kubeconfig/serviceaccount credential source exists.
    public static let discoveryProbeCommand = """
    LC_ALL=C; export LC_ALL
    if ! command -v kubectl >/dev/null 2>&1; then
        echo "\(noKubectlSentinel)"
        exit 0
    fi
    HAS_CFG=0
    if [ -n "${KUBECONFIG:-}" ]; then
        OLD_IFS="$IFS"; IFS=':'
        for p in $KUBECONFIG; do
            [ -n "$p" ] && [ -r "$p" ] && HAS_CFG=1 && break
        done
        IFS="$OLD_IFS"
    elif [ -r "$HOME/.kube/config" ] || [ -r "/var/run/secrets/kubernetes.io/serviceaccount/token" ]; then
        HAS_CFG=1
    fi
    if [ "$HAS_CFG" -eq 0 ]; then
        CTX_CHECK=$(kubectl config get-contexts -o name 2>/dev/null | head -n 1)
        [ -n "$CTX_CHECK" ] && HAS_CFG=1
    fi
    if [ "$HAS_CFG" -eq 0 ]; then
        echo "\(noKubeconfigSentinel)"
        exit 0
    fi
    echo "\(kubectlAvailableSentinel)"
    kubectl version --client 2>/dev/null | head -n 1
    """

    public static func listContextsCommand() -> String {
        "LC_ALL=C; export LC_ALL; kubectl config get-contexts 2>&1"
    }

    public static func listNamespacesCommand(context: String? = nil) -> String? {
        let ctx = validatedContextFlag(context)
        guard ctx.valid else { return nil }
        return "LC_ALL=C; export LC_ALL; kubectl\(ctx.flag) get namespaces -o custom-columns=NAME:.metadata.name --no-headers 2>&1"
    }

    public static func listPodsCommand(
        context: String? = nil,
        namespace: String? = nil,
        allNamespaces: Bool = false
    ) -> String? {
        let ctx = validatedContextFlag(context)
        guard ctx.valid else { return nil }

        let scopeFlag: String
        if allNamespaces {
            scopeFlag = " --all-namespaces"
        } else if let rawNS = namespace?.trimmingCharacters(in: .whitespacesAndNewlines), !rawNS.isEmpty {
            if rawNS == allNamespacesSentinel {
                scopeFlag = " --all-namespaces"
            } else {
                guard isValidNamespaceName(rawNS) else { return nil }
                scopeFlag = " -n \(posixSingleQuoted(rawNS))"
            }
        } else {
            scopeFlag = ""
        }

        let columns = "NAMESPACE:.metadata.namespace,NAME:.metadata.name,PHASE:.status.phase,READY:.status.containerStatuses[*].ready,RESTARTS:.status.containerStatuses[*].restartCount,NODE:.spec.nodeName,IP:.status.podIP,CREATED:.metadata.creationTimestamp,CONTAINERS:.spec.containers[*].name"
        return "LC_ALL=C; export LC_ALL; kubectl\(ctx.flag) get pods\(scopeFlag) -o custom-columns='\(columns)' 2>&1"
    }

    // MARK: - Logs, Exec, Delete & Restart Command Builders

    public static func logsCommand(
        pod: String,
        namespace: String,
        context: String? = nil,
        container: String? = nil,
        tail: Int = 200,
        follow: Bool = false,
        previous: Bool = false,
        sinceSeconds: Int? = nil
    ) -> String? {
        let cleanPod = pod.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNS = namespace.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidPodName(cleanPod), isValidNamespaceName(cleanNS) else { return nil }

        let ctx = validatedContextFlag(context)
        guard ctx.valid else { return nil }

        var containerFlag = ""
        if let rawContainer = container?.trimmingCharacters(in: .whitespacesAndNewlines), !rawContainer.isEmpty {
            guard isValidContainerName(rawContainer) else { return nil }
            containerFlag = " -c \(posixSingleQuoted(rawContainer))"
        }

        let clampedTail = min(max(1, tail), 5000)
        var flags = "--tail=\(clampedTail)"
        if follow {
            flags += " -f"
        }
        if previous {
            flags += " -p"
        }
        if let sinceSeconds, sinceSeconds > 0 {
            flags += " --since=\(min(sinceSeconds, 86_400))s"
        }
        return "kubectl\(ctx.flag) logs \(flags) -n \(posixSingleQuoted(cleanNS)) \(posixSingleQuoted(cleanPod))\(containerFlag) 2>&1"
    }

    public static func execCommand(
        pod: String,
        namespace: String,
        context: String? = nil,
        container: String? = nil,
        shell: String? = nil
    ) -> String? {
        let cleanPod = pod.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNS = namespace.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidPodName(cleanPod), isValidNamespaceName(cleanNS) else { return nil }

        let ctx = validatedContextFlag(context)
        guard ctx.valid else { return nil }

        var containerFlag = ""
        if let rawContainer = container?.trimmingCharacters(in: .whitespacesAndNewlines), !rawContainer.isEmpty {
            guard isValidContainerName(rawContainer) else { return nil }
            containerFlag = " -c \(posixSingleQuoted(rawContainer))"
        }

        let shellCmd: String
        if let rawShell = shell?.trimmingCharacters(in: .whitespacesAndNewlines), !rawShell.isEmpty {
            guard !rawShell.contains(".."), matches(shellPathRegex, value: rawShell) else { return nil }
            shellCmd = posixSingleQuoted(rawShell)
        } else {
            shellCmd = "/bin/sh -c 'command -v bash >/dev/null 2>&1 && exec bash || exec sh'"
        }

        return "kubectl\(ctx.flag) exec -it -n \(posixSingleQuoted(cleanNS)) \(posixSingleQuoted(cleanPod))\(containerFlag) -- \(shellCmd)"
    }

    public static func deletePodCommand(
        pod: String,
        namespace: String,
        context: String? = nil,
        force: Bool = false
    ) -> String? {
        let cleanPod = pod.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNS = namespace.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidPodName(cleanPod), isValidNamespaceName(cleanNS) else { return nil }
        guard !isProtectedSystemNamespace(cleanNS) else { return nil }

        let ctx = validatedContextFlag(context)
        guard ctx.valid else { return nil }

        let forceFlags = force ? " --grace-period=0 --force" : ""
        return "kubectl\(ctx.flag) delete pod -n \(posixSingleQuoted(cleanNS)) \(posixSingleQuoted(cleanPod))\(forceFlags) 2>&1"
    }

    public static func restartPodCommand(
        pod: String,
        namespace: String,
        context: String? = nil
    ) -> String? {
        let cleanPod = pod.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNS = namespace.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidPodName(cleanPod), isValidNamespaceName(cleanNS) else { return nil }
        guard !isProtectedSystemNamespace(cleanNS) else { return nil }

        let ctx = validatedContextFlag(context)
        guard ctx.valid else { return nil }

        return "kubectl\(ctx.flag) delete pod -n \(posixSingleQuoted(cleanNS)) \(posixSingleQuoted(cleanPod)) --wait=false 2>&1"
    }

    // MARK: - Output Parsers

    /// Parses `kubectl config get-contexts` output (both tab-separated and space-aligned formats).
    public static func parseContextsOutput(_ raw: String) -> [KubernetesContextSummary] {
        var contexts: [KubernetesContextSummary] = []
        var seen: Set<String> = []

        for rawLine in raw.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            // Skip header lines
            if trimmed.hasPrefix("CURRENT ") || trimmed.hasPrefix("CURRENT\t") || trimmed.hasPrefix("NAME ") || trimmed.hasPrefix("NAME\t") {
                continue
            }

            if rawLine.contains("\t") {
                let cols = rawLine.split(separator: "\t", omittingEmptySubsequences: false).map {
                    String($0).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                guard cols.count >= 2 else { continue }
                let isCurrent = cols[0] == "*"
                let name = cols[1]
                guard isValidContextName(name), seen.insert(name).inserted else { continue }
                let cluster = cols.count > 2 ? cols[2] : ""
                let user = cols.count > 3 ? cols[3] : ""
                let ns = cols.count > 4 ? cols[4] : ""
                contexts.append(
                    KubernetesContextSummary(
                        name: name,
                        cluster: cluster,
                        user: user,
                        namespace: ns,
                        isCurrent: isCurrent
                    )
                )
                continue
            }

            let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard !tokens.isEmpty else { continue }
            let isCurrent = tokens[0] == "*"
            let offset = isCurrent ? 1 : 0
            guard tokens.count > offset else { continue }
            let name = tokens[offset]
            guard isValidContextName(name), seen.insert(name).inserted else { continue }
            let cluster = tokens.count > offset + 1 ? tokens[offset + 1] : ""
            let user = tokens.count > offset + 2 ? tokens[offset + 2] : ""
            let ns = tokens.count > offset + 3 ? tokens[offset + 3] : ""
            contexts.append(
                KubernetesContextSummary(
                    name: name,
                    cluster: cluster,
                    user: user,
                    namespace: ns,
                    isCurrent: isCurrent
                )
            )
        }

        return contexts
    }

    /// Parses namespace names from `kubectl get namespaces` (custom-columns, table, `-o name`, or jsonpath).
    public static func parseNamespacesOutput(_ raw: String) -> [String] {
        var namespaces: [String] = []
        var seen: Set<String> = []

        for rawLine in raw.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.uppercased().hasPrefix("NAME") && (trimmed.count == 4 || trimmed.dropFirst(4).first?.isWhitespace == true) {
                continue
            }
            // Support space-separated jsonpath (`default kube-system`) and standard table rows (`default Active 10d`)
            let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            if tokens.count >= 2 && ["Active", "Terminating"].contains(tokens[1]) {
                let candidate = normalizeNamespaceToken(tokens[0])
                if isValidNamespaceName(candidate), seen.insert(candidate).inserted {
                    namespaces.append(candidate)
                }
            } else {
                for token in tokens {
                    let candidate = normalizeNamespaceToken(token)
                    if isValidNamespaceName(candidate), seen.insert(candidate).inserted {
                        namespaces.append(candidate)
                    }
                }
            }
        }

        return namespaces
    }

    private static func normalizeNamespaceToken(_ token: String) -> String {
        if token.hasPrefix("namespace/") {
            return String(token.dropFirst("namespace/".count))
        }
        return token
    }

    /// Parses `kubectl get pods` output from tab-separated rows, custom-columns tables, or standard/wide tables.
    public static func parsePodsOutput(
        _ raw: String,
        defaultNamespace: String = "default",
        now: Date = Date()
    ) -> [KubernetesPodItem] {
        let lines = raw.components(separatedBy: .newlines)
        var pods: [KubernetesPodItem] = []
        var headerColumns: [String]? = nil

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("No resources found") || trimmed.hasPrefix("error:") || trimmed.hasPrefix("Error ") {
                continue
            }

            if rawLine.contains("\t") {
                let cols = rawLine.split(separator: "\t", omittingEmptySubsequences: false).map {
                    String($0).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if isPodHeaderRow(cols) {
                    headerColumns = cols.map { $0.uppercased() }
                    continue
                }
                if let pod = parseTabPodColumns(cols, headers: headerColumns, defaultNamespace: defaultNamespace, now: now) {
                    pods.append(pod)
                }
                continue
            }

            let cols = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            if isPodHeaderRow(cols) {
                headerColumns = normalizeHeaderColumns(cols)
                continue
            }
            if let pod = parseWhitespacePodColumns(cols, headers: headerColumns, defaultNamespace: defaultNamespace, now: now) {
                pods.append(pod)
            }
        }

        return pods
    }

    private static func isPodHeaderRow(_ cols: [String]) -> Bool {
        guard let first = cols.first?.uppercased() else { return false }
        return first == "NAMESPACE" || first == "NAME"
    }

    private static func normalizeHeaderColumns(_ cols: [String]) -> [String] {
        // Merge "NOMINATED NODE" / "READINESS GATES" if present in `-o wide`, though we only inspect known indices.
        cols.map { $0.uppercased() }
    }

    private static func parseTabPodColumns(
        _ cols: [String],
        headers: [String]?,
        defaultNamespace: String,
        now: Date
    ) -> KubernetesPodItem? {
        if let headers, headers.count == cols.count {
            return buildPodFromMappedColumns(cols, headers: headers, defaultNamespace: defaultNamespace, now: now)
        }

        // Default tab-separated layouts:
        // 9 cols: ns, name, phase, ready, restarts, node, ip, age/created, containers
        // 8 cols: ns, name, phase, ready, restarts, node, ip, age/created
        // 7 cols: name, phase, ready, restarts, node, ip, age/created
        // 6 cols: name, phase, ready, restarts, node, age/created
        switch cols.count {
        case 9...:
            return buildPodItem(
                namespace: cols[0],
                name: cols[1],
                phase: cols[2],
                readyRaw: cols[3],
                restartsRaw: cols[4],
                nodeRaw: cols[5],
                ipRaw: cols[6],
                ageRaw: cols[7],
                containersRaw: cols[8],
                defaultNamespace: defaultNamespace,
                now: now
            )
        case 8:
            return buildPodItem(
                namespace: cols[0],
                name: cols[1],
                phase: cols[2],
                readyRaw: cols[3],
                restartsRaw: cols[4],
                nodeRaw: cols[5],
                ipRaw: cols[6],
                ageRaw: cols[7],
                containersRaw: "",
                defaultNamespace: defaultNamespace,
                now: now
            )
        case 7:
            return buildPodItem(
                namespace: defaultNamespace,
                name: cols[0],
                phase: cols[1],
                readyRaw: cols[2],
                restartsRaw: cols[3],
                nodeRaw: cols[4],
                ipRaw: cols[5],
                ageRaw: cols[6],
                containersRaw: "",
                defaultNamespace: defaultNamespace,
                now: now
            )
        case 6:
            return buildPodItem(
                namespace: defaultNamespace,
                name: cols[0],
                phase: cols[1],
                readyRaw: cols[2],
                restartsRaw: cols[3],
                nodeRaw: cols[4],
                ipRaw: "",
                ageRaw: cols[5],
                containersRaw: "",
                defaultNamespace: defaultNamespace,
                now: now
            )
        default:
            return nil
        }
    }

    private static func parseWhitespacePodColumns(
        _ cols: [String],
        headers: [String]?,
        defaultNamespace: String,
        now: Date
    ) -> KubernetesPodItem? {
        if let headers {
            // Note: standard `kubectl get pods` restarts column can contain `"2 (10m ago)"` which splits into 3 tokens!
            // Collapse parenthesized restart suffix like `"(10m"` `"ago)"` before column mapping.
            let collapsed = collapseParenthesizedTokens(cols)
            if collapsed.count >= min(headers.count, 5) {
                return buildPodFromMappedColumns(collapsed, headers: headers, defaultNamespace: defaultNamespace, now: now)
            }
        }

        let collapsed = collapseParenthesizedTokens(cols)
        if collapsed.count >= 8 {
            // Standard `kubectl get pods --all-namespaces` or `-o wide` without header
            // Check if col[2] looks like `1/1` (all-namespaces: NS NAME READY STATUS RESTARTS AGE [IP NODE])
            if collapsed[2].contains("/") && isValidNamespaceName(collapsed[0]) && isValidPodName(collapsed[1]) {
                return buildPodItem(
                    namespace: collapsed[0],
                    name: collapsed[1],
                    phase: collapsed[3],
                    readyRaw: collapsed[2],
                    restartsRaw: collapsed[4],
                    nodeRaw: collapsed.count > 7 ? collapsed[7] : "",
                    ipRaw: collapsed.count > 6 ? collapsed[6] : "",
                    ageRaw: collapsed[5],
                    containersRaw: "",
                    defaultNamespace: defaultNamespace,
                    now: now
                )
            }
        }

        // Standard `kubectl get pods` without header: NAME READY STATUS RESTARTS AGE [IP NODE]
        if collapsed.count >= 5 && isValidPodName(collapsed[0]) && collapsed[1].contains("/") {
            return buildPodItem(
                namespace: defaultNamespace,
                name: collapsed[0],
                phase: collapsed[2],
                readyRaw: collapsed[1],
                restartsRaw: collapsed[3],
                nodeRaw: collapsed.count > 6 ? collapsed[6] : "",
                ipRaw: collapsed.count > 5 ? collapsed[5] : "",
                ageRaw: collapsed[4],
                containersRaw: "",
                defaultNamespace: defaultNamespace,
                now: now
            )
        }

        return nil
    }

    private static func collapseParenthesizedTokens(_ tokens: [String]) -> [String] {
        var result: [String] = []
        var parenBuffer: String? = nil

        for token in tokens {
            if let existing = parenBuffer {
                let updated = existing + " " + token
                if token.hasSuffix(")") {
                    if !result.isEmpty {
                        result[result.count - 1] += " " + updated
                    } else {
                        result.append(updated)
                    }
                    parenBuffer = nil
                } else {
                    parenBuffer = updated
                }
            } else if token.hasPrefix("(") && !token.hasSuffix(")") {
                parenBuffer = token
            } else if token.hasPrefix("(") && token.hasSuffix(")") && !result.isEmpty {
                result[result.count - 1] += " " + token
            } else {
                result.append(token)
            }
        }
        return result
    }

    private static func buildPodFromMappedColumns(
        _ cols: [String],
        headers: [String],
        defaultNamespace: String,
        now: Date
    ) -> KubernetesPodItem? {
        func value(for aliases: [String]) -> String {
            for alias in aliases {
                if let idx = headers.firstIndex(of: alias), idx < cols.count {
                    return cols[idx]
                }
            }
            return ""
        }

        let ns = value(for: ["NAMESPACE", "NS"])
        let name = value(for: ["NAME", "POD"])
        let phase = value(for: ["PHASE", "STATUS"])
        let ready = value(for: ["READY"])
        let restarts = value(for: ["RESTARTS", "RESTART"])
        let node = value(for: ["NODE"])
        let ip = value(for: ["IP", "PODIP"])
        let age = value(for: ["AGE", "CREATED"])
        let containers = value(for: ["CONTAINERS", "CONTAINER"])

        return buildPodItem(
            namespace: ns.isEmpty ? defaultNamespace : ns,
            name: name,
            phase: phase,
            readyRaw: ready,
            restartsRaw: restarts,
            nodeRaw: node,
            ipRaw: ip,
            ageRaw: age,
            containersRaw: containers,
            defaultNamespace: defaultNamespace,
            now: now
        )
    }

    private static func buildPodItem(
        namespace: String,
        name: String,
        phase: String,
        readyRaw: String,
        restartsRaw: String,
        nodeRaw: String,
        ipRaw: String,
        ageRaw: String,
        containersRaw: String,
        defaultNamespace: String,
        now: Date
    ) -> KubernetesPodItem? {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidPodName(cleanName) else { return nil }

        let rawNS = cleanNone(namespace)
        let effectiveNS = rawNS.isEmpty ? defaultNamespace : rawNS
        guard isValidNamespaceName(effectiveNS) else { return nil }

        let containerList = parseContainerList(containersRaw)
        let readyText = formatReady(readyRaw, expectedCount: containerList.count)
        let restartCount = parseRestarts(restartsRaw)
        let phaseText = cleanNone(phase)
        let nodeText = cleanNone(nodeRaw)
        let ipText = cleanNone(ipRaw)
        let ageText = formatAge(cleanNone(ageRaw), now: now)

        return KubernetesPodItem(
            name: cleanName,
            namespace: effectiveNS,
            phase: phaseText.isEmpty ? "Unknown" : phaseText,
            ready: readyText,
            restarts: restartCount,
            nodeName: nodeText.isEmpty ? "—" : nodeText,
            podIP: ipText.isEmpty ? "—" : ipText,
            age: ageText.isEmpty ? "—" : ageText,
            containers: containerList
        )
    }

    private static func cleanNone(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "<none>" ? "" : trimmed
    }

    private static func parseContainerList(_ raw: String) -> [String] {
        let clean = cleanNone(raw)
        guard !clean.isEmpty else { return [] }
        return clean
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { isValidContainerName($0) }
    }

    private static func formatReady(_ raw: String, expectedCount: Int) -> String {
        let clean = cleanNone(raw)
        if clean.contains("/") {
            return clean
        }
        if clean.isEmpty {
            return expectedCount > 0 ? "0/\(expectedCount)" : "0/0"
        }
        let boolParts = clean.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        if !boolParts.isEmpty && boolParts.allSatisfy({ $0 == "true" || $0 == "false" }) {
            let readyCount = boolParts.filter { $0 == "true" }.count
            let total = max(expectedCount, boolParts.count)
            return "\(readyCount)/\(total)"
        }
        return clean
    }

    private static func parseRestarts(_ raw: String) -> Int {
        let clean = cleanNone(raw)
        guard !clean.isEmpty else { return 0 }
        if clean.contains(",") {
            return clean
                .split(separator: ",")
                .compactMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                .reduce(0, +)
        }
        let firstToken = clean.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? clean
        return Int(firstToken) ?? 0
    }

    private final class LockedISO8601DateParser: @unchecked Sendable {
        private let lock = NSLock()
        private let fractional: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
        private let basic: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return formatter
        }()

        func parse(_ raw: String) -> Date? {
            lock.lock()
            defer { lock.unlock() }
            return fractional.date(from: raw) ?? basic.date(from: raw)
        }
    }

    private static let isoDateParser = LockedISO8601DateParser()

    private static func parseISO8601Date(_ raw: String) -> Date? {
        isoDateParser.parse(raw)
    }

    private static func formatAge(_ raw: String, now: Date) -> String {
        guard !raw.isEmpty else { return "" }
        guard let tIndex = raw.firstIndex(of: "T") else {
            return raw
        }
        let timePart = raw[raw.index(after: tIndex)...]
        guard timePart.hasSuffix("Z") || timePart.hasSuffix("z") || timePart.contains("+") || timePart.contains("-") else {
            return raw
        }
        guard let created = parseISO8601Date(raw) else { return raw }
        let seconds = max(0, Int(now.timeIntervalSince(created)))
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 48 { return "\(hours)h" }
        let days = hours / 24
        return "\(days)d"
    }
}
