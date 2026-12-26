import Foundation

/// Supported cloud synchronization backends for AetherTerm.
public enum SyncSourceType: String, Codable, CaseIterable, Sendable, Identifiable {
    case iCloud = "icloud"
    case customSFTP = "custom_sftp"
    case githubRepo = "github_repo"
    case webdav = "webdav"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .iCloud: return "iCloud Drive"
        case .customSFTP: return "自定义 SFTP 服务器"
        case .githubRepo: return "GitHub 仓库"
        case .webdav: return "WebDAV / 私有云"
        }
    }

    public var shortName: String {
        switch self {
        case .iCloud: return "iCloud"
        case .customSFTP: return "SFTP"
        case .githubRepo: return "GitHub"
        case .webdav: return "WebDAV"
        }
    }

    public var iconName: String {
        switch self {
        case .iCloud: return "icloud.fill"
        case .customSFTP: return "server.rack"
        case .githubRepo: return "arrow.triangle.branch"
        case .webdav: return "externaldrive.badge.icloud"
        }
    }

    public var subtitle: String {
        switch self {
        case .iCloud:
            return "使用个人 macOS iCloud Drive 自动在多台 Mac 间双向同步配置"
        case .customSFTP:
            return "将脱敏配置原子写入自有 SSH / SFTP 服务器（支持已有主机或自定义端点）"
        case .githubRepo:
            return "通过 GitHub REST API 同步至个人私有仓库（支持 SHA 乐观并发锁）"
        case .webdav:
            return "同步至 Nextcloud、坚果云、群晖 NAS 或自建 HTTPS WebDAV（支持 ETag 乐观并发锁）"
        }
    }
}

/// Configurable periodic automatic sync interval.
public enum SyncIntervalOption: String, Codable, CaseIterable, Sendable, Identifiable {
    case fifteenMinutes = "15m"
    case thirtyMinutes = "30m"
    case oneHour = "60m"
    case manualOnly = "manual"

    public var id: String { rawValue }

    public var intervalSeconds: TimeInterval? {
        switch self {
        case .fifteenMinutes: return 900
        case .thirtyMinutes: return 1800
        case .oneHour: return 3600
        case .manualOnly: return nil
        }
    }

    public var displayName: String {
        switch self {
        case .fifteenMinutes: return "每 15 分钟"
        case .thirtyMinutes: return "每 30 分钟"
        case .oneHour: return "每 1 小时"
        case .manualOnly: return "仅手动"
        }
    }
}

/// Authentication mode for a custom SFTP sync server (when not referencing an existing `Session`).
public enum SFTPSyncAuthMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case agent = "agent"
    case privateKey = "private_key"
    case password = "password"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .agent: return "SSH Agent"
        case .privateKey: return "私钥文件"
        case .password: return "密码认证"
        }
    }
}

/// Non-secret configuration for the custom SFTP sync backend.
/// Passwords and passphrases are NEVER stored here — only Keychain account references.
public struct SFTPSyncConfig: Codable, Equatable, Sendable {
    public static let defaultRemotePath = "~/.aetherterm/cloud_vault.json"
    public static let defaultPasswordKeychainRef = "sync.sftp.password"
    public static let defaultPassphraseKeychainRef = "sync.sftp.passphrase"

    /// Optional reference to an existing saved `Session` in `SessionStore`.
    public var sessionId: UUID?
    public var host: String
    public var port: Int
    public var username: String
    public var authMode: SFTPSyncAuthMode
    public var privateKeyPath: String
    public var remotePath: String
    public var keychainPasswordRef: String
    public var keychainPassphraseRef: String

    public init(
        sessionId: UUID? = nil,
        host: String = "",
        port: Int = 22,
        username: String = "",
        authMode: SFTPSyncAuthMode = .agent,
        privateKeyPath: String = "",
        remotePath: String = SFTPSyncConfig.defaultRemotePath,
        keychainPasswordRef: String = SFTPSyncConfig.defaultPasswordKeychainRef,
        keychainPassphraseRef: String = SFTPSyncConfig.defaultPassphraseKeychainRef
    ) {
        self.sessionId = sessionId
        self.host = host
        self.port = port
        self.username = username
        self.authMode = authMode
        self.privateKeyPath = privateKeyPath
        self.remotePath = remotePath
        self.keychainPasswordRef = keychainPasswordRef
        self.keychainPassphraseRef = keychainPassphraseRef
    }
}

/// Parsed owner/repo coordinates for a GitHub repository.
public struct GitHubRepositoryCoordinates: Equatable, Sendable {
    public let owner: String
    public let repo: String

    public var fullName: String { "\(owner)/\(repo)" }

    public init(owner: String, repo: String) {
        self.owner = owner
        self.repo = repo
    }
}

/// Non-secret configuration for the GitHub Contents API sync backend.
/// The Personal Access Token is strictly stored in Keychain under `keychainTokenRef`.
public struct GitHubSyncConfig: Codable, Equatable, Sendable {
    public static let defaultBranch = "main"
    public static let defaultFilePath = "aetherterm/cloud_vault.json"
    public static let defaultTokenKeychainRef = "sync.github.pat"
    public static let defaultAPIBaseURL = "https://api.github.com"

    public var repositoryInput: String
    public var branch: String
    public var filePath: String
    public var keychainTokenRef: String
    public var apiBaseURL: String

    public init(
        repositoryInput: String = "",
        branch: String = GitHubSyncConfig.defaultBranch,
        filePath: String = GitHubSyncConfig.defaultFilePath,
        keychainTokenRef: String = GitHubSyncConfig.defaultTokenKeychainRef,
        apiBaseURL: String = GitHubSyncConfig.defaultAPIBaseURL
    ) {
        self.repositoryInput = repositoryInput
        self.branch = branch
        self.filePath = filePath
        self.keychainTokenRef = keychainTokenRef
        self.apiBaseURL = apiBaseURL
    }
}

/// Authentication mode for RFC 4918 WebDAV synchronization endpoints.
public enum WebDAVAuthMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case basic = "basic"
    case bearer = "bearer"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .basic: return "账号与应用密码 (Basic)"
        case .bearer: return "Bearer 访问令牌"
        }
    }
}

/// Non-secret configuration for the WebDAV sync backend.
/// Passwords, app-passwords, and bearer tokens are strictly stored in Keychain via `SyncCredentialStore`.
public struct WebDAVSyncConfig: Codable, Equatable, Sendable {
    public static let defaultRemoteFilePath = "AetherTerm/cloud_vault.json"
    public static let defaultPasswordKeychainRef = "sync.webdav.password"
    public static let defaultTokenKeychainRef = "sync.webdav.token"

    public var baseURLString: String
    public var remoteFilePath: String
    public var authMode: WebDAVAuthMode
    public var username: String
    public var writeBackupCopy: Bool
    public var keychainPasswordRef: String
    public var keychainTokenRef: String

    /// Active Keychain reference corresponding to the selected `authMode`.
    public var activeKeychainRef: String {
        switch authMode {
        case .basic: return keychainPasswordRef
        case .bearer: return keychainTokenRef
        }
    }

    public init(
        baseURLString: String = "",
        remoteFilePath: String = WebDAVSyncConfig.defaultRemoteFilePath,
        authMode: WebDAVAuthMode = .basic,
        username: String = "",
        writeBackupCopy: Bool = true,
        keychainPasswordRef: String = WebDAVSyncConfig.defaultPasswordKeychainRef,
        keychainTokenRef: String = WebDAVSyncConfig.defaultTokenKeychainRef
    ) {
        self.baseURLString = baseURLString
        self.remoteFilePath = remoteFilePath
        self.authMode = authMode
        self.username = username
        self.writeBackupCopy = writeBackupCopy
        self.keychainPasswordRef = keychainPasswordRef
        self.keychainTokenRef = keychainTokenRef
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.baseURLString = try container.decodeIfPresent(String.self, forKey: .baseURLString) ?? ""
        self.remoteFilePath = try container.decodeIfPresent(String.self, forKey: .remoteFilePath) ?? Self.defaultRemoteFilePath
        self.authMode = try container.decodeIfPresent(WebDAVAuthMode.self, forKey: .authMode) ?? .basic
        self.username = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
        self.writeBackupCopy = try container.decodeIfPresent(Bool.self, forKey: .writeBackupCopy) ?? true
        self.keychainPasswordRef = try container.decodeIfPresent(String.self, forKey: .keychainPasswordRef) ?? Self.defaultPasswordKeychainRef
        self.keychainTokenRef = try container.decodeIfPresent(String.self, forKey: .keychainTokenRef) ?? Self.defaultTokenKeychainRef
    }
}

/// Result of testing connectivity and write access to the configured sync backend.
public struct SyncConnectionTestResult: Equatable, Sendable {
    public let isSuccess: Bool
    public let sourceType: SyncSourceType
    public let message: String
    public let detail: String?
    public let latencyMs: Int?
    public let testedAt: Date

    public init(
        isSuccess: Bool,
        sourceType: SyncSourceType,
        message: String,
        detail: String? = nil,
        latencyMs: Int? = nil,
        testedAt: Date = Date()
    ) {
        self.isSuccess = isSuccess
        self.sourceType = sourceType
        self.message = message
        self.detail = detail
        self.latencyMs = latencyMs
        self.testedAt = testedAt
    }
}

/// Recent sync event entry displayed in the titlebar sync status popover.
public struct SyncActivityLogEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let sourceName: String
    public let isSuccess: Bool
    public let summary: String
    public let detail: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        sourceName: String,
        isSuccess: Bool,
        summary: String,
        detail: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.sourceName = sourceName
        self.isSuccess = isSuccess
        self.summary = summary
        self.detail = detail
    }
}

/// Persistent non-secret sync source & scheduling configuration stored in `UserDefaults`
/// under the `sync.source.*` namespace.
public struct SyncSourceConfiguration: Equatable, Sendable {
    public static let defaultsKeyPrefix = "sync.source."
    private static let typeKey = "sync.source.type"
    private static let intervalKey = "sync.source.interval"
    private static let pushOnChangeKey = "sync.source.pushOnChange"
    private static let debounceSecondsKey = "sync.source.debounceSeconds"
    private static let sftpConfigKey = "sync.source.sftp.config"
    private static let githubConfigKey = "sync.source.github.config"
    private static let webdavConfigKey = "sync.source.webdav.config"

    public var sourceType: SyncSourceType
    public var syncInterval: SyncIntervalOption
    public var pushOnChangeEnabled: Bool
    public var debounceSeconds: TimeInterval
    public var sftp: SFTPSyncConfig
    public var github: GitHubSyncConfig
    public var webdav: WebDAVSyncConfig

    public init(
        sourceType: SyncSourceType = .iCloud,
        syncInterval: SyncIntervalOption = .oneHour,
        pushOnChangeEnabled: Bool = true,
        debounceSeconds: TimeInterval = 4.0,
        sftp: SFTPSyncConfig = SFTPSyncConfig(),
        github: GitHubSyncConfig = GitHubSyncConfig(),
        webdav: WebDAVSyncConfig = WebDAVSyncConfig()
    ) {
        self.sourceType = sourceType
        self.syncInterval = syncInterval
        self.pushOnChangeEnabled = pushOnChangeEnabled
        self.debounceSeconds = max(0.05, min(60.0, debounceSeconds))
        self.sftp = sftp
        self.github = github
        self.webdav = webdav
    }

    public var activeSourceDisplayName: String {
        switch sourceType {
        case .iCloud:
            return SyncSourceType.iCloud.displayName
        case .customSFTP:
            let trimmedHost = sftp.host.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedHost.isEmpty {
                return "SFTP · \(trimmedHost)"
            }
            return SyncSourceType.customSFTP.displayName
        case .githubRepo:
            if let coords = try? GitHubSyncBackend.parseRepository(github.repositoryInput) {
                return "GitHub · \(coords.fullName)"
            }
            return SyncSourceType.githubRepo.displayName
        case .webdav:
            if let baseURL = try? WebDAVSyncBackend.validateBaseURL(webdav.baseURLString),
               let host = baseURL.host, !host.isEmpty {
                return "WebDAV · \(host)"
            }
            return SyncSourceType.webdav.displayName
        }
    }

    public static func load(from defaults: UserDefaults = .standard) -> SyncSourceConfiguration {
        let sourceType = defaults.string(forKey: typeKey)
            .flatMap(SyncSourceType.init(rawValue:)) ?? .iCloud
        let syncInterval = defaults.string(forKey: intervalKey)
            .flatMap(SyncIntervalOption.init(rawValue:)) ?? .oneHour
        let pushOnChange: Bool
        if defaults.object(forKey: pushOnChangeKey) != nil {
            pushOnChange = defaults.bool(forKey: pushOnChangeKey)
        } else {
            pushOnChange = true
        }
        let debounce: TimeInterval
        if defaults.object(forKey: debounceSecondsKey) != nil {
            let stored = defaults.double(forKey: debounceSecondsKey)
            debounce = stored > 0 ? stored : 4.0
        } else {
            debounce = 4.0
        }
        let sftp: SFTPSyncConfig
        if let data = defaults.data(forKey: sftpConfigKey),
           let decoded = try? JSONDecoder().decode(SFTPSyncConfig.self, from: data) {
            sftp = decoded
        } else {
            sftp = SFTPSyncConfig()
        }
        let github: GitHubSyncConfig
        if let data = defaults.data(forKey: githubConfigKey),
           let decoded = try? JSONDecoder().decode(GitHubSyncConfig.self, from: data) {
            github = decoded
        } else {
            github = GitHubSyncConfig()
        }
        let webdav: WebDAVSyncConfig
        if let data = defaults.data(forKey: webdavConfigKey),
           let decoded = try? JSONDecoder().decode(WebDAVSyncConfig.self, from: data) {
            webdav = decoded
        } else {
            webdav = WebDAVSyncConfig()
        }
        return SyncSourceConfiguration(
            sourceType: sourceType,
            syncInterval: syncInterval,
            pushOnChangeEnabled: pushOnChange,
            debounceSeconds: debounce,
            sftp: sftp,
            github: github,
            webdav: webdav
        )
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(sourceType.rawValue, forKey: Self.typeKey)
        defaults.set(syncInterval.rawValue, forKey: Self.intervalKey)
        defaults.set(pushOnChangeEnabled, forKey: Self.pushOnChangeKey)
        defaults.set(debounceSeconds, forKey: Self.debounceSecondsKey)
        if let sftpData = try? JSONEncoder().encode(sftp) {
            defaults.set(sftpData, forKey: Self.sftpConfigKey)
        }
        if let githubData = try? JSONEncoder().encode(github) {
            defaults.set(githubData, forKey: Self.githubConfigKey)
        }
        if let webdavData = try? JSONEncoder().encode(webdav) {
            defaults.set(webdavData, forKey: Self.webdavConfigKey)
        }
    }

    public static func reset(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: typeKey)
        defaults.removeObject(forKey: intervalKey)
        defaults.removeObject(forKey: pushOnChangeKey)
        defaults.removeObject(forKey: debounceSecondsKey)
        defaults.removeObject(forKey: sftpConfigKey)
        defaults.removeObject(forKey: githubConfigKey)
        defaults.removeObject(forKey: webdavConfigKey)
    }
}

// MARK: - Sync Credential Store Abstraction (Keychain-backed in production, in-memory for tests)

/// Secure credential store protocol for sync backends (GitHub PAT, SFTP password/passphrase, WebDAV password/token).
public protocol SyncCredentialStore: Sendable {
    func saveSecret(_ secret: String, forKey key: String) throws
    func readSecret(forKey key: String) throws -> String?
    func deleteSecret(forKey key: String) throws
}

public extension SyncCredentialStore {
    /// Saves the WebDAV Basic password/app-password or Bearer token in Keychain under `config.activeKeychainRef`.
    func saveWebDAVSecret(_ secret: String, for config: WebDAVSyncConfig = WebDAVSyncConfig()) throws {
        try saveSecret(secret, forKey: config.activeKeychainRef)
    }

    /// Reads the WebDAV Basic password/app-password or Bearer token from Keychain under `config.activeKeychainRef`.
    func readWebDAVSecret(for config: WebDAVSyncConfig = WebDAVSyncConfig()) throws -> String? {
        try readSecret(forKey: config.activeKeychainRef)
    }

    /// Deletes the WebDAV Basic password/app-password or Bearer token from Keychain under `config.activeKeychainRef`.
    func deleteWebDAVSecret(for config: WebDAVSyncConfig = WebDAVSyncConfig()) throws {
        try deleteSecret(forKey: config.activeKeychainRef)
    }
}

/// Production Keychain-backed credential store delegating strictly to `KeychainStore.shared`.
public final class KeychainSyncCredentialStore: SyncCredentialStore, @unchecked Sendable {
    public static let shared = KeychainSyncCredentialStore()
    private let keychain: KeychainStore

    public init(keychain: KeychainStore = .shared) {
        self.keychain = keychain
    }

    public func saveSecret(_ secret: String, forKey key: String) throws {
        _ = try keychain.save(key: key, secret: secret)
    }

    public func readSecret(forKey key: String) throws -> String? {
        do {
            return try keychain.getSync(key: key)
        } catch KeychainError.itemNotFound {
            return nil
        }
    }

    public func deleteSecret(forKey key: String) throws {
        try keychain.delete(key: key)
    }
}

/// Thread-safe in-memory credential store for deterministic hermetic tests.
public final class InMemorySyncCredentialStore: SyncCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    public init(initial: [String: String] = [:]) {
        self.storage = initial
    }

    public func saveSecret(_ secret: String, forKey key: String) throws {
        lock.lock()
        storage[key] = secret
        lock.unlock()
    }

    public func readSecret(forKey key: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    public func deleteSecret(forKey key: String) throws {
        lock.lock()
        storage.removeValue(forKey: key)
        lock.unlock()
    }
}
