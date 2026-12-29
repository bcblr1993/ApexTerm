import Foundation
import os

/// Validation errors for GitHub sync repository, branch, path, or endpoint configuration.
public enum GitHubSyncValidationError: LocalizedError, Equatable, Sendable {
    case invalidRepository(String)
    case invalidBranch(String)
    case invalidFilePath(String)
    case invalidAPIBaseURL(String)
    case missingToken

    public var errorDescription: String? {
        switch self {
        case .invalidRepository(let detail):
            return "GitHub 仓库地址无效：\(detail)"
        case .invalidBranch(let detail):
            return "GitHub 分支名称无效：\(detail)"
        case .invalidFilePath(let detail):
            return "GitHub 同步文件路径无效：\(detail)"
        case .invalidAPIBaseURL(let detail):
            return "GitHub API 地址无效：\(detail)"
        case .missingToken:
            return "尚未配置 GitHub Personal Access Token（请先在同步设置中保存令牌）"
        }
    }
}

/// Multi-source cloud storage backend backed by the GitHub REST Contents API
/// (`GET/PUT /repos/{owner}/{repo}/contents/{path}`) with SHA optimistic concurrency locking.
public final class GitHubSyncBackend: CloudStorageBackend, @unchecked Sendable {
    public let config: GitHubSyncConfig
    private let credentialStore: SyncCredentialStore
    private let urlSession: URLSession

    private let stateLock = NSLock()
    private var _cachedSHA: String?
    private var _lastModified: Date?

    public var sourceType: SyncSourceType { .githubRepo }

    public var backendDisplayName: String {
        if let coords = try? Self.parseRepository(config.repositoryInput) {
            return "GitHub · \(coords.fullName)"
        }
        return SyncSourceType.githubRepo.displayName
    }

    /// Cached remote blob SHA from the most recent GET or PUT, sent on subsequent PUTs for optimistic concurrency.
    public var cachedSHA: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _cachedSHA
    }

    /// Ephemeral URLSession with zero disk cache, no cookies, and HTTPS-only redirect protection.
    public static let defaultURLSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.httpShouldSetCookies = false
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        return URLSession(configuration: cfg, delegate: HTTPSOnlyRedirectDelegate.shared, delegateQueue: nil)
    }()

    public init(
        config: GitHubSyncConfig,
        credentialStore: SyncCredentialStore = KeychainSyncCredentialStore.shared,
        urlSession: URLSession = GitHubSyncBackend.defaultURLSession
    ) {
        self.config = config
        self.credentialStore = credentialStore
        self.urlSession = urlSession
    }

    // MARK: - Strict Parsing & Validation

    /// Parses user-supplied GitHub repository formats:
    /// - `https://github.com/owner/repo`
    /// - `https://github.com/owner/repo.git`
    /// - `git@github.com:owner/repo.git`
    /// - `owner/repo`
    public static func parseRepository(_ input: String) throws -> GitHubRepositoryCoordinates {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw GitHubSyncValidationError.invalidRepository("仓库地址不能为空")
        }
        guard !containsControlCharacters(trimmed), !trimmed.contains(where: \.isWhitespace) else {
            throw GitHubSyncValidationError.invalidRepository("包含非法空白或控制字符")
        }

        let ownerRepoPart: String
        if trimmed.hasPrefix("https://github.com/") {
            ownerRepoPart = String(trimmed.dropFirst("https://github.com/".count))
        } else if trimmed.hasPrefix("git@github.com:") {
            ownerRepoPart = String(trimmed.dropFirst("git@github.com:".count))
        } else if trimmed.contains("://") || trimmed.hasPrefix("git@") {
            throw GitHubSyncValidationError.invalidRepository("仅支持 https://github.com/owner/repo、git@github.com:owner/repo.git 或 owner/repo 格式")
        } else {
            ownerRepoPart = trimmed
        }

        var cleaned = ownerRepoPart
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        let segments = cleaned.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count == 2 else {
            throw GitHubSyncValidationError.invalidRepository("必须为 owner/repo 两段式格式")
        }

        let owner = String(segments[0])
        var repo = String(segments[1])
        if repo.hasSuffix(".git") {
            repo = String(repo.dropLast(4))
        }

        guard isValidOwner(owner) else {
            throw GitHubSyncValidationError.invalidRepository("无效的仓库所有者名称")
        }
        guard isValidRepo(repo) else {
            throw GitHubSyncValidationError.invalidRepository("无效的仓库名称")
        }

        return GitHubRepositoryCoordinates(owner: owner, repo: repo)
    }

    public static func validateBranch(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw GitHubSyncValidationError.invalidBranch("分支名不能为空")
        }
        guard trimmed.count <= 128,
              !containsControlCharacters(trimmed),
              !trimmed.contains(where: \.isWhitespace),
              !trimmed.contains(".."),
              !trimmed.contains("\\"),
              !trimmed.hasPrefix("/"),
              !trimmed.hasSuffix("/"),
              !trimmed.hasPrefix("."),
              !trimmed.hasSuffix(".") else {
            throw GitHubSyncValidationError.invalidBranch("包含非法字符或路径片段")
        }
        return trimmed
    }

    public static func validateFilePath(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw GitHubSyncValidationError.invalidFilePath("文件路径不能为空")
        }
        guard trimmed.count <= 512,
              !containsControlCharacters(trimmed),
              !trimmed.hasPrefix("/"),
              !trimmed.hasSuffix("/"),
              !trimmed.contains("\\") else {
            throw GitHubSyncValidationError.invalidFilePath("必须为合法的仓库内相对路径")
        }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty else {
            throw GitHubSyncValidationError.invalidFilePath("路径不能为空")
        }
        for part in parts {
            if part.isEmpty || part == "." || part == ".." {
                throw GitHubSyncValidationError.invalidFilePath("禁止空路径段或 '..' 路径穿越")
            }
        }
        return trimmed
    }

    public static func validateAPIBaseURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            throw GitHubSyncValidationError.invalidAPIBaseURL("API 地址必须为合法的 HTTPS URL")
        }
        return url
    }

    private static func containsControlCharacters(_ string: String) -> Bool {
        string.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    private static func isValidOwner(_ owner: String) -> Bool {
        guard !owner.isEmpty, owner.count <= 39, !owner.hasPrefix("-"), !owner.hasSuffix("-"), !owner.contains("--") else {
            return false
        }
        return owner.unicodeScalars.allSatisfy {
            ($0 >= "A" && $0 <= "Z") || ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "-"
        }
    }

    private static func isValidRepo(_ repo: String) -> Bool {
        guard !repo.isEmpty, repo.count <= 100, repo != ".", repo != "..", !repo.contains("..") else {
            return false
        }
        return repo.unicodeScalars.allSatisfy {
            ($0 >= "A" && $0 <= "Z")
                || ($0 >= "a" && $0 <= "z")
                || ($0 >= "0" && $0 <= "9")
                || $0 == "-" || $0 == "_" || $0 == "."
        }
    }

    // MARK: - CloudStorageBackend Conformance

    public func isCloudAvailable() -> Bool {
        guard (try? Self.parseRepository(config.repositoryInput)) != nil,
              (try? Self.validateBranch(config.branch)) != nil,
              (try? Self.validateFilePath(config.filePath)) != nil,
              (try? Self.validateAPIBaseURL(config.apiBaseURL)) != nil,
              let token = try? credentialStore.readSecret(forKey: config.keychainTokenRef),
              !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return true
    }

    public func isCloudAvailableAsync() async -> Bool {
        isCloudAvailable()
    }

    public func cloudVaultURL() -> URL? {
        guard let coords = try? Self.parseRepository(config.repositoryInput),
              let branch = try? Self.validateBranch(config.branch),
              let filePath = try? Self.validateFilePath(config.filePath) else {
            return nil
        }
        return URL(string: "https://github.com/\(coords.owner)/\(coords.repo)/blob/\(branch)/\(filePath)")
    }

    public func lastModifiedDate() -> Date? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastModified
    }

    public func readPayloadDataAsync() async throws -> Data? {
        let (coords, branch, filePath, baseURL, token) = try validatedRuntimeConfig()
        let url = try contentsEndpointURL(baseURL: baseURL, coords: coords, filePath: filePath, branchQuery: branch)

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 20
        applyStandardHeaders(to: &request, token: token)

        let (data, response) = try await performHTTPRequest(request)
        switch response.statusCode {
        case 200:
            struct ContentsResponse: Decodable {
                let sha: String
                let size: Int?
                let encoding: String?
                let content: String?
            }
            let decoded: ContentsResponse
            do {
                decoded = try JSONDecoder().decode(ContentsResponse.self, from: data)
            } catch {
                throw iCloudSyncError.payloadCorrupted("无法解析 GitHub Contents API 响应：\(error.localizedDescription)")
            }
            let payloadData: Data
            let needsBlobFallback = decoded.encoding?.lowercased() == "none"
                || decoded.content == nil
                || (decoded.content?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true && (decoded.size ?? 0) > 0)
            if needsBlobFallback {
                payloadData = try await fetchBlobPayload(
                    baseURL: baseURL,
                    coords: coords,
                    sha: decoded.sha,
                    token: token
                )
            } else {
                guard let rawBase64 = decoded.content else {
                    throw iCloudSyncError.payloadCorrupted("GitHub 文件响应缺少内容字段")
                }
                let normalizedB64 = rawBase64
                    .replacingOccurrences(of: "\n", with: "")
                    .replacingOccurrences(of: "\r", with: "")
                guard let decodedData = Data(base64Encoded: normalizedB64) else {
                    throw iCloudSyncError.payloadCorrupted("GitHub 返回的 Base64 文件内容损坏")
                }
                payloadData = decodedData
            }
            stateLock.withLock {
                _cachedSHA = decoded.sha
                _lastModified = Date()
            }
            return payloadData

        case 404:
            stateLock.withLock {
                _cachedSHA = nil
            }
            return nil

        case 401:
            throw iCloudSyncError.cloudUnavailable("GitHub 认证失败 (HTTP 401)：Personal Access Token 无效或已过期")

        case 403:
            throw iCloudSyncError.cloudUnavailable("GitHub 权限不足或触发速率限制 (HTTP 403)：请确认 Token 具备目标仓库 Contents 读写权限")

        default:
            let apiMsg = extractGitHubErrorMessage(from: data)
            throw iCloudSyncError.cloudUnavailable("读取 GitHub 同步文件失败 (HTTP \(response.statusCode))\(apiMsg.map { "：\($0)" } ?? "")")
        }
    }

    /// Fallback for vaults exceeding GitHub Contents API's 1 MB inline limit using the Git Blobs API.
    private func fetchBlobPayload(
        baseURL: URL,
        coords: GitHubRepositoryCoordinates,
        sha: String,
        token: String
    ) async throws -> Data {
        guard !sha.isEmpty, sha.allSatisfy({ $0.isHexDigit }) else {
            throw iCloudSyncError.payloadCorrupted("GitHub Blob SHA 无效")
        }
        var url = baseURL
        url.appendPathComponent("repos")
        url.appendPathComponent(coords.owner)
        url.appendPathComponent(coords.repo)
        url.appendPathComponent("git")
        url.appendPathComponent("blobs")
        url.appendPathComponent(sha)

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 30
        applyStandardHeaders(to: &request, token: token)

        let (data, response) = try await performHTTPRequest(request)
        guard response.statusCode == 200 else {
            let apiMsg = extractGitHubErrorMessage(from: data)
            throw iCloudSyncError.cloudUnavailable("通过 Git Blobs API 读取大体积同步文件失败 (HTTP \(response.statusCode))\(apiMsg.map { "：\($0)" } ?? "")")
        }
        struct BlobResponse: Decodable {
            let content: String?
            let encoding: String?
        }
        guard let blob = try? JSONDecoder().decode(BlobResponse.self, from: data),
              let rawBase64 = blob.content else {
            throw iCloudSyncError.payloadCorrupted("GitHub Blob API 响应缺少文件内容")
        }
        let normalizedB64 = rawBase64
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
        guard let payloadData = Data(base64Encoded: normalizedB64) else {
            throw iCloudSyncError.payloadCorrupted("GitHub Blob 返回的 Base64 文件内容损坏")
        }
        return payloadData
    }

    public func writePayloadDataAsync(_ data: Data) async throws {
        let (coords, branch, filePath, baseURL, token) = try validatedRuntimeConfig()
        let url = try contentsEndpointURL(baseURL: baseURL, coords: coords, filePath: filePath, branchQuery: nil)

        let currentSHA = stateLock.withLock { _cachedSHA }

        var bodyDict: [String: Any] = [
            "message": "chore(sync): update AetherTerm cloud vault",
            "content": data.base64EncodedString(),
            "branch": branch
        ]
        if let currentSHA, !currentSHA.isEmpty {
            bodyDict["sha"] = currentSHA
        }

        let bodyData = try JSONSerialization.data(withJSONObject: bodyDict, options: [.sortedKeys])

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.httpBody = bodyData
        request.timeoutInterval = 25
        applyStandardHeaders(to: &request, token: token)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let (respData, response) = try await performHTTPRequest(request)
        switch response.statusCode {
        case 200, 201:
            struct PutResponse: Decodable {
                struct ContentMeta: Decodable {
                    let sha: String
                }
                let content: ContentMeta?
            }
            let newSHA = (try? JSONDecoder().decode(PutResponse.self, from: respData))?.content?.sha
            stateLock.withLock {
                if let newSHA { _cachedSHA = newSHA }
                _lastModified = Date()
            }

        case 409, 422:
            // Invalidate stale SHA so the next sync refreshes from remote cleanly
            stateLock.withLock {
                _cachedSHA = nil
            }
            let apiMsg = extractGitHubErrorMessage(from: respData)
            throw iCloudSyncError.mergeFailed(
                "GitHub 远端文件发生 SHA 并发冲突 (HTTP \(response.statusCode))，请重新执行同步以拉取最新版本\(apiMsg.map { " (\($0))" } ?? "")"
            )

        case 401:
            throw iCloudSyncError.cloudUnavailable("GitHub 认证失败 (HTTP 401)：Personal Access Token 无效或已过期")

        case 403:
            throw iCloudSyncError.writeFailed("GitHub 写入被拒绝 (HTTP 403)：请确认 Token 具备目标仓库 Contents 写入权限")

        default:
            let apiMsg = extractGitHubErrorMessage(from: respData)
            throw iCloudSyncError.writeFailed("写入 GitHub 同步文件失败 (HTTP \(response.statusCode))\(apiMsg.map { "：\($0)" } ?? "")")
        }
    }

    public func readPayloadData() throws -> Data? {
        try runAsyncBlocking { try await self.readPayloadDataAsync() }
    }

    public func writePayloadData(_ data: Data) throws {
        try runAsyncBlocking { try await self.writePayloadDataAsync(data) }
    }

    public func removePayloadData() throws {
        stateLock.lock()
        _cachedSHA = nil
        stateLock.unlock()
    }

    // MARK: - Connection Test

    public func testConnection() async -> SyncConnectionTestResult {
        let start = Date()
        let runtime: (GitHubRepositoryCoordinates, String, String, URL, String)
        do {
            runtime = try validatedRuntimeConfig()
        } catch {
            return SyncConnectionTestResult(
                isSuccess: false,
                sourceType: .githubRepo,
                message: error.localizedDescription
            )
        }

        let (coords, branch, filePath, baseURL, token) = runtime
        guard let repoURL = URL(string: "\(baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/repos/\(coords.owner)/\(coords.repo)") else {
            return SyncConnectionTestResult(
                isSuccess: false,
                sourceType: .githubRepo,
                message: "无法构造 GitHub 仓库 API 地址"
            )
        }

        var request = URLRequest(url: repoURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        applyStandardHeaders(to: &request, token: token)

        do {
            let (data, response) = try await performHTTPRequest(request)
            let latencyMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            switch response.statusCode {
            case 200:
                struct RepoMeta: Decodable {
                    struct Permissions: Decodable { let push: Bool? }
                    let full_name: String?
                    let permissions: Permissions?
                }
                let meta = try? JSONDecoder().decode(RepoMeta.self, from: data)
                if let push = meta?.permissions?.push, !push {
                    return SyncConnectionTestResult(
                        isSuccess: false,
                        sourceType: .githubRepo,
                        message: "令牌仅有只读权限，缺少对 \(coords.fullName) 的写入权限",
                        detail: "请为 PAT 勾选 Contents: Read and write 权限",
                        latencyMs: latencyMs
                    )
                }
                return SyncConnectionTestResult(
                    isSuccess: true,
                    sourceType: .githubRepo,
                    message: "已连接 GitHub 仓库 \(meta?.full_name ?? coords.fullName)（分支 \(branch)）",
                    detail: "同步路径：\(filePath)",
                    latencyMs: latencyMs
                )
            case 401:
                return SyncConnectionTestResult(
                    isSuccess: false,
                    sourceType: .githubRepo,
                    message: "GitHub 认证失败 (HTTP 401)：令牌无效或已过期",
                    latencyMs: latencyMs
                )
            case 403:
                return SyncConnectionTestResult(
                    isSuccess: false,
                    sourceType: .githubRepo,
                    message: "GitHub 权限不足或触发速率限制 (HTTP 403)",
                    detail: extractGitHubErrorMessage(from: data),
                    latencyMs: latencyMs
                )
            case 404:
                return SyncConnectionTestResult(
                    isSuccess: false,
                    sourceType: .githubRepo,
                    message: "未找到仓库 \(coords.fullName) (HTTP 404)，或当前令牌无权访问该私有仓库",
                    latencyMs: latencyMs
                )
            default:
                return SyncConnectionTestResult(
                    isSuccess: false,
                    sourceType: .githubRepo,
                    message: "GitHub 连接异常 (HTTP \(response.statusCode))",
                    detail: extractGitHubErrorMessage(from: data),
                    latencyMs: latencyMs
                )
            }
        } catch {
            let latencyMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            return SyncConnectionTestResult(
                isSuccess: false,
                sourceType: .githubRepo,
                message: "连接 GitHub 失败：\(error.localizedDescription)",
                latencyMs: latencyMs
            )
        }
    }

    // MARK: - Helpers

    private func validatedRuntimeConfig() throws -> (GitHubRepositoryCoordinates, String, String, URL, String) {
        let coords: GitHubRepositoryCoordinates
        let branch: String
        let filePath: String
        let baseURL: URL
        do {
            coords = try Self.parseRepository(config.repositoryInput)
            branch = try Self.validateBranch(config.branch)
            filePath = try Self.validateFilePath(config.filePath)
            baseURL = try Self.validateAPIBaseURL(config.apiBaseURL)
        } catch {
            throw iCloudSyncError.cloudUnavailable(error.localizedDescription)
        }
        let rawToken = try? credentialStore.readSecret(forKey: config.keychainTokenRef)
        guard let token = rawToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            throw iCloudSyncError.cloudUnavailable(GitHubSyncValidationError.missingToken.localizedDescription)
        }
        return (coords, branch, filePath, baseURL, token)
    }

    private func contentsEndpointURL(
        baseURL: URL,
        coords: GitHubRepositoryCoordinates,
        filePath: String,
        branchQuery: String?
    ) throws -> URL {
        let baseStr = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let encodedPath = filePath
            .split(separator: "/")
            .map { segment in
                String(segment).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(segment)
            }
            .joined(separator: "/")
        var components = URLComponents(string: "\(baseStr)/repos/\(coords.owner)/\(coords.repo)/contents/\(encodedPath)")
        if let branchQuery {
            components?.queryItems = [URLQueryItem(name: "ref", value: branchQuery)]
        }
        guard let url = components?.url else {
            throw iCloudSyncError.cloudUnavailable("无法构造 GitHub Contents API URL")
        }
        return url
    }

    private func applyStandardHeaders(to request: inout URLRequest, token: String) {
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("AetherTerm", forHTTPHeaderField: "User-Agent")
    }

    private func performHTTPRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await urlSession.data(for: request)
        } catch {
            throw iCloudSyncError.cloudUnavailable("GitHub 网络请求失败：\(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else {
            throw iCloudSyncError.cloudUnavailable("GitHub 返回了非 HTTP 响应")
        }
        return (data, http)
    }

    private func extractGitHubErrorMessage(from data: Data) -> String? {
        struct ErrorBody: Decodable { let message: String? }
        guard let msg = try? JSONDecoder().decode(ErrorBody.self, from: data).message,
              !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return ApexLog.sanitize(msg)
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
            throw iCloudSyncError.cloudUnavailable("GitHub 同步任务异常中止")
        }
        return try result.get()
    }
}
