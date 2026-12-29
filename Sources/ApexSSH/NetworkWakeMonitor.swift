import Foundation
import AppKit
import Network
import os

/// Connectivity and power-state change events emitted by `NetworkWakeMonitor`.
public enum NetworkWakeEvent: Sendable, Equatable {
    case networkChanged(isAvailable: Bool, interfaceChanged: Bool)
    case systemWillSleep
    case systemDidWake
}

/// Snapshot of current host network reachability and macOS sleep state.
public struct NetworkWakeState: Sendable, Equatable {
    public let isNetworkAvailable: Bool
    public let isSystemSleeping: Bool
    public let interfaceSignature: String

    public init(
        isNetworkAvailable: Bool = true,
        isSystemSleeping: Bool = false,
        interfaceSignature: String = ""
    ) {
        self.isNetworkAvailable = isNetworkAvailable
        self.isSystemSleeping = isSystemSleeping
        self.interfaceSignature = interfaceSignature
    }

    /// True only when the host has an active network path and is not sleeping.
    public var canAttemptReconnect: Bool {
        isNetworkAvailable && !isSystemSleeping
    }
}

/// Monitors macOS network path transitions (`NWPathMonitor`) and system sleep/wake notifications
/// (`NSWorkspace.willSleepNotification` / `didWakeNotification`) so SSH sessions suspend
/// reconnection retries while offline/asleep and stagger recovery when connectivity returns.
public final class NetworkWakeMonitor: @unchecked Sendable {
    public static let shared = NetworkWakeMonitor(startMonitoring: true)

    private struct MutableState {
        var isNetworkAvailable: Bool = true
        var isSystemSleeping: Bool = false
        var interfaceSignature: String = ""
        var isStarted: Bool = false
        var startGeneration: UInt64 = 0
        var streamContinuations: [UUID: AsyncStream<NetworkWakeEvent>.Continuation] = [:]
        var observers: [UUID: @Sendable (NetworkWakeEvent, NetworkWakeState) -> Void] = [:]
    }

    private let lock = NSLock()
    private var state = MutableState()
    private let monitorQueue = DispatchQueue(label: "com.apexterm.network-wake-monitor", qos: .utility)
    nonisolated(unsafe) private var pathMonitor: NWPathMonitor?
    nonisolated(unsafe) private var workspaceObservers: [any NSObjectProtocol] = []

    public init(
        startMonitoring: Bool = false,
        initialNetworkAvailable: Bool = true,
        initialSystemSleeping: Bool = false
    ) {
        self.state.isNetworkAvailable = initialNetworkAvailable
        self.state.isSystemSleeping = initialSystemSleeping
        if startMonitoring {
            start()
        }
    }

    deinit {
        stop()
    }

    public var currentState: NetworkWakeState {
        lock.withLock {
            NetworkWakeState(
                isNetworkAvailable: state.isNetworkAvailable,
                isSystemSleeping: state.isSystemSleeping,
                interfaceSignature: state.interfaceSignature
            )
        }
    }

    public var isNetworkAvailable: Bool {
        lock.withLock { state.isNetworkAvailable }
    }

    public var isSystemSleeping: Bool {
        lock.withLock { state.isSystemSleeping }
    }

    /// True while network is unavailable or the Mac is entering/in sleep.
    public var isSuspendedForConnectivityOrSleep: Bool {
        lock.withLock { !state.isNetworkAvailable || state.isSystemSleeping }
    }

    /// Starts observing `NWPathMonitor` and `NSWorkspace` sleep/wake notifications if not already started.
    public func start() {
        let generation: UInt64? = lock.withLock {
            guard !state.isStarted else { return nil }
            state.isStarted = true
            state.startGeneration &+= 1
            return state.startGeneration
        }
        guard let generation else { return }

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let isAvailable = (path.status == .satisfied)
            let signature = path.availableInterfaces
                .map { "\($0.name):\($0.type)" }
                .sorted()
                .joined(separator: ",")
            self?.handleNetworkPathUpdate(isAvailable: isAvailable, interfaceSignature: signature)
        }
        monitor.start(queue: monitorQueue)

        let nc = NSWorkspace.shared.notificationCenter
        let willSleepToken = nc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.simulateSystemWillSleep()
        }
        let didWakeToken = nc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.simulateSystemDidWake()
        }

        let installed = lock.withLock { () -> Bool in
            guard state.isStarted, state.startGeneration == generation, pathMonitor == nil else {
                return false
            }
            pathMonitor = monitor
            workspaceObservers = [willSleepToken, didWakeToken]
            return true
        }
        if !installed {
            monitor.cancel()
            nc.removeObserver(willSleepToken)
            nc.removeObserver(didWakeToken)
        }
    }

    /// Stops all active monitors and finishes active event streams.
    public func stop() {
        let (monitor, tokens, continuations) = lock.withLock {
            () -> (NWPathMonitor?, [any NSObjectProtocol], [AsyncStream<NetworkWakeEvent>.Continuation]) in
            state.isStarted = false
            let m = pathMonitor
            pathMonitor = nil
            let obs = workspaceObservers
            workspaceObservers.removeAll()
            let conts = Array(state.streamContinuations.values)
            state.streamContinuations.removeAll()
            return (m, obs, conts)
        }
        monitor?.cancel()
        let nc = NSWorkspace.shared.notificationCenter
        for token in tokens {
            nc.removeObserver(token)
        }
        for cont in continuations {
            cont.finish()
        }
    }

    /// Returns a multicast `AsyncStream` of network and sleep/wake lifecycle events.
    public func events() -> AsyncStream<NetworkWakeEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            self.lock.withLock {
                self.state.streamContinuations[id] = continuation
            }
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock {
                    _ = self?.state.streamContinuations.removeValue(forKey: id)
                }
            }
        }
    }

    @discardableResult
    public func addObserver(_ handler: @Sendable @escaping (NetworkWakeEvent, NetworkWakeState) -> Void) -> UUID {
        let id = UUID()
        lock.withLock {
            state.observers[id] = handler
        }
        return id
    }

    public func removeObserver(_ id: UUID) {
        lock.withLock {
            _ = state.observers.removeValue(forKey: id)
        }
    }

    /// Computes staggered exponential-backoff delay with bounded jitter so multiple tabs
    /// do not stampede the server simultaneously when network connectivity or wake returns.
    ///
    /// With default parameters (`baseDelay = 0.35`, `slotStep = 0.40`, `maxJitter = 0.14`),
    /// slot `k + 1` is strictly staggered after slot `k` for a given attempt while still
    /// applying exponential backoff across attempts.
    public static func staggeredReconnectDelay(
        slot: Int,
        attempt: Int = 0,
        baseDelay: TimeInterval = 0.35,
        slotStep: TimeInterval = 0.40,
        maxDelay: TimeInterval = 15.0,
        jitterFraction: Double = 0.2,
        randomUnit: (() -> Double)? = nil
    ) -> TimeInterval {
        let clampedSlot = max(0, slot)
        let clampedAttempt = max(0, attempt)
        let exponential = min(maxDelay, max(0.0, baseDelay) * pow(2.0, Double(clampedAttempt)))
        let slotOffset = Double(clampedSlot) * max(0.0, slotStep)
        let rawUnit = randomUnit?() ?? Double.random(in: 0.0...1.0)
        let clampedUnit = min(max(rawUnit, 0.0), 1.0)
        let maxJitter = min(max(0.0, slotStep) * 0.35, max(0.0, baseDelay) * max(0.0, jitterFraction) * 2.0)
        let jitter = clampedUnit * maxJitter
        return min(maxDelay, exponential + slotOffset + jitter)
    }

    // MARK: - Deterministic Test & Event Hooks

    public func simulateNetworkPath(isAvailable: Bool, interfaceSignature: String = "") {
        handleNetworkPathUpdate(isAvailable: isAvailable, interfaceSignature: interfaceSignature)
    }

    public func simulateSystemWillSleep() {
        let dispatch: (NetworkWakeState, [AsyncStream<NetworkWakeEvent>.Continuation], [@Sendable (NetworkWakeEvent, NetworkWakeState) -> Void])? =
            lock.withLock {
                guard !state.isSystemSleeping else { return nil }
                state.isSystemSleeping = true
                let snap = NetworkWakeState(
                    isNetworkAvailable: state.isNetworkAvailable,
                    isSystemSleeping: true,
                    interfaceSignature: state.interfaceSignature
                )
                return (snap, Array(state.streamContinuations.values), Array(state.observers.values))
            }
        guard let dispatch else { return }
        emit(.systemWillSleep, state: dispatch.0, continuations: dispatch.1, observers: dispatch.2)
    }

    public func simulateSystemDidWake() {
        let dispatch: (NetworkWakeState, [AsyncStream<NetworkWakeEvent>.Continuation], [@Sendable (NetworkWakeEvent, NetworkWakeState) -> Void])? =
            lock.withLock {
                guard state.isSystemSleeping else { return nil }
                state.isSystemSleeping = false
                let snap = NetworkWakeState(
                    isNetworkAvailable: state.isNetworkAvailable,
                    isSystemSleeping: false,
                    interfaceSignature: state.interfaceSignature
                )
                return (snap, Array(state.streamContinuations.values), Array(state.observers.values))
            }
        guard let dispatch else { return }
        emit(.systemDidWake, state: dispatch.0, continuations: dispatch.1, observers: dispatch.2)
    }

    private func handleNetworkPathUpdate(isAvailable: Bool, interfaceSignature: String) {
        let dispatch: (NetworkWakeEvent, NetworkWakeState, [AsyncStream<NetworkWakeEvent>.Continuation], [@Sendable (NetworkWakeEvent, NetworkWakeState) -> Void])? =
            lock.withLock {
                let wasAvailable = state.isNetworkAvailable
                let availabilityChanged = wasAvailable != isAvailable
                let recoveredAfterOutage = !wasAvailable && isAvailable
                let interfaceChanged = recoveredAfterOutage
                    || (!interfaceSignature.isEmpty && !state.interfaceSignature.isEmpty && state.interfaceSignature != interfaceSignature)
                guard availabilityChanged || interfaceChanged || state.interfaceSignature != interfaceSignature else {
                    return nil
                }
                state.isNetworkAvailable = isAvailable
                if !isAvailable {
                    state.interfaceSignature = ""
                } else if !interfaceSignature.isEmpty {
                    state.interfaceSignature = interfaceSignature
                }
                guard availabilityChanged || interfaceChanged else {
                    return nil
                }
                let snap = NetworkWakeState(
                    isNetworkAvailable: state.isNetworkAvailable,
                    isSystemSleeping: state.isSystemSleeping,
                    interfaceSignature: state.interfaceSignature
                )
                let event: NetworkWakeEvent = .networkChanged(isAvailable: isAvailable, interfaceChanged: interfaceChanged)
                return (event, snap, Array(state.streamContinuations.values), Array(state.observers.values))
            }
        guard let dispatch else { return }
        emit(dispatch.0, state: dispatch.1, continuations: dispatch.2, observers: dispatch.3)
    }

    private func emit(
        _ event: NetworkWakeEvent,
        state: NetworkWakeState,
        continuations: [AsyncStream<NetworkWakeEvent>.Continuation],
        observers: [@Sendable (NetworkWakeEvent, NetworkWakeState) -> Void]
    ) {
        for cont in continuations {
            cont.yield(event)
        }
        for observer in observers {
            observer(event, state)
        }
    }
}
