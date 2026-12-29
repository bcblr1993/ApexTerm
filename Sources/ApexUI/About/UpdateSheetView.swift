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
    
    private var currentBuild: String {
        L10n.updateCurrentVersionBuild(version: updateManager.currentVersion, build: updateManager.currentBuild)
    }

    private func matchingRelease(_ version: String) -> ReleaseInfo? {
        updateManager.latestRelease.flatMap { $0.version == version ? $0 : nil }
    }

    @ViewBuilder
    private var contentView: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch updateManager.status {
            case .idle:
                idleView
            case .checking:
                header(L10n.checkingForUpdates, subtitle: currentBuild)
                statusMessage(L10n.updateCheckInProgress, icon: "network")
            case .updateAvailable(let release):
                header(L10n.updateAvailableTitle,
                       subtitle: L10n.updateNewVersion(release.version) + "  " + L10n.updateCurrentVersionInline(updateManager.currentVersion),
                       icon: "arrow.down.circle.fill", size: release.packageSize)
                ReleaseNotesPanel(release: release)
            case .upToDate(let version):
                header(L10n.upToDateTitle, subtitle: "AetherTerm v\(version)", icon: "checkmark.circle.fill", tint: ApexStyle.success)
                ReleaseNotesPanel(release: matchingRelease(version))
            case .downloading(let progress, let total, let received):
                header(L10n.downloadingUpdate, subtitle: targetVersion, icon: "arrow.down.circle.fill")
                downloadProgress(progress, total: total, received: received)
                ReleaseNotesPanel(release: updateManager.latestRelease)
            case .preparing(let message):
                header(L10n.preparingUpdate, subtitle: message)
                ReleaseNotesPanel(release: updateManager.latestRelease)
            case .readyToRestart(let version, _):
                header(L10n.readyToRestartTitle, subtitle: String(format: L10n.readyToRestartDesc, version),
                       icon: "checkmark.circle.fill", tint: ApexStyle.success)
                ReleaseNotesPanel(release: matchingRelease(version))
            case .failed(let message):
                header(L10n.updateFailedTitle, subtitle: targetVersion,
                       icon: "exclamationmark.triangle.fill", tint: ApexStyle.warning)
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.updateErrorDetails).font(ApexStyle.headlineFont)
                    ScrollView {
                        Text(verbatim: message)
                            .font(ApexStyle.bodyFont)
                            .lineSpacing(3)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: 8))
                }
            }
            HStack(spacing: ApexStyle.s2) {
                Spacer(minLength: 0)
                actions
            }
            .frame(minHeight: 30)
        }
        .padding(22)
    }

    private var targetVersion: String {
        guard let version = updateManager.latestRelease?.version.trimmingCharacters(in: .whitespacesAndNewlines),
              !version.isEmpty else { return currentBuild }
        return "AetherTerm v\(version)"
    }

    @ViewBuilder
    private var idleView: some View {
        header(L10n.softwareUpdateTitle, subtitle: currentBuild, icon: "arrow.triangle.2.circlepath")
        statusMessage(L10n.updateCheckHint, icon: "macwindow")
    }

    private func header(_ title: String, subtitle: String, icon: String? = nil,
                        tint: Color? = nil, size: Int64? = nil) -> some View {
        HStack(spacing: 12) {
            if let icon {
                if let tint {
                    Image(systemName: icon)
                        .font(.system(size: 32, weight: .medium))
                        .foregroundStyle(tint)
                        .frame(width: 36, height: 36)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: icon).apexHeaderIcon()
                }
            } else {
                ApexMiniSpinner(size: 26, lineWidth: 2.5, tint: ApexStyle.accent)
                    .frame(width: 36, height: 36)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title).apexHeaderTitle()
                Text(verbatim: subtitle)
                    .font(ApexStyle.subheadlineFont)
                    .monospacedDigit()
                    .foregroundStyle(ApexStyle.secondary)
                    .lineLimit(2)
                    .help(subtitle)
            }
            Spacer(minLength: 0)
            if let size, size > 0 {
                Text(formatBytes(size))
                    .font(ApexStyle.captionFont)
                    .foregroundStyle(ApexStyle.secondary)
                    .accessibilityLabel(L10n.packageSizeLabel + formatBytes(size))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func statusMessage(_ message: String, icon: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 28)).accessibilityHidden(true)
            Text(verbatim: message).font(ApexStyle.bodyFont).multilineTextAlignment(.center)
        }
        .foregroundStyle(ApexStyle.secondary)
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: 8))
    }

    private func downloadProgress(_ progress: Double, total: Int64, received: Int64) -> some View {
        let fraction = progress.isFinite ? min(1, max(0, progress)) : 0
        return VStack(spacing: 6) {
            if total > 0 {
                ApexLinearProgressBar(value: fraction, tint: ApexStyle.accent, height: 5)
            } else {
                ApexIndeterminateProgressBar(tint: ApexStyle.accent, height: 5)
            }
            HStack {
                Text(total > 0 ? "\(formatBytes(received)) / \(formatBytes(total))" : formatBytes(received))
                Spacer()
                if total > 0 { Text("\(Int(fraction * 100))%") }
            }
            .font(ApexStyle.captionFont)
            .monospacedDigit()
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch updateManager.status {
        case .idle:
            closeButton
            ApexActionButton(L10n.checkUpdatesNow, icon: "arrow.triangle.2.circlepath", tint: ApexStyle.accent,
                             size: .regular, isProminent: true) {
                if updateManager.distributionChannel == .appStore {
                    NSWorkspace.shared.open(DistributionChannel.appStoreURL)
                } else {
                    Task { await updateManager.checkForUpdates(manual: true) }
                }
            }
            .keyboardShortcut(.defaultAction)
        case .checking, .preparing:
            closeButton
        case .upToDate:
            ApexActionButton(L10n.closeWindow, tint: ApexStyle.accent, size: .regular, isProminent: true) { dismiss() }
                .keyboardShortcut(.defaultAction)
        case .updateAvailable(let release):
            ApexActionButton(L10n.remindLater, tint: ApexStyle.secondary, size: .regular) { dismiss() }
                .keyboardShortcut(.cancelAction)
            ApexActionButton(L10n.updateNow, icon: "arrow.down.to.line.compact", tint: ApexStyle.accent,
                             size: .regular, isProminent: true) {
                Task { await updateManager.startInAppUpdate(release: release) }
            }
            .keyboardShortcut(.defaultAction)
        case .downloading:
            ApexActionButton(L10n.cancelDownload, tint: ApexStyle.error, size: .regular) { updateManager.cancelUpdate() }
                .keyboardShortcut(.cancelAction)
        case .readyToRestart:
            ApexActionButton(L10n.restartLater, tint: ApexStyle.secondary, size: .regular) { dismiss() }
                .keyboardShortcut(.cancelAction)
            ApexActionButton(L10n.restartAndInstall, icon: "arrow.clockwise.circle.fill", tint: ApexStyle.success,
                             size: .regular, isProminent: true) { updateManager.relaunchAndInstall() }
                .keyboardShortcut(.defaultAction)
        case .failed:
            closeButton
            if let release = updateManager.latestRelease, let url = URL(string: release.downloadUrl) {
                ApexActionButton(L10n.openGitHubDownload, icon: "safari", tint: ApexStyle.accent, size: .regular) {
                    NSWorkspace.shared.open(url)
                    dismiss()
                }
            }
            ApexActionButton(L10n.retry, icon: "arrow.clockwise", tint: ApexStyle.accent, size: .regular, isProminent: true) {
                Task { await Self.performRetry(using: updateManager) }
            }
            .keyboardShortcut(.defaultAction)
        }
    }

    private var closeButton: some View {
        ApexActionButton(L10n.closeWindow, tint: ApexStyle.secondary, size: .regular) { dismiss() }
            .keyboardShortcut(.cancelAction)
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

// Keep Markdown parsing independent of frequent download progress notifications.
private struct ReleaseNotesPanel: View {
    let release: ReleaseInfo?
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        let notes = release.map { ReleaseInfo.sanitizedReleaseNotes($0.notes) } ?? L10n.noReleaseNotes
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.releaseNotesSectionTitle)
                    .font(ApexStyle.headlineFont)
                Spacer()
                if let date = release?.releaseDate, !date.isEmpty {
                    Text(verbatim: date)
                        .font(ApexStyle.captionFont)
                        .monospacedDigit()
                        .foregroundStyle(ApexStyle.secondary)
                }
            }
            Group {
                if notes != L10n.noReleaseNotes {
                    ScrollView {
                        formattedReleaseNotesView(notes)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    }
                    .id(release?.version)
                } else {
                    Text(L10n.noReleaseNotes)
                        .font(ApexStyle.bodyFont)
                        .foregroundStyle(ApexStyle.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ApexStyle.border, lineWidth: 0.75))
        }
    }

    @ViewBuilder
    private func formattedReleaseNotesView(_ notes: String) -> some View {
        let lines = notes.split(separator: "\n")
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(lines.enumerated()), id: \.offset) { index, rawLine in
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                let hashes = line.prefix { $0 == "#" }.count
                if (1...6).contains(hashes), line.dropFirst(hashes).first == " " {
                    Text(inlineMarkdown(String(line.dropFirst(hashes + 1))))
                        .font(ApexStyle.headlineFont)
                        .padding(.top, index == 0 ? 0 : 5)
                } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text("•").foregroundStyle(ApexStyle.accent)
                        Text(inlineMarkdown(String(line.dropFirst(2))))
                    }
                    .padding(.leading, rawLine.hasPrefix("  ") ? 12 : 0)
                } else if !line.isEmpty {
                    Text(inlineMarkdown(line))
                }
            }
        }
        .font(ApexStyle.bodyFont)
        .foregroundStyle(ApexStyle.primary)
        .lineSpacing(3)
        .fixedSize(horizontal: false, vertical: true)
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
}
