import Foundation
import Darwin

/// Planned local SSH port forwarding (`-L`) mapping for a remote listening socket.
public struct QuickPortForwardPlan: Sendable, Equatable {
    public let tunnel: SSHTunnel
    public let isExistingTunnel: Bool
    public let localBindHost: String
    public let localBindPort: Int
    public let remoteTargetHost: String
    public let remoteTargetPort: Int
    public let isWebFriendly: Bool
    public let browserURL: URL?

    public init(
        tunnel: SSHTunnel,
        isExistingTunnel: Bool,
        localBindHost: String,
        localBindPort: Int,
        remoteTargetHost: String,
        remoteTargetPort: Int,
        isWebFriendly: Bool,
        browserURL: URL?
    ) {
        self.tunnel = tunnel
        self.isExistingTunnel = isExistingTunnel
        self.localBindHost = localBindHost
        self.localBindPort = localBindPort
        self.remoteTargetHost = remoteTargetHost
        self.remoteTargetPort = remoteTargetPort
        self.isWebFriendly = isWebFriendly
        self.browserURL = browserURL
    }

    public var localEndpointDisplay: String {
        if localBindHost.contains(":") && !localBindHost.hasPrefix("[") {
            return "[\(localBindHost)]:\(localBindPort)"
        }
        return "\(localBindHost):\(localBindPort)"
    }
}

/// VS Code Remote / WindTerm-style planner turning remote listening TCP ports into
/// collision-free local SSH `-L` forwards with duplicate detection and safe browser URLs.
public enum QuickPortForwardPlanner: Sendable {
    public typealias LocalPortAvailabilityChecker = @Sendable (_ host: String, _ port: Int) -> Bool

    public static let webFriendlyPorts: Set<Int> = [
        80, 443, 3000, 3001, 4000, 4200, 5000, 5173, 5174,
        8000, 8080, 8081, 8443, 8888, 9000, 9090
    ]

    public static let httpsRemotePorts: Set<Int> = [443, 8443]

    public static let webFriendlyProcessKeywords: [String] = [
        "nginx", "node", "vite", "python", "caddy", "traefik", "grafana", "prometheus"
    ]

    /// Only TCP sockets can be forwarded with OpenSSH `-L`.
    public static func supportsLocalForwarding(proto: String) -> Bool {
        proto.trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .hasPrefix("TCP")
    }

    /// True when a remote bind address represents a wildcard interface (`*`, `0.0.0.0`, `::`, `[::]`).
    public static func isWildcardBindAddress(_ rawBindAddress: String) -> Bool {
        var cleaned = rawBindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("[") && cleaned.hasSuffix("]") && cleaned.count >= 2 {
            cleaned = String(cleaned.dropFirst().dropLast())
        }
        if let pct = cleaned.firstIndex(of: "%") {
            cleaned = String(cleaned[..<pct])
        }
        let lower = cleaned.lowercased()
        return lower.isEmpty
            || lower == "*"
            || lower == "0.0.0.0"
            || lower == "::"
            || lower == "::ffff:0.0.0.0"
            || lower == "0.0.0.0/0"
            || lower == "::/0"
    }

    /// Normalizes a remote listening bind address into a valid SSH `-L` target host.
    /// Wildcards (`*`, `0.0.0.0`, `::`, `[::]`) map to `127.0.0.1`; explicit loopback or interface IPs are preserved cleanly.
    public static func normalizeRemoteTargetHost(_ rawBindAddress: String) -> String {
        var cleaned = rawBindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("[") && cleaned.hasSuffix("]") && cleaned.count >= 2 {
            cleaned = String(cleaned.dropFirst().dropLast())
        }
        if let pct = cleaned.firstIndex(of: "%") {
            cleaned = String(cleaned[..<pct])
        }
        if isWildcardBindAddress(cleaned) {
            return "127.0.0.1"
        }
        return cleaned
    }

    /// Non-blocking POSIX `socket` + `bind` check on `127.0.0.1` (or given loopback literal).
    public static func isLocalPortAvailable(host: String = "127.0.0.1", port: Int) -> Bool {
        SSHTunnelManager.checkLocalPortAvailability(host: host, port: port).available
    }

    /// Identifies common HTTP/HTTPS web ports and web server / dev-server processes.
    public static func isWebFriendly(remotePort: Int, processName: String = "") -> Bool {
        if webFriendlyPorts.contains(remotePort) {
            return true
        }
        let trimmed = processName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let baseName = (trimmed as NSString).lastPathComponent.lowercased()
        guard !baseName.isEmpty else { return false }
        return webFriendlyProcessKeywords.contains { keyword in
            baseName.contains(keyword)
        }
    }

    /// Generates a safe `http://127.0.0.1:<localPort>` (or `https://` for `443`/`8443`) browser URL when web-friendly.
    public static func browserURL(
        localHost: String = "127.0.0.1",
        localPort: Int,
        remotePort: Int,
        processName: String = ""
    ) -> URL? {
        guard (1...65535).contains(localPort),
              isWebFriendly(remotePort: remotePort, processName: processName) else {
            return nil
        }
        let scheme = httpsRemotePorts.contains(remotePort) ? "https" : "http"
        var cleanHost = localHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanHost.hasPrefix("[") && cleanHost.hasSuffix("]") && cleanHost.count >= 2 {
            cleanHost = String(cleanHost.dropFirst().dropLast())
        }
        if cleanHost == "::1" {
            return URL(string: "\(scheme)://[::1]:\(localPort)")
        }
        return URL(string: "\(scheme)://127.0.0.1:\(localPort)")
    }

    /// Formats the local endpoint badge shown in UI (`127.0.0.1:<bindPort>`).
    public static func formatLocalEndpointBadge(for tunnel: SSHTunnel) -> String {
        var cleanHost = tunnel.bindHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanHost.hasPrefix("[") && cleanHost.hasSuffix("]") && cleanHost.count >= 2 {
            cleanHost = String(cleanHost.dropFirst().dropLast())
        }
        let lower = cleanHost.lowercased()
        if lower.isEmpty || lower == "localhost" || lower == "0.0.0.0" || lower == "*" || lower == "::" {
            return "127.0.0.1:\(tunnel.bindPort)"
        }
        if cleanHost.contains(":") {
            return "[\(cleanHost)]:\(tunnel.bindPort)"
        }
        return "\(cleanHost):\(tunnel.bindPort)"
    }

    /// Finds an existing `-L` tunnel in `SSHTunnelManager` targeting the same session and remote port/endpoint.
    public static func findMatchingTunnel(
        sessionId: UUID,
        remoteBindAddress: String,
        remotePort: Int,
        existingTunnels: [SSHTunnel],
        activeStates: [UUID: SSHTunnelState] = [:]
    ) -> SSHTunnel? {
        let wildcard = isWildcardBindAddress(remoteBindAddress)
        let normalizedRequested = canonicalLoopback(normalizeRemoteTargetHost(remoteBindAddress))

        let matches = existingTunnels.filter { tunnel in
            guard tunnel.type == .local,
                  tunnel.sessionId == sessionId,
                  tunnel.targetPort == remotePort else {
                return false
            }
            let normalizedExisting = canonicalLoopback(normalizeRemoteTargetHost(tunnel.targetHost))
            if normalizedExisting == normalizedRequested {
                return true
            }
            if wildcard && (normalizedExisting == "127.0.0.1" || normalizedExisting == "::1") {
                return true
            }
            return false
        }

        guard !matches.isEmpty else { return nil }
        if let active = matches.first(where: { activeStates[$0.id]?.isRunning == true }) {
            return active
        }
        if let starting = matches.first(where: { activeStates[$0.id] == .starting }) {
            return starting
        }
        return matches.first
    }

    /// Selects an optimal local bind port on `127.0.0.1`:
    /// - Uses `remotePort` if `remotePort >= 1024` and free in both `existingTunnels` and OS local TCP listeners;
    /// - Otherwise deterministically allocates `remotePort + 10000` (or next available free port in `10000...60000`).
    public static func selectLocalBindPort(
        sessionId: UUID,
        remotePort: Int,
        existingTunnels: [SSHTunnel],
        isPortAvailable: LocalPortAvailabilityChecker = { host, port in
            isLocalPortAvailable(host: host, port: port)
        }
    ) -> Int {
        let clampedTarget = min(max(remotePort, 1), 65535)

        func isCandidateFree(_ candidatePort: Int) -> Bool {
            guard (1024...65535).contains(candidatePort) else { return false }
            let probe = SSHTunnel(
                name: "probe-\(candidatePort)",
                type: .local,
                sessionId: sessionId,
                bindHost: "127.0.0.1",
                bindPort: candidatePort,
                targetHost: "127.0.0.1",
                targetPort: clampedTarget
            )
            if existingTunnels.contains(where: { SSHTunnelManager.hasPortConflict(probe, existing: $0) }) {
                return false
            }
            return isPortAvailable("127.0.0.1", candidatePort)
        }

        if (1024...65535).contains(remotePort), isCandidateFree(remotePort) {
            return remotePort
        }

        let offsetStart: Int
        if remotePort >= 1 && remotePort + 10_000 <= 60_000 {
            offsetStart = max(10_000, remotePort + 10_000)
        } else {
            offsetStart = 10_000 + (abs(remotePort) % 50_000)
        }

        let upperScan = min(60_000, offsetStart + 512)
        if offsetStart <= upperScan {
            for port in offsetStart...upperScan where isCandidateFree(port) {
                return port
            }
        }

        if let ephemeral = probeEphemeralLoopbackPort(), (10_000...60_000).contains(ephemeral), isCandidateFree(ephemeral) {
            return ephemeral
        }

        for port in 10_000...60_000 where isCandidateFree(port) {
            return port
        }

        return min(max(offsetStart, 1024), 60_000)
    }

    /// Creates or reuses a local forwarding plan for a `Session` and `ListeningPortItem`.
    public static func plan(
        for session: Session,
        item: ListeningPortItem,
        existingTunnels: [SSHTunnel],
        activeStates: [UUID: SSHTunnelState] = [:],
        isPortAvailable: LocalPortAvailabilityChecker = { host, port in
            isLocalPortAvailable(host: host, port: port)
        }
    ) -> QuickPortForwardPlan {
        plan(
            sessionId: session.id,
            remoteBindAddress: item.bindAddress,
            remotePort: item.port,
            processName: item.processName,
            proto: item.proto,
            existingTunnels: existingTunnels,
            activeStates: activeStates,
            isPortAvailable: isPortAvailable
        )
    }

    /// Creates or reuses a local forwarding plan for raw remote socket parameters.
    public static func plan(
        sessionId: UUID,
        remoteBindAddress: String = "127.0.0.1",
        remotePort: Int,
        processName: String = "",
        proto: String = "TCP",
        existingTunnels: [SSHTunnel],
        activeStates: [UUID: SSHTunnelState] = [:],
        isPortAvailable: LocalPortAvailabilityChecker = { host, port in
            isLocalPortAvailable(host: host, port: port)
        }
    ) -> QuickPortForwardPlan {
        let webFriendly = isWebFriendly(remotePort: remotePort, processName: processName)

        if let matched = findMatchingTunnel(
            sessionId: sessionId,
            remoteBindAddress: remoteBindAddress,
            remotePort: remotePort,
            existingTunnels: existingTunnels,
            activeStates: activeStates
        ) {
            let normalizedBind = normalizeLocalDisplayHost(matched.bindHost)
            let url = browserURL(
                localHost: normalizedBind,
                localPort: matched.bindPort,
                remotePort: remotePort,
                processName: processName
            )
            return QuickPortForwardPlan(
                tunnel: matched,
                isExistingTunnel: true,
                localBindHost: normalizedBind,
                localBindPort: matched.bindPort,
                remoteTargetHost: matched.targetHost,
                remoteTargetPort: matched.targetPort,
                isWebFriendly: webFriendly,
                browserURL: url
            )
        }

        let targetHost = normalizeRemoteTargetHost(remoteBindAddress)
        let localPort = selectLocalBindPort(
            sessionId: sessionId,
            remotePort: remotePort,
            existingTunnels: existingTunnels,
            isPortAvailable: isPortAvailable
        )
        let trimmedProcess = processName.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = trimmedProcess.isEmpty ? proto.uppercased() : trimmedProcess
        let newTunnel = SSHTunnel(
            name: "\(label)-\(remotePort)",
            type: .local,
            sessionId: sessionId,
            bindHost: "127.0.0.1",
            bindPort: localPort,
            targetHost: targetHost,
            targetPort: remotePort
        )
        let url = browserURL(
            localHost: "127.0.0.1",
            localPort: localPort,
            remotePort: remotePort,
            processName: processName
        )
        return QuickPortForwardPlan(
            tunnel: newTunnel,
            isExistingTunnel: false,
            localBindHost: "127.0.0.1",
            localBindPort: localPort,
            remoteTargetHost: targetHost,
            remoteTargetPort: remotePort,
            isWebFriendly: webFriendly,
            browserURL: url
        )
    }

    // MARK: - Private Helpers

    private static func canonicalLoopback(_ host: String) -> String {
        let lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "localhost" {
            return "127.0.0.1"
        }
        return lower
    }

    private static func normalizeLocalDisplayHost(_ bindHost: String) -> String {
        var clean = bindHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("[") && clean.hasSuffix("]") && clean.count >= 2 {
            clean = String(clean.dropFirst().dropLast())
        }
        let lower = clean.lowercased()
        if lower.isEmpty || lower == "localhost" || lower == "0.0.0.0" || lower == "*" || lower == "::" {
            return "127.0.0.1"
        }
        return clean
    }

    private static func probeEphemeralLoopbackPort() -> Int? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        guard inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr) == 1 else { return nil }

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { return nil }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRc = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameRc == 0 else { return nil }
        let port = Int(UInt16(bigEndian: bound.sin_port))
        return port > 0 ? port : nil
    }
}
