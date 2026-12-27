import SwiftUI
import AppKit
import ApexCore

/// Custom native macOS About dialog
public struct AboutView: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var updateManager = UpdateManager.shared
    @State private var dismissedErrorText: String?

    private static var isArm64Architecture: Bool {
        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(validatingCString: $0)
            }
        } ?? ""
        if machine.contains("arm64") { return true }
        if machine.contains("x86_64") { return false }
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    private static var hostArchitectureLabel: String {
        isArm64Architecture ? "Apple Silicon arm64" : "Intel x86_64"
    }
    
    public init() {}
    
    public var body: some View {
        ZStack(alignment: .topTrailing) {
            VStack(spacing: 20) {
                // Header: App Icon & Name
                HStack(spacing: 20) {
                    if let appIcon = NSApp.applicationIconImage {
                        Image(nsImage: appIcon)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 80, height: 80)
                            .shadow(color: Color.black.opacity(0.2), radius: 6, x: 0, y: 3)
                    } else {
                        ZStack {
                            Circle()
                                .fill(LinearGradient(colors: [ApexStyle.accent, ApexStyle.buttonAccent], startPoint: .topLeading, endPoint: .bottomTrailing))
                                .frame(width: 80, height: 80)
                            Image(systemName: "terminal.fill")
                                .font(.system(size: 38))
                                .foregroundColor(.white)
                        }
                    }
                    
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(L10n.appName)
                                .font(.system(size: 26, weight: .bold, design: .rounded))
                            
                            Text("v\(updateManager.currentVersion)")
                                .font(.system(size: 13, weight: .semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(ApexStyle.accent.opacity(0.15))
                                .foregroundColor(ApexStyle.accent)
                                .clipShape(Capsule())
                        }
                        
                        Text("\(L10n.buildNumber) \(updateManager.currentBuild) • \(Self.hostArchitectureLabel)")
                            .font(.system(size: 12))
                            .foregroundColor(ApexStyle.secondary)
                        
                        Text(L10n.appTagline)
                            .font(.system(size: 12))
                            .foregroundColor(ApexStyle.secondary)
                            .lineLimit(2)
                            .padding(.top, 2)
                    }
                }
                .padding(.top, 10)
                
                // Tech badges
                HStack(spacing: 10) {
                    techBadge(icon: "bolt.fill", title: Self.isArm64Architecture ? "Apple Silicon" : "Intel x86_64", color: ApexStyle.warning)
                    techBadge(icon: "display", title: "CoreText 120Hz", color: ApexStyle.accent)
                    techBadge(icon: "lock.shield.fill", title: "Native SSH / SFTP", color: ApexStyle.success)
                    techBadge(icon: "swift", title: "Swift 6 Native", color: ApexStyle.error)
                }
                
                Divider()
                    .padding(.horizontal, 10)
                
                // Action links
                HStack(spacing: 12) {
                    ApexActionButton(
                        L10n.checkUpdatesNow,
                        icon: "arrow.triangle.2.circlepath",
                        tint: ApexStyle.accent,
                        size: .regular,
                        isProminent: true,
                        isLoading: updateManager.isChecking
                    ) {
                        dismissedErrorText = nil
                        if updateManager.distributionChannel == .appStore {
                            NSWorkspace.shared.open(DistributionChannel.appStoreURL)
                        } else {
                            Task {
                                await updateManager.checkForUpdates(manual: false, promptSheet: false)
                            }
                        }
                    }
                    .disabled(updateManager.isChecking)
                    
                    ApexActionButton(
                        L10n.openGitHub,
                        icon: "network",
                        tint: ApexStyle.secondary,
                        size: .regular
                    ) {
                        if let url = URL(string: "https://github.com/bcblr1993/ApexTerm") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    
                    ApexActionButton(
                        L10n.closeWindow,
                        tint: ApexStyle.secondary,
                        size: .regular
                    ) {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                }
                
                // Inline update status notification
                Group {
                    switch updateManager.status {
                    case .checking:
                        Text(L10n.checkingForUpdates)
                            .font(.caption)
                            .foregroundColor(ApexStyle.secondary)
                    case .upToDate(let ver):
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(ApexStyle.success)
                            Text(String(format: L10n.upToDateDesc, ver as CVarArg))
                                .font(.caption)
                                .foregroundColor(ApexStyle.secondary)
                        }
                    case .updateAvailable(let rel):
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.down.circle.fill")
                                .foregroundColor(ApexStyle.accent)
                            Text(L10n.aboutUpdateAvailableVersion(rel.version))
                                .font(.caption.bold())
                            ApexActionButton(
                                L10n.updateNow,
                                tint: ApexStyle.accent,
                                size: .small,
                                isProminent: true
                            ) {
                                dismiss()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                    updateManager.isUpdateSheetPresented = true
                                    Task {
                                        await updateManager.startInAppUpdate(release: rel)
                                    }
                                }
                            }
                            
                            ApexActionButton(
                                L10n.aboutViewReleaseNotes,
                                tint: ApexStyle.secondary,
                                size: .small
                            ) {
                                dismiss()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                    updateManager.isUpdateSheetPresented = true
                                }
                            }
                        }
                    case .downloading(let progress, _, _):
                        HStack(spacing: 8) {
                            ApexMiniSpinner(size: 13, lineWidth: 1.8, tint: ApexStyle.accent)
                            Text("\(L10n.downloadingUpdate) \(Int(progress * 100))%")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundColor(ApexStyle.secondary)
                            ApexActionButton(
                                L10n.aboutViewDownload,
                                tint: ApexStyle.secondary,
                                size: .small
                            ) {
                                dismiss()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                    updateManager.isUpdateSheetPresented = true
                                }
                            }
                        }
                    case .preparing(let msg):
                        HStack(spacing: 8) {
                            ApexMiniSpinner(size: 13, lineWidth: 1.8, tint: ApexStyle.accent)
                            Text(msg)
                                .font(.caption)
                                .foregroundColor(ApexStyle.secondary)
                        }
                    case .readyToRestart(let ver, _):
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(ApexStyle.success)
                            Text("v\(ver) \(L10n.readyToRestartTitle)")
                                .font(.caption.bold())
                            ApexActionButton(
                                L10n.restartAndInstall,
                                tint: ApexStyle.accent,
                                size: .small,
                                isProminent: true
                            ) {
                                updateManager.relaunchAndInstall()
                            }
                        }
                    case .failed(let err):
                        if dismissedErrorText != err {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(ApexStyle.warning)
                                Text(L10n.aboutUpdateFailed(err))
                                    .font(.caption)
                                    .foregroundColor(ApexStyle.secondary)
                                    .lineLimit(1)
                                    .help(err)
                                ApexIconButton(
                                    icon: "xmark",
                                    label: L10n.dismissHint,
                                    size: 18,
                                    iconSize: 9
                                ) {
                                    dismissedErrorText = err
                                }
                            }
                        }
                    case .idle:
                        EmptyView()
                    }
                }
                .transaction { $0.animation = nil }
                
                // Footer: Copyright
                VStack(spacing: 4) {
                    if let privacyURL = URL(string: "https://www.aethernative.com/apps/aetherterm/privacy/") {
                        Link(L10n.privacyPolicy, destination: privacyURL)
                            .font(.system(size: 11))
                            .accessibilityIdentifier("about.privacy")
                    }
                    Text(L10n.copyright)
                        .font(.system(size: 11))
                        .foregroundColor(ApexStyle.secondary)
                    
                    Text(L10n.aboutDesignedForFooter)
                        .font(.system(size: 10))
                        .foregroundColor(ApexStyle.secondary.opacity(0.8))
                }
                .padding(.bottom, 6)
            }
            .padding(24)
            
            // Top-right Close Button (X)
            ApexIconButton(
                icon: "xmark",
                label: L10n.closeWindowShortcutLabel,
                size: 24,
                iconSize: 11
            ) {
                dismiss()
            }
            .padding(14)
        }
        .frame(width: 520)
        .background(ApexStyle.surface)
        .onExitCommand {
            dismiss()
        }
        .onChange(of: updateManager.status) { _, _ in
            dismissedErrorText = nil
        }
        .background(
            // Hidden button for Command+W shortcut
            Button("") {
                dismiss()
            }
            .keyboardShortcut("w", modifiers: .command)
            .frame(width: 0, height: 0)
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        )
    }
    
    private func techBadge(icon: String, title: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(color)
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(ApexStyle.primary.opacity(0.85))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(ApexStyle.subtleSurface, in: Capsule())
        .overlay(
            Capsule()
                .stroke(color.opacity(0.35), lineWidth: 0.75)
        )
        .shadow(color: color.opacity(0.12), radius: 3, x: 0, y: 1)
    }
}
