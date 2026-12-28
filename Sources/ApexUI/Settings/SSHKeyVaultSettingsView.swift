import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ApexCore

/// Centralized SSH Key Vault Manager view for Settings
public struct SSHKeyVaultSettingsView: View {
    private enum SecuritySubTab: Int, CaseIterable {
        case keyVault = 0
        case knownHosts = 1
    }

    @ObservedObject private var themeSettings = AppSettings.shared
    @ObservedObject private var vaultManager = SSHKeyVaultManager.shared
    @ObservedObject private var knownHostsManager = KnownHostsManager.shared
    @ObservedObject private var lockManager = AppLockManager.shared

    private enum PrivateKeyAccessAction {
        case reveal
        case copy
        case export

        var authReason: String {
            switch self {
            case .reveal: return "验证身份以查看 SSH 私钥内容"
            case .copy: return "验证身份以复制 SSH 私钥到剪贴板"
            case .export: return "验证身份以导出 SSH 私钥文件"
            }
        }
    }

    private struct RevealedPrivateKeyPayload: Identifiable {
        let id = UUID()
        let key: SSHKeyIdentity
        let privateKeyPEM: String
    }

    @State private var selectedSubTab: SecuritySubTab = .keyVault
    @State private var showingImportSheet: Bool = false
    @State private var showingDeploySheet: Bool = false
    @State private var selectedKeyForDeploy: SSHKeyIdentity?
    @State private var keyToDelete: SSHKeyIdentity?
    @State private var showingDeleteAlert: Bool = false
    @State private var revealedPrivateKey: RevealedPrivateKeyPayload?
    @State private var isAuthorizingPrivateKeyAccess: Bool = false
    @State private var toastMessage: String?
    @State private var toastToken = UUID()
    
    // Import Form State
    @State private var importName: String = ""
    @State private var importPrivateKey: String = ""
    @State private var importPublicKey: String = ""
    @State private var importPassphrase: String = ""
    @State private var importError: String?
    
    // Deploy Form State
    @State private var deployHost: String = ""
    @State private var deployUser: String = "root"
    @State private var deployPort: String = "22"
    @State private var generatedDeployCommand: String = ""

    // Encrypted Vault Backup (.aetherkeyvault) State
    @State private var showingBackupExportSheet: Bool = false
    @State private var backupExportPassphrase: String = ""
    @State private var backupExportConfirm: String = ""
    @State private var showBackupPassphrase: Bool = false
    @State private var backupExportPassphraseCopiedHint: String?
    @State private var backupExportError: String?
    @State private var isAuthorizingBackupAction: Bool = false
    @State private var isExportingBackup: Bool = false

    @State private var showingBackupRestoreSheet: Bool = false
    @State private var pendingRestoreData: Data?
    @State private var pendingRestoreHeader: AetherKeyVaultBackupEnvelope?
    @State private var backupRestorePassphrase: String = ""
    @State private var backupRestoreError: String?
    @State private var isRestoringBackup: Bool = false
    
    public init() {}
    
    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(spacing: ApexStyle.s3) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(selectedSubTab == .keyVault ? "SSH 密钥保险库 (Key Vault)" : "已知主机指纹 (known_hosts)")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(ApexStyle.primary)
                    Text(selectedSubTab == .keyVault ? "集中管理 SSH 密钥对，私钥采用 macOS 官方 Keychain 安全加密隔离" : "可视化审查 \(knownHostsManager.displayPath) 信任库、SHA-256 指纹与主机重装公钥冲突")
                        .font(.system(size: 11))
                        .foregroundColor(ApexStyle.secondary)
                }
                
                Spacer(minLength: ApexStyle.s2)
                
                Picker("", selection: $selectedSubTab) {
                    Text("SSH 密钥 (\(vaultManager.keys.count))")
                        .monospacedDigit()
                        .tag(SecuritySubTab.keyVault)
                    Text("主机指纹 (\(knownHostsManager.entries.count))")
                        .monospacedDigit()
                        .tag(SecuritySubTab.knownHosts)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                
                // Reserve trailing slot width so switching to known_hosts does not shift the segmented Picker.
                HStack(spacing: ApexStyle.sCompact) {
                    Menu {
                        Button {
                            beginEncryptedBackupExport()
                        } label: {
                            Label("导出加密备份 (.aetherkeyvault)", systemImage: "lock.doc")
                        }
                        .disabled(vaultManager.keys.isEmpty || isAuthorizingBackupAction)

                        Button {
                            beginEncryptedBackupRestore()
                        } label: {
                            Label("恢复密钥库备份...", systemImage: "arrow.down.doc")
                        }
                        .disabled(isAuthorizingBackupAction)
                    } label: {
                        ApexMenuTrigger(
                            icon: "externaldrive.badge.checkmark",
                            label: "密钥库加密备份与恢复",
                            size: 26,
                            iconSize: 12,
                            tint: ApexStyle.secondary
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("导出或恢复口令加密的 .aetherkeyvault 密钥库备份")
                    .accessibilityLabel("密钥库加密备份与恢复")

                    ApexActionButton("导入密钥", icon: "plus", tint: ApexStyle.accent, size: .small, isProminent: true) {
                        importName = ""
                        importPrivateKey = ""
                        importPublicKey = ""
                        importPassphrase = ""
                        importError = nil
                        showingImportSheet = true
                    }
                }
                .opacity(selectedSubTab == .keyVault ? 1 : 0)
                .allowsHitTesting(selectedSubTab == .keyVault)
                .accessibilityHidden(selectedSubTab != .keyVault)
            }
            
            Divider()
            
            if selectedSubTab == .knownHosts {
                KnownHostsSettingsView()
            } else {
                // Key List
                if vaultManager.keys.isEmpty {
                    emptyVaultPlaceholder
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(vaultManager.keys) { key in
                                keyRow(key)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            
            if let toast = toastMessage {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(ApexStyle.success)
                    Text(toast)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(ApexStyle.primary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: 6))
                .transition(.opacity)
            }
        }
        .padding(ApexStyle.s4)
        .sheet(isPresented: $showingImportSheet) {
            importKeySheet
                .apexTheme()
        }
        .sheet(isPresented: $showingDeploySheet) {
            deployKeySheet
                .apexTheme()
        }
        .sheet(item: $revealedPrivateKey) { payload in
            privateKeyRevealSheet(payload)
                .apexTheme()
        }
        .sheet(isPresented: $showingBackupExportSheet) {
            vaultBackupExportSheet
                .apexTheme()
        }
        .sheet(isPresented: $showingBackupRestoreSheet) {
            vaultBackupRestoreSheet
                .apexTheme()
        }
        .onChange(of: lockManager.isLocked) { _, isLocked in
            if isLocked {
                revealedPrivateKey = nil
                showingImportSheet = false
                showingDeploySheet = false
                showingBackupExportSheet = false
                showingBackupRestoreSheet = false
                backupExportPassphrase = ""
                backupExportConfirm = ""
                backupRestorePassphrase = ""
                pendingRestoreData = nil
                pendingRestoreHeader = nil
            }
        }
        .alert("确认删除密钥", isPresented: $showingDeleteAlert, presenting: keyToDelete) { key in
            Button("删除", role: .destructive) {
                vaultManager.deleteKey(id: key.id)
                showToast("已从保险库和钥匙串中永久删除密钥")
            }
            Button("取消", role: .cancel) {}
        } message: { key in
            Text("确定要删除密钥「\(key.name)」吗？该操作同时将私钥从 macOS 钥匙串中清除，不可恢复。")
        }
    }
    
    // MARK: - Key Row
    private func keyRow(_ key: SSHKeyIdentity) -> some View {
        HStack(spacing: 12) {
            Image(systemName: key.algorithm == .ed25519 ? "key.fill" : "key")
                .font(.system(size: 16))
                .foregroundColor(key.algorithm == .ed25519 ? ApexStyle.accent : ApexStyle.secondary)
                .frame(width: 28, height: 28)
                .background(ApexStyle.surface, in: RoundedRectangle(cornerRadius: 6))
            
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(key.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(ApexStyle.primary)
                        .lineLimit(1)
                    
                    // Algorithm badge
                    Text(key.algorithm.rawValue)
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundColor(key.algorithm == .ed25519 ? ApexStyle.success : ApexStyle.secondary)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background((key.algorithm == .ed25519 ? ApexStyle.success : ApexStyle.secondary).opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                    
                    if key.hasPassphrase {
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 10))
                            .foregroundColor(ApexStyle.accent)
                            .help("带口令保护 (Passphrase-Protected)")
                            .accessibilityLabel("带口令保护")
                    }
                }
                
                Text(key.fingerprintSHA256)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(ApexStyle.secondary)
                    .lineLimit(1)
            }
            
            Spacer()
            
            // Actions
            HStack(spacing: 8) {
                ApexActionButton("复制公钥", icon: "doc.on.doc", tint: ApexStyle.accent) {
                    copyPublicKey(key)
                }
                .help("复制 OpenSSH 公钥到剪贴板")
                
                ApexActionButton("一键部署", icon: "arrow.up.forward.app", tint: ApexStyle.accent) {
                    selectedKeyForDeploy = key
                    generatedDeployCommand = key.generateDeployCommand()
                    showingDeploySheet = true
                }
                .help("一键免密分发公钥到远程服务器 (ssh-copy-id)")

                Menu {
                    Button {
                        performPrivateKeyAction(for: key, action: .reveal)
                    } label: {
                        Label("查看私钥 (PEM)...", systemImage: "eye")
                    }
                    Button {
                        performPrivateKeyAction(for: key, action: .copy)
                    } label: {
                        Label("复制私钥到剪贴板", systemImage: "doc.on.doc")
                    }
                    Button {
                        performPrivateKeyAction(for: key, action: .export)
                    } label: {
                        Label("导出私钥文件 (.pem)...", systemImage: "square.and.arrow.up")
                    }
                } label: {
                    ApexMenuTrigger(icon: "key.viewfinder", label: "查看或导出私钥", size: 24, iconSize: 11)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(isAuthorizingPrivateKeyAccess)
                .accessibilityLabel("查看或导出私钥")
                .help("查看、复制或导出私钥（受 Touch ID / 密码保护）")
                
                ApexIconButton(
                    icon: "trash",
                    label: "删除密钥",
                    size: 24,
                    iconSize: 11
                ) {
                    keyToDelete = key
                    showingDeleteAlert = true
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.cardRadius))
        .overlay {
            RoundedRectangle(cornerRadius: ApexStyle.cardRadius)
                .stroke(ApexStyle.border, lineWidth: 1)
        }
    }
    
    // MARK: - Empty Placeholder
    private var emptyVaultPlaceholder: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "key.viewfinder")
                .font(.system(size: 32))
                .foregroundColor(ApexStyle.secondary.opacity(0.5))
            Text("尚未导入任何 SSH 密钥")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(ApexStyle.secondary)
            Text("点击右上角「导入密钥」收纳您的 Ed25519 或 RSA 密钥对")
                .font(.system(size: 11))
                .foregroundColor(ApexStyle.secondary.opacity(0.8))
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    
    // MARK: - Import Sheet
    private var importKeySheet: some View {
        SSHKeyImportSheetView(
            name: $importName,
            privateKey: $importPrivateKey,
            publicKey: $importPublicKey,
            passphrase: $importPassphrase,
            errorMessage: importError,
            onCancel: { showingImportSheet = false },
            onSubmit: { doImportKey() }
        )
    }
    
    // MARK: - Deploy Sheet
    private var deployKeySheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("一键免密公钥分发 (ssh-copy-id)")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(ApexStyle.primary)
            
            if let key = selectedKeyForDeploy {
                Text("将密钥「\(key.name)」追加到远程主机的 ~/.ssh/authorized_keys")
                    .font(.system(size: 11))
                    .foregroundColor(ApexStyle.secondary)
                
                VStack(alignment: .leading, spacing: 6) {
                    Text("自动生成的部署命令 (已设置 0700/0600 严格权限):")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(ApexStyle.primary)
                    
                    ScrollView {
                        Text(generatedDeployCommand)
                            .font(.system(size: 10.5, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .textSelection(.enabled)
                    }
                    .frame(minHeight: 80, maxHeight: 160)
                    .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
                    .overlay(
                        RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                            .stroke(ApexStyle.border, lineWidth: 1)
                    )
                }
            }
            
            HStack(spacing: ApexStyle.s2) {
                Spacer()
                
                ApexActionButton("完成", tint: ApexStyle.secondary, size: .regular) {
                    showingDeploySheet = false
                }
                .keyboardShortcut(.cancelAction)
                
                ApexActionButton("复制部署命令", icon: "doc.on.doc", tint: ApexStyle.accent, size: .regular, isProminent: true) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(generatedDeployCommand, forType: .string)
                    showingDeploySheet = false
                    showToast("已复制免密部署指令到剪贴板")
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(ApexStyle.s5)
        .frame(width: 520)
        .frame(minHeight: 240, maxHeight: 380)
        .onExitCommand {
            showingDeploySheet = false
        }
    }
    
    private func privateKeyRevealSheet(_ payload: RevealedPrivateKeyPayload) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: ApexStyle.s2) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 16))
                    .foregroundColor(ApexStyle.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("私钥内容 · \(payload.key.name)")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(ApexStyle.primary)
                    Text("\(payload.key.algorithm.rawValue) · \(payload.key.fingerprintSHA256)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(ApexStyle.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }

            ScrollView {
                Text(payload.privateKeyPEM)
                    .font(.system(size: 10.5, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .textSelection(.enabled)
            }
            .frame(minHeight: 160, maxHeight: 260)
            .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
            .overlay(
                RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                    .stroke(ApexStyle.border, lineWidth: 1)
            )

            HStack(spacing: ApexStyle.s2) {
                ApexActionButton("导出 .pem 文件...", icon: "square.and.arrow.up", tint: ApexStyle.secondary, size: .regular) {
                    exportPrivateKeyPEM(payload.privateKeyPEM, keyName: payload.key.name)
                }

                ApexActionButton("复制私钥", icon: "doc.on.doc", tint: ApexStyle.accent, size: .regular) {
                    SensitivePasteboardHelper.shared.copySecret(payload.privateKeyPEM)
                    showToast("已复制私钥到剪贴板 (\(payload.key.algorithm.rawValue))")
                }

                Spacer()

                ApexActionButton("关闭", tint: ApexStyle.accent, size: .regular, isProminent: true) {
                    revealedPrivateKey = nil
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(ApexStyle.s5)
        .frame(width: 540)
        .frame(minHeight: 300, maxHeight: 440)
        .onExitCommand {
            revealedPrivateKey = nil
        }
    }

    // MARK: - Operations
    private func performPrivateKeyAction(for key: SSHKeyIdentity, action: PrivateKeyAccessAction) {
        guard !isAuthorizingPrivateKeyAccess else { return }
        isAuthorizingPrivateKeyAccess = true
        Task { @MainActor in
            defer { isAuthorizingPrivateKeyAccess = false }

            if AppLockManager.shared.requireAuthForSensitiveActions {
                let authorized = await AppLockManager.shared.authorizeSensitiveAction(reason: action.authReason)
                guard authorized else {
                    showToast(AppLockManager.shared.lastErrorMessage ?? "未通过身份验证，已拒绝访问私钥")
                    return
                }
            }

            let pem: String
            do {
                pem = try await KeychainStore.shared.get(key: key.keychainPrivateKeyRef)
            } catch {
                showToast("读取钥匙串私钥失败：\(error.localizedDescription)")
                return
            }

            switch action {
            case .reveal:
                revealedPrivateKey = RevealedPrivateKeyPayload(key: key, privateKeyPEM: pem)
            case .copy:
                SensitivePasteboardHelper.shared.copySecret(pem)
                showToast("已复制私钥到剪贴板 (\(key.algorithm.rawValue))")
            case .export:
                exportPrivateKeyPEM(pem, keyName: key.name)
            }
        }
    }

    private func exportPrivateKeyPEM(_ pem: String, keyName: String) {
        let sanitized = keyName
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: " ", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = sanitized.isEmpty ? "id_aetherterm" : sanitized

        let savePanel = NSSavePanel()
        savePanel.nameFieldStringValue = "\(baseName).pem"
        savePanel.prompt = "导出私钥"
        savePanel.message = "选择私钥文件的安全保存位置（权限将自动设为 0600）"

        guard savePanel.runModal() == .OK, let url = savePanel.url else { return }
        do {
            let normalized = pem.hasSuffix("\n") ? pem : pem + "\n"
            try SSHKeyVaultManager.writePrivateKeyFileAtomically(Data(normalized.utf8), to: url)
            showToast("已导出私钥文件（0600 权限）：\(url.lastPathComponent)")
        } catch {
            showToast("导出私钥失败：\(error.localizedDescription)")
        }
    }

    private func doImportKey() {
        do {
            _ = try vaultManager.importKey(
                name: importName,
                privateKeyPEM: importPrivateKey,
                publicKeyOpenSSH: importPublicKey,
                passphrase: importPassphrase.isEmpty ? nil : importPassphrase
            )
            showingImportSheet = false
            showToast("成功导入 SSH 密钥到安全保险库")
        } catch {
            importError = error.localizedDescription
        }
    }
    
    private func copyPublicKey(_ key: SSHKeyIdentity) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(key.publicKeyOpenSSH, forType: .string)
        showToast("已复制公钥到剪贴板 (\(key.algorithm.rawValue))")
    }
    
    private func showToast(_ msg: String) {
        let token = UUID()
        toastToken = token
        toastMessage = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if self.toastToken == token {
                self.toastMessage = nil
            }
        }
    }

    // MARK: - Encrypted Backup (.aetherkeyvault)

    private var vaultBackupExportSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: ApexStyle.s2) {
                Image(systemName: "lock.doc.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(ApexStyle.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("导出加密备份 (.aetherkeyvault)")
                        .font(.system(size: 15, weight: .bold))
                    Text("将全部 \(vaultManager.keys.count) 把密钥及私钥/口令通过 PBKDF2 + AES-256-GCM 加密打包")
                        .font(.caption)
                        .foregroundStyle(ApexStyle.secondary)
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Group {
                        if showBackupPassphrase {
                            TextField("设置备份加密口令", text: $backupExportPassphrase)
                        } else {
                            SecureField("设置备份加密口令", text: $backupExportPassphrase)
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    Button {
                        showBackupPassphrase.toggle()
                    } label: {
                        Image(systemName: showBackupPassphrase ? "eye.slash" : "eye")
                            .font(.system(size: 12))
                            .foregroundStyle(ApexStyle.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(showBackupPassphrase ? "隐藏口令" : "显示口令")
                    .accessibilityLabel(showBackupPassphrase ? "隐藏备份口令" : "显示备份口令")

                    ApexActionButton("随机口令", icon: "wand.and.stars", tint: ApexStyle.secondary, size: .small) {
                        let generated = SharePackCrypto.generateReadablePassphrase()
                        backupExportPassphrase = generated
                        backupExportConfirm = generated
                        showBackupPassphrase = true
                        SensitivePasteboardHelper.shared.copySecret(generated)
                        backupExportPassphraseCopiedHint = "已生成随机口令并复制到剪贴板，请妥善保存（30 秒后自动清空剪贴板）"
                    }
                }
                Group {
                    if showBackupPassphrase {
                        TextField("再次确认备份口令", text: $backupExportConfirm)
                    } else {
                        SecureField("再次确认备份口令", text: $backupExportConfirm)
                    }
                }
                .textFieldStyle(.roundedBorder)

                if let hint = backupExportPassphraseCopiedHint {
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(ApexStyle.success)
                }
            }

            if let backupExportError {
                Text(backupExportError)
                    .font(.caption)
                    .foregroundStyle(ApexStyle.error)
            }

            HStack(spacing: ApexStyle.s2) {
                Spacer()
                ApexActionButton("取消", tint: ApexStyle.secondary, size: .regular) {
                    showingBackupExportSheet = false
                }
                .disabled(isExportingBackup)
                .keyboardShortcut(.cancelAction)

                ApexActionButton("导出加密备份 (.aetherkeyvault)", icon: "square.and.arrow.up", tint: ApexStyle.accent, size: .regular, isProminent: true, isLoading: isExportingBackup) {
                    performBackupExport()
                }
                .disabled(isExportingBackup ||
                          backupExportPassphrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                          backupExportPassphrase != backupExportConfirm)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(ApexStyle.s5)
        .frame(width: 480)
        .onExitCommand { showingBackupExportSheet = false }
    }

    private var vaultBackupRestoreSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: ApexStyle.s2) {
                Image(systemName: "arrow.down.doc.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(ApexStyle.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("恢复密钥库备份")
                        .font(.system(size: 15, weight: .bold))
                    if let header = pendingRestoreHeader {
                        Text("包含 \(header.keyCount) 把密钥（\(header.keyNames.prefix(3).joined(separator: "、"))\(header.keyNames.count > 3 ? " 等" : "")）")
                            .font(.caption)
                            .foregroundStyle(ApexStyle.secondary)
                    }
                }
                Spacer()
            }

            SecureField("输入备份加密口令以解密恢复", text: $backupRestorePassphrase)
                .textFieldStyle(.roundedBorder)

            if let backupRestoreError {
                Text(backupRestoreError)
                    .font(.caption)
                    .foregroundStyle(ApexStyle.error)
            }

            HStack(spacing: ApexStyle.s2) {
                Spacer()
                ApexActionButton("取消", tint: ApexStyle.secondary, size: .regular) {
                    showingBackupRestoreSheet = false
                }
                .disabled(isRestoringBackup)
                .keyboardShortcut(.cancelAction)

                ApexActionButton("恢复密钥库备份", icon: "checkmark.shield", tint: ApexStyle.accent, size: .regular, isProminent: true, isLoading: isRestoringBackup) {
                    performBackupRestore()
                }
                .disabled(isRestoringBackup || backupRestorePassphrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(ApexStyle.s5)
        .frame(width: 460)
        .onExitCommand { showingBackupRestoreSheet = false }
    }

    private func beginEncryptedBackupExport() {
        guard !isAuthorizingBackupAction else { return }
        isAuthorizingBackupAction = true
        Task { @MainActor in
            defer { isAuthorizingBackupAction = false }
            let authorized = await AppLockManager.shared.authorizeSensitiveAction(
                reason: "验证身份以导出包含私钥的加密密钥库备份"
            )
            guard authorized else {
                showToast(AppLockManager.shared.lastErrorMessage ?? "未通过身份验证，已取消导出加密备份")
                return
            }
            backupExportPassphrase = ""
            backupExportConfirm = ""
            backupExportError = nil
            backupExportPassphraseCopiedHint = nil
            showBackupPassphrase = false
            showingBackupExportSheet = true
        }
    }

    private func performBackupExport() {
        guard !isExportingBackup else { return }
        guard backupExportPassphrase == backupExportConfirm else {
            backupExportError = "两次输入的加密口令不一致"
            return
        }
        let keysSnapshot = vaultManager.keys
        guard !keysSnapshot.isEmpty else {
            backupExportError = SSHKeyVaultError.backupEmptyVault.localizedDescription
            return
        }
        let passphrase = backupExportPassphrase
        let cleanPassphrase = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPassphrase.isEmpty else {
            backupExportError = SharePackCryptoError.emptyPassphraseNotAllowed.localizedDescription
            return
        }

        let savePanel = NSSavePanel()
        savePanel.nameFieldStringValue = "AetherTerm-KeyVault.aetherkeyvault"
        savePanel.allowedContentTypes = [UTType(filenameExtension: "aetherkeyvault") ?? .data]
        savePanel.prompt = "保存加密备份"
        guard savePanel.runModal() == .OK, let url = savePanel.url else { return }

        backupExportError = nil
        isExportingBackup = true

        Task {
            let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    var records: [SharePackVaultKeyRecord] = []
                    records.reserveCapacity(keysSnapshot.count)
                    for key in keysSnapshot {
                        let privatePEM: String
                        do {
                            privatePEM = try KeychainStore.shared.getSync(key: key.keychainPrivateKeyRef)
                        } catch {
                            throw SSHKeyVaultError.missingPrivateKeyMaterial(key.name)
                        }
                        guard !privatePEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            throw SSHKeyVaultError.missingPrivateKeyMaterial(key.name)
                        }
                        var keyPassphrase: String? = nil
                        if let passRef = key.keychainPassphraseRef, !passRef.isEmpty {
                            keyPassphrase = try? KeychainStore.shared.getSync(key: passRef)
                        }
                        records.append(SharePackVaultKeyRecord(
                            originalPrivateKeyRef: key.keychainPrivateKeyRef,
                            name: key.name,
                            publicKeyOpenSSH: key.publicKeyOpenSSH,
                            privateKeyPEM: privatePEM,
                            passphrase: keyPassphrase
                        ))
                    }

                    let bundle = SharePackSecretBundle(
                        pack: AetherSharePack(),
                        credentials: SharePackCredentialPayload(embeddedVaultKeys: records)
                    )
                    let header = AetherShareEnvelopeHeader(
                        groupNames: ["SSH Key Vault"],
                        sessionCount: 0,
                        tunnelCount: 0,
                        includesCredentials: true
                    )
                    let encryptedEnvelope = try SharePackCrypto.encryptBundle(
                        bundle,
                        mode: .passphrase,
                        passphrase: passphrase,
                        header: header
                    )
                    let backupEnvelope = AetherKeyVaultBackupEnvelope(
                        keyCount: records.count,
                        keyNames: records.map(\.name),
                        encryptedEnvelope: encryptedEnvelope
                    )
                    let encoder = JSONEncoder()
                    encoder.dateEncodingStrategy = .iso8601
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    let bundleData = try encoder.encode(backupEnvelope)
                    try SSHKeyVaultManager.writePrivateKeyFileAtomically(bundleData, to: url)
                }
            }.value

            await MainActor.run {
                isExportingBackup = false
                switch result {
                case .success:
                    showingBackupExportSheet = false
                    backupExportPassphrase = ""
                    backupExportConfirm = ""
                    showToast("已导出加密密钥库备份：\(url.lastPathComponent)")
                case .failure(let error):
                    backupExportError = error.localizedDescription
                }
            }
        }
    }

    private func beginEncryptedBackupRestore() {
        guard !isAuthorizingBackupAction else { return }
        isAuthorizingBackupAction = true
        Task { @MainActor in
            defer { isAuthorizingBackupAction = false }
            let authorized = await AppLockManager.shared.authorizeSensitiveAction(
                reason: "验证身份以从加密备份恢复 SSH 密钥库"
            )
            guard authorized else {
                showToast(AppLockManager.shared.lastErrorMessage ?? "未通过身份验证，已取消恢复密钥库备份")
                return
            }
            let openPanel = NSOpenPanel()
            openPanel.canChooseFiles = true
            openPanel.canChooseDirectories = false
            openPanel.allowsMultipleSelection = false
            openPanel.prompt = "选择备份文件"
            guard openPanel.runModal() == .OK, let url = openPanel.url else { return }
            let dataResult: Result<Data, Error> = await Task.detached(priority: .userInitiated) {
                Result { try Data(contentsOf: url) }
            }.value
            do {
                let data = try dataResult.get()
                let header = try SSHKeyVaultManager.inspectEncryptedVaultBackup(data)
                pendingRestoreData = data
                pendingRestoreHeader = header
                backupRestorePassphrase = ""
                backupRestoreError = nil
                showingBackupRestoreSheet = true
            } catch {
                showToast("无法读取备份文件：\(error.localizedDescription)")
            }
        }
    }

    private func performBackupRestore() {
        guard !isRestoringBackup, let data = pendingRestoreData else { return }
        let passphrase = backupRestorePassphrase
        let backupEnvelope: AetherKeyVaultBackupEnvelope
        do {
            backupEnvelope = try SSHKeyVaultManager.inspectEncryptedVaultBackup(data)
            guard backupEnvelope.encryptedEnvelope.protectionMode == .passphrase else {
                throw SSHKeyVaultError.invalidBackupEnvelope("密钥库备份必须使用口令加密保护。")
            }
        } catch {
            backupRestoreError = error.localizedDescription
            return
        }

        backupRestoreError = nil
        isRestoringBackup = true
        let encryptedEnvelope = backupEnvelope.encryptedEnvelope

        Task {
            let decryptResult: Result<SharePackSecretBundle, Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    try SharePackCrypto.decryptEnvelope(encryptedEnvelope, passphrase: passphrase)
                }
            }.value

            await MainActor.run {
                do {
                    let decryptedBundle = try decryptResult.get()
                    var importedCount = 0
                    var skippedDuplicateCount = 0
                    var importedNames: [String] = []
                    for record in decryptedBundle.credentials.embeddedVaultKeys {
                        do {
                            let imported = try vaultManager.importKey(
                                name: record.name,
                                privateKeyPEM: record.privateKeyPEM,
                                publicKeyOpenSSH: record.publicKeyOpenSSH,
                                passphrase: record.passphrase
                            )
                            importedCount += 1
                            importedNames.append(imported.name)
                        } catch SSHKeyVaultError.duplicateKey {
                            skippedDuplicateCount += 1
                        }
                    }
                    let report = KeyVaultBackupImportReport(
                        importedCount: importedCount,
                        skippedDuplicateCount: skippedDuplicateCount,
                        importedKeyNames: importedNames
                    )
                    isRestoringBackup = false
                    showingBackupRestoreSheet = false
                    backupRestorePassphrase = ""
                    pendingRestoreData = nil
                    pendingRestoreHeader = nil
                    showToast(report.summaryText)
                } catch {
                    isRestoringBackup = false
                    backupRestoreError = error.localizedDescription
                }
            }
        }
    }
}

/// Clean full-width stacked modal for importing an SSH key pair into the Key Vault.
public struct SSHKeyImportSheetView: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @Binding public var name: String
    @Binding public var privateKey: String
    @Binding public var publicKey: String
    @Binding public var passphrase: String
    public let errorMessage: String?
    public let onCancel: () -> Void
    public let onSubmit: () -> Void

    public init(
        name: Binding<String>,
        privateKey: Binding<String>,
        publicKey: Binding<String>,
        passphrase: Binding<String>,
        errorMessage: String? = nil,
        onCancel: @escaping () -> Void,
        onSubmit: @escaping () -> Void
    ) {
        self._name = name
        self._privateKey = privateKey
        self._publicKey = publicKey
        self._passphrase = passphrase
        self.errorMessage = errorMessage
        self.onCancel = onCancel
        self.onSubmit = onSubmit
    }

    private var canSubmit: Bool {
        !privateKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !publicKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Modal Header
            HStack(spacing: ApexStyle.s3) {
                Image(systemName: "key.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(ApexStyle.accent)
                    .frame(width: 38, height: 38)
                    .background(ApexStyle.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))

                VStack(alignment: .leading, spacing: 2) {
                    Text("导入 SSH 密钥到安全保险库")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(ApexStyle.primary)
                    Text("私钥将通过 macOS 系统钥匙串加密隔离存储，支持 PEM 与 OpenSSH 格式")
                        .font(.caption)
                        .foregroundStyle(ApexStyle.secondary)
                        .lineLimit(1)
                }

                Spacer()

                ApexIconButton(
                    icon: "xmark",
                    label: "关闭 (Esc)",
                    size: 24,
                    iconSize: 11
                ) {
                    onCancel()
                }
            }
            .padding(ApexStyle.s4)
            .background(ApexStyle.surface)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: ApexStyle.s4) {
                    // 1. Key Name
                    VStack(alignment: .leading, spacing: 6) {
                        Text("密钥名称")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(ApexStyle.primary)

                        TextField("", text: $name, prompt: Text("例如：Production Bastion"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.leading)
                            .accessibilityLabel("密钥名称")
                    }

                    // 2. Private Key PEM
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("私钥内容")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(ApexStyle.primary)
                            Spacer()
                            Text("PEM / OpenSSH 格式")
                                .font(.caption)
                                .foregroundStyle(ApexStyle.secondary)
                        }

                        ZStack(alignment: .topLeading) {
                            TextEditor(text: $privateKey)
                                .font(.system(size: 11, design: .monospaced))
                                .scrollContentBackground(.hidden)
                                .padding(6)
                                .frame(height: 112)
                                .accessibilityLabel("私钥内容")

                            if privateKey.isEmpty {
                                Text("-----BEGIN OPENSSH PRIVATE KEY-----\n粘贴完整私钥内容...")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(ApexStyle.secondary.opacity(0.6))
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 8)
                                    .allowsHitTesting(false)
                            }
                        }
                        .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
                        .overlay(
                            RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                                .stroke(ApexStyle.border, lineWidth: 1)
                        )
                    }

                    // 3. Public Key OpenSSH
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("公钥内容")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(ApexStyle.primary)
                            Spacer()
                            Text("OpenSSH 单行格式")
                                .font(.caption)
                                .foregroundStyle(ApexStyle.secondary)
                        }

                        TextField("", text: $publicKey, prompt: Text("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5..."))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.leading)
                            .font(.system(size: 11.5, design: .monospaced))
                            .accessibilityLabel("公钥内容")
                    }

                    // 4. Optional Passphrase
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("密钥口令 (Passphrase)")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(ApexStyle.primary)
                            Spacer()
                            Text("可选")
                                .font(.caption)
                                .foregroundStyle(ApexStyle.secondary)
                        }

                        SecureField("", text: $passphrase, prompt: Text("若私钥已加密，请输入解密口令"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.leading)
                            .accessibilityLabel("密钥口令")
                    }
                }
                .padding(ApexStyle.s5)
            }
            .frame(minHeight: 310, idealHeight: 368, maxHeight: 440)

            Divider()

            HStack(spacing: ApexStyle.s2) {
                if let err = errorMessage {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(ApexStyle.error)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(ApexStyle.error)
                            .lineLimit(2)
                    }
                }

                Spacer()

                ApexActionButton("取消", tint: ApexStyle.secondary, size: .regular) {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)

                ApexActionButton("导入并安全保存", icon: "checkmark", tint: ApexStyle.accent, size: .regular, isProminent: true) {
                    onSubmit()
                }
                .disabled(!canSubmit)
                .keyboardShortcut(.defaultAction)
            }
            .padding(ApexStyle.s4)
            .background(ApexStyle.surface)
        }
        .frame(width: 520)
        .background(ApexStyle.surface)
        .onExitCommand {
            onCancel()
        }
    }
}
