import Foundation
import Darwin
import os
import ApexCore

/// Ordered 5-stage diagnostic pipeline for SSH connections.
public enum SSHDoctorStageKind: Int, CaseIterable, Codable, Sendable, Identifiable {
    case localConfigAndKeyHygiene = 1
    case dnsResolution = 2
    case tcpHandshake = 3
    case sshProtocolBanner = 4
    case authAndHostKeyProbe = 5

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .localConfigAndKeyHygiene:
            return "本地配置与密钥权限检查"
        case .dnsResolution:
            return "DNS 解析探测"
        case .tcpHandshake:
            return "TCP 端口连通性与握手耗时"
        case .sshProtocolBanner:
            return "SSH 协议横幅握手"
        case .authAndHostKeyProbe:
            return "认证方式与安全协商探测"
        }
    }

    public var subtitle: String {
        switch self {
        case .localConfigAndKeyHygiene:
            return "校验主机/用户名语法、私钥与证书文件权限 (0600/0400)、Agent 套接字及跳板机环路"
        case .dnsResolution:
            return "异步解析目标或首跳堡垒机的 IPv4 / IPv6 地址与解析耗时"
        case .tcpHandshake:
            return "使用非阻塞套接字测量真实 TCP 三次握手连通性与 RTT"
        case .sshProtocolBanner:
            return "读取服务端 SSH-2.0 标识横幅，甄别端口错配、HTTP 服务或代理断流"
        case .authAndHostKeyProbe:
            return "执行受限非交互 OpenSSH 协商探测，分类已知主机冲突、算法不兼容与允许认证方式"
        }
    }
}

/// Execution state of an individual diagnostic stage.
public enum SSHDoctorStageStatus: String, Codable, Sendable, Equatable {
    case pending
    case running
    case passed
    case warning
    case failed
    case skipped

    public var isIssue: Bool {
        self == .warning || self == .failed
    }

    public var markdownBadge: String {
        switch self {
        case .pending: return "⏳ 等待中"
        case .running: return "🔄 检测中"
        case .passed:  return "✅ 通过"
        case .warning: return "⚠️ 告警"
        case .failed:  return "❌ 失败"
        case .skipped: return "⏭️ 跳过"
        }
    }
}

/// Result of one stage in `SSHConnectionDoctor`.
public struct SSHDoctorStageResult: Identifiable, Codable, Sendable, Equatable {
    public var id: Int { kind.rawValue }
    public let kind: SSHDoctorStageKind
    public var status: SSHDoctorStageStatus
    public var latencyMs: Int?
    public var detail: String
    public var remediation: String?

    public init(
        kind: SSHDoctorStageKind,
        status: SSHDoctorStageStatus,
        latencyMs: Int? = nil,
        detail: String,
        remediation: String? = nil
    ) {
        self.kind = kind
        self.status = status
        self.latencyMs = latencyMs
        self.detail = detail
        self.remediation = remediation
    }
}

/// Structured classification of Stage 5 (`/usr/bin/ssh -o BatchMode=yes`) output.
public enum SSHDoctorAuthClassification: Codable, Sendable, Equatable {
    case notRun
    case authenticated
    case hostKeyMismatch
    case permissionDenied(acceptedMethods: [String])
    case algorithmNegotiationFailed(reason: String, offered: String?)
    case connectionFailed(String)
}

/// POSIX file metadata snapshot returned by `SSHDoctorProbeDriver`.
public struct SSHDoctorFileMetadata: Sendable, Equatable {
    public let exists: Bool
    public let isDirectory: Bool
    public let isSocket: Bool
    public let posixPermissions: Int

    public init(
        exists: Bool,
        isDirectory: Bool = false,
        isSocket: Bool = false,
        posixPermissions: Int = 0
    ) {
        self.exists = exists
        self.isDirectory = isDirectory
        self.isSocket = isSocket
        self.posixPermissions = posixPermissions
    }
}

/// Result of Stage 2 DNS resolution.
public struct SSHDoctorDNSResult: Sendable, Equatable {
    public let ipv4Addresses: [String]
    public let ipv6Addresses: [String]
    public let durationMs: Int

    public init(ipv4Addresses: [String], ipv6Addresses: [String], durationMs: Int) {
        self.ipv4Addresses = ipv4Addresses
        self.ipv6Addresses = ipv6Addresses
        self.durationMs = durationMs
    }

    public var allAddresses: [String] {
        ipv4Addresses + ipv6Addresses
    }
}

/// Result of Stage 3 non-blocking TCP handshake.
public struct SSHDoctorTCPResult: Sendable, Equatable {
    public let connectedAddress: String
    public let rttMs: Int

    public init(connectedAddress: String, rttMs: Int) {
        self.connectedAddress = connectedAddress
        self.rttMs = rttMs
    }
}

/// Raw outcome of Stage 4 SSH identification banner probe.
public enum SSHDoctorBannerProbeResult: Sendable, Equatable {
    case banner(String, durationMs: Int)
    case nonSSHBanner(String, durationMs: Int)
    case eof(durationMs: Int)
    case timedOut(durationMs: Int)
    case error(String, durationMs: Int)

    public var durationMs: Int {
        switch self {
        case .banner(_, let ms),
             .nonSSHBanner(_, let ms),
             .eof(let ms),
             .timedOut(let ms),
             .error(_, let ms):
            return ms
        }
    }
}

/// Raw output of Stage 5 bounded `/usr/bin/ssh -o BatchMode=yes` probe.
public struct SSHDoctorAuthProbeOutput: Sendable, Equatable {
    public let exitCode: Int32
    public let stderr: String
    public let durationMs: Int

    public init(exitCode: Int32, stderr: String, durationMs: Int) {
        self.exitCode = exitCode
        self.stderr = stderr
        self.durationMs = durationMs
    }
}

/// Diagnostic error thrown by live network probes with user-facing remediation hints.
public struct SSHDoctorNetworkError: LocalizedError, Sendable, Equatable {
    public let message: String
    public let remediation: String?

    public init(message: String, remediation: String? = nil) {
        self.message = message
        self.remediation = remediation
    }

    public var errorDescription: String? { message }
}

/// Injectable driver abstraction allowing deterministic unit tests alongside real POSIX/OpenSSH network probing.
public protocol SSHDoctorProbeDriver: Sendable {
    func inspectFile(atPath path: String) -> SSHDoctorFileMetadata
    func environmentVariable(_ name: String) -> String?
    func resolveDNS(host: String, port: Int) async throws -> SSHDoctorDNSResult
    func probeTCPHandshake(
        addresses: [String],
        host: String,
        port: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> SSHDoctorTCPResult
    func probeSSHBanner(
        addresses: [String],
        host: String,
        port: Int,
        timeoutSeconds: TimeInterval
    ) async -> SSHDoctorBannerProbeResult
    func probeSSHAuth(
        session: Session,
        resolvedJumpHops: [Session],
        timeoutSeconds: Int
    ) async -> SSHDoctorAuthProbeOutput
}

/// Complete 5-stage diagnostic report with Markdown export and host/IP/user redaction.
public struct SSHConnectionDoctorReport: Sendable, Equatable {
    public let sessionName: String
    public let host: String
    public let port: Int
    public let username: String
    public let authMethodLabel: String
    public var stages: [SSHDoctorStageResult]
    public var resolvedAddresses: [String]
    public var extraSensitiveTokens: [String]
    public var authClassification: SSHDoctorAuthClassification
    public var totalDurationMs: Int
    public var isComplete: Bool
    public var isCancelled: Bool
    public let generatedAt: Date

    public init(
        sessionName: String,
        host: String,
        port: Int,
        username: String,
        authMethodLabel: String,
        stages: [SSHDoctorStageResult],
        resolvedAddresses: [String] = [],
        extraSensitiveTokens: [String] = [],
        authClassification: SSHDoctorAuthClassification = .notRun,
        totalDurationMs: Int = 0,
        isComplete: Bool = false,
        isCancelled: Bool = false,
        generatedAt: Date = Date()
    ) {
        self.sessionName = sessionName
        self.host = host
        self.port = port
        self.username = username
        self.authMethodLabel = authMethodLabel
        self.stages = stages
        self.resolvedAddresses = resolvedAddresses
        self.extraSensitiveTokens = extraSensitiveTokens
        self.authClassification = authClassification
        self.totalDurationMs = totalDurationMs
        self.isComplete = isComplete
        self.isCancelled = isCancelled
        self.generatedAt = generatedAt
    }

    public func stage(_ kind: SSHDoctorStageKind) -> SSHDoctorStageResult? {
        stages.first(where: { $0.kind == kind })
    }

    mutating func setStage(_ kind: SSHDoctorStageKind, _ result: SSHDoctorStageResult) {
        if let idx = stages.firstIndex(where: { $0.kind == kind }) {
            stages[idx] = result
        }
    }

    mutating func skipRemaining(after failedKind: SSHDoctorStageKind, reason: String) {
        for kind in SSHDoctorStageKind.allCases where kind.rawValue > failedKind.rawValue {
            setStage(
                kind,
                SSHDoctorStageResult(
                    kind: kind,
                    status: .skipped,
                    detail: "已跳过：\(reason)"
                )
            )
        }
    }

    public var completedStageCount: Int {
        stages.filter {
            switch $0.status {
            case .passed, .warning, .failed, .skipped:
                return true
            case .pending, .running:
                return false
            }
        }.count
    }

    public var hasFailures: Bool {
        stages.contains(where: { $0.status == .failed })
    }

    public var hasWarnings: Bool {
        stages.contains(where: { $0.status == .warning })
    }

    public var isHealthy: Bool {
        isComplete && !isCancelled && stages.allSatisfy { $0.status == .passed }
    }

    public var overallSummaryText: String {
        if isCancelled {
            return "诊断已取消"
        }
        if !isComplete {
            return "正在执行五阶段连接诊断…"
        }
        if let firstFailed = stages.first(where: { $0.status == .failed }) {
            return "诊断发现异常：\(firstFailed.kind.title)"
        }
        if let firstWarning = stages.first(where: { $0.status == .warning }) {
            return "链路可达（含配置提示：\(firstWarning.kind.title)）"
        }
        return "全链路 5 项检查全部正常通过"
    }

    /// Generates a diagnostic Markdown report, redacting hostnames, usernames, resolved IPs, and home paths by default.
    public func formatMarkdownReport(redacted: Bool = true) -> String {
        let isoFormatter = ISO8601DateFormatter()
        let timestamp = isoFormatter.string(from: generatedAt)
        let endpointDisplay = redacted
            ? "<REDACTED_USER>@<REDACTED_HOST>:\(port)"
            : "\(username)@\(host):\(port)"
        let titleSession = redacted ? sanitizeText(sessionName) : sessionName

        var lines: [String] = []
        lines.append("# AetherTerm SSH 连接诊断报告")
        lines.append("")
        lines.append("- **会话名称**: \(titleSession)")
        lines.append("- **目标端点**: `\(endpointDisplay)`")
        lines.append("- **认证模式**: \(authMethodLabel)")
        lines.append("- **总体结论**: \(overallSummaryText)")
        lines.append("- **总耗时**: \(totalDurationMs) ms")
        lines.append("- **生成时间**: \(timestamp)")
        lines.append("")
        lines.append("## 五阶段诊断明细")
        lines.append("")

        for stage in stages {
            let latencyPart = stage.latencyMs.map { " · `\($0) ms`" } ?? ""
            lines.append("### \(stage.kind.rawValue). \(stage.kind.title) — \(stage.status.markdownBadge)\(latencyPart)")
            let cleanDetail: String
            if redacted && stage.kind == .dnsResolution && stage.status == .passed {
                let v4Count = resolvedAddresses.filter { !$0.contains(":") }.count
                let v6Count = resolvedAddresses.filter { $0.contains(":") }.count
                cleanDetail = "DNS 解析成功（已脱敏 \(v4Count) 个 IPv4、\(v6Count) 个 IPv6 地址）"
            } else {
                cleanDetail = redacted ? sanitizeText(stage.detail) : stage.detail
            }
            lines.append("- **检测详情**: \(cleanDetail)")
            if let remediation = stage.remediation, !remediation.isEmpty {
                let cleanFix = redacted ? sanitizeText(remediation) : remediation
                lines.append("- **修复建议**: \(cleanFix)")
            }
            lines.append("")
        }

        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }

    private func sanitizeText(_ input: String) -> String {
        var result = input

        // 1. Replace local home directory path prefix before username redaction
        let homeDir = FileManager.default.homeDirectoryForCurrentUser.path
        if !homeDir.isEmpty {
            result = result.replacingOccurrences(of: homeDir, with: "~")
        }
        if let regexUsers = try? NSRegularExpression(pattern: #"/Users/[A-Za-z0-9._-]+/"#) {
            result = regexUsers.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: "~/"
            )
        }

        // 2. Replace explicit resolved IPs, target host, jump host tokens, and username
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        for ip in resolvedAddresses where !ip.isEmpty {
            result = result.replacingOccurrences(of: ip, with: "<REDACTED_IP>", options: .caseInsensitive)
        }
        if !cleanHost.isEmpty {
            result = result.replacingOccurrences(of: cleanHost, with: "<REDACTED_HOST>", options: .caseInsensitive)
        }
        for token in extraSensitiveTokens where token.count >= 2 {
            result = result.replacingOccurrences(of: token, with: "<REDACTED>", options: .caseInsensitive)
        }
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanUser.isEmpty {
            let userPlaceholder = "\u{0000}AETHER_REDACTED_USER\u{0000}"
            result = result.replacingOccurrences(of: "\(cleanUser)@", with: "\(userPlaceholder)@", options: .caseInsensitive)
            result = result.replacingOccurrences(of: "'\(cleanUser)'", with: "'\(userPlaceholder)'", options: .caseInsensitive)
            if cleanUser.count >= 3 && cleanUser.lowercased() != "ssh" {
                result = result.replacingOccurrences(of: cleanUser, with: userPlaceholder, options: .caseInsensitive)
            }
            result = result.replacingOccurrences(of: userPlaceholder, with: "<REDACTED_USER>")
        }

        // 3. Replace any remaining IPv4 and IPv6 literals
        if let ipv4Regex = try? NSRegularExpression(pattern: #"(?<![\d.])(?:\d{1,3}\.){3}\d{1,3}(?![\d.])"#) {
            result = ipv4Regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: "<REDACTED_IP>"
            )
        }
        if let ipv6Regex = try? NSRegularExpression(pattern: #"(?i)\b(?:[0-9a-f]{1,4}:){2,7}[0-9a-f]{1,4}\b|\b(?:[0-9a-f]{1,4}:){1,6}:[0-9a-f]{1,4}\b"#) {
            result = ipv6Regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: "<REDACTED_IPV6>"
            )
        }

        return result
    }
}

// MARK: - Live Real-Network Driver

public struct LiveSSHDoctorProbeDriver: SSHDoctorProbeDriver, Sendable {
    public init() {}

    public func inspectFile(atPath path: String) -> SSHDoctorFileMetadata {
        var st = Darwin.stat()
        guard stat(path, &st) == 0 else {
            return SSHDoctorFileMetadata(exists: false)
        }
        let fileType = st.st_mode & S_IFMT
        let isDir = fileType == S_IFDIR
        let isSock = fileType == S_IFSOCK
        let perms = Int(st.st_mode & 0o777)
        return SSHDoctorFileMetadata(
            exists: true,
            isDirectory: isDir,
            isSocket: isSock,
            posixPermissions: perms
        )
    }

    public func environmentVariable(_ name: String) -> String? {
        ProcessInfo.processInfo.environment[name]
    }

    public func resolveDNS(host: String, port: Int) async throws -> SSHDoctorDNSResult {
        let cleanHost = Self.cleanHostLiteral(host)
        guard !cleanHost.isEmpty else {
            throw SSHDoctorNetworkError(
                message: "主机地址为空",
                remediation: "请在会话设置中填写有效的域名或 IP 地址。"
            )
        }
        return try await Task.detached(priority: .utility) {
            try Task.checkCancellation()
            let startNs = DispatchTime.now().uptimeNanoseconds
            var hints = addrinfo(
                ai_flags: 0,
                ai_family: AF_UNSPEC,
                ai_socktype: SOCK_STREAM,
                ai_protocol: IPPROTO_TCP,
                ai_addrlen: 0,
                ai_canonname: nil,
                ai_addr: nil,
                ai_next: nil
            )
            var resultPtr: UnsafeMutablePointer<addrinfo>?
            let rc = getaddrinfo(cleanHost, String(max(1, min(port, 65535))), &hints, &resultPtr)
            let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000)
            guard rc == 0, let first = resultPtr else {
                let reason = rc != 0 ? String(cString: gai_strerror(rc)) : "未知 DNS 错误"
                throw SSHDoctorNetworkError(
                    message: "DNS 解析失败 (\(reason))",
                    remediation: "请检查主机域名拼写、本地 DNS 服务器设置，或确认内网域名所需的 VPN / Split-DNS 已连接。"
                )
            }
            defer { freeaddrinfo(resultPtr) }

            var v4: [String] = []
            var v6: [String] = []
            var cursor: UnsafeMutablePointer<addrinfo>? = first
            while let info = cursor {
                if info.pointee.ai_family == AF_INET, let sa = info.pointee.ai_addr {
                    let addrIn = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    var inAddr = addrIn.sin_addr
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if let ptr = inet_ntop(AF_INET, &inAddr, &buf, socklen_t(INET_ADDRSTRLEN)) {
                        let ip = String(cString: ptr)
                        if !v4.contains(ip) { v4.append(ip) }
                    }
                } else if info.pointee.ai_family == AF_INET6, let sa = info.pointee.ai_addr {
                    // Use getnameinfo(NI_NUMERICHOST) to preserve link-local IPv6 scope IDs (e.g. fe80::1%en0).
                    var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(
                        sa,
                        info.pointee.ai_addrlen,
                        &hostBuf,
                        socklen_t(hostBuf.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    ) == 0 {
                        let ip = String(decoding: hostBuf.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
                        if !v6.contains(ip) { v6.append(ip) }
                    }
                }
                cursor = info.pointee.ai_next
            }

            if v4.isEmpty && v6.isEmpty {
                throw SSHDoctorNetworkError(
                    message: "DNS 未返回任何可用的 IPv4/IPv6 记录",
                    remediation: "请核实目标域名的 A / AAAA 记录配置。"
                )
            }
            return SSHDoctorDNSResult(ipv4Addresses: v4, ipv6Addresses: v6, durationMs: elapsedMs)
        }.value
    }

    public func probeTCPHandshake(
        addresses: [String],
        host: String,
        port: Int,
        timeoutSeconds: TimeInterval = 4.0
    ) async throws -> SSHDoctorTCPResult {
        let candidates = addresses.isEmpty ? [Self.cleanHostLiteral(host)] : addresses
        return try await Task.detached(priority: .utility) {
            var lastError = SSHDoctorNetworkError(
                message: "TCP 连接不可达",
                remediation: "请检查目标端口防火墙/安全组规则及路由连通性。"
            )
            for candidate in candidates {
                try Task.checkCancellation()
                do {
                    let (fd, rttMs) = try Self.openNonBlockingTCPSocket(
                        ipOrHost: candidate,
                        port: port,
                        timeoutSeconds: timeoutSeconds
                    )
                    Darwin.close(fd)
                    return SSHDoctorTCPResult(connectedAddress: candidate, rttMs: rttMs)
                } catch is CancellationError {
                    throw CancellationError()
                } catch let netErr as SSHDoctorNetworkError {
                    lastError = netErr
                } catch {
                    lastError = SSHDoctorNetworkError(message: error.localizedDescription)
                }
            }
            throw lastError
        }.value
    }

    public func probeSSHBanner(
        addresses: [String],
        host: String,
        port: Int,
        timeoutSeconds: TimeInterval = 4.0
    ) async -> SSHDoctorBannerProbeResult {
        let candidates = addresses.isEmpty ? [Self.cleanHostLiteral(host)] : addresses
        return await Task.detached(priority: .utility) {
            let startNs = DispatchTime.now().uptimeNanoseconds
            guard let target = candidates.first, !target.isEmpty else {
                return .error("缺少目标地址", durationMs: 0)
            }
            let fd: Int32
            do {
                let opened = try Self.openNonBlockingTCPSocket(
                    ipOrHost: target,
                    port: port,
                    timeoutSeconds: timeoutSeconds
                )
                fd = opened.fd
            } catch {
                let ms = Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000)
                return .error(error.localizedDescription, durationMs: ms)
            }
            defer { Darwin.close(fd) }

            let budgetMs = max(300, Int(timeoutSeconds * 1000))
            var elapsedWaitMs = 0
            var sentClientProbe = false
            var collected = Data()
            var chunk = [UInt8](repeating: 0, count: 512)

            while elapsedWaitMs < budgetMs && collected.count < 8192 {
                if Task.isCancelled {
                    let ms = Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000)
                    return .error("已取消", durationMs: ms)
                }

                // If an HTTP server is listening on this port, it waits silently for a client request line.
                // Sending a valid RFC 4253 SSH-2.0 identification line after 500ms of silence is completely legal
                // for slow SSH servers and causes HTTP servers to immediately respond with 400 Bad Request.
                if !sentClientProbe && collected.isEmpty && elapsedWaitMs >= 500 {
                    sentClientProbe = true
                    let clientHello = Array("SSH-2.0-AetherTerm_Doctor\r\n".utf8)
                    _ = clientHello.withUnsafeBytes { raw in
                        raw.baseAddress.map { Darwin.write(fd, $0, clientHello.count) }
                    }
                }

                let sliceMs = Int32(min(80, budgetMs - elapsedWaitMs))
                var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
                let pollRc = Darwin.poll(&pfd, 1, sliceMs)
                if pollRc > 0 {
                    while collected.count < 8192 {
                        let n = Darwin.read(fd, &chunk, min(chunk.count, 8192 - collected.count))
                        if n > 0 {
                            collected.append(contentsOf: chunk.prefix(n))
                            if let text = String(data: collected, encoding: .utf8) ?? String(data: collected, encoding: .isoLatin1),
                               text.contains("\n") {
                                let lines = text.components(separatedBy: .newlines)
                                let ms = Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000)
                                if lines.contains(where: { $0.hasPrefix("SSH-") }) {
                                    return .banner(text, durationMs: ms)
                                }
                                // RFC 4253 §4.2 allows arbitrary non-"SSH-" preamble lines before `SSH-2.0-...`.
                                // Only classify immediately as non-SSH if it's unmistakably HTTP/TLS/SMTP or exceeds preamble cap.
                                let upper = text.uppercased()
                                let isObviousNonSSH = upper.hasPrefix("HTTP/")
                                    || upper.hasPrefix("220 ")
                                    || upper.hasPrefix("+OK")
                                    || lines.count > 32
                                if isObviousNonSSH {
                                    return .nonSSHBanner(text, durationMs: ms)
                                }
                            }
                        } else if n == 0 {
                            let ms = Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000)
                            if collected.isEmpty {
                                return .eof(durationMs: ms)
                            }
                            let text = String(decoding: collected, as: UTF8.self)
                            return text.contains("SSH-")
                                ? .banner(text, durationMs: ms)
                                : .nonSSHBanner(text, durationMs: ms)
                        } else if errno == EINTR {
                            continue
                        } else if errno == EAGAIN || errno == EWOULDBLOCK {
                            break
                        } else {
                            let ms = Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000)
                            if errno == ECONNRESET && collected.isEmpty {
                                return .eof(durationMs: ms)
                            }
                            return .error(String(cString: strerror(errno)), durationMs: ms)
                        }
                    }
                } else if pollRc < 0 && errno != EINTR {
                    let ms = Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000)
                    return .error(String(cString: strerror(errno)), durationMs: ms)
                }
                elapsedWaitMs += Int(sliceMs)
            }

            let totalMs = Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000)
            if !collected.isEmpty {
                let text = String(decoding: collected, as: UTF8.self)
                return text.contains("SSH-")
                    ? .banner(text, durationMs: totalMs)
                    : .nonSSHBanner(text, durationMs: totalMs)
            }
            return .timedOut(durationMs: totalMs)
        }.value
    }

    public func probeSSHAuth(
        session: Session,
        resolvedJumpHops: [Session],
        timeoutSeconds: Int = 4
    ) async -> SSHDoctorAuthProbeOutput {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let args = SSHConnectionDoctor.buildAuthProbeArguments(
            for: session,
            resolvedJumpHops: resolvedJumpHops,
            timeoutSeconds: timeoutSeconds
        )

        struct ProbeBox: Sendable {
            var process: Process?
            var resumed = false
            var timedOut = false
            var stderrData = Data()
        }
        let state = OSAllocatedUnfairLock(initialState: ProbeBox())

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<SSHDoctorAuthProbeOutput, Never>) in
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                proc.arguments = args
                var env = ProcessInfo.processInfo.environment
                env["LC_ALL"] = "C"
                proc.environment = env
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = FileHandle.nullDevice

                let errPipe = Pipe()
                proc.standardError = errPipe

                errPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    guard !chunk.isEmpty else {
                        handle.readabilityHandler = nil
                        return
                    }
                    state.withLock { box in
                        box.stderrData.append(chunk)
                        if box.stderrData.count > 16_384 {
                            box.stderrData = Data(box.stderrData.suffix(16_384))
                        }
                    }
                }

                proc.terminationHandler = { finished in
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    let tail = SSHTunnelManager.drainNonBlocking(
                        fileDescriptor: errPipe.fileHandleForReading.fileDescriptor,
                        maxBytes: 16_384
                    )
                    let outcome = state.withLock { box -> (shouldResume: Bool, stderr: String, timedOut: Bool) in
                        if !tail.isEmpty {
                            box.stderrData.append(tail)
                            if box.stderrData.count > 16_384 {
                                box.stderrData = Data(box.stderrData.suffix(16_384))
                            }
                        }
                        let should = !box.resumed
                        box.resumed = true
                        box.process = nil
                        let text = String(decoding: box.stderrData, as: UTF8.self)
                        return (should, text, box.timedOut)
                    }
                    guard outcome.shouldResume else { return }
                    let ms = Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000)
                    let errMsg = outcome.timedOut && outcome.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "Connection timed out during SSH authentication probe"
                        : outcome.stderr
                    continuation.resume(
                        returning: SSHDoctorAuthProbeOutput(
                            exitCode: outcome.timedOut ? 255 : finished.terminationStatus,
                            stderr: errMsg,
                            durationMs: ms
                        )
                    )
                }

                state.withLock { box in
                    box.process = proc
                }

                if Task.isCancelled {
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    try? errPipe.fileHandleForWriting.close()
                    let should = state.withLock { box -> Bool in
                        let s = !box.resumed
                        box.resumed = true
                        box.process = nil
                        return s
                    }
                    if should {
                        continuation.resume(returning: SSHDoctorAuthProbeOutput(exitCode: 255, stderr: "Cancelled", durationMs: 0))
                    }
                    return
                }

                do {
                    try proc.run()
                    try? errPipe.fileHandleForWriting.close()
                    if Task.isCancelled, proc.isRunning {
                        proc.terminate()
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) {
                            if proc.isRunning {
                                kill(proc.processIdentifier, SIGKILL)
                            }
                        }
                        return
                    }
                    let deadline = DispatchTime.now() + .milliseconds(max(1_500, (timeoutSeconds + 2) * 1000))
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: deadline) {
                        let procToKill = state.withLock { box -> Process? in
                            guard !box.resumed else { return nil }
                            box.timedOut = true
                            return box.process
                        }
                        if let procToKill, procToKill.isRunning {
                            procToKill.terminate()
                            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) {
                                if procToKill.isRunning {
                                    kill(procToKill.processIdentifier, SIGKILL)
                                }
                            }
                        }
                    }
                } catch {
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    try? errPipe.fileHandleForWriting.close()
                    let should = state.withLock { box -> Bool in
                        let s = !box.resumed
                        box.resumed = true
                        box.process = nil
                        return s
                    }
                    if should {
                        let ms = Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000)
                        continuation.resume(
                            returning: SSHDoctorAuthProbeOutput(
                                exitCode: 255,
                                stderr: error.localizedDescription,
                                durationMs: ms
                            )
                        )
                    }
                }
            }
        } onCancel: {
            let procToStop = state.withLock { $0.process }
            if let procToStop, procToStop.isRunning {
                procToStop.terminate()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) {
                    if procToStop.isRunning {
                        kill(procToStop.processIdentifier, SIGKILL)
                    }
                }
            }
        }
    }

    // MARK: - Non-Blocking POSIX Socket Helper

    private static func cleanHostLiteral(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("[") && cleaned.hasSuffix("]") && cleaned.count >= 2 {
            cleaned = String(cleaned.dropFirst().dropLast())
        }
        return cleaned
    }

    private static func openNonBlockingTCPSocket(
        ipOrHost: String,
        port: Int,
        timeoutSeconds: TimeInterval
    ) throws -> (fd: Int32, rttMs: Int) {
        let cleanTarget = cleanHostLiteral(ipOrHost)
        var hints = addrinfo(
            ai_flags: 0,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_STREAM,
            ai_protocol: IPPROTO_TCP,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var resPtr: UnsafeMutablePointer<addrinfo>?
        let gaiRc = getaddrinfo(cleanTarget, String(port), &hints, &resPtr)
        guard gaiRc == 0, let first = resPtr else {
            throw SSHDoctorNetworkError(
                message: "地址解析失败: \(gaiRc != 0 ? String(cString: gai_strerror(gaiRc)) : cleanTarget)"
            )
        }
        defer { freeaddrinfo(resPtr) }

        let budgetMs = max(200, min(15_000, Int(timeoutSeconds * 1000)))
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        var lastErrno: Int32 = EHOSTUNREACH
        var timedOut = false

        while let info = cursor {
            try Task.checkCancellation()
            let fd = Darwin.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                var noSigPipe: Int32 = 1
                _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                let flags = fcntl(fd, F_GETFL, 0)
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

                let startNs = DispatchTime.now().uptimeNanoseconds
                let rc = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
                if rc == 0 {
                    let rtt = max(1, Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000))
                    return (fd, rtt)
                }
                if errno == EINPROGRESS {
                    var waitedMs = 0
                    var connected = false
                    while waitedMs < budgetMs {
                        if Task.isCancelled {
                            Darwin.close(fd)
                            throw CancellationError()
                        }
                        let slice = Int32(min(80, budgetMs - waitedMs))
                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        let pollRc = Darwin.poll(&pfd, 1, slice)
                        if pollRc > 0 {
                            var soErr: Int32 = 0
                            var soLen = socklen_t(MemoryLayout<Int32>.size)
                            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen)
                            if soErr == 0 {
                                connected = true
                            } else {
                                lastErrno = soErr
                            }
                            break
                        } else if pollRc < 0 && errno != EINTR {
                            lastErrno = errno
                            break
                        }
                        waitedMs += Int(slice)
                    }
                    if connected {
                        let rtt = max(1, Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000))
                        return (fd, rtt)
                    }
                    if waitedMs >= budgetMs {
                        timedOut = true
                    }
                } else {
                    lastErrno = errno
                }
                Darwin.close(fd)
            }
            cursor = info.pointee.ai_next
        }

        if timedOut {
            throw SSHDoctorNetworkError(
                message: "TCP 握手超时 (\(Int(timeoutSeconds.rounded()))s 无 SYN-ACK 响应)",
                remediation: "目标端口可能被云安全组、防火墙丢弃数据包，或当前网络/VPN 无法路由至该主机。"
            )
        }
        throw Self.classifyConnectErrno(lastErrno, port: port)
    }

    private static func classifyConnectErrno(_ code: Int32, port: Int) -> SSHDoctorNetworkError {
        let posixDesc = String(cString: strerror(code))
        switch code {
        case ECONNREFUSED:
            return SSHDoctorNetworkError(
                message: "连接被拒绝 (Connection refused · 端口 \(port) 未开放监听)",
                remediation: "目标主机网络可达，但端口 \(port) 没有运行 sshd 服务或被本机防火墙 REJECT，请核对 SSH 端口与远端 sshd 状态。"
            )
        case EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN:
            return SSHDoctorNetworkError(
                message: "主机或网络路由不可达 (\(posixDesc))",
                remediation: "当前本地路由表无法到达目标网段，请检查本机网络连接、网关或内网 VPN 状态。"
            )
        case ETIMEDOUT:
            return SSHDoctorNetworkError(
                message: "TCP 握手超时 (\(posixDesc))",
                remediation: "请检查云安全组入站规则是否放行端口 \(port)，以及跨网链路是否丢包。"
            )
        default:
            return SSHDoctorNetworkError(
                message: "TCP 连接失败 (\(posixDesc))",
                remediation: "请检查目标主机地址、端口 \(port) 与防火墙设置。"
            )
        }
    }
}

// MARK: - 5-Stage SSH Connection Doctor Runner

public struct SSHConnectionDoctor: Sendable {
    public let driver: SSHDoctorProbeDriver
    public let timeoutSeconds: TimeInterval

    public init(
        driver: SSHDoctorProbeDriver = LiveSSHDoctorProbeDriver(),
        timeoutSeconds: TimeInterval = 4.0
    ) {
        self.driver = driver
        self.timeoutSeconds = max(1.0, timeoutSeconds)
    }

    /// Creates an initial pending report for immediate SwiftUI sheet rendering before probes finish.
    public static func makeInitialReport(for session: Session) -> SSHConnectionDoctorReport {
        let stages = SSHDoctorStageKind.allCases.map { kind in
            SSHDoctorStageResult(kind: kind, status: .pending, detail: "等待检测…")
        }
        return SSHConnectionDoctorReport(
            sessionName: session.name,
            host: session.host,
            port: session.port,
            username: session.username,
            authMethodLabel: describeAuthMethod(session.authMethod),
            stages: stages
        )
    }

    /// Builds bounded non-interactive `/usr/bin/ssh` arguments for Stage 5 probing.
    public static func buildAuthProbeArguments(
        for session: Session,
        resolvedJumpHops: [Session],
        timeoutSeconds: Int = 4
    ) -> [String] {
        let clampedTimeout = max(1, min(timeoutSeconds, 15))
        var args: [String] = [
            "-T",
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=\(clampedTimeout)",
            "-o", "ConnectionAttempts=1",
            "-o", "NumberOfPasswordPrompts=0",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none"
        ]

        if let certPath = session.certificatePath, !certPath.isEmpty {
            let expandedCert = SSHTunnelManager.expandPath(certPath)
            let formattedCert = expandedCert.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "\\" })
                ? SandboxSSHEnvironment.quotedPath(expandedCert)
                : expandedCert
            args.append(contentsOf: ["-o", "CertificateFile=\(formattedCert)"])
        }
        if let keyPath = session.privateKeyPath, !keyPath.isEmpty {
            args.append(contentsOf: ["-i", SSHTunnelManager.expandPath(keyPath)])
        }

        args.append(contentsOf: SSHArgumentBuilder.buildAdvancedOptions(
            for: session,
            channel: .nonInteractiveSSH,
            resolvedJumpHops: resolvedJumpHops
        ))

        let destHost = SSHTunnelManager.formatPositionalHost(session.host)
        args.append(contentsOf: ["-p", "\(session.port)", "--", "\(session.username)@\(destHost)", "exit"])
        return args
    }

    /// Runs the 5-stage diagnostic pipeline asynchronously with live progress callbacks and cancellation safety.
    public func diagnose(
        session: Session,
        availableSessions: [Session] = [],
        onUpdate: (@Sendable (SSHConnectionDoctorReport) -> Void)? = nil
    ) async -> SSHConnectionDoctorReport {
        let pipelineStartNs = DispatchTime.now().uptimeNanoseconds
        var report = Self.makeInitialReport(for: session)

        func emit(_ mutating: (inout SSHConnectionDoctorReport) -> Void) {
            mutating(&report)
            report.totalDurationMs = Int((DispatchTime.now().uptimeNanoseconds - pipelineStartNs) / 1_000_000)
            onUpdate?(report)
        }

        // MARK: Stage 1 — Local Config & Key Hygiene
        emit { rep in
            if let idx = rep.stages.firstIndex(where: { $0.kind == .localConfigAndKeyHygiene }) {
                rep.stages[idx].status = .running
                rep.stages[idx].detail = "正在校验本地会话配置与密钥文件权限…"
            }
        }

        if Task.isCancelled {
            emit { $0.isCancelled = true; $0.isComplete = true }
            return report
        }

        let stage1Evaluation = evaluateLocalConfigStage(session: session, availableSessions: availableSessions)
        emit { rep in
            rep.extraSensitiveTokens = stage1Evaluation.sensitiveJumpTokens
            rep.setStage(.localConfigAndKeyHygiene, stage1Evaluation.result)
            if !stage1Evaluation.canContinueNetworkProbes {
                rep.skipRemaining(after: .localConfigAndKeyHygiene, reason: "本地连接参数或跳板链路存在阻断性配置错误")
                rep.isComplete = true
            }
        }
        guard stage1Evaluation.canContinueNetworkProbes else {
            return report
        }

        // Determine immediate network probe endpoint (first jump hop if ProxyJump is configured, else session target)
        let entryEndpoint = stage1Evaluation.resolvedJumpHops.first ?? session
        let isViaJump = !stage1Evaluation.resolvedJumpHops.isEmpty
        let hopPrefix = isViaJump ? "[首跳堡垒机 \(entryEndpoint.host):\(entryEndpoint.port)] " : ""

        // When `ProxyCommand` is configured (e.g. Cloudflare Tunnel, AWS SSM, corporate proxy),
        // the target hostname may not be directly DNS-resolvable or TCP-reachable locally;
        // skip direct Stages 2–4 and diagnose end-to-end through Stage 5 (`ssh` with `ProxyCommand`).
        let hasProxyCommand = !(session.proxyCommand?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if hasProxyCommand {
            emit { rep in
                for stageKind in [SSHDoctorStageKind.dnsResolution, .tcpHandshake, .sshProtocolBanner] {
                    rep.setStage(
                        stageKind,
                        SSHDoctorStageResult(
                            kind: stageKind,
                            status: .skipped,
                            detail: "已配置 ProxyCommand，跳过本地直连探测，直接通过代理执行阶段 5 SSH 握手探测"
                        )
                    )
                }
            }
        } else {
            // MARK: Stage 2 — DNS Resolution
            emit { rep in
                if let idx = rep.stages.firstIndex(where: { $0.kind == .dnsResolution }) {
                    rep.stages[idx].status = .running
                    rep.stages[idx].detail = "\(hopPrefix)正在解析主机地址…"
                }
            }

            let dnsResult: SSHDoctorDNSResult
            do {
                dnsResult = try await driver.resolveDNS(host: entryEndpoint.host, port: entryEndpoint.port)
                if Task.isCancelled {
                    emit { $0.isCancelled = true; $0.isComplete = true }
                    return report
                }
                var addrParts: [String] = []
                if !dnsResult.ipv4Addresses.isEmpty {
                    addrParts.append("IPv4: \(dnsResult.ipv4Addresses.joined(separator: ", "))")
                }
                if !dnsResult.ipv6Addresses.isEmpty {
                    addrParts.append("IPv6: \(dnsResult.ipv6Addresses.joined(separator: ", "))")
                }
                let summary = "\(hopPrefix)解析成功 · \(addrParts.joined(separator: " | "))"
                emit { rep in
                    rep.resolvedAddresses = dnsResult.allAddresses
                    rep.setStage(
                        .dnsResolution,
                        SSHDoctorStageResult(
                            kind: .dnsResolution,
                            status: .passed,
                            latencyMs: dnsResult.durationMs,
                            detail: summary
                        )
                    )
                }
            } catch is CancellationError {
                emit { $0.isCancelled = true; $0.isComplete = true }
                return report
            } catch {
                if Task.isCancelled {
                    emit { $0.isCancelled = true; $0.isComplete = true }
                    return report
                }
                let netErr = error as? SSHDoctorNetworkError
                emit { rep in
                    rep.setStage(
                        .dnsResolution,
                        SSHDoctorStageResult(
                            kind: .dnsResolution,
                            status: .failed,
                            detail: "\(hopPrefix)\(netErr?.message ?? error.localizedDescription)",
                            remediation: netErr?.remediation ?? "请检查主机域名拼写、本地 DNS 服务器或 VPN 状态。"
                        )
                    )
                    rep.skipRemaining(after: .dnsResolution, reason: "DNS 域名解析失败")
                    rep.isComplete = true
                }
                return report
            }

            // MARK: Stage 3 — TCP Handshake
            emit { rep in
                if let idx = rep.stages.firstIndex(where: { $0.kind == .tcpHandshake }) {
                    rep.stages[idx].status = .running
                    rep.stages[idx].detail = "\(hopPrefix)正在建立非阻塞 TCP 连接 (端口 \(entryEndpoint.port))…"
                }
            }

            let tcpResult: SSHDoctorTCPResult
            do {
                tcpResult = try await driver.probeTCPHandshake(
                    addresses: dnsResult.allAddresses,
                    host: entryEndpoint.host,
                    port: entryEndpoint.port,
                    timeoutSeconds: timeoutSeconds
                )
                if Task.isCancelled {
                    emit { $0.isCancelled = true; $0.isComplete = true }
                    return report
                }
                emit { rep in
                    rep.setStage(
                        .tcpHandshake,
                        SSHDoctorStageResult(
                            kind: .tcpHandshake,
                            status: .passed,
                            latencyMs: tcpResult.rttMs,
                            detail: "\(hopPrefix)TCP 三次握手成功 (\(tcpResult.connectedAddress):\(entryEndpoint.port)) · RTT \(tcpResult.rttMs) ms"
                        )
                    )
                }
            } catch is CancellationError {
                emit { $0.isCancelled = true; $0.isComplete = true }
                return report
            } catch {
                if Task.isCancelled {
                    emit { $0.isCancelled = true; $0.isComplete = true }
                    return report
                }
                let netErr = error as? SSHDoctorNetworkError
                emit { rep in
                    rep.setStage(
                        .tcpHandshake,
                        SSHDoctorStageResult(
                            kind: .tcpHandshake,
                            status: .failed,
                            detail: "\(hopPrefix)\(netErr?.message ?? error.localizedDescription)",
                            remediation: netErr?.remediation ?? "请检查目标端口是否监听、防火墙/云安全组入站策略及路由连通性。"
                        )
                    )
                    rep.skipRemaining(after: .tcpHandshake, reason: "TCP 端口无法连通")
                    rep.isComplete = true
                }
                return report
            }

            // MARK: Stage 4 — SSH Protocol Banner
            emit { rep in
                if let idx = rep.stages.firstIndex(where: { $0.kind == .sshProtocolBanner }) {
                    rep.stages[idx].status = .running
                    rep.stages[idx].detail = "\(hopPrefix)正在读取服务端 SSH-2.0 协议标识横幅…"
                }
            }

            let bannerOutcome = await driver.probeSSHBanner(
                addresses: [tcpResult.connectedAddress] + dnsResult.allAddresses.filter { $0 != tcpResult.connectedAddress },
                host: entryEndpoint.host,
                port: entryEndpoint.port,
                timeoutSeconds: timeoutSeconds
            )
            if Task.isCancelled {
                emit { $0.isCancelled = true; $0.isComplete = true }
                return report
            }

            var bannerStage = Self.evaluateBannerStage(bannerOutcome)
            if !hopPrefix.isEmpty {
                bannerStage.detail = hopPrefix + bannerStage.detail
            }
            let bannerPassed = bannerStage.status == .passed
            let finalBannerStage = bannerStage
            emit { rep in
                rep.setStage(.sshProtocolBanner, finalBannerStage)
                if !bannerPassed {
                    rep.skipRemaining(after: .sshProtocolBanner, reason: "服务端未完成有效的 SSH-2.0 协议横幅握手")
                    rep.isComplete = true
                }
            }
            guard bannerPassed else {
                return report
            }
        }

        // MARK: Stage 5 — Auth & HostKey Probe
        emit { rep in
            if let idx = rep.stages.firstIndex(where: { $0.kind == .authAndHostKeyProbe }) {
                rep.stages[idx].status = .running
                rep.stages[idx].detail = "正在探测主机指纹、密钥交换算法与服务端支持的认证方式…"
            }
        }

        let authTimeout = max(2, Int(timeoutSeconds.rounded()))
        let authProbeOut = await driver.probeSSHAuth(
            session: session,
            resolvedJumpHops: stage1Evaluation.resolvedJumpHops,
            timeoutSeconds: authTimeout
        )
        if Task.isCancelled {
            emit { $0.isCancelled = true; $0.isComplete = true }
            return report
        }

        let (stage5Result, classification) = Self.evaluateAuthStage(output: authProbeOut, session: session)
        emit { rep in
            rep.authClassification = classification
            rep.setStage(.authAndHostKeyProbe, stage5Result)
            rep.isComplete = true
        }
        return report
    }

    // MARK: - Stage Evaluators

    private struct Stage1Evaluation {
        let result: SSHDoctorStageResult
        let canContinueNetworkProbes: Bool
        let resolvedJumpHops: [Session]
        let sensitiveJumpTokens: [String]
    }

    private func evaluateLocalConfigStage(
        session: Session,
        availableSessions: [Session]
    ) -> Stage1Evaluation {
        let startNs = DispatchTime.now().uptimeNanoseconds

        if session.isLocal {
            return Stage1Evaluation(
                result: SSHDoctorStageResult(
                    kind: .localConfigAndKeyHygiene,
                    status: .failed,
                    latencyMs: 0,
                    detail: "本地终端会话无需远程 SSH 连接诊断",
                    remediation: "请选择一个远程 SSH 会话进行连接诊断。"
                ),
                canContinueNetworkProbes: false,
                resolvedJumpHops: [],
                sensitiveJumpTokens: []
            )
        }

        do {
            try NativeSSHSession.validateDestination(username: session.username, host: session.host)
        } catch {
            return Stage1Evaluation(
                result: SSHDoctorStageResult(
                    kind: .localConfigAndKeyHygiene,
                    status: .failed,
                    latencyMs: 0,
                    detail: error.localizedDescription,
                    remediation: "请检查主机名与用户名：不能为空、不能以 '-' 开头，且不能包含空格或控制字符。"
                ),
                canContinueNetworkProbes: false,
                resolvedJumpHops: [],
                sensitiveJumpTokens: []
            )
        }

        guard (1...65535).contains(session.port) else {
            return Stage1Evaluation(
                result: SSHDoctorStageResult(
                    kind: .localConfigAndKeyHygiene,
                    status: .failed,
                    latencyMs: 0,
                    detail: "SSH 端口号无效 (\(session.port))，必须在 1 ~ 65535 之间",
                    remediation: "请在会话编辑中将端口号修改为有效范围（默认 22）。"
                ),
                canContinueNetworkProbes: false,
                resolvedJumpHops: [],
                sensitiveJumpTokens: []
            )
        }

        // Jump Host cycle & missing jump host validation
        var resolvedJumpHops: [Session] = []
        var sensitiveTokens: [String] = []
        let configuredJumpIDs = session.effectiveJumpServerChain
        if !configuredJumpIDs.isEmpty {
            let allPool = availableSessions.contains(where: { $0.id == session.id })
                ? availableSessions
                : (availableSessions + [session])
            if SSHArgumentBuilder.hasJumpCycle(
                startingAt: session.id,
                jumpChain: configuredJumpIDs,
                allSessions: allPool
            ) {
                return Stage1Evaluation(
                    result: SSHDoctorStageResult(
                        kind: .localConfigAndKeyHygiene,
                        status: .failed,
                        latencyMs: 0,
                        detail: "跳板机 (ProxyJump) 链路存在循环引用",
                        remediation: "请打开会话编辑 → 跳板机设置，解除相互指向的跳板主机环路。"
                    ),
                    canContinueNetworkProbes: false,
                    resolvedJumpHops: [],
                    sensitiveJumpTokens: []
                )
            }
            let resolved = SSHArgumentBuilder.resolveJumpChain(for: session, availableSessions: allPool)
            if resolved.hasCycle {
                return Stage1Evaluation(
                    result: SSHDoctorStageResult(
                        kind: .localConfigAndKeyHygiene,
                        status: .failed,
                        latencyMs: 0,
                        detail: "跳板机链路解析检测到环路",
                        remediation: "请检查并移除循环引用的跳板主机配置。"
                    ),
                    canContinueNetworkProbes: false,
                    resolvedJumpHops: [],
                    sensitiveJumpTokens: []
                )
            }
            if !availableSessions.isEmpty && resolved.hops.count < min(configuredJumpIDs.count, SSHArgumentBuilder.maxJumpHops) {
                return Stage1Evaluation(
                    result: SSHDoctorStageResult(
                        kind: .localConfigAndKeyHygiene,
                        status: .failed,
                        latencyMs: 0,
                        detail: "配置的跳板机不存在或已被删除",
                        remediation: "请在会话编辑中重新指定有效的跳板主机。"
                    ),
                    canContinueNetworkProbes: false,
                    resolvedJumpHops: [],
                    sensitiveJumpTokens: []
                )
            }
            for hop in resolved.hops {
                do {
                    try NativeSSHSession.validateDestination(username: hop.username, host: hop.host)
                    guard (1...65535).contains(hop.port) else {
                        throw NativeSSHSession.DestinationValidationError.invalidHost(hop.host)
                    }
                } catch {
                    return Stage1Evaluation(
                        result: SSHDoctorStageResult(
                            kind: .localConfigAndKeyHygiene,
                            status: .failed,
                            latencyMs: 0,
                            detail: "跳板机「\(hop.name)」的主机/用户名/端口配置无效",
                            remediation: "请先修复跳板机「\(hop.name)」的连接参数。"
                        ),
                        canContinueNetworkProbes: false,
                        resolvedJumpHops: [],
                        sensitiveJumpTokens: []
                    )
                }
                sensitiveTokens.append(hop.host)
                sensitiveTokens.append(hop.username)
            }
            resolvedJumpHops = resolved.hops
        }

        // Check non-fatal hygiene items (private key permissions, cert existence, IdentityAgent socket, custom options)
        var failures: [String] = []
        var warnings: [String] = []
        var remediations: [String] = []

        if let customOptions = session.customSSHOptions {
            for rawOpt in customOptions where !SSHArgumentBuilder.isValidCustomSSHOption(rawOpt) {
                warnings.append("自定义 SSH 选项 '\(rawOpt)' 格式不合规或属于受限指令，运行时将被忽略")
                remediations.append("请使用合法的 Key=Value 自定义 SSH 选项（不含空格注入或本地命令执行指令）。")
            }
        }

        switch session.authMethod {
        case .privateKey(let keyRef, _), .certificate(let keyRef, _, _):
            if !KeychainStore.isVaultPrivateKeyReference(keyRef) {
                let expandedKey = Self.expandTildePath(keyRef)
                let meta = driver.inspectFile(atPath: expandedKey)
                if !meta.exists {
                    failures.append("未找到私钥文件: \(expandedKey)")
                    remediations.append("请确认私钥路径存在，或在会话编辑中重新选择有效的私钥文件。")
                } else if meta.isDirectory {
                    failures.append("私钥路径指向了目录而非文件: \(expandedKey)")
                    remediations.append("请选择具体的私钥文件（例如 ~/.ssh/id_ed25519）。")
                } else {
                    let mode = meta.posixPermissions & 0o777
                    let octal = String(format: "%04o", mode)
                    if (mode & 0o077) != 0 {
                        failures.append("私钥文件权限过宽 (\(octal))，OpenSSH 会拒绝加载组/其他用户可读写的私钥")
                        remediations.append("请在终端执行以下命令收紧私钥权限：`\(Self.chmod600Command(forPath: expandedKey))`")
                    } else if (mode & 0o400) == 0 {
                        failures.append("私钥文件缺少当前用户读取权限 (\(octal))")
                        remediations.append("请执行：`\(Self.chmod600Command(forPath: expandedKey))`")
                    }
                }
            }

            if case .certificate(_, let certPath, _) = session.authMethod {
                let expandedCert = Self.expandTildePath(certPath)
                let certMeta = driver.inspectFile(atPath: expandedCert)
                if !certMeta.exists || certMeta.isDirectory {
                    failures.append("未找到有效的 SSH 证书文件: \(expandedCert)")
                    remediations.append("请确认 *-cert.pub 证书文件存在且路径正确。")
                }
            }
        case .agent:
            if let explicitAgent = session.identityAgentPath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicitAgent.isEmpty {
                if explicitAgent.lowercased() == "none" {
                    failures.append("会话认证方式为 SSH Agent，但 IdentityAgent 被设为 none")
                    remediations.append("请将 IdentityAgent 改为系统默认 / 1Password / Secretive，或改用私钥/密码认证。")
                }
            }
        case .password, .none:
            break
        }

        // Explicit IdentityAgent socket existence check
        if let rawAgent = session.identityAgentPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawAgent.isEmpty,
           rawAgent.lowercased() != "none" {
            let resolvedSocket: String?
            if rawAgent == "SSH_AUTH_SOCK" {
                resolvedSocket = driver.environmentVariable("SSH_AUTH_SOCK")?.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                resolvedSocket = Self.expandTildePath(rawAgent)
            }
            if let sock = resolvedSocket, !sock.isEmpty {
                let sockMeta = driver.inspectFile(atPath: sock)
                if !sockMeta.exists {
                    if session.authMethod == .agent {
                        failures.append("未找到配置的 IdentityAgent 套接字: \(sock)")
                    } else {
                        warnings.append("配置的 IdentityAgent 套接字当前不存在: \(sock)")
                    }
                    remediations.append("请确认对应的 SSH Agent（如 1Password SSH Agent / Secretive / ssh-agent）已启动。")
                }
            } else if session.authMethod == .agent {
                warnings.append("环境变量 SSH_AUTH_SOCK 未设置")
                remediations.append("请启动系统 ssh-agent 或在会话中指定私钥文件。")
            }
        } else if session.authMethod == .agent {
            if let envSock = driver.environmentVariable("SSH_AUTH_SOCK")?.trimmingCharacters(in: .whitespacesAndNewlines),
               !envSock.isEmpty {
                let sockMeta = driver.inspectFile(atPath: envSock)
                if !sockMeta.exists {
                    warnings.append("SSH_AUTH_SOCK 指向的套接字不存在: \(envSock)")
                    remediations.append("请检查本地 ssh-agent 状态或重启终端会话。")
                }
            }
        }

        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000)
        if !failures.isEmpty {
            return Stage1Evaluation(
                result: SSHDoctorStageResult(
                    kind: .localConfigAndKeyHygiene,
                    status: .failed,
                    latencyMs: elapsedMs,
                    detail: failures.joined(separator: "；"),
                    remediation: remediations.joined(separator: " ")
                ),
                canContinueNetworkProbes: true,
                resolvedJumpHops: resolvedJumpHops,
                sensitiveJumpTokens: sensitiveTokens
            )
        }
        if !warnings.isEmpty {
            return Stage1Evaluation(
                result: SSHDoctorStageResult(
                    kind: .localConfigAndKeyHygiene,
                    status: .warning,
                    latencyMs: elapsedMs,
                    detail: warnings.joined(separator: "；"),
                    remediation: remediations.joined(separator: " ")
                ),
                canContinueNetworkProbes: true,
                resolvedJumpHops: resolvedJumpHops,
                sensitiveJumpTokens: sensitiveTokens
            )
        }

        let jumpSummary = resolvedJumpHops.isEmpty ? "直连模式" : "经 \(resolvedJumpHops.count) 跳堡垒机"
        return Stage1Evaluation(
            result: SSHDoctorStageResult(
                kind: .localConfigAndKeyHygiene,
                status: .passed,
                latencyMs: elapsedMs,
                detail: "语法、凭据权限与路由配置正常（\(Self.describeAuthMethod(session.authMethod)) · \(jumpSummary)）"
            ),
            canContinueNetworkProbes: true,
            resolvedJumpHops: resolvedJumpHops,
            sensitiveJumpTokens: sensitiveTokens
        )
    }

    /// Evaluates Stage 4 SSH identification banner probe result into a structured stage diagnosis.
    public static func evaluateBannerStage(_ outcome: SSHDoctorBannerProbeResult) -> SSHDoctorStageResult {
        switch outcome {
        case .banner(let rawText, let ms), .nonSSHBanner(let rawText, let ms):
            let lines = rawText
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .components(separatedBy: "\n")
                .map { sanitizeBannerLine($0) }
                .filter { !$0.isEmpty }

            if let ssh2Line = lines.first(where: { $0.hasPrefix("SSH-2.0-") || $0.hasPrefix("SSH-1.99-") }) {
                return SSHDoctorStageResult(
                    kind: .sshProtocolBanner,
                    status: .passed,
                    latencyMs: ms,
                    detail: "SSH 协议横幅正常: \(ssh2Line)"
                )
            }
            if let ssh1Line = lines.first(where: { $0.hasPrefix("SSH-1.") }) {
                return SSHDoctorStageResult(
                    kind: .sshProtocolBanner,
                    status: .failed,
                    latencyMs: ms,
                    detail: "服务端仅返回已淘汰的 SSHv1 横幅 (\(ssh1Line))",
                    remediation: "现代 OpenSSH 已移除不安全的 SSHv1 支持，请升级远端 SSH 服务端至 SSH-2.0。"
                )
            }
            let preview = lines.first ?? sanitizeBannerLine(rawText)
            let upper = rawText.uppercased()
            if upper.contains("HTTP/1.") || upper.contains("HTTP/2") || upper.contains("<!DOCTYPE") || upper.contains("<HTML") {
                return SSHDoctorStageResult(
                    kind: .sshProtocolBanner,
                    status: .failed,
                    latencyMs: ms,
                    detail: "端口协议错配：检测到 HTTP Web 服务响应 (\(preview)) 而非 SSH 服务",
                    remediation: "目标端口实际运行的是 HTTP/Web 服务，请核对并修改会话的真实 SSH 监听端口。"
                )
            }
            return SSHDoctorStageResult(
                kind: .sshProtocolBanner,
                status: .failed,
                latencyMs: ms,
                detail: "端口协议不匹配：收到非 SSH-2.0 协议响应 (\(preview))",
                remediation: "目标端口未运行标准 SSH 服务（可能填错了业务服务端口或经过了 TLS 网关包装），请核实 SSH 端口号。"
            )

        case .eof(let ms):
            return SSHDoctorStageResult(
                kind: .sshProtocolBanner,
                status: .failed,
                latencyMs: ms,
                detail: "TCP 建立后连接被远端立即关闭 (EOF)，未收到 SSH-2.0 协议横幅",
                remediation: "常见于 TCP 反向代理/端口转发后端未就绪、fail2ban / tcpwrappers 封禁源 IP，或远端 sshd MaxStartups 并发连接满载。"
            )

        case .timedOut(let ms):
            return SSHDoctorStageResult(
                kind: .sshProtocolBanner,
                status: .failed,
                latencyMs: ms,
                detail: "等待服务端 SSH-2.0 协议横幅超时",
                remediation: "TCP 已连通但无 SSH 横幅返回：请确认该端口不是 HTTPS/TLS 端口，或排查防火墙应用层协议拦截与远端 sshd 负载。"
            )

        case .error(let reason, let ms):
            return SSHDoctorStageResult(
                kind: .sshProtocolBanner,
                status: .failed,
                latencyMs: ms,
                detail: "读取 SSH 协议横幅异常：\(reason)",
                remediation: "请检查网络链路稳定性或中间代理网关设置。"
            )
        }
    }

    /// Evaluates Stage 5 `/usr/bin/ssh -o BatchMode=yes` probe output into structured diagnosis & remediation.
    public static func evaluateAuthStage(
        output: SSHDoctorAuthProbeOutput,
        session: Session
    ) -> (SSHDoctorStageResult, SSHDoctorAuthClassification) {
        if output.exitCode == 0 {
            return (
                SSHDoctorStageResult(
                    kind: .authAndHostKeyProbe,
                    status: .passed,
                    latencyMs: output.durationMs,
                    detail: "主机指纹校验、加密套件协商与非交互登录认证全部通过"
                ),
                .authenticated
            )
        }

        let stderr = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = stderr.lowercased()

        // 1. Host key verification failed / MITM / KnownHosts mismatch
        if lower.contains("remote host identification has changed")
            || lower.contains("host key verification failed") {
            return (
                SSHDoctorStageResult(
                    kind: .authAndHostKeyProbe,
                    status: .failed,
                    latencyMs: output.durationMs,
                    detail: "主机密钥校验失败 (Host key verification failed / KnownHosts 指纹冲突)",
                    remediation: "远端服务器公钥与本地 known_hosts 记录不一致（可能重装了系统或存在中间人风险）。核实安全后可在「设置 → 已知主机」中移除旧指纹后重新连接。"
                ),
                .hostKeyMismatch
            )
        }

        // 2. Legacy host key / KEX / cipher algorithm negotiation mismatch
        if lower.contains("no matching host key type")
            || lower.contains("no matching key exchange")
            || lower.contains("no matching cipher")
            || lower.contains("no matching mac")
            || lower.contains("unable to negotiate") {
            let offered = extractTheirOffer(from: stderr)
            let firstOffer = offered?
                .split(separator: ",")
                .first
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .flatMap { $0.isEmpty ? nil : $0 }

            let reason: String
            let fix: String
            if lower.contains("no matching key exchange") {
                let kex = firstOffer ?? "diffie-hellman-group14-sha1"
                reason = "密钥交换算法不兼容\(offered.map { "（服务端提供: \($0)）" } ?? "")"
                fix = "远端 sshd 仅开启旧版密钥交换算法。可在会话「高级 → 自定义 SSH 选项」中添加 `KexAlgorithms=+\(kex)`（如伴随旧主机密钥可同时配置 `-o HostKeyAlgorithms=+ssh-rsa`）。"
            } else if lower.contains("no matching cipher") {
                let cipher = firstOffer ?? "aes128-cbc"
                reason = "对称加密算法协商失败\(offered.map { "（服务端提供: \($0)）" } ?? "")"
                fix = "可在会话自定义 SSH 选项中添加 `Ciphers=+\(cipher)`（或通过 `-o HostKeyAlgorithms=...` 对齐旧版设备算法）。"
            } else {
                let algo = firstOffer ?? "ssh-rsa"
                reason = "主机密钥算法协商失败\(offered.map { "（服务端提供: \($0)）" } ?? "")"
                fix = "远端仅提供旧版主机密钥算法。可在会话「高级 → 自定义 SSH 选项」中添加 `HostKeyAlgorithms=+\(algo)`（等效 `-o HostKeyAlgorithms=+\(algo)`）。"
            }
            return (
                SSHDoctorStageResult(
                    kind: .authAndHostKeyProbe,
                    status: .failed,
                    latencyMs: output.durationMs,
                    detail: reason,
                    remediation: fix
                ),
                .algorithmNegotiationFailed(reason: reason, offered: offered)
            )
        }

        // 3. Permission denied (publickey,password,...)
        if let methods = extractPermissionDeniedMethods(from: stderr) {
            let methodsText = methods.isEmpty ? "unknown" : methods.joined(separator: ",")
            if case .password = session.authMethod {
                let acceptsPassword = methods.contains("password") || methods.contains("keyboard-interactive")
                if acceptsPassword {
                    return (
                        SSHDoctorStageResult(
                            kind: .authAndHostKeyProbe,
                            status: .warning,
                            latencyMs: output.durationMs,
                            detail: "主机指纹与加密协商通过 · 服务端支持的认证方式: \(methodsText)（非交互探测不发送密码）",
                            remediation: "服务端已开启密码登录 (\(methodsText))。若交互连接仍失败，请在会话编辑中核对用户名与登录密码。"
                        ),
                        .permissionDenied(acceptedMethods: methods)
                    )
                } else {
                    return (
                        SSHDoctorStageResult(
                            kind: .authAndHostKeyProbe,
                            status: .failed,
                            latencyMs: output.durationMs,
                            detail: "认证方式不匹配：服务端仅接受 [\(methodsText)]，已禁用密码登录",
                            remediation: "远端 sshd_config 未允许密码认证，请将会话切换为 SSH 私钥或 SSH Agent 认证。"
                        ),
                        .permissionDenied(acceptedMethods: methods)
                    )
                }
            }

            let fix: String
            if session.passphraseRef != nil {
                fix = "服务端支持的认证方式: \(methodsText)。当前私钥受口令保护（BatchMode 不交互输入口令），请确认钥匙串中的私钥口令正确且远端 ~/.ssh/authorized_keys 已写入对应公钥。"
            } else {
                fix = "服务端支持的认证方式: \(methodsText)。请检查登录用户名是否正确、远端 ~/.ssh/authorized_keys 是否包含当前公钥，以及远端 ~/.ssh 目录(700)与 authorized_keys(600) 权限。"
            }
            return (
                SSHDoctorStageResult(
                    kind: .authAndHostKeyProbe,
                    status: .failed,
                    latencyMs: output.durationMs,
                    detail: "认证被拒绝 · 服务端支持的认证方式: \(methodsText)",
                    remediation: fix
                ),
                .permissionDenied(acceptedMethods: methods)
            )
        }

        // 4. Generic SSH transport / proxy / timeout failure
        let firstMeaningfulLine = stderr
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty && !$0.hasPrefix("Warning: Permanently added") })
            ?? "SSH 协商探测异常退出 (exit \(output.exitCode))"

        return (
            SSHDoctorStageResult(
                kind: .authAndHostKeyProbe,
                status: .failed,
                latencyMs: output.durationMs,
                detail: firstMeaningfulLine,
                remediation: "请检查跳板机链路、ProxyCommand 或远端 sshd 日志 (/var/log/auth.log)。"
            ),
            .connectionFailed(firstMeaningfulLine)
        )
    }

    // MARK: - Formatting & Parsing Helpers

    public static func chmod600Command(forPath path: String) -> String {
        let safeCharset = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._/-~")
        if path.unicodeScalars.allSatisfy({ safeCharset.contains($0) }) {
            return "chmod 600 \(path)"
        }
        let escaped = path.replacingOccurrences(of: "'", with: "'\\''")
        return "chmod 600 '\(escaped)'"
    }

    private static func expandTildePath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("~/") {
            return FileManager.default.homeDirectoryForCurrentUser.path + "/" + String(trimmed.dropFirst(2))
        }
        if trimmed == "~" {
            return FileManager.default.homeDirectoryForCurrentUser.path
        }
        return trimmed
    }

    private static func describeAuthMethod(_ method: SSHAuthMethod) -> String {
        switch method {
        case .password:
            return "密码认证 (Password)"
        case .privateKey(let ref, _):
            return KeychainStore.isVaultPrivateKeyReference(ref) ? "密钥保险库私钥 (Vault Key)" : "SSH 私钥文件 (PublicKey)"
        case .certificate:
            return "SSH 证书认证 (Certificate)"
        case .agent:
            return "SSH Agent 代理认证"
        case .none:
            return "无认证"
        }
    }

    private static func sanitizeBannerLine(_ raw: String) -> String {
        var scalars: [UnicodeScalar] = []
        for scalar in raw.unicodeScalars {
            if scalar.value >= 0x20 && scalar.value < 0x7F {
                scalars.append(scalar)
            }
            if scalars.count >= 120 { break }
        }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractTheirOffer(from stderr: String) -> String? {
        guard let range = stderr.range(of: "Their offer:", options: .caseInsensitive) else {
            return nil
        }
        let tail = stderr[range.upperBound...]
        let line = tail.prefix(while: { $0 != "\n" && $0 != "\r" })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : line
    }

    private static func extractPermissionDeniedMethods(from stderr: String) -> [String]? {
        guard let range = stderr.range(of: #"Permission denied \(([^)]*)\)"#, options: .regularExpression) else {
            if stderr.localizedCaseInsensitiveContains("permission denied") {
                return []
            }
            return nil
        }
        let matched = String(stderr[range])
        guard let openParen = matched.firstIndex(of: "("),
              let closeParen = matched.lastIndex(of: ")"),
              openParen < closeParen else {
            return []
        }
        let inside = matched[matched.index(after: openParen)..<closeParen]
        return inside
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
