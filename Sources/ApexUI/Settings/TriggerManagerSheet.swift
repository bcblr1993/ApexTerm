import SwiftUI
import ApexCore

/// Match preview entry returned by the Trigger Manager live sandbox.
public struct TriggerSandboxMatch: Identifiable, Equatable, Sendable {
    public let id: Int
    public let location: Int
    public let length: Int
    public let matchedText: String

    public init(id: Int, location: Int, length: Int, matchedText: String) {
        self.id = id
        self.location = location
        self.length = length
        self.matchedText = matchedText
    }
}

/// Visual Trigger CRUD manager, ops preset importer, and live log regex preview sandbox.
public struct TriggerManagerSheet: View {
    @ObservedObject private var store: SessionStore
    @ObservedObject private var settings: AppSettings
    @Environment(\.dismiss) private var dismiss

    @State private var selectedTriggerID: UUID?
    @State private var editingTrigger: Trigger?
    @State private var isCreatingNew = false
    @State private var isConfirmingAutoResponse = false
    @State private var sandboxLogText: String = Self.defaultSandboxLogText
    @State private var statusMessage: String?

    public static let defaultSandboxLogText = """
    2026-12-01 10:15:02 [INFO] nginx: HTTP/1.1 200 OK upstream=198.51.100.5:8080
    2026-12-01 10:15:08 [ERROR] gateway: upstream returned HTTP/1.1 502 Bad Gateway
    2026-12-01 10:15:11 [CRIT] kernel: Out of memory: Killed process 4128 (java)
    2026-12-01 10:15:14 [FATAL] worker: panic: runtime error: invalid memory address
    2026-12-01 10:15:19 [WARN] disk: write failed: No space left on device (ENOSPC)
    """

    public init(store: SessionStore = .shared, settings: AppSettings = .shared) {
        self._store = ObservedObject(wrappedValue: store)
        self._settings = ObservedObject(wrappedValue: settings)
    }

    private var selectedTrigger: Trigger? {
        store.triggers.first(where: { $0.id == selectedTriggerID }) ?? store.triggers.first
    }

    private var sandboxMatches: [TriggerSandboxMatch] {
        guard let target = selectedTrigger else { return [] }
        return Self.previewMatches(
            pattern: target.regexPattern,
            caseSensitive: target.isCaseSensitive,
            in: sandboxLogText
        )
    }

    /// Evaluates a regex against `sampleText` for live sandbox previewing.
    public static func previewMatches(
        pattern: String,
        caseSensitive: Bool,
        in sampleText: String
    ) -> [TriggerSandboxMatch] {
        let probe = Trigger(
            name: "preview",
            regexPattern: pattern,
            isCaseSensitive: caseSensitive,
            action: .highlight(colorHex: "#FF9F0A")
        )
        return probe.previewMatches(in: sampleText).enumerated().map { idx, item in
            TriggerSandboxMatch(
                id: idx,
                location: item.range.location,
                length: item.range.length,
                matchedText: item.matchedText
            )
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            autoResponsePolicyBanner
            Divider()
            mainSplitContent
            Divider()
            footerBar
        }
        .frame(minWidth: 580, idealWidth: 760, minHeight: 440, idealHeight: 560)
        .background(ApexStyle.surface)
        .onAppear {
            if selectedTriggerID == nil {
                selectedTriggerID = store.triggers.first?.id
            }
        }
        .sheet(isPresented: $isCreatingNew) {
            TriggerRuleEditorSheet(
                existingTrigger: nil,
                availableGroups: existingFolderNames
            ) { newTrigger in
                store.addTrigger(newTrigger)
                selectedTriggerID = newTrigger.id
                if case .sendResponse = newTrigger.action, !settings.triggerAutoResponseEnabled {
                    DispatchQueue.main.async {
                        isConfirmingAutoResponse = true
                    }
                }
            }
            .apexTheme()
        }
        .sheet(item: $editingTrigger) { trigger in
            TriggerRuleEditorSheet(
                existingTrigger: trigger,
                availableGroups: existingFolderNames
            ) { updated in
                store.updateTrigger(updated)
                selectedTriggerID = updated.id
                if case .sendResponse = updated.action, !settings.triggerAutoResponseEnabled {
                    DispatchQueue.main.async {
                        isConfirmingAutoResponse = true
                    }
                }
            }
            .apexTheme()
        }
        .alert(L10n.triggerAutoResponseConfirmTitle, isPresented: $isConfirmingAutoResponse) {
            Button(L10n.cancel, role: .cancel) {}
            Button(L10n.triggerAutoResponseConfirmAction, role: .destructive) {
                settings.triggerAutoResponseEnabled = true
            }
        } message: {
            Text(L10n.triggerAutoResponseConfirmMessage)
        }
    }

    private var existingFolderNames: [String] {
        Array(Set(store.sessions.compactMap {
            let trimmed = $0.folder?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        })).sorted()
    }

    private var headerBar: some View {
        HStack(spacing: ApexStyle.s3) {
            Image(systemName: "wand.and.stars")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(ApexStyle.accent)
                .frame(width: 36, height: 36)
                .background(ApexStyle.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: ApexStyle.cardRadius))

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.triggerManagerTitle)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(ApexStyle.primary)
                Text(L10n.triggerManagerSubtitle)
                    .font(.caption)
                    .foregroundStyle(ApexStyle.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: ApexStyle.s2)

            Menu {
                Button {
                    let count = store.importPresetTriggers(Trigger.opsPresets)
                    statusMessage = L10n.triggerImportAllPresetsSummary(count)
                    if selectedTriggerID == nil {
                        selectedTriggerID = store.triggers.first?.id
                    }
                } label: {
                    Label(L10n.triggerImportAllPresetsMenuLabel(Trigger.opsPresets.count), systemImage: "tray.and.arrow.down.fill")
                }

                Divider()

                ForEach(Trigger.opsPresets) { preset in
                    Button {
                        let count = store.importPresetTriggers([preset])
                        statusMessage = L10n.triggerImportSinglePresetSummary(name: preset.name, importedCount: count)
                        selectedTriggerID = store.triggers.first(where: { $0.name == preset.name })?.id ?? preset.id
                    } label: {
                        Text(preset.name)
                    }
                }
            } label: {
                ApexActionButton(
                    L10n.triggerImportPresetsButton,
                    icon: "sparkles.rectangle.stack",
                    tint: ApexStyle.secondary,
                    size: .small
                ) {}
                    .allowsHitTesting(false)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel(L10n.triggerImportPresetsButton)

            ApexActionButton(
                L10n.triggerNewButton,
                icon: "plus",
                tint: ApexStyle.accent,
                size: .small,
                isProminent: true
            ) {
                isCreatingNew = true
            }

            ApexIconButton(icon: "xmark", label: L10n.closeWindow, size: 26, iconSize: 11) {
                dismiss()
            }
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, ApexStyle.s3)
    }

    private var autoResponsePolicyBanner: some View {
        HStack(spacing: ApexStyle.s3) {
            Toggle(L10n.triggerAutoResponseLabel, isOn: Binding(
                get: { settings.triggerAutoResponseEnabled },
                set: { newValue in
                    if newValue {
                        isConfirmingAutoResponse = true
                    } else {
                        settings.triggerAutoResponseEnabled = false
                    }
                }
            ))
            .font(.system(size: 12, weight: .medium))

            Spacer()

            if let statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(ApexStyle.accent)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, ApexStyle.s2)
        .background(ApexStyle.subtleSurface.opacity(0.6))
    }

    private var mainSplitContent: some View {
        HSplitView {
            triggerListPane
                .frame(minWidth: 280, idealWidth: 370)
            sandboxPane
                .frame(minWidth: 260, idealWidth: 360)
        }
    }

    private var triggerListPane: some View {
        Group {
            if store.triggers.isEmpty {
                VStack(spacing: ApexStyle.s2) {
                    Image(systemName: "wand.and.stars.inverse")
                        .font(.system(size: 28))
                        .foregroundStyle(ApexStyle.secondary)
                    Text(L10n.triggerEmptyTitle)
                        .font(.headline)
                    Text(L10n.triggerEmptySubtitle)
                        .font(.caption)
                        .foregroundStyle(ApexStyle.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, ApexStyle.s4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: ApexStyle.s2) {
                        ForEach(store.triggers) { trigger in
                            triggerRow(trigger)
                        }
                    }
                    .padding(ApexStyle.s3)
                }
            }
        }
    }

    private func triggerRow(_ trigger: Trigger) -> some View {
        let isSelected = selectedTrigger?.id == trigger.id
        return HStack(alignment: .top, spacing: ApexStyle.s2) {
            Toggle("", isOn: Binding(
                get: { trigger.isEnabled },
                set: { _ in store.toggleTrigger(id: trigger.id) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .padding(.top, 3)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(trigger.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(trigger.isEnabled ? ApexStyle.primary : ApexStyle.secondary)
                        .lineLimit(1)

                    actionBadge(for: trigger.action)

                    if let env = trigger.environmentFilter {
                        Text(env.badgeText)
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background((Color(hex: env.colorHex) ?? ApexStyle.accent).opacity(0.18), in: Capsule())
                            .foregroundStyle(Color(hex: env.colorHex) ?? ApexStyle.accent)
                    }

                    if let group = trigger.groupFilter {
                        Text(group)
                            .font(.system(size: 9, weight: .medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(ApexStyle.subtleSurface, in: Capsule())
                            .foregroundStyle(ApexStyle.secondary)
                            .lineLimit(1)
                    }
                }

                Text(trigger.regexPattern)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(ApexStyle.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: ApexStyle.s1)

            HStack(spacing: 4) {
                ApexIconButton(icon: "pencil", label: L10n.triggerEditAction, size: 24, iconSize: 11) {
                    editingTrigger = trigger
                }
                ApexIconButton(icon: "trash", label: L10n.triggerDeleteAction, size: 24, iconSize: 11, tint: ApexStyle.error) {
                    store.deleteTrigger(id: trigger.id)
                    if selectedTriggerID == trigger.id {
                        selectedTriggerID = store.triggers.first?.id
                    }
                }
            }
        }
        .padding(ApexStyle.sRow)
        .background(
            RoundedRectangle(cornerRadius: ApexStyle.cardRadius)
                .fill(isSelected ? ApexStyle.accent.opacity(0.10) : ApexStyle.subtleSurface.opacity(0.7))
        )
        .overlay(
            RoundedRectangle(cornerRadius: ApexStyle.cardRadius)
                .stroke(isSelected ? ApexStyle.accent.opacity(0.45) : ApexStyle.border.opacity(0.55), lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            selectedTriggerID = trigger.id
        }
    }

    @ViewBuilder
    private func actionBadge(for action: TriggerAction) -> some View {
        switch action {
        case .highlight(let hex):
            HStack(spacing: 4) {
                Circle()
                    .fill(Color(hex: hex) ?? ApexStyle.accent)
                    .frame(width: 7, height: 7)
                Text(L10n.triggerActionHighlight)
            }
            .font(.system(size: 9.5, weight: .medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background((Color(hex: hex) ?? ApexStyle.accent).opacity(0.14), in: Capsule())
            .foregroundStyle(ApexStyle.primary)
        case .notify:
            Text(L10n.triggerActionNotify)
                .font(.system(size: 9.5, weight: .medium))
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(ApexStyle.warning.opacity(0.16), in: Capsule())
                .foregroundStyle(ApexStyle.warning)
        case .sendResponse:
            Text(L10n.triggerActionSendResponse)
                .font(.system(size: 9.5, weight: .medium))
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(ApexStyle.error.opacity(0.16), in: Capsule())
                .foregroundStyle(ApexStyle.error)
        }
    }

    private var sandboxPane: some View {
        VStack(alignment: .leading, spacing: ApexStyle.s2) {
            HStack {
                Text(L10n.triggerSandboxTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                let matches = sandboxMatches
                Text(L10n.triggerSandboxMatchSummary(matches.count))
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(matches.isEmpty ? ApexStyle.subtleSurface : ApexStyle.success.opacity(0.16), in: Capsule())
                    .foregroundStyle(matches.isEmpty ? ApexStyle.secondary : ApexStyle.success)
            }

            if let selected = selectedTrigger {
                HStack(spacing: 6) {
                    Text(selected.name)
                        .font(.caption.bold())
                    Text(selected.regexPattern)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(ApexStyle.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            TextEditor(text: $sandboxLogText)
                .font(.system(size: 11.5, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(ApexStyle.subtleSurface, in: RoundedRectangle(cornerRadius: ApexStyle.controlRadius))
                .overlay(
                    RoundedRectangle(cornerRadius: ApexStyle.controlRadius)
                        .stroke(ApexStyle.border, lineWidth: 0.75)
                )

            if !sandboxMatches.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(sandboxMatches) { item in
                            Text(item.matchedText)
                                .font(.system(size: 10.5, design: .monospaced))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(ApexStyle.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: ApexStyle.badgeRadius))
                                .foregroundStyle(ApexStyle.accent)
                        }
                    }
                }
                .frame(height: 24)
            }
        }
        .padding(ApexStyle.s3)
    }

    private var footerBar: some View {
        HStack {
            let enabledCount = store.triggers.filter(\.isEnabled).count
            Text(L10n.triggerRulesSummary(enabled: enabledCount, total: store.triggers.count))
                .font(.caption)
                .foregroundStyle(ApexStyle.secondary)
            Spacer()
            ApexActionButton(L10n.closeWindow, tint: ApexStyle.accent, size: .regular, isProminent: true) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, ApexStyle.s4)
        .padding(.vertical, ApexStyle.s3)
    }
}

private struct TriggerRuleEditorSheet: View {
    enum ActionKind: String, CaseIterable, Identifiable {
        case highlight
        case notify
        case sendResponse
        var id: String { rawValue }
        var label: String {
            switch self {
            case .highlight: return L10n.triggerActionHighlight
            case .notify: return L10n.triggerActionNotify
            case .sendResponse: return L10n.triggerActionSendResponse
            }
        }
    }

    @Environment(\.dismiss) private var dismiss

    let existingTrigger: Trigger?
    let availableGroups: [String]
    let onSave: (Trigger) -> Void

    @State private var name: String = ""
    @State private var regexPattern: String = ""
    @State private var isCaseSensitive: Bool = false
    @State private var actionKind: ActionKind = .highlight
    @State private var colorHex: String = "#FF453A"
    @State private var notifyTitle: String = ""
    @State private var responseText: String = ""
    @State private var cooldownSeconds: Double = Trigger.defaultCooldownSeconds
    @State private var environmentFilter: EnvironmentTier? = nil
    @State private var groupFilter: String = ""
    @State private var isEnabled: Bool = true

    private var isRegexValid: Bool {
        Trigger.isValidRegex(regexPattern, caseSensitive: isCaseSensitive)
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && isRegexValid
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(existingTrigger == nil ? L10n.triggerCreateTitle : L10n.triggerEditTitle)
                    .font(.headline)
                Spacer()
                ApexIconButton(icon: "xmark", label: L10n.closeWindow, size: 24, iconSize: 11) {
                    dismiss()
                }
            }
            .padding(.horizontal, ApexStyle.s4)
            .padding(.vertical, ApexStyle.s3)

            Divider()

            Form {
                Section {
                    TextField(L10n.triggerNameLabel, text: $name)
                    VStack(alignment: .leading, spacing: 4) {
                        TextField(L10n.triggerRegexLabel, text: $regexPattern)
                            .font(.system(.body, design: .monospaced))
                        if !regexPattern.isEmpty && !isRegexValid {
                            Text(L10n.triggerInvalidRegexHint)
                                .font(.caption)
                                .foregroundStyle(ApexStyle.error)
                        }
                    }
                    Toggle(L10n.triggerCaseSensitiveLabel, isOn: $isCaseSensitive)
                    Toggle(L10n.triggerEnabledLabel, isOn: $isEnabled)
                }

                Section {
                    Picker(L10n.triggerActionTypeLabel, selection: $actionKind) {
                        ForEach(ActionKind.allCases) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }

                    switch actionKind {
                    case .highlight:
                        TextField(L10n.triggerHighlightColorLabel, text: $colorHex)
                            .font(.system(.body, design: .monospaced))
                    case .notify:
                        TextField(L10n.triggerNotifyTitleLabel, text: $notifyTitle)
                    case .sendResponse:
                        TextField(L10n.triggerResponseTextLabel, text: $responseText)
                            .font(.system(.body, design: .monospaced))
                    }

                    Stepper(value: $cooldownSeconds, in: 0...120, step: 1) {
                        Text("\(L10n.triggerCooldownLabel): \(Int(cooldownSeconds))s")
                            .monospacedDigit()
                    }
                }

                Section {
                    Picker(L10n.triggerEnvironmentFilterLabel, selection: $environmentFilter) {
                        Text(L10n.triggerScopeAllEnvironments).tag(EnvironmentTier?.none)
                        ForEach(EnvironmentTier.allCases) { tier in
                            Text(tier.displayName).tag(EnvironmentTier?.some(tier))
                        }
                    }

                    HStack {
                        TextField(L10n.triggerGroupFilterLabel, text: $groupFilter, prompt: Text(L10n.triggerGroupFilterPlaceholder))
                        if !availableGroups.isEmpty {
                            Menu {
                                Button(L10n.triggerScopeAllGroups) { groupFilter = "" }
                                Divider()
                                ForEach(availableGroups, id: \.self) { group in
                                    Button(group) { groupFilter = group }
                                }
                            } label: {
                                ApexMenuTrigger(icon: "folder", label: L10n.triggerScopeAllGroups, size: 24, iconSize: 11)
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                        }
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                ApexActionButton(L10n.cancel, tint: ApexStyle.secondary, size: .regular) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                ApexActionButton(L10n.save, tint: ApexStyle.accent, size: .regular, isProminent: true) {
                    let action: TriggerAction
                    switch actionKind {
                    case .highlight:
                        let cleanHex = colorHex.trimmingCharacters(in: .whitespacesAndNewlines)
                        action = .highlight(colorHex: cleanHex.isEmpty ? "#FF453A" : cleanHex)
                    case .notify:
                        let cleanTitle = notifyTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                        action = .notify(title: cleanTitle.isEmpty ? name : cleanTitle)
                    case .sendResponse:
                        action = .sendResponse(text: responseText)
                    }
                    let result = Trigger(
                        id: existingTrigger?.id ?? UUID(),
                        name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                        regexPattern: regexPattern,
                        isCaseSensitive: isCaseSensitive,
                        action: action,
                        isEnabled: isEnabled,
                        cooldownSeconds: cooldownSeconds,
                        environmentFilter: environmentFilter,
                        groupFilter: groupFilter
                    )
                    onSave(result)
                    dismiss()
                }
                .disabled(!canSave)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, ApexStyle.s4)
            .padding(.vertical, ApexStyle.s3)
        }
        .frame(width: 480, height: 470)
        .background(ApexStyle.surface)
        .onAppear {
            guard let existing = existingTrigger else { return }
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                name = existing.name
                regexPattern = existing.regexPattern
                isCaseSensitive = existing.isCaseSensitive
                isEnabled = existing.isEnabled
                cooldownSeconds = existing.cooldownSeconds
                environmentFilter = existing.environmentFilter
                groupFilter = existing.groupFilter ?? ""
                switch existing.action {
                case .highlight(let hex):
                    actionKind = .highlight
                    colorHex = hex
                case .notify(let title):
                    actionKind = .notify
                    notifyTitle = title
                case .sendResponse(let text):
                    actionKind = .sendResponse
                    responseText = text
                }
            }
        }
    }
}
