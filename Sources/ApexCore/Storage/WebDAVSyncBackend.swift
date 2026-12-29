import Foundation
import os

/// Validation errors for WebDAV sync endpoint, path, or credential configuration.
public enum WebDAVSyncValidationError: LocalizedError, Equatable, Sendable {
    case invalidBaseURL(String)
    case invalidRemoteFilePath(String)
    case missingUsername
    case invalidUsername(String)
    case missingSecret(WebDAVAuthMode)

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL(let detail):
            return "WebDAV 服务地址无效：\(detail)"
        case .invalidRemoteFilePath(let detail):
            return "WebDAV 远端文件路径无效：\(detail)"
        case .missingUsername:
            return "HTTP Basic 认证需要填写 WebDAV 用户名"
        case .invalidUsername(let detail):
            return "WebDAV 用户名无效：\(detail)"
        case .missingSecret(let mode):
            switch mode {
            case .basic:
                return "尚未在钥匙串中保存 WebDAV 应用专用密码（请先在同步设置中保存密码）"
            case .bearer:
                return "尚未在钥匙串中保存 WebDAV Bearer 访问令牌（请先在同步设置中保存令牌）"
            }
        }
    }
}

/// RFC 4918 WebDAV cloud storage backend supporting Nextcloud, ownCloud, Synology WebDAV,
/// Nutstore (坚果云), Apache/Nginx WebDAV, and self-hosted HTTPS WebDAV endpoints with
/// idempotent `MKCOL`, optional `.bak` backup, and `ETag` (`If-Match` / `412`) optimistic locking.
public final class WebDAVSyncBackend: CloudStorageBackend, @unchecked Sendable {
    /// Shared connection-reusing ephemeral URLSession with zero disk cache or cookie persistence.
    public static let defaultURLSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.httpShouldSetCookies = false
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 60
        return URLSession(configuration: cfg, delegate: HTTPSOnlyRedirectDelegate.shared, delegateQueue: nil)
    }()

    private static let propfindMinimalBody = Data(
        """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>
        """.utf8
    )

    private static let corruptedTimestampLock = NSLock()
    private static let corruptedTimestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f
    }()

    public let config: WebDAVSyncConfig
    private let credentialStore: SyncCredentialStore
    private let urlSession: URLSession

    private let stateLock = NSLock()
    private var _cachedETag: String?
    private var _lastReadData: Data?
    private var _lastModified: Date?

    public var sourceType: SyncSourceType { .webdav }

    public var backendDisplayName: String {
        if let baseURL = try? Self.validateBaseURL(config.baseURLString),
           let host = baseURL.host, !host.isEmpty {
            return "WebDAV · \(host)"
        }
        return SyncSourceType.webdav.displayName
    }

    /// Cached strong `ETag` from the latest `GET` or `PUT`, sent via `If-Match` on subsequent updates.
    public var cachedETag: String? {
        stateLock.withLock { _cachedETag }
    }

    public init(
        config: WebDAVSyncConfig,
        credentialStore: SyncCredentialStore = KeychainSyncCredentialStore.shared,
        urlSession: URLSession = WebDAVSyncBackend.defaultURLSession
    ) {
        self.config = config
        self.credentialStore = credentialStore
        self.urlSession = urlSession
    }

    // MARK: - Strict RFC 4918 / Security Validation

    /// Validates and normalizes a WebDAV base collection URL (always trailing `/`).
    /// Enforces `https://` for all remote hosts, permitting `http://` strictly for local loopback (`127.0.0.1`, `localhost`, `[::1]`).
    public static func validateBaseURL(_ raw: String) throws -> URL {
        guard !containsControlCharacters(raw) else {
            throw WebDAVSyncValidationError.invalidBaseURL("包含非法控制字符")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WebDAVSyncValidationError.invalidBaseURL("服务地址不能为空")
        }
        guard !trimmed.contains(where: \.isWhitespace) else {
            throw WebDAVSyncValidationError.invalidBaseURL("服务地址不能包含空白字符")
        }
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let rawHost = components.host,
              !rawHost.isEmpty else {
            throw WebDAVSyncValidationError.invalidBaseURL("请输入完整的 https:// WebDAV URL")
        }
        guard components.user == nil && components.password == nil else {
            throw WebDAVSyncValidationError.invalidBaseURL("禁止在 URL 中内嵌账号密码，请使用下方认证配置与钥匙串")
        }
        guard components.query == nil && components.fragment == nil else {
            throw WebDAVSyncValidationError.invalidBaseURL("基础地址不能包含查询参数 (?) 或片段 (#)")
        }
        if let port = components.port, (port < 1 || port > 65535) {
            throw WebDAVSyncValidationError.invalidBaseURL("端口号超出合法范围 (1-65535)")
        }

        switch scheme {
        case "https":
            break
        case "http":
            guard isLoopbackHost(rawHost) else {
                throw WebDAVSyncValidationError.invalidBaseURL("远端 WebDAV 必须使用 HTTPS 加密传输（仅本机回环 127.0.0.1 / localhost 允许 HTTP）")
            }
        default:
            throw WebDAVSyncValidationError.invalidBaseURL("仅支持 https:// 协议（或本机测试 http://localhost）")
        }

        let decodedPath = components.path
        guard !decodedPath.contains("\\") else {
            throw WebDAVSyncValidationError.invalidBaseURL("路径不能包含反斜杠")
        }
        for segment in decodedPath.split(separator: "/") {
            if segment == "." || segment == ".." {
                throw WebDAVSyncValidationError.invalidBaseURL("基础路径禁止包含 '.' 或 '..'")
            }
        }

        if components.path.isEmpty {
            components.path = "/"
        } else if !components.path.hasSuffix("/") {
            components.path += "/"
        }

        guard let normalizedURL = components.url else {
            throw WebDAVSyncValidationError.invalidBaseURL("无法构造合法的 WebDAV URL")
        }
        return normalizedURL
    }

    /// Validates a relative file path inside the WebDAV root (default `AetherTerm/cloud_vault.json`).
    /// Rejects `..` traversal, leading/trailing slashes, backslashes, control chars, and query/fragment injection.
    public static func validateRemoteFilePath(_ raw: String) throws -> String {
        guard !containsControlCharacters(raw) else {
            throw WebDAVSyncValidationError.invalidRemoteFilePath("包含非法控制字符")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WebDAVSyncValidationError.invalidRemoteFilePath("远端文件路径不能为空")
        }
        guard trimmed.count <= 512 else {
            throw WebDAVSyncValidationError.invalidRemoteFilePath("远端文件路径过长")
        }
        guard !trimmed.hasPrefix("/"),
              !trimmed.hasSuffix("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("?"),
              !trimmed.contains("#") else {
            throw WebDAVSyncValidationError.invalidRemoteFilePath("必须为合法的相对文件路径，且不含 '/' 前后缀、'\\'、'?' 或 '#'")
        }
        let lower = trimmed.lowercased()
        guard !lower.contains("%2e%2e"), !lower.contains("%00"), !lower.contains("%2f"), !lower.contains("%5c") else {
            throw WebDAVSyncValidationError.invalidRemoteFilePath("禁止编码路径穿越字符")
        }

        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty else {
            throw WebDAVSyncValidationError.invalidRemoteFilePath("远端文件路径不能为空")
        }
        for segment in segments {
            if segment.isEmpty || segment == "." || segment == ".." {
                throw WebDAVSyncValidationError.invalidRemoteFilePath("禁止空路径段或 '..' 路径穿越")
            }
        }
        return trimmed
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        let cleaned = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        return cleaned == "127.0.0.1" || cleaned == "localhost" || cleaned == "::1"
    }

    private static func containsControlCharacters(_ string: String) -> Bool {
        string.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// Returns strong ETag suitable for RFC 7232 `If-Match`, filtering out empty or weak (`W/...`) ETags.
    private static func normalizeStrongETag(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        if trimmed.hasPrefix("W/") || trimmed.hasPrefix("w/") {
            return nil
        }
        return trimmed
    }

    // MARK: - CloudStorageBackend Conformance

    public func isCloudAvailable() -> Bool {
        (try? validatedRuntimeConfig()) != nil
    }

    public func isCloudAvailableAsync() async -> Bool {
        isCloudAvailable()
    }

    public func cloudVaultURL() -> URL? {
        guard let baseURL = try? Self.validateBaseURL(config.baseURLString),
              let filePath = try? Self.validateRemoteFilePath(config.remoteFilePath) else {
            return nil
        }
        let segments = filePath.split(separator: "/").map(String.init)
        return try? buildResourceURL(baseURL: baseURL, segments: segments, isDirectory: false)
    }

    public func lastModifiedDate() -> Date? {
        stateLock.withLock { _lastModified }
    }

    public func readPayloadDataAsync() async throws -> Data? {
        let runtime = try validatedRuntimeConfigOrSyncError()
        let fileURL = try buildResourceURL(baseURL: runtime.baseURL, segments: runtime.pathSegments, isDirectory: false)

        var request = makeRequest(url: fileURL, method: "GET", authHeader: runtime.authorizationHeader, timeout: 20)
        request.setValue("application/json, application/octet-stream;q=0.9, */*;q=0.8", forHTTPHeaderField: "Accept")

        let (data, response) = try await performHTTPRequest(request)
        switch response.statusCode {
        case 200:
            let strongETag = Self.normalizeStrongETag(response.value(forHTTPHeaderField: "ETag"))
            stateLock.withLock {
                _cachedETag = strongETag
                _lastReadData = data
                _lastModified = Date()
            }
            return data

        case 404:
            stateLock.withLock {
                _cachedETag = nil
                _lastReadData = nil
            }
            return nil

        case 401:
            throw iCloudSyncError.cloudUnavailable(
                "WebDAV 认证失败 (HTTP 401)：请检查用户名与应用专用密码（如坚果云/Nextcloud 应用密码）或访问令牌"
            )

        case 403:
            throw iCloudSyncError.cloudUnavailable(
                "WebDAV 访问被拒绝 (HTTP 403)：请确认该账号已开启 WebDAV 权限且具备读取权限"
            )

        default:
            throw iCloudSyncError.cloudUnavailable("读取 WebDAV 同步文件失败 (HTTP \(response.statusCode))")
        }
    }

    public func writePayloadDataAsync(_ data: Data) async throws {
        let runtime = try validatedRuntimeConfigOrSyncError()

        // 1. Ensure parent collection directories exist via idempotent MKCOL
        try await ensureParentCollectionsExist(runtime: runtime)

        // 2. Optionally upload .bak copy of previous known-good payload before updating existing resource
        let snapshot = stateLock.withLock { (_cachedETag, _lastReadData) }
        if config.writeBackupCopy, let previousData = snapshot.1 {
            var bakSegments = runtime.pathSegments
            if let last = bakSegments.popLast() {
                bakSegments.append("\(last).bak")
                if let bakURL = try? buildResourceURL(baseURL: runtime.baseURL, segments: bakSegments, isDirectory: false) {
                    var bakReq = makeRequest(url: bakURL, method: "PUT", authHeader: runtime.authorizationHeader, timeout: 20)
                    bakReq.httpBody = previousData
                    bakReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    _ = try? await performHTTPRequest(bakReq)
                }
            }
        }

        // 3. PUT updated vault JSON with If-Match: <cachedETag> optimistic concurrency guard
        let fileURL = try buildResourceURL(baseURL: runtime.baseURL, segments: runtime.pathSegments, isDirectory: false)
        var putReq = makeRequest(url: fileURL, method: "PUT", authHeader: runtime.authorizationHeader, timeout: 25)
        putReq.httpBody = data
        putReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let expectedETag = snapshot.0, !expectedETag.isEmpty {
            putReq.setValue(expectedETag, forHTTPHeaderField: "If-Match")
        }

        let (_, response) = try await performHTTPRequest(putReq)
        switch response.statusCode {
        case 200, 201, 204:
            let updatedETag = Self.normalizeStrongETag(response.value(forHTTPHeaderField: "ETag"))
            stateLock.withLock {
                // Always replace (or clear when server omits ETag on 204) so stale ETags never linger
                _cachedETag = updatedETag
                _lastReadData = data
                _lastModified = Date()
            }

        case 412:
            stateLock.withLock {
                _cachedETag = nil
            }
            throw iCloudSyncError.mergeFailed(
                "WebDAV 远端文件发生 ETag 并发写入冲突 (HTTP 412 Precondition Failed)，请重新执行同步以拉取合并最新版本"
            )

        case 401:
            throw iCloudSyncError.cloudUnavailable(
                "WebDAV 认证失败 (HTTP 401)：请检查用户名与应用专用密码或访问令牌"
            )

        case 403:
            throw iCloudSyncError.writeFailed(
                "WebDAV 写入被拒绝 (HTTP 403)：请确认账号对目标目录具备写入权限"
            )

        case 423:
            throw iCloudSyncError.writeFailed(
                "WebDAV 远端文件当前处于锁定状态 (HTTP 423 Locked)，请稍后重试"
            )

        case 507:
            throw iCloudSyncError.writeFailed(
                "WebDAV 远端存储配额不足 (HTTP 507 Insufficient Storage)"
            )

        default:
            throw iCloudSyncError.writeFailed("写入 WebDAV 同步文件失败 (HTTP \(response.statusCode))")
        }
    }

    public func readPayloadData() throws -> Data? {
        try runAsyncBlocking { try await self.readPayloadDataAsync() }
    }

    public func writePayloadData(_ data: Data) throws {
        try runAsyncBlocking { try await self.writePayloadDataAsync(data) }
    }

    public func removePayloadData() throws {
        stateLock.withLock {
            _cachedETag = nil
            _lastReadData = nil
        }
    }

    @discardableResult
    public func backupCorruptedPayload(_ rawData: Data) async -> URL? {
        guard let runtime = try? validatedRuntimeConfig() else {
            return nil
        }
        try? await ensureParentCollectionsExist(runtime: runtime)

        let timestamp = Self.corruptedTimestampLock.withLock {
            Self.corruptedTimestampFormatter.string(from: Date())
        }

        var backupSegments = runtime.pathSegments
        guard let fileName = backupSegments.popLast() else { return nil }
        backupSegments.append("\(fileName).corrupted.\(timestamp)")

        guard let backupURL = try? buildResourceURL(baseURL: runtime.baseURL, segments: backupSegments, isDirectory: false) else {
            return nil
        }
        var request = makeRequest(url: backupURL, method: "PUT", authHeader: runtime.authorizationHeader, timeout: 20)
        request.httpBody = rawData
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        do {
            let (_, response) = try await performHTTPRequest(request)
            if (200...299).contains(response.statusCode) {
                return backupURL
            }
            ApexLog.sync.warning("WebDAV corrupted payload backup returned HTTP \(response.statusCode)")
            return nil
        } catch {
            ApexLog.sync.warning("WebDAV corrupted payload backup failed: \(ApexLog.sanitize(error.localizedDescription), privacy: .public)")
            return nil
        }
    }

    // MARK: - Connection Test (PROPFIND Depth: 0 + Parent Folder Check)

    public func testConnection() async -> SyncConnectionTestResult {
        let start = Date()
        let runtime: ValidatedRuntime
        do {
            runtime = try validatedRuntimeConfig()
        } catch {
            return SyncConnectionTestResult(
                isSuccess: false,
                sourceType: .webdav,
                message: error.localizedDescription
            )
        }

        do {
            // Step 1: PROPFIND Depth: 0 on base WebDAV endpoint
            var baseReq = makeRequest(url: runtime.baseURL, method: "PROPFIND", authHeader: runtime.authorizationHeader, timeout: 15)
            baseReq.setValue("0", forHTTPHeaderField: "Depth")
            baseReq.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
            baseReq.httpBody = Self.propfindMinimalBody

            let (_, baseResp) = try await performHTTPRequest(baseReq)
            let baseLatencyMs = max(0, Int(Date().timeIntervalSince(start) * 1000))

            switch baseResp.statusCode {
            case 200, 207:
                break
            case 401:
                return SyncConnectionTestResult(
                    isSuccess: false,
                    sourceType: .webdav,
                    message: "WebDAV 认证失败 (HTTP 401)：用户名或应用密码/令牌无效",
                    detail: "坚果云与开启 2FA 的 Nextcloud 请使用“应用专用密码”而非主登录密码",
                    latencyMs: baseLatencyMs
                )
            case 403:
                return SyncConnectionTestResult(
                    isSuccess: false,
                    sourceType: .webdav,
                    message: "WebDAV 权限被拒绝 (HTTP 403)：请确认服务端已为当前账号启用 WebDAV",
                    latencyMs: baseLatencyMs
                )
            case 404:
                return SyncConnectionTestResult(
                    isSuccess: false,
                    sourceType: .webdav,
                    message: "WebDAV 基础路径不存在 (HTTP 404)：请检查服务端端点 URL",
                    detail: "例如坚果云路径应包含 /dav/，Nextcloud 应包含 /remote.php/dav/files/<用户名>/",
                    latencyMs: baseLatencyMs
                )
            case 405:
                return SyncConnectionTestResult(
                    isSuccess: false,
                    sourceType: .webdav,
                    message: "目标地址不支持 WebDAV PROPFIND (HTTP 405)",
                    detail: "请确认 URL 指向 WebDAV 挂载路径而非普通网页地址",
                    latencyMs: baseLatencyMs
                )
            default:
                return SyncConnectionTestResult(
                    isSuccess: false,
                    sourceType: .webdav,
                    message: "WebDAV 连接异常 (HTTP \(baseResp.statusCode))",
                    latencyMs: baseLatencyMs
                )
            }

            // Step 2: Check parent folder accessibility when remoteFilePath contains subdirectories
            let parentSegments = Array(runtime.pathSegments.dropLast())
            var folderStatusNote = "根目录已就绪"
            if !parentSegments.isEmpty {
                let parentURL = try buildResourceURL(baseURL: runtime.baseURL, segments: parentSegments, isDirectory: true)
                var parentReq = makeRequest(url: parentURL, method: "PROPFIND", authHeader: runtime.authorizationHeader, timeout: 15)
                parentReq.setValue("0", forHTTPHeaderField: "Depth")
                parentReq.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
                parentReq.httpBody = Self.propfindMinimalBody

                let (_, parentResp) = try await performHTTPRequest(parentReq)
                let totalLatencyMs = max(0, Int(Date().timeIntervalSince(start) * 1000))

                switch parentResp.statusCode {
                case 200, 207:
                    folderStatusNote = "同步目录已存在且可访问"
                case 404:
                    folderStatusNote = "首次同步时将通过 MKCOL 自动创建父目录"
                case 401:
                    return SyncConnectionTestResult(
                        isSuccess: false,
                        sourceType: .webdav,
                        message: "WebDAV 子目录认证失败 (HTTP 401)",
                        latencyMs: totalLatencyMs
                    )
                case 403:
                    return SyncConnectionTestResult(
                        isSuccess: false,
                        sourceType: .webdav,
                        message: "WebDAV 同步子目录无访问权限 (HTTP 403)",
                        detail: "目标目录：\(parentSegments.joined(separator: "/"))",
                        latencyMs: totalLatencyMs
                    )
                default:
                    return SyncConnectionTestResult(
                        isSuccess: false,
                        sourceType: .webdav,
                        message: "检查 WebDAV 父目录状态异常 (HTTP \(parentResp.statusCode))",
                        latencyMs: totalLatencyMs
                    )
                }
            }

            let latencyMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            let hostLabel = runtime.baseURL.host ?? runtime.baseURL.absoluteString
            return SyncConnectionTestResult(
                isSuccess: true,
                sourceType: .webdav,
                message: "已连接 WebDAV 服务 \(hostLabel)",
                detail: "同步路径：\(runtime.remoteFilePath)（\(folderStatusNote)）",
                latencyMs: latencyMs
            )
        } catch {
            let latencyMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            return SyncConnectionTestResult(
                isSuccess: false,
                sourceType: .webdav,
                message: "连接 WebDAV 服务器失败：\(error.localizedDescription)",
                latencyMs: latencyMs
            )
        }
    }

    // MARK: - Internal Protocol Helpers

    private struct ValidatedRuntime: Sendable {
        let baseURL: URL
        let remoteFilePath: String
        let pathSegments: [String]
        let authorizationHeader: String
    }

    private static let segmentAllowedCharacters: CharacterSet = {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?;")
        return allowed
    }()

    private func validatedRuntimeConfig() throws -> ValidatedRuntime {
        let baseURL = try Self.validateBaseURL(config.baseURLString)
        let remoteFilePath = try Self.validateRemoteFilePath(config.remoteFilePath)
        let segments = remoteFilePath.split(separator: "/").map(String.init)

        let rawSecret = try? credentialStore.readWebDAVSecret(for: config)
        guard let secret = rawSecret?.trimmingCharacters(in: .whitespacesAndNewlines),
              !secret.isEmpty,
              !Self.containsControlCharacters(secret) else {
            throw WebDAVSyncValidationError.missingSecret(config.authMode)
        }

        let authHeader: String
        switch config.authMode {
        case .basic:
            let trimmedUser = config.username.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedUser.isEmpty else {
                throw WebDAVSyncValidationError.missingUsername
            }
            guard !Self.containsControlCharacters(trimmedUser), !trimmedUser.contains(":") else {
                throw WebDAVSyncValidationError.invalidUsername("不能包含冒号 ':' 或控制字符")
            }
            let encoded = Data("\(trimmedUser):\(secret)".utf8).base64EncodedString()
            authHeader = "Basic \(encoded)"

        case .bearer:
            authHeader = "Bearer \(secret)"
        }

        return ValidatedRuntime(
            baseURL: baseURL,
            remoteFilePath: remoteFilePath,
            pathSegments: segments,
            authorizationHeader: authHeader
        )
    }

    private func validatedRuntimeConfigOrSyncError() throws -> ValidatedRuntime {
        do {
            return try validatedRuntimeConfig()
        } catch {
            throw iCloudSyncError.cloudUnavailable(error.localizedDescription)
        }
    }

    private func ensureParentCollectionsExist(runtime: ValidatedRuntime) async throws {
        let parentSegments = Array(runtime.pathSegments.dropLast())
        guard !parentSegments.isEmpty else { return }

        var prefix: [String] = []
        prefix.reserveCapacity(parentSegments.count)

        for folder in parentSegments {
            prefix.append(folder)
            let dirURL = try buildResourceURL(baseURL: runtime.baseURL, segments: prefix, isDirectory: true)
            let req = makeRequest(url: dirURL, method: "MKCOL", authHeader: runtime.authorizationHeader, timeout: 15)
            let (_, resp) = try await performHTTPRequest(req)
            switch resp.statusCode {
            case 200, 201, 204, 301, 405:
                // 201 Created; 405/200/204/301 indicate collection already exists per RFC 4918 / Apache / Nginx / Nextcloud / Nutstore
                continue
            case 401:
                throw iCloudSyncError.cloudUnavailable(
                    "WebDAV 认证失败 (HTTP 401)：请检查用户名与应用专用密码或访问令牌"
                )
            case 403:
                throw iCloudSyncError.writeFailed(
                    "WebDAV 创建目录被拒绝 (HTTP 403)：无权创建目录 \(prefix.joined(separator: "/"))"
                )
            default:
                throw iCloudSyncError.writeFailed(
                    "WebDAV 创建父目录 \(prefix.joined(separator: "/")) 失败 (HTTP \(resp.statusCode))"
                )
            }
        }
    }

    private func buildResourceURL(baseURL: URL, segments: [String], isDirectory: Bool) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw iCloudSyncError.cloudUnavailable("无法解析 WebDAV 基础 URL")
        }
        let encodedSegments = segments.map { seg in
            seg.addingPercentEncoding(withAllowedCharacters: Self.segmentAllowedCharacters) ?? seg
        }
        var basePath = components.percentEncodedPath
        if basePath.isEmpty {
            basePath = "/"
        } else if !basePath.hasSuffix("/") {
            basePath += "/"
        }
        var joined = basePath + encodedSegments.joined(separator: "/")
        if isDirectory && !joined.hasSuffix("/") {
            joined += "/"
        }
        components.percentEncodedPath = joined
        guard let url = components.url else {
            throw iCloudSyncError.cloudUnavailable("无法构造 WebDAV 资源 URL")
        }
        return url
    }

    private func makeRequest(url: URL, method: String, authHeader: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("AetherTerm", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func performHTTPRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await urlSession.data(for: request)
        } catch {
            throw iCloudSyncError.cloudUnavailable("WebDAV 网络请求失败：\(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else {
            throw iCloudSyncError.cloudUnavailable("WebDAV 服务端返回了非 HTTP 响应")
        }
        return (data, http)
    }

    private func runAsyncBlocking<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
        let box = OSAllocatedUnfairLock<Result<T, Error>?>(initialState: nil)
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                let value = try await operation()
                box.withLock { $0 = .success(value) }
            } catch {
                box.withLock { $0 = .failure(error) }
            }
            sem.signal()
        }
        sem.wait()
        guard let result = box.withLock({ $0 }) else {
            throw iCloudSyncError.cloudUnavailable("同步任务异常中止")
        }
        return try result.get()
    }
}
