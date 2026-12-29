import Foundation
import os

/// Resolved Identity and Vault API endpoints for a self-hosted Vaultwarden / Bitwarden server or Bitwarden Cloud.
public struct BitwardenEndpoints: Equatable, Sendable {
    public let serverURL: URL
    public let identityBaseURL: URL
    public let apiBaseURL: URL

    public var preloginURL: URL { identityBaseURL.appendingPathComponent("accounts/prelogin") }
    public var tokenURL: URL { identityBaseURL.appendingPathComponent("connect/token") }
    public var syncURL: URL { apiBaseURL.appendingPathComponent("sync") }
    public var foldersURL: URL { apiBaseURL.appendingPathComponent("folders") }
    public var ciphersURL: URL { apiBaseURL.appendingPathComponent("ciphers") }

    public func cipherURL(id: String) -> URL {
        apiBaseURL.appendingPathComponent("ciphers").appendingPathComponent(id)
    }
}

/// Validation & runtime errors for Bitwarden / Vaultwarden synchronization.
public enum BitwardenSyncError: LocalizedError, Equatable, Sendable {
    case invalidServerURL(String)
    case invalidEmail(String)
    case invalidItemName(String)
    case missingCredential(String)
    case twoFactorRequired
    case authenticationFailed(String)
    case masterPasswordDecryptFailed
    case httpError(Int, String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .invalidServerURL(let detail):
            return "Bitwarden 服务器地址无效：\(detail)"
        case .invalidEmail(let detail):
            return "Bitwarden 账号邮箱无效：\(detail)"
        case .invalidItemName(let detail):
            return "Bitwarden 条目名称无效：\(detail)"
        case .missingCredential(let detail):
            return detail
        case .twoFactorRequired:
            return "该 Bitwarden 账号开启了两步验证 (2FA)：建议使用「个人 API Key」免 2FA 同步，或在登录设置中输入 TOTP 动态码"
        case .authenticationFailed(let detail):
            return "Bitwarden 身份认证失败：\(detail)"
        case .masterPasswordDecryptFailed:
            return "无法解密 Bitwarden 保险库密钥，请检查账号邮箱与主密码是否正确"
        case .httpError(400, let detail) where detail.localizedCaseInsensitiveContains("Notes exceeds the maximum encrypted value length"):
            return "加密备注超过了 Bitwarden 的长度限制。请确认所有设备都已更新，再重新同步。"
        case .httpError(let status, let detail):
            return "Bitwarden 服务器返回错误 (HTTP \(status))：\(detail)"
        case .invalidResponse(let detail):
            return "无法解析 Bitwarden 服务器响应：\(detail)"
        }
    }
}

/// Local SSH session credential record exchanged with Bitwarden Login items when `syncCredentials == true`.
public struct BitwardenSessionCredentialInput: Equatable, Sendable {
    public let sessionId: UUID
    public let sessionName: String
    public let host: String
    public let port: Int
    public let username: String
    public let password: String?
    public let keyPassphrase: String?
    public let updatedAt: Date?

    public init(
        sessionId: UUID,
        sessionName: String,
        host: String,
        port: Int,
        username: String,
        password: String?,
        keyPassphrase: String?,
        updatedAt: Date? = nil
    ) {
        self.sessionId = sessionId
        self.sessionName = sessionName
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.keyPassphrase = keyPassphrase
        self.updatedAt = updatedAt
    }
}

/// Downloaded SSH session secret restored from a Bitwarden Login item.
public struct BitwardenRestoredSessionCredential: Equatable, Sendable {
    public let sessionId: UUID
    public let password: String?
    public let keyPassphrase: String?
    public let revisionDate: Date?

    public init(sessionId: UUID, password: String?, keyPassphrase: String?, revisionDate: Date? = nil) {
        self.sessionId = sessionId
        self.password = password
        self.keyPassphrase = keyPassphrase
        self.revisionDate = revisionDate
    }
}

/// Local or remote SSH Key Vault record exchanged with Bitwarden Secure Note items when `syncCredentials == true`.
public struct BitwardenSSHKeyCredentialRecord: Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let keyTypeRawValue: String
    public let publicKeyContent: String
    public let fingerprintSHA256: String
    public let privateKeyMaterial: String
    public let passphrase: String?
    public let createdAt: Date

    public init(
        id: UUID,
        name: String,
        keyTypeRawValue: String,
        publicKeyContent: String,
        fingerprintSHA256: String,
        privateKeyMaterial: String,
        passphrase: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.keyTypeRawValue = keyTypeRawValue
        self.publicKeyContent = publicKeyContent
        self.fingerprintSHA256 = fingerprintSHA256
        self.privateKeyMaterial = privateKeyMaterial
        self.passphrase = passphrase
        self.createdAt = createdAt
    }
}

/// Outcome of the optional Bitwarden end-to-end encrypted SSH credential sync pass.
public struct BitwardenCredentialSyncOutcome: Equatable, Sendable {
    public let uploadedSessionCount: Int
    public let uploadedKeyCount: Int
    public let restoredSessionCredentials: [BitwardenRestoredSessionCredential]
    public let restoredVaultKeys: [BitwardenSSHKeyCredentialRecord]

    public init(
        uploadedSessionCount: Int = 0,
        uploadedKeyCount: Int = 0,
        restoredSessionCredentials: [BitwardenRestoredSessionCredential] = [],
        restoredVaultKeys: [BitwardenSSHKeyCredentialRecord] = []
    ) {
        self.uploadedSessionCount = uploadedSessionCount
        self.uploadedKeyCount = uploadedKeyCount
        self.restoredSessionCredentials = restoredSessionCredentials
        self.restoredVaultKeys = restoredVaultKeys
    }

    public var summaryFragment: String? {
        let total = uploadedSessionCount + uploadedKeyCount + restoredSessionCredentials.count + restoredVaultKeys.count
        guard total > 0 else { return nil }
        return "凭据 ↑\(uploadedSessionCount + uploadedKeyCount) ↓\(restoredSessionCredentials.count + restoredVaultKeys.count)"
    }
}

/// Pure-Swift Bitwarden / Self-Hosted Vaultwarden End-to-End Encrypted Cloud Storage Backend.
/// Connects directly to `/identity/*` and `/api/*` using `BitwardenCrypto` (PBKDF2-SHA256 + RFC 9106 Argon2id + AES-256-CBC-HMAC),
/// requiring zero external CLI dependencies (`bw` not required).
public final class BitwardenSyncBackend: CloudStorageBackend, @unchecked Sendable {
    public static let zlibPayloadPrefix = "AETHER_BW_ZLIB_V1:"
    // Type 2 EncString adds 72 ASCII characters plus base64 of PKCS#7 padded AES blocks.
    // 7,439 bytes round up to 7,440 and fit within the 10,000 character Notes limit.
    public static let compressionThresholdBytes = 7_439
    private static let chunkPrefix = "AETHER_BW_PARTS_V1:"
    /// Required by Vaultwarden 1.37+ / 1.38+ and Bitwarden 2026+ servers to prevent encryption version errors.
    public static let clientNameHeaderValue = "cli"
    public static let clientVersionHeaderValue = "2026.7.0"
    public static let deviceTypeHeaderValue = "21"

    public static let fieldKind = "aetherterm_kind"
    public static let fieldKindSSHSession = "ssh_session"
    public static let fieldKindSSHKey = "ssh_key"
    public static let fieldSessionId = "aetherterm_session_id"
    public static let fieldKeyId = "aetherterm_key_id"
    public static let fieldKeyType = "aetherterm_key_type"
    public static let fieldPublicKey = "aetherterm_public_key"
    public static let fieldFingerprint = "aetherterm_fingerprint"
    public static let fieldKeyPassphrase = "aetherterm_key_passphrase"

    /// Ephemeral URLSession with zero disk cache or cookie persistence.
    public static let defaultURLSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.httpShouldSetCookies = false
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 90
        return URLSession(configuration: cfg, delegate: HTTPSOnlyRedirectDelegate.shared, delegateQueue: nil)
    }()

    private static let corruptedTimestampLock = NSLock()
    private static let corruptedTimestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f
    }()

    private struct CachedSessionState {
        var accessToken: String?
        var tokenExpiresAt: Date?
        var userKey: BitwardenSymmetricKey?
        var kdfParams: BitwardenKDFParams?
        var cachedFolderId: String?
        var cachedVaultCipherId: String?
        var cachedVaultCipherKey: BitwardenSymmetricKey?
        var cachedVaultCipherKeyEncString: String?
        var cachedVaultRevisionDate: Date?
        var cachedVaultFavorite: Bool = false
        var cachedVaultReprompt: Int = 0
        var lastReadData: Data?
        var lastModified: Date?
    }

    public let config: BitwardenSyncConfig
    private let credentialStore: SyncCredentialStore
    private let urlSession: URLSession
    private let totpProvider: (@Sendable () -> String?)?
    private let stateLock = NSLock()
    private var state = CachedSessionState()

    public var sourceType: SyncSourceType { .bitwarden }

    public var backendDisplayName: String {
        if let endpoints = try? Self.resolveEndpoints(from: config.serverURLString),
           let host = endpoints.serverURL.host, !host.isEmpty {
            return "Bitwarden · \(host)"
        }
        return SyncSourceType.bitwarden.displayName
    }

    public var cachedCipherId: String? {
        stateLock.withLock { state.cachedVaultCipherId }
    }

    public var cachedFolderId: String? {
        stateLock.withLock { state.cachedFolderId }
    }

    public init(
        config: BitwardenSyncConfig,
        credentialStore: SyncCredentialStore = KeychainSyncCredentialStore.shared,
        urlSession: URLSession = BitwardenSyncBackend.defaultURLSession,
        totpProvider: (@Sendable () -> String?)? = nil
    ) {
        self.config = config
        self.credentialStore = credentialStore
        self.urlSession = urlSession
        self.totpProvider = totpProvider
    }

    // MARK: - Strict Validation & Endpoint Resolution

    /// Validates a self-hosted Vaultwarden / Bitwarden server URL (or official Bitwarden Cloud URL)
    /// and resolves its `/identity` and `/api` base URLs.
    public static func resolveEndpoints(from raw: String) throws -> BitwardenEndpoints {
        guard !containsControlCharacters(raw) else {
            throw BitwardenSyncError.invalidServerURL("包含非法控制字符")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw BitwardenSyncError.invalidServerURL("请填写自托管 Bitwarden / Vaultwarden 服务地址")
        }
        guard !trimmed.contains(where: \.isWhitespace) else {
            throw BitwardenSyncError.invalidServerURL("服务地址不能包含空白字符")
        }
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let rawHost = components.host,
              !rawHost.isEmpty else {
            throw BitwardenSyncError.invalidServerURL("请输入完整的 https:// 服务地址")
        }
        guard components.user == nil && components.password == nil else {
            throw BitwardenSyncError.invalidServerURL("禁止在 URL 中内嵌账号密码，请使用下方钥匙串凭据配置")
        }
        guard components.query == nil && components.fragment == nil else {
            throw BitwardenSyncError.invalidServerURL("服务地址不能包含查询参数 (?) 或片段 (#)")
        }
        if let port = components.port, (port < 1 || port > 65535) {
            throw BitwardenSyncError.invalidServerURL("端口号超出合法范围 (1-65535)")
        }

        switch scheme {
        case "https":
            break
        case "http":
            guard isLoopbackHost(rawHost) else {
                throw BitwardenSyncError.invalidServerURL("远端 Bitwarden 必须使用 HTTPS 加密传输（仅本机回环 127.0.0.1 / localhost 允许 HTTP）")
            }
        default:
            throw BitwardenSyncError.invalidServerURL("仅支持 https:// 协议（或本机测试 http://localhost）")
        }

        let normalizedPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if normalizedPath.contains("\\") || normalizedPath.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) {
            throw BitwardenSyncError.invalidServerURL("路径禁止包含非法相对段或反斜杠")
        }
        components.path = normalizedPath.isEmpty ? "" : "/\(normalizedPath)"

        guard let serverURL = components.url else {
            throw BitwardenSyncError.invalidServerURL("无法构造合法的服务器 URL")
        }

        let lowerHost = rawHost.lowercased()
        if lowerHost == "vault.bitwarden.com" || lowerHost == "bitwarden.com" {
            return BitwardenEndpoints(
                serverURL: serverURL,
                identityBaseURL: URL(string: "https://identity.bitwarden.com")!,
                apiBaseURL: URL(string: "https://api.bitwarden.com")!
            )
        }
        if lowerHost == "vault.bitwarden.eu" || lowerHost == "bitwarden.eu" {
            return BitwardenEndpoints(
                serverURL: serverURL,
                identityBaseURL: URL(string: "https://identity.bitwarden.eu")!,
                apiBaseURL: URL(string: "https://api.bitwarden.eu")!
            )
        }

        return BitwardenEndpoints(
            serverURL: serverURL,
            identityBaseURL: serverURL.appendingPathComponent("identity"),
            apiBaseURL: serverURL.appendingPathComponent("api")
        )
    }

    public static func validateEmail(_ raw: String) throws -> String {
        guard !containsControlCharacters(raw) else {
            throw BitwardenSyncError.invalidEmail("邮箱包含非法控制字符")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed.contains("@"), !trimmed.contains(where: \.isWhitespace) else {
            throw BitwardenSyncError.invalidEmail("请输入有效的 Bitwarden 账号邮箱")
        }
        return trimmed
    }

    public static func validateItemName(_ raw: String) throws -> String {
        guard !containsControlCharacters(raw) else {
            throw BitwardenSyncError.invalidItemName("条目名称不能包含控制字符")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw BitwardenSyncError.invalidItemName("安全笔记名称不能为空")
        }
        return trimmed
    }

    // MARK: - Payload Encoding / Compression

    public static func encodePayloadForNote(_ data: Data) throws -> String {
        if data.count <= compressionThresholdBytes, let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        let compressed = try (data as NSData).compressed(using: .zlib) as Data
        return zlibPayloadPrefix + compressed.base64EncodedString()
    }

    public static func decodePayloadFromNote(_ note: String) throws -> Data {
        if note.hasPrefix(zlibPayloadPrefix) {
            let b64 = String(note.dropFirst(zlibPayloadPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let compressed = Data(base64Encoded: b64) else {
                throw BitwardenSyncError.invalidResponse("Bitwarden 笔记中的压缩同步数据损坏")
            }
            return try (compressed as NSData).decompressed(using: .zlib) as Data
        }
        return Data(note.utf8)
    }

    // Keep the manifest and hidden fields in a single cipher so a failed PUT never
    // leaves a partially updated vault. Bind every authenticated value to its write and index.
    private static func sealNote(_ text: String, key: BitwardenSymmetricKey) throws
        -> (notes: String, fields: [[String: Any]]) {
        if text.utf8.count <= compressionThresholdBytes && !text.hasPrefix(chunkPrefix) {
            return (try BitwardenCrypto.encryptString(text, key: key), [])
        }
        let id = UUID().uuidString
        let bytes = Data(text.utf8)
        let size = 2_600 // base64 plus the encrypted header stays below 5,000 characters
        var fields: [[String: Any]] = []
        for start in stride(from: 0, to: bytes.count, by: size) {
            let index = fields.count
            let part = bytes[start..<min(start + size, bytes.count)].base64EncodedString()
            let name = try BitwardenCrypto.encryptString("AetherTerm.part.\(index)", key: key)
            let value = try BitwardenCrypto.encryptString("\(id):\(index):\(part)", key: key)
            fields.append(["type": 1, "name": name, "value": value])
        }
        let manifest = chunkPrefix + id + ":" + String(fields.count)
        return (try BitwardenCrypto.encryptString(manifest, key: key), fields)
    }

    private func openNote(_ encrypted: String, fields: [RawField]?, key: BitwardenSymmetricKey) throws -> String {
        let text = try BitwardenCrypto.decryptString(encrypted, key: key)
        guard text.hasPrefix(Self.chunkPrefix) else { return text }
        let header = text.dropFirst(Self.chunkPrefix.count).split(separator: ":", omittingEmptySubsequences: false)
        let invalid = BitwardenSyncError.invalidResponse("安全笔记的加密分片缺失或损坏，请检查保险库的版本历史。")
        guard header.count == 2, UUID(uuidString: String(header[0])) != nil,
              let count = Int(header[1]), count > 0, let fields, count <= fields.count else { throw invalid }
        let values = decryptFields(fields, key: key)
        var bytes = Data()
        for index in 0..<count {
            let prefix = "\(header[0]):\(index):"
            guard let value = values["AetherTerm.part.\(index)"], value.hasPrefix(prefix),
                  let part = Data(base64Encoded: String(value.dropFirst(prefix.count))), !part.isEmpty else {
                throw invalid
            }
            bytes.append(part)
        }
        guard let result = String(data: bytes, encoding: .utf8) else { throw invalid }
        return result
    }

    // MARK: - CloudStorageBackend Conformance

    public func isCloudAvailable() -> Bool {
        guard (try? Self.resolveEndpoints(from: config.serverURLString)) != nil,
              (try? Self.validateEmail(config.email)) != nil,
              (try? Self.validateItemName(config.itemName)) != nil else {
            return false
        }
        guard let master = try? credentialStore.readBitwardenMasterPassword(for: config), !master.isEmpty else {
            return false
        }
        if config.authMode == .apiKey {
            guard let cid = try? credentialStore.readBitwardenClientId(for: config), !cid.isEmpty,
                  let csec = try? credentialStore.readBitwardenClientSecret(for: config), !csec.isEmpty else {
                return false
            }
        }
        return true
    }

    public func isCloudAvailableAsync() async -> Bool {
        isCloudAvailable()
    }

    public func readPayloadData() throws -> Data? {
        stateLock.withLock { state.lastReadData }
    }

    public func writePayloadData(_ data: Data) throws {
        throw iCloudSyncError.writeFailed("Bitwarden 同步需要异步网络调用，请使用 writePayloadDataAsync")
    }

    public func removePayloadData() throws {
        stateLock.withLock {
            state.cachedVaultCipherId = nil
            state.cachedVaultRevisionDate = nil
            state.lastReadData = nil
        }
    }

    public func lastModifiedDate() -> Date? {
        stateLock.withLock { state.lastModified }
    }

    public func cloudVaultURL() -> URL? {
        try? Self.resolveEndpoints(from: config.serverURLString).serverURL
    }

    public func readPayloadDataAsync() async throws -> Data? {
        let endpoints = try Self.resolveEndpoints(from: config.serverURLString)
        let targetName = try Self.validateItemName(config.itemName)
        var session = try await ensureAuthenticatedSession(endpoints: endpoints, forceRefresh: false)
        let syncDoc: VaultSyncDocument
        do {
            syncDoc = try await fetchVaultSync(endpoints: endpoints, token: session.token)
        } catch BitwardenSyncError.httpError(401, _) {
            stateLock.withLock {
                state.accessToken = nil
                state.tokenExpiresAt = nil
            }
            session = try await ensureAuthenticatedSession(endpoints: endpoints, forceRefresh: true)
            syncDoc = try await fetchVaultSync(endpoints: endpoints, token: session.token)
        }
        let userKey = try await resolveUserKey(
            endpoints: endpoints,
            protectedKeyFromProfile: syncDoc.profileKey,
            existingKey: session.userKey
        )

        let targetFolderId = findFolderId(named: config.folderName, in: syncDoc.folders, userKey: userKey)
        if let targetFolderId {
            stateLock.withLock { state.cachedFolderId = targetFolderId }
        }

        guard let match = findVaultNoteCipher(
            named: targetName,
            preferredFolderId: targetFolderId,
            in: syncDoc.ciphers,
            userKey: userKey
        ) else {
            stateLock.withLock {
                state.cachedVaultCipherId = nil
                state.cachedVaultCipherKey = nil
                state.cachedVaultCipherKeyEncString = nil
                state.cachedVaultRevisionDate = nil
                state.lastReadData = nil
            }
            return nil
        }

        let itemKey = match.itemKey
        let noteText: String
        if let encNotes = match.cipher.notes, !encNotes.isEmpty {
            noteText = try openNote(encNotes, fields: match.cipher.fields, key: itemKey)
        } else {
            return nil
        }

        let decoded = try Self.decodePayloadFromNote(noteText)
        let revDate = parseISO8601Date(match.cipher.revisionDate)
        stateLock.withLock {
            state.cachedVaultCipherId = match.cipher.id
            state.cachedVaultCipherKey = match.cipher.key != nil ? itemKey : nil
            state.cachedVaultCipherKeyEncString = match.cipher.key
            state.cachedVaultRevisionDate = revDate
            state.cachedVaultFavorite = match.cipher.favorite ?? false
            state.cachedVaultReprompt = match.cipher.reprompt ?? 0
            state.lastReadData = decoded
            state.lastModified = revDate ?? Date()
        }
        return decoded
    }

    public func writePayloadDataAsync(_ data: Data) async throws {
        let endpoints = try Self.resolveEndpoints(from: config.serverURLString)
        let targetName = try Self.validateItemName(config.itemName)
        var session = try await ensureAuthenticatedSession(endpoints: endpoints, forceRefresh: false)

        // Ensure we have both userKey and authoritative cipher/folder IDs before writing (prevents duplicates).
        let needsDiscovery = stateLock.withLock {
            state.userKey == nil
                || state.cachedVaultCipherId == nil
                || (!config.folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && state.cachedFolderId == nil)
        }

        var userKey = session.userKey
        if needsDiscovery {
            let syncDoc = try await fetchVaultSync(endpoints: endpoints, token: session.token)
            let resolvedKey = try await resolveUserKey(
                endpoints: endpoints,
                protectedKeyFromProfile: syncDoc.profileKey,
                existingKey: userKey
            )
            userKey = resolvedKey
            let existingFolderId = findFolderId(named: config.folderName, in: syncDoc.folders, userKey: resolvedKey)
            if let existingFolderId {
                stateLock.withLock { state.cachedFolderId = existingFolderId }
            }
            if let existingCipher = findVaultNoteCipher(
                named: targetName,
                preferredFolderId: existingFolderId,
                in: syncDoc.ciphers,
                userKey: resolvedKey
            ) {
                stateLock.withLock {
                    state.cachedVaultCipherId = existingCipher.cipher.id
                    state.cachedVaultCipherKey = existingCipher.cipher.key != nil ? existingCipher.itemKey : nil
                    state.cachedVaultCipherKeyEncString = existingCipher.cipher.key
                    state.cachedVaultRevisionDate = parseISO8601Date(existingCipher.cipher.revisionDate)
                    state.cachedVaultFavorite = existingCipher.cipher.favorite ?? false
                    state.cachedVaultReprompt = existingCipher.cipher.reprompt ?? 0
                }
            }
        }

        guard let activeUserKey = userKey else {
            throw BitwardenSyncError.masterPasswordDecryptFailed
        }

        let folderId = try await ensureFolderIfNeeded(
            folderName: config.folderName,
            endpoints: endpoints,
            token: session.token,
            userKey: activeUserKey
        )

        let noteBody = try Self.encodePayloadForNote(data)
        let (existingId, itemKeyOpt, itemKeyEncString, favorite, reprompt) = stateLock.withLock {
            (
                state.cachedVaultCipherId,
                state.cachedVaultCipherKey,
                state.cachedVaultCipherKeyEncString,
                state.cachedVaultFavorite,
                state.cachedVaultReprompt
            )
        }
        let encryptionKey = itemKeyOpt ?? activeUserKey

        let encryptedName = try BitwardenCrypto.encryptString(targetName, key: encryptionKey)
        let sealed = try Self.sealNote(noteBody, key: encryptionKey)

        var payload: [String: Any] = [
            "type": 2,
            "name": encryptedName,
            "notes": sealed.notes,
            "fields": sealed.fields,
            "favorite": favorite,
            "reprompt": reprompt,
            "secureNote": ["type": 0]
        ]
        if let folderId {
            payload["folderId"] = folderId
        } else {
            payload["folderId"] = NSNull()
        }
        if let itemKeyEncString {
            payload["key"] = itemKeyEncString
        }

        let saved: RawCipher
        do {
            if let existingId {
                saved = try await putCipher(id: existingId, body: payload, endpoints: endpoints, token: session.token)
            } else {
                saved = try await postCipher(body: payload, endpoints: endpoints, token: session.token)
            }
        } catch BitwardenSyncError.httpError(401, _) {
            session = try await ensureAuthenticatedSession(endpoints: endpoints, forceRefresh: true)
            if let existingId {
                saved = try await putCipher(id: existingId, body: payload, endpoints: endpoints, token: session.token)
            } else {
                saved = try await postCipher(body: payload, endpoints: endpoints, token: session.token)
            }
        }

        let revDate = parseISO8601Date(saved.revisionDate) ?? Date()
        stateLock.withLock {
            state.cachedVaultCipherId = saved.id
            state.cachedVaultRevisionDate = revDate
            state.lastReadData = data
            state.lastModified = revDate
        }
    }

    @discardableResult
    public func backupCorruptedPayload(_ rawData: Data) async -> URL? {
        guard let endpoints = try? Self.resolveEndpoints(from: config.serverURLString),
              let baseName = try? Self.validateItemName(config.itemName),
              let session = try? await ensureAuthenticatedSession(endpoints: endpoints, forceRefresh: false),
              let userKey = session.userKey else {
            return nil
        }

        let stamp = Self.corruptedTimestampLock.withLock {
            Self.corruptedTimestampFormatter.string(from: Date())
        }
        let backupName = "\(baseName) (corrupted \(stamp))"
        let backupText = String(data: rawData, encoding: .utf8) ?? rawData.base64EncodedString()

        guard let encName = try? BitwardenCrypto.encryptString(backupName, key: userKey),
              let backup = try? Self.sealNote(backupText, key: userKey) else {
            return nil
        }

        var payload: [String: Any] = [
            "type": 2,
            "name": encName,
            "notes": backup.notes,
            "fields": backup.fields,
            "favorite": false,
            "reprompt": 0,
            "secureNote": ["type": 0]
        ]
        if let folderId = stateLock.withLock({ state.cachedFolderId }) {
            payload["folderId"] = folderId
        }
        guard let created = try? await postCipher(body: payload, endpoints: endpoints, token: session.token) else {
            return nil
        }
        return endpoints.cipherURL(id: created.id)
    }

    public func testConnection() async -> SyncConnectionTestResult {
        let start = Date()
        do {
            let endpoints = try Self.resolveEndpoints(from: config.serverURLString)
            let targetName = try Self.validateItemName(config.itemName)
            let session = try await ensureAuthenticatedSession(endpoints: endpoints, forceRefresh: true)
            let syncDoc = try await fetchVaultSync(endpoints: endpoints, token: session.token)
            let userKey = try await resolveUserKey(
                endpoints: endpoints,
                protectedKeyFromProfile: syncDoc.profileKey,
                existingKey: session.userKey
            )

            let folderId = findFolderId(named: config.folderName, in: syncDoc.folders, userKey: userKey)
            let existingNote = findVaultNoteCipher(
                named: targetName,
                preferredFolderId: folderId,
                in: syncDoc.ciphers,
                userKey: userKey
            )

            let latencyMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            let kdfLabel: String
            if let kdf = stateLock.withLock({ state.kdfParams }) {
                switch kdf.type {
                case .pbkdf2SHA256: kdfLabel = "PBKDF2 (\(kdf.iterations))"
                case .argon2id: kdfLabel = "Argon2id (\(kdf.memoryMB ?? 64)MB/t\(kdf.iterations))"
                }
            } else {
                kdfLabel = "E2EE"
            }

            let noteStatus = existingNote != nil
                ? "已找到同步笔记「\(targetName)」"
                : "首次同步将自动创建「\(targetName)」"
            let credMode = config.syncCredentials ? " · 已开启 SSH 凭据加密同步" : " · 仅脱敏配置"
            return SyncConnectionTestResult(
                isSuccess: true,
                sourceType: .bitwarden,
                message: "已连接 \(endpoints.serverURL.host ?? "Bitwarden") 并解密保险库",
                detail: "\(kdfLabel) · \(noteStatus)\(credMode)",
                latencyMs: latencyMs
            )
        } catch {
            let latencyMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            return SyncConnectionTestResult(
                isSuccess: false,
                sourceType: .bitwarden,
                message: error.localizedDescription,
                detail: nil,
                latencyMs: latencyMs
            )
        }
    }

    // MARK: - Optional End-to-End Encrypted SSH Credential & Key Vault Sync

    /// Synchronizes SSH session passwords/passphrases (as Bitwarden Login items, `type: 1`)
    /// and SSH Key Vault private keys (as Bitwarden Secure Note items, `type: 2`)
    /// inside the user's Bitwarden / Vaultwarden vault.
    /// Called ONLY when `config.syncCredentials == true` for `.bitwarden` sync passes.
    public func syncEncryptedCredentials(
        localSessions: [BitwardenSessionCredentialInput],
        localVaultKeys: [BitwardenSSHKeyCredentialRecord],
        strategy: iCloudConflictStrategy
    ) async throws -> BitwardenCredentialSyncOutcome {
        guard config.syncCredentials else {
            return BitwardenCredentialSyncOutcome()
        }

        let endpoints = try Self.resolveEndpoints(from: config.serverURLString)
        var session = try await ensureAuthenticatedSession(endpoints: endpoints, forceRefresh: false)
        let syncDoc: VaultSyncDocument
        do {
            syncDoc = try await fetchVaultSync(endpoints: endpoints, token: session.token)
        } catch BitwardenSyncError.httpError(401, _) {
            stateLock.withLock {
                state.accessToken = nil
                state.tokenExpiresAt = nil
            }
            session = try await ensureAuthenticatedSession(endpoints: endpoints, forceRefresh: true)
            syncDoc = try await fetchVaultSync(endpoints: endpoints, token: session.token)
        }
        let userKey = try await resolveUserKey(
            endpoints: endpoints,
            protectedKeyFromProfile: syncDoc.profileKey,
            existingKey: session.userKey
        )
        let folderId = try await ensureFolderIfNeeded(
            folderName: config.folderName,
            endpoints: endpoints,
            token: session.token,
            userKey: userKey
        )

        // Index existing remote AetherTerm credential ciphers by custom fields.
        var remoteSessionCiphers: [UUID: DecryptedSessionCipher] = [:]
        var remoteKeyCiphersById: [UUID: DecryptedKeyCipher] = [:]
        var remoteKeyCiphersByFingerprint: [String: DecryptedKeyCipher] = [:]

        for cipher in syncDoc.ciphers where cipher.deletedDate == nil {
            guard let itemKey = try? resolveItemKey(for: cipher, userKey: userKey),
                  let fields = cipher.fields, !fields.isEmpty else {
                continue
            }
            let decryptedFields = decryptFields(fields, key: itemKey)
            let kind = decryptedFields[Self.fieldKind]

            if kind == Self.fieldKindSSHSession,
               let sidRaw = decryptedFields[Self.fieldSessionId],
               let sid = UUID(uuidString: sidRaw) {
                let password = cipher.login?.password.flatMap { try? BitwardenCrypto.decryptString($0, key: itemKey) }
                let passphrase = decryptedFields[Self.fieldKeyPassphrase]
                let record = DecryptedSessionCipher(
                    cipher: cipher,
                    itemKey: itemKey,
                    sessionId: sid,
                    password: password?.isEmpty == true ? nil : password,
                    passphrase: passphrase?.isEmpty == true ? nil : passphrase,
                    revisionDate: parseISO8601Date(cipher.revisionDate)
                )
                remoteSessionCiphers[sid] = record
            } else if kind == Self.fieldKindSSHKey,
                      let kidRaw = decryptedFields[Self.fieldKeyId],
                      let kid = UUID(uuidString: kidRaw),
                      let encNotes = cipher.notes,
                      let privateKeyMaterial = try? openNote(encNotes, fields: cipher.fields, key: itemKey),
                      !privateKeyMaterial.isEmpty {
                let rawName = (try? BitwardenCrypto.decryptString(cipher.name, key: itemKey)) ?? "Bitwarden SSH Key"
                let cleanName = rawName.hasPrefix("[AetherTerm Key] ")
                    ? String(rawName.dropFirst("[AetherTerm Key] ".count))
                    : rawName
                let fingerprint = decryptedFields[Self.fieldFingerprint] ?? ""
                let record = DecryptedKeyCipher(
                    cipher: cipher,
                    itemKey: itemKey,
                    keyRecord: BitwardenSSHKeyCredentialRecord(
                        id: kid,
                        name: cleanName,
                        keyTypeRawValue: decryptedFields[Self.fieldKeyType] ?? "ed25519",
                        publicKeyContent: decryptedFields[Self.fieldPublicKey] ?? "",
                        fingerprintSHA256: fingerprint,
                        privateKeyMaterial: privateKeyMaterial,
                        passphrase: decryptedFields[Self.fieldKeyPassphrase],
                        createdAt: parseISO8601Date(cipher.creationDate) ?? Date()
                    ),
                    revisionDate: parseISO8601Date(cipher.revisionDate)
                )
                remoteKeyCiphersById[kid] = record
                if !fingerprint.isEmpty {
                    remoteKeyCiphersByFingerprint[fingerprint] = record
                }
            }
        }

        var uploadedSessions = 0
        var restoredSessions: [BitwardenRestoredSessionCredential] = []

        // 1. Merge SSH session passwords & passphrases.
        for local in localSessions {
            let localHasSecret = (local.password?.isEmpty == false) || (local.keyPassphrase?.isEmpty == false)
            let remote = remoteSessionCiphers[local.sessionId]
            let remoteHasSecret = (remote?.password?.isEmpty == false) || (remote?.passphrase?.isEmpty == false)

            switch strategy {
            case .overwriteCloud:
                if localHasSecret {
                    let unchanged = (remote?.password == local.password && remote?.passphrase == local.keyPassphrase)
                    if !unchanged {
                        try await upsertSessionCredentialCipher(
                            local: local,
                            existing: remote,
                            folderId: folderId,
                            userKey: userKey,
                            endpoints: endpoints,
                            token: session.token
                        )
                        uploadedSessions += 1
                    }
                }
            case .overwriteLocal:
                if let remote, remoteHasSecret {
                    restoredSessions.append(BitwardenRestoredSessionCredential(
                        sessionId: local.sessionId,
                        password: remote.password,
                        keyPassphrase: remote.passphrase,
                        revisionDate: remote.revisionDate
                    ))
                }
            case .smartMerge:
                if localHasSecret && !remoteHasSecret {
                    try await upsertSessionCredentialCipher(
                        local: local,
                        existing: remote,
                        folderId: folderId,
                        userKey: userKey,
                        endpoints: endpoints,
                        token: session.token
                    )
                    uploadedSessions += 1
                } else if !localHasSecret, let remote, remoteHasSecret {
                    restoredSessions.append(BitwardenRestoredSessionCredential(
                        sessionId: local.sessionId,
                        password: remote.password,
                        keyPassphrase: remote.passphrase,
                        revisionDate: remote.revisionDate
                    ))
                } else if localHasSecret, let remote, remoteHasSecret {
                    if remote.password != local.password || remote.passphrase != local.keyPassphrase {
                        let localDate = local.updatedAt ?? .distantPast
                        let remoteDate = remote.revisionDate ?? .distantPast
                        if remoteDate > localDate {
                            restoredSessions.append(BitwardenRestoredSessionCredential(
                                sessionId: local.sessionId,
                                password: remote.password,
                                keyPassphrase: remote.passphrase,
                                revisionDate: remote.revisionDate
                            ))
                        } else {
                            try await upsertSessionCredentialCipher(
                                local: local,
                                existing: remote,
                                folderId: folderId,
                                userKey: userKey,
                                endpoints: endpoints,
                                token: session.token
                            )
                            uploadedSessions += 1
                        }
                    }
                }
            }
        }

        // 2. Merge SSH Key Vault private keys.
        var uploadedKeys = 0
        var restoredKeys: [BitwardenSSHKeyCredentialRecord] = []
        let localKeyIds = Set(localVaultKeys.map(\.id))
        let localFingerprints = Set(localVaultKeys.map(\.fingerprintSHA256).filter { !$0.isEmpty })

        if strategy != .overwriteLocal {
            for localKey in localVaultKeys {
                let existing = remoteKeyCiphersById[localKey.id]
                    ?? (!localKey.fingerprintSHA256.isEmpty ? remoteKeyCiphersByFingerprint[localKey.fingerprintSHA256] : nil)
                let unchanged = existing?.keyRecord.privateKeyMaterial == localKey.privateKeyMaterial
                    && existing?.keyRecord.passphrase == localKey.passphrase
                    && existing?.keyRecord.name == localKey.name
                if existing == nil || !unchanged {
                    try await upsertSSHKeyCipher(
                        localKey: localKey,
                        existing: existing,
                        folderId: folderId,
                        userKey: userKey,
                        endpoints: endpoints,
                        token: session.token
                    )
                    uploadedKeys += 1
                }
            }
        }

        if strategy != .overwriteCloud {
            var seenRestoredIds = Set<UUID>()
            for remote in remoteKeyCiphersById.values {
                let record = remote.keyRecord
                guard !seenRestoredIds.contains(record.id) else { continue }
                let alreadyExistsLocally = localKeyIds.contains(record.id)
                    || (!record.fingerprintSHA256.isEmpty && localFingerprints.contains(record.fingerprintSHA256))
                if !alreadyExistsLocally || strategy == .overwriteLocal {
                    restoredKeys.append(record)
                    seenRestoredIds.insert(record.id)
                }
            }
        }

        return BitwardenCredentialSyncOutcome(
            uploadedSessionCount: uploadedSessions,
            uploadedKeyCount: uploadedKeys,
            restoredSessionCredentials: restoredSessions,
            restoredVaultKeys: restoredKeys
        )
    }

    // MARK: - Authentication & Key Unlock Internals

    private struct ActiveSession {
        let token: String
        let userKey: BitwardenSymmetricKey?
    }

    private func ensureAuthenticatedSession(
        endpoints: BitwardenEndpoints,
        forceRefresh: Bool
    ) async throws -> ActiveSession {
        if !forceRefresh {
            let cached: ActiveSession? = stateLock.withLock {
                if let token = state.accessToken,
                   let expiresAt = state.tokenExpiresAt,
                   expiresAt.timeIntervalSinceNow > 60 {
                    return ActiveSession(token: token, userKey: state.userKey)
                }
                return nil
            }
            if let cached {
                return cached
            }
        }

        let email = try Self.validateEmail(config.email)
        guard let masterPassword = try credentialStore.readBitwardenMasterPassword(for: config),
              !masterPassword.isEmpty else {
            throw BitwardenSyncError.missingCredential("尚未在钥匙串中保存 Bitwarden 主密码（用于本地端到端解密保险库）")
        }

        let tokenResponse: TokenResponse
        var kdfParams: BitwardenKDFParams?

        switch config.authMode {
        case .apiKey:
            guard let clientId = try credentialStore.readBitwardenClientId(for: config),
                  !clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let clientSecret = try credentialStore.readBitwardenClientSecret(for: config),
                  !clientSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw BitwardenSyncError.missingCredential("尚未在钥匙串中保存 Bitwarden 个人 API Key (client_id / client_secret)")
            }
            tokenResponse = try await requestAPIKeyToken(
                endpoints: endpoints,
                clientId: clientId.trimmingCharacters(in: .whitespacesAndNewlines),
                clientSecret: clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            if let tokenKDF = tokenResponse.kdfParams {
                kdfParams = tokenKDF
            } else {
                kdfParams = try await fetchPreloginKDF(endpoints: endpoints, email: email)
            }
        case .masterPassword:
            let prelogin = try await fetchPreloginKDF(endpoints: endpoints, email: email)
            kdfParams = prelogin
            let masterKey = try BitwardenCrypto.deriveMasterKey(
                email: email,
                masterPassword: masterPassword,
                kdf: prelogin
            )
            let masterPasswordHash = try BitwardenCrypto.deriveMasterPasswordHash(
                masterKey: masterKey,
                masterPassword: masterPassword
            )
            tokenResponse = try await requestPasswordToken(
                endpoints: endpoints,
                email: email,
                masterPasswordHash: masterPasswordHash,
                totpCode: totpProvider?()
            )
        }

        var unlockedKey: BitwardenSymmetricKey?
        if let protectedKey = tokenResponse.protectedKey, let kdf = kdfParams {
            let masterKey = try BitwardenCrypto.deriveMasterKey(
                email: email,
                masterPassword: masterPassword,
                kdf: kdf
            )
            let stretched = try BitwardenCrypto.stretchMasterKey(masterKey)
            do {
                unlockedKey = try BitwardenCrypto.decryptUserSymmetricKey(
                    protectedKey: protectedKey,
                    stretchedMasterKey: stretched
                )
            } catch {
                throw BitwardenSyncError.masterPasswordDecryptFailed
            }
        }

        let expiresAt = Date().addingTimeInterval(TimeInterval(max(120, tokenResponse.expiresIn)))
        stateLock.withLock {
            state.accessToken = tokenResponse.accessToken
            state.tokenExpiresAt = expiresAt
            state.kdfParams = kdfParams
            if let unlockedKey {
                state.userKey = unlockedKey
            }
        }
        return ActiveSession(token: tokenResponse.accessToken, userKey: unlockedKey)
    }

    private func resolveUserKey(
        endpoints: BitwardenEndpoints,
        protectedKeyFromProfile: String?,
        existingKey: BitwardenSymmetricKey?
    ) async throws -> BitwardenSymmetricKey {
        if let existingKey {
            return existingKey
        }
        guard let protectedKey = protectedKeyFromProfile, !protectedKey.isEmpty else {
            throw BitwardenSyncError.invalidResponse("同步响应中缺少受保护的保险库密钥 (profile.key)")
        }
        let email = try Self.validateEmail(config.email)
        guard let masterPassword = try credentialStore.readBitwardenMasterPassword(for: config),
              !masterPassword.isEmpty else {
            throw BitwardenSyncError.missingCredential("尚未在钥匙串中保存 Bitwarden 主密码")
        }
        let kdf: BitwardenKDFParams
        if let cachedKDF = stateLock.withLock({ state.kdfParams }) {
            kdf = cachedKDF
        } else {
            let fetched = try await fetchPreloginKDF(endpoints: endpoints, email: email)
            stateLock.withLock { state.kdfParams = fetched }
            kdf = fetched
        }
        let masterKey = try BitwardenCrypto.deriveMasterKey(
            email: email,
            masterPassword: masterPassword,
            kdf: kdf
        )
        let stretched = try BitwardenCrypto.stretchMasterKey(masterKey)
        do {
            let key = try BitwardenCrypto.decryptUserSymmetricKey(
                protectedKey: protectedKey,
                stretchedMasterKey: stretched
            )
            stateLock.withLock { state.userKey = key }
            return key
        } catch {
            throw BitwardenSyncError.masterPasswordDecryptFailed
        }
    }

    // MARK: - HTTP Requests

    private func fetchPreloginKDF(endpoints: BitwardenEndpoints, email: String) async throws -> BitwardenKDFParams {
        var req = URLRequest(url: endpoints.preloginURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["email": email])

        let (data, http) = try await performRequest(req)
        guard (200...299).contains(http.statusCode) else {
            throw BitwardenSyncError.httpError(http.statusCode, extractErrorMessage(from: data))
        }
        guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BitwardenSyncError.invalidResponse("prelogin 返回非 JSON 对象")
        }
        let kdfRaw = intValue(in: dict, keys: ["kdf", "Kdf"]) ?? 0
        let kdfType = BitwardenKDFType(rawValue: kdfRaw) ?? .pbkdf2SHA256
        let iterations = intValue(in: dict, keys: ["kdfIterations", "KdfIterations"])
            ?? (kdfType == .argon2id ? 3 : 600_000)
        let memory = intValue(in: dict, keys: ["kdfMemory", "KdfMemory"])
        let parallelism = intValue(in: dict, keys: ["kdfParallelism", "KdfParallelism"])
        return BitwardenKDFParams(type: kdfType, iterations: iterations, memoryMB: memory, parallelism: parallelism)
    }

    private func requestAPIKeyToken(
        endpoints: BitwardenEndpoints,
        clientId: String,
        clientSecret: String
    ) async throws -> TokenResponse {
        let deviceId = config.deviceIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "aetherterm-macos-vault-sync"
            : config.deviceIdentifier
        let formFields: [(String, String)] = [
            ("grant_type", "client_credentials"),
            ("scope", "api"),
            ("client_id", clientId),
            ("client_secret", clientSecret),
            ("device_type", "21"),
            ("device_identifier", deviceId),
            ("device_name", "AetherTerm")
        ]
        return try await postTokenForm(endpoints: endpoints, fields: formFields)
    }

    private func requestPasswordToken(
        endpoints: BitwardenEndpoints,
        email: String,
        masterPasswordHash: String,
        totpCode: String?
    ) async throws -> TokenResponse {
        let deviceId = config.deviceIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "aetherterm-macos-vault-sync"
            : config.deviceIdentifier
        var formFields: [(String, String)] = [
            ("grant_type", "password"),
            ("username", email),
            ("password", masterPasswordHash),
            ("scope", "api offline_access"),
            ("client_id", "connector"),
            ("deviceType", "21"),
            ("deviceIdentifier", deviceId),
            ("deviceName", "AetherTerm")
        ]
        if let totp = totpCode?.trimmingCharacters(in: .whitespacesAndNewlines), !totp.isEmpty {
            formFields.append(("twoFactorToken", totp))
            formFields.append(("twoFactorProvider", "0"))
            formFields.append(("twoFactorRemember", "0"))
        }
        return try await postTokenForm(endpoints: endpoints, fields: formFields)
    }

    private func postTokenForm(
        endpoints: BitwardenEndpoints,
        fields: [(String, String)]
    ) async throws -> TokenResponse {
        var req = URLRequest(url: endpoints.tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let normalizedEmail = try? Self.validateEmail(config.email) {
            let authEmail = Data(normalizedEmail.utf8)
                .base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            req.setValue(authEmail, forHTTPHeaderField: "Auth-Email")
        }
        req.httpBody = Data(encodeFormURLEncoded(fields).utf8)

        let (data, http) = try await performRequest(req)
        if http.statusCode == 400 || http.statusCode == 401 {
            if let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if dict["TwoFactorProviders"] != nil || dict["TwoFactorProviders2"] != nil
                    || dict["twoFactorProviders"] != nil || dict["twoFactorProviders2"] != nil {
                    throw BitwardenSyncError.twoFactorRequired
                }
                throw BitwardenSyncError.authenticationFailed(extractErrorMessage(from: data))
            }
            throw BitwardenSyncError.authenticationFailed("凭证无效或服务器拒绝登录 (HTTP \(http.statusCode))")
        }
        guard (200...299).contains(http.statusCode) else {
            throw BitwardenSyncError.httpError(http.statusCode, extractErrorMessage(from: data))
        }
        guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = stringValue(in: dict, keys: ["access_token", "AccessToken"]),
              !accessToken.isEmpty else {
            throw BitwardenSyncError.invalidResponse("Token 响应缺少 access_token")
        }

        let expiresIn = intValue(in: dict, keys: ["expires_in", "ExpiresIn"]) ?? 3600
        let protectedKey = stringValue(in: dict, keys: ["Key", "key"])
        var kdfParams: BitwardenKDFParams?
        if let kdfRaw = intValue(in: dict, keys: ["Kdf", "kdf"]),
           let iterations = intValue(in: dict, keys: ["KdfIterations", "kdfIterations"]) {
            let kdfType = BitwardenKDFType(rawValue: kdfRaw) ?? .pbkdf2SHA256
            kdfParams = BitwardenKDFParams(
                type: kdfType,
                iterations: iterations,
                memoryMB: intValue(in: dict, keys: ["KdfMemory", "kdfMemory"]),
                parallelism: intValue(in: dict, keys: ["KdfParallelism", "kdfParallelism"])
            )
        }
        return TokenResponse(
            accessToken: accessToken,
            expiresIn: expiresIn,
            protectedKey: protectedKey,
            kdfParams: kdfParams
        )
    }

    private func fetchVaultSync(endpoints: BitwardenEndpoints, token: String) async throws -> VaultSyncDocument {
        var req = URLRequest(url: endpoints.syncURL)
        req.httpMethod = "GET"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, http) = try await performRequest(req)
        guard (200...299).contains(http.statusCode) else {
            throw BitwardenSyncError.httpError(http.statusCode, extractErrorMessage(from: data))
        }
        guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BitwardenSyncError.invalidResponse("sync 响应不是有效的 JSON 对象")
        }

        let profileDict = (dict["profile"] as? [String: Any]) ?? (dict["Profile"] as? [String: Any])
        let profileKey = profileDict.flatMap { stringValue(in: $0, keys: ["key", "Key"]) }

        let rawFoldersArray = (dict["folders"] as? [[String: Any]]) ?? (dict["Folders"] as? [[String: Any]]) ?? []
        let folders = rawFoldersArray.compactMap { item -> RawFolder? in
            guard let id = stringValue(in: item, keys: ["id", "Id"]),
                  let name = stringValue(in: item, keys: ["name", "Name"]) else {
                return nil
            }
            return RawFolder(id: id, name: name)
        }

        let rawCiphersArray = (dict["ciphers"] as? [[String: Any]]) ?? (dict["Ciphers"] as? [[String: Any]]) ?? []
        let ciphers = rawCiphersArray.compactMap(parseRawCipher)

        return VaultSyncDocument(profileKey: profileKey, folders: folders, ciphers: ciphers)
    }

    private func ensureFolderIfNeeded(
        folderName: String,
        endpoints: BitwardenEndpoints,
        token: String,
        userKey: BitwardenSymmetricKey
    ) async throws -> String? {
        let trimmed = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let cached = stateLock.withLock({ state.cachedFolderId }) {
            return cached
        }
        let encFolderName = try BitwardenCrypto.encryptString(trimmed, key: userKey)
        var req = URLRequest(url: endpoints.foldersURL)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["name": encFolderName])

        let (data, http) = try await performRequest(req)
        guard (200...299).contains(http.statusCode),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = stringValue(in: dict, keys: ["id", "Id"]) else {
            return nil
        }
        stateLock.withLock { state.cachedFolderId = id }
        return id
    }

    private func postCipher(
        body: [String: Any],
        endpoints: BitwardenEndpoints,
        token: String
    ) async throws -> RawCipher {
        var req = URLRequest(url: endpoints.ciphersURL)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, http) = try await performRequest(req)
        guard (200...299).contains(http.statusCode) else {
            throw BitwardenSyncError.httpError(http.statusCode, extractErrorMessage(from: data))
        }
        guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let parsed = parseRawCipher(dict) else {
            throw BitwardenSyncError.invalidResponse("创建 Bitwarden 条目返回结构无效")
        }
        return parsed
    }

    private func putCipher(
        id: String,
        body: [String: Any],
        endpoints: BitwardenEndpoints,
        token: String
    ) async throws -> RawCipher {
        var req = URLRequest(url: endpoints.cipherURL(id: id))
        req.httpMethod = "PUT"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, http) = try await performRequest(req)
        guard (200...299).contains(http.statusCode) else {
            throw BitwardenSyncError.httpError(http.statusCode, extractErrorMessage(from: data))
        }
        guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let parsed = parseRawCipher(dict) else {
            throw BitwardenSyncError.invalidResponse("更新 Bitwarden 条目返回结构无效")
        }
        return parsed
    }

    private func upsertSessionCredentialCipher(
        local: BitwardenSessionCredentialInput,
        existing: DecryptedSessionCipher?,
        folderId: String?,
        userKey: BitwardenSymmetricKey,
        endpoints: BitwardenEndpoints,
        token: String
    ) async throws {
        let encKey = existing?.itemKey ?? userKey
        let displayTitle = "[AetherTerm SSH] \(local.sessionName) (\(local.username)@\(local.host))"
        let encName = try BitwardenCrypto.encryptString(displayTitle, key: encKey)
        let encUser = try BitwardenCrypto.encryptString(local.username, key: encKey)
        let encUri = try BitwardenCrypto.encryptString("ssh://\(local.host):\(local.port)", key: encKey)

        var loginObj: [String: Any] = [
            "username": encUser,
            "uris": [["uri": encUri, "match": NSNull()]]
        ]
        if let password = local.password, !password.isEmpty {
            loginObj["password"] = try BitwardenCrypto.encryptString(password, key: encKey)
        } else {
            loginObj["password"] = NSNull()
        }

        var fields: [[String: Any]] = [
            [
                "name": try BitwardenCrypto.encryptString(Self.fieldKind, key: encKey),
                "value": try BitwardenCrypto.encryptString(Self.fieldKindSSHSession, key: encKey),
                "type": 0
            ],
            [
                "name": try BitwardenCrypto.encryptString(Self.fieldSessionId, key: encKey),
                "value": try BitwardenCrypto.encryptString(local.sessionId.uuidString, key: encKey),
                "type": 0
            ]
        ]
        if let passphrase = local.keyPassphrase, !passphrase.isEmpty {
            fields.append([
                "name": try BitwardenCrypto.encryptString(Self.fieldKeyPassphrase, key: encKey),
                "value": try BitwardenCrypto.encryptString(passphrase, key: encKey),
                "type": 1
            ])
        }

        var body: [String: Any] = [
            "type": 1,
            "name": encName,
            "login": loginObj,
            "fields": fields,
            "favorite": existing?.cipher.favorite ?? false,
            "reprompt": existing?.cipher.reprompt ?? 0
        ]
        if let folderId = folderId ?? existing?.cipher.folderId {
            body["folderId"] = folderId
        } else {
            body["folderId"] = NSNull()
        }
        if let itemKeyEnc = existing?.cipher.key {
            body["key"] = itemKeyEnc
        }

        if let existingId = existing?.cipher.id {
            _ = try await putCipher(id: existingId, body: body, endpoints: endpoints, token: token)
        } else {
            _ = try await postCipher(body: body, endpoints: endpoints, token: token)
        }
    }

    private func upsertSSHKeyCipher(
        localKey: BitwardenSSHKeyCredentialRecord,
        existing: DecryptedKeyCipher?,
        folderId: String?,
        userKey: BitwardenSymmetricKey,
        endpoints: BitwardenEndpoints,
        token: String
    ) async throws {
        let encKey = existing?.itemKey ?? userKey
        let encName = try BitwardenCrypto.encryptString("[AetherTerm Key] \(localKey.name)", key: encKey)
        let sealed = try Self.sealNote(localKey.privateKeyMaterial, key: encKey)

        var fields: [[String: Any]] = [
            [
                "name": try BitwardenCrypto.encryptString(Self.fieldKind, key: encKey),
                "value": try BitwardenCrypto.encryptString(Self.fieldKindSSHKey, key: encKey),
                "type": 0
            ],
            [
                "name": try BitwardenCrypto.encryptString(Self.fieldKeyId, key: encKey),
                "value": try BitwardenCrypto.encryptString(localKey.id.uuidString, key: encKey),
                "type": 0
            ],
            [
                "name": try BitwardenCrypto.encryptString(Self.fieldKeyType, key: encKey),
                "value": try BitwardenCrypto.encryptString(localKey.keyTypeRawValue, key: encKey),
                "type": 0
            ],
            [
                "name": try BitwardenCrypto.encryptString(Self.fieldPublicKey, key: encKey),
                "value": try BitwardenCrypto.encryptString(localKey.publicKeyContent, key: encKey),
                "type": 0
            ],
            [
                "name": try BitwardenCrypto.encryptString(Self.fieldFingerprint, key: encKey),
                "value": try BitwardenCrypto.encryptString(localKey.fingerprintSHA256, key: encKey),
                "type": 0
            ]
        ]
        if let passphrase = localKey.passphrase, !passphrase.isEmpty {
            fields.append([
                "name": try BitwardenCrypto.encryptString(Self.fieldKeyPassphrase, key: encKey),
                "value": try BitwardenCrypto.encryptString(passphrase, key: encKey),
                "type": 1
            ])
        }

        var body: [String: Any] = [
            "type": 2,
            "name": encName,
            "notes": sealed.notes,
            "secureNote": ["type": 0],
            "fields": fields + sealed.fields,
            "favorite": existing?.cipher.favorite ?? false,
            "reprompt": existing?.cipher.reprompt ?? 0
        ]
        if let folderId = folderId ?? existing?.cipher.folderId {
            body["folderId"] = folderId
        } else {
            body["folderId"] = NSNull()
        }
        if let itemKeyEnc = existing?.cipher.key {
            body["key"] = itemKeyEnc
        }

        if let existingId = existing?.cipher.id {
            _ = try await putCipher(id: existingId, body: body, endpoints: endpoints, token: token)
        } else {
            _ = try await postCipher(body: body, endpoints: endpoints, token: token)
        }
    }

    private func performRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var req = request
        req.setValue(Self.clientNameHeaderValue, forHTTPHeaderField: "Bitwarden-Client-Name")
        req.setValue(Self.clientVersionHeaderValue, forHTTPHeaderField: "Bitwarden-Client-Version")
        req.setValue(Self.deviceTypeHeaderValue, forHTTPHeaderField: "Device-Type")
        req.setValue("Bitwarden_CLI/\(Self.clientVersionHeaderValue) (MACOS) AetherTerm", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await urlSession.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw BitwardenSyncError.invalidResponse("非 HTTP 响应")
        }
        return (data, http)
    }

    // MARK: - Vault Lookup & Decryption Helpers

    private struct TokenResponse {
        let accessToken: String
        let expiresIn: Int
        let protectedKey: String?
        let kdfParams: BitwardenKDFParams?
    }

    private struct RawFolder {
        let id: String
        let name: String
    }

    private struct RawField {
        let name: String?
        let value: String?
        let type: Int
    }

    private struct RawLogin {
        let username: String?
        let password: String?
    }

    private struct RawCipher {
        let id: String
        let type: Int
        let folderId: String?
        let name: String
        let notes: String?
        let key: String?
        let favorite: Bool?
        let reprompt: Int?
        let revisionDate: String?
        let creationDate: String?
        let deletedDate: String?
        let login: RawLogin?
        let fields: [RawField]?
    }

    private struct VaultSyncDocument {
        let profileKey: String?
        let folders: [RawFolder]
        let ciphers: [RawCipher]
    }

    private struct MatchedCipher {
        let cipher: RawCipher
        let itemKey: BitwardenSymmetricKey
    }

    private struct DecryptedSessionCipher {
        let cipher: RawCipher
        let itemKey: BitwardenSymmetricKey
        let sessionId: UUID
        let password: String?
        let passphrase: String?
        let revisionDate: Date?
    }

    private struct DecryptedKeyCipher {
        let cipher: RawCipher
        let itemKey: BitwardenSymmetricKey
        let keyRecord: BitwardenSSHKeyCredentialRecord
        let revisionDate: Date?
    }

    private func parseRawCipher(_ dict: [String: Any]) -> RawCipher? {
        guard let id = stringValue(in: dict, keys: ["id", "Id"]),
              let type = intValue(in: dict, keys: ["type", "Type"]),
              let name = stringValue(in: dict, keys: ["name", "Name"]) else {
            return nil
        }
        let loginDict = (dict["login"] as? [String: Any]) ?? (dict["Login"] as? [String: Any])
        let login = loginDict.map {
            RawLogin(
                username: stringValue(in: $0, keys: ["username", "Username"]),
                password: stringValue(in: $0, keys: ["password", "Password"])
            )
        }
        let rawFields = (dict["fields"] as? [[String: Any]]) ?? (dict["Fields"] as? [[String: Any]])
        let fields = rawFields?.map {
            RawField(
                name: stringValue(in: $0, keys: ["name", "Name"]),
                value: stringValue(in: $0, keys: ["value", "Value"]),
                type: intValue(in: $0, keys: ["type", "Type"]) ?? 0
            )
        }
        return RawCipher(
            id: id,
            type: type,
            folderId: stringValue(in: dict, keys: ["folderId", "FolderId"]),
            name: name,
            notes: stringValue(in: dict, keys: ["notes", "Notes"]),
            key: stringValue(in: dict, keys: ["key", "Key"]),
            favorite: (dict["favorite"] as? Bool) ?? (dict["Favorite"] as? Bool),
            reprompt: intValue(in: dict, keys: ["reprompt", "Reprompt"]),
            revisionDate: stringValue(in: dict, keys: ["revisionDate", "RevisionDate"]),
            creationDate: stringValue(in: dict, keys: ["creationDate", "CreationDate"]),
            deletedDate: stringValue(in: dict, keys: ["deletedDate", "DeletedDate"]),
            login: login,
            fields: fields
        )
    }

    private func findFolderId(
        named folderName: String,
        in folders: [RawFolder],
        userKey: BitwardenSymmetricKey
    ) -> String? {
        let trimmed = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for folder in folders {
            if let decrypted = try? BitwardenCrypto.decryptString(folder.name, key: userKey),
               decrypted == trimmed {
                return folder.id
            }
        }
        return nil
    }

    private func resolveItemKey(
        for cipher: RawCipher,
        userKey: BitwardenSymmetricKey
    ) throws -> BitwardenSymmetricKey {
        if let encCipherKey = cipher.key, !encCipherKey.isEmpty {
            return try BitwardenCrypto.decryptCipherKey(encCipherKey, userKey: userKey)
        }
        return userKey
    }

    private func findVaultNoteCipher(
        named targetName: String,
        preferredFolderId: String?,
        in ciphers: [RawCipher],
        userKey: BitwardenSymmetricKey
    ) -> MatchedCipher? {
        var fallbackMatch: MatchedCipher?
        for cipher in ciphers where cipher.type == 2 && cipher.deletedDate == nil {
            guard let itemKey = try? resolveItemKey(for: cipher, userKey: userKey),
                  let decryptedName = try? BitwardenCrypto.decryptString(cipher.name, key: itemKey),
                  decryptedName == targetName else {
                continue
            }
            if let preferredFolderId, cipher.folderId == preferredFolderId {
                return MatchedCipher(cipher: cipher, itemKey: itemKey)
            }
            if fallbackMatch == nil {
                fallbackMatch = MatchedCipher(cipher: cipher, itemKey: itemKey)
            }
        }
        return fallbackMatch
    }

    private func decryptFields(_ fields: [RawField], key: BitwardenSymmetricKey) -> [String: String] {
        var result: [String: String] = [:]
        for field in fields {
            guard let encName = field.name,
                  let encVal = field.value,
                  let name = try? BitwardenCrypto.decryptString(encName, key: key),
                  let value = try? BitwardenCrypto.decryptString(encVal, key: key) else {
                continue
            }
            result[name] = value
        }
        return result
    }

    // MARK: - Formatting & Parsing Helpers

    private func stringValue(in dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let val = dict[key] as? String {
                return val
            }
        }
        return nil
    }

    private func intValue(in dict: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            if let val = dict[key] as? Int {
                return val
            }
            if let num = dict[key] as? NSNumber {
                return num.intValue
            }
        }
        return nil
    }

    private func extractErrorMessage(from data: Data) -> String {
        if let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let model = (dict["ErrorModel"] as? [String: Any]) ?? (dict["errorModel"] as? [String: Any]),
               let msg = nonEmptyStringValue(in: model, keys: ["Message", "message"]) {
                return msg
            }
            if let msg = nonEmptyStringValue(in: dict, keys: ["error_description", "message", "Message", "error"]) {
                return msg
            }
        }
        let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "未知服务器错误" : String(raw.prefix(240))
    }

    private func nonEmptyStringValue(in dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let val = dict[key] as? String {
                let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }

    private func encodeFormURLEncoded(_ pairs: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._*")
        return pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }

    private func parseISO8601Date(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = withFrac.date(from: raw) {
            return parsed
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    private static func containsControlCharacters(_ str: String) -> Bool {
        str.unicodeScalars.contains { scalar in
            (scalar.value < 0x20) || scalar.value == 0x7F
        }
    }

    private static func isLoopbackHost(_ rawHost: String) -> Bool {
        let h = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return h == "localhost" || h == "127.0.0.1" || h == "::1"
    }
}
