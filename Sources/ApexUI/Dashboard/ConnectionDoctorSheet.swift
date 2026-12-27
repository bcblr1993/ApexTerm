import SwiftUI
import AppKit
import ApexCore
import ApexSSH

/// Native macOS 5-Stage SSH Connection Doctor modal sheet with live progress,
/// per-stage status badges, latency pills, actionable remediation callouts, and redacted Markdown export.
public struct ConnectionDoctorSheet: View {
    @ObservedObject private var themeSettings = AppSettings.shared
    public let session: Session
    public let availableSessions: [Session]
    public let doctor: SSHConnectionDoctor

    @Environment(\.dismiss) private var dismiss
    @State private var report: SSHConnectionDoctorReport
    @State private var isRunning: Bool = false
    @State private var copyFeedback: String? = nil
    @State private var diagnosisTask: Task<Void, Never>? = nil
    @State private var diagnosisGeneration: Int = 0

    public init(
        session: Session,
        availableSessions: [Session] = [],
        doctor: SSHConnectionDoctor = SSHConnectionDoctor()
    ) {
        self.session = session
        self.availableSessions = availableSessions
        self.doctor = doctor
        self._report = State(initialValue: SSHConnectionDoctor.makeInitialReport(for: session))
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            progressSummaryStrip
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: ApexStyle.s3) {
                    ForEach(report.stages) { stage in
                        DoctorStageCardView(
                            stage: stage,
                            onCopyCommand: { cmd in
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(cmd, forType: .string)
                                copyFeedback = "已复制修复指令"
                            }
                        )
                    }
                }
                .padding(ApexStyle.s4)
            }

            Divider()
            footerBar
        }
        .frame(minWidth: 580, idealWidth: 620, maxWidth: 680, minHeight: 480, idealHeight: 540, maxHeight: 680)
        .background(ApexStyle.surface)
        .onAppear {
            startDiagnosis()
        }
        .onDisappear {
            diagnosisTask?.cancel()
            diagnosisTask = nil
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: ApexStyle.s3) {
            Image(systemName: "stethoscope")
                .font(.system(size: 17, weight: .bold))
                .foregroundColor(ApexStyle.accent)
                .frame(width: 32, height: 32)
                .background(ApexStyle.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text("SSH 连接诊断医生")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(ApexStyle.primary)

                    overallStatusPill
                }

                let endpoint = "\(session.username)@\(session.host):\(session.port) · \(session.name)"
                Text(endpoint)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(ApexStyle.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(endpoint)
            }

            Spacer(minLength: ApexStyle.s2)

            ApexIconButton(
                icon: "xmark",
                label: "关闭诊断窗口 (Esc)",
                size: 26,
                iconSize: 11
            ) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, 12)
        .background(ApexStyle.subtleSurface.opacity(0.8))
    }

    @ViewBuilder
    private var overallStatusPill: some View {
        let (label, color): (String, Color) = {
            if isRunning {
                return ("诊断中 \(report.completedStageCount)/5", ApexStyle.accent)
            }
            if report.hasFailures {
                return ("发现异常", ApexStyle.error)
            }
            if report.hasWarnings {
                return ("存在提示", ApexStyle.warning)
            }
            if report.isComplete {
                return ("链路健康", ApexStyle.success)
            }
            return ("准备就绪", ApexStyle.secondary)
        }()

        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .monospacedDigit()
            .foregroundColor(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .overlay(Capsule().stroke(color.opacity(0.35), lineWidth: 0.75))
    }

    // MARK: - Progress Strip

    private var progressSummaryStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if isRunning {
                    ApexMiniSpinner(size: 10, lineWidth: 1.5, tint: ApexStyle.accent)
                } else {
                    Image(systemName: report.hasFailures ? "exclamationmark.octagon.fill" : (report.hasWarnings ? "exclamationmark.triangle.fill" : "checkmark.seal.fill"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(report.hasFailures ? ApexStyle.error : (report.hasWarnings ? ApexStyle.warning : ApexStyle.success))
                }

                Text(report.overallSummaryText)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(ApexStyle.primary)
                    .lineLimit(1)

                Spacer()

                Text("总耗时 \(report.totalDurationMs) ms")
                    .font(.system(size: 10.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(ApexStyle.secondary)
            }

            ApexLinearProgressBar(
                value: Double(report.completedStageCount) / 5.0,
                tint: report.hasFailures ? ApexStyle.error : (report.hasWarnings ? ApexStyle.warning : ApexStyle.accent),
                height: 5
            )
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, 8)
        .background(ApexStyle.surface)
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: ApexStyle.s2) {
            if let feedback = copyFeedback {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(ApexStyle.success)
                    Text(feedback)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(ApexStyle.primary)
                        .lineLimit(1)
                }
            } else {
                Text("导出报告默认自动脱敏主机名、用户名与解析 IP")
                    .font(.system(size: 10.5))
                    .foregroundColor(ApexStyle.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: ApexStyle.s2)

            ApexActionButton(
                "复制脱敏报告",
                icon: "doc.on.doc",
                tint: ApexStyle.secondary,
                size: .regular
            ) {
                let markdown = report.formatMarkdownReport(redacted: true)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(markdown, forType: .string)
                copyFeedback = "已复制脱敏报告"
            }
            .accessibilityIdentifier("connectionDoctor.copyRedactedReport")

            ApexActionButton(
                "重新诊断",
                icon: "arrow.clockwise",
                tint: ApexStyle.accent,
                size: .regular
            ) {
                copyFeedback = nil
                startDiagnosis()
            }
            .disabled(isRunning)
            .accessibilityIdentifier("connectionDoctor.rerun")

            ApexActionButton(
                "完成",
                tint: ApexStyle.accent,
                size: .regular,
                isProminent: true
            ) {
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, 10)
        .background(ApexStyle.subtleSurface.opacity(0.55))
    }

    // MARK: - Execution

    private func startDiagnosis() {
        diagnosisTask?.cancel()
        diagnosisGeneration &+= 1
        let expectedGeneration = diagnosisGeneration
        report = SSHConnectionDoctor.makeInitialReport(for: session)
        isRunning = true

        let targetSession = session
        let pool = availableSessions
        let runner = doctor

        diagnosisTask = Task {
            let finalReport = await runner.diagnose(
                session: targetSession,
                availableSessions: pool
            ) { interim in
                Task { @MainActor in
                    guard self.diagnosisGeneration == expectedGeneration else { return }
                    self.report = interim
                }
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self.diagnosisGeneration == expectedGeneration else { return }
                self.report = finalReport
                self.isRunning = false
            }
        }
    }
}

private struct DoctorStageCardView: View {
    let stage: SSHDoctorStageResult
    let onCopyCommand: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                statusIconView
                    .frame(width: 18, height: 18)

                Text("\(stage.kind.rawValue). \(stage.kind.title)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(ApexStyle.primary)
                    .lineLimit(1)

                Spacer(minLength: 6)

                if let ms = stage.latencyMs {
                    Text("\(ms) ms")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundColor(statusColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(statusColor.opacity(0.12), in: Capsule())
                }
            }

            Text(stage.detail)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundColor(stage.status == .skipped ? ApexStyle.secondary.opacity(0.75) : ApexStyle.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if let remediation = stage.remediation, !remediation.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "wrench.and.screwdriver.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(stage.status == .failed ? ApexStyle.error : ApexStyle.warning)
                        .padding(.top, 2)

                    VStack(alignment: .leading, spacing: 6) {
                        Text(remediation)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(ApexStyle.primary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)

                        if let inlineCommand = Self.extractBacktickedSnippet(from: remediation) {
                            HStack(spacing: 6) {
                                Text(inlineCommand)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundColor(ApexStyle.accent)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(ApexStyle.surface, in: RoundedRectangle(cornerRadius: 4))

                                ApexActionButton("复制指令", icon: "doc.on.doc", tint: ApexStyle.accent, size: .small) {
                                    onCopyCommand(inlineCommand)
                                }
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(8)
                .background(
                    (stage.status == .failed ? ApexStyle.error : ApexStyle.warning).opacity(0.10),
                    in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                        .stroke((stage.status == .failed ? ApexStyle.error : ApexStyle.warning).opacity(0.28), lineWidth: 0.75)
                )
            }
        }
        .padding(10)
        .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.cardRadius))
        .overlay(
            RoundedRectangle(cornerRadius: ApexStyle.cardRadius)
                .stroke(borderColor, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var statusIconView: some View {
        switch stage.status {
        case .pending:
            Image(systemName: "circle.dotted")
                .font(.system(size: 13))
                .foregroundColor(ApexStyle.secondary.opacity(0.6))
        case .running:
            ApexMiniSpinner(size: 13, lineWidth: 1.8, tint: ApexStyle.accent)
        case .passed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14))
                .foregroundColor(ApexStyle.success)
        case .warning:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14))
                .foregroundColor(ApexStyle.warning)
        case .failed:
            Image(systemName: "xmark.octagon.fill")
                .font(.system(size: 14))
                .foregroundColor(ApexStyle.error)
        case .skipped:
            Image(systemName: "minus.circle")
                .font(.system(size: 13))
                .foregroundColor(ApexStyle.secondary.opacity(0.55))
        }
    }

    private var statusColor: Color {
        switch stage.status {
        case .passed: return ApexStyle.success
        case .warning: return ApexStyle.warning
        case .failed: return ApexStyle.error
        case .running: return ApexStyle.accent
        case .pending, .skipped: return ApexStyle.secondary
        }
    }

    private var borderColor: Color {
        switch stage.status {
        case .failed: return ApexStyle.error.opacity(0.45)
        case .warning: return ApexStyle.warning.opacity(0.4)
        case .running: return ApexStyle.accent.opacity(0.45)
        case .passed: return ApexStyle.success.opacity(0.25)
        case .pending, .skipped: return ApexStyle.border.opacity(0.55)
        }
    }

    private static func extractBacktickedSnippet(from text: String) -> String? {
        guard let firstTick = text.firstIndex(of: "`") else { return nil }
        let rest = text[text.index(after: firstTick)...]
        guard let secondTick = rest.firstIndex(of: "`") else { return nil }
        let snippet = String(rest[..<secondTick]).trimmingCharacters(in: .whitespacesAndNewlines)
        return snippet.isEmpty ? nil : snippet
    }
}
