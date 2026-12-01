import SwiftUI
import ApexCore

/// Full-window privacy lock overlay shown while `AppLockManager.isLocked` is true.
public struct AppLockOverlayView: View {
    @ObservedObject private var lockManager: AppLockManager
    @ObservedObject private var themeSettings = AppSettings.shared

    public init(lockManager: AppLockManager = .shared) {
        self.lockManager = lockManager
    }

    public var body: some View {
        if lockManager.isLocked {
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .ignoresSafeArea()

                Rectangle()
                    .fill(ApexStyle.surface.opacity(0.84))
                    .ignoresSafeArea()

                VStack(spacing: ApexStyle.s4) {
                    ZStack {
                        Circle()
                            .fill(ApexStyle.accent.opacity(0.14))
                            .frame(width: 72, height: 72)

                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 32, weight: .semibold))
                            .foregroundStyle(ApexStyle.accent)
                    }

                    VStack(spacing: ApexStyle.s1) {
                        Text(L10n.appLockTitle)
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(ApexStyle.primary)

                        Text(L10n.appLockSubtitle)
                            .font(.system(size: 12.5))
                            .foregroundStyle(ApexStyle.secondary)
                            .multilineTextAlignment(.center)
                    }

                    if let errorMessage = lockManager.lastErrorMessage, !errorMessage.isEmpty {
                        HStack(spacing: ApexStyle.s2) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(ApexStyle.error)
                            Text(errorMessage)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(ApexStyle.error)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        .padding(.horizontal, ApexStyle.s3)
                        .padding(.vertical, ApexStyle.s2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ApexStyle.error.opacity(0.10), in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
                        .overlay(
                            RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                                .stroke(ApexStyle.error.opacity(0.32), lineWidth: 0.75)
                        )
                    }

                    ApexActionButton(
                        lockManager.isAuthenticating ? L10n.appLockAuthenticating : L10n.appLockUnlockButton,
                        icon: "touchid",
                        tint: ApexStyle.accent,
                        size: .regular,
                        isProminent: true,
                        isLoading: lockManager.isAuthenticating
                    ) {
                        Task {
                            await lockManager.unlockWithAuthentication()
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(lockManager.isAuthenticating)
                    .accessibilityIdentifier("applock.unlockButton")

                    HStack(spacing: ApexStyle.sCompact) {
                        Text("⌘⇧L")
                            .apexKeycap()
                        Text(L10n.appLockShortcutHint)
                            .font(.caption)
                            .foregroundStyle(ApexStyle.secondary)
                    }
                }
                .padding(ApexStyle.s6)
                .frame(width: 380)
                .apexGlassCard(cornerRadius: ApexStyle.panelRadius, material: .regularMaterial, shadowRadius: 18)
                .padding(ApexStyle.s4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .accessibilityElement(children: .contain)
            .accessibilityLabel(L10n.appLockAccessibilityLabel)
        }
    }
}
