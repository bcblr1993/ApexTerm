import SwiftUI
import AppKit
import ObjectiveC
import UniformTypeIdentifiers
import ApexCore
import ApexSSH
import os

public final class SFTPBatchTracker: @unchecked Sendable {
    public enum Outcome: Sendable {
        case succeeded
        case failed
        case cancelled
    }

    public struct Snapshot: Sendable {
        public let completed: Int
        public let succeeded: Int
        public let failed: Int
        public let cancelled: Int
        public let isDone: Bool
    }

    private let lock = NSLock()
    private var completed = 0
    private var succeeded = 0
    private var failed = 0
    private var cancelled = 0
    private var didFireCompletion = false
    private var completionHandlers: [@Sendable () -> Void] = []
    public let total: Int
    public init(total: Int) { self.total = total }
    public func addCompletionHandler(_ handler: @escaping @Sendable () -> Void) {
        var shouldRunImmediately = false
        lock.lock()
        if didFireCompletion || total <= 0 {
            shouldRunImmediately = true
        } else {
            completionHandlers.append(handler)
        }
        lock.unlock()
        if shouldRunImmediately {
            handler()
        }
    }
    public func record(_ outcome: Outcome) -> Snapshot {
        var handlersToRun: [@Sendable () -> Void] = []
        let snapshot: Snapshot = {
            lock.lock()
            defer { lock.unlock() }
            completed += 1
            switch outcome {
            case .succeeded: succeeded += 1
            case .failed: failed += 1
            case .cancelled: cancelled += 1
            }
            let done = completed >= total
            if done && !didFireCompletion {
                didFireCompletion = true
                handlersToRun = completionHandlers
                completionHandlers.removeAll()
            }
            return Snapshot(
                completed: completed,
                succeeded: succeeded,
                failed: failed,
                cancelled: cancelled,
                isDone: done
            )
        }()
        for handler in handlersToRun {
            handler()
        }
        return snapshot
    }
    public func advance() -> (completed: Int, isDone: Bool) {
        let snapshot = record(.succeeded)
        return (snapshot.completed, snapshot.isDone)
    }
}

// MARK: - Native AppKit OutlineView Drag & Drop Bridge
public final class SFTPFilePromiseProvider: NSFilePromiseProvider {
    public let sftpItem: SFTPItem
    public let transferTaskId: UUID
    private var strongDelegate: SFTPFilePromiseDelegate?

    public init(fileType: String, sftpItem: SFTPItem, delegate: SFTPFilePromiseDelegate) {
        self.sftpItem = sftpItem
        self.transferTaskId = delegate.transferTaskId
        self.strongDelegate = delegate
        super.init()
        self.fileType = fileType
        self.delegate = delegate
        self.userInfo = sftpItem.path
    }

    deinit {
        if let delegate = strongDelegate, !delegate.hasStarted && !delegate.hasFinished {
            delegate.cancelExport()
        }
    }

    /// Cancels the promised drag download and synchronizes cancellation into `TransferManager`.
    public func cancelExport() {
        strongDelegate?.cancelExport()
    }
}

public final class SFTPFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    public let item: SFTPItem
    public let transferTaskId: UUID
    public let session: (any SSHSessionProtocol)?
    public let onStatusChange: (@Sendable @MainActor (String) -> Void)?
    public let onPromiseStarted: (@Sendable @MainActor () -> Void)?
    public let onPromiseFinished: (@Sendable @MainActor () -> Void)?

    private let stateLock = NSLock()
    private var isCancelled = false
    private var isStarted = false
    private var isFinished = false
    private var activeTask: Task<Void, Never>?
    nonisolated(unsafe) private var operationObserver: NSKeyValueObservation?
    private let promiseQueue: OperationQueue

    public var hasStarted: Bool { stateLock.withLock { isStarted } }
    public var hasFinished: Bool { stateLock.withLock { isFinished } }
    public var isExportCancelled: Bool { stateLock.withLock { isCancelled } }

    private static let sharedDispatchQueue = DispatchQueue(
        label: "com.apexterm.sftp.filepromise",
        qos: .userInitiated,
        attributes: .concurrent
    )

    public init(
        item: SFTPItem,
        session: (any SSHSessionProtocol)?,
        transferTaskId: UUID = UUID(),
        onStatusChange: (@Sendable @MainActor (String) -> Void)? = nil,
        onPromiseStarted: (@Sendable @MainActor () -> Void)? = nil,
        onPromiseFinished: (@Sendable @MainActor () -> Void)? = nil
    ) {
        self.item = item
        self.transferTaskId = transferTaskId
        self.session = session
        self.onStatusChange = onStatusChange
        self.onPromiseStarted = onPromiseStarted
        self.onPromiseFinished = onPromiseFinished
        let queue = OperationQueue()
        queue.name = "com.apexterm.sftp.filepromise.\(transferTaskId.uuidString.prefix(8))"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 4
        queue.underlyingQueue = Self.sharedDispatchQueue
        self.promiseQueue = queue
        super.init()
    }

    deinit {
        stateLock.withLock {
            operationObserver?.invalidate()
            operationObserver = nil
        }
    }

    /// Cancels any active or pending promised export and updates `TransferManager` / `TransferDrawer`.
    public func cancelExport() {
        let (taskToCancel, observer, shouldNotifyTransferManager, shouldEmitStatus) = stateLock.withLock {
            () -> (Task<Void, Never>?, NSKeyValueObservation?, Bool, Bool) in
            let wasAlreadyCancelled = isCancelled
            isCancelled = true
            let task = activeTask
            activeTask = nil
            let obs = operationObserver
            operationObserver = nil
            let notifyTM = isStarted && !isFinished
            let emitStatus = !wasAlreadyCancelled && !isStarted && !isFinished
            return (task, obs, notifyTM, emitStatus)
        }
        observer?.invalidate()
        promiseQueue.cancelAllOperations()
        taskToCancel?.cancel()

        if shouldNotifyTransferManager {
            let id = transferTaskId
            Task { @MainActor in
                TransferManager.shared.cancelTask(id: id)
            }
        } else if shouldEmitStatus {
            let itemName = item.name
            let onStatus = onStatusChange
            Task { @MainActor in
                onStatus?("拖拽下载已取消: \(itemName)")
            }
        }
    }

    private func markExportFinished() {
        let obs = stateLock.withLock { () -> NSKeyValueObservation? in
            isFinished = true
            activeTask = nil
            let o = operationObserver
            operationObserver = nil
            return o
        }
        obs?.invalidate()
    }

    private struct CompletionBox: @unchecked Sendable {
        let handler: ((any Error)?) -> Void
        func invoke(_ error: (any Error)?) {
            handler(error)
        }
    }

    private struct WeakDelegateBox: @unchecked Sendable {
        weak var value: SFTPFilePromiseDelegate?
    }

    public func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        item.name
    }

    public func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        promiseQueue
    }

    public func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping ((any Error)?) -> Void
    ) {
        let item = self.item
        let session = self.session
        let taskId = self.transferTaskId
        let onStatusChange = self.onStatusChange
        let onPromiseStarted = self.onPromiseStarted
        let onPromiseFinished = self.onPromiseFinished
        let completionBox = CompletionBox(handler: completionHandler)

        let currentOp = promiseQueue.operations.first(where: { $0.isExecuting }) ?? promiseQueue.operations.last
        let alreadyCancelled = stateLock.withLock { () -> Bool in
            if isCancelled || (currentOp?.isCancelled == true) {
                isCancelled = true
                isFinished = true
                return true
            }
            isStarted = true
            if let currentOp {
                let weakBox = WeakDelegateBox(value: self)
                operationObserver = currentOp.observe(\.isCancelled, options: [.new]) { op, _ in
                    if op.isCancelled {
                        weakBox.value?.cancelExport()
                    }
                }
            }
            return false
        }

        if alreadyCancelled {
            Task { @MainActor in
                onStatusChange?("拖拽下载已取消: \(item.name)")
                onPromiseFinished?()
            }
            completionBox.invoke(CancellationError())
            return
        }

        if let onPromiseStarted {
            Task { @MainActor in onPromiseStarted() }
        }
        let weakBox = WeakDelegateBox(value: self)
        let task = Task.detached(priority: .userInitiated) {
            defer {
                weakBox.value?.markExportFinished()
                if let onPromiseFinished {
                    Task { @MainActor in onPromiseFinished() }
                }
            }
            do {
                try Task.checkCancellation()
                _ = try await SFTPDragExportHelper.exportItemToDestination(
                    item: item,
                    session: session,
                    destinationURL: url,
                    taskId: taskId,
                    onStatusChange: onStatusChange
                )
                completionBox.invoke(nil)
            } catch {
                completionBox.invoke(error)
            }
        }
        let cancelNow = stateLock.withLock { () -> Bool in
            if isCancelled {
                return true
            }
            activeTask = task
            return false
        }
        if cancelNow {
            task.cancel()
        }
    }
}

@MainActor
public final class SFTPOutlineDataSourceProxy: NSObject, NSOutlineViewDataSource {
    nonisolated(unsafe) public weak var originalDataSource: (any NSOutlineViewDataSource)?
    public var items: [SFTPItem] = []
    public var session: (any SSHSessionProtocol)?
    public var acceptsDrops: Bool = true
    public var onDropURLs: (([URL]) -> Void)?
    public var onStatusChange: (@Sendable @MainActor (String) -> Void)?
    private var retainedPromiseProviders: [UUID: SFTPFilePromiseProvider] = [:]
    private var startedPromiseIDs: Set<UUID> = []
    private var pendingSessionProviderIDs: [UUID] = []
    private var activeSessionProviderIDs: [ObjectIdentifier: [UUID]] = [:]

    nonisolated override public func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) { return true }
        return originalDataSource?.responds(to: aSelector) ?? false
    }

    nonisolated override public func forwardingTarget(for aSelector: Selector!) -> Any? {
        originalDataSource
    }

    public func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        originalDataSource?.outlineView?(outlineView, numberOfChildrenOfItem: item) ?? (item == nil ? items.count : 0)
    }

    public func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        originalDataSource?.outlineView?(outlineView, isItemExpandable: item) ?? false
    }

    public func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let child = originalDataSource?.outlineView?(outlineView, child: index, ofItem: item) {
            return child
        }
        return index < items.count ? items[index] : NSNull()
    }

    public func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        let row = outlineView.row(forItem: item)
        guard row >= 0, row < items.count else {
            return originalDataSource?.outlineView?(outlineView, pasteboardWriterForItem: item)
        }
        let sftpItem = items[row]
        guard sftpItem.name != ".." else { return nil }
        let providerID = UUID()
        let provider = SFTPDragExportHelper.makeFilePromiseProvider(
            for: sftpItem,
            session: session,
            onStatusChange: onStatusChange,
            onPromiseStarted: { [weak self] in
                self?.startedPromiseIDs.insert(providerID)
            },
            onPromiseFinished: { [weak self] in
                self?.retainedPromiseProviders.removeValue(forKey: providerID)
                self?.startedPromiseIDs.remove(providerID)
            }
        )
        retainedPromiseProviders[providerID] = provider
        pendingSessionProviderIDs.append(providerID)
        return provider
    }

    public func outlineView(
        _ outlineView: NSOutlineView,
        draggingSession session: NSDraggingSession,
        willBeginAt screenPoint: NSPoint,
        forItems draggedItems: [Any]
    ) {
        if !pendingSessionProviderIDs.isEmpty {
            activeSessionProviderIDs[ObjectIdentifier(session), default: []].append(contentsOf: pendingSessionProviderIDs)
            pendingSessionProviderIDs.removeAll()
        }
        originalDataSource?.outlineView?(outlineView, draggingSession: session, willBeginAt: screenPoint, forItems: draggedItems)
    }

    public static func clearRowDropTargets(in outlineView: NSOutlineView) {
        outlineView.enumerateAvailableRowViews { rowView, _ in
            if rowView.isTargetForDropOperation {
                rowView.isTargetForDropOperation = false
            }
        }
    }

    public func outlineView(
        _ outlineView: NSOutlineView,
        draggingSession session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        originalDataSource?.outlineView?(outlineView, draggingSession: session, endedAt: screenPoint, operation: operation)
        Self.clearRowDropTargets(in: outlineView)
        var sessionIDs = activeSessionProviderIDs.removeValue(forKey: ObjectIdentifier(session)) ?? []
        if !pendingSessionProviderIDs.isEmpty {
            sessionIDs.append(contentsOf: pendingSessionProviderIDs)
            pendingSessionProviderIDs.removeAll()
        }
        guard !sessionIDs.isEmpty else { return }
        if operation == [] {
            for id in sessionIDs {
                startedPromiseIDs.remove(id)
                retainedPromiseProviders.removeValue(forKey: id)?.cancelExport()
            }
        } else {
            // Safety cleanup ONLY for this session's providers that never received writePromiseTo.
            // In-flight transfers (startedPromiseIDs) stay retained until their completionHandler finishes.
            let idsToClean = sessionIDs
            DispatchQueue.main.asyncAfter(deadline: .now() + 60.0) { [weak self] in
                guard let self else { return }
                for id in idsToClean where !self.startedPromiseIDs.contains(id) {
                    self.retainedPromiseProviders.removeValue(forKey: id)?.cancelExport()
                }
            }
        }
    }

    public func cancelUnstartedPendingProviders() {
        for id in pendingSessionProviderIDs {
            retainedPromiseProviders.removeValue(forKey: id)?.cancelExport()
        }
        pendingSessionProviderIDs.removeAll()
    }

    public func outlineView(
        _ outlineView: NSOutlineView,
        validateDrop info: any NSDraggingInfo,
        proposedItem item: Any?,
        proposedChildIndex index: Int
    ) -> NSDragOperation {
        guard acceptsDrops else { return [] }
        // Ignore outgoing drags originating from this SFTP outline view itself
        if let sourceOutline = info.draggingSource as? NSOutlineView, sourceOutline === outlineView {
            return []
        }
        if info.draggingPasteboard.types?.contains(NSPasteboard.PasteboardType("com.apple.NSFilePromiseItemMetaData")) == true {
            return []
        }
        guard info.draggingPasteboard.canReadObject(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) else {
            return []
        }
        // NSOutlineView requires setDropItem(_:dropChildIndex:) rather than NSTableView's
        // setDropRow(_:dropOperation:). Calling setDropRow(-1, ...) corrupts _dropRow while
        // leaving _dropItem pointing at the hovered row, leaving rowView.isTargetForDropOperation
        // permanently stuck in bright blue even after drop completion or directory refresh.
        outlineView.setDropItem(nil, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return .copy
    }

    public func outlineView(
        _ outlineView: NSOutlineView,
        acceptDrop info: any NSDraggingInfo,
        item: Any?,
        childIndex index: Int
    ) -> Bool {
        defer { Self.clearRowDropTargets(in: outlineView) }
        guard acceptsDrops else { return false }
        if let sourceOutline = info.draggingSource as? NSOutlineView, sourceOutline === outlineView {
            return false
        }
        guard let urls = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty else {
            return false
        }
        onDropURLs?(urls)
        return true
    }
}

@MainActor
private enum SFTPOutlineContextMenuBridge {
    private struct MainThreadBox<T>: @unchecked Sendable {
        let value: T
    }

    private static var installedClasses: Set<ObjectIdentifier> = []
    private static var activeMenuOverrideTable: ObjectIdentifier?
    private static var activeMenuOverrideDataSource: (any NSOutlineViewDataSource)?

    /// Intercepts `menu(for:)` and `menu` on SwiftUI's private `NSOutlineView` subclass so
    /// SwiftUI's `dataSource as? AppKitRowContextMenuProvider` cast sees `proxy.originalDataSource`
    /// without invoking `setDataSource:` (which would reload the table and wipe selection).
    static func installIfNeeded(for outlineView: NSOutlineView) {
        guard let cls: AnyClass = object_getClass(outlineView) else { return }
        let clsID = ObjectIdentifier(cls)
        guard !installedClasses.contains(clsID) else { return }
        installedClasses.insert(clsID)

        // 1. Swizzle `getter: NSOutlineView.dataSource` on the concrete subclass only.
        let dsSel = #selector(getter: NSOutlineView.dataSource)
        if let dsMethod = class_getInstanceMethod(cls, dsSel) {
            let origDSIMP = method_getImplementation(dsMethod)
            typealias DataSourceGetter = @convention(c) (AnyObject, Selector) -> AnyObject?
            let origDSFn = unsafeBitCast(origDSIMP, to: DataSourceGetter.self)
            let dsBlock: @convention(block) (AnyObject) -> AnyObject? = { obj in
                if Thread.isMainThread,
                   let overrideDS = MainActor.assumeIsolated({ () -> MainThreadBox<AnyObject?> in
                       guard let activeID = Self.activeMenuOverrideTable,
                             ObjectIdentifier(obj) == activeID,
                             let ds = Self.activeMenuOverrideDataSource else {
                           return MainThreadBox(value: nil)
                       }
                       return MainThreadBox(value: ds)
                   }).value {
                    return overrideDS
                }
                return origDSFn(obj, dsSel)
            }
            let newDSIMP = imp_implementationWithBlock(dsBlock)
            if !class_addMethod(cls, dsSel, newDSIMP, method_getTypeEncoding(dsMethod)) {
                method_setImplementation(dsMethod, newDSIMP)
            }
        }

        // 2. Swizzle `NSView.menu(for:)` for right-click / context-click resolution.
        let menuForSel = #selector(NSView.menu(for:))
        if let menuForMethod = class_getInstanceMethod(cls, menuForSel) {
            let origMenuForIMP = method_getImplementation(menuForMethod)
            typealias MenuForEventFn = @convention(c) (AnyObject, Selector, NSEvent) -> NSMenu?
            let origMenuForFn = unsafeBitCast(origMenuForIMP, to: MenuForEventFn.self)
            let menuForBlock: @convention(block) (AnyObject, NSEvent) -> NSMenu? = { obj, event in
                guard Thread.isMainThread else {
                    return origMenuForFn(obj, menuForSel, event)
                }
                return MainActor.assumeIsolated { () -> MainThreadBox<NSMenu?> in
                    guard let outline = obj as? NSOutlineView,
                          let proxy = outline.dataSource as? SFTPOutlineDataSourceProxy,
                          let origDS = proxy.originalDataSource else {
                        return MainThreadBox(value: origMenuForFn(obj, menuForSel, event))
                    }
                    let prevID = Self.activeMenuOverrideTable
                    let prevDS = Self.activeMenuOverrideDataSource
                    Self.activeMenuOverrideTable = ObjectIdentifier(obj)
                    Self.activeMenuOverrideDataSource = origDS
                    defer {
                        Self.activeMenuOverrideTable = prevID
                        Self.activeMenuOverrideDataSource = prevDS
                    }
                    return MainThreadBox(value: origMenuForFn(obj, menuForSel, event))
                }.value
            }
            let newMenuForIMP = imp_implementationWithBlock(menuForBlock)
            if !class_addMethod(cls, menuForSel, newMenuForIMP, method_getTypeEncoding(menuForMethod)) {
                method_setImplementation(menuForMethod, newMenuForIMP)
            }
        }

        // 3. Swizzle `getter: NSView.menu` for keyboard / VoiceOver context menus.
        let menuSel = #selector(getter: NSView.menu)
        if let menuMethod = class_getInstanceMethod(cls, menuSel) {
            let origMenuIMP = method_getImplementation(menuMethod)
            typealias MenuGetterFn = @convention(c) (AnyObject, Selector) -> NSMenu?
            let origMenuFn = unsafeBitCast(origMenuIMP, to: MenuGetterFn.self)
            let menuBlock: @convention(block) (AnyObject) -> NSMenu? = { obj in
                guard Thread.isMainThread else {
                    return origMenuFn(obj, menuSel)
                }
                return MainActor.assumeIsolated { () -> MainThreadBox<NSMenu?> in
                    guard let outline = obj as? NSOutlineView,
                          let proxy = outline.dataSource as? SFTPOutlineDataSourceProxy,
                          let origDS = proxy.originalDataSource else {
                        return MainThreadBox(value: origMenuFn(obj, menuSel))
                    }
                    let prevID = Self.activeMenuOverrideTable
                    let prevDS = Self.activeMenuOverrideDataSource
                    Self.activeMenuOverrideTable = ObjectIdentifier(obj)
                    Self.activeMenuOverrideDataSource = origDS
                    defer {
                        Self.activeMenuOverrideTable = prevID
                        Self.activeMenuOverrideDataSource = prevDS
                    }
                    return MainThreadBox(value: origMenuFn(obj, menuSel))
                }.value
            }
            let newMenuIMP = imp_implementationWithBlock(menuBlock)
            if !class_addMethod(cls, menuSel, newMenuIMP, method_getTypeEncoding(menuMethod)) {
                method_setImplementation(menuMethod, newMenuIMP)
            }
        }
    }
}

struct SFTPOutlineViewDragDropBridge: NSViewRepresentable {
    let items: [SFTPItem]
    let session: (any SSHSessionProtocol)?
    let acceptsDrops: Bool
    let onDropURLs: ([URL]) -> Void
    let onStatusChange: @Sendable @MainActor (String) -> Void
    let onOpenSelected: @MainActor () -> Void
    let onNavigateUp: @MainActor () -> Void
    let onDeleteSelected: @MainActor () -> Void
    let onRefresh: @MainActor () -> Void
    let onQuickInspect: @MainActor () -> Void

    final class BridgeNSView: NSView {
        let proxy = SFTPOutlineDataSourceProxy()
        weak var attachedOutlineView: NSOutlineView?
        var isDismantled: Bool = false
        var onOpenSelected: (@MainActor () -> Void)?
        var onNavigateUp: (@MainActor () -> Void)?
        var onDeleteSelected: (@MainActor () -> Void)?
        var onRefresh: (@MainActor () -> Void)?
        var onQuickInspect: (@MainActor () -> Void)?
        nonisolated(unsafe) private var keyMonitor: Any?

        deinit {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
            }
        }

        func installKeyMonitorIfNeeded() {
            guard keyMonitor == nil else { return }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.handleKeyDown(event) else { return event }
                return nil
            }
        }

        func removeKeyMonitor() {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
                self.keyMonitor = nil
            }
        }

        private func handleKeyDown(_ event: NSEvent) -> Bool {
            guard let ov = attachedOutlineView,
                  let window = ov.window,
                  window === NSApp.keyWindow,
                  window.firstResponder === ov,
                  window.attachedSheet == nil else {
                return false
            }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if modifiers.isEmpty {
                switch event.keyCode {
                case 36, 76: // Return / Enter
                    onOpenSelected?()
                    return true
                case 49: // Space
                    onQuickInspect?()
                    return true
                default:
                    return false
                }
            }
            if modifiers == .command {
                if event.keyCode == 126 { // ⌘↑
                    onNavigateUp?()
                    return true
                }
                if event.keyCode == 51 { // ⌘⌫
                    onDeleteSelected?()
                    return true
                }
                if event.charactersIgnoringModifiers?.lowercased() == "r" { // ⌘R
                    onRefresh?()
                    return true
                }
            }
            return false
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachIfNeeded()
            if window != nil {
                installKeyMonitorIfNeeded()
            } else {
                removeKeyMonitor()
            }
        }

        override func layout() {
            super.layout()
            attachIfNeeded()
        }

        func attachIfNeeded() {
            if let ov = attachedOutlineView, ov.window != nil {
                configure(outlineView: ov)
                return
            }
            var ancestor: NSView? = superview
            for _ in 0..<6 {
                guard let current = ancestor else { break }
                if let ov = Self.findSFTPOutlineView(in: current) {
                    attachedOutlineView = ov
                    configure(outlineView: ov)
                    return
                }
                ancestor = current.superview
            }
        }

        func clearRowDropTargetsIfAttached() {
            if let ov = attachedOutlineView {
                SFTPOutlineDataSourceProxy.clearRowDropTargets(in: ov)
            }
        }

        private func configure(outlineView: NSOutlineView) {
            SFTPOutlineContextMenuBridge.installIfNeeded(for: outlineView)
            if outlineView.dataSource !== proxy {
                let savedSelection = outlineView.selectedRowIndexes
                if let existingProxy = outlineView.dataSource as? SFTPOutlineDataSourceProxy {
                    proxy.originalDataSource = existingProxy.originalDataSource
                } else {
                    proxy.originalDataSource = outlineView.dataSource
                }
                outlineView.dataSource = proxy
                if !savedSelection.isEmpty && outlineView.selectedRowIndexes != savedSelection {
                    outlineView.selectRowIndexes(savedSelection, byExtendingSelection: false)
                }
            }
            outlineView.setDraggingSourceOperationMask(.copy, forLocal: false)
            outlineView.setDraggingSourceOperationMask(.copy, forLocal: true)
            if !outlineView.registeredDraggedTypes.contains(.fileURL) {
                outlineView.registerForDraggedTypes([.fileURL])
            }
        }

        private static func findSFTPOutlineView(in view: NSView) -> NSOutlineView? {
            if let ov = view as? NSOutlineView, ov.tableColumns.count == 4 {
                return ov
            }
            for subview in view.subviews {
                if let found = findSFTPOutlineView(in: subview) {
                    return found
                }
            }
            return nil
        }
    }

    func makeNSView(context: Context) -> BridgeNSView {
        let view = BridgeNSView(frame: .zero)
        view.proxy.items = items
        view.proxy.session = session
        view.proxy.acceptsDrops = acceptsDrops
        view.proxy.onDropURLs = onDropURLs
        view.proxy.onStatusChange = onStatusChange
        view.onOpenSelected = onOpenSelected
        view.onNavigateUp = onNavigateUp
        view.onDeleteSelected = onDeleteSelected
        view.onRefresh = onRefresh
        view.onQuickInspect = onQuickInspect
        view.installKeyMonitorIfNeeded()
        DispatchQueue.main.async {
            view.attachIfNeeded()
        }
        return view
    }

    func updateNSView(_ nsView: BridgeNSView, context: Context) {
        nsView.proxy.items = items
        nsView.proxy.session = session
        nsView.proxy.acceptsDrops = acceptsDrops
        nsView.proxy.onDropURLs = onDropURLs
        nsView.proxy.onStatusChange = onStatusChange
        nsView.onOpenSelected = onOpenSelected
        nsView.onNavigateUp = onNavigateUp
        nsView.onDeleteSelected = onDeleteSelected
        nsView.onRefresh = onRefresh
        nsView.onQuickInspect = onQuickInspect
        nsView.isDismantled = false
        nsView.attachIfNeeded()
        nsView.clearRowDropTargetsIfAttached()
        DispatchQueue.main.async { [weak nsView] in
            guard let nsView, !nsView.isDismantled else { return }
            nsView.attachIfNeeded()
            nsView.clearRowDropTargetsIfAttached()
        }
    }

    static func dismantleNSView(_ nsView: BridgeNSView, coordinator: ()) {
        nsView.isDismantled = true
        nsView.removeKeyMonitor()
        nsView.proxy.cancelUnstartedPendingProviders()
        if let ov = nsView.attachedOutlineView, ov.dataSource === nsView.proxy {
            ov.dataSource = nsView.proxy.originalDataSource
        }
        nsView.attachedOutlineView = nil
        nsView.proxy.session = nil
        nsView.proxy.items = []
        nsView.proxy.onDropURLs = nil
        nsView.proxy.onStatusChange = nil
        nsView.onOpenSelected = nil
        nsView.onNavigateUp = nil
        nsView.onDeleteSelected = nil
        nsView.onRefresh = nil
        nsView.onQuickInspect = nil
    }
}

// MARK: - SFTP Drag & Drop Export Helper
public enum SFTPDragExportHelper {
    /// Removes stale temporary drag-export directories older than `maxAgeSeconds` (default 1 hour).
    @discardableResult
    public static func cleanupStaleDragExportDirectories(
        in rootDir: URL? = nil,
        olderThan maxAgeSeconds: TimeInterval = 3600,
        now: Date = Date()
    ) -> Int {
        let baseDir = rootDir ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("ApexTermTransfers", isDirectory: true)
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: baseDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var removedCount = 0
        for url in children {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
            let timestamp = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
            if now.timeIntervalSince(timestamp) >= maxAgeSeconds {
                if (try? FileManager.default.removeItem(at: url)) != nil {
                    removedCount += 1
                }
            }
        }
        return removedCount
    }

    /// Creates a native AppKit `NSFilePromiseProvider` for dragging a remote file or directory
    /// from the SFTP browser to any local folder in Finder / Desktop.
    public static func makeFilePromiseProvider(
        for item: SFTPItem,
        session: (any SSHSessionProtocol)?,
        onStatusChange: (@Sendable @MainActor (String) -> Void)? = nil,
        onPromiseStarted: (@Sendable @MainActor () -> Void)? = nil,
        onPromiseFinished: (@Sendable @MainActor () -> Void)? = nil
    ) -> SFTPFilePromiseProvider {
        let fileType = item.isDirectory ? UTType.folder.identifier : UTType.data.identifier
        let delegate = SFTPFilePromiseDelegate(
            item: item,
            session: session,
            onStatusChange: onStatusChange,
            onPromiseStarted: onPromiseStarted,
            onPromiseFinished: onPromiseFinished
        )
        return SFTPFilePromiseProvider(
            fileType: fileType,
            sftpItem: item,
            delegate: delegate
        )
    }

    private final class ExportCancelBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<URL, Error>?
        private var isCancelled = false

        func setTask(_ task: Task<URL, Error>) {
            let cancelImmediately = lock.withLock { () -> Bool in
                self.task = task
                return isCancelled
            }
            if cancelImmediately {
                task.cancel()
            }
        }

        func cancel() {
            let taskToCancel = lock.withLock { () -> Task<URL, Error>? in
                isCancelled = true
                return task
            }
            taskToCancel?.cancel()
        }
    }

    /// Downloads `item` from `session` and places it at `destinationURL` (or inside a temporary
    /// staging directory when `destinationURL` is nil), updating `TransferManager` throughout.
    @discardableResult
    public static func exportItemToDestination(
        item: SFTPItem,
        session: (any SSHSessionProtocol)?,
        destinationURL: URL? = nil,
        taskId: UUID = UUID(),
        onStatusChange: (@Sendable @MainActor (String) -> Void)? = nil
    ) async throws -> URL {
        guard let session else {
            throw NSError(
                domain: "SFTPDragExport",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "No active SSH session"]
            )
        }
        let transfersRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ApexTermTransfers", isDirectory: true)
        _ = cleanupStaleDragExportDirectories(in: transfersRoot)
        let tempDir = transfersRoot
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let stagingURL = tempDir.appendingPathComponent(item.name)
        let recordedLocalURL = destinationURL ?? stagingURL
        let expectedBytes = item.isDirectory ? Int64(0) : Int64(clamping: item.size)
        let cancelBox = ExportCancelBox()

        await Self.dispatchMainActorNonBlocking {
            TransferManager.shared.beginExternalTransfer(
                id: taskId,
                fileName: item.name,
                remotePath: item.path,
                localURL: recordedLocalURL,
                direction: .download,
                totalBytes: expectedBytes,
                onCancel: {
                    cancelBox.cancel()
                }
            )
            onStatusChange?("正在下载并导出: \(item.name)...")
        }

        let workTask = Task<URL, Error> {
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let progressMonitor = Task.detached(priority: .utility) {
                while !Task.isCancelled {
                    let bytes = TransferManager.currentTransferredBytes(at: stagingURL)
                    if bytes > 0 {
                        Task { @MainActor in
                            TransferManager.shared.updateExternalProgress(
                                taskId: taskId,
                                fraction: expectedBytes > 0 ? min(Double(bytes) / Double(expectedBytes), 1) : 0,
                                transferredBytes: bytes
                            )
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
            defer { progressMonitor.cancel() }
            try await session.downloadFile(remotePath: item.path, localURL: stagingURL) { fraction in
                Task { @MainActor in
                    TransferManager.shared.updateExternalProgress(taskId: taskId, fraction: fraction)
                }
            }
            try Task.checkCancellation()
            guard FileManager.default.fileExists(atPath: stagingURL.path) else {
                throw NSError(
                    domain: "SFTPDragExport",
                    code: 500,
                    userInfo: [NSLocalizedDescriptionKey: "导出临时文件不存在: \(item.name)"]
                )
            }
            let finalURL: URL
            if let destinationURL {
                let parentDir = destinationURL.deletingLastPathComponent()
                if !FileManager.default.fileExists(atPath: parentDir.path) {
                    try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
                }
                if FileManager.default.fileExists(atPath: destinationURL.path) {
                    try FileManager.default.removeItem(at: destinationURL)
                }
                try FileManager.default.moveItem(at: stagingURL, to: destinationURL)
                try? FileManager.default.removeItem(at: tempDir)
                guard FileManager.default.fileExists(atPath: destinationURL.path) else {
                    throw NSError(
                        domain: "SFTPDragExport",
                        code: 501,
                        userInfo: [NSLocalizedDescriptionKey: "目标目录写入失败: \(destinationURL.path)"]
                    )
                }
                finalURL = destinationURL
            } else {
                finalURL = stagingURL
            }
            return finalURL
        }
        cancelBox.setTask(workTask)

        do {
            let finalURL = try await withTaskCancellationHandler {
                try await workTask.value
            } onCancel: {
                cancelBox.cancel()
            }
            await Self.dispatchMainActorNonBlocking {
                TransferManager.shared.completeExternalTransfer(taskId: taskId)
                onStatusChange?("拖拽导出完成: \(item.name)")
            }
            return finalURL
        } catch {
            try? FileManager.default.removeItem(at: stagingURL)
            try? FileManager.default.removeItem(at: tempDir)
            await Self.dispatchMainActorNonBlocking {
                if error is CancellationError {
                    TransferManager.shared.cancelExternalTransfer(taskId: taskId)
                    onStatusChange?("拖拽下载已取消: \(item.name)")
                } else {
                    TransferManager.shared.failExternalTransfer(taskId: taskId, error: error)
                    onStatusChange?("拖拽下载失败: \(error.localizedDescription)")
                }
            }
            throw error
        }
    }

    public static func makeItemProvider(
        for item: SFTPItem,
        session: (any SSHSessionProtocol)?,
        onStatusChange: (@Sendable @MainActor (String) -> Void)? = nil
    ) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = item.name

        let export = SFTPExportDownload {
            try await exportItemToDestination(
                item: item,
                session: session,
                destinationURL: nil,
                onStatusChange: onStatusChange
            )
        }
        let loadHandler: @Sendable (@escaping @Sendable (URL?, Bool, (any Error)?) -> Void) -> Progress? = { completion in
            let progress = Progress(totalUnitCount: max(Int64(clamping: item.size), 1))
            progress.cancellationHandler = {
                Task { await export.cancel() }
            }
            Task {
                do {
                    guard !progress.isCancelled else { throw CancellationError() }
                    let url = try await export.value()
                    guard !progress.isCancelled else { throw CancellationError() }
                    progress.completedUnitCount = progress.totalUnitCount
                    completion(url, false, nil)
                } catch { completion(nil, false, error) }
            }
            return progress
        }

        let ext = (item.name as NSString).pathExtension
        let specificType: UTType = item.isDirectory ? .folder : (UTType(filenameExtension: ext) ?? .data)
        if item.isDirectory {
            provider.registerFileRepresentation(
                forTypeIdentifier: UTType.folder.identifier,
                fileOptions: [],
                visibility: .all,
                loadHandler: loadHandler
            )
        } else {
            provider.registerFileRepresentation(
                forTypeIdentifier: UTType.data.identifier,
                fileOptions: [],
                visibility: .all,
                loadHandler: loadHandler
            )
            if specificType != .data && specificType != .fileURL && !specificType.conforms(to: .url) {
                provider.registerFileRepresentation(
                    forTypeIdentifier: specificType.identifier,
                    fileOptions: [],
                    visibility: .all,
                    loadHandler: loadHandler
                )
            }
        }

        return provider
    }

    /// Dispatches a `@MainActor` closure in FIFO order without deadlocking when AppKit/SwiftUI
    /// synchronously blocks the main thread inside `NSItemProvider.loadURLSynchronously(for:)`.
    /// When the main actor is free (e.g., async file promise loading or unit tests), this awaits
    /// completion deterministically; when the main thread is blocked on a semaphore waiting for
    /// the `NSItemProvider` load handler, the timeout expires so the export finishes and unblocks
    /// the main thread semaphore, after which the queued `@MainActor` task runs immediately.
    private static func dispatchMainActorNonBlocking(
        _ operation: @escaping @Sendable @MainActor () -> Void
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            @Sendable func resumeOnce() {
                let shouldResume = resumed.withLock { state -> Bool in
                    guard !state else { return false }
                    state = true
                    return true
                }
                if shouldResume {
                    continuation.resume()
                }
            }
            Task { @MainActor in
                operation()
                resumeOnce()
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(25)) {
                resumeOnce()
            }
        }
    }
}


/// Shares a single lazy download across the representations requested by Finder.
private actor SFTPExportDownload {
    private let operation: @Sendable () async throws -> URL
    private var task: Task<URL, Error>?
    private var isCancelled = false

    init(operation: @escaping @Sendable () async throws -> URL) { self.operation = operation }

    func value() async throws -> URL {
        guard !isCancelled else { throw CancellationError() }
        if task == nil { task = Task { try await operation() } }
        return try await task!.value
    }

    func cancel() {
        isCancelled = true
        task?.cancel()
    }
}

/// Empty directories have no NSOutlineView to receive Finder's file pasteboard.
struct SFTPFileDropTarget: NSViewRepresentable {
    @Binding var targeted: Bool
    let upload: ([URL]) -> Void

    static func files(on board: NSPasteboard) -> [URL] {
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return urls?.filter { $0.isFileURL && ($0.host == nil || $0.host == "" || $0.host == "localhost") } ?? []
    }

    final class Receiver: NSView {
        var target: SFTPFileDropTarget?
        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            guard sender.draggingSourceOperationMask.contains(.copy),
                  !SFTPFileDropTarget.files(on: sender.draggingPasteboard).isEmpty else { return [] }
            target?.targeted = true
            return .copy
        }

        override func draggingExited(_ sender: NSDraggingInfo?) { target?.targeted = false }
        override func draggingEnded(_ sender: NSDraggingInfo) { target?.targeted = false }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            target?.targeted = false
            let urls = SFTPFileDropTarget.files(on: sender.draggingPasteboard)
            guard let target, !urls.isEmpty else { return false }
            target.upload(urls)
            return true
        }
    }

    func makeNSView(context: Context) -> Receiver {
        let receiver = Receiver()
        receiver.registerForDraggedTypes([.fileURL])
        return receiver
    }

    func updateNSView(_ view: Receiver, context: Context) { view.target = self }
}
