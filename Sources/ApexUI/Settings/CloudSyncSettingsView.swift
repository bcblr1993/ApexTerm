import SwiftUI
import AppKit
import ApexCore

/// Self-contained macOS Settings view for multi-source cloud sync (iCloud Drive / Custom SFTP / GitHub Repo / WebDAV).
/// Can be embedded directly as a standalone tab body (`CloudSyncSettingsView`) or plugged into an existing
/// grouped `Form` via `CloudSyncSettingsContent`.
public struct CloudSyncSettingsView: View {
    @ObservedObject private var syncManager: iCloudSyncManager
    @ObservedObject private var sessionStore: SessionStore

    public init(
        syncManager: iCloudSyncManager = .shared,
        sessionStore: SessionStore = .shared
    ) {
        self.syncManager = syncManager
        self.sessionStore = sessionStore
    }

    public var body: some View {
        Form {
            CloudSyncSettingsContent(syncManager: syncManager, sessionStore: sessionStore)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(ApexStyle.surface)
    }
}

/// Grouped Form sections for multi-source cloud sync configuration, testing, and manual conflict operations.
public struct CloudSyncSettingsContent: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @ObservedObject private var syncManager: iCloudSyncManager
    @ObservedObject private var sessionStore: SessionStore

    @State private var draftConfig: SyncSourceConfiguration
    @State private var githubTokenInput: String = ""
    @State private var hasStoredGitHubToken: Bool = false
    @State private var sftpSecretInput: String = ""
    @State private var hasStoredSFTPSecret: Bool = false
    @State private var webdavSecretInput: String = ""
    @State private var hasStoredWebDAVSecret: Bool = false
    @State private var bitwardenClientIdInput: String = ""
    @State private var hasStoredBitwardenClientId: Bool = false
    @State private var bitwardenClientSecretInput: String = ""
    @State private var hasStoredBitwardenClientSecret: Bool = false
    @State private var bitwardenMasterPasswordInput: String = ""
    @State private var hasStoredBitwardenMasterPassword: Bool = false
    @State private var bitwardenTOTPInput: String = ""

    @State private var isTestingConnection = false
    @State private var connectionTestResult: SyncConnectionTestResult?
    @State private var isSyncingAction = false
    @State private var pendingForceSyncAction: ForceSyncAction?
    @State private var showingSyncDiffSheet = false
    @State private var isLoadingSyncDiff = false
    @State private var syncDiffResult: iCloudSyncDiff?
    @State private var syncDiffError: String?
    @State private var feedbackBanner: (isError: Bool, text: String)?

    private let credentialStore: SyncCredentialStore

    private enum ForceSyncAction: String, Identifiable {
        case overwriteCloud
        case overwriteLocal
        var id: String { rawValue }
    }

    public init(
        syncManager: iCloudSyncManager = .shared,
        sessionStore: SessionStore = .shared,
        credentialStore: SyncCredentialStore = KeychainSyncCredentialStore.shared
    ) {
        self.syncManager = syncManager
        self.sessionStore = sessionStore
        self.credentialStore = credentialStore
        self._draftConfig = State(initialValue: syncManager.sourceConfiguration)
    }

    public var body: some View {
        Group {
            // Section 1: Master Switch & Per-Source Individual Switches
            Section {
                HStack(spacing: ApexStyle.s3) {
                    Image(systemName: draftConfig.isSyncEnabled ? "externaldrive.badge.icloud" : "icloud.slash")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(draftConfig.isSyncEnabled ? ApexStyle.accent : ApexStyle.secondary)
                        .frame(width: 34, height: 34)
                        .background(
                            (draftConfig.isSyncEnabled ? ApexStyle.accent : ApexStyle.secondary).opacity(0.11),
                            in: RoundedRectangle(cornerRadius: 8)
                        )

                    VStack(alignment: .leading, spacing: 2) {
                        Text("开启云端配置同步 (Cloud Vault)")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text(masterSwitchSubtitle)
                            .font(.caption)
                            .foregroundStyle(ApexStyle.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: ApexStyle.s2)

                    Toggle("", isOn: Binding(
                        get: { draftConfig.isSyncEnabled },
                        set: { enabled in
                            draftConfig.isSyncEnabled = enabled
                            applyDraftConfiguration()
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityLabel("开启云端配置同步总开关")
                    .accessibilityIdentifier("settings.sync.masterToggle")
                }
                .padding(.vertical, 2)

                ForEach(SyncSourceType.allCases) { source in
                    perSourceToggleRow(source)
                }
            } header: {
                Text("同步开关")
            } footer: {
                Text("总开关关闭时，所有自动推送与定时同步将立即暂停，各同步源的独立开关与配置参数均完整保留。")
                    .font(.caption)
                    .foregroundStyle(ApexStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Section 2: Source Selection & Credentials
            Section {
                ApexFormFieldRow("同步源", labelWidth: Self.formLabelWidth) {
                    Picker("同步源", selection: $draftConfig.sourceType) {
                        ForEach(SyncSourceType.allCases) { source in
                            Text(source.shortName).tag(source)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityLabel("同步源")
                    .onChange(of: draftConfig.sourceType) { _, _ in
                        connectionTestResult = nil
                        applyDraftConfiguration()
                    }
                }

                sourceSpecificFields
            } header: {
                HStack(spacing: ApexStyle.s2) {
                    Text("同步源配置")
                    Spacer()
                    let isEditingSourceActive = draftConfig.isSyncEnabled && draftConfig.isSourceEnabled(draftConfig.sourceType)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(isEditingSourceActive ? ApexStyle.success : ApexStyle.secondary.opacity(0.55))
                            .frame(width: 6, height: 6)
                        Text(isEditingSourceActive ? "当前源已启用" : (draftConfig.isSyncEnabled ? "当前源未开启" : "总开关已关闭"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(isEditingSourceActive ? ApexStyle.success : ApexStyle.secondary)
                    }
                }
            } footer: {
                if let footerText = sourceFooterText {
                    Text(footerText)
                        .font(.caption)
                        .foregroundStyle(ApexStyle.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Section 3: Scheduling & Sync Strategy
            Section {
                Toggle("开启自动同步", isOn: $syncManager.isAutoSyncEnabled)
                    .disabled(!draftConfig.isSyncEnabled)

                Picker("定时同步周期", selection: $syncManager.syncInterval) {
                    ForEach(SyncIntervalOption.allCases) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .disabled(!draftConfig.isSyncEnabled || !syncManager.isAutoSyncEnabled)

                VStack(alignment: .leading, spacing: 3) {
                    Toggle("变更后自动推送 (4 秒防抖合并)", isOn: $syncManager.pushOnChangeEnabled)
                        .disabled(!draftConfig.isSyncEnabled)
                    Text("新增或编辑主机、命令片段、书签及隧道后自动防抖推送至所有已启用的同步源，避免遗漏未同步更改。")
                        .font(.caption)
                        .foregroundStyle(ApexStyle.secondary)
                }

                Picker("冲突解决策略", selection: $syncManager.conflictStrategy) {
                    ForEach(iCloudConflictStrategy.allCases, id: \.self) { strategy in
                        Text(strategy.rawValue).tag(strategy)
                    }
                }
                .disabled(!draftConfig.isSyncEnabled)
            } header: {
                Text("同步策略与周期")
            }

            // Section 4: Status, Connection Test & Manual Actions
            Section {
                VStack(alignment: .leading, spacing: ApexStyle.s3) {
                    statusSummaryBar

                    if let testResult = connectionTestResult {
                        connectionTestResultBanner(testResult)
                    }

                    if let feedback = feedbackBanner {
                        HStack(spacing: 6) {
                            Image(systemName: feedback.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(feedback.isError ? ApexStyle.error : ApexStyle.success)
                            Text(feedback.text)
                                .font(.caption)
                                .foregroundStyle(feedback.isError ? ApexStyle.error : ApexStyle.primary)
                        }
                    }

                    HStack(spacing: ApexStyle.s2) {
                        ApexActionButton(
                            "立即同步",
                            icon: "arrow.triangle.2.circlepath",
                            tint: ApexStyle.accent,
                            size: .small,
                            isProminent: true,
                            isLoading: isSyncingAction
                        ) {
                            runSync(strategy: nil)
                        }
                        .disabled(isSyncingAction || !draftConfig.hasAnyActiveSource)

                        ApexActionButton(
                            "测试连接",
                            icon: "bolt.horizontal.circle",
                            tint: ApexStyle.accent,
                            size: .small,
                            isLoading: isTestingConnection
                        ) {
                            runConnectionTest()
                        }
                        .disabled(isTestingConnection || isSyncingAction)

                        ApexActionButton(
                            "强制上传",
                            icon: "arrow.up.circle",
                            tint: ApexStyle.warning,
                            size: .small
                        ) {
                            pendingForceSyncAction = .overwriteCloud
                        }
                        .disabled(isSyncingAction || !draftConfig.hasAnyActiveSource)

                        ApexActionButton(
                            "强制下载",
                            icon: "arrow.down.circle",
                            tint: ApexStyle.error,
                            size: .small
                        ) {
                            pendingForceSyncAction = .overwriteLocal
                        }
                        .disabled(isSyncingAction || !draftConfig.hasAnyActiveSource)

                        ApexActionButton(
                            "冲突对比...",
                            icon: "arrow.left.arrow.right",
                            tint: ApexStyle.secondary,
                            size: .small
                        ) {
                            showingSyncDiffSheet = true
                            loadSyncDiff()
                        }
                        .disabled(isSyncingAction)
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("连接状态与操作")
            }
        }
        .onAppear {
            draftConfig = syncManager.sourceConfiguration
            refreshStoredCredentialFlags()
        }
        .onChange(of: syncManager.sourceConfiguration) { _, latest in
            if draftConfig != latest {
                draftConfig = latest
                refreshStoredCredentialFlags()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AppLockManager.appDidLockNotification)) { _ in
            showingSyncDiffSheet = false
            pendingForceSyncAction = nil
        }
        .sheet(isPresented: $showingSyncDiffSheet) {
            iCloudConflictDiffSheet(
                diff: syncDiffResult,
                isLoading: isLoadingSyncDiff,
                errorMessage: syncDiffError,
                onRefresh: { loadSyncDiff() },
                onApplyStrategy: { strategy in
                    runSync(strategy: strategy)
                }
            )
            .apexTheme()
        }
        .confirmationDialog(
            pendingForceSyncAction == .overwriteCloud ? "确认用本地配置强制覆盖远端？" : "确认用远端配置强制覆盖本地？",
            isPresented: Binding(
                get: { pendingForceSyncAction != nil },
                set: { if !$0 { pendingForceSyncAction = nil } }
            ),
            presenting: pendingForceSyncAction
        ) { action in
            Button(action == .overwriteCloud ? "强制上传覆盖远端" : "强制下载覆盖本地", role: .destructive) {
                pendingForceSyncAction = nil
                runSync(strategy: action == .overwriteCloud ? .overwriteCloud : .overwriteLocal)
            }
            Button("取消", role: .cancel) {
                pendingForceSyncAction = nil
            }
        } message: { action in
            Text(
                action == .overwriteCloud
                    ? "将使用本机当前会话、片段、书签与隧道覆盖 \(syncManager.activeSourceDisplayName) 中的远端配置。"
                    : "将使用 \(syncManager.activeSourceDisplayName) 的远端配置替换本机数据，操作不可撤销。"
            )
        }
    }

    // MARK: - Master & Per-Source Switch Rows

    private var masterSwitchSubtitle: String {
        guard draftConfig.isSyncEnabled else {
            return "总开关已关闭，所有自动推送与定时同步均已暂停"
        }
        let enabledCount = draftConfig.orderedEnabledSources.count
        if enabledCount == 0 {
            return "总开关已开启，请在下方至少开启一个同步源开关"
        }
        if draftConfig.isSourceEnabled(.bitwarden) && draftConfig.bitwarden.syncCredentials {
            return "已启用 \(enabledCount) 个同步源 · 仅 Bitwarden 端到端加密同步 SSH 凭据"
        }
        return "已启用 \(enabledCount) 个同步源 · 明文密码与私钥绝不离开本机钥匙串"
    }

    private func perSourceToggleRow(_ source: SyncSourceType) -> some View {
        let isOn = draftConfig.isSourceEnabled(source)
        let isEffective = draftConfig.isSyncEnabled && isOn
        let isSelectedForEdit = draftConfig.sourceType == source
        let snapshot = syncManager.perSourceStatus[source]

        return HStack(spacing: ApexStyle.s2) {
            Image(systemName: source.iconName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isEffective ? ApexStyle.accent : ApexStyle.secondary)
                .frame(width: 24, height: 24)
                .background(
                    (isEffective ? ApexStyle.accent : ApexStyle.secondary).opacity(isEffective ? 0.12 : 0.08),
                    in: RoundedRectangle(cornerRadius: 6)
                )

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 6) {
                    Text(source.displayName)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(draftConfig.isSyncEnabled ? ApexStyle.primary : ApexStyle.secondary)
                    if let snapshot, isEffective {
                        Circle()
                            .fill(snapshot.isSuccess ? ApexStyle.success : ApexStyle.error)
                            .frame(width: 5.5, height: 5.5)
                    }
                }

                Text(perSourceSubtitle(for: source, snapshot: snapshot, isEffective: isEffective))
                    .font(.caption)
                    .foregroundStyle(ApexStyle.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: ApexStyle.s2)

            Button {
                draftConfig.sourceType = source
                connectionTestResult = nil
                applyDraftConfiguration()
            } label: {
                Text(isSelectedForEdit ? "配置中" : "配置")
                    .font(.system(size: 10.5, weight: isSelectedForEdit ? .semibold : .medium))
                    .foregroundStyle(isSelectedForEdit ? ApexStyle.accent : ApexStyle.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule().fill(isSelectedForEdit ? ApexStyle.accent.opacity(0.12) : ApexStyle.subtleSurface)
                    )
                    .overlay(
                        Capsule().stroke(
                            isSelectedForEdit ? ApexStyle.accent.opacity(0.35) : ApexStyle.border.opacity(0.65),
                            lineWidth: 0.75
                        )
                    )
            }
            .buttonStyle(.plain)
            .help("在下方查看或编辑 \(source.displayName) 参数")

            Toggle("", isOn: Binding(
                get: { draftConfig.isSourceEnabled(source) },
                set: { enabled in
                    draftConfig.setSource(source, enabled: enabled)
                    if enabled {
                        draftConfig.sourceType = source
                    }
                    applyDraftConfiguration()
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(!draftConfig.isSyncEnabled)
            .accessibilityLabel("启用 \(source.displayName) 同步")
            .accessibilityIdentifier("settings.sync.sourceToggle.\(source.rawValue)")
        }
        .opacity(draftConfig.isSyncEnabled ? 1.0 : 0.65)
    }

    private func perSourceSubtitle(for source: SyncSourceType, snapshot: SyncSourceStatusSnapshot?, isEffective: Bool) -> String {
        if let snapshot, isEffective {
            return snapshot.summary
        }
        switch source {
        case .iCloud:
            return "通过个人 macOS iCloud Drive 自动多机同步"
        case .customSFTP:
            if let sid = draftConfig.sftp.sessionId,
               let session = sessionStore.sessions.first(where: { $0.id == sid }) {
                return "\(session.name) (\(session.username)@\(session.host):\(session.port))"
            }
            let host = draftConfig.sftp.host.trimmingCharacters(in: .whitespacesAndNewlines)
            return host.isEmpty ? "未配置自定义 SFTP 服务器" : "\(host):\(draftConfig.sftp.port)"
        case .githubRepo:
            let repo = draftConfig.github.repositoryInput.trimmingCharacters(in: .whitespacesAndNewlines)
            return repo.isEmpty ? "未配置 GitHub 私有仓库" : "\(repo) (\(draftConfig.github.branch))"
        case .webdav:
            let url = draftConfig.webdav.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            return url.isEmpty ? "未配置 WebDAV 服务地址" : url
        case .bitwarden:
            let url = draftConfig.bitwarden.serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            if url.isEmpty {
                return "未配置自托管 Bitwarden / Vaultwarden 地址"
            }
            let credSuffix = draftConfig.bitwarden.syncCredentials ? " · 含 SSH 凭据" : ""
            return "\(url)\(credSuffix)"
        }
    }

    // MARK: - Source-Specific Configuration Fields

    private static let formLabelWidth: CGFloat = 104

    private var sourceFooterText: String? {
        switch draftConfig.sourceType {
        case .iCloud:
            return nil
        case .customSFTP:
            return "写入采用原子临时文件 (.tmp.<UUID>) + 0600 权限 + .bak 备份 + mv -f 替换，断网不会损坏远端数据。"
        case .githubRepo:
            return "令牌仅保存在 macOS 系统钥匙串，绝不写入偏好设置或导出文件。建议使用私有仓库并开启 Fine-grained PAT (Contents: Read & Write)。"
        case .webdav:
            return "远端强制要求 HTTPS 传输，凭据仅存于 macOS 钥匙串；支持幂等 MKCOL 自动建目录与 ETag (If-Match / HTTP 412) 并发乐观锁。坚果云与开启 2FA 的 Nextcloud 请填写应用专用密码。"
        case .bitwarden:
            return "纯原生端到端加密（支持 PBKDF2 与 Argon2id），无需安装 bw CLI；API Key、主密码仅存于本机钥匙串且 API Key 模式下主密码绝不发送至服务器。自托管 Vaultwarden / Bitwarden 请填写站点根地址。"
        }
    }

    @ViewBuilder
    private var sourceSpecificFields: some View {
        switch draftConfig.sourceType {
        case .iCloud:
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(ApexStyle.success)
                    .padding(.top, 1)
                Text("仅同步脱敏后的主机元数据、快捷命令、SFTP 书签与隧道拓扑，明文密码与私钥绝不离开本机钥匙串。")
                    .font(.caption)
                    .foregroundStyle(ApexStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)

        case .customSFTP:
            sftpFields

        case .githubRepo:
            githubFields

        case .webdav:
            webdavFields

        case .bitwarden:
            bitwardenFields
        }
    }

    @ViewBuilder
    private var sftpFields: some View {
        Picker("服务器来源", selection: Binding(
            get: { draftConfig.sftp.sessionId },
            set: { newId in
                draftConfig.sftp.sessionId = newId
                applyDraftConfiguration()
            }
        )) {
            Text("手动填写自定义服务器").tag(UUID?.none)
            if let missingID = draftConfig.sftp.sessionId,
               !sessionStore.sessions.contains(where: { !$0.isLocal && $0.id == missingID }) {
                Text("已删除的会话 (请重新选择)").tag(UUID?.some(missingID))
            }
            ForEach(sessionStore.sessions.filter { !$0.isLocal }) { session in
                Text("\(session.name) (\(session.username)@\(session.host):\(session.port))")
                    .tag(UUID?.some(session.id))
            }
        }

        if draftConfig.sftp.sessionId == nil {
            ApexFormFieldRow("主机地址", labelWidth: Self.formLabelWidth) {
                HStack(spacing: ApexStyle.s2) {
                    TextField("", text: $draftConfig.sftp.host, prompt: Text("backup.example.com"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.leading)
                        .accessibilityLabel("主机地址")
                        .onChange(of: draftConfig.sftp.host) { _, _ in applyDraftConfiguration() }

                    Text("端口")
                        .font(ApexStyle.bodyFont)
                        .foregroundStyle(ApexStyle.secondary)
                        .fixedSize()

                    TextField("", value: $draftConfig.sftp.port, format: .number.grouping(.never))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.leading)
                        .monospacedDigit()
                        .frame(width: 68)
                        .accessibilityLabel("端口")
                        .onChange(of: draftConfig.sftp.port) { _, newPort in
                            let clamped = min(65535, max(1, newPort))
                            if clamped != draftConfig.sftp.port {
                                draftConfig.sftp.port = clamped
                            }
                            applyDraftConfiguration()
                        }
                }
            }

            ApexFormFieldRow("用户名", labelWidth: Self.formLabelWidth) {
                TextField("", text: $draftConfig.sftp.username, prompt: Text("例如：root 或 backup"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .accessibilityLabel("用户名")
                    .onChange(of: draftConfig.sftp.username) { _, _ in applyDraftConfiguration() }
            }

            Picker("认证方式", selection: $draftConfig.sftp.authMode) {
                ForEach(SFTPSyncAuthMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .onChange(of: draftConfig.sftp.authMode) { _, _ in
                refreshStoredCredentialFlags()
                applyDraftConfiguration()
            }

            if draftConfig.sftp.authMode == .privateKey {
                ApexFormFieldRow("私钥路径", labelWidth: Self.formLabelWidth) {
                    TextField("", text: $draftConfig.sftp.privateKeyPath, prompt: Text("~/.ssh/id_ed25519"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.leading)
                        .font(.system(.body, design: .monospaced))
                        .accessibilityLabel("私钥路径")
                        .onChange(of: draftConfig.sftp.privateKeyPath) { _, _ in applyDraftConfiguration() }
                }
            }

            if draftConfig.sftp.authMode == .password || draftConfig.sftp.authMode == .privateKey {
                let isPassphrase = draftConfig.sftp.authMode == .privateKey
                let refKey = isPassphrase ? draftConfig.sftp.keychainPassphraseRef : draftConfig.sftp.keychainPasswordRef
                ApexFormFieldRow(isPassphrase ? "私钥口令" : "登录密码", labelWidth: Self.formLabelWidth) {
                    HStack(spacing: ApexStyle.s2) {
                        SecureField(
                            "",
                            text: $sftpSecretInput,
                            prompt: Text(
                                hasStoredSFTPSecret
                                    ? (isPassphrase ? "已在钥匙串保存口令（输入新值以更新）" : "已在钥匙串保存密码（输入新值以更新）")
                                    : (isPassphrase ? "私钥口令（可选，仅存钥匙串）" : "SSH 登录密码（仅存钥匙串）")
                            )
                        )
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.leading)
                        .accessibilityLabel(isPassphrase ? "私钥口令" : "SSH 登录密码")

                        ApexActionButton("保存至钥匙串", icon: "key.fill", tint: ApexStyle.accent, size: .small) {
                            saveCredential(secret: sftpSecretInput, key: refKey) {
                                sftpSecretInput = ""
                                refreshStoredCredentialFlags()
                            }
                        }
                        .disabled(sftpSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        if hasStoredSFTPSecret {
                            ApexActionButton("清除", icon: "trash", tint: ApexStyle.error, size: .small) {
                                deleteCredential(key: refKey) {
                                    refreshStoredCredentialFlags()
                                }
                            }
                        }
                    }
                }
            }
        }

        ApexFormFieldRow("远端路径", labelWidth: Self.formLabelWidth) {
            TextField("", text: $draftConfig.sftp.remotePath, prompt: Text("~/.aetherterm/cloud_vault.json"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .font(.system(.body, design: .monospaced))
                .accessibilityLabel("远端同步文件路径")
                .onChange(of: draftConfig.sftp.remotePath) { _, _ in applyDraftConfiguration() }
        }
    }

    @ViewBuilder
    private var githubFields: some View {
        ApexFormFieldRow("仓库地址", labelWidth: Self.formLabelWidth) {
            TextField("", text: $draftConfig.github.repositoryInput, prompt: Text(verbatim: "owner/repo 或 https://github.com/owner/repo"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .font(.system(.body, design: .monospaced))
                .accessibilityLabel("仓库地址")
                .onChange(of: draftConfig.github.repositoryInput) { _, _ in applyDraftConfiguration() }
        }

        ApexFormFieldRow("分支名称", labelWidth: Self.formLabelWidth) {
            HStack(spacing: ApexStyle.s2) {
                TextField("", text: $draftConfig.github.branch, prompt: Text("main"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 140)
                    .accessibilityLabel("分支名称")
                    .onChange(of: draftConfig.github.branch) { _, _ in applyDraftConfiguration() }

                Text("文件路径")
                    .font(ApexStyle.bodyFont)
                    .foregroundStyle(ApexStyle.secondary)
                    .fixedSize()

                TextField("", text: $draftConfig.github.filePath, prompt: Text("aetherterm/cloud_vault.json"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .font(.system(.body, design: .monospaced))
                    .accessibilityLabel("仓库文件路径")
                    .onChange(of: draftConfig.github.filePath) { _, _ in applyDraftConfiguration() }
            }
        }

        ApexFormFieldRow("访问令牌", labelWidth: Self.formLabelWidth) {
            HStack(spacing: ApexStyle.s2) {
                SecureField(
                    "",
                    text: $githubTokenInput,
                    prompt: Text(
                        hasStoredGitHubToken
                            ? "已安全存于钥匙串（输入新令牌可覆盖）"
                            : "Fine-grained PAT（需 Contents 读写权限）"
                    )
                )
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .accessibilityLabel("GitHub Personal Access Token")

                ApexActionButton("保存令牌", icon: "key.fill", tint: ApexStyle.accent, size: .small) {
                    saveCredential(secret: githubTokenInput, key: draftConfig.github.keychainTokenRef) {
                        githubTokenInput = ""
                        refreshStoredCredentialFlags()
                    }
                }
                .disabled(githubTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if hasStoredGitHubToken {
                    ApexActionButton("清除", icon: "trash", tint: ApexStyle.error, size: .small) {
                        deleteCredential(key: draftConfig.github.keychainTokenRef) {
                            refreshStoredCredentialFlags()
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var webdavFields: some View {
        ApexFormFieldRow("服务地址", labelWidth: Self.formLabelWidth, alignment: .top) {
            VStack(alignment: .leading, spacing: ApexStyle.sCompact) {
                TextField("", text: $draftConfig.webdav.baseURLString, prompt: Text(verbatim: "https://dav.jianguoyun.com/dav/"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .font(.system(.body, design: .monospaced))
                    .accessibilityLabel("WebDAV 服务地址")
                    .onChange(of: draftConfig.webdav.baseURLString) { _, _ in applyDraftConfiguration() }

                HStack(spacing: 6) {
                    Text("常用模板")
                        .font(.caption)
                        .foregroundStyle(ApexStyle.secondary)

                    webdavTemplateButton("坚果云") {
                        draftConfig.webdav.baseURLString = "https://dav.jianguoyun.com/dav/"
                        draftConfig.webdav.authMode = .basic
                        refreshStoredCredentialFlags()
                        applyDraftConfiguration()
                    }

                    webdavTemplateButton("Nextcloud / ownCloud") {
                        let userPlaceholder = draftConfig.webdav.username.trimmingCharacters(in: .whitespacesAndNewlines)
                        let userSegment = userPlaceholder.isEmpty ? "ops" : userPlaceholder
                        draftConfig.webdav.baseURLString = "https://dav.example.com/remote.php/dav/files/\(userSegment)/"
                        applyDraftConfiguration()
                    }

                    webdavTemplateButton("群晖 / 自建 HTTPS") {
                        draftConfig.webdav.baseURLString = "https://dav.example.com:5006/webdav/"
                        applyDraftConfiguration()
                    }
                }
            }
        }

        Picker("认证方式", selection: $draftConfig.webdav.authMode) {
            ForEach(WebDAVAuthMode.allCases) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        .onChange(of: draftConfig.webdav.authMode) { _, _ in
            webdavSecretInput = ""
            refreshStoredCredentialFlags()
            applyDraftConfiguration()
        }

        if draftConfig.webdav.authMode == .basic {
            ApexFormFieldRow("用户名 / 邮箱", labelWidth: Self.formLabelWidth) {
                TextField("", text: $draftConfig.webdav.username, prompt: Text("WebDAV 登录账号或邮箱"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .accessibilityLabel("WebDAV 用户名 / 邮箱")
                    .onChange(of: draftConfig.webdav.username) { _, _ in applyDraftConfiguration() }
            }
        }

        let isBasic = draftConfig.webdav.authMode == .basic
        let refKey = draftConfig.webdav.activeKeychainRef
        ApexFormFieldRow(isBasic ? "应用密码" : "访问令牌", labelWidth: Self.formLabelWidth) {
            HStack(spacing: ApexStyle.s2) {
                SecureField(
                    "",
                    text: $webdavSecretInput,
                    prompt: Text(
                        hasStoredWebDAVSecret
                            ? (isBasic ? "应用密码已存于钥匙串（输入新值可覆盖）" : "Bearer 令牌已存于钥匙串（输入新值可覆盖）")
                            : (isBasic ? "应用专用密码 / WebDAV 密码（仅存钥匙串）" : "WebDAV Bearer 访问令牌（仅存钥匙串）")
                    )
                )
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .accessibilityLabel(isBasic ? "应用专用密码" : "WebDAV 访问令牌")

                ApexActionButton(isBasic ? "保存密码" : "保存令牌", icon: "key.fill", tint: ApexStyle.accent, size: .small) {
                    saveCredential(secret: webdavSecretInput, key: refKey) {
                        webdavSecretInput = ""
                        refreshStoredCredentialFlags()
                    }
                }
                .disabled(webdavSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if hasStoredWebDAVSecret {
                    ApexActionButton("清除", icon: "trash", tint: ApexStyle.error, size: .small) {
                        deleteCredential(key: refKey) {
                            refreshStoredCredentialFlags()
                        }
                    }
                }
            }
        }

        ApexFormFieldRow("远端路径", labelWidth: Self.formLabelWidth) {
            TextField("", text: $draftConfig.webdav.remoteFilePath, prompt: Text("AetherTerm/cloud_vault.json"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .font(.system(.body, design: .monospaced))
                .accessibilityLabel("远端相对文件路径")
                .onChange(of: draftConfig.webdav.remoteFilePath) { _, _ in applyDraftConfiguration() }
        }

        Toggle("更新前写入 .bak 备份", isOn: $draftConfig.webdav.writeBackupCopy)
            .onChange(of: draftConfig.webdav.writeBackupCopy) { _, _ in applyDraftConfiguration() }
    }

    @ViewBuilder
    private var bitwardenFields: some View {
        ApexFormFieldRow("服务地址", labelWidth: Self.formLabelWidth, alignment: .top) {
            VStack(alignment: .leading, spacing: 6) {
                TextField("", text: $draftConfig.bitwarden.serverURLString, prompt: Text(verbatim: "https://vault.example.com"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .font(.system(.body, design: .monospaced))
                    .accessibilityLabel("Bitwarden 服务地址")
                    .accessibilityIdentifier("settings.sync.bitwarden.serverURL")
                    .onChange(of: draftConfig.bitwarden.serverURLString) { _, _ in applyDraftConfiguration() }

                HStack(spacing: 6) {
                    Text("常用模板:")
                        .font(.system(size: 10.5))
                        .foregroundStyle(ApexStyle.secondary)

                    webdavTemplateButton("自建 Vaultwarden") {
                        draftConfig.bitwarden.serverURLString = "https://vault.example.com"
                        draftConfig.bitwarden.authMode = .apiKey
                        applyDraftConfiguration()
                    }
                    webdavTemplateButton("Bitwarden 美区") {
                        draftConfig.bitwarden.serverURLString = "https://vault.bitwarden.com"
                        applyDraftConfiguration()
                    }
                    webdavTemplateButton("Bitwarden 欧区") {
                        draftConfig.bitwarden.serverURLString = "https://vault.bitwarden.eu"
                        applyDraftConfiguration()
                    }
                }
            }
        }

        ApexFormFieldRow("账号邮箱", labelWidth: Self.formLabelWidth) {
            TextField("", text: $draftConfig.bitwarden.email, prompt: Text(verbatim: "you@example.com"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .accessibilityLabel("Bitwarden 账号邮箱")
                .accessibilityIdentifier("settings.sync.bitwarden.email")
                .onChange(of: draftConfig.bitwarden.email) { _, _ in applyDraftConfiguration() }
        }

        Picker("认证方式", selection: $draftConfig.bitwarden.authMode) {
            ForEach(BitwardenAuthMode.allCases) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        .onChange(of: draftConfig.bitwarden.authMode) { _, _ in
            refreshStoredCredentialFlags()
            applyDraftConfiguration()
        }

        if draftConfig.bitwarden.authMode == .apiKey {
            ApexFormFieldRow("Client ID", labelWidth: Self.formLabelWidth) {
                HStack(spacing: ApexStyle.s2) {
                    SecureField(
                        "",
                        text: $bitwardenClientIdInput,
                        prompt: Text(
                            hasStoredBitwardenClientId
                                ? "Client ID 已存于钥匙串（输入新值可覆盖）"
                                : "user.xxxxxxxx-xxxx-...（个人 API Key）"
                        )
                    )
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .accessibilityLabel("Bitwarden Client ID")

                    ApexActionButton("保存", icon: "key.fill", tint: ApexStyle.accent, size: .small) {
                        saveCredential(secret: bitwardenClientIdInput, key: draftConfig.bitwarden.keychainClientIdRef) {
                            bitwardenClientIdInput = ""
                            refreshStoredCredentialFlags()
                        }
                    }
                    .disabled(bitwardenClientIdInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if hasStoredBitwardenClientId {
                        ApexActionButton("清除", icon: "trash", tint: ApexStyle.error, size: .small) {
                            deleteCredential(key: draftConfig.bitwarden.keychainClientIdRef) {
                                refreshStoredCredentialFlags()
                            }
                        }
                    }
                }
            }

            ApexFormFieldRow("Client Secret", labelWidth: Self.formLabelWidth) {
                HStack(spacing: ApexStyle.s2) {
                    SecureField(
                        "",
                        text: $bitwardenClientSecretInput,
                        prompt: Text(
                            hasStoredBitwardenClientSecret
                                ? "Client Secret 已存于钥匙串（输入新值可覆盖）"
                                : "个人 API Key 的 client_secret（仅存钥匙串）"
                        )
                    )
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .accessibilityLabel("Bitwarden Client Secret")

                    ApexActionButton("保存", icon: "key.fill", tint: ApexStyle.accent, size: .small) {
                        saveCredential(secret: bitwardenClientSecretInput, key: draftConfig.bitwarden.keychainClientSecretRef) {
                            bitwardenClientSecretInput = ""
                            refreshStoredCredentialFlags()
                        }
                    }
                    .disabled(bitwardenClientSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if hasStoredBitwardenClientSecret {
                        ApexActionButton("清除", icon: "trash", tint: ApexStyle.error, size: .small) {
                            deleteCredential(key: draftConfig.bitwarden.keychainClientSecretRef) {
                                refreshStoredCredentialFlags()
                            }
                        }
                    }
                }
            }
        }

        ApexFormFieldRow("主密码", labelWidth: Self.formLabelWidth) {
            HStack(spacing: ApexStyle.s2) {
                SecureField(
                    "",
                    text: $bitwardenMasterPasswordInput,
                    prompt: Text(
                        hasStoredBitwardenMasterPassword
                            ? "主密码已存于钥匙串（用于本地解密保险库）"
                            : "Bitwarden 主密码（仅存本机钥匙串）"
                    )
                )
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .accessibilityLabel("Bitwarden 主密码")

                ApexActionButton("保存主密码", icon: "lock.fill", tint: ApexStyle.accent, size: .small) {
                    saveCredential(secret: bitwardenMasterPasswordInput, key: draftConfig.bitwarden.keychainMasterPasswordRef) {
                        bitwardenMasterPasswordInput = ""
                        refreshStoredCredentialFlags()
                    }
                }
                .disabled(bitwardenMasterPasswordInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if hasStoredBitwardenMasterPassword {
                    ApexActionButton("清除", icon: "trash", tint: ApexStyle.error, size: .small) {
                        deleteCredential(key: draftConfig.bitwarden.keychainMasterPasswordRef) {
                            refreshStoredCredentialFlags()
                        }
                    }
                }
            }
        }

        if draftConfig.bitwarden.authMode == .masterPassword {
            ApexFormFieldRow("TOTP 动态码", labelWidth: Self.formLabelWidth) {
                TextField("", text: $bitwardenTOTPInput, prompt: Text("如开启 2FA 请填 6 位验证码（仅内存使用不落盘）"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .font(.system(.body, design: .monospaced))
                    .accessibilityLabel("Bitwarden TOTP 动态码")
                    .onChange(of: bitwardenTOTPInput) { _, newValue in
                        syncManager.transientBitwardenTOTP = newValue
                    }
            }
        }

        ApexFormFieldRow("安全笔记名称", labelWidth: Self.formLabelWidth) {
            HStack(spacing: ApexStyle.s2) {
                TextField("", text: $draftConfig.bitwarden.itemName, prompt: Text(BitwardenSyncConfig.defaultItemName))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .accessibilityLabel("Bitwarden 安全笔记名称")
                    .onChange(of: draftConfig.bitwarden.itemName) { _, _ in applyDraftConfiguration() }

                Text("文件夹")
                    .font(ApexStyle.bodyFont)
                    .foregroundStyle(ApexStyle.secondary)
                    .fixedSize()

                TextField("", text: $draftConfig.bitwarden.folderName, prompt: Text(BitwardenSyncConfig.defaultFolderName))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .frame(width: 132)
                    .accessibilityLabel("Bitwarden 文件夹")
                    .onChange(of: draftConfig.bitwarden.folderName) { _, _ in applyDraftConfiguration() }
            }
        }

        VStack(alignment: .leading, spacing: 4) {
            Toggle("同时端到端加密同步 SSH 密码与密钥保险库", isOn: $draftConfig.bitwarden.syncCredentials)
                .accessibilityIdentifier("settings.sync.bitwarden.syncCredentials")
                .onChange(of: draftConfig.bitwarden.syncCredentials) { _, _ in applyDraftConfiguration() }
            Text("开启后，SSH 登录密码、私钥口令与密钥保险库私钥将分别加密存入 Bitwarden 独立条目（绝不写入 iCloud / SFTP / GitHub / WebDAV）。")
                .font(.caption)
                .foregroundStyle(ApexStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func webdavTemplateButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(ApexStyle.primary.opacity(0.85))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(ApexStyle.subtleSurface, in: Capsule())
                .overlay(
                    Capsule()
                        .stroke(ApexStyle.border.opacity(0.75), lineWidth: 0.75)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Status & Feedback Subviews

    private var statusSummaryBar: some View {
        HStack(spacing: 8) {
            if case .syncing = syncManager.syncStatus {
                ApexMiniSpinner(size: 10, lineWidth: 1.5, tint: ApexStyle.accent)
            } else {
                Circle()
                    .fill(statusIndicatorColor)
                    .frame(width: 8, height: 8)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(statusDescription)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(ApexStyle.primary)
                if let summary = syncManager.lastSyncSummary {
                    Text("\(syncManager.activeSourceDisplayName) · \(summary)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(ApexStyle.secondary)
                }
            }

            Spacer()

            if let date = syncManager.lastSyncDate {
                Text("上次同步: \(Self.dateFormatter.string(from: date))")
                    .font(.system(size: 10.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(ApexStyle.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
        .overlay(
            RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                .stroke(ApexStyle.border.opacity(0.6), lineWidth: 0.75)
        )
    }

    private func connectionTestResultBanner(_ result: SyncConnectionTestResult) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: result.isSuccess ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .font(.system(size: 12))
                .foregroundStyle(result.isSuccess ? ApexStyle.success : ApexStyle.error)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(result.message)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(result.isSuccess ? ApexStyle.success : ApexStyle.error)
                    if let latency = result.latencyMs {
                        Text("\(latency) ms")
                            .font(.system(size: 10, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(ApexStyle.secondary)
                    }
                }
                if let detail = result.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(ApexStyle.secondary)
                }
            }
        }
        .padding(ApexStyle.s2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            (result.isSuccess ? ApexStyle.success : ApexStyle.error).opacity(0.08),
            in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
        )
        .overlay(
            RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                .stroke((result.isSuccess ? ApexStyle.success : ApexStyle.error).opacity(0.3), lineWidth: 0.75)
        )
    }

    private var statusIndicatorColor: Color {
        if !draftConfig.isSyncEnabled { return ApexStyle.secondary.opacity(0.55) }
        if !draftConfig.hasAnyActiveSource { return ApexStyle.warning }
        if syncManager.hasConflict { return ApexStyle.warning }
        switch syncManager.syncStatus {
        case .idle: return ApexStyle.secondary.opacity(0.7)
        case .syncing: return ApexStyle.accent
        case .success: return ApexStyle.success
        case .unavailable: return ApexStyle.warning
        case .error: return ApexStyle.error
        }
    }

    private var statusDescription: String {
        if !draftConfig.isSyncEnabled {
            return "云端同步总开关已关闭"
        }
        if !draftConfig.hasAnyActiveSource {
            return "尚未启用任何同步源 · 请在上方开启至少一个同步源开关"
        }
        switch syncManager.syncStatus {
        case .idle:
            return "就绪 · 当前源：\(syncManager.activeSourceDisplayName)"
        case .syncing(let step):
            return step
        case .success(_, let count):
            return "同步成功 · 当前管理 \(count) 个会话配置"
        case .unavailable(let reason):
            return reason
        case .error(let msg):
            return "同步异常：\(msg)"
        }
    }

    // MARK: - Actions

    private func applyDraftConfiguration() {
        var updated = draftConfig
        updated.syncInterval = syncManager.syncInterval
        updated.pushOnChangeEnabled = syncManager.pushOnChangeEnabled
        syncManager.updateSourceConfiguration(updated)
    }

    private func refreshStoredCredentialFlags() {
        let ghTok = (try? credentialStore.readSecret(forKey: draftConfig.github.keychainTokenRef)) ?? ""
        hasStoredGitHubToken = !ghTok.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let sftpRef = draftConfig.sftp.authMode == .privateKey
            ? draftConfig.sftp.keychainPassphraseRef
            : draftConfig.sftp.keychainPasswordRef
        let sftpSec = (try? credentialStore.readSecret(forKey: sftpRef)) ?? ""
        hasStoredSFTPSecret = !sftpSec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let webdavSec = (try? credentialStore.readWebDAVSecret(for: draftConfig.webdav)) ?? ""
        hasStoredWebDAVSecret = !webdavSec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let bwCid = (try? credentialStore.readBitwardenClientId(for: draftConfig.bitwarden)) ?? ""
        hasStoredBitwardenClientId = !bwCid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let bwCSec = (try? credentialStore.readBitwardenClientSecret(for: draftConfig.bitwarden)) ?? ""
        hasStoredBitwardenClientSecret = !bwCSec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let bwMaster = (try? credentialStore.readBitwardenMasterPassword(for: draftConfig.bitwarden)) ?? ""
        hasStoredBitwardenMasterPassword = !bwMaster.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func saveCredential(secret: String, key: String, onSuccess: () -> Void) {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try credentialStore.saveSecret(trimmed, forKey: key)
            feedbackBanner = (false, "凭据已安全保存至 macOS 钥匙串")
            onSuccess()
        } catch {
            feedbackBanner = (true, "保存至钥匙串失败：\(error.localizedDescription)")
        }
    }

    private func deleteCredential(key: String, onSuccess: () -> Void) {
        do {
            try credentialStore.deleteSecret(forKey: key)
            feedbackBanner = (false, "已从钥匙串清除同步凭据")
            onSuccess()
        } catch {
            feedbackBanner = (true, "清除凭据失败：\(error.localizedDescription)")
        }
    }

    private func runConnectionTest() {
        applyDraftConfiguration()
        isTestingConnection = true
        connectionTestResult = nil
        Task {
            let result = await syncManager.testActiveSourceConnection()
            await MainActor.run {
                connectionTestResult = result
                isTestingConnection = false
            }
        }
    }

    private func runSync(strategy: iCloudConflictStrategy?) {
        applyDraftConfiguration()
        isSyncingAction = true
        feedbackBanner = nil
        Task {
            do {
                let res: iCloudSyncResult
                if let strategy {
                    res = try await syncManager.syncNow(withTemporaryStrategy: strategy)
                } else {
                    res = try await syncManager.syncNow()
                }
                await MainActor.run {
                    isSyncingAction = false
                    feedbackBanner = (false, res.message)
                }
            } catch {
                await MainActor.run {
                    isSyncingAction = false
                    feedbackBanner = (true, error.localizedDescription)
                }
            }
        }
    }

    private func loadSyncDiff() {
        applyDraftConfiguration()
        isLoadingSyncDiff = true
        syncDiffError = nil
        Task {
            do {
                let diff = try await syncManager.previewDiff()
                await MainActor.run {
                    syncDiffResult = diff
                    isLoadingSyncDiff = false
                }
            } catch {
                await MainActor.run {
                    syncDiffResult = nil
                    syncDiffError = error.localizedDescription
                    isLoadingSyncDiff = false
                }
            }
        }
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()
}
