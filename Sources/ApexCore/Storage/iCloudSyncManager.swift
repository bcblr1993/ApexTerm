import Foundation
import Combine
import CryptoKit
import Darwin
import os

/// Central manager orchestrating multi-device synchronization via iCloud Drive, SFTP, GitHub, or WebDAV
@MainActor
public final class iCloudSyncManager: ObservableObject {
    public static let shared = iCloudSyncManager()
    
    @Published public private(set) var syncStatus: iCloudSyncStatus = .idle(lastSyncDate: nil)
    @Published public private(set) var lastSyncDate: Date? = nil
    @Published public private(set) var lastSyncResult: iCloudSyncResult? = nil
    @Published public private(set) var lastSyncSuccessBanner: String? = nil
    @Published public private(set) var showSuccessPulse: Bool = false
    @Published public private(set) var activeSourceDisplayName: String = SyncSourceType.iCloud.displayName
    @Published public private(set) var lastSyncSummary: String? = nil
    @Published public private(set) var consecutiveFailureCount: Int = 0
    @Published public private(set) var hasConflict: Bool = false
    @Published public private(set) var recentActivityLog: [SyncActivityLogEntry] = []
    @Published public private(set) var perSourceStatus: [SyncSourceType: SyncSourceStatusSnapshot] = [:]

    /// Master switch controlling whether cloud synchronization is enabled.
    @Published public var isSyncEnabled: Bool {
        didSet {
            guard !isUpdatingConfigInternally else { return }
            isUpdatingConfigInternally = true
            sourceConfiguration.isSyncEnabled = isSyncEnabled
            sourceConfiguration.save(to: userDefaults)
            isUpdatingConfigInternally = false
            if !isSyncEnabled {
                cancelPendingDebouncedSync()
            }
            activeSourceDisplayName = computeActiveSourceDisplayName(for: sourceConfiguration)
            reconfigureAutoSyncTimer()
        }
    }

    @Published public var sourceConfiguration: SyncSourceConfiguration {
        didSet {
            guard !isUpdatingConfigInternally else { return }
            sourceConfiguration.save(to: userDefaults)
            syncDerivedConfigState()
        }
    }

    @Published public var syncInterval: SyncIntervalOption {
        didSet {
            guard !isUpdatingConfigInternally else { return }
            isUpdatingConfigInternally = true
            sourceConfiguration.syncInterval = syncInterval
            sourceConfiguration.save(to: userDefaults)
            isUpdatingConfigInternally = false
            reconfigureAutoSyncTimer()
        }
    }

    @Published public var pushOnChangeEnabled: Bool {
        didSet {
            guard !isUpdatingConfigInternally else { return }
            isUpdatingConfigInternally = true
            sourceConfiguration.pushOnChangeEnabled = pushOnChangeEnabled
            sourceConfiguration.save(to: userDefaults)
            isUpdatingConfigInternally = false
            if !pushOnChangeEnabled {
                cancelPendingDebouncedSync()
            }
        }
    }

    @Published public var conflictStrategy: iCloudConflictStrategy {
        didSet {
            userDefaults.set(conflictStrategy.rawValue, forKey: "icloud.sync.conflictStrategy")
        }
    }
    @Published public var isAutoSyncEnabled: Bool {
        didSet {
            userDefaults.set(isAutoSyncEnabled, forKey: "icloud.sync.autoEnabled")
            reconfigureAutoSyncTimer()
        }
    }
    
    public let storageBackend: iCloudStorageBackend
    public let sessionStore: SessionStore
    public let bookmarkManager: SFTPBookmarkManager
    public let tunnelManager: SSHTunnelManager
    public let batchTemplateStore: BatchCommandTemplateStore
    public let deviceId: String
    public let deviceName: String

    /// Active backend routed from `sourceConfiguration` (or the injected test backend when provided without a factory).
    public var activeBackend: CloudStorageBackend {
        if hasExplicitStorageBackend && backendFactory == nil {
            return storageBackend
        }
        return dynamicBackend
    }

    /// Currently scheduled periodic timer interval in seconds, or `nil` when periodic timer is inactive.
    public private(set) var activePeriodicTimerInterval: TimeInterval? = nil

    /// Whether a debounced local-change sync is currently queued.
    public var hasPendingDebouncedSync: Bool {
        debouncedSyncTask != nil
    }

    /// Local sync baseline persisted when `stateStorageURL` is configured (for `.shared` or explicit test state URL).
    private struct SyncBaselineState: Codable {
        var knownSessionIDs: Set<UUID> = []
        var knownSnippetIDs: Set<UUID> = []
        var knownTriggerIDs: Set<UUID> = []
        var knownTunnelIDs: Set<UUID> = []
        var knownBatchTemplateIDs: Set<UUID> = []
        var knownFolderIDs: Set<UUID> = []
        var knownBookmarkPaths: Set<String> = []
        var itemHashes: [UUID: String] = [:]
        var itemUpdatedAt: [UUID: Date] = [:]
        var deletedTombstones: [UUID: Date] = [:]
        var deletedBookmarkPaths: [String: Date] = [:]

        init() {}

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            knownSessionIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .knownSessionIDs) ?? []
            knownSnippetIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .knownSnippetIDs) ?? []
            knownTriggerIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .knownTriggerIDs) ?? []
            knownTunnelIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .knownTunnelIDs) ?? []
            knownBatchTemplateIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .knownBatchTemplateIDs) ?? []
            knownFolderIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .knownFolderIDs) ?? []
            knownBookmarkPaths = try container.decodeIfPresent(Set<String>.self, forKey: .knownBookmarkPaths) ?? []
            itemHashes = try container.decodeIfPresent([UUID: String].self, forKey: .itemHashes) ?? [:]
            itemUpdatedAt = try container.decodeIfPresent([UUID: Date].self, forKey: .itemUpdatedAt) ?? [:]
            deletedTombstones = try container.decodeIfPresent([UUID: Date].self, forKey: .deletedTombstones) ?? [:]
            deletedBookmarkPaths = try container.decodeIfPresent([String: Date].self, forKey: .deletedBookmarkPaths) ?? [:]
        }
    }

    private struct PendingSyncRequest {
        var strategy: iCloudConflictStrategy
        var continuations: [CheckedContinuation<iCloudSyncResult, Error>]
    }

    private var baselineState = SyncBaselineState()
    private let stateStorageURL: URL?
    private let userDefaults: UserDefaults
    private let credentialStore: SyncCredentialStore
    private let sshSecretStore: SyncCredentialStore
    private let sshKeyVaultManager: SSHKeyVaultManager?
    private let hasExplicitStorageBackend: Bool
    private let backendFactory: (@Sendable (SyncSourceConfiguration) -> CloudStorageBackend)?
    private var dynamicBackend: CloudStorageBackend
    private let sessionSnapshotCache = OSAllocatedUnfairLock<[UUID: Session]>(initialState: [:])
    private let applyingRemoteChangesLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let transientBitwardenTOTPLock = OSAllocatedUnfairLock<String?>(initialState: nil)

    /// In-memory-only one-time TOTP code used only during Bitwarden password-grant authentication. Never persisted.
    public var transientBitwardenTOTP: String? {
        get { transientBitwardenTOTPLock.withLock { $0 } }
        set {
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            transientBitwardenTOTPLock.withLock { $0 = (trimmed?.isEmpty == false) ? trimmed : nil }
        }
    }
    private var lastCommittedLocalDigest: String? = nil
    private var autoSyncTask: Task<Void, Never>? = nil
    private var debouncedSyncTask: Task<Void, Never>? = nil
    private var successPulseTask: Task<Void, Never>? = nil
    private let debounceIntervalOverride: TimeInterval?
    private let successPulseDuration: TimeInterval
    private var cancellables: Set<AnyCancellable> = []
    private var isUpdatingConfigInternally = false
    private var isApplyingRemoteChanges = false
    private var isSyncing = false
    private var pendingSyncRequest: PendingSyncRequest? = nil
    private let encoder: JSONEncoder
    private let compactEncoder: JSONEncoder
    private let decoder: JSONDecoder
    
    public init(
        storageBackend: iCloudStorageBackend? = nil,
        sessionStore: SessionStore = .shared,
        bookmarkManager: SFTPBookmarkManager = .shared,
        tunnelManager: SSHTunnelManager = .shared,
        batchTemplateStore: BatchCommandTemplateStore = .shared,
        conflictStrategy: iCloudConflictStrategy? = nil,
        deviceId: String = Host.current().localizedName ?? UUID().uuidString,
        deviceName: String = Host.current().localizedName ?? "Mac",
        stateStorageURL: URL? = nil,
        userDefaults: UserDefaults = .standard,
        credentialStore: SyncCredentialStore = KeychainSyncCredentialStore.shared,
        sshKeyVaultManager: SSHKeyVaultManager? = nil,
        sshSecretStore: SyncCredentialStore? = nil,
        debounceIntervalOverride: TimeInterval? = nil,
        successPulseDuration: TimeInterval = 4.0,
        backendFactory: (@Sendable (SyncSourceConfiguration) -> CloudStorageBackend)? = nil
    ) {
        self.userDefaults = userDefaults
        self.credentialStore = credentialStore
        self.sshSecretStore = sshSecretStore ?? credentialStore
        if let sshKeyVaultManager {
            self.sshKeyVaultManager = sshKeyVaultManager
        } else if storageBackend == nil && backendFactory == nil {
            self.sshKeyVaultManager = SSHKeyVaultManager.shared
        } else {
            self.sshKeyVaultManager = nil
        }
        self.debounceIntervalOverride = debounceIntervalOverride
        self.successPulseDuration = max(0.02, successPulseDuration)
        self.backendFactory = backendFactory
        self.hasExplicitStorageBackend = (storageBackend != nil)

        let loadedConfig = SyncSourceConfiguration.load(from: userDefaults)
        self.isSyncEnabled = loadedConfig.isSyncEnabled
        self.sourceConfiguration = loadedConfig
        self.syncInterval = loadedConfig.syncInterval
        self.pushOnChangeEnabled = loadedConfig.pushOnChangeEnabled

        let defaultBackend = storageBackend ?? UbiquityCloudStorageBackend()
        self.storageBackend = defaultBackend
        self.dynamicBackend = defaultBackend
        self.sessionStore = sessionStore
        self.bookmarkManager = bookmarkManager
        self.tunnelManager = tunnelManager
        self.batchTemplateStore = batchTemplateStore
        self.deviceId = deviceId
        self.deviceName = deviceName

        if let stateStorageURL {
            self.stateStorageURL = stateStorageURL
        } else if storageBackend == nil && backendFactory == nil {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = SessionStore.defaultDirectory(appSupport: appSupport, bundleIdentifier: Bundle.main.bundleIdentifier)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.stateStorageURL = dir.appendingPathComponent("icloud_sync_baseline.json")
        } else {
            self.stateStorageURL = nil
        }
        
        if let explicit = conflictStrategy {
            self.conflictStrategy = explicit
        } else {
            let savedStrategyRaw = userDefaults.string(forKey: "icloud.sync.conflictStrategy") ?? ""
            self.conflictStrategy = iCloudConflictStrategy(rawValue: savedStrategyRaw) ?? .smartMerge
        }
        self.isAutoSyncEnabled = userDefaults.bool(forKey: "icloud.sync.autoEnabled")
        
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = enc

        let compact = JSONEncoder()
        compact.dateEncodingStrategy = .iso8601
        compact.outputFormatting = [.sortedKeys]
        self.compactEncoder = compact
        
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec

        refreshSessionSnapshotCache()
        self.dynamicBackend = buildDynamicBackend(for: loadedConfig)
        self.activeSourceDisplayName = computeActiveSourceDisplayName(for: loadedConfig)

        loadBaselineState()
        self.lastCommittedLocalDigest = currentLocalSyncableDigest()
        observeStoreChanges()
        reconfigureAutoSyncTimer()
    }

    deinit {
        autoSyncTask?.cancel()
        debouncedSyncTask?.cancel()
        successPulseTask?.cancel()
    }

    // MARK: - Multi-Source Configuration & Connection Testing

    /// Whether at least one individual sync source switch is enabled (independent of master switch).
    public var hasAnyEnabledSource: Bool {
        !sourceConfiguration.orderedEnabledSources.isEmpty
    }

    /// Sources currently active for sync (empty when master switch is off).
    public var effectiveEnabledSources: [SyncSourceType] {
        sourceConfiguration.effectiveEnabledSources
    }

    /// Returns whether the specified sync source's individual switch is enabled.
    public func isSourceEnabled(_ source: SyncSourceType) -> Bool {
        sourceConfiguration.isSourceEnabled(source)
    }

    /// Toggles an individual sync source switch on or off and persists the updated configuration.
    public func setSourceEnabled(_ source: SyncSourceType, enabled: Bool) {
        var updated = sourceConfiguration
        updated.setSource(source, enabled: enabled)
        updateSourceConfiguration(updated)
    }

    /// Updates and persists the sync source configuration, re-routing active storage and scheduling timers.
    public func updateSourceConfiguration(_ newConfig: SyncSourceConfiguration) {
        isUpdatingConfigInternally = true
        sourceConfiguration = newConfig
        isSyncEnabled = newConfig.isSyncEnabled
        syncInterval = newConfig.syncInterval
        pushOnChangeEnabled = newConfig.pushOnChangeEnabled
        isUpdatingConfigInternally = false
        newConfig.save(to: userDefaults)
        syncDerivedConfigState()
    }

    /// Tests connectivity and write readiness for the currently selected sync source (or a specific source).
    public func testActiveSourceConnection() async -> SyncConnectionTestResult {
        await testConnection(for: sourceConfiguration.sourceType)
    }

    /// Tests connectivity and write readiness for a specific sync source, regardless of switch state.
    public func testConnection(for source: SyncSourceType) async -> SyncConnectionTestResult {
        refreshSessionSnapshotCache()
        let backend = resolveBackend(for: source)
        return await backend.testConnection()
    }

    private func syncDerivedConfigState() {
        isUpdatingConfigInternally = true
        isSyncEnabled = sourceConfiguration.isSyncEnabled
        syncInterval = sourceConfiguration.syncInterval
        pushOnChangeEnabled = sourceConfiguration.pushOnChangeEnabled
        isUpdatingConfigInternally = false
        refreshSessionSnapshotCache()
        dynamicBackend = buildDynamicBackend(for: sourceConfiguration)
        activeSourceDisplayName = computeActiveSourceDisplayName(for: sourceConfiguration)
        if !isSyncEnabled || !hasAnyEnabledSource || !pushOnChangeEnabled {
            cancelPendingDebouncedSync()
        }
        reconfigureAutoSyncTimer()
    }

    private func computeDisplayName(for source: SyncSourceType, in config: SyncSourceConfiguration) -> String {
        if hasExplicitStorageBackend && backendFactory == nil {
            return storageBackend.backendDisplayName
        }
        if source == .customSFTP, let sid = config.sftp.sessionId,
           let session = sessionStore.sessions.first(where: { $0.id == sid }) {
            return "SFTP · \(session.host)"
        }
        return config.displayName(for: source)
    }

    private func computeActiveSourceDisplayName(for config: SyncSourceConfiguration) -> String {
        guard config.isSyncEnabled else {
            return "云端同步已关闭"
        }
        let active = config.orderedEnabledSources
        if active.isEmpty {
            return "未启用同步源"
        }
        if hasExplicitStorageBackend && backendFactory == nil {
            return storageBackend.backendDisplayName
        }
        if active.count == 1 {
            return computeDisplayName(for: active[0], in: config)
        }
        let names = active.map(\.shortName).joined(separator: " + ")
        return "多源同步 (\(active.count)) · \(names)"
    }

    private func resolveBackend(for source: SyncSourceType) -> CloudStorageBackend {
        if hasExplicitStorageBackend && backendFactory == nil {
            return storageBackend
        }
        return buildDynamicBackend(for: sourceConfiguration.targeting(source))
    }

    private func buildDynamicBackend(for config: SyncSourceConfiguration) -> CloudStorageBackend {
        if let factory = backendFactory {
            return factory(config)
        }
        if hasExplicitStorageBackend {
            return storageBackend
        }
        switch config.sourceType {
        case .iCloud:
            return UbiquityCloudStorageBackend()
        case .githubRepo:
            return GitHubSyncBackend(config: config.github, credentialStore: credentialStore)
        case .webdav:
            return WebDAVSyncBackend(config: config.webdav, credentialStore: credentialStore)
        case .bitwarden:
            let totpLock = transientBitwardenTOTPLock
            return BitwardenSyncBackend(
                config: config.bitwarden,
                credentialStore: credentialStore,
                totpProvider: { totpLock.withLock { $0 } }
            )
        case .customSFTP:
            let cache = sessionSnapshotCache
            return SFTPSyncBackend(
                config: config.sftp,
                sessionResolver: { id in cache.withLock { $0[id] } },
                credentialStore: credentialStore
            )
        }
    }

    private func refreshSessionSnapshotCache() {
        let map = Dictionary(sessionStore.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        sessionSnapshotCache.withLock { $0 = map }
    }

    // MARK: - Change-Triggered Debounced Push

    /// Schedules a debounced sync push after local edits, coalescing rapid bursts into a single remote sync.
    public func scheduleDebouncedSync(reason: String = "local_change") {
        guard isSyncEnabled, hasAnyEnabledSource, pushOnChangeEnabled else {
            cancelPendingDebouncedSync()
            return
        }
        debouncedSyncTask?.cancel()
        let delay = debounceIntervalOverride ?? sourceConfiguration.debounceSeconds
        let nanos = UInt64(max(0.02, delay) * 1_000_000_000)
        debouncedSyncTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanos)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.debouncedSyncTask = nil
            guard self.isSyncEnabled, self.hasAnyEnabledSource, self.pushOnChangeEnabled else { return }
            ApexLog.sync.debug("Executing debounced sync push (reason: \(reason, privacy: .public))")
            _ = try? await self.syncNow()
        }
    }

    /// Cancels any currently pending debounced sync task.
    public func cancelPendingDebouncedSync() {
        debouncedSyncTask?.cancel()
        debouncedSyncTask = nil
    }

    private func withApplyingRemoteChanges(_ body: () -> Void) {
        isApplyingRemoteChanges = true
        applyingRemoteChangesLock.withLock { $0 = true }
        defer {
            applyingRemoteChangesLock.withLock { $0 = false }
            isApplyingRemoteChanges = false
        }
        body()
    }

    private func observeStoreChanges() {
        let applyingLock = applyingRemoteChangesLock
        let enqueueIfLocalChange: @Sendable (String) -> Void = { [weak self] reason in
            // Layer 1: Synchronously drop self-emitted objectWillChange events while applying
            // remote changes BEFORE deferring to a new @MainActor Task hop.
            guard !applyingLock.withLock({ $0 }) else { return }
            Task { @MainActor [weak self] in
                self?.handleObservedStoreChange(reason: reason)
            }
        }

        sessionStore.objectWillChange
            .sink { _ in enqueueIfLocalChange("session_store") }
            .store(in: &cancellables)

        tunnelManager.objectWillChange
            .sink { _ in enqueueIfLocalChange("tunnel_manager") }
            .store(in: &cancellables)

        bookmarkManager.objectWillChange
            .sink { _ in enqueueIfLocalChange("bookmark_manager") }
            .store(in: &cancellables)

        batchTemplateStore.objectWillChange
            .sink { _ in enqueueIfLocalChange("batch_templates") }
            .store(in: &cancellables)
    }

    private func handleObservedStoreChange(reason: String) {
        refreshSessionSnapshotCache()
        guard !isApplyingRemoteChanges,
              !applyingRemoteChangesLock.withLock({ $0 }),
              isSyncEnabled,
              hasAnyEnabledSource,
              isAutoSyncEnabled,
              pushOnChangeEnabled else {
            return
        }
        // Layer 2a: Skip debounced push if zero syncable entities actually changed
        // (e.g., runtime tunnelStatuses/logs or no-op store rewrites).
        let currentDigest = currentLocalSyncableDigest()
        if let lastDigest = lastCommittedLocalDigest, currentDigest == lastDigest {
            return
        }
        scheduleDebouncedSync(reason: reason)
    }
    
    public nonisolated static var resolvedAppVersion: String {
        Bundle.apexResolvedAppVersion
    }

    // MARK: - Zero-Bundle & Security Sanitization
    
    /// Sanitizes a single `Session` before cloud upload or baseline hashing so NO plaintext passwords,
    /// raw private keys, or sensitive environment/proxy secrets ever leave the device.
    public nonisolated static func sanitizeSessionForCloud(_ session: Session) -> Session {
        var s = session
        let trimmedFolder = s.folder?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        s.folder = trimmedFolder.isEmpty ? "常用会话" : trimmedFolder
        switch s.authMethod {
        case .password(let keychainRef):
            let safeRef = keychainRef.trimmingCharacters(in: .whitespacesAndNewlines)
            if KeychainStore.isManagedReference(safeRef) {
                s.authMethod = .password(keychainRef: safeRef)
            } else {
                s.authMethod = .password(keychainRef: "")
            }
        case .privateKey(let keychainRef, let passphraseRef):
            let safeKeyRef = keychainRef.contains("PRIVATE KEY") ? "redacted_key_ref" : keychainRef
            let safePassRef: String? = passphraseRef.flatMap { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return KeychainStore.isManagedReference(trimmed) ? trimmed : nil
            }
            s.authMethod = .privateKey(keychainRef: safeKeyRef, passphraseRef: safePassRef)
        case .certificate(let keychainRef, let certPath, let passphraseRef):
            let safeKeyRef = keychainRef.contains("PRIVATE KEY") ? "redacted_key_ref" : keychainRef
            let safeCertPath = certPath.contains("PRIVATE KEY") ? "redacted_cert_ref" : certPath
            let safePassRef: String? = passphraseRef.flatMap { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return KeychainStore.isManagedReference(trimmed) ? trimmed : nil
            }
            s.authMethod = .certificate(keychainRef: safeKeyRef, certificatePath: safeCertPath, passphraseRef: safePassRef)
        default:
            break
        }
        s.environmentVariables = SessionStartupHelper.sanitizeEnvironmentForCloud(s.environmentVariables)
        s.proxyCommand = SessionStartupHelper.sanitizeProxyCommand(s.proxyCommand)
        if let agentPath = s.identityAgentPath?.trimmingCharacters(in: .whitespacesAndNewlines), !agentPath.isEmpty {
            let lower = agentPath.lowercased()
            s.identityAgentPath = (lower == "none" || agentPath == "SSH_AUTH_SOCK")
                ? agentPath
                : SessionBundleExporter.portablePath(agentPath)
        } else {
            s.identityAgentPath = nil
        }
        if let customOpts = s.customSSHOptions {
            let validOpts = customOpts.compactMap { SSHArgumentBuilder.validateCustomSSHOption($0) }
            s.customSSHOptions = validOpts.isEmpty ? nil : validOpts
        }
        return s
    }

    /// Field-merges a winning remote `Session` onto a local `Session` while preserving local-only
    /// secrets (`proxyCommand` credentials, sensitive `environmentVariables`, and local Keychain refs)
    /// that were stripped or replaced with `<REDACTED>` during cloud sanitization.
    public nonisolated static func mergeSessionPreservingLocalSecrets(local: Session, remote: Session) -> Session {
        var merged = remote

        // 1. Preserve local unredacted ProxyCommand when remote carries a sanitized/redacted counterpart
        if let localProxy = local.proxyCommand, !localProxy.isEmpty {
            if let remoteProxy = remote.proxyCommand {
                let sanitizedLocal = SessionStartupHelper.sanitizeProxyCommand(localProxy)
                if remoteProxy.contains("<REDACTED>") || sanitizedLocal == remoteProxy {
                    merged.proxyCommand = localProxy
                }
            } else if localProxy.contains("PRIVATE KEY") {
                merged.proxyCommand = localProxy
            }
        }

        // 2. Preserve local sensitive environment variables stripped before cloud upload
        var mergedEnv = remote.environmentVariables
        for (key, value) in local.environmentVariables {
            if SessionStartupHelper.isSensitiveEnvKey(key) || value.contains("PRIVATE KEY") {
                if mergedEnv[key] == nil {
                    mergedEnv[key] = value
                }
            }
        }
        merged.environmentVariables = mergedEnv

        // 3. Preserve local auth references if remote contains empty/redacted placeholders
        switch (local.authMethod, remote.authMethod) {
        case (.password(let localRef), .password(let remoteRef)):
            if remoteRef.isEmpty && !localRef.isEmpty {
                merged.authMethod = .password(keychainRef: localRef)
            }
        case (.privateKey(let localKey, let localPass), .privateKey(let remoteKey, let remotePass)):
            let finalKey = (remoteKey.isEmpty || remoteKey == "redacted_key_ref") ? localKey : remoteKey
            let finalPass = remotePass ?? (finalKey == localKey ? localPass : nil)
            merged.authMethod = .privateKey(keychainRef: finalKey, passphraseRef: finalPass)
        case (.certificate(let localKey, let localCert, let localPass), .certificate(let remoteKey, let remoteCert, let remotePass)):
            let finalKey = (remoteKey.isEmpty || remoteKey == "redacted_key_ref") ? localKey : remoteKey
            let finalCert = (remoteCert.isEmpty || remoteCert == "redacted_cert_ref") ? localCert : remoteCert
            let finalPass = remotePass ?? (finalKey == localKey ? localPass : nil)
            merged.authMethod = .certificate(keychainRef: finalKey, certificatePath: finalCert, passphraseRef: finalPass)
        default:
            break
        }

        return merged
    }

    /// Sanitizes sync payload to strictly ensure NO plaintext passwords or raw private keys are exported to the cloud
    public nonisolated static func sanitizeForCloud(payload: iCloudSyncPayload) -> iCloudSyncPayload {
        var sanitized = payload
        sanitized.sessions = payload.sessions.map { sanitizeSessionForCloud($0) }
        sanitized.batchCommandTemplates = payload.batchCommandTemplates.filter { !$0.isBuiltIn }
        return sanitized
    }

    // MARK: - Explicit Tombstone Helpers

    /// Records a local deletion tombstone for an entity UUID (session, snippet, trigger, tunnel, or batch template).
    public func recordDeletion(id: UUID, at date: Date = Date()) {
        baselineState.deletedTombstones[id] = max(baselineState.deletedTombstones[id] ?? .distantPast, date)
        baselineState.knownSessionIDs.remove(id)
        baselineState.knownSnippetIDs.remove(id)
        baselineState.knownTriggerIDs.remove(id)
        baselineState.knownTunnelIDs.remove(id)
        baselineState.knownBatchTemplateIDs.remove(id)
        baselineState.knownFolderIDs.remove(id)
        saveBaselineState()
    }

    /// Records a local deletion tombstone for a custom SFTP bookmark path.
    public func recordBookmarkDeletion(path: String, at date: Date = Date()) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        baselineState.deletedBookmarkPaths[trimmed] = max(baselineState.deletedBookmarkPaths[trimmed] ?? .distantPast, date)
        baselineState.knownBookmarkPaths.remove(trimmed)
        saveBaselineState()
    }

    // MARK: - Primary Synchronization
    
    /// Executes a synchronization cycle with a temporary conflict resolution strategy without mutating persisted settings.
    @discardableResult
    public func syncNow(withTemporaryStrategy strategy: iCloudConflictStrategy) async throws -> iCloudSyncResult {
        try await performSync(strategy: strategy)
    }

    /// Executes a full synchronization cycle according to the configured conflict resolution strategy
    @discardableResult
    public func syncNow() async throws -> iCloudSyncResult {
        try await performSync(strategy: conflictStrategy)
    }

    /// Computes a read-only preview diff between local state and remote vault without mutating either side.
    public func previewDiff(for source: SyncSourceType? = nil) async throws -> iCloudSyncDiff {
        refreshSessionSnapshotCache()
        let targetSource = source ?? sourceConfiguration.sourceType
        let backend = resolveBackend(for: targetSource)
        let targetName = computeDisplayName(for: targetSource, in: sourceConfiguration)
        guard await backend.isCloudAvailableAsync() else {
            throw iCloudSyncError.cloudUnavailable("当前同步源 (\(targetName)) 不可用，请检查配置与网络连接")
        }

        let rawCloudData = try await backend.readPayloadDataAsync()
        let localSnapshot = buildLocalSnapshot()

        guard let data = rawCloudData else {
            return Self.computeDiff(local: localSnapshot.payload, remote: nil)
        }

        let remotePayload: iCloudSyncPayload
        do {
            remotePayload = try decoder.decode(iCloudSyncPayload.self, from: data)
        } catch {
            ApexLog.sync.error("Failed to decode remote sync vault during preview: \(ApexLog.sanitize(error.localizedDescription), privacy: .public)")
            throw iCloudSyncError.payloadCorrupted("云端数据解码失败：\(error.localizedDescription)")
        }
        return Self.computeDiff(local: localSnapshot.payload, remote: remotePayload)
    }

    private func performSync(strategy: iCloudConflictStrategy) async throws -> iCloudSyncResult {
        // Coalesce concurrent sync requests instead of dropping or rejecting them.
        if isSyncing {
            return try await withCheckedThrowingContinuation { continuation in
                if var pending = self.pendingSyncRequest {
                    pending.strategy = strategy
                    pending.continuations.append(continuation)
                    self.pendingSyncRequest = pending
                } else {
                    self.pendingSyncRequest = PendingSyncRequest(
                        strategy: strategy,
                        continuations: [continuation]
                    )
                }
            }
        }

        isSyncing = true
        // Cancel any earlier debounced push since this pass is capturing the latest local state
        cancelPendingDebouncedSync()

        let passResult: Result<iCloudSyncResult, Error>
        do {
            let result = try await executeSingleSyncPass(strategy: strategy)
            passResult = .success(result)
        } catch {
            passResult = .failure(error)
        }

        isSyncing = false
        drainPendingSyncRequestsIfNeeded()

        return try passResult.get()
    }

    private func drainPendingSyncRequestsIfNeeded() {
        guard !isSyncing, let next = pendingSyncRequest else { return }
        pendingSyncRequest = nil
        Task { @MainActor [weak self] in
            guard let self else {
                for cont in next.continuations {
                    cont.resume(throwing: iCloudSyncError.mergeFailed("同步管理器已释放"))
                }
                return
            }
            do {
                let result = try await self.performSync(strategy: next.strategy)
                for cont in next.continuations {
                    cont.resume(returning: result)
                }
            } catch {
                for cont in next.continuations {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private func executeSingleSyncPass(strategy: iCloudConflictStrategy) async throws -> iCloudSyncResult {
        refreshSessionSnapshotCache()
        let displayName = computeActiveSourceDisplayName(for: sourceConfiguration)
        activeSourceDisplayName = displayName

        guard isSyncEnabled else {
            throw iCloudSyncError.syncDisabled("云端同步总开关已关闭，请先开启同步总开关")
        }

        let targets = sourceConfiguration.orderedEnabledSources
        guard !targets.isEmpty else {
            throw iCloudSyncError.syncDisabled("尚未启用任何同步源，请至少开启一个同步源开关")
        }

        // Single explicit injected backend (used by deterministic single-backend tests)
        if hasExplicitStorageBackend && backendFactory == nil {
            let source = targets[0]
            let sourceName = storageBackend.backendDisplayName
            let result = try await executeSyncOnBackend(
                storageBackend,
                source: source,
                sourceName: sourceName,
                strategy: strategy,
                recordGlobalStatus: true
            )
            return result
        }

        // Single enabled source fast path
        if targets.count == 1 {
            let source = targets[0]
            let backend = resolveBackend(for: source)
            let sourceName = computeDisplayName(for: source, in: sourceConfiguration)
            return try await executeSyncOnBackend(
                backend,
                source: source,
                sourceName: sourceName,
                strategy: strategy,
                recordGlobalStatus: true
            )
        }

        // Multi-source simultaneous sync: attempt every enabled source independently so one
        // unreachable backend never blocks healthy backends.
        var succeededSources: [SyncSourceType] = []
        var failedDetails: [(source: SyncSourceType, name: String, error: Error)] = []
        var totalUploadedSessions = 0
        var totalDownloadedSessions = 0
        var totalUploadedSnippets = 0
        var totalDownloadedSnippets = 0
        var lastResult: iCloudSyncResult? = nil

        for source in targets {
            let backend = resolveBackend(for: source)
            let sourceName = computeDisplayName(for: source, in: sourceConfiguration)
            do {
                let res = try await executeSyncOnBackend(
                    backend,
                    source: source,
                    sourceName: sourceName,
                    strategy: strategy,
                    recordGlobalStatus: false
                )
                succeededSources.append(source)
                totalUploadedSessions += res.uploadedSessionsCount
                totalDownloadedSessions += res.downloadedSessionsCount
                totalUploadedSnippets += res.uploadedSnippetsCount
                totalDownloadedSnippets += res.downloadedSnippetsCount
                lastResult = res
            } catch {
                failedDetails.append((source: source, name: sourceName, error: error))
            }
        }

        if failedDetails.isEmpty, let final = lastResult {
            let names = succeededSources.map(\.shortName).joined(separator: " / ")
            let aggregated = iCloudSyncResult(
                timestamp: final.timestamp,
                uploadedSessionsCount: totalUploadedSessions,
                downloadedSessionsCount: totalDownloadedSessions,
                totalSessionsCount: final.totalSessionsCount,
                uploadedSnippetsCount: totalUploadedSnippets,
                downloadedSnippetsCount: totalDownloadedSnippets,
                totalSnippetsCount: final.totalSnippetsCount,
                message: "已完成 \(succeededSources.count) 个同步源同步（\(names)）"
            )
            recordSyncSuccess(aggregated, sourceName: displayName)
            return aggregated
        }

        let failedSummary = failedDetails
            .map { "\($0.name)：\($0.error.localizedDescription)" }
            .joined(separator: "；")
        let errMessage = succeededSources.isEmpty
            ? "所有已启用同步源均失败：\(failedSummary)"
            : "部分同步完成（成功 \(succeededSources.count)/\(targets.count)），失败项：\(failedSummary)"
        let aggregatedError = iCloudSyncError.writeFailed(errMessage)
        recordSyncFailure(aggregatedError, sourceName: displayName)
        throw aggregatedError
    }

    private func executeSyncOnBackend(
        _ backend: CloudStorageBackend,
        source: SyncSourceType,
        sourceName: String,
        strategy: iCloudConflictStrategy,
        recordGlobalStatus: Bool
    ) async throws -> iCloudSyncResult {
        guard await backend.isCloudAvailableAsync() else {
            let err = iCloudSyncError.cloudUnavailable("当前同步源 (\(sourceName)) 不可用，请检查配置或登录状态")
            ApexLog.sync.warning("Cloud sync skipped: storage backend unavailable (\(sourceName, privacy: .public))")
            perSourceStatus[source] = SyncSourceStatusSnapshot(
                source: source,
                isSuccess: false,
                summary: "未就绪",
                detail: err.localizedDescription
            )
            if recordGlobalStatus {
                recordSyncFailure(err, unavailableReason: err.localizedDescription, sourceName: sourceName)
            } else {
                appendActivityLog(SyncActivityLogEntry(
                    timestamp: Date(),
                    sourceName: sourceName,
                    isSuccess: false,
                    summary: "未就绪",
                    detail: err.localizedDescription
                ))
            }
            throw err
        }

        syncStatus = .syncing(step: "正在同步 \(sourceName)...")

        let rawCloudData: Data?
        do {
            rawCloudData = try await backend.readPayloadDataAsync()
        } catch let syncErr as iCloudSyncError {
            ApexLog.sync.error("Cloud read failed: \(ApexLog.sanitize(syncErr.localizedDescription), privacy: .public)")
            perSourceStatus[source] = SyncSourceStatusSnapshot(
                source: source,
                isSuccess: false,
                summary: "读取失败",
                detail: syncErr.localizedDescription
            )
            if recordGlobalStatus {
                if case .cloudDownloadingPlaceholder(let msg) = syncErr {
                    recordSyncFailure(syncErr, unavailableReason: msg, sourceName: sourceName)
                } else {
                    recordSyncFailure(syncErr, sourceName: sourceName)
                }
            } else {
                appendActivityLog(SyncActivityLogEntry(
                    timestamp: Date(),
                    sourceName: sourceName,
                    isSuccess: false,
                    summary: "读取失败",
                    detail: syncErr.localizedDescription
                ))
            }
            throw syncErr
        } catch let bwErr as BitwardenSyncError {
            ApexLog.sync.error("Bitwarden read/auth failed: \(ApexLog.sanitize(bwErr.localizedDescription), privacy: .public)")
            perSourceStatus[source] = SyncSourceStatusSnapshot(
                source: source,
                isSuccess: false,
                summary: "同步失败",
                detail: bwErr.localizedDescription
            )
            if recordGlobalStatus {
                recordSyncFailure(bwErr, sourceName: sourceName)
            } else {
                appendActivityLog(SyncActivityLogEntry(
                    timestamp: Date(),
                    sourceName: sourceName,
                    isSuccess: false,
                    summary: "同步失败",
                    detail: bwErr.localizedDescription
                ))
            }
            throw bwErr
        } catch {
            ApexLog.sync.error("Cloud read unexpected error: \(ApexLog.sanitize(error.localizedDescription), privacy: .public)")
            let syncErr = iCloudSyncError.payloadCorrupted(error.localizedDescription)
            perSourceStatus[source] = SyncSourceStatusSnapshot(
                source: source,
                isSuccess: false,
                summary: "读取失败",
                detail: syncErr.localizedDescription
            )
            if recordGlobalStatus {
                recordSyncFailure(syncErr, sourceName: sourceName)
            } else {
                appendActivityLog(SyncActivityLogEntry(
                    timestamp: Date(),
                    sourceName: sourceName,
                    isSuccess: false,
                    summary: "读取失败",
                    detail: syncErr.localizedDescription
                ))
            }
            throw syncErr
        }

        let result: iCloudSyncResult

        if strategy == .overwriteCloud {
            do {
                result = try await performForceUpload(backend: backend)
            } catch {
                ApexLog.sync.error("Cloud force upload failed: \(ApexLog.sanitize(error.localizedDescription), privacy: .public)")
                perSourceStatus[source] = SyncSourceStatusSnapshot(
                    source: source,
                    isSuccess: false,
                    summary: "上传失败",
                    detail: error.localizedDescription
                )
                if recordGlobalStatus {
                    recordSyncFailure(error, sourceName: sourceName)
                } else {
                    appendActivityLog(SyncActivityLogEntry(
                        timestamp: Date(),
                        sourceName: sourceName,
                        isSuccess: false,
                        summary: "上传失败",
                        detail: error.localizedDescription
                    ))
                }
                throw error
            }
        } else if let data = rawCloudData {
            let remotePayload: iCloudSyncPayload
            do {
                remotePayload = try decoder.decode(iCloudSyncPayload.self, from: data)
            } catch {
                ApexLog.sync.error("Failed to decode remote sync payload: \(ApexLog.sanitize(error.localizedDescription), privacy: .public)")
                _ = await backend.backupCorruptedPayload(data)
                let err = iCloudSyncError.payloadCorrupted("云端数据解码失败（已自动创建 .corrupted 备份）：\(error.localizedDescription)")
                perSourceStatus[source] = SyncSourceStatusSnapshot(
                    source: source,
                    isSuccess: false,
                    summary: "数据损坏",
                    detail: err.localizedDescription
                )
                if recordGlobalStatus {
                    recordSyncFailure(err, sourceName: sourceName)
                } else {
                    appendActivityLog(SyncActivityLogEntry(
                        timestamp: Date(),
                        sourceName: sourceName,
                        isSuccess: false,
                        summary: "数据损坏",
                        detail: err.localizedDescription
                    ))
                }
                throw err
            }

            do {
                switch strategy {
                case .smartMerge:
                    result = try await performSmartMerge(with: remotePayload, backend: backend)
                case .overwriteCloud:
                    result = try await performForceUpload(backend: backend)
                case .overwriteLocal:
                    result = try await performForceDownload(from: remotePayload)
                }
            } catch {
                ApexLog.sync.error("Cloud sync strategy failed: \(ApexLog.sanitize(error.localizedDescription), privacy: .public)")
                perSourceStatus[source] = SyncSourceStatusSnapshot(
                    source: source,
                    isSuccess: false,
                    summary: "同步失败",
                    detail: error.localizedDescription
                )
                if recordGlobalStatus {
                    recordSyncFailure(error, sourceName: sourceName)
                } else {
                    appendActivityLog(SyncActivityLogEntry(
                        timestamp: Date(),
                        sourceName: sourceName,
                        isSuccess: false,
                        summary: "同步失败",
                        detail: error.localizedDescription
                    ))
                }
                throw error
            }
        } else {
            do {
                result = try await performForceUpload(backend: backend)
            } catch {
                ApexLog.sync.error("Cloud initial upload failed: \(ApexLog.sanitize(error.localizedDescription), privacy: .public)")
                perSourceStatus[source] = SyncSourceStatusSnapshot(
                    source: source,
                    isSuccess: false,
                    summary: "上传失败",
                    detail: error.localizedDescription
                )
                if recordGlobalStatus {
                    recordSyncFailure(error, sourceName: sourceName)
                } else {
                    appendActivityLog(SyncActivityLogEntry(
                        timestamp: Date(),
                        sourceName: sourceName,
                        isSuccess: false,
                        summary: "上传失败",
                        detail: error.localizedDescription
                    ))
                }
                throw error
            }
        }

        var finalResult = result
        if let bitwardenBackend = backend as? BitwardenSyncBackend,
           sourceConfiguration.bitwarden.syncCredentials {
            let credOutcome = try await syncBitwardenEncryptedCredentials(
                using: bitwardenBackend,
                strategy: strategy
            )
            if let fragment = credOutcome.summaryFragment {
                finalResult = iCloudSyncResult(
                    timestamp: result.timestamp,
                    uploadedSessionsCount: result.uploadedSessionsCount,
                    downloadedSessionsCount: result.downloadedSessionsCount,
                    totalSessionsCount: result.totalSessionsCount,
                    uploadedSnippetsCount: result.uploadedSnippetsCount,
                    downloadedSnippetsCount: result.downloadedSnippetsCount,
                    totalSnippetsCount: result.totalSnippetsCount,
                    message: "\(result.message) · \(fragment)"
                )
            }
        }

        perSourceStatus[source] = SyncSourceStatusSnapshot(
            source: source,
            isSuccess: true,
            timestamp: finalResult.timestamp,
            summary: "已同步 · \(finalResult.totalSessionsCount) 主机 / \(finalResult.totalSnippetsCount) 片段",
            detail: finalResult.message
        )
        if recordGlobalStatus {
            recordSyncSuccess(finalResult, sourceName: sourceName)
        } else {
            appendActivityLog(SyncActivityLogEntry(
                timestamp: finalResult.timestamp,
                sourceName: sourceName,
                isSuccess: true,
                summary: "\(sourceName) 已同步",
                detail: finalResult.message
            ))
        }
        return finalResult
    }

    private func recordSyncSuccess(_ result: iCloudSyncResult, sourceName: String) {
        lastSyncDate = result.timestamp
        lastSyncResult = result
        consecutiveFailureCount = 0
        hasConflict = false
        let summary = "已同步 · \(result.totalSessionsCount) 主机 / \(result.totalSnippetsCount) 片段"
        lastSyncSummary = summary
        lastSyncSuccessBanner = "已同步"
        showSuccessPulse = true
        syncStatus = .success(timestamp: result.timestamp, count: result.totalSessionsCount)

        appendActivityLog(SyncActivityLogEntry(
            timestamp: result.timestamp,
            sourceName: sourceName,
            isSuccess: true,
            summary: summary,
            detail: result.message
        ))

        successPulseTask?.cancel()
        let pulseNanos = UInt64(successPulseDuration * 1_000_000_000)
        successPulseTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: pulseNanos)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.showSuccessPulse = false
            self.lastSyncSuccessBanner = nil
        }

        NotificationCenter.default.post(name: NSNotification.Name("iCloudSyncDidComplete"), object: result)
    }

    private func recordSyncFailure(_ error: Error, unavailableReason: String? = nil, sourceName: String) {
        consecutiveFailureCount += 1
        successPulseTask?.cancel()
        showSuccessPulse = false
        lastSyncSuccessBanner = nil
        if let syncErr = error as? iCloudSyncError, case .mergeFailed = syncErr {
            hasConflict = true
        }
        if let unavailableReason {
            syncStatus = .unavailable(reason: unavailableReason)
        } else {
            syncStatus = .error(error.localizedDescription)
        }
        appendActivityLog(SyncActivityLogEntry(
            timestamp: Date(),
            sourceName: sourceName,
            isSuccess: false,
            summary: hasConflict ? "同步冲突" : "同步失败",
            detail: error.localizedDescription
        ))
        NotificationCenter.default.post(name: NSNotification.Name("iCloudSyncDidFail"), object: error)
    }

    private func appendActivityLog(_ entry: SyncActivityLogEntry) {
        recentActivityLog.insert(entry, at: 0)
        if recentActivityLog.count > 20 {
            recentActivityLog.removeLast(recentActivityLog.count - 20)
        }
    }
    
    // MARK: - Conflict Operations
    
    private func performForceUpload(backend: CloudStorageBackend) async throws -> iCloudSyncResult {
        syncStatus = .syncing(step: "正在上传本地数据覆盖云端...")
        let snapshot = buildLocalSnapshot()
        let localPayload = snapshot.payload
        let sanitized = Self.sanitizeForCloud(payload: localPayload)
        
        let data = try encoder.encode(sanitized)
        try await backend.writePayloadDataAsync(data)

        // Commit baseline ONLY after cloud write succeeds
        commitSyncedBaseline(
            payload: localPayload,
            itemUpdatedAt: localPayload.itemUpdatedAt ?? [:],
            tombstones: localPayload.deletedTombstones ?? [:],
            bookmarkTombstones: localPayload.deletedBookmarkPaths ?? [:]
        )
        
        return iCloudSyncResult(
            timestamp: Date(),
            uploadedSessionsCount: localPayload.sessions.count,
            downloadedSessionsCount: 0,
            totalSessionsCount: localPayload.sessions.count,
            uploadedSnippetsCount: localPayload.snippets.count,
            downloadedSnippetsCount: 0,
            totalSnippetsCount: localPayload.snippets.count,
            message: "已成功将本地数据覆盖上传至云端"
        )
    }
    
    private func performForceDownload(from remotePayload: iCloudSyncPayload) async throws -> iCloudSyncResult {
        syncStatus = .syncing(step: "正在从云端下载并恢复本地...")
        
        // Replace local stores without triggering change-push feedback loop
        let sanitizedRemoteSessions: [Session] = remotePayload.sessions.map { remoteSession in
            var copy = remoteSession
            if let opts = copy.customSSHOptions {
                let safe = opts.compactMap { SSHArgumentBuilder.validateCustomSSHOption($0) }
                copy.customSSHOptions = safe.isEmpty ? nil : safe
            }
            return copy
        }
        let targetFolders = remotePayload.folders ?? []
        let targetCustomBookmarks = remotePayload.bookmarks.filter { !$0.isPreset }
        let currentCustomBookmarks = bookmarkManager.customBookmarks.filter { !$0.isPreset }
        withApplyingRemoteChanges {
            if sessionStore.sessions != sanitizedRemoteSessions {
                sessionStore.replaceAllSessions(sanitizedRemoteSessions)
            }
            if sessionStore.snippets != remotePayload.snippets {
                sessionStore.replaceAllSnippets(remotePayload.snippets)
            }
            if sessionStore.triggers != remotePayload.triggers {
                sessionStore.replaceAllTriggers(remotePayload.triggers)
            }
            if currentCustomBookmarks != targetCustomBookmarks {
                bookmarkManager.replaceCustomBookmarks(remotePayload.bookmarks)
            }
            if tunnelManager.tunnels != remotePayload.tunnels {
                tunnelManager.replaceAllTunnels(remotePayload.tunnels)
            }
            if batchTemplateStore.customTemplates != remotePayload.batchCommandTemplates {
                batchTemplateStore.replaceCustomTemplates(remotePayload.batchCommandTemplates)
            }
            if sessionStore.folderRecords != targetFolders {
                sessionStore.replaceAllFolderRecords(targetFolders)
            }
        }

        commitSyncedBaseline(
            payload: remotePayload,
            itemUpdatedAt: remotePayload.itemUpdatedAt ?? [:],
            tombstones: remotePayload.deletedTombstones ?? [:],
            bookmarkTombstones: remotePayload.deletedBookmarkPaths ?? [:]
        )
        
        return iCloudSyncResult(
            timestamp: Date(),
            uploadedSessionsCount: 0,
            downloadedSessionsCount: remotePayload.sessions.count,
            totalSessionsCount: remotePayload.sessions.count,
            uploadedSnippetsCount: 0,
            downloadedSnippetsCount: remotePayload.snippets.count,
            totalSnippetsCount: remotePayload.snippets.count,
            message: "已成功从云端下载并覆盖本地数据"
        )
    }
    
    private func performSmartMerge(with remotePayload: iCloudSyncPayload, backend: CloudStorageBackend) async throws -> iCloudSyncResult {
        syncStatus = .syncing(step: "正在双向合并多端会话与配置...")
        let snapshot = buildLocalSnapshot()
        let outcome = Self.mergePayloads(
            local: snapshot.payload,
            remote: remotePayload,
            deviceId: deviceId,
            deviceName: deviceName,
            appVersion: Self.resolvedAppVersion
        )

        // Capture pre-write local IDs and snapshots so any local item created, modified, or deleted
        // while the remote write is in flight is NEVER overwritten or lost when applying the merge result.
        let preWriteSessionIDs = Set(sessionStore.sessions.map(\.id))
        let preWriteSessionHashes = Dictionary(sessionStore.sessions.map { ($0.id, sessionDigest($0)) }, uniquingKeysWith: { f, _ in f })
        let preWriteSnippetsByID = Dictionary(sessionStore.snippets.map { ($0.id, $0) }, uniquingKeysWith: { f, _ in f })
        let preWriteTriggersByID = Dictionary(sessionStore.triggers.map { ($0.id, $0) }, uniquingKeysWith: { f, _ in f })
        let preWriteTunnelsByID = Dictionary(tunnelManager.tunnels.map { ($0.id, $0) }, uniquingKeysWith: { f, _ in f })
        let preWriteTemplatesByID = Dictionary(batchTemplateStore.customTemplates.map { ($0.id, $0) }, uniquingKeysWith: { f, _ in f })
        let preWriteFoldersByID = Dictionary(sessionStore.folderRecords.map { ($0.id, $0) }, uniquingKeysWith: { f, _ in f })
        let preWriteBookmarksByPath = Dictionary(
            bookmarkManager.customBookmarks.filter { !$0.isPreset }.map { ($0.path, $0) },
            uniquingKeysWith: { f, _ in f }
        )

        // Layer 2b: Only write sanitized payload to cloud when merged syncable content differs from remote.
        // Mutate local stores & baseline ONLY after cloud write succeeds (or is skipped as identical).
        let sanitized = Self.sanitizeForCloud(payload: outcome.mergedPayload)
        let needsRemoteWrite = syncableRemotePayloadDigest(sanitized) != syncableRemotePayloadDigest(remotePayload)
        if needsRemoteWrite {
            let data = try encoder.encode(sanitized)
            try await backend.writePayloadDataAsync(data)
        }

        // Reconcile any mid-flight local additions/edits/deletions that occurred while awaiting remote write
        var finalSessions = outcome.mergedPayload.sessions
        var hadMidFlightChanges = false
        let currentSessionIDs = Set(sessionStore.sessions.map(\.id))
        for deletedID in preWriteSessionIDs where !currentSessionIDs.contains(deletedID) {
            if finalSessions.contains(where: { $0.id == deletedID }) {
                finalSessions.removeAll { $0.id == deletedID }
                hadMidFlightChanges = true
            }
        }
        for current in sessionStore.sessions {
            if !preWriteSessionIDs.contains(current.id) {
                if !finalSessions.contains(where: { $0.id == current.id }) {
                    finalSessions.append(current)
                }
                hadMidFlightChanges = true
            } else if preWriteSessionHashes[current.id] != sessionDigest(current) {
                if let idx = finalSessions.firstIndex(where: { $0.id == current.id }) {
                    finalSessions[idx] = current
                } else {
                    finalSessions.append(current)
                }
                hadMidFlightChanges = true
            }
        }
        finalSessions = SessionStore.sanitizeJumpServerReferences(in: finalSessions)
        finalSessions.sort { $0.name < $1.name }

        var finalSnippets = outcome.mergedPayload.snippets
        let currentSnippetsByID = Dictionary(sessionStore.snippets.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        for (id, _) in preWriteSnippetsByID where currentSnippetsByID[id] == nil {
            if finalSnippets.contains(where: { $0.id == id }) {
                finalSnippets.removeAll { $0.id == id }
                hadMidFlightChanges = true
            }
        }
        for current in sessionStore.snippets {
            if let before = preWriteSnippetsByID[current.id] {
                if before != current {
                    if let idx = finalSnippets.firstIndex(where: { $0.id == current.id }) {
                        finalSnippets[idx] = current
                    } else {
                        finalSnippets.append(current)
                    }
                    hadMidFlightChanges = true
                }
            } else if !finalSnippets.contains(where: { $0.id == current.id }) {
                finalSnippets.append(current)
                hadMidFlightChanges = true
            }
        }

        var finalTriggers = outcome.mergedPayload.triggers
        let currentTriggersByID = Dictionary(sessionStore.triggers.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        for (id, _) in preWriteTriggersByID where currentTriggersByID[id] == nil {
            if finalTriggers.contains(where: { $0.id == id }) {
                finalTriggers.removeAll { $0.id == id }
                hadMidFlightChanges = true
            }
        }
        for current in sessionStore.triggers {
            if let before = preWriteTriggersByID[current.id] {
                if before != current {
                    if let idx = finalTriggers.firstIndex(where: { $0.id == current.id }) {
                        finalTriggers[idx] = current
                    } else {
                        finalTriggers.append(current)
                    }
                    hadMidFlightChanges = true
                }
            } else if !finalTriggers.contains(where: { $0.id == current.id }) {
                finalTriggers.append(current)
                hadMidFlightChanges = true
            }
        }

        var finalTunnels = outcome.mergedPayload.tunnels
        let currentTunnelsByID = Dictionary(tunnelManager.tunnels.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        for (id, _) in preWriteTunnelsByID where currentTunnelsByID[id] == nil {
            if finalTunnels.contains(where: { $0.id == id }) {
                finalTunnels.removeAll { $0.id == id }
                hadMidFlightChanges = true
            }
        }
        for current in tunnelManager.tunnels {
            if let before = preWriteTunnelsByID[current.id] {
                if before != current {
                    if let idx = finalTunnels.firstIndex(where: { $0.id == current.id }) {
                        finalTunnels[idx] = current
                    } else {
                        finalTunnels.append(current)
                    }
                    hadMidFlightChanges = true
                }
            } else if !finalTunnels.contains(where: { $0.id == current.id }) {
                finalTunnels.append(current)
                hadMidFlightChanges = true
            }
        }

        var finalTemplates = outcome.mergedPayload.batchCommandTemplates
        let currentTemplatesByID = Dictionary(batchTemplateStore.customTemplates.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        for (id, _) in preWriteTemplatesByID where currentTemplatesByID[id] == nil {
            if finalTemplates.contains(where: { $0.id == id }) {
                finalTemplates.removeAll { $0.id == id }
                hadMidFlightChanges = true
            }
        }
        for current in batchTemplateStore.customTemplates {
            if let before = preWriteTemplatesByID[current.id] {
                if before != current {
                    if let idx = finalTemplates.firstIndex(where: { $0.id == current.id }) {
                        finalTemplates[idx] = current
                    } else {
                        finalTemplates.append(current)
                    }
                    hadMidFlightChanges = true
                }
            } else if !finalTemplates.contains(where: { $0.id == current.id }) {
                finalTemplates.append(current)
                hadMidFlightChanges = true
            }
        }

        var finalFolders = outcome.mergedPayload.folders ?? []
        let currentFoldersByID = Dictionary(sessionStore.folderRecords.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        for (id, _) in preWriteFoldersByID where currentFoldersByID[id] == nil {
            if finalFolders.contains(where: { $0.id == id }) {
                finalFolders.removeAll { $0.id == id }
                hadMidFlightChanges = true
            }
        }
        for current in sessionStore.folderRecords {
            if let before = preWriteFoldersByID[current.id] {
                if before != current {
                    if let idx = finalFolders.firstIndex(where: { $0.id == current.id }) {
                        finalFolders[idx] = current
                    } else {
                        finalFolders.append(current)
                    }
                    hadMidFlightChanges = true
                }
            } else if !finalFolders.contains(where: { $0.id == current.id }) {
                finalFolders.append(current)
                hadMidFlightChanges = true
            }
        }

        var finalBookmarks = outcome.mergedPayload.bookmarks
        let currentBookmarksList = bookmarkManager.customBookmarks.filter { !$0.isPreset }
        let currentBookmarksByPath = Dictionary(currentBookmarksList.map { ($0.path, $0) }, uniquingKeysWith: { _, latest in latest })
        for (path, _) in preWriteBookmarksByPath where currentBookmarksByPath[path] == nil {
            if finalBookmarks.contains(where: { $0.path == path }) {
                finalBookmarks.removeAll { $0.path == path }
                hadMidFlightChanges = true
            }
        }
        for current in currentBookmarksList {
            if let before = preWriteBookmarksByPath[current.path] {
                if before != current {
                    if let idx = finalBookmarks.firstIndex(where: { $0.path == current.path }) {
                        finalBookmarks[idx] = current
                    } else {
                        finalBookmarks.append(current)
                    }
                    hadMidFlightChanges = true
                }
            } else if !finalBookmarks.contains(where: { $0.path == current.path }) {
                finalBookmarks.append(current)
                hadMidFlightChanges = true
            }
        }

        // Apply merged results to local stores only when changed, without triggering change-push feedback loop
        let currentCustomBookmarks = bookmarkManager.customBookmarks.filter { !$0.isPreset }
        withApplyingRemoteChanges {
            if sessionStore.sessions != finalSessions {
                sessionStore.replaceAllSessions(finalSessions)
            }
            if sessionStore.snippets != finalSnippets {
                sessionStore.replaceAllSnippets(finalSnippets)
            }
            if sessionStore.triggers != finalTriggers {
                sessionStore.replaceAllTriggers(finalTriggers)
            }
            if currentCustomBookmarks != finalBookmarks {
                bookmarkManager.replaceCustomBookmarks(finalBookmarks)
            }
            if tunnelManager.tunnels != finalTunnels {
                tunnelManager.replaceAllTunnels(finalTunnels)
            }
            if batchTemplateStore.customTemplates != finalTemplates {
                batchTemplateStore.replaceCustomTemplates(finalTemplates)
            }
            if sessionStore.folderRecords != finalFolders {
                sessionStore.replaceAllFolderRecords(finalFolders)
            }
        }

        // Commit baseline for the payload that actually landed on the remote
        commitSyncedBaseline(
            payload: outcome.mergedPayload,
            itemUpdatedAt: outcome.mergedPayload.itemUpdatedAt ?? [:],
            tombstones: outcome.mergedPayload.deletedTombstones ?? [:],
            bookmarkTombstones: outcome.mergedPayload.deletedBookmarkPaths ?? [:]
        )

        if hadMidFlightChanges {
            // Queue a follow-up sync so mid-flight local additions/edits are promptly uploaded too
            if pendingSyncRequest == nil {
                Task { @MainActor [weak self] in
                    _ = try? await self?.syncNow()
                }
            }
        }
        
        return iCloudSyncResult(
            timestamp: Date(),
            uploadedSessionsCount: outcome.uploadedSessionsCount,
            downloadedSessionsCount: outcome.downloadedSessionsCount,
            totalSessionsCount: finalSessions.count,
            uploadedSnippetsCount: outcome.uploadedSnippetsCount,
            downloadedSnippetsCount: outcome.downloadedSnippetsCount,
            totalSnippetsCount: finalSnippets.count,
            message: "双向智能合并完成 (本地新增/更新 \(outcome.downloadedSessionsCount) 项，移除 \(outcome.deletedSessionsCount) 项，同步云端 \(finalSessions.count) 项)"
        )
    }

    /// Synchronizes SSH session passwords/passphrases and SSH Key Vault private keys strictly to/from
    /// the user's end-to-end encrypted Bitwarden / Vaultwarden vault when `bitwarden.syncCredentials == true`.
    /// Never writes plaintext secrets into `iCloudSyncPayload` or any other sync backend.
    private func syncBitwardenEncryptedCredentials(
        using backend: BitwardenSyncBackend,
        strategy: iCloudConflictStrategy
    ) async throws -> BitwardenCredentialSyncOutcome {
        // 1. Collect local SSH session secrets via managed Keychain references on `Session.authMethod`.
        var sessionInputs: [BitwardenSessionCredentialInput] = []
        for session in sessionStore.sessions where !session.isLocal {
            var resolvedPassword: String?
            var resolvedPassphrase: String?

            switch session.authMethod {
            case .password(let pwRef) where !pwRef.isEmpty:
                if KeychainStore.isManagedReference(pwRef) {
                    resolvedPassword = try? sshSecretStore.readSecret(forKey: pwRef)
                } else {
                    resolvedPassword = pwRef
                }
            case .privateKey(_, let passRef), .certificate(_, _, let passRef):
                if let passRef, !passRef.isEmpty {
                    if KeychainStore.isManagedReference(passRef) {
                        resolvedPassphrase = try? sshSecretStore.readSecret(forKey: passRef)
                    } else {
                        resolvedPassphrase = passRef
                    }
                }
            default:
                break
            }

            sessionInputs.append(BitwardenSessionCredentialInput(
                sessionId: session.id,
                sessionName: session.name,
                host: session.host,
                port: session.port,
                username: session.username,
                password: resolvedPassword,
                keyPassphrase: resolvedPassphrase,
                updatedAt: baselineState.itemUpdatedAt[session.id] ?? session.lastConnectedAt
            ))
        }

        // 2. Collect local SSH Key Vault private keys & passphrases.
        var vaultKeyRecords: [BitwardenSSHKeyCredentialRecord] = []
        if let keyVault = sshKeyVaultManager {
            for key in keyVault.keys {
                guard let privateKeyMaterial = try? sshSecretStore.readSecret(forKey: key.keychainPrivateKeyRef),
                      !privateKeyMaterial.isEmpty else {
                    continue
                }
                let passphrase = key.keychainPassphraseRef.flatMap { try? sshSecretStore.readSecret(forKey: $0) }
                vaultKeyRecords.append(BitwardenSSHKeyCredentialRecord(
                    id: key.id,
                    name: key.name,
                    keyTypeRawValue: key.algorithm.rawValue,
                    publicKeyContent: key.publicKeyOpenSSH,
                    fingerprintSHA256: key.fingerprintSHA256,
                    privateKeyMaterial: privateKeyMaterial,
                    passphrase: passphrase,
                    createdAt: key.createdAt
                ))
            }
        }

        // 3. Exchange encrypted credentials with Bitwarden / Vaultwarden.
        let outcome = try await backend.syncEncryptedCredentials(
            localSessions: sessionInputs,
            localVaultKeys: vaultKeyRecords,
            strategy: strategy
        )

        // 4. Restore downloaded SSH session passwords/passphrases into local Keychain & SessionStore.
        if !outcome.restoredSessionCredentials.isEmpty {
            var updatedSessions = sessionStore.sessions
            var didMutateSessions = false
            for restored in outcome.restoredSessionCredentials {
                guard let idx = updatedSessions.firstIndex(where: { $0.id == restored.sessionId }) else {
                    continue
                }
                var session = updatedSessions[idx]
                if let password = restored.password, !password.isEmpty {
                    let existingRef: String? = {
                        if case .password(let ref) = session.authMethod, KeychainStore.isManagedReference(ref) {
                            return ref
                        }
                        return nil
                    }()
                    let ref = existingRef ?? "ssh_\(session.id.uuidString)"
                    try sshSecretStore.saveSecret(password, forKey: ref)
                    if session.authMethod != .password(keychainRef: ref) {
                        session.authMethod = .password(keychainRef: ref)
                        didMutateSessions = true
                    }
                }
                if let passphrase = restored.keyPassphrase, !passphrase.isEmpty {
                    switch session.authMethod {
                    case .privateKey(let kRef, let existingPass):
                        let ref = (existingPass.flatMap { KeychainStore.isManagedReference($0) ? $0 : nil })
                            ?? "passphrase_\(session.id.uuidString)"
                        try sshSecretStore.saveSecret(passphrase, forKey: ref)
                        if existingPass != ref {
                            session.authMethod = .privateKey(keychainRef: kRef, passphraseRef: ref)
                            didMutateSessions = true
                        }
                    case .certificate(let kRef, let certPath, let existingPass):
                        let ref = (existingPass.flatMap { KeychainStore.isManagedReference($0) ? $0 : nil })
                            ?? "passphrase_\(session.id.uuidString)"
                        try sshSecretStore.saveSecret(passphrase, forKey: ref)
                        if existingPass != ref {
                            session.authMethod = .certificate(keychainRef: kRef, certificatePath: certPath, passphraseRef: ref)
                            didMutateSessions = true
                        }
                    default:
                        break
                    }
                }
                updatedSessions[idx] = session
            }
            if didMutateSessions {
                withApplyingRemoteChanges {
                    sessionStore.replaceAllSessions(updatedSessions)
                }
            }
        }

        // 5. Restore downloaded SSH Key Vault private keys into local Keychain & SSHKeyVaultManager.
        if let keyVault = sshKeyVaultManager, !outcome.restoredVaultKeys.isEmpty {
            for restoredKey in outcome.restoredVaultKeys {
                let privRef = "vault.priv.\(restoredKey.id.uuidString)"
                try sshSecretStore.saveSecret(restoredKey.privateKeyMaterial, forKey: privRef)
                var passRef: String? = nil
                var hasPass = false
                if let passphrase = restoredKey.passphrase, !passphrase.isEmpty {
                    let candidate = "vault.pass.\(restoredKey.id.uuidString)"
                    try sshSecretStore.saveSecret(passphrase, forKey: candidate)
                    passRef = candidate
                    hasPass = true
                }
                let algorithm = SSHKeyAlgorithm(rawValue: restoredKey.keyTypeRawValue)
                    ?? SSHKeyIdentity.detectAlgorithm(from: restoredKey.publicKeyContent)
                let fingerprint = restoredKey.fingerprintSHA256.isEmpty
                    ? SSHKeyIdentity.computeFingerprint(from: restoredKey.publicKeyContent)
                    : restoredKey.fingerprintSHA256
                let identity = SSHKeyIdentity(
                    id: restoredKey.id,
                    name: restoredKey.name,
                    algorithm: algorithm,
                    fingerprintSHA256: fingerprint,
                    publicKeyOpenSSH: restoredKey.publicKeyContent,
                    keychainPrivateKeyRef: privRef,
                    hasPassphrase: hasPass,
                    keychainPassphraseRef: passRef,
                    createdAt: restoredKey.createdAt
                )
                if keyVault.keys.contains(where: { $0.id == identity.id }) {
                    try? keyVault.updateKey(identity)
                } else {
                    try? keyVault.addKey(identity)
                }
            }
        }

        return outcome
    }

    // MARK: - Pure v2 Merge & Diff Engine

    private struct MergeOutcome {
        let mergedPayload: iCloudSyncPayload
        let uploadedSessionsCount: Int
        let downloadedSessionsCount: Int
        let deletedSessionsCount: Int
        let uploadedSnippetsCount: Int
        let downloadedSnippetsCount: Int
    }

    private nonisolated static func effectiveSessionTimestamp(_ session: Session, payload: iCloudSyncPayload) -> Date? {
        let explicit = session.updatedAt
        let meta = payload.itemUpdatedAt?[session.id]
        switch (explicit, meta) {
        case (.some(let a), .some(let b)): return max(a, b)
        case (.some(let a), .none): return a
        case (.none, .some(let b)): return b
        case (.none, .none): return nil
        }
    }

    private nonisolated static func fallbackSessionComparisonDate(_ session: Session) -> Date {
        session.updatedAt ?? session.lastConnectedAt ?? session.createdAt
    }

    private nonisolated static func pruneOldTombstones(_ tombstones: [UUID: Date], now: Date = Date()) -> [UUID: Date] {
        let cutoff = now.addingTimeInterval(-90 * 24 * 3600)
        return tombstones.filter { $0.value >= cutoff }
    }

    private nonisolated static func mergeUUIDEntities<T: Identifiable & Equatable>(
        localItems: [T],
        remoteItems: [T],
        localTimestamp: (T) -> Date?,
        remoteTimestamp: (T) -> Date?,
        localTombstones: [UUID: Date],
        remoteTombstones: [UUID: Date],
        areEquivalent: ((T, T) -> Bool)? = nil,
        mergeRemoteWinner: ((T, T) -> T)? = nil,
        sort: (T, T) -> Bool
    ) -> (
        merged: [T],
        itemTimestamps: [UUID: Date],
        survivingTombstones: [UUID: Date],
        addedFromRemote: Int,
        updatedFromRemote: Int,
        deletedLocally: Int,
        deletedRemotely: Int
    ) where T.ID == UUID {
        let localMap = Dictionary(localItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let remoteMap = Dictionary(remoteItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var allIDs = Set(localMap.keys).union(remoteMap.keys)
        allIDs.formUnion(localTombstones.keys)
        allIDs.formUnion(remoteTombstones.keys)

        var merged: [T] = []
        var itemTimestamps: [UUID: Date] = [:]
        var survivingTombstones: [UUID: Date] = [:]
        var addedFromRemote = 0
        var updatedFromRemote = 0
        var deletedLocally = 0
        var deletedRemotely = 0

        for id in allIDs {
            let localItem = localMap[id]
            let remoteItem = remoteMap[id]
            let localTomb = localTombstones[id]
            let remoteTomb = remoteTombstones[id]
            let latestTomb = [localTomb, remoteTomb].compactMap { $0 }.max()

            switch (localItem, remoteItem) {
            case (.some(let lItem), .some(let rItem)):
                let lTime = localTimestamp(lItem)
                let rTime = remoteTimestamp(rItem)
                let newestItemTime = [lTime, rTime].compactMap { $0 }.max()

                if let tomb = latestTomb, (newestItemTime == nil || tomb >= newestItemTime!) {
                    survivingTombstones[id] = tomb
                    deletedLocally += 1
                    continue
                }

                let equivalent = areEquivalent?(lItem, rItem) ?? (lItem == rItem)
                if equivalent {
                    merged.append(lItem)
                    if let t = newestItemTime { itemTimestamps[id] = t }
                } else if let rt = rTime, (lTime == nil || rt > lTime!) {
                    let resolved = mergeRemoteWinner?(lItem, rItem) ?? rItem
                    merged.append(resolved)
                    itemTimestamps[id] = rt
                    updatedFromRemote += 1
                } else {
                    merged.append(lItem)
                    if let t = lTime ?? rTime { itemTimestamps[id] = t }
                }

            case (.some(let lItem), .none):
                let lTime = localTimestamp(lItem)
                if let rTomb = remoteTomb, (lTime == nil || rTomb >= lTime!) {
                    survivingTombstones[id] = rTomb
                    deletedLocally += 1
                } else {
                    merged.append(lItem)
                    if let t = lTime { itemTimestamps[id] = t }
                }

            case (.none, .some(let rItem)):
                let rTime = remoteTimestamp(rItem)
                if let lTomb = localTomb, (rTime == nil || lTomb >= rTime!) {
                    survivingTombstones[id] = lTomb
                    deletedRemotely += 1
                } else {
                    merged.append(rItem)
                    if let t = rTime { itemTimestamps[id] = t }
                    addedFromRemote += 1
                }

            case (.none, .none):
                if let tomb = latestTomb {
                    survivingTombstones[id] = tomb
                }
            }
        }

        merged.sort(by: sort)
        return (
            merged,
            itemTimestamps,
            survivingTombstones,
            addedFromRemote,
            updatedFromRemote,
            deletedLocally,
            deletedRemotely
        )
    }

    private nonisolated static func mergePayloads(
        local: iCloudSyncPayload,
        remote: iCloudSyncPayload,
        deviceId: String,
        deviceName: String,
        appVersion: String
    ) -> MergeOutcome {
        let localTombstones = local.deletedTombstones ?? [:]
        let remoteTombstones = remote.deletedTombstones ?? [:]
        let now = Date()

        // 1. Sessions (honor explicit Session.updatedAt / itemUpdatedAt; field-merge remote updates preserving local secrets)
        let sessionMerge = mergeUUIDEntities(
            localItems: local.sessions,
            remoteItems: remote.sessions,
            localTimestamp: { effectiveSessionTimestamp($0, payload: local) },
            remoteTimestamp: { effectiveSessionTimestamp($0, payload: remote) },
            localTombstones: localTombstones,
            remoteTombstones: remoteTombstones,
            areEquivalent: { sanitizeSessionForCloud($0) == sanitizeSessionForCloud($1) },
            mergeRemoteWinner: { mergeSessionPreservingLocalSecrets(local: $0, remote: $1) },
            sort: { $0.name < $1.name }
        )

        // 2. Snippets
        let snippetMerge = mergeUUIDEntities(
            localItems: local.snippets,
            remoteItems: remote.snippets,
            localTimestamp: { local.itemUpdatedAt?[$0.id] },
            remoteTimestamp: { remote.itemUpdatedAt?[$0.id] },
            localTombstones: localTombstones,
            remoteTombstones: remoteTombstones,
            sort: { $0.title < $1.title }
        )

        // 3. Bookmarks (keyed by path, supporting path tombstones)
        let localBMTomb = local.deletedBookmarkPaths ?? [:]
        let remoteBMTomb = remote.deletedBookmarkPaths ?? [:]
        var finalBookmarks: [SFTPBookmark] = []
        var seenBookmarkPaths = Set<String>()
        var survivingBookmarkTombstones: [String: Date] = [:]

        for b in local.bookmarks where !b.isPreset {
            let path = b.path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty, !seenBookmarkPaths.contains(path) else { continue }
            let lTime = local.itemUpdatedAt?[b.id]
            if let rTomb = remoteBMTomb[path], (lTime == nil || rTomb >= lTime!) {
                survivingBookmarkTombstones[path] = rTomb
                continue
            }
            finalBookmarks.append(b)
            seenBookmarkPaths.insert(path)
        }
        for b in remote.bookmarks where !b.isPreset {
            let path = b.path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty, !seenBookmarkPaths.contains(path) else { continue }
            let rTime = remote.itemUpdatedAt?[b.id]
            if let lTomb = localBMTomb[path], (rTime == nil || lTomb >= rTime!) {
                survivingBookmarkTombstones[path] = lTomb
                continue
            }
            finalBookmarks.append(b)
            seenBookmarkPaths.insert(path)
        }
        for (path, date) in localBMTomb.merging(remoteBMTomb, uniquingKeysWith: { max($0, $1) }) {
            if !seenBookmarkPaths.contains(path) {
                survivingBookmarkTombstones[path] = date
            }
        }
        let bookmarkCutoff = now.addingTimeInterval(-90 * 24 * 3600)
        survivingBookmarkTombstones = survivingBookmarkTombstones.filter { $0.value >= bookmarkCutoff }

        // 4. Tunnels
        let tunnelMerge = mergeUUIDEntities(
            localItems: local.tunnels,
            remoteItems: remote.tunnels,
            localTimestamp: { local.itemUpdatedAt?[$0.id] },
            remoteTimestamp: { remote.itemUpdatedAt?[$0.id] },
            localTombstones: localTombstones,
            remoteTombstones: remoteTombstones,
            sort: { $0.name < $1.name }
        )

        // 5. Triggers (preserve UUID merge + name deduplication for seeded defaults)
        var triggerMerge = mergeUUIDEntities(
            localItems: local.triggers,
            remoteItems: remote.triggers,
            localTimestamp: { local.itemUpdatedAt?[$0.id] },
            remoteTimestamp: { remote.itemUpdatedAt?[$0.id] },
            localTombstones: localTombstones,
            remoteTombstones: remoteTombstones,
            sort: { $0.name < $1.name }
        )
        var seenTriggerNames = Set<String>()
        triggerMerge.merged = triggerMerge.merged.filter { seenTriggerNames.insert($0.name).inserted }

        // 6. Batch Command Templates (custom templates only)
        let batchTemplateMerge = mergeUUIDEntities(
            localItems: local.batchCommandTemplates.filter { !$0.isBuiltIn },
            remoteItems: remote.batchCommandTemplates.filter { !$0.isBuiltIn },
            localTimestamp: { $0.updatedAt ?? local.itemUpdatedAt?[$0.id] },
            remoteTimestamp: { $0.updatedAt ?? remote.itemUpdatedAt?[$0.id] },
            localTombstones: localTombstones,
            remoteTombstones: remoteTombstones,
            sort: { $0.name < $1.name }
        )

        // 7. Folders (UUID merge + case-insensitive normalized name deduplication)
        var folderMerge = mergeUUIDEntities(
            localItems: local.folders ?? [],
            remoteItems: remote.folders ?? [],
            localTimestamp: { max($0.updatedAt, local.itemUpdatedAt?[$0.id] ?? .distantPast) },
            remoteTimestamp: { max($0.updatedAt, remote.itemUpdatedAt?[$0.id] ?? .distantPast) },
            localTombstones: localTombstones,
            remoteTombstones: remoteTombstones,
            sort: {
                if $0.sortOrder != $1.sortOrder { return $0.sortOrder < $1.sortOrder }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        )
        var dedupedFolders: [SessionFolder] = []
        for folder in folderMerge.merged {
            let clean = SessionFolder.normalizedName(folder.name)
            guard !clean.isEmpty else {
                folderMerge.itemTimestamps.removeValue(forKey: folder.id)
                continue
            }
            if let existingIdx = dedupedFolders.firstIndex(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
                if folder.updatedAt > dedupedFolders[existingIdx].updatedAt {
                    let dropped = dedupedFolders[existingIdx]
                    folderMerge.itemTimestamps.removeValue(forKey: dropped.id)
                    folderMerge.survivingTombstones[dropped.id] = max(folderMerge.survivingTombstones[dropped.id] ?? .distantPast, now)
                    var copy = folder
                    copy.name = clean
                    dedupedFolders[existingIdx] = copy
                } else {
                    folderMerge.itemTimestamps.removeValue(forKey: folder.id)
                    folderMerge.survivingTombstones[folder.id] = max(folderMerge.survivingTombstones[folder.id] ?? .distantPast, now)
                }
            } else {
                var copy = folder
                copy.name = clean
                dedupedFolders.append(copy)
            }
        }
        folderMerge.merged = dedupedFolders

        var combinedItemUpdatedAt: [UUID: Date] = [:]
        for dict in [sessionMerge.itemTimestamps, snippetMerge.itemTimestamps, tunnelMerge.itemTimestamps, triggerMerge.itemTimestamps, batchTemplateMerge.itemTimestamps, folderMerge.itemTimestamps] {
            for (k, v) in dict {
                combinedItemUpdatedAt[k] = max(combinedItemUpdatedAt[k] ?? .distantPast, v)
            }
        }

        var combinedTombstones: [UUID: Date] = [:]
        for dict in [sessionMerge.survivingTombstones, snippetMerge.survivingTombstones, tunnelMerge.survivingTombstones, triggerMerge.survivingTombstones, batchTemplateMerge.survivingTombstones, folderMerge.survivingTombstones] {
            for (k, v) in dict {
                combinedTombstones[k] = max(combinedTombstones[k] ?? .distantPast, v)
            }
        }
        combinedTombstones = pruneOldTombstones(combinedTombstones, now: now)

        let mergedPayload = iCloudSyncPayload(
            version: 2,
            lastModified: now,
            updatedAt: now,
            deviceId: deviceId,
            deviceName: deviceName,
            appVersion: appVersion,
            sessions: sessionMerge.merged,
            snippets: snippetMerge.merged,
            triggers: triggerMerge.merged,
            bookmarks: finalBookmarks,
            tunnels: tunnelMerge.merged,
            batchCommandTemplates: batchTemplateMerge.merged,
            folders: folderMerge.merged.isEmpty ? nil : folderMerge.merged,
            deletedTombstones: combinedTombstones.isEmpty ? nil : combinedTombstones,
            itemUpdatedAt: combinedItemUpdatedAt.isEmpty ? nil : combinedItemUpdatedAt,
            deletedBookmarkPaths: survivingBookmarkTombstones.isEmpty ? nil : survivingBookmarkTombstones
        )

        let uploadedSessions = max(0, sessionMerge.merged.count - remote.sessions.count)
        let uploadedSnippets = max(0, snippetMerge.merged.count - remote.snippets.count)

        return MergeOutcome(
            mergedPayload: mergedPayload,
            uploadedSessionsCount: uploadedSessions,
            downloadedSessionsCount: sessionMerge.addedFromRemote + sessionMerge.updatedFromRemote,
            deletedSessionsCount: sessionMerge.deletedLocally,
            uploadedSnippetsCount: uploadedSnippets,
            downloadedSnippetsCount: snippetMerge.addedFromRemote + snippetMerge.updatedFromRemote
        )
    }

    /// Pure diff calculation between a local payload and optional remote payload.
    public nonisolated static func computeDiff(local: iCloudSyncPayload, remote: iCloudSyncPayload?) -> iCloudSyncDiff {
        guard let remote else {
            var added: [iCloudSyncDiffItem] = []
            for s in local.sessions {
                added.append(iCloudSyncDiffItem(
                    id: "session-\(s.id.uuidString)",
                    entityId: s.id,
                    domain: .session,
                    kind: .added,
                    source: .local,
                    title: s.name,
                    subtitle: "\(s.username)@\(s.host):\(s.port)",
                    localTimestamp: effectiveSessionTimestamp(s, payload: local) ?? s.createdAt
                ))
            }
            for snip in local.snippets {
                added.append(iCloudSyncDiffItem(
                    id: "snippet-\(snip.id.uuidString)",
                    entityId: snip.id,
                    domain: .snippet,
                    kind: .added,
                    source: .local,
                    title: snip.title,
                    subtitle: snip.command,
                    localTimestamp: local.itemUpdatedAt?[snip.id]
                ))
            }
            for tun in local.tunnels {
                added.append(iCloudSyncDiffItem(
                    id: "tunnel-\(tun.id.uuidString)",
                    entityId: tun.id,
                    domain: .tunnel,
                    kind: .added,
                    source: .local,
                    title: tun.name,
                    subtitle: tun.openSSHSpecifier,
                    localTimestamp: local.itemUpdatedAt?[tun.id]
                ))
            }
            for bm in local.bookmarks where !bm.isPreset {
                added.append(iCloudSyncDiffItem(
                    id: "bookmark-\(bm.path)",
                    entityId: bm.id,
                    domain: .bookmark,
                    kind: .added,
                    source: .local,
                    title: bm.name,
                    subtitle: bm.path
                ))
            }
            for tpl in local.batchCommandTemplates where !tpl.isBuiltIn {
                added.append(iCloudSyncDiffItem(
                    id: "batchtpl-\(tpl.id.uuidString)",
                    entityId: tpl.id,
                    domain: .batchTemplate,
                    kind: .added,
                    source: .local,
                    title: tpl.name,
                    subtitle: tpl.command,
                    localTimestamp: tpl.updatedAt ?? local.itemUpdatedAt?[tpl.id]
                ))
            }
            for folder in local.folders ?? [] {
                added.append(iCloudSyncDiffItem(
                    id: "folder-\(folder.id.uuidString)",
                    entityId: folder.id,
                    domain: .folder,
                    kind: .added,
                    source: .local,
                    title: folder.name,
                    subtitle: "排序 #\(folder.sortOrder + 1)",
                    localTimestamp: folder.updatedAt
                ))
            }
            return iCloudSyncDiff(added: added)
        }

        var added: [iCloudSyncDiffItem] = []
        var modified: [iCloudSyncDiffItem] = []
        var deleted: [iCloudSyncDiffItem] = []

        let localTombstones = local.deletedTombstones ?? [:]
        let remoteTombstones = remote.deletedTombstones ?? [:]

        func diffUUIDDomain<T: Identifiable & Equatable>(
            domain: iCloudSyncDiffDomain,
            localItems: [T],
            remoteItems: [T],
            titleOf: (T) -> String,
            subtitleOf: (T) -> String,
            localTimeOf: (T) -> Date?,
            remoteTimeOf: (T) -> Date?,
            areEquivalent: ((T, T) -> Bool)? = nil
        ) where T.ID == UUID {
            let localMap = Dictionary(localItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let remoteMap = Dictionary(remoteItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let allIDs = Set(localMap.keys).union(remoteMap.keys)

            for id in allIDs {
                let lItem = localMap[id]
                let rItem = remoteMap[id]
                let lTomb = localTombstones[id]
                let rTomb = remoteTombstones[id]

                switch (lItem, rItem) {
                case (.some(let l), .some(let r)):
                    let lt = localTimeOf(l)
                    let rt = remoteTimeOf(r)
                    let latestItemTime = [lt, rt].compactMap { $0 }.max()
                    if let tomb = [lTomb, rTomb].compactMap({ $0 }).max(),
                       (latestItemTime == nil || tomb >= latestItemTime!) {
                        deleted.append(iCloudSyncDiffItem(
                            id: "\(domain.rawValue)-del-\(id.uuidString)",
                            entityId: id,
                            domain: domain,
                            kind: .deleted,
                            source: rTomb != nil ? .remote : .local,
                            title: titleOf(l),
                            subtitle: subtitleOf(l),
                            localTimestamp: lt ?? lTomb,
                            remoteTimestamp: rt ?? rTomb
                        ))
                    } else if !(areEquivalent?(l, r) ?? (l == r)) {
                        let winner: iCloudSyncDiffSource = (rt != nil && (lt == nil || rt! > lt!)) ? .remote : .local
                        modified.append(iCloudSyncDiffItem(
                            id: "\(domain.rawValue)-mod-\(id.uuidString)",
                            entityId: id,
                            domain: domain,
                            kind: .modified,
                            source: winner,
                            title: winner == .remote ? titleOf(r) : titleOf(l),
                            subtitle: winner == .remote ? subtitleOf(r) : subtitleOf(l),
                            localTimestamp: lt,
                            remoteTimestamp: rt
                        ))
                    }

                case (.some(let l), .none):
                    let lt = localTimeOf(l)
                    if let rTomb, (lt == nil || rTomb >= lt!) {
                        deleted.append(iCloudSyncDiffItem(
                            id: "\(domain.rawValue)-del-local-\(id.uuidString)",
                            entityId: id,
                            domain: domain,
                            kind: .deleted,
                            source: .remote,
                            title: titleOf(l),
                            subtitle: subtitleOf(l),
                            localTimestamp: lt,
                            remoteTimestamp: rTomb
                        ))
                    } else {
                        added.append(iCloudSyncDiffItem(
                            id: "\(domain.rawValue)-add-local-\(id.uuidString)",
                            entityId: id,
                            domain: domain,
                            kind: .added,
                            source: .local,
                            title: titleOf(l),
                            subtitle: subtitleOf(l),
                            localTimestamp: lt
                        ))
                    }

                case (.none, .some(let r)):
                    let rt = remoteTimeOf(r)
                    if let lTomb, (rt == nil || lTomb >= rt!) {
                        deleted.append(iCloudSyncDiffItem(
                            id: "\(domain.rawValue)-del-remote-\(id.uuidString)",
                            entityId: id,
                            domain: domain,
                            kind: .deleted,
                            source: .local,
                            title: titleOf(r),
                            subtitle: subtitleOf(r),
                            localTimestamp: lTomb,
                            remoteTimestamp: rt
                        ))
                    } else {
                        added.append(iCloudSyncDiffItem(
                            id: "\(domain.rawValue)-add-remote-\(id.uuidString)",
                            entityId: id,
                            domain: domain,
                            kind: .added,
                            source: .remote,
                            title: titleOf(r),
                            subtitle: subtitleOf(r),
                            remoteTimestamp: rt
                        ))
                    }

                case (.none, .none):
                    break
                }
            }
        }

        diffUUIDDomain(
            domain: .session,
            localItems: local.sessions,
            remoteItems: remote.sessions,
            titleOf: \.name,
            subtitleOf: { "\($0.username)@\($0.host):\($0.port)" },
            localTimeOf: { effectiveSessionTimestamp($0, payload: local) },
            remoteTimeOf: { effectiveSessionTimestamp($0, payload: remote) },
            areEquivalent: { sanitizeSessionForCloud($0) == sanitizeSessionForCloud($1) }
        )
        diffUUIDDomain(
            domain: .snippet,
            localItems: local.snippets,
            remoteItems: remote.snippets,
            titleOf: \.title,
            subtitleOf: \.command,
            localTimeOf: { local.itemUpdatedAt?[$0.id] },
            remoteTimeOf: { remote.itemUpdatedAt?[$0.id] }
        )
        diffUUIDDomain(
            domain: .tunnel,
            localItems: local.tunnels,
            remoteItems: remote.tunnels,
            titleOf: \.name,
            subtitleOf: \.openSSHSpecifier,
            localTimeOf: { local.itemUpdatedAt?[$0.id] },
            remoteTimeOf: { remote.itemUpdatedAt?[$0.id] }
        )
        diffUUIDDomain(
            domain: .trigger,
            localItems: local.triggers,
            remoteItems: remote.triggers,
            titleOf: \.name,
            subtitleOf: \.regexPattern,
            localTimeOf: { local.itemUpdatedAt?[$0.id] },
            remoteTimeOf: { remote.itemUpdatedAt?[$0.id] }
        )
        diffUUIDDomain(
            domain: .batchTemplate,
            localItems: local.batchCommandTemplates.filter { !$0.isBuiltIn },
            remoteItems: remote.batchCommandTemplates.filter { !$0.isBuiltIn },
            titleOf: \.name,
            subtitleOf: \.command,
            localTimeOf: { $0.updatedAt ?? local.itemUpdatedAt?[$0.id] },
            remoteTimeOf: { $0.updatedAt ?? remote.itemUpdatedAt?[$0.id] }
        )
        diffUUIDDomain(
            domain: .folder,
            localItems: local.folders ?? [],
            remoteItems: remote.folders ?? [],
            titleOf: \.name,
            subtitleOf: { "排序 #\($0.sortOrder + 1)" },
            localTimeOf: { max($0.updatedAt, local.itemUpdatedAt?[$0.id] ?? .distantPast) },
            remoteTimeOf: { max($0.updatedAt, remote.itemUpdatedAt?[$0.id] ?? .distantPast) }
        )

        // Bookmarks diff by path
        let localBMMap = Dictionary(local.bookmarks.filter { !$0.isPreset }.map { ($0.path, $0) }, uniquingKeysWith: { f, _ in f })
        let remoteBMMap = Dictionary(remote.bookmarks.filter { !$0.isPreset }.map { ($0.path, $0) }, uniquingKeysWith: { f, _ in f })
        let localBMTomb = local.deletedBookmarkPaths ?? [:]
        let remoteBMTomb = remote.deletedBookmarkPaths ?? [:]
        for path in Set(localBMMap.keys).union(remoteBMMap.keys) {
            switch (localBMMap[path], remoteBMMap[path]) {
            case (.some(let l), .none):
                if let rTomb = remoteBMTomb[path] {
                    deleted.append(iCloudSyncDiffItem(id: "bm-del-\(path)", entityId: l.id, domain: .bookmark, kind: .deleted, source: .remote, title: l.name, subtitle: l.path, remoteTimestamp: rTomb))
                } else {
                    added.append(iCloudSyncDiffItem(id: "bm-add-local-\(path)", entityId: l.id, domain: .bookmark, kind: .added, source: .local, title: l.name, subtitle: l.path))
                }
            case (.none, .some(let r)):
                if let lTomb = localBMTomb[path] {
                    deleted.append(iCloudSyncDiffItem(id: "bm-del-remote-\(path)", entityId: r.id, domain: .bookmark, kind: .deleted, source: .local, title: r.name, subtitle: r.path, localTimestamp: lTomb))
                } else {
                    added.append(iCloudSyncDiffItem(id: "bm-add-remote-\(path)", entityId: r.id, domain: .bookmark, kind: .added, source: .remote, title: r.name, subtitle: r.path))
                }
            default:
                break
            }
        }

        added.sort { $0.title < $1.title }
        modified.sort { $0.title < $1.title }
        deleted.sort { $0.title < $1.title }

        return iCloudSyncDiff(
            added: added,
            modified: modified,
            deleted: deleted,
            remoteLastModified: remote.updatedAt ?? remote.lastModified,
            remoteDeviceName: remote.deviceName
        )
    }

    // MARK: - Baseline Tracking & Local Snapshot

    private func buildLocalSnapshot() -> (payload: iCloudSyncPayload, itemUpdatedAt: [UUID: Date]) {
        let now = Date()
        var working = baselineState

        let currentSessions = sessionStore.sessions
        let currentSnippets = sessionStore.snippets
        let currentTriggers = sessionStore.triggers
        let currentBookmarks = bookmarkManager.customBookmarks.filter { !$0.isPreset }
        let currentTunnels = tunnelManager.tunnels
        let currentBatchTemplates = batchTemplateStore.customTemplates
        let currentFolders = sessionStore.folderRecords

        let currentSessionIDs = Set(currentSessions.map(\.id))
        let currentSnippetIDs = Set(currentSnippets.map(\.id))
        let currentTriggerIDs = Set(currentTriggers.map(\.id))
        let currentTunnelIDs = Set(currentTunnels.map(\.id))
        let currentBatchTemplateIDs = Set(currentBatchTemplates.map(\.id))
        let currentFolderIDs = Set(currentFolders.map(\.id))
        let currentBookmarkPaths = Set(currentBookmarks.map(\.path))

        // Detect deletions compared to previously synced baseline
        for oldId in working.knownSessionIDs where !currentSessionIDs.contains(oldId) {
            working.deletedTombstones[oldId] = max(working.deletedTombstones[oldId] ?? .distantPast, now)
        }
        for oldId in working.knownSnippetIDs where !currentSnippetIDs.contains(oldId) {
            working.deletedTombstones[oldId] = max(working.deletedTombstones[oldId] ?? .distantPast, now)
        }
        for oldId in working.knownTriggerIDs where !currentTriggerIDs.contains(oldId) {
            working.deletedTombstones[oldId] = max(working.deletedTombstones[oldId] ?? .distantPast, now)
        }
        for oldId in working.knownTunnelIDs where !currentTunnelIDs.contains(oldId) {
            working.deletedTombstones[oldId] = max(working.deletedTombstones[oldId] ?? .distantPast, now)
        }
        for oldId in working.knownBatchTemplateIDs where !currentBatchTemplateIDs.contains(oldId) {
            working.deletedTombstones[oldId] = max(working.deletedTombstones[oldId] ?? .distantPast, now)
        }
        for oldId in working.knownFolderIDs where !currentFolderIDs.contains(oldId) {
            working.deletedTombstones[oldId] = max(working.deletedTombstones[oldId] ?? .distantPast, now)
        }
        for oldPath in working.knownBookmarkPaths where !currentBookmarkPaths.contains(oldPath) {
            working.deletedBookmarkPaths[oldPath] = max(working.deletedBookmarkPaths[oldPath] ?? .distantPast, now)
        }

        // Detect content edits vs baseline and stamp itemUpdatedAt
        func hashChanged(id: UUID, newHash: String) -> Bool {
            guard let existing = working.itemHashes[id] else { return true }
            // Ignore one-time migration from legacy Base64 JSON digests to 64-char SHA-256 hex digests
            guard Self.isSHA256HexDigest(existing) else { return false }
            return existing != newHash
        }

        var itemTimestamps = working.itemUpdatedAt
        for s in currentSessions {
            let hash = sessionDigest(s)
            if let explicit = s.updatedAt {
                itemTimestamps[s.id] = max(itemTimestamps[s.id] ?? .distantPast, explicit)
            } else if working.knownSessionIDs.contains(s.id), hashChanged(id: s.id, newHash: hash) {
                itemTimestamps[s.id] = now
            }
            if working.deletedTombstones[s.id] != nil {
                // Local item exists again -> keep item if newer
                if let ts = itemTimestamps[s.id], let tomb = working.deletedTombstones[s.id], ts > tomb {
                    working.deletedTombstones.removeValue(forKey: s.id)
                }
            }
        }
        for snip in currentSnippets {
            let hash = itemDigest(snip)
            if working.knownSnippetIDs.contains(snip.id), hashChanged(id: snip.id, newHash: hash) {
                itemTimestamps[snip.id] = now
            }
        }
        for trig in currentTriggers {
            let hash = itemDigest(trig)
            if working.knownTriggerIDs.contains(trig.id), hashChanged(id: trig.id, newHash: hash) {
                itemTimestamps[trig.id] = now
            }
        }
        for tun in currentTunnels {
            let hash = itemDigest(tun)
            if working.knownTunnelIDs.contains(tun.id), hashChanged(id: tun.id, newHash: hash) {
                itemTimestamps[tun.id] = now
            }
        }
        for tpl in currentBatchTemplates {
            let hash = itemDigest(tpl)
            if let explicit = tpl.updatedAt {
                itemTimestamps[tpl.id] = max(itemTimestamps[tpl.id] ?? .distantPast, explicit)
            } else if working.knownBatchTemplateIDs.contains(tpl.id), hashChanged(id: tpl.id, newHash: hash) {
                itemTimestamps[tpl.id] = now
            }
        }
        for folder in currentFolders {
            itemTimestamps[folder.id] = max(itemTimestamps[folder.id] ?? .distantPast, folder.updatedAt)
            if working.deletedTombstones[folder.id] != nil,
               let ts = itemTimestamps[folder.id],
               let tomb = working.deletedTombstones[folder.id],
               ts > tomb {
                working.deletedTombstones.removeValue(forKey: folder.id)
            }
        }
        for bookmark in currentBookmarks where !bookmark.isPreset {
            let path = bookmark.path.trimmingCharacters(in: .whitespacesAndNewlines)
            let isNewLocally = !working.knownBookmarkPaths.contains(path)
            if isNewLocally || itemTimestamps[bookmark.id] == nil {
                itemTimestamps[bookmark.id] = now
            }
            if isNewLocally, working.deletedBookmarkPaths[path] != nil {
                working.deletedBookmarkPaths.removeValue(forKey: path)
            }
        }

        let payload = iCloudSyncPayload(
            version: 2,
            lastModified: now,
            updatedAt: now,
            deviceId: self.deviceId,
            deviceName: self.deviceName,
            appVersion: Self.resolvedAppVersion,
            sessions: currentSessions,
            snippets: currentSnippets,
            triggers: currentTriggers,
            bookmarks: currentBookmarks,
            tunnels: currentTunnels,
            batchCommandTemplates: currentBatchTemplates,
            folders: currentFolders.isEmpty ? nil : currentFolders,
            deletedTombstones: working.deletedTombstones.isEmpty ? nil : working.deletedTombstones,
            itemUpdatedAt: itemTimestamps.isEmpty ? nil : itemTimestamps,
            deletedBookmarkPaths: working.deletedBookmarkPaths.isEmpty ? nil : working.deletedBookmarkPaths
        )
        return (payload, itemTimestamps)
    }

    private func commitSyncedBaseline(
        payload: iCloudSyncPayload,
        itemUpdatedAt: [UUID: Date],
        tombstones: [UUID: Date],
        bookmarkTombstones: [String: Date]
    ) {
        baselineState.knownSessionIDs = Set(payload.sessions.map(\.id))
        baselineState.knownSnippetIDs = Set(payload.snippets.map(\.id))
        baselineState.knownTriggerIDs = Set(payload.triggers.map(\.id))
        baselineState.knownTunnelIDs = Set(payload.tunnels.map(\.id))
        baselineState.knownBatchTemplateIDs = Set(payload.batchCommandTemplates.filter { !$0.isBuiltIn }.map(\.id))
        baselineState.knownFolderIDs = Set((payload.folders ?? []).map(\.id))
        baselineState.knownBookmarkPaths = Set(payload.bookmarks.filter { !$0.isPreset }.map(\.path))
        baselineState.itemUpdatedAt = itemUpdatedAt
        baselineState.deletedTombstones = tombstones
        baselineState.deletedBookmarkPaths = bookmarkTombstones

        var hashes: [UUID: String] = [:]
        for s in payload.sessions { hashes[s.id] = sessionDigest(s) }
        for snip in payload.snippets { hashes[snip.id] = itemDigest(snip) }
        for trig in payload.triggers { hashes[trig.id] = itemDigest(trig) }
        for tun in payload.tunnels { hashes[tun.id] = itemDigest(tun) }
        for tpl in payload.batchCommandTemplates where !tpl.isBuiltIn { hashes[tpl.id] = itemDigest(tpl) }
        for folder in payload.folders ?? [] { hashes[folder.id] = itemDigest(folder) }
        baselineState.itemHashes = hashes
        lastCommittedLocalDigest = currentLocalSyncableDigest()
        saveBaselineState()
    }

    private struct LocalSyncableContentSnapshot: Encodable {
        let sessions: [Session]
        let snippets: [Snippet]
        let triggers: [Trigger]
        let bookmarks: [SFTPBookmark]
        let tunnels: [SSHTunnel]
        let batchCommandTemplates: [BatchCommandTemplate]
        let folders: [SessionFolder]
    }

    private struct RemoteSyncablePayloadSnapshot: Encodable {
        let version: Int
        let sessions: [Session]
        let snippets: [Snippet]
        let triggers: [Trigger]
        let bookmarks: [SFTPBookmark]
        let tunnels: [SSHTunnel]
        let batchCommandTemplates: [BatchCommandTemplate]
        let folders: [SessionFolder]
        let deletedTombstones: [UUID: Date]
        let itemUpdatedAt: [UUID: Date]
        let deletedBookmarkPaths: [String: Date]
    }

    private func currentLocalSyncableDigest() -> String {
        let snapshot = LocalSyncableContentSnapshot(
            sessions: sessionStore.sessions
                .map { Self.sanitizeSessionForCloud($0) }
                .sorted { $0.id.uuidString < $1.id.uuidString },
            snippets: sessionStore.snippets.sorted { $0.id.uuidString < $1.id.uuidString },
            triggers: sessionStore.triggers.sorted { $0.id.uuidString < $1.id.uuidString },
            bookmarks: bookmarkManager.customBookmarks
                .filter { !$0.isPreset }
                .sorted { $0.path < $1.path },
            tunnels: tunnelManager.tunnels.sorted { $0.id.uuidString < $1.id.uuidString },
            batchCommandTemplates: batchTemplateStore.customTemplates.sorted { $0.id.uuidString < $1.id.uuidString },
            folders: sessionStore.folderRecords.sorted { $0.id.uuidString < $1.id.uuidString }
        )
        return itemDigest(snapshot)
    }

    private func syncableRemotePayloadDigest(_ payload: iCloudSyncPayload) -> String {
        let snapshot = RemoteSyncablePayloadSnapshot(
            version: payload.version,
            sessions: payload.sessions,
            snippets: payload.snippets,
            triggers: payload.triggers,
            bookmarks: payload.bookmarks,
            tunnels: payload.tunnels,
            batchCommandTemplates: payload.batchCommandTemplates,
            folders: payload.folders ?? [],
            deletedTombstones: payload.deletedTombstones ?? [:],
            itemUpdatedAt: payload.itemUpdatedAt ?? [:],
            deletedBookmarkPaths: payload.deletedBookmarkPaths ?? [:]
        )
        return itemDigest(snapshot)
    }

    private nonisolated static func isSHA256HexDigest(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f")
        }
    }

    private func sessionDigest(_ session: Session) -> String {
        itemDigest(Self.sanitizeSessionForCloud(session))
    }

    private func itemDigest<T: Encodable>(_ value: T) -> String {
        guard let data = try? compactEncoder.encode(value) else { return "" }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func loadBaselineState() {
        guard let stateStorageURL,
              let data = try? Data(contentsOf: stateStorageURL),
              let decoded = try? decoder.decode(SyncBaselineState.self, from: data) else {
            return
        }
        self.baselineState = decoded
    }

    private func saveBaselineState() {
        guard let stateStorageURL,
              let data = try? compactEncoder.encode(baselineState) else {
            return
        }
        let dir = stateStorageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tempURL = dir.appendingPathComponent(".\(stateStorageURL.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            ApexLog.sync.error("Failed to create temp baseline file (errno=\(errno, privacy: .public))")
            return
        }
        var renamed = false
        defer {
            if !renamed {
                unlink(tempURL.path)
            }
        }
        do {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            if rename(tempURL.path, stateStorageURL.path) == 0 {
                renamed = true
                _ = chmod(stateStorageURL.path, 0o600)
            } else {
                ApexLog.sync.error("Failed to commit baseline file (errno=\(errno, privacy: .public))")
            }
        } catch {
            ApexLog.sync.error("Failed to write baseline file: \(ApexLog.sanitize(error.localizedDescription), privacy: .public)")
        }
    }
    
    // MARK: - Auto-sync Timer
    
    private func reconfigureAutoSyncTimer() {
        stopAutoSyncTimer()
        guard isSyncEnabled, hasAnyEnabledSource, isAutoSyncEnabled, let interval = syncInterval.intervalSeconds else {
            return
        }
        startAutoSyncTimer(interval: interval)
    }

    private func startAutoSyncTimer(interval: TimeInterval) {
        stopAutoSyncTimer()
        activePeriodicTimerInterval = interval
        let nanos = UInt64(max(1.0, interval) * 1_000_000_000)
        autoSyncTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: nanos)
                } catch {
                    break
                }
                guard let self, !Task.isCancelled else { break }
                _ = try? await self.syncNow()
            }
        }
    }
    
    private func stopAutoSyncTimer() {
        autoSyncTask?.cancel()
        autoSyncTask = nil
        activePeriodicTimerInterval = nil
    }

    /// Resets non-security sync preferences to factory defaults.
    public func resetPreferences() {
        conflictStrategy = .smartMerge
        isAutoSyncEnabled = false
        perSourceStatus = [:]
        SyncSourceConfiguration.reset(in: userDefaults)
        updateSourceConfiguration(SyncSourceConfiguration())
    }
}
