import SwiftUI
import AppKit
import ApexCore

/// Interactive sheet presenting update status, release notes, download progress, and restart installation
public struct UpdateSheetView: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var updateManager = UpdateManager.shared
    
    public init() {}
    
    public static let sheetWidth: CGFloat = 468
    public static let sheetHeight: CGFloat = 392

    public var body: some View {
        VStack(spacing: 0) {
            contentView
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: Self.sheetWidth, height: Self.sheetHeight)
        .transaction { $0.animation = nil }
        .onExitCommand {
            dismiss()
        }
        .background(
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
    
    @ViewBuilder
    private var contentView: some View {
        switch updateManager.status {
        case .checking:
            checkingView
            
        case .updateAvailable(let release):
            updateAvailableView(release: release)
            
        case .downloading(let progress, let totalBytes, let receivedBytes):
            downloadingView(progress: progress, totalBytes: totalBytes, receivedBytes: receivedBytes)
            
        case .preparing(let message):
            preparingView(message: message)
            
        case .readyToRestart(let version, _):
            readyToRestartView(version: version)
            
        case .upToDate(let currentVersion):
            upToDateView(currentVersion: currentVersion)
            
        case .failed(let message):
            failedView(message: message)
            
        case .idle:
            idleView
        }
    }

    // MARK: - Idle View
    private var idleView: some View {
        VStack(spacing: 16) {
            Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                .font(.system(size: 40))
                .foregroundColor(ApexStyle.accent)

            Text(L10n.softwareUpdateTitle)
                .font(.headline)

            Text(L10n.updateCurrentVersionBuild(version: updateManager.currentVersion, build: updateManager.currentBuild))
                .font(.subheadline)
                .monospacedDigit()
                .foregroundColor(ApexStyle.secondary)

            HStack(spacing: ApexStyle.s2) {
                Spacer()

                ApexActionButton(
                    L10n.closeWindow,
                    tint: ApexStyle.secondary,
                    size: .regular
                ) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                ApexActionButton(
                    L10n.checkUpdatesNow,
                    icon: "arrow.triangle.2.circlepath",
                    tint: ApexStyle.accent,
                    size: .regular,
                    isProminent: true
                ) {
                    if updateManager.distributionChannel == .appStore {
                        NSWorkspace.shared.open(DistributionChannel.appStoreURL)
                    } else {
                        Task {
                            await updateManager.checkForUpdates(manual: true)
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 8)
        }
        .padding(24)
    }
    
    // MARK: - Checking View
    private var checkingView: some View {
        VStack(spacing: 16) {
            ApexMiniSpinner(size: 28, lineWidth: 2.5, tint: ApexStyle.accent)
            Text(L10n.checkingForUpdates)
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(ApexStyle.secondary)

            HStack(spacing: ApexStyle.s2) {
                Spacer()
                ApexActionButton(
                    L10n.closeWindow,
                    tint: ApexStyle.secondary,
                    size: .regular
                ) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.top, 8)
        }
        .padding(24)
        .frame(minHeight: 180)
    }
    
    // MARK: - Update Available View
    private func updateAvailableView(release: ReleaseInfo) -> some View {
        let cleanedNotes = ReleaseInfo.sanitizedReleaseNotes(release.notes)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(systemName: "arrow.down.circle.fill")
                    .apexHeaderIcon()
                
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.updateAvailableTitle)
                        .apexHeaderTitle()
                    HStack(spacing: 6) {
                        Text(L10n.updateNewVersion(release.version))
                            .font(.subheadline.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(ApexStyle.primary)
                        Text(L10n.updateCurrentVersionInline(updateManager.currentVersion))
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(ApexStyle.secondary)
                    }
                    if let size = release.packageSize, size > 0 {
                        Text("\(L10n.packageSizeLabel) \(formatBytes(size))")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(ApexStyle.secondary)
                    }
                }
                Spacer()
            }
            
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.releaseNotesSectionTitle)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ApexStyle.secondary)
                
                ScrollView {
                    formattedReleaseNotesView(cleanedNotes)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(ApexStyle.border.opacity(0.75), lineWidth: 0.75)
                )
            }
            
            HStack(spacing: ApexStyle.s2) {
                Spacer()

                ApexActionButton(
                    L10n.remindLater,
                    tint: ApexStyle.secondary,
                    size: .regular
                ) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                
                ApexActionButton(
                    L10n.updateNow,
                    icon: "arrow.down.to.line.compact",
                    tint: ApexStyle.accent,
                    size: .regular,
                    isProminent: true
                ) {
                    Task {
                        await updateManager.startInAppUpdate(release: release)
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
    }

    @ViewBuilder
    private func formattedReleaseNotesView(_ notes: String) -> some View {
        let lines = notes.components(separatedBy: "\n")
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, rawLine in
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    Spacer().frame(height: 2)
                } else if trimmed.hasPrefix("### ") {
                    Text(inlineMarkdown(String(trimmed.dropFirst(4))))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(ApexStyle.primary)
                        .padding(.top, 4)
                } else if trimmed.hasPrefix("## ") {
                    Text(inlineMarkdown(String(trimmed.dropFirst(3))))
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(ApexStyle.primary)
                        .padding(.top, 2)
                } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                    HStack(alignment: .top, spacing: 6) {
                        Text("•")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(ApexStyle.secondary)
                        Text(inlineMarkdown(String(trimmed.dropFirst(2))))
                            .font(.system(size: 12))
                            .foregroundStyle(ApexStyle.primary.opacity(0.92))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, rawLine.hasPrefix("  ") ? 12 : 0)
                } else {
                    Text(inlineMarkdown(trimmed))
                        .font(.system(size: 12))
                        .foregroundStyle(ApexStyle.primary.opacity(0.9))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .textSelection(.enabled)
    }

    private func inlineMarkdown(_ text: String) -> AttributedString {
        if let parsed = try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return parsed
        }
        return AttributedString(text)
    }
    
    // MARK: - Downloading View
    private func downloadingView(progress: Double, totalBytes: Int64, receivedBytes: Int64) -> some View {
        VStack(spacing: 18) {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(ApexStyle.accent.opacity(0.12))
                        .frame(width: 48, height: 48)
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 32))
                        .foregroundColor(ApexStyle.accent)
                }
                
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.downloadingUpdate)
                        .font(.headline)
                    if let version = updateManager.latestRelease?.version.trimmingCharacters(in: .whitespacesAndNewlines),
                       !version.isEmpty {
                        Text(L10n.updateVersionLabel(version))
                            .font(.caption)
                            .foregroundColor(ApexStyle.secondary)
                    }
                }
                Spacer()
            }
            
            VStack(spacing: 8) {
                if totalBytes > 0 {
                    ApexLinearProgressBar(value: min(1.0, max(0.0, progress)), tint: ApexStyle.accent, height: 5)
                } else {
                    ApexIndeterminateProgressBar(tint: ApexStyle.accent, height: 5)
                }
                
                HStack {
                    let receivedStr = formatBytes(receivedBytes)
                    let totalStr = totalBytes > 0 ? formatBytes(totalBytes) : "--"
                    Text("\(receivedStr) / \(totalStr)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundColor(ApexStyle.secondary)
                    
                    Spacer()
                    
                    if totalBytes > 0 {
                        Text("\(Int(progress * 100))%")
                            .font(.caption.bold())
                            .monospacedDigit()
                            .foregroundColor(ApexStyle.primary)
                    }
                }
            }
            .padding(.vertical, 4)
            
            HStack(spacing: ApexStyle.s2) {
                Spacer()
                ApexActionButton(
                    L10n.cancelDownload,
                    tint: ApexStyle.error,
                    size: .regular
                ) {
                    updateManager.cancelUpdate()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
    }
    
    // MARK: - Preparing View
    private func preparingView(message: String) -> some View {
        VStack(spacing: 16) {
            ApexMiniSpinner(size: 28, lineWidth: 2.5, tint: ApexStyle.accent)
            Text(L10n.preparingUpdate)
                .font(.headline)
            Text(message)
                .font(.caption)
                .foregroundColor(ApexStyle.secondary)
        }
        .padding(24)
        .frame(minHeight: 160)
    }
    
    // MARK: - Ready To Restart View
    private func readyToRestartView(version: String) -> some View {
        VStack(spacing: 18) {
            HStack(spacing: 14) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 44))
                    .foregroundColor(ApexStyle.success)
                    .shadow(color: ApexStyle.success.opacity(0.3), radius: 8)
                
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.readyToRestartTitle)
                        .font(.headline)
                    Text(String(format: L10n.readyToRestartDesc, version))
                        .font(.subheadline)
                        .foregroundColor(ApexStyle.secondary)
                }
                Spacer()
            }
            
            HStack(spacing: ApexStyle.s2) {
                Spacer()

                ApexActionButton(
                    L10n.restartLater,
                    tint: ApexStyle.secondary,
                    size: .regular
                ) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                
                ApexActionButton(
                    L10n.restartAndInstall,
                    icon: "arrow.clockwise.circle.fill",
                    tint: ApexStyle.success,
                    size: .regular,
                    isProminent: true
                ) {
                    updateManager.relaunchAndInstall()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 8)
        }
        .padding(24)
    }
    
    // MARK: - Up-to-Date View
    private func upToDateView(currentVersion: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 42))
                .foregroundColor(ApexStyle.success)
                .shadow(color: ApexStyle.success.opacity(0.3), radius: 8)
            
            Text(L10n.upToDateTitle)
                .font(.headline)
            
            Text(String(format: L10n.upToDateDesc, currentVersion as CVarArg))
                .font(.subheadline)
                .foregroundColor(ApexStyle.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 10)
            
            HStack(spacing: ApexStyle.s2) {
                ApexActionButton(
                    L10n.closeWindow,
                    tint: ApexStyle.accent,
                    size: .regular,
                    isProminent: true
                ) {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 6)
        }
        .padding(24)
    }
    
    // MARK: - Failed View
    private func failedView(message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 40))
                .foregroundColor(ApexStyle.warning)
            
            Text(L10n.updateFailedTitle)
                .font(.headline)
            
            ViewThatFits(in: .vertical) {
                Text(message)
                    .font(.caption)
                    .foregroundColor(ApexStyle.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 10)
                    .textSelection(.enabled)

                ScrollView {
                    Text(message)
                        .font(.caption)
                        .foregroundColor(ApexStyle.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 10)
                        .textSelection(.enabled)
                }
                .frame(height: 160)
            }
            .frame(maxHeight: 160)
            
            HStack(spacing: ApexStyle.s2) {
                Spacer()

                ApexActionButton(
                    L10n.closeWindow,
                    tint: ApexStyle.secondary,
                    size: .regular
                ) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                
                if let release = updateManager.latestRelease, let url = URL(string: release.downloadUrl) {
                    ApexActionButton(
                        L10n.openGitHubDownload,
                        icon: "safari",
                        tint: ApexStyle.accent,
                        size: .regular
                    ) {
                        NSWorkspace.shared.open(url)
                        dismiss()
                    }
                }
                
                ApexActionButton(
                    L10n.retry,
                    icon: "arrow.clockwise",
                    tint: ApexStyle.accent,
                    size: .regular,
                    isProminent: true
                ) {
                    Task {
                        await Self.performRetry(using: updateManager)
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 8)
        }
        .padding(24)
    }

    @MainActor
    static func performRetry(using updateManager: UpdateManager) async {
        if let release = updateManager.latestRelease {
            await updateManager.startInAppUpdate(release: release)
        } else {
            await updateManager.checkForUpdates(manual: true)
        }
    }
    
    private func formatBytes(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 B" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
