import SwiftUI
import AppKit
import CoreText
import ApexCore

/// High-performance native AppKit Terminal View wrapper for SwiftUI with 120Hz ProMotion support
public struct TerminalRepresentable: NSViewRepresentable {
    public let ringBuffer: TerminalRingBuffer
    public var isFocused: Bool = false
    public var onFocus: (() -> Void)? = nil
    public var isCopyOnSelectEnabled: Bool = true
    public var triggers: [Trigger] = []
    public var onResize: ((Int, Int) -> Void)? = nil
    public var onFileDrop: ((URL) -> Void)? = nil
    public var onTriggerSendResponse: ((String) -> Void)? = nil
    public var multilinePasteGuardEnabled: Bool = true
    public var prodPasteGuardEnabled: Bool = true
    public var isProductionEnvironment: Bool = false
    public var ligaturesEnabled: Bool = false
    public var lineHeightMultiple: CGFloat = 1.0
    public var environmentWatermarkText: String? = nil
    public var onExportTranscript: (() -> Void)? = nil
    public var onCloseCurrentSession: (() -> Void)? = nil
    public var onCloseAllSessions: (() -> Void)? = nil
    public let onInput: (Data) -> Void
    
    public init(
        ringBuffer: TerminalRingBuffer,
        isFocused: Bool = false,
        onFocus: (() -> Void)? = nil,
        isCopyOnSelectEnabled: Bool = true,
        triggers: [Trigger] = [],
        onResize: ((Int, Int) -> Void)? = nil,
        onFileDrop: ((URL) -> Void)? = nil,
        onTriggerSendResponse: ((String) -> Void)? = nil,
        multilinePasteGuardEnabled: Bool = true,
        prodPasteGuardEnabled: Bool = true,
        isProductionEnvironment: Bool = false,
        ligaturesEnabled: Bool = false,
        lineHeightMultiple: CGFloat = 1.0,
        environmentWatermarkText: String? = nil,
        onExportTranscript: (() -> Void)? = nil,
        onCloseCurrentSession: (() -> Void)? = nil,
        onCloseAllSessions: (() -> Void)? = nil,
        onInput: @escaping (Data) -> Void
    ) {
        self.ringBuffer = ringBuffer
        self.isFocused = isFocused
        self.onFocus = onFocus
        self.isCopyOnSelectEnabled = isCopyOnSelectEnabled
        self.triggers = triggers
        self.onResize = onResize
        self.onFileDrop = onFileDrop
        self.onTriggerSendResponse = onTriggerSendResponse
        self.multilinePasteGuardEnabled = multilinePasteGuardEnabled
        self.prodPasteGuardEnabled = prodPasteGuardEnabled
        self.isProductionEnvironment = isProductionEnvironment
        self.ligaturesEnabled = ligaturesEnabled
        self.lineHeightMultiple = lineHeightMultiple
        self.environmentWatermarkText = environmentWatermarkText
        self.onExportTranscript = onExportTranscript
        self.onCloseCurrentSession = onCloseCurrentSession
        self.onCloseAllSessions = onCloseAllSessions
        self.onInput = onInput
    }
    
    public func makeNSView(context: Context) -> NativeTerminalScrollView {
        let scrollView = NativeTerminalScrollView()
        scrollView.requestsInitialFocus = isFocused
        scrollView.terminalView.onInput = onInput
        scrollView.terminalView.onTriggerSendResponse = onTriggerSendResponse
        scrollView.terminalView.ringBuffer = ringBuffer
        scrollView.terminalView.setTriggers(triggers)
        scrollView.terminalView.isCopyOnSelectEnabled = isCopyOnSelectEnabled
        scrollView.terminalView.multilinePasteGuardEnabled = multilinePasteGuardEnabled
        scrollView.terminalView.prodPasteGuardEnabled = prodPasteGuardEnabled
        scrollView.terminalView.isProductionEnvironment = isProductionEnvironment
        scrollView.terminalView.ligaturesEnabled = ligaturesEnabled
        scrollView.terminalView.lineHeightMultiple = lineHeightMultiple
        scrollView.terminalView.environmentWatermarkText = environmentWatermarkText
        scrollView.terminalView.onResize = onResize
        scrollView.terminalView.onFileDrop = onFileDrop
        scrollView.terminalView.onFocus = onFocus
        scrollView.terminalView.onExportTranscript = onExportTranscript
        scrollView.terminalView.onCloseCurrentSession = onCloseCurrentSession
        scrollView.terminalView.onCloseAllSessions = onCloseAllSessions
        context.coordinator.scrollView = scrollView
        context.coordinator.wasFocused = isFocused
        
        // 120Hz Coalesced real-time listener scoped by view owner token
        scrollView.terminalView.bindUpdateHandler(to: ringBuffer)
        
        // Immediate full rehydration of any existing buffer content (fixes blank pane after split)
        scrollView.terminalView.refresh()
        
        // Auto-focus if this pane is focused and sync initial PTY window size
        DispatchQueue.main.async {
            if isFocused, let window = scrollView.window {
                // Initial mounting can finish after the user starts editing a path or search field.
                // Do not let this deferred first focus overwrite an existing editing responder.
                let isEditingControl = (window.firstResponder as? NSTextView)?.isFieldEditor == true
                    || window.firstResponder is NSTextField
                if !isEditingControl { window.makeFirstResponder(scrollView.terminalView) }
            }
            scrollView.terminalView.notifyDimensionsChangedIfNeeded(immediate: true)
            if scrollView.terminalView.ringBuffer?.isInAlternateScreen != true {
                scrollView.terminalView.scrollToBottom(forceLayout: true)
            }
        }
        
        return scrollView
    }
    
    public func updateNSView(_ nsView: NativeTerminalScrollView, context: Context) {
        let terminal = nsView.terminalView
        nsView.requestsInitialFocus = isFocused
        let bufferChanged = terminal.ringBuffer !== ringBuffer
        if bufferChanged {
            terminal.ringBuffer = ringBuffer
        }
        terminal.onInput = onInput
        terminal.onTriggerSendResponse = onTriggerSendResponse
        terminal.setTriggers(triggers)
        terminal.isCopyOnSelectEnabled = isCopyOnSelectEnabled
        terminal.multilinePasteGuardEnabled = multilinePasteGuardEnabled
        terminal.prodPasteGuardEnabled = prodPasteGuardEnabled
        terminal.isProductionEnvironment = isProductionEnvironment
        terminal.onResize = onResize
        terminal.onFileDrop = onFileDrop
        terminal.onFocus = onFocus
        terminal.onExportTranscript = onExportTranscript
        terminal.onCloseCurrentSession = onCloseCurrentSession
        terminal.onCloseAllSessions = onCloseAllSessions

        let appearanceChanged = terminal.applyBatchedAppearanceUpdate(
            ligaturesEnabled: ligaturesEnabled,
            lineHeightMultiple: lineHeightMultiple,
            environmentWatermarkText: environmentWatermarkText,
            applyImmediately: false
        )
        
        terminal.bindUpdateHandler(to: ringBuffer)
        
        let needsRehydrate = (terminal.textStorage?.length ?? 0) == 0 && (ringBuffer.totalCommittedCount > 0 || !ringBuffer.currentActiveLine.isEmpty)
        let shouldFocus = isFocused && (!context.coordinator.wasFocused || bufferChanged)
        context.coordinator.wasFocused = isFocused
        if appearanceChanged || needsRehydrate || shouldFocus || bufferChanged {
            DispatchQueue.main.async { [weak terminal, weak nsView] in
                guard let terminal else { return }
                if appearanceChanged {
                    terminal.applyAppSettings()
                } else if needsRehydrate {
                    terminal.refresh()
                }
                terminal.notifyDimensionsChangedIfNeeded(immediate: false)
                if shouldFocus, let window = nsView?.window, window.firstResponder != terminal {
                    window.makeFirstResponder(terminal)
                }
            }
        }
    }
    
    public static func dismantleNSView(_ nsView: NativeTerminalScrollView, coordinator: Coordinator) {
        coordinator.scrollView = nil
        nsView.tearDown()
    }
    
    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }
    
    public class Coordinator {
        var scrollView: NativeTerminalScrollView?
        var wasFocused = false
    }
}

/// Floating Find Bar overlay for Terminal with search field, Aa/Regex toggles, match count and navigation
public final class TerminalFindBarView: NSView, NSTextFieldDelegate {
    public weak var terminalView: NativeTerminalView?
    
    public let searchField = NSTextField()
    public let caseSensitiveButton = NSButton()
    public let regexButton = NSButton()
    public let matchLabel = NSTextField(labelWithString: "")
    public let prevButton = NSButton()
    public let nextButton = NSButton()
    public let closeButton = NSButton()
    public private(set) var showsInvalidRegexBadge: Bool = false

    public var isCaseSensitive: Bool {
        get { caseSensitiveButton.state == .on }
        set {
            caseSensitiveButton.state = newValue ? .on : .off
            terminalView?.isFindCaseSensitive = newValue
            applyTheme()
            updateSearch()
        }
    }

    public var isRegexEnabled: Bool {
        get { regexButton.state == .on }
        set {
            regexButton.state = newValue ? .on : .off
            terminalView?.isFindRegexEnabled = newValue
            applyTheme()
            updateSearch()
        }
    }
    
    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented", file: #fileID)
    }
    
    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if AppSettings.shared.followsSystemAppearance {
            applyTheme()
        }
    }

    public func applyTheme() {
        let followsSystem = AppSettings.shared.followsSystemAppearance
        appearance = followsSystem ? nil : NSAppearance(named: AppSettings.shared.themePreset.isDark ? .darkAqua : .aqua)
        let p = NativeTerminalView.resolvedThemePreset(for: effectiveAppearance).palette
        layer?.backgroundColor = NSColor(hex: p.surface)?.cgColor
        layer?.borderColor = NSColor(hex: p.border)?.cgColor
        searchField.backgroundColor = NSColor(hex: p.sidebar) ?? .controlBackgroundColor
        searchField.textColor = NSColor(hex: p.foreground)
        matchLabel.textColor = showsInvalidRegexBadge ? .systemRed : NSColor(hex: p.secondary)
        for button in [prevButton, nextButton, closeButton] {
            button.contentTintColor = NSColor(hex: p.foreground)
        }
        styleToggleButton(caseSensitiveButton, isActive: caseSensitiveButton.state == .on, isInvalid: false, palette: p)
        styleToggleButton(regexButton, isActive: regexButton.state == .on, isInvalid: showsInvalidRegexBadge, palette: p)
    }

    private func styleToggleButton(_ button: NSButton, isActive: Bool, isInvalid: Bool, palette: ThemePalette) {
        button.wantsLayer = true
        button.layer?.cornerRadius = 4
        let accent = NSColor(hex: palette.accent) ?? .controlAccentColor
        if isInvalid {
            button.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.18).cgColor
            button.layer?.borderWidth = 1
            button.layer?.borderColor = NSColor.systemRed.cgColor
            button.contentTintColor = .systemRed
        } else if isActive {
            button.layer?.backgroundColor = accent.withAlphaComponent(0.22).cgColor
            button.layer?.borderWidth = 1
            button.layer?.borderColor = accent.withAlphaComponent(0.7).cgColor
            button.contentTintColor = accent
        } else {
            button.layer?.backgroundColor = NSColor.clear.cgColor
            button.layer?.borderWidth = 0
            button.layer?.borderColor = nil
            button.contentTintColor = NSColor(hex: palette.secondary) ?? .secondaryLabelColor
        }
        let titleColor = button.contentTintColor ?? .secondaryLabelColor
        button.attributedTitle = NSAttributedString(
            string: button.title,
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: isActive ? .semibold : .regular),
                .foregroundColor: titleColor
            ]
        )
    }

    private func setupUI() {
        let initialPalette = NativeTerminalView.resolvedThemePreset(for: effectiveAppearance).palette
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor
        layer?.backgroundColor = NSColor(hex: initialPalette.surface)?.cgColor
        
        searchField.placeholderString = "查找 (⌘F)..."
        searchField.isBezeled = false
        searchField.drawsBackground = true
        searchField.backgroundColor = NSColor(hex: initialPalette.sidebar) ?? .controlBackgroundColor
        searchField.wantsLayer = true
        searchField.layer?.cornerRadius = 5
        searchField.font = NSFont.systemFont(ofSize: 12)
        searchField.textColor = .labelColor
        searchField.focusRingType = .none
        searchField.delegate = self
        
        matchLabel.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        matchLabel.textColor = .secondaryLabelColor
        matchLabel.alignment = .right
        
        configureToggleButton(caseSensitiveButton, title: "Aa", tooltip: "区分大小写", action: #selector(toggleCaseSensitiveClicked))
        configureToggleButton(regexButton, title: ".*", tooltip: "正则表达式", action: #selector(toggleRegexClicked))
        configureButton(prevButton, symbolName: "chevron.up", tooltip: "上一个 (⇧Enter)", action: #selector(prevClicked))
        configureButton(nextButton, symbolName: "chevron.down", tooltip: "下一个 (Enter)", action: #selector(nextClicked))
        configureButton(closeButton, symbolName: "xmark", tooltip: "关闭 (Esc)", action: #selector(closeClicked))
        
        addSubview(searchField)
        addSubview(caseSensitiveButton)
        addSubview(regexButton)
        addSubview(matchLabel)
        addSubview(prevButton)
        addSubview(nextButton)
        addSubview(closeButton)
        applyTheme()
    }

    private func configureToggleButton(_ btn: NSButton, title: String, tooltip: String, action: Selector) {
        btn.setButtonType(.toggle)
        btn.bezelStyle = .regularSquare
        btn.isBordered = false
        btn.title = title
        btn.toolTip = tooltip
        btn.setAccessibilityLabel(tooltip)
        btn.target = self
        btn.action = action
    }
    
    private func configureButton(_ btn: NSButton, symbolName: String, tooltip: String, action: Selector) {
        btn.bezelStyle = .regularSquare
        btn.isBordered = false
        btn.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)
        btn.imageScaling = .scaleProportionallyDown
        btn.toolTip = tooltip
        btn.target = self
        btn.action = action
        btn.contentTintColor = .secondaryLabelColor
    }
    
    override public func layout() {
        super.layout()
        let h = bounds.height
        let btnW: CGFloat = 20
        let toggleW: CGFloat = 24
        let closeW: CGFloat = 20
        let margin: CGFloat = 6
        let matchW: CGFloat = 52
        
        closeButton.frame = NSRect(x: bounds.width - closeW - margin, y: (h - 20) / 2, width: closeW, height: 20)
        nextButton.frame = NSRect(x: closeButton.frame.minX - btnW - 2, y: (h - 20) / 2, width: btnW, height: 20)
        prevButton.frame = NSRect(x: nextButton.frame.minX - btnW - 2, y: (h - 20) / 2, width: btnW, height: 20)
        matchLabel.frame = NSRect(x: prevButton.frame.minX - matchW - 4, y: (h - 16) / 2, width: matchW, height: 16)
        regexButton.frame = NSRect(x: matchLabel.frame.minX - toggleW - 3, y: (h - 20) / 2, width: toggleW, height: 20)
        caseSensitiveButton.frame = NSRect(x: regexButton.frame.minX - toggleW - 2, y: (h - 20) / 2, width: toggleW, height: 20)
        
        let searchW = caseSensitiveButton.frame.minX - margin - 4
        searchField.frame = NSRect(x: margin, y: (h - 22) / 2, width: max(48, searchW), height: 22)
    }
    
    public func show(withInitialText text: String? = nil) {
        isHidden = false
        if let t = text, !t.isEmpty {
            searchField.stringValue = t
            updateSearch()
        } else if !searchField.stringValue.isEmpty {
            updateSearch()
        }
        window?.makeFirstResponder(searchField)
    }
    
    public func hide() {
        isHidden = true
        showsInvalidRegexBadge = false
        terminalView?.clearFind()
        matchLabel.stringValue = ""
        applyTheme()
        if let term = terminalView {
            window?.makeFirstResponder(term)
        }
    }

    @objc private func toggleCaseSensitiveClicked() {
        terminalView?.isFindCaseSensitive = (caseSensitiveButton.state == .on)
        applyTheme()
        updateSearch()
    }

    @objc private func toggleRegexClicked() {
        terminalView?.isFindRegexEnabled = (regexButton.state == .on)
        applyTheme()
        updateSearch()
    }
    
    @objc private func prevClicked() {
        guard let term = terminalView else { return }
        _ = term.findPrevious()
        updateMatchLabel()
    }
    
    @objc private func nextClicked() {
        guard let term = terminalView else { return }
        _ = term.findNext()
        updateMatchLabel()
    }
    
    @objc private func closeClicked() {
        hide()
    }
    
    private var debounceSearchTask: Task<Void, Never>?

    public func controlTextDidChange(_ obj: Notification) {
        debounceSearchTask?.cancel()
        let bufferLength = terminalView?.textStorage?.length ?? 0
        if bufferLength <= 65_536 {
            updateSearch()
            return
        }
        debounceSearchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled, let self else { return }
            self.updateSearch()
        }
    }
    
    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(insertNewline(_:)) {
            if NSEvent.modifierFlags.contains(.shift) {
                prevClicked()
            } else {
                nextClicked()
            }
            return true
        } else if commandSelector == #selector(cancelOperation(_:)) {
            hide()
            return true
        }
        return false
    }
    
    private func updateSearch() {
        guard let term = terminalView else { return }
        let query = searchField.stringValue
        _ = term.performFind(
            query: query,
            caseSensitive: caseSensitiveButton.state == .on,
            isRegex: regexButton.state == .on,
            scrollToMatch: true
        )
        updateMatchLabel()
    }
    
    public func updateMatchLabel() {
        guard let term = terminalView else {
            showsInvalidRegexBadge = false
            matchLabel.stringValue = ""
            return
        }
        if term.isFindRegexInvalid && !searchField.stringValue.isEmpty {
            showsInvalidRegexBadge = true
            matchLabel.stringValue = "正则无效"
            applyTheme()
            return
        }
        if showsInvalidRegexBadge {
            showsInvalidRegexBadge = false
            applyTheme()
        }
        let total = term.currentMatches.count
        if total == 0 {
            matchLabel.stringValue = searchField.stringValue.isEmpty ? "" : "0 结果"
        } else {
            matchLabel.stringValue = "\(term.currentMatchIndex + 1)/\(total)"
        }
    }

    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isHidden, let win = window else {
            return super.performKeyEquivalent(with: event)
        }
        let responder = win.firstResponder
        let isEditingFindBar = responder === searchField
            || responder === searchField.currentEditor()
            || (responder as? NSView)?.isDescendant(of: self) == true
        guard isEditingFindBar else {
            return super.performKeyEquivalent(with: event)
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if modifiers == [.command], key == "f" {
            win.makeFirstResponder(searchField)
            searchField.selectText(nil)
            return true
        }
        if key == "g", modifiers == [.command] || modifiers == [.command, .shift] {
            if modifiers.contains(.shift) {
                prevClicked()
            } else {
                nextClicked()
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Dedicated Flipped ClipView for Terminal ensuring 1:1 coordinate alignment with NSTextView
/// and preventing negative origin drift or top-line clipping during layout and scrolling.
public final class TerminalClipView: NSClipView {
    override public var isFlipped: Bool { true }
    
    override public func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        rect.origin = constrainPoint(rect.origin, in: proposedBounds.size)
        return rect
    }
    
    override public func scroll(to newOrigin: NSPoint) {
        let constrained = constrainPoint(newOrigin, in: bounds.size)
        super.scroll(to: constrained)
    }
    
    override public func layout() {
        super.layout()
        if let termView = documentView as? NativeTerminalView,
           termView.ringBuffer?.isInAlternateScreen == true {
            if termView.frame.origin != .zero {
                termView.frame.origin = .zero
            }
            if bounds.origin != .zero {
                bounds.origin = .zero
            }
        }
    }
    
    private func constrainPoint(_ p: NSPoint, in size: NSSize) -> NSPoint {
        guard size.height > 0 else { return .zero }
        
        // If terminal is in alternate screen mode (e.g. Vim, less, htop), origin MUST be locked to .zero
        if let termView = documentView as? NativeTerminalView,
           termView.ringBuffer?.isInAlternateScreen == true {
            return .zero
        }
        
        var targetY = p.y
        if let doc = documentView {
            let docHeight = doc.frame.height
            let clipHeight = size.height
            if docHeight <= clipHeight {
                targetY = 0
            } else {
                targetY = min(max(0, targetY), max(0, docHeight - clipHeight))
            }
        } else {
            targetY = max(0, targetY)
        }
        return NSPoint(x: 0, y: targetY)
    }
}

/// Subtle non-interactive translucent environment badge (e.g. `PROD`, `STAGING`) anchored in the viewport corner.
public final class TerminalEnvironmentWatermarkView: NSView {
    private let label = NSTextField(labelWithString: "")

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        layer?.zPosition = 900
        isHidden = true

        label.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.drawsBackground = false
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        addSubview(label)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented", file: #fileID)
    }

    override public func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override public func isAccessibilityElement() -> Bool {
        false
    }

    public func configure(text: String?, theme: TerminalThemePreset) {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            label.stringValue = ""
            isHidden = true
            return
        }

        label.stringValue = trimmed
        let upper = trimmed.uppercased()
        let tint: NSColor
        if upper.contains("PROD") || trimmed.contains("生产") {
            tint = NSColor(hex: "#FF453A") ?? .systemRed
        } else if upper.contains("STAG") || upper.contains("PRE") || upper.contains("UAT") || trimmed.contains("预发") {
            tint = NSColor(hex: "#F59E0B") ?? .systemOrange
        } else {
            tint = NSColor(hex: theme.foregroundColorHex) ?? .secondaryLabelColor
        }

        label.textColor = tint.withAlphaComponent(0.45)
        layer?.backgroundColor = tint.withAlphaComponent(0.09).cgColor
        layer?.borderColor = tint.withAlphaComponent(0.22).cgColor
        isHidden = false
        label.sizeToFit()
        let width = min(180, max(44, ceil(label.frame.width) + 16))
        let height: CGFloat = 22
        frame.size = NSSize(width: width, height: height)
        label.frame = NSRect(x: 8, y: floor((height - label.frame.height) / 2), width: width - 16, height: label.frame.height)
    }
}

public final class NativeTerminalScrollView: NSScrollView {
    public let terminalView = NativeTerminalView()
    public let searchBarOverlay = TerminalFindBarView()
    public let watermarkBadge = TerminalEnvironmentWatermarkView()
    private var commandTimelinePopover: NSPopover?
    var requestsInitialFocus = false

    override public var scrollerStyle: NSScroller.Style {
        get { super.scrollerStyle }
        set {
            // Input-device changes must not alter terminal columns or reflow the
            // entire scrollback. Overlay scrollers keep the viewport width stable.
            if super.scrollerStyle != .overlay { super.scrollerStyle = .overlay }
        }
    }
    
    override public init(frame frameRect: NSRect) {
        let initialFrame = (frameRect.width <= 0 || frameRect.height <= 0)
            ? NSRect(x: 0, y: 0, width: 800, height: 600)
            : frameRect
        super.init(frame: initialFrame)
        setupScrollView()
    }
    
    public convenience init() {
        self.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    }
    
    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResizeNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didEndLiveResizeNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didEnterFullScreenNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didExitFullScreenNotification, object: nil)
        
        if let window = self.window {
            NotificationCenter.default.addObserver(self, selector: #selector(handleWindowBoundsChange), name: NSWindow.didResizeNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(handleWindowEndLiveResize), name: NSWindow.didEndLiveResizeNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(handleWindowBoundsChange), name: NSWindow.didEnterFullScreenNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(handleWindowBoundsChange), name: NSWindow.didExitFullScreenNotification, object: window)
        }
        
        guard requestsInitialFocus, let window else { return }
        if !window.isVisible {
            window.initialFirstResponder = terminalView
        } else {
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window,
                      self.requestsInitialFocus, window.isVisible else { return }
                let isEditingControl = (window.firstResponder as? NSTextView)?.isFieldEditor == true
                    || window.firstResponder is NSTextField
                if !isEditingControl { window.makeFirstResponder(self.terminalView) }
            }
        }
    }

    @objc private func handleWindowBoundsChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let isLive = self.inLiveResize || self.window?.inLiveResize == true
            self.terminalView.notifyDimensionsChangedIfNeeded(immediate: !isLive)
        }
    }

    @objc private func handleWindowEndLiveResize() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.terminalView.notifyDimensionsChangedIfNeeded(immediate: true)
        }
    }

    private func setupScrollView() {
        self.contentView = TerminalClipView()
        self.hasVerticalScroller = true
        self.scrollerStyle = .overlay
        self.hasHorizontalScroller = false
        self.autohidesScrollers = true
        self.drawsBackground = true
        let theme = NativeTerminalView.resolvedThemePreset(for: effectiveAppearance)
        let bg = NSColor(hex: theme.backgroundColorHex) ?? NSColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1.0)
        self.backgroundColor = bg
        
        terminalView.minSize = NSSize(width: 0, height: 0)
        terminalView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        terminalView.isVerticallyResizable = true
        terminalView.isHorizontallyResizable = false
        terminalView.autoresizingMask = [.width]
        terminalView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        terminalView.textContainer?.widthTracksTextView = true
        
        self.documentView = terminalView
        
        // AppKit owns synchronous text drawing; the compositor handles layer updates.
        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .onSetNeedsDisplay
        self.contentView.wantsLayer = true
        self.contentView.layerContentsRedrawPolicy = .onSetNeedsDisplay
        
        // Find Bar Overlay
        searchBarOverlay.terminalView = terminalView
        searchBarOverlay.isHidden = true
        searchBarOverlay.wantsLayer = true
        searchBarOverlay.layer?.zPosition = 1000
        self.addSubview(searchBarOverlay)

        // Non-interactive environment watermark badge (bottom-right corner)
        self.addSubview(watermarkBadge)
        updateWatermark(text: terminalView.environmentWatermarkText, theme: theme)
        
        NotificationCenter.default.addObserver(self, selector: #selector(handleTriggerFindNotification), name: NSNotification.Name("TriggerTerminalFind"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleToggleCommandTimelineNotification), name: NativeTerminalView.toggleCommandTimelineNotification, object: nil)
        
        // Register for file drop
        self.unregisterDraggedTypes()
        self.registerForDraggedTypes([.fileURL])
    }

    public func updateWatermark(text: String?, theme: TerminalThemePreset) {
        watermarkBadge.configure(text: text, theme: theme)
        positionWatermarkBadge()
    }

    private func positionWatermarkBadge() {
        guard !watermarkBadge.isHidden else { return }
        let badgeSize = watermarkBadge.frame.size
        let x = max(8, bounds.width - badgeSize.width - 14)
        let y: CGFloat = 12
        watermarkBadge.frame = NSRect(x: x, y: y, width: badgeSize.width, height: badgeSize.height)
    }
    
    override public func layout() {
        super.layout()
        let barW = min(360, max(180, bounds.width - 22))
        let barH: CGFloat = 32
        let x = max(8, bounds.width - barW - 14)
        let y = max(8, bounds.height - barH - 8)
        searchBarOverlay.frame = NSRect(x: x, y: y, width: barW, height: barH)
        positionWatermarkBadge()
    }
    
    public func showFindBar() {
        var initialText: String? = nil
        if let sel = terminalView.selectedRangeText(), !sel.isEmpty, !sel.contains("\n") {
            initialText = sel
        }
        searchBarOverlay.show(withInitialText: initialText)
        if initialText == nil, !searchBarOverlay.searchField.stringValue.isEmpty {
            searchBarOverlay.searchField.selectText(nil)
        }
    }
    
    public func hideFindBar() {
        searchBarOverlay.hide()
    }

    public func toggleCommandTimeline(relativeTo positioningView: NSView? = nil) {
        if let popover = commandTimelinePopover, popover.isShown {
            popover.close()
            commandTimelinePopover = nil
            return
        }
        showCommandTimeline(relativeTo: positioningView)
    }

    public func showCommandTimeline(relativeTo positioningView: NSView? = nil) {
        commandTimelinePopover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        let timelineView = TerminalCommandTimelineView(
            records: (terminalView.ringBuffer?.shellIntegration.timelineRecords() ?? []).reversed(),
            onJumpToRecord: { [weak self, weak popover] record in
                _ = self?.terminalView.jumpToCommandRecord(record)
                popover?.close()
            },
            onCopyOutput: { [weak self] record in
                _ = self?.terminalView.copyCommandOutput(for: record)
            },
            onRerun: { [weak self, weak popover] record in
                _ = self?.terminalView.rerunCommand(record)
                popover?.close()
            },
            onJumpPreviousFailed: { [weak self, weak popover] in
                _ = self?.terminalView.jumpToPreviousFailedCommand()
                popover?.close()
            }
        )
        let controller = NSHostingController(rootView: timelineView)
        popover.contentViewController = controller
        let anchorView = positioningView ?? self
        let anchorRect = NSRect(x: max(0, anchorView.bounds.width - 180), y: max(0, anchorView.bounds.height - 28), width: 160, height: 24)
        popover.show(relativeTo: anchorRect, of: anchorView, preferredEdge: .minY)
        commandTimelinePopover = popover
    }
    
    /// Explicitly releases observers, timers, and backing text storage when the scroll view is dismantled.
    public func tearDown() {
        commandTimelinePopover?.close()
        commandTimelinePopover = nil
        NotificationCenter.default.removeObserver(self)
        searchBarOverlay.terminalView = nil
        terminalView.tearDown()
    }
    
    isolated deinit {
        NotificationCenter.default.removeObserver(self)
    }
    
    @objc private func handleTriggerFindNotification(_ note: Notification) {
        guard let win = window, win.isKeyWindow else { return }
        let responder = win.firstResponder
        let isTerminalOrFindBar = responder === terminalView
            || responder === searchBarOverlay.searchField
            || responder === searchBarOverlay.searchField.currentEditor()
            || (responder as? NSView)?.isDescendant(of: searchBarOverlay) == true
        if isTerminalOrFindBar {
            showFindBar()
        }
    }

    @objc private func handleToggleCommandTimelineNotification(_ note: Notification) {
        guard let win = window, win.isKeyWindow else { return }
        let responder = win.firstResponder
        let isFocusedTerminal = responder === terminalView
            || (responder as? NSView)?.isDescendant(of: self) == true
        if isFocusedTerminal {
            toggleCommandTimeline()
        }
    }
    
    override public func setFrameSize(_ newSize: NSSize) {
        let sizeChanged = (newSize != self.frame.size)
        super.setFrameSize(newSize)
        if sizeChanged {
            if terminalView.ringBuffer?.isInAlternateScreen == true {
                terminalView.frame.origin = .zero
                contentView.bounds.origin = .zero
                contentView.scroll(to: .zero)
                terminalView.isPinnedToBottom = false
            } else {
                if terminalView.frame.origin != .zero {
                    terminalView.frame.origin = .zero
                }
                if terminalView.isPinnedToBottom {
                    terminalView.scrollToBottom(forceLayout: true)
                }
            }
            terminalView.notifyDimensionsChangedIfNeeded(immediate: !inLiveResize)
        }
    }
    
    override public func tile() {
        super.tile()
        terminalView.notifyDimensionsChangedIfNeeded(immediate: false)
    }

    override public func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        terminalView.notifyDimensionsChangedIfNeeded(immediate: true)
    }
    
    override public func mouseDown(with event: NSEvent) {
        self.window?.makeFirstResponder(terminalView)
        terminalView.onFocus?()
        super.mouseDown(with: event)
    }
    
    public func setDropTargetHighlight(_ highlighted: Bool) {
        self.layer?.borderWidth = highlighted ? 2.0 : 0.0
        self.layer?.borderColor = highlighted ? NSColor.controlAccentColor.cgColor : nil
    }
    
    override public func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        terminalView.draggingEntered(sender)
    }
    
    override public func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        terminalView.draggingUpdated(sender)
    }
    
    override public func draggingExited(_ sender: NSDraggingInfo?) {
        terminalView.draggingExited(sender)
    }
    
    override public func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        terminalView.prepareForDragOperation(sender)
    }
    
    override public func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        terminalView.performDragOperation(sender)
    }
    
    override public func concludeDragOperation(_ sender: NSDraggingInfo?) {
        terminalView.concludeDragOperation(sender)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented", file: #fileID)
    }
}

/// Native Terminal View with full macOS Chinese IME (拼音/五笔) support and incremental 120Hz rendering
@MainActor
public final class NativeTerminalView: NSTextView {
    /// Configurable hooks wired by the app layer (`AppSettings`) without adding a direct dependency cycle.
    public static var isOptionAsMetaEnabled: () -> Bool = { AppSettings.shared.optionAsMeta }
    public static var shouldConvertCJKPunctuation: () -> Bool = { AppSettings.shared.autoConvertCJKPunctuation }
    public static var isTriggerAutoResponseEnabled: () -> Bool = { AppSettings.shared.triggerAutoResponseEnabled }
    public static let openDetectedFilePathNotification = Notification.Name("ApexTermOpenDetectedFilePath")
    public static let toggleCommandTimelineNotification = Notification.Name("ApexTermToggleCommandTimeline")

    @MainActor
    internal static func resolvedThemePreset(for appearance: NSAppearance? = nil) -> TerminalThemePreset {
        let settings = AppSettings.shared
        guard settings.followsSystemAppearance else {
            return settings.themePreset
        }
        let effective = appearance ?? NSApp?.effectiveAppearance
        let isDark = effective?.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark ? .modern : .nativeLight
    }

    private struct NormalModeSnapshot {
        let attributedString: NSAttributedString
        let lastCommittedIndex: Int64
        let committedLineLengths: [Int]
        let committedLinePrefixSums: [Int]
        let lineHead: Int
        let activeLine: String
        let activeLineStartLocation: Int
        let wasPinnedToBottom: Bool
        let scrollOrigin: NSPoint
        let normalClearEpoch: Int64
    }

    private struct AppliedVisualSettings: Equatable {
        let theme: TerminalThemePreset
        let followsSystemAppearance: Bool
        let fontName: String
        let fontSize: CGFloat
        let fontWeight: TerminalFontWeight
        let scrollbackMaxLines: Int
        let isCursorBlinkEnabled: Bool
        let cursorShape: TerminalCursorShape
        let isCopyOnSelectEnabled: Bool
        let ligaturesEnabled: Bool
        let lineHeightMultiple: CGFloat
        let environmentWatermarkText: String?
    }

    private static func resolveTerminalFonts(
        familyName: String,
        size: CGFloat,
        weight: TerminalFontWeight
    ) -> (base: NSFont, bold: NSFont, italic: NSFont, boldItalic: NSFont) {
        let base = weight.resolveFont(familyName: familyName, size: size)
        let bold = weight.resolveBoldVariant(for: base, familyName: familyName)
        let italic = NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
        let boldItalic = NSFontManager.shared.convert(bold, toHaveTrait: .italicFontMask)
        return (base, bold, italic, boldItalic)
    }

    public static func clampedLineHeightMultiple(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return 1.0 }
        return min(1.5, max(1.0, value))
    }

    private let updateHandlerOwnerID = UUID()

    internal func bindUpdateHandler(to buffer: TerminalRingBuffer) {
        buffer.setUpdateHandler(owner: updateHandlerOwnerID) { [weak self] in
            self?.scheduleRefresh()
        }
    }

    public var ringBuffer: TerminalRingBuffer? {
        didSet {
            if oldValue !== ringBuffer {
                resizeDebounceTask?.cancel()
                resizeDebounceTask = nil
                syncWatchdogTask?.cancel()
                syncWatchdogTask = nil
                findResyncTask?.cancel()
                findResyncTask = nil
                promptHighlightClearTask?.cancel()
                promptHighlightClearTask = nil
                highlightedPromptLine = nil
                pendingDimensions = nil
                lastReportedDimensions = nil
                lastPromptNavigationLine = nil
                scrollDeltaAccumulator = 0
                lastCommittedIndex = 0
                activeLineStartLocation = 0
                renderedScreenRows = nil
                renderedScreenLines = nil
                isRenderingAlternateScreen = false
                normalModeSnapshot = nil
                clearFind()
                textStorage?.setAttributedString(NSAttributedString())
                if let oldBuffer = oldValue {
                    oldBuffer.clearUpdateHandler(owner: updateHandlerOwnerID, clearLegacyUnowned: false)
                    oldBuffer.detachViewResponseHooks(owner: updateHandlerOwnerID)
                }
                if let buffer = ringBuffer {
                    attachTriggerHooks(to: buffer)
                }
                scheduleRefresh()
            }
        }
    }
    public var onInput: ((Data) -> Void)?
    public var onTriggerSendResponse: ((String) -> Void)?
    public var isCopyOnSelectEnabled: Bool = true
    public var multilinePasteGuardEnabled: Bool = true
    public var prodPasteGuardEnabled: Bool = true
    public var isProductionEnvironment: Bool = false
    private var isApplyingBatchedAppearance = false
    public var ligaturesEnabled: Bool = false {
        didSet {
            if !isApplyingBatchedAppearance, oldValue != ligaturesEnabled {
                applyAppSettings()
            }
        }
    }
    public var lineHeightMultiple: CGFloat = 1.0 {
        didSet {
            let clamped = Self.clampedLineHeightMultiple(lineHeightMultiple)
            if lineHeightMultiple != clamped {
                lineHeightMultiple = clamped
                return
            }
            if !isApplyingBatchedAppearance, oldValue != clamped {
                applyAppSettings()
            }
        }
    }
    public var environmentWatermarkText: String? = nil {
        didSet {
            if !isApplyingBatchedAppearance, oldValue != environmentWatermarkText {
                applyAppSettings()
            }
        }
    }

    @discardableResult
    func applyBatchedAppearanceUpdate(
        ligaturesEnabled newLigatures: Bool,
        lineHeightMultiple newLineHeight: CGFloat,
        environmentWatermarkText newWatermark: String?,
        applyImmediately: Bool
    ) -> Bool {
        let clampedHeight = Self.clampedLineHeightMultiple(newLineHeight)
        let changed = (ligaturesEnabled != newLigatures)
            || (lineHeightMultiple != clampedHeight)
            || (environmentWatermarkText != newWatermark)
        guard changed else { return false }
        isApplyingBatchedAppearance = true
        ligaturesEnabled = newLigatures
        lineHeightMultiple = clampedHeight
        environmentWatermarkText = newWatermark
        isApplyingBatchedAppearance = false
        if applyImmediately {
            applyAppSettings()
        }
        return true
    }
    public var pasteConfirmationHandler: ((PasteSafetyAnalysis) -> PasteSafetyAction)? = nil
    public private(set) var bellTriggerCount: Int = 0
    private var visualBellLayer: CALayer?
    public var onResize: ((Int, Int) -> Void)?
    public var onFileDrop: ((URL) -> Void)?
    public var onFocus: (() -> Void)? = nil
    public var onExportTranscript: (() -> Void)? = nil
    public var onCloseCurrentSession: (() -> Void)? = nil
    public var onCloseAllSessions: (() -> Void)? = nil
    
    private var lastReportedDimensions: (cols: Int, rows: Int)? = nil
    private var renderedScreenRows: [NSAttributedString]?
    private var renderedScreenLines: [String]?
    private var isRenderingAlternateScreen: Bool = false
    private var normalModeSnapshot: NormalModeSnapshot?
    public private(set) var normalSnapshotCacheHits: Int = 0
    public private(set) var normalSnapshotCacheMisses: Int = 0
    public var hasCachedNormalSnapshot: Bool { normalModeSnapshot != nil }
    private var resizeDebounceTask: Task<Void, Never>? = nil
    private var syncWatchdogTask: Task<Void, Never>? = nil
    private var findResyncTask: Task<Void, Never>? = nil
    private var promptHighlightClearTask: Task<Void, Never>? = nil
    public private(set) var highlightedPromptLine: Int? = nil
    public static let promptHighlightDuration: Duration = .milliseconds(900)
    private var pendingDimensions: (cols: Int, rows: Int)?
    private var lastPromptNavigationLine: Int? = nil
    private var lastAppliedVisualSettings: AppliedVisualSettings? = nil
    private let autoResponseLock = NSLock()
    nonisolated(unsafe) private var _cachedTriggerAutoResponseEnabled: Bool = false
    
    private let parser = VTParser()
    private let keywordHighlighter = KeywordHighlighter()
    private var activeTriggers: [Trigger] = []

    private func syncTriggerAutoResponseFlag() {
        let enabled = Self.isTriggerAutoResponseEnabled()
        autoResponseLock.lock()
        _cachedTriggerAutoResponseEnabled = enabled
        autoResponseLock.unlock()
    }

    private func attachTriggerHooks(to buffer: TerminalRingBuffer) {
        syncTriggerAutoResponseFlag()
        buffer.setTriggers(activeTriggers)
        buffer.attachViewResponseHooks(
            owner: updateHandlerOwnerID,
            isTriggerAutoResponseEnabled: {
                if Thread.isMainThread {
                    return MainActor.assumeIsolated {
                        NativeTerminalView.isTriggerAutoResponseEnabled()
                    }
                }
                return AppSettings.isTriggerAutoResponseEnabledSync
            },
            onTriggerSendResponse: { [weak self] responseText in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.deliverTriggerSendResponse(responseText)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.deliverTriggerSendResponse(responseText)
                    }
                }
            },
            onTerminalQueryResponse: { [weak self] response in
                guard let data = response.data(using: .utf8) else { return }
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.onInput?(data)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.onInput?(data)
                    }
                }
            }
        )
    }

    private func deliverTriggerSendResponse(_ responseText: String) {
        guard Self.isTriggerAutoResponseEnabled() else { return }
        if let handler = onTriggerSendResponse {
            handler(responseText)
        } else if let data = responseText.data(using: .utf8) {
            onInput?(data)
        }
    }

    public func setTriggers(_ triggers: [Trigger]) {
        syncTriggerAutoResponseFlag()
        guard triggers != activeTriggers else { return }
        activeTriggers = triggers
        keywordHighlighter.setTriggers(triggers)
        ringBuffer?.setTriggers(triggers)
        renderedScreenRows = nil
        normalModeSnapshot = nil
        if (textStorage?.length ?? 0) > 0 {
            textStorage?.setAttributedString(NSAttributedString())
            lastCommittedIndex = 0
            activeLineStartLocation = 0
            refresh()
        }
    }
    private var renderedActiveLine: String?
    private var renderedCommittedLineLengths: [Int] = []
    /// Monotonic prefix sums of `renderedCommittedLineLengths` (`count == renderedCommittedLineLengths.count + 1`).
    private var renderedCommittedLinePrefixSums: [Int] = [0]
    private var renderedLineHead = 0
    private var lastCommittedIndex: Int64 = 0 {
        didSet {
            if lastCommittedIndex == 0 {
                renderedActiveLine = nil
                resetRenderedCommittedLines(keepingCapacity: true)
            }
        }
    }

    private func resetRenderedCommittedLines(keepingCapacity: Bool) {
        renderedCommittedLineLengths.removeAll(keepingCapacity: keepingCapacity)
        renderedCommittedLinePrefixSums.removeAll(keepingCapacity: keepingCapacity)
        renderedCommittedLinePrefixSums.append(0)
        renderedLineHead = 0
    }

    @inline(__always)
    private func appendRenderedCommittedLineLength(_ length: Int) {
        renderedCommittedLineLengths.append(length)
        let prev = renderedCommittedLinePrefixSums.last ?? 0
        renderedCommittedLinePrefixSums.append(prev + length)
    }

    @inline(__always)
    private func popLastRenderedCommittedLineLength() -> Int {
        let removed = renderedCommittedLineLengths.removeLast()
        if renderedCommittedLinePrefixSums.count > 1 {
            renderedCommittedLinePrefixSums.removeLast()
        }
        return removed
    }

    private func compactRenderedCommittedLinesIfNeeded() {
        if renderedLineHead > 4096 && renderedLineHead * 2 > renderedCommittedLineLengths.count {
            let base = renderedCommittedLinePrefixSums[renderedLineHead]
            renderedCommittedLineLengths.removeFirst(renderedLineHead)
            renderedCommittedLinePrefixSums.removeFirst(renderedLineHead)
            for idx in renderedCommittedLinePrefixSums.indices {
                renderedCommittedLinePrefixSums[idx] -= base
            }
            renderedLineHead = 0
        }
    }

    /// O(1) UTF-16 character start offset of a rendered committed line (`0 <= relativeIndex <= visibleCount`).
    @inline(__always)
    private func charOffsetForRenderedLine(relativeIndex: Int) -> Int {
        let clamped = min(max(0, relativeIndex), max(0, renderedCommittedLineLengths.count - renderedLineHead))
        return renderedCommittedLinePrefixSums[renderedLineHead + clamped] - renderedCommittedLinePrefixSums[renderedLineHead]
    }

    /// O(log N) binary search returning the smallest relative line offset whose end offset satisfies `lineEnd >= charIndex`
    /// (or `visibleCount` if none).
    private func firstRenderedLineOffset(withEndAtOrAfter charIndex: Int) -> Int {
        let visibleCount = max(0, renderedCommittedLineLengths.count - renderedLineHead)
        guard visibleCount > 0 else { return 0 }
        let base = renderedCommittedLinePrefixSums[renderedLineHead]
        let target = base + charIndex
        var lo = 0
        var hi = visibleCount
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if renderedCommittedLinePrefixSums[renderedLineHead + mid + 1] < target {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    /// O(log N) binary search returning the relative line offset containing `charIndex` (`lineStart <= charIndex < lineEnd`),
    /// or `nil` if `charIndex` falls past the committed lines.
    private func renderedLineOffset(containingCharIndex charIndex: Int) -> Int? {
        let visibleCount = max(0, renderedCommittedLineLengths.count - renderedLineHead)
        guard visibleCount > 0, charIndex >= 0 else { return nil }
        let base = renderedCommittedLinePrefixSums[renderedLineHead]
        let target = base + charIndex
        if target >= renderedCommittedLinePrefixSums[renderedLineHead + visibleCount] {
            return nil
        }
        var lo = 0
        var hi = visibleCount - 1
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if renderedCommittedLinePrefixSums[renderedLineHead + mid + 1] <= target {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private var activeLineStartLocation = 0
    private var customInputContext: NSTextInputContext?
    private var currentMarkedText: String = ""
    private var currentMarkedRange = NSRange(location: NSNotFound, length: 0)
    
    // Terminal frame coalescing & throttling
    private let refreshLock = NSLock()
    nonisolated(unsafe) private var isRefreshScheduled: Bool = false
    nonisolated(unsafe) private var refreshRequestedDuringRefresh: Bool = false
    
    // Terminal cursor and blinking state
    private var isCursorVisible: Bool = true
    private var cursorBlinkTimer: Timer?
    private var settingsObserver: NSObjectProtocol?
    private var isFocused: Bool = false
    private var isWindowKeyForFocus: Bool = true
    private var effectiveFocusReportingState: Bool = false
    private var lastRenderedCursorRect: NSRect? = nil
    
    // High-performance styling cache for zero-allocation 120Hz rendering
    private var cachedBaseFont: NSFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private var cachedBoldFont: NSFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .bold)
    private var cachedItalicFont: NSFont = NSFontManager.shared.convert(NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), toHaveTrait: .italicFontMask)
    private var cachedBoldItalicFont: NSFont = NSFontManager.shared.convert(NSFont.monospacedSystemFont(ofSize: 13, weight: .bold), toHaveTrait: .italicFontMask)
    private var cachedCharWidth: CGFloat = 7.8
    private var cachedLineHeight: CGFloat = 16
    public var currentBaseFont: NSFont { cachedBaseFont }
    public var currentCharWidth: CGFloat { cachedCharWidth }
    public var currentLineHeight: CGFloat { cachedLineHeight }
    private var cachedParagraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = 16
        style.maximumLineHeight = 16
        return style
    }()
    private var cachedThemePreset: TerminalThemePreset? = nil
    private var cachedThemeDefaultFG: NSColor = NSColor(red: 0.92, green: 0.93, blue: 0.95, alpha: 1.0)
    private var cachedThemeDefaultBG: NSColor = NSColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1.0)
    private var cachedThemeANSIColors: [NSColor] = []
    private var scrollDeltaAccumulator: CGFloat = 0
    private var glyphAdvanceCache: [String: CGFloat] = [:]
    private var cachedHoverLineRange: NSRange = NSRange(location: NSNotFound, length: 0)
    private var cachedHoverLineText: String = ""
    private var cachedHoverURLs: [DetectedURLMatch] = []
    private var cachedHoverFileLocations: [DetectedFileLocation] = []
    public static let maxColorCacheEntries: Int = 1024
    private static var colorCache: [String: NSColor] = [:]
    private static let colorCacheLock = NSLock()

    private static func cachedNSColor(hex: String) -> NSColor? {
        colorCacheLock.lock()
        if let cached = colorCache[hex] {
            colorCacheLock.unlock()
            return cached
        }
        colorCacheLock.unlock()
        guard let parsed = NSColor(hex: hex) else { return nil }
        colorCacheLock.lock()
        if colorCache.count >= maxColorCacheEntries {
            colorCache.removeAll(keepingCapacity: true)
        }
        colorCache[hex] = parsed
        colorCacheLock.unlock()
        return parsed
    }

    private func ensureThemeColorCache(for theme: TerminalThemePreset) {
        if cachedThemePreset == theme, cachedThemeANSIColors.count == 16 {
            return
        }
        cachedThemePreset = theme
        let palette = theme.palette
        let fg = Self.cachedNSColor(hex: palette.foreground) ?? NSColor(red: 0.92, green: 0.93, blue: 0.95, alpha: 1.0)
        let bg = Self.cachedNSColor(hex: theme.backgroundColorHex) ?? NSColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1.0)
        cachedThemeDefaultFG = fg
        cachedThemeDefaultBG = bg
        var ansiColors: [NSColor] = []
        ansiColors.reserveCapacity(16)
        for idx in 0..<16 {
            let hex = palette.terminalColor(at: idx)
            ansiColors.append(Self.cachedNSColor(hex: hex) ?? fg)
        }
        cachedThemeANSIColors = ansiColors
    }

    private func resolvedANSIColor(index: Int, theme: TerminalThemePreset) -> NSColor? {
        ensureThemeColorCache(for: theme)
        if index >= 0 && index < cachedThemeANSIColors.count {
            return cachedThemeANSIColors[index]
        }
        return Self.cachedNSColor(hex: theme.palette.terminalColor(at: index))
    }
    
    public static var cachedColorCount: Int {
        colorCacheLock.lock()
        defer { colorCacheLock.unlock() }
        return colorCache.count
    }
    
    public static func clearColorCache() {
        colorCacheLock.lock()
        colorCache.removeAll(keepingCapacity: false)
        colorCacheLock.unlock()
    }
    
    /// Tracks whether viewport is pinned to the command prompt line at the bottom
    public var isPinnedToBottom: Bool = true
    
    /// Calculate current rows and columns based on visible scroll view bounds and font metrics
    public func calculateTerminalDimensions() -> (cols: Int, rows: Int) {
        let lineHeight = max(12, cachedLineHeight)
        let charWidth = max(6, cachedCharWidth)
        
        // PTY dimensions describe the visible viewport, never the scrollback document.
        let viewport = enclosingScrollView?.contentView.bounds.size ?? bounds.size
        let containerWidth = viewport.width
        let containerHeight = viewport.height

        let visibleWidth = max(60, containerWidth)
        let visibleHeight = max(40, containerHeight)
        
        let horizontalInset = textContainerInset.width * 2
        let verticalInset = textContainerInset.height * 2
        let cols = max(10, Int((visibleWidth - horizontalInset) / charWidth))
        let rows = max(3, Int((visibleHeight - verticalInset) / lineHeight))
        return (cols, rows)
    }
    
    /// Check whether clipView is currently resting at the bottom of the document
    public func isScrolledToBottom() -> Bool {
        guard let clipView = self.enclosingScrollView?.contentView else { return true }
        let clipHeight = clipView.bounds.height
        guard clipHeight > 0 else { return true }
        let docHeight = self.frame.height
        let targetY = max(0, docHeight - clipHeight)
        return abs(clipView.bounds.origin.y - targetY) <= 1.0
    }
    
    /// Canonical rock-solid scroll to bottom ensuring prompt line is always visible without flicker.
    /// forceLayout is only needed when geometry changed (e.g. divider drag / setFrameSize).
    public func scrollToBottom(forceLayout: Bool = false) {
        if ringBuffer?.isInAlternateScreen == true {
            self.frame.origin = .zero
            if let clipView = self.enclosingScrollView?.contentView, clipView.bounds.origin != .zero {
                clipView.bounds.origin = .zero
                clipView.scroll(to: .zero)
            }
            return
        }
        guard let storage = self.textStorage, storage.length > 0 else { return }
        guard let clipView = self.enclosingScrollView?.contentView else { return }
        
        let clipHeight = clipView.bounds.height
        // Prevent scrolling on zero/unmounted clipView: scrolling with zero height corrupts
        // documentView.frame.origin into negative space in AppKit.
        guard clipHeight > 0 else { return }
        
        // Ensure documentView origin is never negative (which pushes the first line off-screen)
        if self.frame.origin.y < 0 || self.frame.origin.x != 0 {
            self.frame.origin = NSPoint(x: 0, y: max(0, self.frame.origin.y))
        }
        
        if forceLayout {
            let endRange = NSRange(location: storage.length - 1, length: 1)
            if let lm = self.layoutManager, let tc = self.textContainer {
                if storage.length <= 65_536 {
                    // For normal buffers, ensure exact container layout even when non-contiguous layout is enabled.
                    lm.ensureLayout(for: tc)
                } else {
                    // For very large scrollbacks, avoid full-document layout stalls and lay out only the tail.
                    lm.ensureLayout(forCharacterRange: endRange)
                }
                let measuredHeight = max(lm.usedRect(for: tc).height, lm.extraLineFragmentRect.maxY)
                let requiredHeight = max(clipHeight, ceil(measuredHeight + self.textContainerInset.height * 2))
                if abs(self.frame.height - requiredHeight) > 0.5 {
                    let targetWidth = max(self.frame.width, clipView.bounds.width)
                    self.setFrameSize(NSSize(width: targetWidth, height: requiredHeight))
                }
            } else {
                self.layoutManager?.ensureLayout(forCharacterRange: endRange)
            }
        }
        
        let docHeight = self.frame.height
        guard docHeight > 0 else { return }
        
        // If content fits within the viewport, the canonical resting position is always 0 (top line visible)
        let targetY = max(0, docHeight - clipHeight)
        
        // Only scroll if the offset actually changed, avoiding jitter and scroll feedback loops
        if abs(clipView.bounds.origin.y - targetY) > 0.5 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            clipView.scroll(to: NSPoint(x: 0, y: targetY))
            self.enclosingScrollView?.reflectScrolledClipView(clipView)
            CATransaction.commit()
        }
    }

    /// Scrolls the viewport to bring a committed lifetime line index into view near the top edge.
    @discardableResult
    public func scrollToLineIndex(_ targetLine: Int) -> Bool {
        guard ringBuffer?.isInAlternateScreen != true,
              let storage = self.textStorage,
              storage.length > 0 else {
            return false
        }
        if targetLine >= Int(lastCommittedIndex) {
            isPinnedToBottom = true
            scrollToBottom(forceLayout: true)
            lastPromptNavigationLine = nil
            return true
        }

        let visibleCount = max(0, renderedCommittedLineLengths.count - renderedLineHead)
        let oldestLine = Int(lastCommittedIndex) - visibleCount
        let relIndex = max(0, targetLine - oldestLine)
        if relIndex >= visibleCount {
            isPinnedToBottom = true
            scrollToBottom(forceLayout: true)
            lastPromptNavigationLine = nil
            return true
        }

        var charOffset = charOffsetForRenderedLine(relativeIndex: relIndex)
        charOffset = min(max(0, charOffset), max(0, storage.length - 1))

        if let layoutManager = self.layoutManager,
           let clipView = self.enclosingScrollView?.contentView {
            layoutManager.ensureLayout(forCharacterRange: NSRange(location: charOffset, length: 1))
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: charOffset)
            guard layoutManager.numberOfGlyphs > 0, glyphIndex < layoutManager.numberOfGlyphs else {
                self.scrollRangeToVisible(NSRange(location: charOffset, length: 1))
                lastPromptNavigationLine = targetLine
                return true
            }
            let fragRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
            let maxY = max(0, self.frame.height - clipView.bounds.height)
            let targetY = min(maxY, max(0, fragRect.minY + textContainerInset.height - 6))
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            clipView.scroll(to: NSPoint(x: 0, y: targetY))
            self.enclosingScrollView?.reflectScrolledClipView(clipView)
            CATransaction.commit()
            self.isPinnedToBottom = self.isScrolledToBottom()
        } else {
            self.scrollRangeToVisible(NSRange(location: charOffset, length: 1))
        }
        lastPromptNavigationLine = targetLine
        return true
    }

    public func currentTopVisibleLineIndex() -> Int {
        guard let buffer = ringBuffer else { return 0 }
        if isScrolledToBottom() && lastPromptNavigationLine == nil {
            return Int(buffer.totalCommittedCount)
        }
        if let navLine = lastPromptNavigationLine {
            return navLine
        }
        guard let layoutManager = self.layoutManager,
              let textContainer = self.textContainer,
              let storage = self.textStorage,
              storage.length > 0,
              let clipView = self.enclosingScrollView?.contentView else {
            return Int(lastCommittedIndex)
        }
        let visibleCount = max(0, renderedCommittedLineLengths.count - renderedLineHead)
        let oldestLine = Int(lastCommittedIndex) - visibleCount
        let point = NSPoint(x: 0, y: max(0, clipView.bounds.origin.y - textContainerInset.height + 8))
        guard layoutManager.numberOfGlyphs > 0 else { return Int(lastCommittedIndex) }
        let glyphIdx = layoutManager.glyphIndex(for: point, in: textContainer)
        guard glyphIdx < layoutManager.numberOfGlyphs else { return Int(lastCommittedIndex) }
        let charIdx = layoutManager.characterIndexForGlyph(at: glyphIdx)
        if let offset = renderedLineOffset(containingCharIndex: charIdx) {
            return oldestLine + offset
        }
        return Int(lastCommittedIndex)
    }

    private func triggerTransientPromptGutterHighlight(atLine lineIndex: Int) {
        promptHighlightClearTask?.cancel()
        highlightedPromptLine = lineIndex
        let gutterDirty = NSRect(x: 0, y: visibleRect.minY, width: 16, height: max(bounds.height, visibleRect.height))
        setNeedsDisplay(gutterDirty)
        let duration = Self.promptHighlightDuration
        promptHighlightClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            self.promptHighlightClearTask = nil
            if self.highlightedPromptLine == lineIndex {
                self.highlightedPromptLine = nil
                let clearDirty = NSRect(x: 0, y: self.visibleRect.minY, width: 16, height: max(self.bounds.height, self.visibleRect.height))
                self.setNeedsDisplay(clearDirty)
            }
        }
    }

    @discardableResult
    public func jumpToPreviousCommandPrompt() -> Bool {
        guard let buffer = ringBuffer, !buffer.isInAlternateScreen else { return false }
        let refLine = currentTopVisibleLineIndex()
        guard let prev = buffer.shellIntegration.previousPromptLine(before: refLine) else {
            return false
        }
        let scrolled = scrollToLineIndex(prev)
        if scrolled {
            triggerTransientPromptGutterHighlight(atLine: prev)
        }
        return scrolled
    }

    @discardableResult
    public func jumpToNextCommandPrompt() -> Bool {
        guard let buffer = ringBuffer, !buffer.isInAlternateScreen else { return false }
        let refLine = currentTopVisibleLineIndex()
        if let next = buffer.shellIntegration.nextPromptLine(after: refLine) {
            let scrolled = scrollToLineIndex(next)
            if scrolled {
                triggerTransientPromptGutterHighlight(atLine: next)
            }
            return scrolled
        }
        if !isScrolledToBottom() || lastPromptNavigationLine != nil {
            isPinnedToBottom = true
            scrollToBottom(forceLayout: true)
            lastPromptNavigationLine = nil
            if let lastPrompt = buffer.shellIntegration.allPromptLines().last {
                triggerTransientPromptGutterHighlight(atLine: lastPrompt)
            }
            return true
        }
        return false
    }

    @discardableResult
    public func jumpToPreviousPrompt() -> Bool {
        jumpToPreviousCommandPrompt()
    }

    @discardableResult
    public func jumpToNextPrompt() -> Bool {
        jumpToNextCommandPrompt()
    }

    @discardableResult
    public func jumpToCommandRecord(_ record: CommandExecutionRecord) -> Bool {
        guard ringBuffer?.isInAlternateScreen != true else { return false }
        let scrolled = scrollToLineIndex(record.promptStartLine)
        if scrolled {
            triggerTransientPromptGutterHighlight(atLine: record.promptStartLine)
        }
        return scrolled
    }

    @discardableResult
    public func jumpToPreviousFailedCommand() -> Bool {
        guard let buffer = ringBuffer, !buffer.isInAlternateScreen else { return false }
        let refLine = currentTopVisibleLineIndex()
        guard let failed = buffer.shellIntegration.previousFailedRecord(before: refLine) else {
            return false
        }
        let scrolled = scrollToLineIndex(failed.promptStartLine)
        if scrolled {
            triggerTransientPromptGutterHighlight(atLine: failed.promptStartLine)
        }
        return scrolled
    }

    @discardableResult
    public func jumpToNextFailedCommand() -> Bool {
        guard let buffer = ringBuffer, !buffer.isInAlternateScreen else { return false }
        let refLine = currentTopVisibleLineIndex()
        guard let failed = buffer.shellIntegration.nextFailedRecord(after: refLine) else {
            return false
        }
        let scrolled = scrollToLineIndex(failed.promptStartLine)
        if scrolled {
            triggerTransientPromptGutterHighlight(atLine: failed.promptStartLine)
        }
        return scrolled
    }

    @discardableResult
    public func copyCommandOutput(for record: CommandExecutionRecord) -> Bool {
        guard let output = ringBuffer?.extractOSC133CommandOutput(for: record), !output.isEmpty else {
            return false
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(output, forType: .string)
        return true
    }

    @discardableResult
    public func rerunCommand(_ record: CommandExecutionRecord) -> Bool {
        guard let cmd = record.commandText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cmd.isEmpty,
              let data = (cmd + "\r").data(using: .utf8) else {
            return false
        }
        onInput?(data)
        return true
    }

    public func commandRecordAtPoint(_ point: NSPoint) -> CommandExecutionRecord? {
        guard let buffer = ringBuffer, !buffer.isInAlternateScreen,
              let storage = self.textStorage, storage.length > 0,
              let layoutManager = self.layoutManager,
              let textContainer = self.textContainer else { return nil }
        let containerPoint = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        guard layoutManager.numberOfGlyphs > 0 else { return nil }
        let glyphIndex = layoutManager.glyphIndex(for: containerPoint, in: textContainer)
        guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        guard charIndex < storage.length else { return nil }
        let visibleCount = max(0, renderedCommittedLineLengths.count - renderedLineHead)
        let oldestLine = Int(lastCommittedIndex) - visibleCount
        if let offset = renderedLineOffset(containingCharIndex: charIndex) {
            return buffer.shellIntegration.record(atLine: oldestLine + offset)
        }
        return buffer.shellIntegration.record(atLine: Int(lastCommittedIndex))
    }
    
    private func applyBufferDimensionsIfNeeded(columns cols: Int, rows: Int) {
        guard let buffer = ringBuffer else { return }
        if buffer.dimensions.columns != cols {
            normalModeSnapshot = nil
        }
        buffer.setDimensions(columns: cols, rows: rows)
    }

    /// Notify remote PTY of new dimensions with debounce (prevents SIGWINCH and reflow storms during live drag)
    public func notifyDimensionsChangedIfNeeded(immediate: Bool = false) {
        let (cols, rows) = calculateTerminalDimensions()
        let isLive = !immediate && (inLiveResize || enclosingScrollView?.inLiveResize == true || window?.inLiveResize == true)
        if !isLive {
            applyBufferDimensionsIfNeeded(columns: cols, rows: rows)
        }
        if lastReportedDimensions?.cols != cols || lastReportedDimensions?.rows != rows {
            if !immediate, pendingDimensions?.cols == cols, pendingDimensions?.rows == rows { return }
            resizeDebounceTask?.cancel()
            resizeDebounceTask = nil
            pendingDimensions = nil
            
            if immediate {
                self.lastReportedDimensions = (cols, rows)
                self.onResize?(cols, rows)
            } else {
                pendingDimensions = (cols, rows)
                resizeDebounceTask = Task { @MainActor [weak self] in
                    // 100ms debounce ensures reflow & remote PTY resize only run after active dragging pauses
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    guard !Task.isCancelled, let self = self else { return }
                    self.pendingDimensions = nil
                    self.resizeDebounceTask = nil
                    self.applyBufferDimensionsIfNeeded(columns: cols, rows: rows)
                    self.lastReportedDimensions = (cols, rows)
                    self.onResize?(cols, rows)
                }
            }
        } else if pendingDimensions != nil {
            // The divider returned to the already-reported size before the timer fired.
            resizeDebounceTask?.cancel()
            resizeDebounceTask = nil
            pendingDimensions = nil
        }
    }
    
    override public func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if let scroll = enclosingScrollView as? NativeTerminalScrollView {
            let theme = Self.resolvedThemePreset(for: window?.effectiveAppearance ?? effectiveAppearance)
            scroll.updateWatermark(text: environmentWatermarkText, theme: theme)
        }
        if let clipView = enclosingScrollView?.contentView {
            clipView.postsBoundsChangedNotifications = true
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(clipViewBoundsDidChange), name: NSView.boundsDidChangeNotification, object: clipView)
        }
    }
    
    @objc private func clipViewBoundsDidChange() {
        if let clipView = enclosingScrollView?.contentView {
            let docHeight = self.frame.height
            let clipHeight = clipView.bounds.height
            let currentBottom = clipView.bounds.origin.y + clipHeight
            
            // If user scrolled up by more than 25 points, unpin so we don't disrupt their reading
            if docHeight <= clipHeight || (docHeight - currentBottom) <= 25.0 {
                isPinnedToBottom = true
            } else {
                isPinnedToBottom = false
            }
        }
    }
    
    public private(set) var isFileDropTargeted: Bool = false {
        didSet {
            (enclosingScrollView as? NativeTerminalScrollView)?.setDropTargetHighlight(isFileDropTargeted)
        }
    }

    private func canAcceptFileDrop(_ sender: NSDraggingInfo) -> Bool {
        guard onFileDrop != nil else { return false }
        // Do not intercept an outgoing SFTP file-promise drag initiated from inside the same window
        if let sourceView = sender.draggingSource as? NSView, let window = self.window, sourceView.window === window {
            return false
        }
        return sender.draggingPasteboard.canReadObject(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        )
    }

    override public func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard canAcceptFileDrop(sender) else {
            isFileDropTargeted = false
            return []
        }
        isFileDropTargeted = true
        return .copy
    }
    
    override public func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard canAcceptFileDrop(sender) else {
            isFileDropTargeted = false
            return []
        }
        isFileDropTargeted = true
        return .copy
    }
    
    override public func draggingExited(_ sender: NSDraggingInfo?) {
        isFileDropTargeted = false
    }
    
    override public func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        canAcceptFileDrop(sender)
    }
    
    override public func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isFileDropTargeted = false
        guard canAcceptFileDrop(sender),
              let urls = sender.draggingPasteboard.readObjects(
                  forClasses: [NSURL.self],
                  options: [.urlReadingFileURLsOnly: true]
              ) as? [URL],
              !urls.isEmpty,
              let dropHandler = onFileDrop else {
            return false
        }
        for url in urls {
            dropHandler(url)
        }
        return true
    }
    
    override public func concludeDragOperation(_ sender: NSDraggingInfo?) {
        isFileDropTargeted = false
    }
    
    /// Coalesced refresh on the main thread for high-framerate batching (thread-safe, nonisolated)
    nonisolated public func scheduleRefresh() {
        refreshLock.lock()
        if isRefreshScheduled {
            refreshRequestedDuringRefresh = true
            refreshLock.unlock()
            return
        }
        isRefreshScheduled = true
        refreshLock.unlock()
        
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(8)) { [weak self] in
            guard let self = self else { return }
            self.refreshLock.lock()
            self.refreshRequestedDuringRefresh = false
            self.refreshLock.unlock()
            self.refresh()
            self.refreshLock.lock()
            let needsAnotherRefresh = self.refreshRequestedDuringRefresh
            self.isRefreshScheduled = false
            self.refreshLock.unlock()
            // Start the next deadline after this layout completes, so slow frames
            // cannot leave an already-due refresh continuously draining the main queue.
            if needsAnotherRefresh { self.scheduleRefresh() }
        }
    }
    
    override public init(frame frameRect: NSRect, textContainer: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: textContainer)
        setupTerminalView()
    }
    
    public convenience init() {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)
    }
    
    private func setupTerminalView() {
        self.layoutManager?.allowsNonContiguousLayout = true
        self.isEditable = false
        self.isSelectable = true
        self.drawsBackground = true
        self.insertionPointColor = NSColor.cyan
        self.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        
        // Apply settings initially
        self.ligaturesEnabled = AppSettings.shared.ligaturesEnabled
        self.lineHeightMultiple = Self.clampedLineHeightMultiple(CGFloat(AppSettings.shared.lineHeightMultiple))
        applyAppSettings()
        
        // Terminal padding / insets: 10px horizontal and vertical breathing room
        self.textContainerInset = NSSize(width: 10, height: 10)
        self.textContainer?.lineFragmentPadding = 0
        
        // Critical for AppKit NSTextView vertical auto-resizing in NSScrollView
        self.minSize = NSSize(width: 0, height: 0)
        self.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        self.isVerticallyResizable = true
        self.isHorizontallyResizable = false
        self.autoresizingMask = [.width]
        self.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        self.textContainer?.widthTracksTextView = true
        
        // Enable hardware accelerated rendering
        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .onSetNeedsDisplay
        
        self.unregisterDraggedTypes()
        self.registerForDraggedTypes([.fileURL])
        
        settingsObserver = NotificationCenter.default.addObserver(forName: AppSettings.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncTriggerAutoResponseFlag()
                self.isApplyingBatchedAppearance = true
                self.ligaturesEnabled = AppSettings.shared.ligaturesEnabled
                self.lineHeightMultiple = Self.clampedLineHeightMultiple(CGFloat(AppSettings.shared.lineHeightMultiple))
                self.isApplyingBatchedAppearance = false
                self.applyAppSettings()
            }
        }
        
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleClearTerminalScreenNotification(_:)),
            name: Notification.Name("ApexTermClearTerminalScreen"),
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleJumpPreviousPromptNotification(_:)),
            name: .aetherTermJumpPreviousPrompt,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleJumpNextPromptNotification(_:)),
            name: .aetherTermJumpNextPrompt,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(accessibilityOptionsChanged), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        startCursorBlink()
    }

    private func shouldHandleScopedPromptJumpNotification(_ note: Notification) -> Bool {
        guard !isHiddenOrHasHiddenAncestor, ringBuffer?.isInAlternateScreen != true else { return false }
        if let target = note.object as? NativeTerminalView {
            return target === self
        }
        guard let win = window, win.firstResponder === self else { return false }
        return win.isKeyWindow || NSApp?.keyWindow == nil
    }

    @objc private func handleJumpPreviousPromptNotification(_ note: Notification) {
        guard shouldHandleScopedPromptJumpNotification(note) else { return }
        _ = jumpToPreviousCommandPrompt()
    }

    @objc private func handleJumpNextPromptNotification(_ note: Notification) {
        guard shouldHandleScopedPromptJumpNotification(note) else { return }
        _ = jumpToNextCommandPrompt()
    }

    @objc private func handleClearTerminalScreenNotification(_ note: Notification) {
        guard let win = window, win.firstResponder === self else { return }
        guard win.isKeyWindow || NSApp.keyWindow == nil else { return }
        guard ringBuffer?.isInAlternateScreen != true else { return }
        clearScreen()
    }

    @objc private func accessibilityOptionsChanged() {
        startCursorBlink()
        needsDisplay = true
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if AppSettings.shared.followsSystemAppearance {
            applyAppSettings()
        }
    }

    public func applyAppSettings() {
        let settings = AppSettings.shared
        let theme = Self.resolvedThemePreset(for: window?.effectiveAppearance ?? effectiveAppearance)
        let clampedLineHeight = Self.clampedLineHeightMultiple(lineHeightMultiple)
        let baseSize = CGFloat(settings.fontSize)

        let newSettings = AppliedVisualSettings(
            theme: theme,
            followsSystemAppearance: settings.followsSystemAppearance,
            fontName: settings.fontName,
            fontSize: baseSize,
            fontWeight: settings.terminalFontWeight,
            scrollbackMaxLines: settings.scrollbackMaxLines,
            isCursorBlinkEnabled: settings.isCursorBlinkEnabled,
            cursorShape: settings.cursorShape,
            isCopyOnSelectEnabled: settings.isCopyOnSelectEnabled,
            ligaturesEnabled: ligaturesEnabled,
            lineHeightMultiple: clampedLineHeight,
            environmentWatermarkText: environmentWatermarkText
        )

        if lastAppliedVisualSettings == newSettings {
            return
        }

        let prev = lastAppliedVisualSettings
        let scrollbackChanged = (prev == nil) || (prev?.scrollbackMaxLines != newSettings.scrollbackMaxLines)
        let fontSpecChanged = (prev == nil)
            || (prev?.fontName != newSettings.fontName)
            || (prev?.fontSize != newSettings.fontSize)
            || (prev?.fontWeight != newSettings.fontWeight)
        let ligaturesChanged = (prev != nil) && (prev?.ligaturesEnabled != newSettings.ligaturesEnabled)
        let lineHeightChanged = (prev != nil) && (prev?.lineHeightMultiple != newSettings.lineHeightMultiple)
        let typographyChanged = fontSpecChanged || ligaturesChanged || lineHeightChanged
        let themeChanged = (prev == nil) || (prev?.theme != newSettings.theme) || (prev?.followsSystemAppearance != newSettings.followsSystemAppearance)
        let cursorChanged = (prev == nil) || (prev?.isCursorBlinkEnabled != newSettings.isCursorBlinkEnabled) || (prev?.cursorShape != newSettings.cursorShape)
        let watermarkChanged = (prev == nil) || (prev?.environmentWatermarkText != newSettings.environmentWatermarkText)

        lastAppliedVisualSettings = newSettings

        let wasPinned = isPinnedToBottom
        let previousScrollOrigin = enclosingScrollView?.contentView.bounds.origin
        if scrollbackChanged {
            ringBuffer?.setHistoryLimit(settings.scrollbackMaxLines)
        }
        
        // 1. Font, Weight, Ligatures & Line Height
        var resolvedFontChanged = false
        if typographyChanged {
            let resolvedFonts = Self.resolveTerminalFonts(
                familyName: settings.fontName,
                size: baseSize,
                weight: settings.terminalFontWeight
            )
            let resolvedFont = resolvedFonts.base
            resolvedFontChanged = cachedBaseFont.fontName != resolvedFont.fontName
                || cachedBaseFont.pointSize != resolvedFont.pointSize
                || cachedBaseFont.fontDescriptor != resolvedFont.fontDescriptor
                || (prev != nil && prev?.fontWeight != newSettings.fontWeight)
            if resolvedFontChanged || (textStorage?.length ?? 0) == 0 { self.font = resolvedFont }
            self.cachedBaseFont = resolvedFont
            self.cachedBoldFont = resolvedFonts.bold
            self.cachedItalicFont = resolvedFonts.italic
            self.cachedBoldItalicFont = resolvedFonts.boldItalic
            self.cachedCharWidth = max(6, ("M" as NSString).size(withAttributes: [.font: resolvedFont]).width)
            let baseLineHeight = max(12, layoutManager?.defaultLineHeight(for: resolvedFont) ?? ceil(resolvedFont.ascender - resolvedFont.descender + resolvedFont.leading))
            let effectiveLineHeight = clampedLineHeight == 1.0 ? baseLineHeight : ceil(baseLineHeight * clampedLineHeight)
            self.cachedLineHeight = effectiveLineHeight
            let paragraph = NSMutableParagraphStyle()
            paragraph.minimumLineHeight = effectiveLineHeight
            paragraph.maximumLineHeight = effectiveLineHeight
            self.cachedParagraphStyle = paragraph
            self.lastRenderedCursorRect = nil
            if resolvedFontChanged || prev == nil {
                glyphAdvanceCache.removeAll(keepingCapacity: true)
            }
        }
        
        // 2. Theme & Colors
        if themeChanged {
            ensureThemeColorCache(for: theme)
            let bg = cachedThemeDefaultBG
            let fg = cachedThemeDefaultFG
            self.backgroundColor = bg
            self.enclosingScrollView?.backgroundColor = bg
            self.typingAttributes[.foregroundColor] = fg
            self.appearance = settings.followsSystemAppearance ? nil : NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
            self.insertionPointColor = Self.cachedNSColor(hex: theme.cursorColorHex) ?? fg
            self.selectedTextAttributes = [.backgroundColor: Self.cachedNSColor(hex: theme.palette.selection) ?? bg, .foregroundColor: fg]
            if let scroll = enclosingScrollView as? NativeTerminalScrollView { scroll.searchBarOverlay.applyTheme() }
            // Recolor already-rendered scrollback without reconnecting or clearing the buffer.
            if let storage = textStorage, storage.length > 0 {
                storage.beginEditing()
                storage.enumerateAttribute(NSAttributedString.Key("ApexThemeColor"), in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                    guard let index = value as? Int else { return }
                    let isDim = (storage.attribute(NSAttributedString.Key("ApexThemeDim"), at: range.location, effectiveRange: nil) as? Bool) == true
                    let alphaMultiplier: CGFloat = isDim ? 0.55 : 1.0
                    if index == -1 { storage.addAttribute(.foregroundColor, value: fg.withAlphaComponent(fg.alphaComponent * alphaMultiplier), range: range) }
                    else if index == -3 { storage.addAttribute(.foregroundColor, value: bg.withAlphaComponent(bg.alphaComponent * alphaMultiplier), range: range) }
                    else if index >= 0, let color = self.resolvedANSIColor(index: index, theme: theme) {
                        storage.addAttribute(.foregroundColor, value: color.withAlphaComponent(color.alphaComponent * alphaMultiplier), range: range)
                    }
                }
                storage.enumerateAttribute(NSAttributedString.Key("ApexThemeBackground"), in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                    guard let index = value as? Int else { return }
                    if index == -1 { storage.addAttribute(.backgroundColor, value: fg, range: range) }
                    else if index >= 0, let color = self.resolvedANSIColor(index: index, theme: theme) { storage.addAttribute(.backgroundColor, value: color, range: range) }
                }
                storage.endEditing()
            }
        }

        // 2.5 Watermark badge
        if watermarkChanged || themeChanged {
            if let scroll = enclosingScrollView as? NativeTerminalScrollView {
                scroll.updateWatermark(text: environmentWatermarkText, theme: theme)
            }
        }
        
        // 3. Cursor
        if cursorChanged {
            if !settings.isCursorBlinkEnabled {
                stopCursorBlink()
                isCursorVisible = true
            } else if isFocused {
                startCursorBlink()
            }
        }
        
        if themeChanged || typographyChanged {
            renderedScreenRows = nil
            normalModeSnapshot = nil
            if ringBuffer?.isInAlternateScreen == true {
                refresh()
            } else if (resolvedFontChanged || ligaturesChanged || lineHeightChanged) {
                if ringBuffer != nil {
                    // Recompute wide-glyph advances, line height, ligatures, and ANSI font traits for existing output
                    // while preserving active text selection and scroll position.
                    let previousSelection = selectedRange()
                    textStorage?.setAttributedString(NSAttributedString())
                    lastCommittedIndex = 0
                    activeLineStartLocation = 0
                    isPinnedToBottom = wasPinned
                    refresh()
                    if previousSelection.length > 0, let storageLength = textStorage?.length, storageLength > 0 {
                        let clampedLocation = min(previousSelection.location, storageLength)
                        let clampedLength = min(previousSelection.length, storageLength - clampedLocation)
                        if clampedLength > 0 {
                            setSelectedRange(NSRange(location: clampedLocation, length: clampedLength))
                        }
                    }
                    if !wasPinned, let origin = previousScrollOrigin, let clip = enclosingScrollView?.contentView {
                        clip.scroll(to: origin)
                        enclosingScrollView?.reflectScrolledClipView(clip)
                        isPinnedToBottom = false
                    }
                } else if let storage = textStorage, storage.length > 0 {
                    let fullRange = NSRange(location: 0, length: storage.length)
                    storage.beginEditing()
                    if resolvedFontChanged {
                        storage.enumerateAttribute(.font, in: fullRange) { value, range, _ in
                            let oldTraits = (value as? NSFont)?.fontDescriptor.symbolicTraits ?? []
                            let replacement: NSFont
                            if oldTraits.contains(.bold) && oldTraits.contains(.italic) {
                                replacement = cachedBoldItalicFont
                            } else if oldTraits.contains(.bold) {
                                replacement = cachedBoldFont
                            } else if oldTraits.contains(.italic) {
                                replacement = cachedItalicFont
                            } else {
                                replacement = cachedBaseFont
                            }
                            storage.addAttribute(.font, value: replacement, range: range)
                        }
                    }
                    if lineHeightChanged || resolvedFontChanged {
                        storage.addAttribute(.paragraphStyle, value: cachedParagraphStyle, range: fullRange)
                    }
                    if ligaturesChanged {
                        storage.addAttribute(.ligature, value: ligaturesEnabled ? 1 : 0, range: fullRange)
                    }
                    storage.endEditing()
                }
            }
        }

        // 4. Copy behavior
        self.isCopyOnSelectEnabled = settings.isCopyOnSelectEnabled
        
        if themeChanged && !currentMatches.isEmpty { highlightAllMatches() }
        if typographyChanged { self.notifyDimensionsChangedIfNeeded(immediate: true) }
        if themeChanged || typographyChanged || cursorChanged || watermarkChanged {
            self.needsDisplay = true
        }
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented", file: #fileID)
    }
    
    override public var acceptsFirstResponder: Bool { true }
    override public var canBecomeKeyView: Bool { true }
    override public var needsPanelToBecomeKey: Bool { false }
    
    private func syncEffectiveFocusReportingState() {
        let nowFocused = isFocused && (window == nil || isWindowKeyForFocus)
        guard nowFocused != effectiveFocusReportingState else { return }
        effectiveFocusReportingState = nowFocused
        if let payload = ringBuffer?.encodeFocusEvent(focused: nowFocused) {
            onInput?(payload)
        }
    }

    override public func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            isFocused = true
            if let win = window {
                isWindowKeyForFocus = win.isKeyWindow || NSApp?.keyWindow == nil
            }
            inputContext?.activate()
            startCursorBlink()
            syncEffectiveFocusReportingState()
            onFocus?()
        }
        return ok
    }
    
    override public func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            inputContext?.deactivate()
            isFocused = false
            stopCursorBlink()
            syncEffectiveFocusReportingState()
        }
        return ok
    }
    
    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let win = window {
            isWindowKeyForFocus = win.isKeyWindow || NSApp?.keyWindow == nil
            startCursorBlink()
            NotificationCenter.default.addObserver(self, selector: #selector(windowDidBecomeKey), name: NSWindow.didBecomeKeyNotification, object: win)
            NotificationCenter.default.addObserver(self, selector: #selector(windowDidResignKey), name: NSWindow.didResignKeyNotification, object: win)
            syncEffectiveFocusReportingState()
            scheduleRefresh()
        } else {
            isFocused = false
            isWindowKeyForFocus = false
            syncEffectiveFocusReportingState()
            stopCursorBlink()
        }
    }
    
    @objc private func windowDidBecomeKey() {
        isWindowKeyForFocus = true
        startCursorBlink()
        syncEffectiveFocusReportingState()
    }
    
    @objc private func windowDidResignKey() {
        isWindowKeyForFocus = false
        stopCursorBlink()
        syncEffectiveFocusReportingState()
        needsDisplay = true
    }
    
    /// Explicitly tears down timers, notification observers, callbacks, and cached attributed rows.
    public func tearDown() {
        stopCursorBlink()
        resizeDebounceTask?.cancel()
        resizeDebounceTask = nil
        syncWatchdogTask?.cancel()
        syncWatchdogTask = nil
        findResyncTask?.cancel()
        findResyncTask = nil
        promptHighlightClearTask?.cancel()
        promptHighlightClearTask = nil
        highlightedPromptLine = nil
        effectiveFocusReportingState = false
        pendingDimensions = nil
        lastPromptNavigationLine = nil
        scrollDeltaAccumulator = 0
        clearFind()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
            self.settingsObserver = nil
        }
        if let oldBuffer = ringBuffer {
            oldBuffer.detachViewResponseHooks(owner: updateHandlerOwnerID)
            oldBuffer.clearUpdateHandler(owner: updateHandlerOwnerID, clearLegacyUnowned: true)
        }
        ringBuffer = nil
        onInput = nil
        onTriggerSendResponse = nil
        onResize = nil
        onFileDrop = nil
        onFocus = nil
        renderedScreenRows = nil
        renderedScreenLines = nil
        isRenderingAlternateScreen = false
        normalModeSnapshot = nil
        resetRenderedCommittedLines(keepingCapacity: false)
        glyphAdvanceCache.removeAll(keepingCapacity: false)
        textStorage?.setAttributedString(NSAttributedString())
    }
    
    isolated deinit {
        cursorBlinkTimer?.invalidate()
        resizeDebounceTask?.cancel()
        syncWatchdogTask?.cancel()
        findResyncTask?.cancel()
        promptHighlightClearTask?.cancel()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if let settingsObserver { NotificationCenter.default.removeObserver(settingsObserver) }
    }
    
    // MARK: - Terminal Cursor Implementation
    
    /// Cursor geometry is also used by IME positioning and viewport regression checks.
    var terminalCursorRect: NSRect? { getCursorRect() }

    private func getCursorRect() -> NSRect? {
        guard let layoutManager = self.layoutManager,
              let textContainer = self.textContainer,
              let storage = self.textStorage else { return nil }
        
        let origin = self.textContainerOrigin
        let lineHeight = max(12, cachedLineHeight)
        let shape = AppSettings.shared.cursorShape
        let charWidth = max(6, cachedCharWidth)
        let cursorWidth: CGFloat = (shape == .bar) ? 2.5 : charWidth
        
        // 1. Alternate screen buffer mode (Vim, Less, Htop): precise 2D cell grid coordinates
        if let buffer = ringBuffer, buffer.isInAlternateScreen {
            let pos = buffer.cursorPosition
            let row = max(0, pos.row)
            let col = max(0, pos.column)
            let x = origin.x + CGFloat(col) * charWidth
            let y = origin.y + CGFloat(row) * lineHeight
            if shape == .underline {
                return NSRect(x: x, y: y + lineHeight - 2.5, width: cursorWidth, height: 2.5)
            } else {
                return NSRect(x: x, y: y, width: cursorWidth, height: lineHeight)
            }
        }
        
        // 2. Normal scrollback mode:
        let length = storage.length
        if length == 0 {
            if shape == .underline {
                return NSRect(x: origin.x, y: origin.y + lineHeight - 2.5, width: cursorWidth, height: 2.5)
            } else {
                return NSRect(x: origin.x, y: origin.y, width: cursorWidth, height: lineHeight)
            }
        }
        
        let cursorCol = ringBuffer?.activeCursorUTF16Offset ?? (length - activeLineStartLocation)
        let cursorCharIndex = min(length, max(0, activeLineStartLocation + cursorCol))
        
        let x: CGFloat
        let y: CGFloat
        let h: CGFloat
        
        if cursorCharIndex < length {
            let glyph = layoutManager.glyphIndexForCharacter(at: cursorCharIndex)
            if layoutManager.numberOfGlyphs > 0, glyph < layoutManager.numberOfGlyphs {
                let charRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
                x = origin.x + charRect.minX
                y = origin.y + charRect.minY
                h = charRect.height > 0 ? charRect.height : lineHeight
            } else {
                x = origin.x
                y = origin.y
                h = lineHeight
            }
        } else {
            let lastChar = (storage.string as NSString).substring(with: NSRange(location: length - 1, length: 1))
            if lastChar == "\n" || lastChar == "\r" {
                let extraRect = layoutManager.extraLineFragmentRect
                if extraRect.height > 0 {
                    x = origin.x + extraRect.minX
                    y = origin.y + extraRect.minY
                    h = extraRect.height
                } else {
                    let glyph = layoutManager.glyphIndexForCharacter(at: length - 1)
                    if layoutManager.numberOfGlyphs > 0, glyph < layoutManager.numberOfGlyphs {
                        let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                        x = origin.x
                        y = origin.y + lineRect.maxY
                        h = lineHeight
                    } else {
                        x = origin.x
                        y = origin.y
                        h = lineHeight
                    }
                }
            } else {
                let lastGlyph = layoutManager.glyphIndexForCharacter(at: length - 1)
                if layoutManager.numberOfGlyphs > 0, lastGlyph < layoutManager.numberOfGlyphs {
                    let charRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: lastGlyph, length: 1), in: textContainer)
                    x = origin.x + charRect.maxX
                    y = origin.y + charRect.minY
                    h = charRect.height > 0 ? charRect.height : lineHeight
                } else {
                    x = origin.x
                    y = origin.y
                    h = lineHeight
                }
            }
        }
        
        if shape == .underline {
            return NSRect(x: x, y: y + h - 2.5, width: cursorWidth, height: 2.5)
        } else {
            return NSRect(x: x, y: y, width: cursorWidth, height: h)
        }
    }
    
    override public func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawCommandGutterIndicators(in: dirtyRect)
        
        if !currentMarkedText.isEmpty {
            drawComposition()
            return
        }
        guard ringBuffer?.isCursorHidden != true, let rect = getCursorRect() else { return }
        let focused = (window?.isKeyWindow == true && window?.firstResponder == self)
        if focused {
            guard isCursorVisible else { return }
        }
        lastRenderedCursorRect = rect
        let theme = Self.resolvedThemePreset(for: window?.effectiveAppearance ?? effectiveAppearance)
        let themeCursor = Self.cachedNSColor(hex: theme.cursorColorHex)
        let shape = AppSettings.shared.cursorShape
        if focused {
            let baseColor = themeCursor ?? NSColor(red: 0.20, green: 0.78, blue: 0.95, alpha: 0.95)
            let cursorColor = (shape == .block) ? baseColor.withAlphaComponent(0.70) : baseColor
            cursorColor.setFill()
            let path = NSBezierPath(roundedRect: rect, xRadius: 1.0, yRadius: 1.0)
            path.fill()
        } else {
            // Unfocused: render clear hollow outline border so cursor position is never lost
            let unfocusedColor = (themeCursor ?? NSColor.textColor).withAlphaComponent(0.55)
            unfocusedColor.setStroke()
            let strokeRect = rect.insetBy(dx: 0.5, dy: 0.5)
            let path = NSBezierPath(roundedRect: strokeRect, xRadius: 1.0, yRadius: 1.0)
            path.lineWidth = 1.2
            path.stroke()
        }
    }

    private func drawCommandGutterIndicators(in dirtyRect: NSRect) {
        // Gutter dots & transient prompt mark highlight live within x = 0...14; skip on body-only redraws.
        guard dirtyRect.minX <= 16 else { return }
        guard let buffer = ringBuffer, !buffer.isInAlternateScreen,
              let layoutManager = self.layoutManager,
              let textContainer = self.textContainer,
              let storage = self.textStorage, storage.length > 0 else { return }
        let records = buffer.shellIntegration.allRecords()
        let activeHighlightLine = highlightedPromptLine
        guard !records.isEmpty || activeHighlightLine != nil else { return }
        let visibleCount = max(0, renderedCommittedLineLengths.count - renderedLineHead)
        guard visibleCount > 0 else { return }
        let oldestLine = Int(lastCommittedIndex) - visibleCount

        let containerRect = dirtyRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
        let visibleGlyphRange = layoutManager.glyphRange(forBoundingRectWithoutAdditionalLayout: containerRect, in: textContainer)
        guard visibleGlyphRange.length > 0 else { return }
        let visibleCharRange = layoutManager.characterRange(forGlyphRange: visibleGlyphRange, actualGlyphRange: nil)

        // O(log N) lookup of visible committed line range using cumulative prefix sums
        let startOffset = firstRenderedLineOffset(withEndAtOrAfter: visibleCharRange.location)
        guard startOffset < visibleCount else { return }
        let maxVisibleChar = NSMaxRange(visibleCharRange)
        let endOffset = min(visibleCount - 1, firstRenderedLineOffset(withEndAtOrAfter: maxVisibleChar))
        let minVisibleLine = oldestLine + startOffset
        let maxVisibleLine = oldestLine + endOffset
        var drewHighlightedPrompt = false

        for record in records where record.promptStartLine >= minVisibleLine && record.promptStartLine <= maxVisibleLine {
            let relOffset = record.promptStartLine - oldestLine
            guard relOffset >= 0 && relOffset < visibleCount else { continue }
            let charOffset = charOffsetForRenderedLine(relativeIndex: relOffset)
            guard charOffset < storage.length else { continue }
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: charOffset)
            guard layoutManager.numberOfGlyphs > 0, glyphIndex < layoutManager.numberOfGlyphs else { continue }
            let fragRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
            let indicatorColor: NSColor
            if let exitCode = record.exitCode {
                indicatorColor = (exitCode == 0) ? (Self.cachedNSColor(hex: "#30D158") ?? .systemGreen) : (Self.cachedNSColor(hex: "#FF453A") ?? .systemRed)
            } else {
                indicatorColor = Self.cachedNSColor(hex: "#FFD60A") ?? .systemYellow
            }
            let isHighlighted = (activeHighlightLine == record.promptStartLine)
            if isHighlighted {
                drewHighlightedPrompt = true
                let haloRect = NSRect(
                    x: 1.5,
                    y: textContainerOrigin.y + fragRect.minY + 1,
                    width: 6.5,
                    height: max(10, fragRect.height - 2)
                )
                indicatorColor.withAlphaComponent(0.28).setFill()
                NSBezierPath(roundedRect: haloRect, xRadius: 3.0, yRadius: 3.0).fill()
            }
            let dotRect = NSRect(
                x: isHighlighted ? 2.5 : 3,
                y: textContainerOrigin.y + fragRect.minY + max(2, (fragRect.height - (isHighlighted ? 12 : 8)) / 2),
                width: isHighlighted ? 4.5 : 3,
                height: min(isHighlighted ? 14 : 10, max(6, fragRect.height - (isHighlighted ? 2 : 4)))
            )
            indicatorColor.withAlphaComponent(isHighlighted ? 1.0 : 0.85).setFill()
            NSBezierPath(roundedRect: dotRect, xRadius: 2.0, yRadius: 2.0).fill()
        }

        if !drewHighlightedPrompt,
           let highlightLine = activeHighlightLine,
           highlightLine >= minVisibleLine && highlightLine <= Int(lastCommittedIndex) {
            let relOffset = min(max(0, highlightLine - oldestLine), visibleCount - 1)
            let charOffset = min(max(0, charOffsetForRenderedLine(relativeIndex: relOffset)), max(0, storage.length - 1))
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: charOffset)
            if layoutManager.numberOfGlyphs > 0, glyphIndex < layoutManager.numberOfGlyphs {
                let fragRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
                let theme = Self.resolvedThemePreset(for: window?.effectiveAppearance ?? effectiveAppearance)
                let accent = Self.cachedNSColor(hex: theme.palette.accent) ?? .controlAccentColor
                let haloRect = NSRect(
                    x: 1.5,
                    y: textContainerOrigin.y + fragRect.minY + 1,
                    width: 6.5,
                    height: max(10, fragRect.height - 2)
                )
                accent.withAlphaComponent(0.26).setFill()
                NSBezierPath(roundedRect: haloRect, xRadius: 3.0, yRadius: 3.0).fill()
                let barRect = NSRect(
                    x: 2.5,
                    y: textContainerOrigin.y + fragRect.minY + max(2, (fragRect.height - 12) / 2),
                    width: 4.5,
                    height: min(14, max(6, fragRect.height - 2))
                )
                accent.setFill()
                NSBezierPath(roundedRect: barRect, xRadius: 2.0, yRadius: 2.0).fill()
            }
        }
    }
    
    /// Preedit is an overlay: it must never enter the remote-output storage or SSH stream.
    private func drawComposition() {
        let font = cachedBaseFont
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: textColor ?? .textColor,
            .backgroundColor: backgroundColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
        let rect = compositionRect()
        backgroundColor.setFill()
        rect.fill()
        (currentMarkedText as NSString).draw(at: rect.origin, withAttributes: attributes)
    }

    private func compositionRect() -> NSRect {
        let font = cachedBaseFont
        let height = max(12, cachedLineHeight)
        var rect = getCursorRect() ?? NSRect(x: textContainerOrigin.x, y: textContainerOrigin.y, width: 12, height: height)
        if AppSettings.shared.cursorShape == .underline { rect.origin.y -= height - 2.5 }
        // CJK fallback fonts can have a taller line than the terminal's monospaced font.
        // A constrained text rectangle must not suppress the entire preedit line.
        let measured = (currentMarkedText as NSString).size(withAttributes: [.font: font])
        rect.size = NSSize(width: max(12, ceil(measured.width) + 2), height: max(height, ceil(measured.height) + 2))
        return rect
    }

    public func startCursorBlink() {
        cursorBlinkTimer?.invalidate()
        cursorBlinkTimer = nil
        guard isFocused, window?.isKeyWindow == true, !isHiddenOrHasHiddenAncestor,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            isCursorVisible = true
            needsDisplay = true
            return
        }
        guard AppSettings.shared.isCursorBlinkEnabled else {
            isCursorVisible = true
            needsDisplay = true
            return
        }
        isCursorVisible = true
        needsDisplay = true
        cursorBlinkTimer = Timer.scheduledTimer(withTimeInterval: 0.55, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isCursorVisible.toggle()
                if let rect = self.getCursorRect() {
                    if let old = self.lastRenderedCursorRect, old != rect {
                        self.setNeedsDisplay(old.insetBy(dx: -4, dy: -4))
                    }
                    self.setNeedsDisplay(rect.insetBy(dx: -4, dy: -4))
                } else if let old = self.lastRenderedCursorRect {
                    // Empty or transitional terminal buffer: avoid repainting the entire view every 550ms
                    self.setNeedsDisplay(old.insetBy(dx: -4, dy: -4))
                }
            }
        }
    }
    
    public func stopCursorBlink() {
        cursorBlinkTimer?.invalidate()
        cursorBlinkTimer = nil
        needsDisplay = true
    }
    
    public func resetCursorBlink() {
        isCursorVisible = true
        guard window != nil else {
            needsDisplay = true
            return
        }
        let newRect = getCursorRect()
        if let old = lastRenderedCursorRect {
            setNeedsDisplay(old.insetBy(dx: -4, dy: -4))
        }
        if let current = newRect {
            setNeedsDisplay(current.insetBy(dx: -4, dy: -4))
            lastRenderedCursorRect = current
        } else {
            needsDisplay = true
        }
    }
    
    // MARK: - Terminal In-View Search State & Navigation
    
    public private(set) var currentMatches: [NSRange] = []
    public private(set) var currentMatchIndex: Int = -1
    public private(set) var lastFindQuery: String = ""
    public var isFindCaseSensitive: Bool = false
    public var isFindRegexEnabled: Bool = false
    public private(set) var isFindRegexInvalid: Bool = false
    
    public func selectedRangeText() -> String? {
        let range = selectedRange()
        guard range.length > 0, let storage = textStorage, range.location + range.length <= storage.length else { return nil }
        return (storage.string as NSString).substring(with: range)
    }
    
    @discardableResult
    public func performFind(query: String) -> Int {
        performFind(query: query, caseSensitive: isFindCaseSensitive, isRegex: isFindRegexEnabled, scrollToMatch: true)
    }

    @discardableResult
    public func performFind(
        query: String,
        caseSensitive: Bool,
        isRegex: Bool,
        scrollToMatch: Bool = true,
        preferredMatchIndex: Int = 0
    ) -> Int {
        isFindCaseSensitive = caseSensitive
        isFindRegexEnabled = isRegex
        isFindRegexInvalid = false
        clearHighlightAttributes()
        currentMatches.removeAll()
        currentMatchIndex = -1
        
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let storage = self.textStorage else {
            lastFindQuery = ""
            return 0
        }
        lastFindQuery = query
        
        let string = storage.string as NSString
        let totalLength = string.length
        let maxMatches = 5000
        if isRegex {
            let options: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
            do {
                let regex = try NSRegularExpression(pattern: query, options: options)
                // Time-budget regex enumeration on @MainActor so pathological backtracking cannot hang the UI.
                let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ 180_000_000
                var matchChecks = 0
                regex.enumerateMatches(in: storage.string, options: [.reportProgress], range: NSRange(location: 0, length: totalLength)) { result, _, stop in
                    matchChecks &+= 1
                    if (matchChecks & 0x3F) == 0 && DispatchTime.now().uptimeNanoseconds >= deadlineNs {
                        stop.pointee = true
                        return
                    }
                    guard let range = result?.range, range.length > 0 else { return }
                    currentMatches.append(range)
                    if currentMatches.count >= maxMatches {
                        stop.pointee = true
                    }
                }
            } catch {
                isFindRegexInvalid = true
                return 0
            }
        } else {
            let options: NSString.CompareOptions = caseSensitive ? [] : .caseInsensitive
            var searchRange = NSRange(location: 0, length: totalLength)
            while searchRange.location < totalLength && currentMatches.count < maxMatches {
                searchRange.length = totalLength - searchRange.location
                let found = string.range(of: trimmed, options: options, range: searchRange)
                if found.location != NSNotFound {
                    currentMatches.append(found)
                    searchRange.location = found.location + max(1, found.length)
                } else {
                    break
                }
            }
        }
        
        if !currentMatches.isEmpty {
            currentMatchIndex = min(max(0, preferredMatchIndex), currentMatches.count - 1)
            highlightAllMatches()
            if scrollToMatch {
                scrollToCurrentMatch()
            }
        }
        return currentMatches.count
    }

    public func resyncFindIfNeeded() {
        guard !lastFindQuery.isEmpty else { return }
        let prevIndex = max(0, currentMatchIndex)
        _ = performFind(
            query: lastFindQuery,
            caseSensitive: isFindCaseSensitive,
            isRegex: isFindRegexEnabled,
            scrollToMatch: false,
            preferredMatchIndex: prevIndex
        )
        (enclosingScrollView as? NativeTerminalScrollView)?.searchBarOverlay.updateMatchLabel()
    }

    private func scheduleFindResync() {
        guard !lastFindQuery.isEmpty else { return }
        findResyncTask?.cancel()
        findResyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            self.findResyncTask = nil
            self.resyncFindIfNeeded()
        }
    }
    
    public func findNext() -> NSRange? {
        guard !currentMatches.isEmpty else { return nil }
        if let storage = textStorage, currentMatches.contains(where: { NSMaxRange($0) > storage.length }) {
            clearFind()
            (enclosingScrollView as? NativeTerminalScrollView)?.searchBarOverlay.updateMatchLabel()
            return nil
        }
        let previousIndex = currentMatchIndex
        currentMatchIndex = (currentMatchIndex + 1) % currentMatches.count
        updateActiveMatchHighlight(previousIndex: previousIndex, newIndex: currentMatchIndex)
        scrollToCurrentMatch()
        return currentMatchIndex >= 0 && currentMatchIndex < currentMatches.count ? currentMatches[currentMatchIndex] : nil
    }
    
    public func findPrevious() -> NSRange? {
        guard !currentMatches.isEmpty else { return nil }
        if let storage = textStorage, currentMatches.contains(where: { NSMaxRange($0) > storage.length }) {
            clearFind()
            (enclosingScrollView as? NativeTerminalScrollView)?.searchBarOverlay.updateMatchLabel()
            return nil
        }
        let previousIndex = currentMatchIndex
        currentMatchIndex = (currentMatchIndex - 1 + currentMatches.count) % currentMatches.count
        updateActiveMatchHighlight(previousIndex: previousIndex, newIndex: currentMatchIndex)
        scrollToCurrentMatch()
        return currentMatchIndex >= 0 && currentMatchIndex < currentMatches.count ? currentMatches[currentMatchIndex] : nil
    }
    
    public func clearFind() {
        findResyncTask?.cancel()
        findResyncTask = nil
        lastFindQuery = ""
        isFindRegexInvalid = false
        clearHighlightAttributes()
        currentMatches.removeAll()
        currentMatchIndex = -1
    }

    private func resolvedFindColors() -> (matchBg: NSColor, matchFg: NSColor, currentBg: NSColor, currentFg: NSColor) {
        let palette = Self.resolvedThemePreset(for: window?.effectiveAppearance ?? effectiveAppearance).palette
        let matchBg = Self.cachedNSColor(hex: palette.selection) ?? .selectedTextBackgroundColor
        let matchFg = Self.cachedNSColor(hex: palette.foreground) ?? .labelColor
        let currentBg = Self.cachedNSColor(hex: palette.accent) ?? .selectedTextBackgroundColor
        let currentFgHex = ThemePalette.contrast("#FFFFFF", palette.accent) >= 4.5 ? "#FFFFFF" : "#000000"
        let currentFg = Self.cachedNSColor(hex: currentFgHex) ?? .labelColor
        return (matchBg, matchFg, currentBg, currentFg)
    }

    /// Incrementally swaps temporary highlight attributes on only the old and new active matches (O(1) instead of O(5000)).
    private func updateActiveMatchHighlight(previousIndex: Int, newIndex: Int) {
        guard let layoutManager = self.layoutManager, let storage = self.textStorage else { return }
        let colors = resolvedFindColors()
        if previousIndex >= 0 && previousIndex < currentMatches.count && previousIndex != newIndex {
            let oldRange = currentMatches[previousIndex]
            if NSMaxRange(oldRange) <= storage.length {
                layoutManager.addTemporaryAttribute(.backgroundColor, value: colors.matchBg, forCharacterRange: oldRange)
                layoutManager.addTemporaryAttribute(.foregroundColor, value: colors.matchFg, forCharacterRange: oldRange)
            }
        }
        if newIndex >= 0 && newIndex < currentMatches.count {
            let newRange = currentMatches[newIndex]
            if NSMaxRange(newRange) <= storage.length {
                layoutManager.addTemporaryAttribute(.backgroundColor, value: colors.currentBg, forCharacterRange: newRange)
                layoutManager.addTemporaryAttribute(.foregroundColor, value: colors.currentFg, forCharacterRange: newRange)
            }
        }
    }
    
    private func highlightAllMatches() {
        guard let layoutManager = self.layoutManager, let storage = self.textStorage else { return }
        let fullRange = NSRange(location: 0, length: storage.length)
        layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: fullRange)
        let colors = resolvedFindColors()
        
        for (index, range) in currentMatches.enumerated() {
            guard range.location + range.length <= storage.length else { continue }
            let isCurrent = (index == currentMatchIndex)
            layoutManager.addTemporaryAttribute(.backgroundColor, value: isCurrent ? colors.currentBg : colors.matchBg, forCharacterRange: range)
            layoutManager.addTemporaryAttribute(.foregroundColor, value: isCurrent ? colors.currentFg : colors.matchFg, forCharacterRange: range)
        }
    }
    
    private func clearHighlightAttributes() {
        guard let layoutManager = self.layoutManager, let storage = self.textStorage, storage.length > 0 else { return }
        let range = NSRange(location: 0, length: storage.length)
        layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
    }
    
    private func scrollToCurrentMatch() {
        guard currentMatchIndex >= 0 && currentMatchIndex < currentMatches.count,
              let storage = self.textStorage else { return }
        let range = currentMatches[currentMatchIndex]
        guard NSMaxRange(range) <= storage.length else {
            clearFind()
            (enclosingScrollView as? NativeTerminalScrollView)?.searchBarOverlay.updateMatchLabel()
            return
        }
        self.scrollRangeToVisible(range)
    }
    
    // MARK: - URL Detection, File Path Detection & Cmd+Click Support
    
    public struct DetectedURLMatch: Equatable, Sendable {
        public let url: URL
        public let range: NSRange
        public let originalString: String
        
        public init(url: URL, range: NSRange, originalString: String) {
            self.url = url
            self.range = range
            self.originalString = originalString
        }
    }

    public struct DetectedFileLocation: Equatable, Sendable {
        public let path: String
        public let line: Int?
        public let column: Int?
        public let range: NSRange

        public init(path: String, line: Int? = nil, column: Int? = nil, range: NSRange) {
            self.path = path
            self.line = line
            self.column = column
            self.range = range
        }
    }
    
    private nonisolated static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private nonisolated static let fileLocationRegex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_:])((?:(?:\.\.?|~)?/(?:[A-Za-z0-9._+\-@]+/)*[A-Za-z0-9._+\-@]+)|(?:(?:[A-Za-z0-9._+\-@]+/)+[A-Za-z0-9._+\-@]+)|(?:[A-Za-z0-9._+\-@]+\.[A-Za-z][A-Za-z0-9]{0,9})):([1-9]\d*)(?::([1-9]\d*))?(?!:\d|/)"#,
        options: []
    )

    public nonisolated static func detectURLs(in text: String) -> [DetectedURLMatch] {
        guard let detector = Self.linkDetector else { return [] }
        let nsText = text as NSString
        let rawMatches = detector.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
        
        var results: [DetectedURLMatch] = []
        let trailingPunctuation = CharacterSet(charactersIn: ".,;:)]}>'\"")
        
        for match in rawMatches {
            guard let url = match.url else { continue }
            var range = match.range
            var matchStr = nsText.substring(with: range)
            
            while let last = matchStr.unicodeScalars.last, trailingPunctuation.contains(last) {
                matchStr.removeLast()
                range.length -= 1
            }
            
            if let cleanURL = URL(string: matchStr), (cleanURL.scheme == "http" || cleanURL.scheme == "https" || cleanURL.scheme == "ssh" || cleanURL.scheme == "ftp") {
                results.append(DetectedURLMatch(url: cleanURL, range: range, originalString: matchStr))
            } else if let validScheme = url.scheme, validScheme == "http" || validScheme == "https" {
                results.append(DetectedURLMatch(url: url, range: range, originalString: matchStr))
            }
        }
        return results
    }

    public nonisolated static func detectFileLocations(in text: String) -> [DetectedFileLocation] {
        guard let regex = Self.fileLocationRegex, !text.isEmpty else { return [] }
        let urlRanges = detectURLs(in: text).map(\.range)
        let nsText = text as NSString
        let rawMatches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
        var results: [DetectedFileLocation] = []

        for match in rawMatches {
            let fullRange = match.range
            if urlRanges.contains(where: { NSIntersectionRange($0, fullRange).length > 0 }) {
                continue
            }
            let pathRange = match.range(at: 1)
            let lineRange = match.range(at: 2)
            guard pathRange.location != NSNotFound, lineRange.location != NSNotFound else { continue }
            let path = nsText.substring(with: pathRange)
            guard !path.isEmpty, let line = Int(nsText.substring(with: lineRange)) else { continue }
            var column: Int? = nil
            let colRange = match.range(at: 3)
            if colRange.location != NSNotFound {
                column = Int(nsText.substring(with: colRange))
            }
            results.append(DetectedFileLocation(path: path, line: line, column: column, range: fullRange))
        }
        return results
    }

    private func resolvedPointLineContext(at point: NSPoint) -> (charIndex: Int, lineRange: NSRange, lineText: String)? {
        guard let storage = self.textStorage, storage.length > 0,
              let layoutManager = self.layoutManager,
              let textContainer = self.textContainer else { return nil }
        let containerPoint = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        guard layoutManager.numberOfGlyphs > 0 else { return nil }
        let glyphIndex = layoutManager.glyphIndex(for: containerPoint, in: textContainer)
        guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        guard charIndex < storage.length else { return nil }

        let lineRect = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        guard lineRect.insetBy(dx: -4, dy: -4).contains(containerPoint) else { return nil }

        let text = storage.string as NSString
        let lineRange = text.lineRange(for: NSRange(location: charIndex, length: 0))
        let lineText = text.substring(with: lineRange)
        return (charIndex, lineRange, lineText)
    }

    private func cachedLineDetections(for context: (charIndex: Int, lineRange: NSRange, lineText: String)) -> (urls: [DetectedURLMatch], fileLocations: [DetectedFileLocation]) {
        if cachedHoverLineRange == context.lineRange && cachedHoverLineText == context.lineText {
            return (cachedHoverURLs, cachedHoverFileLocations)
        }
        let urls = Self.detectURLs(in: context.lineText)
        let locations = Self.detectFileLocations(in: context.lineText)
        cachedHoverLineRange = context.lineRange
        cachedHoverLineText = context.lineText
        cachedHoverURLs = urls
        cachedHoverFileLocations = locations
        return (urls, locations)
    }

    public func fileLocationAtPoint(_ point: NSPoint) -> DetectedFileLocation? {
        guard let storage = self.textStorage,
              let context = resolvedPointLineContext(at: point) else { return nil }
        if (storage.attribute(.link, at: context.charIndex, effectiveRange: nil) as? URL) != nil {
            return nil
        }
        let detected = cachedLineDetections(for: context)
        for match in detected.urls {
            let globalRange = NSRange(location: context.lineRange.location + match.range.location, length: match.range.length)
            if NSLocationInRange(context.charIndex, globalRange) {
                return nil
            }
        }
        for location in detected.fileLocations {
            let globalRange = NSRange(location: context.lineRange.location + location.range.location, length: location.range.length)
            if NSLocationInRange(context.charIndex, globalRange) {
                return DetectedFileLocation(
                    path: location.path,
                    line: location.line,
                    column: location.column,
                    range: globalRange
                )
            }
        }
        return nil
    }

    private func fileURL(for location: DetectedFileLocation) -> URL {
        let rawPath = location.path
        if rawPath.hasPrefix("/") {
            return URL(fileURLWithPath: rawPath)
        }
        if rawPath.hasPrefix("~/") {
            let expanded = (rawPath as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded)
        }
        if let cwd = ringBuffer?.shellIntegration.workingDirectory, !cwd.isEmpty {
            let cleanRelative = rawPath.hasPrefix("./") ? String(rawPath.dropFirst(2)) : rawPath
            return URL(fileURLWithPath: cwd).appendingPathComponent(cleanRelative).standardized
        }
        return URL(fileURLWithPath: rawPath)
    }

    public func openDetectedFileLocation(_ location: DetectedFileLocation) {
        var userInfo: [String: Any] = ["path": location.path]
        if let line = location.line { userInfo["line"] = line }
        if let column = location.column { userInfo["column"] = column }
        if let cwd = ringBuffer?.shellIntegration.workingDirectory {
            userInfo["workingDirectory"] = cwd
        }
        NotificationCenter.default.post(
            name: Self.openDetectedFilePathNotification,
            object: self,
            userInfo: userInfo
        )
    }
    
    public func urlAtPoint(_ point: NSPoint) -> URL? {
        guard let storage = self.textStorage,
              let context = resolvedPointLineContext(at: point) else { return nil }
        if let osc8URL = storage.attribute(.link, at: context.charIndex, effectiveRange: nil) as? URL {
            return osc8URL
        }
        
        let detected = cachedLineDetections(for: context)
        for match in detected.urls {
            let globalRange = NSRange(location: context.lineRange.location + match.range.location, length: match.range.length)
            if NSLocationInRange(context.charIndex, globalRange) {
                return match.url
            }
        }
        for location in detected.fileLocations {
            let globalRange = NSRange(location: context.lineRange.location + location.range.location, length: location.range.length)
            if NSLocationInRange(context.charIndex, globalRange) {
                return fileURL(for: DetectedFileLocation(
                    path: location.path,
                    line: location.line,
                    column: location.column,
                    range: globalRange
                ))
            }
        }
        return nil
    }
    
    public func getSelectedURL() -> URL? {
        let range = selectedRange()
        guard range.length > 0, let storage = textStorage, range.location + range.length <= storage.length else { return nil }
        let str = (storage.string as NSString).substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: str), url.scheme == "http" || url.scheme == "https" {
            return url
        }
        return nil
    }
    
    private var trackingArea: NSTrackingArea?
    
    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingArea {
            removeTrackingArea(old)
        }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .cursorUpdate, .activeInKeyWindow], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }
    
    override public func mouseMoved(with event: NSEvent) {
        if ringBuffer?.mouseTrackingMode == 1003, sendMouseReport(event, button: 35) { return }
        super.mouseMoved(with: event)
        updateCursorForEvent(event)
    }
    
    override public func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        updateCursorForEvent(event)
    }
    
    private func updateCursorForEvent(_ event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            let pt = convert(event.locationInWindow, from: nil)
            if urlAtPoint(pt) != nil {
                NSCursor.pointingHand.set()
                return
            }
        }
        NSCursor.iBeam.set()
    }
    
    override public func cursorUpdate(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            let pt = convert(event.locationInWindow, from: nil)
            if urlAtPoint(pt) != nil {
                NSCursor.pointingHand.set()
                return
            }
        }
        super.cursorUpdate(with: event)
    }
    
    /// Shift temporarily restores local selection while an application owns the mouse.
    private func mouseReport(_ event: NSEvent, button: Int, release: Bool = false) -> Data? {
        guard let buffer = ringBuffer, buffer.mouseTrackingMode != 0,
              !event.modifierFlags.contains(.shift), !event.modifierFlags.contains(.command) else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let width = max(6, cachedCharWidth)
        let height = max(12, cachedLineHeight)
        let dimensions = buffer.dimensions
        let viewportOriginY: CGFloat = buffer.isInAlternateScreen
            ? 0
            : (enclosingScrollView?.contentView.bounds.origin.y ?? 0)
        let rawCol = floor((point.x - textContainerOrigin.x) / width)
        let rawRow = floor((point.y - viewportOriginY - textContainerOrigin.y) / height)
        let colInt = rawCol.isFinite ? Int(min(Double(dimensions.columns), max(0.0, rawCol))) + 1 : 1
        let rowInt = rawRow.isFinite ? Int(min(Double(dimensions.rows), max(0.0, rawRow))) + 1 : 1
        let column = min(dimensions.columns, max(1, colInt))
        let row = min(dimensions.rows, max(1, rowInt))
        let modifiers = (event.modifierFlags.contains(.option) ? 8 : 0) + (event.modifierFlags.contains(.control) ? 16 : 0)
        let code = button + modifiers
        if buffer.isSGRMouseEnabled {
            return Data("\u{1B}[<\(code);\(column);\(row)\(release ? "m" : "M")".utf8)
        }
        return Data([0x1B, 0x5B, 0x4D, UInt8((release ? 3 + modifiers : code) + 32), UInt8(min(column, 223) + 32), UInt8(min(row, 223) + 32)])
    }

    private func sendMouseReport(_ event: NSEvent, button: Int, release: Bool = false) -> Bool {
        guard let report = mouseReport(event, button: button, release: release) else { return false }
        onInput?(report)
        return true
    }

    override public func mouseDragged(with event: NSEvent) {
        if let buffer = ringBuffer, buffer.mouseTrackingMode != 0,
           !event.modifierFlags.contains(.shift), !event.modifierFlags.contains(.command) {
            if buffer.mouseTrackingMode != 1000 { _ = sendMouseReport(event, button: 32) }
            return
        }
        super.mouseDragged(with: event)
    }

    override public func rightMouseUp(with event: NSEvent) {
        if sendMouseReport(event, button: 2, release: true) { return }
        super.rightMouseUp(with: event)
    }

    override public func rightMouseDragged(with event: NSEvent) {
        if let buffer = ringBuffer, buffer.mouseTrackingMode != 0,
           !event.modifierFlags.contains(.shift), !event.modifierFlags.contains(.command) {
            if buffer.mouseTrackingMode != 1000 { _ = sendMouseReport(event, button: 34) }
            return
        }
        super.rightMouseDragged(with: event)
    }

    override public func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2, sendMouseReport(event, button: 1) { return }
        super.otherMouseDown(with: event)
    }

    override public func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2, sendMouseReport(event, button: 1, release: true) { return }
        super.otherMouseUp(with: event)
    }

    override public func otherMouseDragged(with event: NSEvent) {
        if event.buttonNumber == 2, let buffer = ringBuffer, buffer.mouseTrackingMode != 0,
           !event.modifierFlags.contains(.shift), !event.modifierFlags.contains(.command) {
            if buffer.mouseTrackingMode != 1000 { _ = sendMouseReport(event, button: 33) }
            return
        }
        super.otherMouseDragged(with: event)
    }

    override public func mouseDown(with event: NSEvent) {
        self.window?.makeFirstResponder(self)
        onFocus?()
        
        if sendMouseReport(event, button: 0) { return }
        if event.modifierFlags.contains(.command) {
            let pt = convert(event.locationInWindow, from: nil)
            if let fileLocation = fileLocationAtPoint(pt) {
                openDetectedFileLocation(fileLocation)
                return
            }
            if let url = urlAtPoint(pt) {
                NSWorkspace.shared.open(url)
                return
            }
        }
        super.mouseDown(with: event)
    }

    override public func clicked(onLink link: Any, at charIndex: Int) {
        // Require Cmd+Click to open OSC 8 links so plain clicks remain available for text selection.
        guard NSApp.currentEvent?.modifierFlags.contains(.command) == true else { return }
        if let url = link as? URL {
            NSWorkspace.shared.open(url)
        } else if let str = link as? String, let url = URL(string: str) {
            NSWorkspace.shared.open(url)
        }
    }
    
    override public func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        if !stillSelectingFlag && isCopyOnSelectEnabled {
            copySelectionToPasteboardIfAny()
        }
    }
    
    override public func mouseUp(with event: NSEvent) {
        if sendMouseReport(event, button: 0, release: true) { return }
        super.mouseUp(with: event)
        if isCopyOnSelectEnabled {
            copySelectionToPasteboardIfAny()
        }
    }
    
    override public func scrollWheel(with event: NSEvent) {
        lastPromptNavigationLine = nil
        let buffer = ringBuffer
        let wantsMouseWheelReport = buffer != nil
            && buffer!.mouseTrackingMode != 0
            && !event.modifierFlags.contains(.shift)
            && !event.modifierFlags.contains(.command)
        let isAltScreen = buffer?.isInAlternateScreen == true

        guard wantsMouseWheelReport || isAltScreen else {
            scrollDeltaAccumulator = 0
            super.scrollWheel(with: event)
            return
        }

        if event.phase == .began || event.momentumPhase == .began {
            scrollDeltaAccumulator = 0
        }
        let deltaY = event.scrollingDeltaY
        if deltaY == 0 {
            if event.phase == .ended || event.phase == .cancelled || event.momentumPhase == .ended {
                scrollDeltaAccumulator = 0
            }
            return
        }
        if (scrollDeltaAccumulator > 0 && deltaY < 0) || (scrollDeltaAccumulator < 0 && deltaY > 0) {
            scrollDeltaAccumulator = 0
        }
        scrollDeltaAccumulator += deltaY

        let lineHeight = max(12.0, cachedLineHeight)
        let threshold: CGFloat = event.hasPreciseScrollingDeltas ? lineHeight : 1.0
        let rawSteps = Int(abs(scrollDeltaAccumulator) / threshold)
        guard rawSteps > 0 else { return }

        let steps = min(5, rawSteps)
        let isUp = scrollDeltaAccumulator > 0
        scrollDeltaAccumulator -= (isUp ? 1.0 : -1.0) * CGFloat(rawSteps) * threshold

        if wantsMouseWheelReport {
            let button = isUp ? 64 : 65
            if let report = mouseReport(event, button: button) {
                var combined = Data()
                combined.reserveCapacity(report.count * steps)
                for _ in 0..<steps { combined.append(report) }
                onInput?(combined)
                return
            }
        }

        if isAltScreen, let buffer {
            let isApp = buffer.isApplicationCursorKeys
            let seq = isUp ? (isApp ? "\u{1B}OA" : "\u{1B}[A") : (isApp ? "\u{1B}OB" : "\u{1B}[B")
            var fullSeq = ""
            fullSeq.reserveCapacity(seq.count * steps)
            for _ in 0..<steps { fullSeq.append(seq) }
            if let data = fullSeq.data(using: .utf8) {
                onInput?(data)
            }
        }
    }
    
    func shouldOpenContextMenuOnRightClick(with event: NSEvent) -> Bool {
        event.modifierFlags.contains(.shift) || !AppSettings.shared.isRightClickPasteEnabled
    }

    override public func rightMouseDown(with event: NSEvent) {
        self.window?.makeFirstResponder(self)
        onFocus?()
        if sendMouseReport(event, button: 2) { return }
        
        // If Shift is pressed or right-click paste is disabled in settings, allow standard context menu popup
        if shouldOpenContextMenuOnRightClick(with: event) {
            super.rightMouseDown(with: event)
            return
        }
        
        // PuTTY / Xshell / SecureCRT style: Right-Click directly pastes from clipboard
        _ = pasteFromClipboard()
        // Clear text selection after pasting so terminal view stays clean
        if let len = self.textStorage?.length {
            self.setSelectedRange(NSRange(location: len, length: 0))
        }
    }
    
    // Provide active text input context for macOS Chinese / Japanese IME
    override public var inputContext: NSTextInputContext? {
        if customInputContext == nil {
            customInputContext = NSTextInputContext(client: self)
        }
        return customInputContext
    }
    
    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if window?.firstResponder === self {
            let key = event.charactersIgnoringModifiers?.lowercased()
            if modifiers == [.command] {
                if key == "v" {
                    _ = pasteFromClipboard()
                    return true
                }
                if key == "f" {
                    (enclosingScrollView as? NativeTerminalScrollView)?.showFindBar()
                    return true
                }
                if key == "g" {
                    _ = findNext()
                    (enclosingScrollView as? NativeTerminalScrollView)?.searchBarOverlay.updateMatchLabel()
                    return true
                }
                if ringBuffer?.isInAlternateScreen != true {
                    if event.keyCode == 126 {
                        _ = jumpToPreviousCommandPrompt()
                        return true
                    }
                    if event.keyCode == 125 {
                        _ = jumpToNextCommandPrompt()
                        return true
                    }
                }
            } else if modifiers == [.command, .shift], key == "g" {
                _ = findPrevious()
                (enclosingScrollView as? NativeTerminalScrollView)?.searchBarOverlay.updateMatchLabel()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override public func keyDown(with event: NSEvent) {
        let shortcutModifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let isPromptNavShortcut = (shortcutModifiers == [.command]) && (event.keyCode == 126 || event.keyCode == 125)
        if !isPromptNavShortcut {
            lastPromptNavigationLine = nil
        }
        
        // Preserve the system full-screen shortcut while terminal input has focus.
        if shortcutModifiers == [.command, .control],
           event.charactersIgnoringModifiers?.lowercased() == "f" {
            window?.toggleFullScreen(nil)
            return
        }

        // 0. Handle Cmd shortcuts: Cmd+K (Clear), Cmd+F (Find), Cmd+G (Next Match), Cmd+Shift+G (Prev Match)
        if event.modifierFlags.contains(.command) {
            if isPromptNavShortcut, ringBuffer?.isInAlternateScreen != true {
                if event.keyCode == 126 {
                    _ = jumpToPreviousCommandPrompt()
                    return
                }
                if event.keyCode == 125 {
                    _ = jumpToNextCommandPrompt()
                    return
                }
            }
            if let chars = event.charactersIgnoringModifiers?.lowercased() {
                if shortcutModifiers == [.command] || shortcutModifiers == [.command, .shift] {
                    if chars == "+" || chars == "=" {
                        AppSettings.shared.increaseTerminalFontSize()
                        return
                    }
                    if chars == "-" {
                        AppSettings.shared.decreaseTerminalFontSize()
                        return
                    }
                    if shortcutModifiers == [.command] && chars == "0" {
                        AppSettings.shared.resetTerminalFontSize()
                        return
                    }
                }
                if shortcutModifiers == [.command] && chars == "c" {
                    copySelectionToPasteboardIfAny()
                    return
                }
                if shortcutModifiers == [.command] && chars == "a" {
                    selectAll(nil)
                    return
                }
                if shortcutModifiers == [.command] && chars == "v" {
                    _ = pasteFromClipboard()
                    return
                }
                if shortcutModifiers == [.command] && chars == "k" {
                    clearScreen()
                    return
                } else if shortcutModifiers == [.command] && chars == "f" {
                    (self.enclosingScrollView as? NativeTerminalScrollView)?.showFindBar()
                    return
                } else if chars == "g" && (shortcutModifiers == [.command] || shortcutModifiers == [.command, .shift]) {
                    let sv = self.enclosingScrollView as? NativeTerminalScrollView
                    if shortcutModifiers.contains(.shift) {
                        _ = findPrevious()
                    } else {
                        _ = findNext()
                    }
                    sv?.searchBarOverlay.updateMatchLabel()
                    return
                }
            }
            // Unhandled application shortcuts must never become Vim editing commands.
            super.keyDown(with: event)
            return
        }

        if ringBuffer?.isInAlternateScreen != true {
            self.isPinnedToBottom = true
        }

        // 0.5 Kitty Keyboard Protocol & xterm modifyOtherKeys encoding (when active on current screen)
        if let buffer = ringBuffer,
           !buffer.kittyKeyboardFlags.isEmpty || buffer.modifyOtherKeysMode != .disabled {
            let kittyFlags = buffer.kittyKeyboardFlags
            let mokMode = buffer.modifyOtherKeysMode
            let hasMarked = hasMarkedText()

            if event.keyCode == 53 { // ESC
                if hasMarked {
                    inputContext?.discardMarkedText()
                    unmarkText()
                }
                if let sv = self.enclosingScrollView as? NativeTerminalScrollView, !sv.searchBarOverlay.isHidden {
                    sv.hideFindBar()
                    return
                }
                if buffer.isInAlternateScreen || !hasMarked {
                    let input = KittyKeyInput(
                        key: .escape,
                        modifiers: Self.kittyModifiers(from: event.modifierFlags),
                        eventType: event.isARepeat ? .repeat : .press
                    )
                    if let encoded = buffer.encodeKittyKey(input, optionAsMeta: Self.isOptionAsMetaEnabled()),
                       let data = encoded.data(using: .utf8) {
                        onInput?(data)
                        return
                    }
                } else {
                    return
                }
            }

            if !hasMarked {
                let isFunctional = KittyKey.fromMacKeyCode(event.keyCode) != nil
                let hasCtrl = event.modifierFlags.contains(.control)
                let hasOpt = event.modifierFlags.contains(.option)
                let hasShiftSpaceInMok2 = (mokMode == .allModified && event.modifierFlags.contains(.shift) && event.keyCode == 49)
                let shouldHandleViaKitty = isFunctional
                    || hasCtrl
                    || (!kittyFlags.isEmpty && (hasOpt || kittyFlags.contains(.reportAllKeys)))
                    || (mokMode != .disabled && hasOpt && Self.isOptionAsMetaEnabled())
                    || hasShiftSpaceInMok2

                if shouldHandleViaKitty,
                   let input = makeKittyKeyInput(for: event, eventType: event.isARepeat ? .repeat : .press),
                   let encoded = buffer.encodeKittyKey(input, optionAsMeta: Self.isOptionAsMetaEnabled()),
                   let data = encoded.data(using: .utf8) {
                    onInput?(data)
                    return
                }
            }
        }
        
        // 1. Handle Ctrl key combinations: Ctrl+C, Ctrl+D, Ctrl+Z, Ctrl+L, Ctrl+[, Ctrl+/, etc. (HIGHEST PRIORITY)
        if event.modifierFlags.contains(.control),
           let chars = event.charactersIgnoringModifiers,
           let firstChar = chars.unicodeScalars.first {
            let val = firstChar.value
            let ctrlByte: UInt8?
            if val >= 65 && val <= 90 { // A-Z
                ctrlByte = UInt8(val - 64)
            } else if val >= 97 && val <= 122 { // a-z
                ctrlByte = UInt8(val - 96)
            } else if val == 0x20 || val == 0x40 { // Ctrl+Space or Ctrl+@
                ctrlByte = 0x00
            } else if val >= 0x5B && val <= 0x5F { // [, \, ], ^, _
                ctrlByte = UInt8(val - 64)
            } else if val == 0x2F { // Ctrl+/ -> US (0x1F)
                ctrlByte = 0x1F
            } else {
                ctrlByte = nil
            }
            if let ctrlByte {
                if event.modifierFlags.contains(.option), Self.isOptionAsMetaEnabled() {
                    onInput?(Data([0x1B, ctrlByte]))
                } else {
                    onInput?(Data([ctrlByte]))
                }
                return
            }
        }
        
        // 2. Handle Escape key with priority: if composing IME text, discard and cancel without sending to shell
        if event.keyCode == 53 { // ESC
            let hadMarked = hasMarkedText()
            if hadMarked {
                inputContext?.discardMarkedText()
                unmarkText()
            }
            if let sv = self.enclosingScrollView as? NativeTerminalScrollView, !sv.searchBarOverlay.isHidden {
                sv.hideFindBar()
                return
            }
            // In alternate screen buffer (Vim, less, nano), ALWAYS pass ESC to remote shell
            // even if marked text was just discarded so user reliably exits insert/command mode.
            if ringBuffer?.isInAlternateScreen == true || !hadMarked {
                onInput?("\u{1B}".data(using: .utf8)!)
            }
            return
        }
        
        // Navigation belongs to the input method while composing. Otherwise encode
        // every modifier together, including Vim's application cursor-key mode.
        if !hasMarkedText(), let sequence = specialKeySequence(for: event) {
            onInput?(Data(sequence.utf8))
            return
        }

        // Preserve Option-as-Meta only when explicitly enabled and not composing IME text,
        // so dead keys (Option+e) and AltGr layouts (@ [ ] { } | ~) work cleanly out of the box.
        if Self.isOptionAsMetaEnabled(),
           !hasMarkedText(),
           event.modifierFlags.contains(.option),
           !event.modifierFlags.contains(.control),
           let chars = event.characters(byApplyingModifiers: event.modifierFlags.intersection([.shift])) ?? event.charactersIgnoringModifiers,
           let first = chars.first, first.isASCII {
            onInput?(Data("\u{1B}\(first)".utf8))
            return
        }

        // 3. If macOS IME (e.g. Chinese Pinyin) is active and handles the event
        if let inputContext = self.inputContext, inputContext.handleEvent(event) {
            return
        }
        
        // 4. Standard character typing: letters, numbers, symbols, space
        if let chars = event.characters, !chars.isEmpty {
            if let data = chars.data(using: .utf8) {
                onInput?(data)
                return
            }
        }
        
        // 5. Fallback to interpretKeyEvents
        self.interpretKeyEvents([event])
    }

    override public func keyUp(with event: NSEvent) {
        if let buffer = ringBuffer,
           buffer.kittyKeyboardFlags.contains(.reportEvents),
           !hasMarkedText(),
           !event.modifierFlags.contains(.command),
           let input = makeKittyKeyInput(for: event, eventType: .release),
           let encoded = buffer.encodeKittyKey(input, optionAsMeta: Self.isOptionAsMetaEnabled()),
           let data = encoded.data(using: .utf8) {
            onInput?(data)
            return
        }
        super.keyUp(with: event)
    }

    private static func kittyModifiers(from flags: NSEvent.ModifierFlags) -> KittyKeyModifiers {
        var mods = KittyKeyModifiers()
        if flags.contains(.shift) { mods.insert(.shift) }
        if flags.contains(.option) { mods.insert(.alt) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.capsLock) { mods.insert(.capsLock) }
        return mods
    }

    private func makeKittyKeyInput(
        for event: NSEvent,
        eventType: KittyKeyEventType
    ) -> KittyKeyInput? {
        let mods = Self.kittyModifiers(from: event.modifierFlags)
        if let specialKey = KittyKey.fromMacKeyCode(event.keyCode) {
            return KittyKeyInput(
                key: specialKey,
                modifiers: mods,
                eventType: eventType,
                associatedText: nil
            )
        }

        let unshiftedChars = event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers
        let baseScalarValue: UInt32?
        if let scalar = unshiftedChars?.unicodeScalars.first {
            baseScalarValue = scalar.value
        } else if event.keyCode == 49 {
            baseScalarValue = 0x20
        } else {
            baseScalarValue = nil
        }

        guard let scalarValue = baseScalarValue else {
            return nil
        }

        var shiftedKey: UInt32?
        if event.modifierFlags.contains(.shift),
           let shiftedScalar = (event.characters(byApplyingModifiers: [.shift]) ?? event.characters)?.unicodeScalars.first,
           shiftedScalar.value >= 0x20,
           shiftedScalar.value != 0x7F {
            shiftedKey = shiftedScalar.value
        }

        let baseLayoutScalar = (scalarValue >= 0x41 && scalarValue <= 0x5A) ? (scalarValue + 32) : scalarValue

        let assocText: String?
        if eventType != .release,
           !event.modifierFlags.contains(.control),
           !event.modifierFlags.contains(.option),
           let chars = event.characters,
           !chars.isEmpty,
           chars.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) {
            assocText = chars
        } else {
            assocText = nil
        }

        return KittyKeyInput(
            key: .unicode(scalarValue),
            modifiers: mods,
            eventType: eventType,
            shiftedKey: shiftedKey,
            baseLayoutKey: baseLayoutScalar,
            associatedText: assocText
        )
    }
    
    private func specialKeySequence(for event: NSEvent) -> String? {
        let flags = event.modifierFlags.intersection([.shift, .option, .control])
        let modifier = 1 + (flags.contains(.shift) ? 1 : 0)
            + (flags.contains(.option) ? 2 : 0) + (flags.contains(.control) ? 4 : 0)
        let alternateScreen = ringBuffer?.isInAlternateScreen == true
        // macOS shell word shortcuts remain available outside full-screen editors.
        if flags == [.option], !alternateScreen {
            switch event.keyCode {
            case 123: return "\u{1B}b"
            case 124: return "\u{1B}f"
            case 117: return "\u{1B}d"
            default: break
            }
        }
        func cursor(_ suffix: String) -> String {
            if modifier > 1 { return "\u{1B}[1;\(modifier)\(suffix)" }
            return (ringBuffer?.isApplicationCursorKeys == true ? "\u{1B}O" : "\u{1B}[") + suffix
        }
        func editing(_ number: Int) -> String {
            modifier > 1 ? "\u{1B}[\(number);\(modifier)~" : "\u{1B}[\(number)~"
        }
        func function(_ suffix: String) -> String {
            modifier > 1 ? "\u{1B}[1;\(modifier)\(suffix)" : "\u{1B}O\(suffix)"
        }
        switch event.keyCode {
        case 36, 76: return "\r"
        case 51: return flags.contains(.option) ? "\u{1B}\u{7F}" : "\u{7F}"
        case 48: return flags.contains(.shift) ? "\u{1B}[Z" : "\t"
        case 126: return cursor("A")
        case 125: return cursor("B")
        case 124: return cursor("C")
        case 123: return cursor("D")
        case 115: return cursor("H")
        case 119: return cursor("F")
        case 117: return editing(3)
        case 116: return editing(5)
        case 121: return editing(6)
        case 122: return function("P")
        case 120: return function("Q")
        case 99: return function("R")
        case 118: return function("S")
        case 96: return editing(15)
        case 97: return editing(17)
        case 98: return editing(18)
        case 100: return editing(19)
        case 101: return editing(20)
        case 109: return editing(21)
        case 103: return editing(23)
        case 111: return editing(24)
        default: return nil
        }
    }

    // Paste support (Cmd+V and Right-Click direct paste, with Bracketed Paste Mode & safety guardrails)
    @discardableResult
    public func pasteFromClipboard() -> Bool {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return false }
        let analysis = PasteSafetyHelper.analyze(text)
        var resolvedText = text
        if analysis.shouldConfirm(
            multilineGuardEnabled: multilinePasteGuardEnabled,
            prodGuardEnabled: prodPasteGuardEnabled,
            isProductionEnvironment: isProductionEnvironment
        ) {
            let action: PasteSafetyAction
            if let handler = pasteConfirmationHandler {
                action = handler(analysis)
            } else if let win = self.window, win.isVisible {
                action = presentPasteSafetyAlert(for: analysis)
            } else {
                action = .pasteAsIs
            }
            switch action {
            case .stripTrailingNewlines:
                resolvedText = PasteSafetyHelper.strippingTrailingNewlines(text)
            case .flattenToSingleLine:
                resolvedText = PasteSafetyHelper.flatteningToSingleLine(text)
            case .pasteAsIs:
                resolvedText = text
            case .cancel:
                return false
            }
            guard !resolvedText.isEmpty else { return false }
        }
        return sendPastePayload(resolvedText)
    }

    private func sendPastePayload(_ text: String) -> Bool {
        let isAltScreen = ringBuffer?.isInAlternateScreen == true
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let toSend: String
        if ringBuffer?.isBracketedPasteEnabled == true {
            var pasteContent = normalized.replacingOccurrences(of: "\n", with: "\r")
            let forbiddenSequences = ["\u{1B}[201~", "\u{1B}[200~", "\u{009B}201~", "\u{009B}200~"]
            var changed = true
            while changed {
                changed = false
                for seq in forbiddenSequences where pasteContent.contains(seq) {
                    pasteContent = pasteContent.replacingOccurrences(of: seq, with: "")
                    changed = true
                }
            }
            toSend = "\u{1B}[200~" + pasteContent + "\u{1B}[201~"
        } else {
            toSend = normalized.replacingOccurrences(of: "\n", with: "\r")
        }
        guard let data = toSend.data(using: .utf8) else { return false }
        self.isPinnedToBottom = !isAltScreen
        onInput?(data)
        return true
    }

    private func presentPasteSafetyAlert(for analysis: PasteSafetyAnalysis) -> PasteSafetyAction {
        let alert = NSAlert()
        let isDangerProd = isProductionEnvironment && analysis.hasDangerousCommand
        alert.alertStyle = (isDangerProd || isProductionEnvironment) ? .critical : .warning
        if isDangerProd {
            alert.messageText = "生产环境高危粘贴警告"
        } else if isProductionEnvironment {
            alert.messageText = "生产环境粘贴确认"
        } else {
            alert.messageText = "多行粘贴确认"
        }

        var details: [String] = []
        if analysis.isMultiline {
            details.append("检测到 \(analysis.lineCount) 行内容")
        } else if analysis.hasTrailingNewline {
            details.append("检测到末尾换行符（粘贴后可能立即回车执行）")
        }
        if analysis.hasDangerousCommand {
            let labels = analysis.matchedDangerPatterns.map(\.label).joined(separator: ", ")
            details.append("命中高危命令模式：\(labels)")
        }
        let previewLimit = 220
        let trimmedPreview = analysis.originalText.trimmingCharacters(in: .newlines)
        let preview = trimmedPreview.count > previewLimit
            ? String(trimmedPreview.prefix(previewLimit)) + "..."
            : trimmedPreview
        details.append("\n\(preview)")
        alert.informativeText = details.joined(separator: "\n")

        alert.addButton(withTitle: "去除末尾回车后粘贴")
        alert.addButton(withTitle: "合并单行粘贴")
        alert.addButton(withTitle: "原样粘贴")
        let cancelBtn = alert.addButton(withTitle: "取消")
        cancelBtn.keyEquivalent = "\u{1B}"

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .stripTrailingNewlines
        case .alertSecondButtonReturn:
            return .flattenToSingleLine
        case .alertThirdButtonReturn:
            return .pasteAsIs
        default:
            return .cancel
        }
    }
    
    override public func paste(_ sender: Any?) {
        pasteFromClipboard()
    }
    
    // MARK: - Copy on Select & Right-Click Context Menu

    /// Extracts selection text from `textStorage`, stripping soft-wrap pseudo-newlines while preserving hard newlines.
    public func extractLosslessSelectionText(in range: NSRange) -> String? {
        guard range.location != NSNotFound,
              range.length > 0,
              let storage = self.textStorage,
              NSMaxRange(range) <= storage.length else {
            return nil
        }
        if let buffer = ringBuffer,
           !buffer.isInAlternateScreen,
           renderedCommittedLineLengths.count > renderedLineHead {
            let slice = renderedCommittedLineLengths[renderedLineHead..<renderedCommittedLineLengths.count]
            let committedUTF16 = charOffsetForRenderedLine(relativeIndex: slice.count)
            if committedUTF16 <= storage.length {
                let oldestLine = Int(lastCommittedIndex) - slice.count
                let extracted = buffer.extractLosslessSelection(
                    fromRenderedText: storage.string as NSString,
                    selectedRange: range,
                    renderedCommittedLineLengths: slice,
                    oldestRenderedLifetimeIndex: oldestLine
                )
                return extracted.isEmpty ? nil : extracted
            }
        }
        let raw = (storage.string as NSString).substring(with: range)
        return raw.isEmpty ? nil : raw
    }
    
    @discardableResult
    public func copySelectionToPasteboardIfAny() -> Bool {
        guard let selectedText = extractLosslessSelectionText(in: self.selectedRange()),
              !selectedText.isEmpty else {
            return false
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(selectedText, forType: .string)
        return true
    }
    
    @objc override public func copy(_ sender: Any?) {
        copySelectionToPasteboardIfAny()
    }
    
    override public func menu(for event: NSEvent) -> NSMenu? {
        // If there is an active selection and copy-on-select is enabled, ensure it is copied
        if isCopyOnSelectEnabled {
            copySelectionToPasteboardIfAny()
        }
        
        let menu = NSMenu(title: "Terminal")
        let hasSelection = self.selectedRange().length > 0
        let pt = convert(event.locationInWindow, from: nil)
        
        // Check if clicked on a detected file location, URL, or selected URL
        if let fileLocation = fileLocationAtPoint(pt) {
            let fileName = (fileLocation.path as NSString).lastPathComponent
            let suffix = fileLocation.line.map { ":\($0)" } ?? ""
            let fileItem = NSMenuItem(title: "打开文件位置 (\(fileName)\(suffix))", action: #selector(openFileLocationAction(_:)), keyEquivalent: "")
            fileItem.target = self
            fileItem.representedObject = fileLocation
            menu.addItem(fileItem)
            menu.addItem(NSMenuItem.separator())
        } else if let clickedURL = urlAtPoint(pt) {
            let shortURL = clickedURL.absoluteString.count > 30 ? String(clickedURL.absoluteString.prefix(28)) + "..." : clickedURL.absoluteString
            let urlItem = NSMenuItem(title: "在浏览器中打开链接 (\(shortURL))", action: #selector(openURLAction(_:)), keyEquivalent: "")
            urlItem.target = self
            urlItem.representedObject = clickedURL
            menu.addItem(urlItem)
            menu.addItem(NSMenuItem.separator())
        } else if let selectedURL = getSelectedURL() {
            let shortURL = selectedURL.absoluteString.count > 30 ? String(selectedURL.absoluteString.prefix(28)) + "..." : selectedURL.absoluteString
            let urlItem = NSMenuItem(title: "在浏览器中打开链接 (\(shortURL))", action: #selector(openURLAction(_:)), keyEquivalent: "")
            urlItem.target = self
            urlItem.representedObject = selectedURL
            menu.addItem(urlItem)
            menu.addItem(NSMenuItem.separator())
        }

        // OSC 133 Command Block actions
        if ringBuffer?.isInAlternateScreen != true {
            var addedCommandSection = false
            if let record = commandRecordAtPoint(pt) {
                let copyOutItem = NSMenuItem(title: "复制该命令输出", action: #selector(copyCommandRecordOutputAction(_:)), keyEquivalent: "")
                copyOutItem.target = self
                copyOutItem.representedObject = record
                copyOutItem.isEnabled = ringBuffer?.extractOSC133CommandOutput(for: record) != nil
                menu.addItem(copyOutItem)

                let rerunItem = NSMenuItem(title: "重新执行命令", action: #selector(rerunCommandRecordAction(_:)), keyEquivalent: "")
                rerunItem.target = self
                rerunItem.representedObject = record
                rerunItem.isEnabled = !(record.commandText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                menu.addItem(rerunItem)
                addedCommandSection = true
            }
            if ringBuffer?.shellIntegration.failedRecords().isEmpty == false {
                let jumpFailedItem = NSMenuItem(title: "跳至上一条失败命令", action: #selector(jumpToPreviousFailedCommandAction(_:)), keyEquivalent: "")
                jumpFailedItem.target = self
                menu.addItem(jumpFailedItem)
                addedCommandSection = true
            }
            if ringBuffer?.shellIntegration.allRecords().isEmpty == false {
                let timelineItem = NSMenuItem(title: "命令块时间线...", action: #selector(toggleCommandTimelineAction(_:)), keyEquivalent: "")
                timelineItem.target = self
                menu.addItem(timelineItem)
                addedCommandSection = true
            }
            if addedCommandSection {
                menu.addItem(NSMenuItem.separator())
            }
        }
        
        // 1. 复制 (Copy)
        let copyItem = NSMenuItem(title: "复制 (Copy)", action: #selector(copyMenuAction(_:)), keyEquivalent: "c")
        copyItem.target = self
        copyItem.isEnabled = hasSelection
        menu.addItem(copyItem)
        
        // 2. 粘贴 (Paste)
        let hasPasteboard = NSPasteboard.general.string(forType: .string) != nil
        let pasteItem = NSMenuItem(title: "粘贴 (Paste)", action: #selector(pasteMenuAction(_:)), keyEquivalent: "v")
        pasteItem.target = self
        pasteItem.isEnabled = hasPasteboard
        menu.addItem(pasteItem)
        
        menu.addItem(NSMenuItem.separator())
        
        // 3. 查找 (Find)
        let findItem = NSMenuItem(title: "查找 (Find)...", action: #selector(findMenuAction(_:)), keyEquivalent: "f")
        findItem.target = self
        menu.addItem(findItem)
        
        // 4. 全选 (Select All)
        let selectAllItem = NSMenuItem(title: "全选 (Select All)", action: #selector(selectAllMenuAction(_:)), keyEquivalent: "a")
        selectAllItem.target = self
        menu.addItem(selectAllItem)
        
        // 5. 清屏 (Clear Screen)
        let clearItem = NSMenuItem(title: "清屏 (Clear Screen)", action: #selector(clearScreenMenuAction(_:)), keyEquivalent: "k")
        clearItem.target = self
        menu.addItem(clearItem)

        if onExportTranscript != nil {
            let exportItem = NSMenuItem(title: "导出终端内容…", action: #selector(exportTranscriptMenuAction(_:)), keyEquivalent: "")
            exportItem.target = self
            menu.addItem(exportItem)
        }

        if onCloseCurrentSession != nil || onCloseAllSessions != nil {
            menu.addItem(NSMenuItem.separator())
            if onCloseCurrentSession != nil {
                let closeCurrentItem = NSMenuItem(
                    title: L10n.menuCloseCurrentSession,
                    action: #selector(closeCurrentSessionMenuAction(_:)),
                    keyEquivalent: ""
                )
                closeCurrentItem.target = self
                menu.addItem(closeCurrentItem)
            }
            if onCloseAllSessions != nil {
                let closeAllItem = NSMenuItem(
                    title: L10n.menuCloseAllSessions,
                    action: #selector(closeAllSessionsMenuAction(_:)),
                    keyEquivalent: ""
                )
                closeAllItem.target = self
                menu.addItem(closeAllItem)
            }
        }
        
        return menu
    }
    
    @objc private func openURLAction(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openFileLocationAction(_ sender: NSMenuItem) {
        if let location = sender.representedObject as? DetectedFileLocation {
            openDetectedFileLocation(location)
        }
    }

    @objc private func copyCommandRecordOutputAction(_ sender: NSMenuItem) {
        if let record = sender.representedObject as? CommandExecutionRecord {
            _ = copyCommandOutput(for: record)
        }
    }

    @objc private func rerunCommandRecordAction(_ sender: NSMenuItem) {
        if let record = sender.representedObject as? CommandExecutionRecord {
            _ = rerunCommand(record)
        }
    }

    @objc private func jumpToPreviousFailedCommandAction(_ sender: Any?) {
        _ = jumpToPreviousFailedCommand()
    }

    @objc private func toggleCommandTimelineAction(_ sender: Any?) {
        (enclosingScrollView as? NativeTerminalScrollView)?.toggleCommandTimeline()
    }
    
    @objc private func findMenuAction(_ sender: Any?) {
        (self.enclosingScrollView as? NativeTerminalScrollView)?.showFindBar()
    }

    @objc private func exportTranscriptMenuAction(_ sender: Any?) {
        onExportTranscript?()
    }
    
    @objc private func copyMenuAction(_ sender: Any?) {
        copySelectionToPasteboardIfAny()
    }

    @objc private func closeCurrentSessionMenuAction(_ sender: Any?) {
        onCloseCurrentSession?()
    }

    @objc private func closeAllSessionsMenuAction(_ sender: Any?) {
        onCloseAllSessions?()
    }
    
    @objc private func pasteMenuAction(_ sender: Any?) {
        self.paste(sender)
    }
    
    @objc override public func selectAll(_ sender: Any?) {
        selectAllMenuAction(sender)
    }
    
    @objc private func selectAllMenuAction(_ sender: Any?) {
        if let storage = self.textStorage, storage.length > 0 {
            self.setSelectedRange(NSRange(location: 0, length: storage.length))
            if isCopyOnSelectEnabled {
                copySelectionToPasteboardIfAny()
            }
        }
    }
    
    public func clearScreen() {
        clearFind()
        (enclosingScrollView as? NativeTerminalScrollView)?.searchBarOverlay.updateMatchLabel()
        ringBuffer?.clear()
        self.textStorage?.setAttributedString(NSAttributedString())
        self.resetRenderedCommittedLines(keepingCapacity: true)
        self.renderedActiveLine = ""
        self.activeLineStartLocation = 0
        self.lastCommittedIndex = 0
        self.lastPromptNavigationLine = nil
        self.promptHighlightClearTask?.cancel()
        self.promptHighlightClearTask = nil
        self.highlightedPromptLine = nil
        self.needsDisplay = true
        self.scrollToBottom()
        onInput?(Data([0x0C])) // Send Ctrl+L (FF) to remote shell to redraw prompt at top
    }
    
    @objc private func clearScreenMenuAction(_ sender: Any?) {
        clearScreen()
    }
    
    // MARK: - NSTextInputClient / Text Input Overrides
    
    /// Called when user commits a Chinese candidate word or types standard text
    override public func insertText(_ string: Any, replacementRange: NSRange) {
        if ringBuffer?.isInAlternateScreen != true {
            self.isPinnedToBottom = true
        }
        var text: String
        if let s = string as? String {
            text = s
        } else if let attr = string as? NSAttributedString {
            text = attr.string
        } else {
            return
        }
        
        currentMarkedText = ""
        currentMarkedRange = NSRange(location: NSNotFound, length: 0)
        needsDisplay = true
        
        if !text.isEmpty {
            if Self.shouldConvertCJKPunctuation() {
                // Normalize full-width symbols commonly entered by Chinese/CJK input methods that break terminal commands and Vim
                text = text.replacingOccurrences(of: "：", with: ":")
                           .replacingOccurrences(of: "；", with: ";")
            }
            text = text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
            if let data = text.data(using: .utf8) {
                onInput?(data)
            }
        }
        resetCursorBlink()
    }
    
    override public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let text: String
        if let s = string as? String {
            text = s
        } else if let attr = string as? NSAttributedString {
            text = attr.string
        } else {
            text = ""
        }
        self.currentMarkedText = text
        let length = text.utf16.count
        let location = min(length, selectedRange.location == NSNotFound ? length : selectedRange.location)
        self.currentMarkedRange = NSRange(location: location, length: min(selectedRange.length, length - location))
        self.needsDisplay = true
        resetCursorBlink()
    }
    
    override public func unmarkText() {
        self.currentMarkedText = ""
        self.currentMarkedRange = NSRange(location: NSNotFound, length: 0)
        self.needsDisplay = true
        resetCursorBlink()
    }
    
    override public func hasMarkedText() -> Bool {
        return !currentMarkedText.isEmpty
    }
    
    override public func markedRange() -> NSRange {
        if currentMarkedText.isEmpty {
            return NSRange(location: NSNotFound, length: 0)
        }
        let total = textStorage?.length ?? 0
        return NSRange(location: total, length: currentMarkedText.utf16.count)
    }
    
    override public func selectedRange() -> NSRange {
        guard hasMarkedText() else { return super.selectedRange() }
        return NSRange(location: markedRange().location + currentMarkedRange.location,
                       length: currentMarkedRange.length)
    }

    override public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard hasMarkedText() else {
            return super.attributedSubstring(forProposedRange: range, actualRange: actualRange)
        }
        guard range.location != NSNotFound else { return nil }
        let storageLen = textStorage?.length ?? 0
        let markedNS = currentMarkedText as NSString
        let markedLen = markedNS.length
        let totalLen = storageLen + markedLen
        guard range.location <= totalLen else { return nil }
        let clampedLen = min(range.length, totalLen - range.location)
        let available = NSRange(location: range.location, length: clampedLen)
        actualRange?.pointee = available
        guard clampedLen > 0 else { return NSAttributedString() }

        let result = NSMutableAttributedString()
        if available.location < storageLen, let storage = textStorage {
            let partLen = min(available.length, storageLen - available.location)
            result.append(storage.attributedSubstring(from: NSRange(location: available.location, length: partLen)))
        }
        let endLoc = available.location + available.length
        if endLoc > storageLen {
            let markedStart = max(0, available.location - storageLen)
            let markedSliceLen = min(markedLen - markedStart, endLoc - max(available.location, storageLen))
            if markedSliceLen > 0 {
                result.append(NSAttributedString(string: markedNS.substring(with: NSRange(location: markedStart, length: markedSliceLen))))
            }
        }
        return result
    }

    override public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = hasMarkedText() ? markedRange() : NSRange(location: textStorage?.length ?? 0, length: 0)
        let rect = compositionRect()
        let windowRect = convert(rect, to: nil)
        return window?.convertToScreen(windowRect) ?? .zero
    }

    // Command selectors from interpretKeyEvents & NSTextInputClient
    override public func doCommand(by selector: Selector) {
        resetCursorBlink()
        switch selector {
        case #selector(insertNewline(_:)):
            onInput?("\r".data(using: .utf8)!)
        case #selector(deleteBackward(_:)):
            onInput?("\u{7F}".data(using: .utf8)!)
        case #selector(deleteForward(_:)):
            onInput?("\u{1B}[3~".data(using: .utf8)!)
        case #selector(insertTab(_:)):
            onInput?("\t".data(using: .utf8)!)
        case #selector(cancelOperation(_:)):
            if hasMarkedText() {
                inputContext?.discardMarkedText()
                unmarkText()
                return
            }
            onInput?("\u{1B}".data(using: .utf8)!)
        case #selector(moveUp(_:)):
            onInput?((ringBuffer?.isApplicationCursorKeys == true ? "\u{1B}OA" : "\u{1B}[A").data(using: .utf8)!)
        case #selector(moveDown(_:)):
            onInput?((ringBuffer?.isApplicationCursorKeys == true ? "\u{1B}OB" : "\u{1B}[B").data(using: .utf8)!)
        case #selector(moveLeft(_:)):
            onInput?((ringBuffer?.isApplicationCursorKeys == true ? "\u{1B}OD" : "\u{1B}[D").data(using: .utf8)!)
        case #selector(moveRight(_:)):
            onInput?((ringBuffer?.isApplicationCursorKeys == true ? "\u{1B}OC" : "\u{1B}[C").data(using: .utf8)!)
        default:
            super.doCommand(by: selector)
        }
    }
    
    override public func insertNewline(_ sender: Any?) {
        resetCursorBlink()
        onInput?("\r".data(using: .utf8)!)
    }
    
    override public func deleteBackward(_ sender: Any?) {
        resetCursorBlink()
        onInput?("\u{7F}".data(using: .utf8)!)
    }
    
    override public func insertTab(_ sender: Any?) {
        resetCursorBlink()
        onInput?("\t".data(using: .utf8)!)
    }
    
    override public func cancelOperation(_ sender: Any?) {
        resetCursorBlink()
        if hasMarkedText() {
            inputContext?.discardMarkedText()
            unmarkText()
            return
        }
        onInput?("\u{1B}".data(using: .utf8)!)
    }
    
    // MARK: - Incremental 120Hz Rendering (No Full Redraws)
    
    public func formatANSI(_ text: String) -> NSAttributedString {
        let spans = parser.parseANSI(text)
        if spans.isEmpty { return NSAttributedString() }
        var combined: NSMutableAttributedString? = nil
        
        // NSTextView.font can become a fallback font after Chinese/emoji output.
        // All terminal cells must retain the configured monospaced grid.
        let baseFont = cachedBaseFont
        let boldFont = self.cachedBoldFont
        let italicFont = self.cachedItalicFont
        let boldItalicFont = self.cachedBoldItalicFont
        let paragraphStyle = self.cachedParagraphStyle
        let theme = Self.resolvedThemePreset(for: window?.effectiveAppearance ?? effectiveAppearance)
        ensureThemeColorCache(for: theme)
        let defaultColor = cachedThemeDefaultFG
        let defaultBackground = cachedThemeDefaultBG
        let ligatureValue = ligaturesEnabled ? 1 : 0
        let columnWidth = max(6, cachedCharWidth)
        
        for span in spans {
            var textColor = defaultColor
            if let index = span.ansiColorIndex {
                textColor = resolvedANSIColor(index: index, theme: theme) ?? defaultColor
            } else if let hex = span.foregroundColorHex, let cached = Self.cachedNSColor(hex: hex) {
                textColor = cached
            }
            let renderFont: NSFont
            switch (span.isBold, span.isItalic) {
            case (false, false): renderFont = baseFont
            case (true, false): renderFont = boldFont
            case (false, true): renderFont = italicFont
            case (true, true): renderFont = boldItalicFont
            }
            var background: NSColor? = nil
            if let index = span.backgroundANSIColorIndex {
                background = resolvedANSIColor(index: index, theme: theme)
            } else if let bgHex = span.backgroundColorHex {
                background = Self.cachedNSColor(hex: bgHex)
            }
            if span.isInverse {
                let originalForeground = textColor
                textColor = background ?? defaultBackground
                background = originalForeground
            }
            if span.isDim {
                textColor = textColor.withAlphaComponent(textColor.alphaComponent * 0.55)
            }
            var attrs: [NSAttributedString.Key: Any] = [
                .font: renderFont,
                .foregroundColor: textColor,
                .paragraphStyle: paragraphStyle,
                .ligature: ligatureValue,
                .kern: 0
            ]
            if let background { attrs[.backgroundColor] = background }
            if span.isUnderlined { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if span.isStrikethrough { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if span.isDim { attrs[NSAttributedString.Key("ApexThemeDim")] = true }
            if let linkStr = span.linkURI, let linkURL = URL(string: linkStr) {
                attrs[.link] = linkURL
                if !span.isUnderlined {
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
            }
            attrs[NSAttributedString.Key("ApexThemeColor")] = span.isInverse
                ? (span.backgroundANSIColorIndex ?? (span.backgroundColorHex == nil ? -3 : -2))
                : (span.ansiColorIndex ?? (span.foregroundColorHex == nil ? -1 : -2))
            if background != nil {
                attrs[NSAttributedString.Key("ApexThemeBackground")] = span.isInverse
                    ? (span.ansiColorIndex ?? (span.foregroundColorHex == nil ? -1 : -2))
                    : (span.backgroundANSIColorIndex ?? -2)
            }
            let run = NSMutableAttributedString(string: span.text, attributes: attrs)
            if !span.text.utf8.allSatisfy({ $0 < 128 }) {
                var offset = 0
                for character in span.text {
                    let grapheme = String(character)
                    let length = grapheme.utf16.count
                    if character != "\n" && character != "\r" && !grapheme.utf8.allSatisfy({ $0 < 128 }) {
                        let key = "\(renderFont.fontName):\(renderFont.pointSize):\(grapheme)"
                        let advance: CGFloat
                        if let cached = glyphAdvanceCache[key] { advance = cached }
                        else {
                            let line = CTLineCreateWithAttributedString(NSAttributedString(string: grapheme, attributes: [.font: renderFont, .ligature: 0, .kern: 0]))
                            advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                            if glyphAdvanceCache.count >= 4096 {
                                glyphAdvanceCache.removeAll(keepingCapacity: true)
                            }
                            glyphAdvanceCache[key] = advance
                        }
                        let target = CGFloat(TerminalCharacterWidth.columns(character)) * columnWidth
                        run.addAttribute(.kern, value: target - advance, range: NSRange(location: offset, length: length))
                    }
                    offset += length
                }
            }
            if spans.count == 1 {
                combined = run
            } else {
                let target = combined ?? {
                    let buffer = NSMutableAttributedString()
                    combined = buffer
                    return buffer
                }()
                target.append(run)
            }
        }
        let attrString = combined ?? NSMutableAttributedString()
        if keywordHighlighter.hasActiveTriggers {
            for match in keywordHighlighter.findMatches(in: attrString.string) {
                guard let color = Self.cachedNSColor(hex: match.colorHex) else { continue }
                attrString.addAttribute(.foregroundColor, value: color, range: match.range)
                // Keep explicit trigger colors when the theme recolors ANSI runs.
                attrString.addAttribute(NSAttributedString.Key("ApexThemeColor"), value: -2, range: match.range)
            }
        }
        return attrString
    }
    
    public func appendRawOutput(_ text: String) {
        let attr = formatANSI(text)
        self.textStorage?.append(attr)
        if self.isPinnedToBottom {
            self.scrollToBottom(forceLayout: false)
        }
    }
    
    public func handleBellIfNeeded() {
        guard ringBuffer?.consumeBellFlag() == true else { return }
        bellTriggerCount += 1
        switch AppSettings.shared.bellMode {
        case .audible:
            NSSound.beep()
        case .visual:
            triggerVisualBellFlash()
        case .none:
            break
        }
    }

    private func triggerVisualBellFlash() {
        guard let hostLayer = self.layer else {
            self.needsDisplay = true
            return
        }
        let flashLayer = visualBellLayer ?? {
            let layer = CALayer()
            layer.zPosition = 999
            visualBellLayer = layer
            return layer
        }()
        flashLayer.frame = bounds
        let fg = NSColor(hex: Self.resolvedThemePreset(for: window?.effectiveAppearance ?? effectiveAppearance).palette.foreground) ?? .white
        flashLayer.backgroundColor = fg.withAlphaComponent(0.16).cgColor
        if flashLayer.superlayer == nil {
            hostLayer.addSublayer(flashLayer)
        }
        flashLayer.removeAllAnimations()
        flashLayer.opacity = 1.0
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.18)
        CATransaction.setCompletionBlock { [weak flashLayer] in
            flashLayer?.removeFromSuperlayer()
        }
        flashLayer.opacity = 0.0
        CATransaction.commit()
    }

    /// Incremental refresh: updates active line in-place and appends newly committed lines
    public func refresh() {
        autoreleasepool {
            guard let buffer = ringBuffer else { return }
            handleBellIfNeeded()

            let exitedAlternateScreen = isRenderingAlternateScreen || (renderedScreenRows != nil)
            let renderSnap = buffer.consumeRenderSnapshot(
                since: lastCommittedIndex,
                renderedCommittedCount: max(0, renderedCommittedLineLengths.count - renderedLineHead),
                exitedAlternateScreen: exitedAlternateScreen,
                snapshotLastCommitted: normalModeSnapshot?.lastCommittedIndex,
                snapshotClearEpoch: normalModeSnapshot?.normalClearEpoch
            )

            if renderSnap.isSynchronizedOutputActive {
                if syncWatchdogTask == nil {
                    syncWatchdogTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(125))
                        guard !Task.isCancelled, let self else { return }
                        self.syncWatchdogTask = nil
                        self.scheduleRefresh()
                    }
                }
                return
            }
            syncWatchdogTask?.cancel()
            syncWatchdogTask = nil

            if let screenLines = renderSnap.screenLines {
                if !isRenderingAlternateScreen {
                    isRenderingAlternateScreen = true
                    if normalModeSnapshot == nil, let storage = textStorage {
                        let captured = NSAttributedString(attributedString: storage)
                        normalModeSnapshot = NormalModeSnapshot(
                            attributedString: captured,
                            lastCommittedIndex: lastCommittedIndex,
                            committedLineLengths: renderedCommittedLineLengths,
                            committedLinePrefixSums: renderedCommittedLinePrefixSums,
                            lineHead: renderedLineHead,
                            activeLine: renderedActiveLine ?? "",
                            activeLineStartLocation: activeLineStartLocation,
                            wasPinnedToBottom: isPinnedToBottom,
                            scrollOrigin: enclosingScrollView?.contentView.bounds.origin ?? .zero,
                            normalClearEpoch: renderSnap.normalClearEpoch
                        )
                    }
                    if !currentMatches.isEmpty {
                        clearFind()
                        (enclosingScrollView as? NativeTerminalScrollView)?.searchBarOverlay.updateMatchLabel()
                    }
                }
                let paragraph = cachedParagraphStyle
                let reusableRows = renderedScreenRows?.count == screenLines.count
                    && renderedScreenLines?.count == screenLines.count
                let rows = screenLines.enumerated().map { index, line -> NSAttributedString in
                    if reusableRows, renderedScreenLines?[index] == line,
                       let previous = renderedScreenRows?[index] {
                        return previous
                    }
                    let row = NSMutableAttributedString(attributedString: formatANSI(line))
                    if index < screenLines.count - 1 { row.append(formatANSI("\n")) }
                    row.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: row.length))
                    return row
                }
                if let storage = textStorage {
                    storage.beginEditing()
                    if let previous = renderedScreenRows, previous.count == rows.count,
                       previous.reduce(0, { $0 + $1.length }) == storage.length {
                        var offset = storage.length
                        for index in rows.indices.reversed() {
                            offset -= previous[index].length
                            if !previous[index].isEqual(to: rows[index]) {
                                storage.replaceCharacters(in: NSRange(location: offset, length: previous[index].length), with: rows[index])
                            }
                        }
                    } else {
                        let rendered = NSMutableAttributedString()
                        for row in rows { rendered.append(row) }
                        storage.setAttributedString(rendered)
                    }
                    storage.endEditing()
                    renderedScreenRows = rows
                    renderedScreenLines = screenLines
                }
                activeLineStartLocation = self.textStorage?.length ?? 0
                lastCommittedIndex = renderSnap.totalCommittedCount
                isPinnedToBottom = false
                self.frame.origin = .zero
                if let clipView = self.enclosingScrollView?.contentView {
                    if clipView.bounds.origin != .zero {
                        clipView.bounds.origin = .zero
                        clipView.scroll(to: .zero)
                        self.enclosingScrollView?.reflectScrolledClipView(clipView)
                    }
                }
                self.needsDisplay = true
                resetCursorBlink()
                return
            }

            isRenderingAlternateScreen = false
            renderedScreenRows = nil
            renderedScreenLines = nil
            let currentTotal = renderSnap.totalCommittedCount
            let bufferCleared = renderSnap.bufferCleared
            let rewindWatermark = renderSnap.rewindWatermark
            let active = renderSnap.activeLine

            if exitedAlternateScreen {
                if renderSnap.willRestoreSnapshot, let snap = normalModeSnapshot {
                    normalModeSnapshot = nil
                    normalSnapshotCacheHits += 1
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    textStorage?.beginEditing()
                    textStorage?.setAttributedString(snap.attributedString)
                    textStorage?.endEditing()
                    CATransaction.commit()
                    lastCommittedIndex = snap.lastCommittedIndex
                    renderedCommittedLineLengths = snap.committedLineLengths
                    renderedCommittedLinePrefixSums = snap.committedLinePrefixSums
                    renderedLineHead = snap.lineHead
                    renderedActiveLine = snap.activeLine
                    activeLineStartLocation = snap.activeLineStartLocation
                    isPinnedToBottom = snap.wasPinnedToBottom
                    if !currentMatches.isEmpty {
                        clearFind()
                        (enclosingScrollView as? NativeTerminalScrollView)?.searchBarOverlay.updateMatchLabel()
                    }
                    if !renderSnap.canIncrementalRewind && currentTotal == lastCommittedIndex && active == renderedActiveLine {
                        if snap.wasPinnedToBottom {
                            scrollToBottom(forceLayout: true)
                        } else if let clipView = enclosingScrollView?.contentView {
                            clipView.scroll(to: snap.scrollOrigin)
                            enclosingScrollView?.reflectScrolledClipView(clipView)
                        }
                        self.needsDisplay = true
                        self.resetCursorBlink()
                        return
                    }
                    // Otherwise fall through to incrementally append only post-exit delta lines
                } else {
                    normalSnapshotCacheMisses += 1
                    normalModeSnapshot = nil
                }
            }

            let effectiveBufferCleared = renderSnap.willRestoreSnapshot ? false : bufferCleared
            let rewindTarget = min(currentTotal, rewindWatermark ?? currentTotal)
            let rewoundLines = (!effectiveBufferCleared && rewindTarget < lastCommittedIndex) ? Int(lastCommittedIndex - rewindTarget) : 0
            let canIncrementalRewind = renderSnap.canIncrementalRewind && rewoundLines > 0
            let isCleared = renderSnap.isCleared
            if (exitedAlternateScreen || isCleared) && !currentMatches.isEmpty {
                clearFind()
                (enclosingScrollView as? NativeTerminalScrollView)?.searchBarOverlay.updateMatchLabel()
            }
            if !isCleared, !canIncrementalRewind, currentTotal == lastCommittedIndex, active == renderedActiveLine {
                // Cursor/control-only packets do not invalidate the entire scrollback layout.
                self.needsDisplay = true
                self.resetCursorBlink()
                return
            }
            var invalidatedFindMatches = canIncrementalRewind
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // Active-line replacement, appended history and eviction form one edit.
            // Avoid repeated TextKit layout and document resizing for each packet.
            textStorage?.beginEditing()

            // 1. Buffer cleared or initial render
            if isCleared {
                lastCommittedIndex = 0
                self.textStorage?.setAttributedString(NSAttributedString())
                resetRenderedCommittedLines(keepingCapacity: true)
                activeLineStartLocation = 0
            }

            // 2. Remove previously drawn active line (if any)
            if let storage = self.textStorage, storage.length > activeLineStartLocation {
                let activeRange = NSRange(location: activeLineStartLocation, length: storage.length - activeLineStartLocation)
                storage.deleteCharacters(in: activeRange)
            }

            // 2.5 Rewind committed lines incrementally when normal-mode CSI A/F/ESC M moves cursor up into scrollback
            if canIncrementalRewind, let storage = self.textStorage {
                var poppedUTF16 = 0
                for _ in 0..<rewoundLines {
                    poppedUTF16 += popLastRenderedCommittedLineLength()
                }
                if poppedUTF16 > 0 {
                    let deleteCount = min(poppedUTF16, storage.length)
                    storage.deleteCharacters(in: NSRange(location: storage.length - deleteCount, length: deleteCount))
                }
                lastCommittedIndex = rewindTarget
                activeLineStartLocation = storage.length
            }

            // 3. Append newly committed lines atomically captured in the snapshot
            let hasNewCommittedLines = (currentTotal > lastCommittedIndex)
            if hasNewCommittedLines {
                lastCommittedIndex = currentTotal
                let newLines = renderSnap.deltaLines
                if !newLines.isEmpty {
                    let joined = newLines.joined(separator: "\n") + "\n"
                    let attr = formatANSI(joined)
                    self.textStorage?.append(attr)
                    var lineUTF16Len = 0
                    for codeUnit in attr.string.utf16 {
                        lineUTF16Len += 1
                        if codeUnit == 0x0A {
                            appendRenderedCommittedLineLength(lineUTF16Len)
                            lineUTF16Len = 0
                        }
                    }
                }

                // Enforce configured scrollback line and character limits cleanly while keeping
                // top deletions O(1) amortized via `renderedLineHead` and non-contiguous layout.
                if let storage = textStorage {
                    let lineLimit = renderSnap.maxLines
                    let currentRenderedLines = renderedCommittedLineLengths.count - renderedLineHead
                    let needsLineEviction = currentRenderedLines > lineLimit
                    let needsCharEviction = storage.length > 2_500_000
                    if needsLineEviction || needsCharEviction {
                        let targetLineCount = needsLineEviction ? lineLimit : Int.max
                        let targetCharCount = needsCharEviction ? 1_500_000 : Int.max
                        var removedCharacters = 0
                        while renderedLineHead < renderedCommittedLineLengths.count &&
                              ((renderedCommittedLineLengths.count - renderedLineHead) > targetLineCount ||
                               (storage.length - removedCharacters) > targetCharCount) {
                            removedCharacters += renderedCommittedLineLengths[renderedLineHead]
                            renderedLineHead += 1
                        }
                        if removedCharacters > 0 {
                            storage.deleteCharacters(in: NSRange(location: 0, length: min(removedCharacters, storage.length)))
                            invalidatedFindMatches = true
                        }
                        compactRenderedCommittedLinesIfNeeded()
                    }
                }
                activeLineStartLocation = self.textStorage?.length ?? 0
            }

            // 4. Render current active line at the bottom
            if !active.isEmpty {
                let attr = formatANSI(active)
                self.textStorage?.append(attr)
            }

            renderedActiveLine = active
            textStorage?.endEditing()
            CATransaction.commit()

            if isCleared {
                clearFind()
                (enclosingScrollView as? NativeTerminalScrollView)?.searchBarOverlay.updateMatchLabel()
            } else if invalidatedFindMatches && !currentMatches.isEmpty {
                let preservedQuery = lastFindQuery
                clearHighlightAttributes()
                currentMatches.removeAll()
                currentMatchIndex = -1
                (enclosingScrollView as? NativeTerminalScrollView)?.searchBarOverlay.updateMatchLabel()
                if !preservedQuery.isEmpty {
                    lastFindQuery = preservedQuery
                    scheduleFindResync()
                }
            } else if !lastFindQuery.isEmpty {
                let storageLen = textStorage?.length ?? 0
                if currentMatches.contains(where: { NSMaxRange($0) > storageLen }) {
                    clearHighlightAttributes()
                    currentMatches.removeAll()
                    currentMatchIndex = -1
                }
                scheduleFindResync()
            }

            if self.isPinnedToBottom && (hasNewCommittedLines || isCleared || !self.isScrolledToBottom()) {
                // NSTextView may not have resized its document frame for the appended lines yet.
                self.scrollToBottom(forceLayout: true)
            }
            self.resetCursorBlink()
        }
    }
}

/// Interactive OSC 133 command block timeline popover view.
public struct TerminalCommandTimelineView: View {
    public let records: [CommandExecutionRecord]
    public let onJumpToRecord: (CommandExecutionRecord) -> Void
    public let onCopyOutput: (CommandExecutionRecord) -> Void
    public let onRerun: (CommandExecutionRecord) -> Void
    public let onJumpPreviousFailed: () -> Void

    public init(
        records: [CommandExecutionRecord],
        onJumpToRecord: @escaping (CommandExecutionRecord) -> Void,
        onCopyOutput: @escaping (CommandExecutionRecord) -> Void,
        onRerun: @escaping (CommandExecutionRecord) -> Void,
        onJumpPreviousFailed: @escaping () -> Void
    ) {
        self.records = records
        self.onJumpToRecord = onJumpToRecord
        self.onCopyOutput = onCopyOutput
        self.onRerun = onRerun
        self.onJumpPreviousFailed = onJumpPreviousFailed
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("命令块时间线", systemImage: "list.bullet.rectangle")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if records.contains(where: \.isFailed) {
                    Button("跳至上一条失败命令", action: onJumpPreviousFailed)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)

            Divider()

            if records.isEmpty {
                Text("暂无 OSC 133 命令执行记录")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(records) { record in
                            HStack(spacing: 8) {
                                Text(exitBadgeText(for: record))
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(exitBadgeColor(for: record).opacity(0.18))
                                    .foregroundStyle(exitBadgeColor(for: record))
                                    .clipShape(Capsule())

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(record.commandText ?? "(无命令文本)")
                                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                        .lineLimit(1)
                                    Text(record.formattedDuration)
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    onJumpToRecord(record)
                                }

                                Button("复制该命令输出") {
                                    onCopyOutput(record)
                                }
                                .buttonStyle(.borderless)
                                .font(.system(size: 10.5))

                                Button("重新执行命令") {
                                    onRerun(record)
                                }
                                .buttonStyle(.borderless)
                                .font(.system(size: 10.5))
                                .disabled((record.commandText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.primary.opacity(0.04))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                }
            }
        }
        .frame(width: 440, height: 280)
    }

    private func exitBadgeText(for record: CommandExecutionRecord) -> String {
        guard let code = record.exitCode else { return "RUN" }
        return "\(code)"
    }

    private func exitBadgeColor(for record: CommandExecutionRecord) -> Color {
        guard let code = record.exitCode else { return .orange }
        return code == 0 ? .green : .red
    }
}

extension NSColor {
    convenience init?(hex: String) {
        @inline(__always)
        func hexValue(_ byte: UInt8) -> UInt32? {
            if byte >= 0x30 && byte <= 0x39 { return UInt32(byte - 0x30) }
            if byte >= 0x41 && byte <= 0x46 { return UInt32(byte - 0x37) }
            if byte >= 0x61 && byte <= 0x66 { return UInt32(byte - 0x57) }
            return nil
        }

        let parsed: UInt32? = hex.utf8.withContiguousStorageIfAvailable { buf in
            var start = 0
            var end = buf.count
            while start < end && (buf[start] == 0x20 || buf[start] == 0x09 || buf[start] == 0x0A || buf[start] == 0x0D) {
                start += 1
            }
            while end > start && (buf[end - 1] == 0x20 || buf[end - 1] == 0x09 || buf[end - 1] == 0x0A || buf[end - 1] == 0x0D) {
                end -= 1
            }
            if start < end && buf[start] == 0x23 {
                start += 1
            }
            guard end - start == 6 else { return nil }
            var rgb: UInt32 = 0
            for idx in start..<end {
                guard let nibble = hexValue(buf[idx]) else { return nil }
                rgb = (rgb << 4) | nibble
            }
            return rgb
        } ?? {
            var clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.hasPrefix("#") { clean.removeFirst() }
            guard clean.count == 6, let rgb = UInt32(clean, radix: 16) else { return nil }
            return rgb
        }()

        guard let rgb = parsed else { return nil }
        let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
        let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
        let b = CGFloat(rgb & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: 1.0)
    }
}
