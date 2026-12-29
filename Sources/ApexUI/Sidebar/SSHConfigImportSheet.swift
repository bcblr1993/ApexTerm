import SwiftUI
import ApexCore

/// Modal sheet for discovering, previewing, and importing hosts from ~/.ssh/config
public struct SSHConfigImportSheet: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @ObservedObject public var store: SessionStore
    @Environment(\.dismiss) private var dismiss
    
    @State private var discoveredHosts: [SSHConfigHost] = []
    @State private var selectedHostIds: Set<UUID> = []
    @State private var targetFolder = "SSH Config"
    @State private var configPath: String = SSHConfigParser.standardConfigURL.path
    @State private var importResultNotice: String?
    @State private var configReadError: String?
    private static let selectedConfigKey = "sandbox.selectedSSHConfigPath"
    
    public init(store: SessionStore, configURL: URL = SSHConfigParser.standardConfigURL) {
        self.store = store
        let savedPath = DistributionChannel.current == .appStore ? UserDefaults.standard.string(forKey: Self.selectedConfigKey) : nil
        self._configPath = State(initialValue: savedPath ?? configURL.path)
    }
    
    private var existingFolders: [String] {
        SessionEditModal.existingFolders(sessions: store.sessions, extraFolders: store.folders)
    }

    /// Typed names that only differ from an existing group by case or padding join that group.
    private var resolvedFolder: String {
        SessionEditModal.canonicalFolder(targetFolder, existing: existingFolders)
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 14) {
                Image(systemName: "square.and.arrow.down.on.square.fill")
                    .apexHeaderIcon()
                
                VStack(alignment: .leading, spacing: 3) {
                    Text("从 ~/.ssh/config 导入主机")
                        .apexHeaderTitle()
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(DistributionChannel.current == .appStore ? "选择 SSH 配置文件，预览并导入主机" : "自动扫描系统已知配置与密钥，一键导入 AetherTerm 会话库")
                        .font(.subheadline)
                        .foregroundColor(ApexStyle.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer()

                if DistributionChannel.current == .appStore {
                    ApexActionButton("选择配置文件…", icon: "doc.text", tint: ApexStyle.secondary, size: .small, action: chooseConfigFile)
                }
                
                ApexIconButton(
                    icon: "xmark",
                    label: "关闭 (Esc)",
                    size: 24,
                    iconSize: 11
                ) {
                    dismiss()
                }
            }
            .padding(ApexStyle.s4)
            .background(ApexStyle.surface)
            
            Divider()
            
            // Configuration & Toolbar
            HStack(spacing: 12) {
                Text("分组名称:")
                    .font(.subheadline)
                    .foregroundColor(ApexStyle.secondary)
                TextField("目标文件夹", text: $targetFolder)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 140)
                ExistingFolderMenu(folder: $targetFolder, folders: existingFolders)
                
                Spacer()
                
                if !discoveredHosts.isEmpty {
                    ApexActionButton(
                        selectedHostIds.count == discoveredHosts.count ? "取消全选" : "全选",
                        icon: selectedHostIds.count == discoveredHosts.count ? "checkmark.circle.fill" : "circle",
                        tint: ApexStyle.accent,
                        size: .small,
                        action: toggleSelectAll
                    )
                }
            }
            .padding(.horizontal, ApexStyle.s4)
            .padding(.vertical, 10)
            .background(ApexStyle.subtleSurface.opacity(0.6))
            
            Divider()
            
            // Discovered Hosts List
            if discoveredHosts.isEmpty {
                ContentUnavailableView(
                    "没有找到主机配置",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text(configReadError ?? (DistributionChannel.current == .appStore
                        ? "请选择 SSH 配置文件，导入其中的 Host 与 HostName。"
                        : "请检查 \(configPath) 中的 Host 与 HostName 配置。"))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ApexStyle.surface)
            } else {
                List(discoveredHosts) { host in
                    HStack(spacing: 12) {
                        Toggle("", isOn: Binding(
                            get: { selectedHostIds.contains(host.id) },
                            set: { isSelected in
                                if isSelected {
                                    selectedHostIds.insert(host.id)
                                } else {
                                    selectedHostIds.remove(host.id)
                                }
                            }
                        ))
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .accessibilityLabel("选择主机 \(host.hostPattern)")
                        
                        Image(systemName: "server.rack")
                            .foregroundColor(ApexStyle.accent)
                            .frame(width: 20)
                        
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(host.hostPattern)
                                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                if host.hostPattern != host.hostName {
                                    Text("(\(host.hostName))")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(ApexStyle.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            
                            HStack(spacing: 10) {
                                Text("\(host.user.isEmpty ? "当前用户" : host.user):\(host.port)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(ApexStyle.secondary)
                                    .lineLimit(1)
                                
                                if let key = host.identityFile {
                                    HStack(spacing: 3) {
                                        Image(systemName: "key.fill")
                                            .font(.system(size: 9))
                                        Text((key as NSString).lastPathComponent)
                                            .font(.system(size: 10, design: .monospaced))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    .foregroundColor(ApexStyle.warning)
                                }
                            }
                        }
                        
                        Spacer()
                    }
                    .padding(.vertical, 4)
                    .listRowBackground(ApexStyle.surface)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(ApexStyle.surface)
            }
            
            Divider()
            
            // Bottom Action Bar
            HStack {
                if let notice = importResultNotice {
                    Text(notice)
                        .font(.caption)
                        .foregroundColor(ApexStyle.success)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(notice)
                }
                
                Spacer()
                
                ApexActionButton(
                    "取消",
                    tint: ApexStyle.secondary,
                    size: .regular
                ) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                
                ApexActionButton(
                    "导入选中的 \(selectedHostIds.count) 台主机",
                    icon: "square.and.arrow.down",
                    tint: ApexStyle.accent,
                    size: .regular,
                    isProminent: true
                ) {
                    performImport()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selectedHostIds.isEmpty)
            }
            .padding(ApexStyle.s4)
            .background(ApexStyle.surface)
        }
        .frame(minWidth: 460, idealWidth: 560, maxWidth: 700, minHeight: 340, idealHeight: 440, maxHeight: 660)
        .background(ApexStyle.surface)
        .onExitCommand {
            dismiss()
        }
        .background(
            Button("") { dismiss() }
                .keyboardShortcut("w", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        )
        .onAppear {
            if DistributionChannel.current == .direct || UserDefaults.standard.string(forKey: Self.selectedConfigKey) != nil {
                scanHosts()
            }
        }
    }

    private func chooseConfigFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.message = "选择要导入的 SSH 配置文件"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try FileAccessStore.shared.remember(url, readOnly: true)
            configPath = url.path
            scanHosts()
            if configReadError == nil { UserDefaults.standard.set(configPath, forKey: Self.selectedConfigKey) }
        } catch {
            discoveredHosts = []
            selectedHostIds = []
            configReadError = "无法读取配置文件，请重新选择文件。"
        }
    }
    
    private func scanHosts() {
        let currentPath = configPath
        let isAppStore = DistributionChannel.current == .appStore
        Task { @MainActor in
            let url = URL(fileURLWithPath: currentPath)
            let access: FileAccessLease?
            if isAppStore {
                do {
                    access = try FileAccessStore.shared.acquire(url)
                } catch {
                    discoveredHosts = []
                    selectedHostIds = []
                    configReadError = "无法读取配置文件，请重新选择文件。"
                    return
                }
            } else {
                access = nil
            }
            let targetURL = access?.url ?? url
            let outcome: Result<[SSHConfigHost], Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    let content = try String(contentsOf: targetURL, encoding: .utf8)
                    return SSHConfigParser.parse(content: content)
                }
            }.value
            access?.close()
            guard configPath == currentPath else { return }
            switch outcome {
            case .success(let hosts):
                if let access { configPath = access.url.path }
                configReadError = nil
                self.discoveredHosts = hosts
                self.selectedHostIds = Set(hosts.map(\.id))
            case .failure:
                discoveredHosts = []
                selectedHostIds = []
                configReadError = isAppStore ? "无法读取配置文件，请重新选择文件。" : nil
            }
        }
    }
    
    private func toggleSelectAll() {
        if selectedHostIds.count == discoveredHosts.count {
            selectedHostIds.removeAll()
        } else {
            selectedHostIds = Set(discoveredHosts.map(\.id))
        }
    }
    
    public static func findMatchingSession(for incoming: Session, in existingSessions: [Session]) -> Session? {
        existingSessions.first(where: { $0.name == incoming.name && $0.host == incoming.host })
    }

    private func performImport() {
        let toImport = discoveredHosts.filter { selectedHostIds.contains($0.id) }
        var importedCount = 0
        
        for host in toImport {
            let session = host.toSession(folder: resolvedFolder)
            if let existing = Self.findMatchingSession(for: session, in: store.sessions) {
                let updated = host.mergedSession(updating: existing, folder: resolvedFolder)
                store.updateSession(updated)
            } else {
                store.addSession(session)
            }
            importedCount += 1
        }

        if toImport.contains(where: { !$0.proxyJump.isEmpty }) {
            let resolved = SSHConfigParser.resolveProxyJumpChains(hosts: toImport, sessions: store.sessions)
            store.replaceAllSessions(resolved)
        }
        
        importResultNotice = "已成功导入 \(importedCount) 台主机到分组 [\(resolvedFolder)]！"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            dismiss()
        }
    }
}
