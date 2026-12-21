import AppKit
import CoreGraphics
import Foundation

private func keyboardEventSuppressorCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    dispatchPrecondition(condition: .onQueue(.main))
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let suppressor = Unmanaged<KeyboardEventSuppressor>
        .fromOpaque(userInfo)
        .takeUnretainedValue()
    return suppressor.handle(type: type, event: event)
        ? nil
        : Unmanaged.passUnretained(event)
}

final class KeyboardEventSuppressor {
    private static let systemDefinedEventTypeRawValue: UInt32 = 14

    private struct PendingEvent {
        let event: RemoteNativeEvent
        let edge: RemoteEventEdge
        let expiresAt: TimeInterval
    }

    struct TapOperations {
        let start: () -> Bool
        let stop: () -> Void
        let isEnabled: () -> Bool
    }

    private let lock = NSLock()
    private var pendingEvents: [PendingEvent] = []
    private var heldEventCounts: [RemoteNativeEvent: Int] = [:]
    private var heldUntil: [RemoteNativeEvent: TimeInterval] = [:]
    private var suppressedDowns = Set<RemoteNativeEvent>()
    private let permissionsGranted: () -> Bool
    private let uptime: () -> TimeInterval
    private let secureInputEnabled: () -> Bool
    private let logger: (String) -> Void
    private let tapOperations: TapOperations?
    private let releasePort: (CFMachPort?, CFRunLoopSource?) -> Bool
    private let revocationGuard: AccessibilityRevocationGuard
    private var revocationGuardToken: UUID?

    init(
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        permissionsGranted: @escaping () -> Bool = {
            HIDRemoteMonitor.isInputMonitoringGranted &&
                AccessibilityRevocationGuard.isAccessibilityTrustedUncached()
        },
        tapOperations: TapOperations? = nil,
        releasePort: @escaping (CFMachPort?, CFRunLoopSource?) -> Bool = EventTapPort.release,
        secureInputEnabled: @escaping () -> Bool = SecureInputMonitor.isEnabled,
        logger: @escaping (String) -> Void = AppLogger.shared.write,
        revocationGuard: AccessibilityRevocationGuard = .shared
    ) {
        self.permissionsGranted = permissionsGranted
        self.uptime = uptime
        self.tapOperations = tapOperations
        self.releasePort = releasePort
        self.secureInputEnabled = secureInputEnabled
        self.logger = logger
        self.revocationGuard = revocationGuard
    }

    private func expireHeldEvents(at now: TimeInterval) {
        guard !heldUntil.isEmpty else { return }
        var expired: [RemoteNativeEvent]?
        for (event, deadline) in heldUntil where deadline <= now {
            if expired == nil { expired = [] }
            expired!.append(event)
        }
        guard let expired else { return }
        for event in expired {
            heldEventCounts.removeValue(forKey: event)
            heldUntil.removeValue(forKey: event)
            suppressedDowns.remove(event)
            pendingEvents.removeAll { $0.event == event }
        }
    }
    // Serializes installation and detachment. Never hold across a RunLoop drain.
    private let lifecycle = NSRecursiveLock()
    private let tapRecovery = EventTapRecovery()
    private var tapRecoveryGeneration = 0
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    /// Keeps the callback's `userInfo` object alive until the tap RunLoop drains.
    private var tapOwner: Unmanaged<KeyboardEventSuppressor>?
    private var tapReady = false
    private var creationFailed = false
    var didTapCreationFailDespitePermissions: Bool {
        lifecycle.withLock { creationFailed }
    }
    var isRunning: Bool {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        guard tapReady else { return false }
        if let tapOperations { return tapOperations.isEnabled() }
        if AppLogger.isTestProcess(), eventTap == nil { return true }
        return eventTap.map { CGEvent.tapIsEnabled(tap: $0) } == true
    }
    /// Terminal recovery failure, delivered outside the WindowServer callback.
    var onSystemDisabled: (() -> Void)?

    @discardableResult
    func start() -> Bool {
        guard permissionsGranted() else {
            stop()
            return false
        }
        lifecycle.lock()
        defer { lifecycle.unlock() }
        if let tapOperations {
            if tapReady, tapOperations.isEnabled() {
                creationFailed = false
                registerRevocationGuardIfNeeded()
                return true
            }
            tapReady = tapOperations.start()
            creationFailed = !tapReady
            if tapReady { registerRevocationGuardIfNeeded() }
            return tapReady
        }
        // An installed tap may be temporarily disabled while recovery is queued.
        // Do not install a second port or claim filtering is available then.
        if eventTap != nil {
            creationFailed = false
            return isRunning
        }

        // A test runner must never install a session-wide event tap. Its main queue is
        // driven by the test harness instead of a UI run loop, so a tap callback that
        // cannot be drained stalls WindowServer input delivery for the whole session
        // (mouse and trackpad included) until the test process exits. Keep the usual
        // start/stop/isRunning semantics with a purely in-memory state instead.
        if AppLogger.isTestProcess() {
            tapReady = true
            creationFailed = false
            registerRevocationGuardIfNeeded()
            return true
        }

        let eventMask = CGEventMask(1 << CGEventType.keyDown.rawValue) |
            CGEventMask(1 << CGEventType.keyUp.rawValue) |
            CGEventMask(1 << Self.systemDefinedEventTypeRawValue)
        let owner = Unmanaged.passRetained(self)
        let context = owner.toOpaque()
        guard let eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: keyboardEventSuppressorCallback,
            userInfo: context
        ) else {
            owner.release()
            creationFailed = true
            return false
        }
        guard let runLoopSource = CFMachPortCreateRunLoopSource(
            kCFAllocatorDefault,
            eventTap,
            0
        ) else {
            // tapCreate 成功即已在 WindowServer 侧登记端口；此处失败若不释放端口，
            // 该 tap 会残留到进程退出，必须与 stop() 走同一条清理路径。
            let drained = releasePort(eventTap, nil)
            EventTapPort.finalizeOwnerRelease(owner, drained: drained) {
                AppLogger.shared.write(
                    "HID FILTER phase=owner_retained action=start_cleanup result=fallback reason=tap_thread_unresponsive"
                )
            }
            creationFailed = false
            return false
        }

        self.eventTap = eventTap
        self.runLoopSource = runLoopSource
        self.tapOwner = owner
        EventTapPort.activate(port: eventTap, source: runLoopSource)
        tapReady = true
        creationFailed = false
        registerRevocationGuardIfNeeded()
        return true
    }

    private func registerRevocationGuardIfNeeded() {
        lock.lock()
        let alreadyRegistered = revocationGuardToken != nil
        lock.unlock()
        guard !alreadyRegistered else { return }
        let token = revocationGuard.registerTapReleaseHandler { [weak self] reason in
            guard let self else { return }
            self.stop()
            self.logger("HID FILTER stopped reason=\(reason)")
        }
        lock.lock()
        if revocationGuardToken == nil {
            revocationGuardToken = token
            lock.unlock()
        } else {
            lock.unlock()
            revocationGuard.unregisterTapReleaseHandler(token)
        }
    }

    deinit { stop() }

    func stop() {
        stop(ifCurrent: nil)
    }

    private func stop(ifCurrent generation: Int?) {
        lifecycle.lock()
        if let generation, generation != tapRecoveryGeneration {
            lifecycle.unlock()
            return
        }
        lock.lock()
        let guardToken = revocationGuardToken
        revocationGuardToken = nil
        lock.unlock()
        tapRecoveryGeneration += 1
        creationFailed = false
        lock.lock()
        pendingEvents.removeAll()
        heldEventCounts.removeAll()
        heldUntil.removeAll()
        suppressedDowns.removeAll()
        lock.unlock()
        tapOperations?.stop()
        let port = eventTap
        let source = runLoopSource
        let owner = tapOwner
        runLoopSource = nil
        eventTap = nil
        tapOwner = nil
        tapReady = false
        lifecycle.unlock()
        revocationGuard.unregisterTapReleaseHandler(guardToken)
        let drained = releasePort(port, source)
        if generation != nil { onSystemDisabled?() }
        EventTapPort.finalizeOwnerRelease(owner, drained: drained) {
            AppLogger.shared.write(
                "HID FILTER phase=stop_deferred result=owner_retained reason=tap_thread_unresponsive"
            )
        }
    }

#if DEBUG
    func installSimulatedRetainedOwnerForTesting() {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        guard tapOwner == nil else { return }
        tapOwner = Unmanaged.passRetained(self)
    }
#endif

    func arm(button: RemoteButton, edge: RemoteEventEdge) {
        arm(nativeEvents: button.nativeEvents, edge: edge)
    }

    func arm(nativeEvents: Set<RemoteNativeEvent>, edge: RemoteEventEdge) {
        guard !nativeEvents.isEmpty else { return }
        if !secureInputEnabled() {
            logger("HID FILTER arm events=\(nativeEvents.map(Self.logToken).sorted().joined(separator: "+")) "
                + "edge=\(edge == .down ? "down" : "up")")
        }
        let now = uptime()
        lock.lock()
        expireHeldEvents(at: now)
        pendingEvents.removeAll { $0.expiresAt <= now }
        for nativeEvent in nativeEvents {
            switch edge {
            case .down:
                heldEventCounts[nativeEvent, default: 0] += 1
                heldUntil[nativeEvent] = now + 30
                pendingEvents.append(PendingEvent(
                    event: nativeEvent,
                    edge: edge,
                    expiresAt: now + 0.18
                ))
            case .up:
                // HID release may arrive before the native event tap delivers down.
                // Keep its bounded expectation until delivery/expiry so a fast click
                // cannot reach the app in addition to our injected action.
                let remaining = (heldEventCounts[nativeEvent] ?? 0) - 1
                if remaining > 0 {
                    heldEventCounts[nativeEvent] = remaining
                } else {
                    heldEventCounts.removeValue(forKey: nativeEvent)
                }
                pendingEvents.append(PendingEvent(
                    event: nativeEvent,
                    edge: edge,
                    expiresAt: now + 0.18
                ))
            }
        }
        if pendingEvents.count > 32 {
            pendingEvents.removeFirst(pendingEvents.count - 32)
        }
        lock.unlock()
    }

    func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Gate non-seized HID injection immediately. Leave the port and
            // monitors alive while recovery runs outside this system callback.
            lifecycle.lock()
            defer { lifecycle.unlock() }
            tapReady = false
            tapRecoveryGeneration += 1
            let generation = tapRecoveryGeneration
            if let port = eventTap {
                tapRecovery.recover(type: type,
                    isCurrent: { [weak self] in
                        guard let self else { return false }
                        return self.lifecycle.withLock {
                            self.tapRecoveryGeneration == generation && self.eventTap === port
                        }
                    },
                    permissionsGranted: { [weak self] in self?.permissionsGranted() == true },
                    enable: { [weak self] in
                        guard let self else { return false }
                        self.lifecycle.lock()
                        defer { self.lifecycle.unlock() }
                        guard self.tapRecoveryGeneration == generation, self.eventTap === port else { return false }
                        CGEvent.tapEnable(tap: port, enable: true)
                        let enabled = CGEvent.tapIsEnabled(tap: port)
                        self.tapReady = enabled
                        return enabled
                    },
                    stop: { [weak self] in
                        self?.stop(ifCurrent: generation)
                        AppLogger.shared.write("HID FILTER stopped reason=recovery_exhausted_or_permission_revoked")
                    })
            }
            return false
        }
        if KeyboardInjector.isSyntheticEvent(event) {
            return false
        }
        guard let descriptor = descriptor(type: type, event: event) else { return false }

        lock.lock()
        if pendingEvents.isEmpty && heldUntil.isEmpty && suppressedDowns.isEmpty && heldEventCounts.isEmpty {
            lock.unlock()
            return false
        }
        let now = uptime()
        let isRepeat = descriptor.edge == .down && descriptor.isAutorepeat
        // A continuing native repeat is evidence that the same mapped hold is alive.
        // Keep expiry for lost releases, but do not expire an actively repeating hold.
        if isRepeat, (heldEventCounts[descriptor.event] ?? 0) > 0,
           suppressedDowns.contains(descriptor.event), (heldUntil[descriptor.event] ?? 0) > now {
            heldUntil[descriptor.event] = now + 30
        }
        expireHeldEvents(at: now)
        if !pendingEvents.isEmpty {
            pendingEvents.removeAll { $0.expiresAt <= now }
        }
        if let matchIndex = pendingEvents.firstIndex(where: {
            $0.event == descriptor.event && $0.edge == descriptor.edge
        }) {
            pendingEvents.remove(at: matchIndex)
            let paired: Bool
            if descriptor.edge == .down {
                suppressedDowns.insert(descriptor.event)
                paired = true
            } else {
                paired = suppressedDowns.remove(descriptor.event) != nil
                heldUntil.removeValue(forKey: descriptor.event)
            }
            lock.unlock()
            guard paired else { return false }
            if !secureInputEnabled() {
                logger("HID FILTER suppressed event=\(Self.logToken(descriptor.event)) "
                    + "edge=\(descriptor.edge == .down ? "down" : "up") type=\(type.rawValue)")
            }
            return true
        }
        if descriptor.edge == .down {
            if !isRepeat {
                heldEventCounts.removeValue(forKey: descriptor.event)
                heldUntil.removeValue(forKey: descriptor.event)
                suppressedDowns.remove(descriptor.event)
                pendingEvents.removeAll { $0.event == descriptor.event }
                lock.unlock()
                return false
            }
            let paired = suppressedDowns.contains(descriptor.event)
            lock.unlock()
            return paired
        }
        if descriptor.edge == .up, suppressedDowns.remove(descriptor.event) != nil {
            heldEventCounts.removeValue(forKey: descriptor.event)
            heldUntil.removeValue(forKey: descriptor.event)
            lock.unlock()
            return true
        }
        lock.unlock()
        return false
    }

    private static func logToken(_ event: RemoteNativeEvent) -> String {
        switch event {
        case .keyboard(let keyCode): return "key\(keyCode)"
        case .systemKey(let type): return "sys\(type)"
        }
    }

    private func descriptor(
        type: CGEventType,
        event: CGEvent
    ) -> (event: RemoteNativeEvent, edge: RemoteEventEdge, isAutorepeat: Bool)? {
        if type.rawValue == Self.systemDefinedEventTypeRawValue {
            guard let data1 = SystemKeyEventDecoder.data1(from: event) else { return nil }
            let systemKeyType = Int32((data1 & 0xFFFF_0000) >> 16)
            let keyState = (data1 & 0x0000_FF00) >> 8
            let edge: RemoteEventEdge
            switch keyState {
            case 0xA: edge = .down
            case 0xB: edge = .up
            default: return nil
            }
            return (.systemKey(type: systemKeyType), edge, (data1 & 1) != 0)
        }

        switch type {
        case .keyDown, .keyUp:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let isAutorepeat = type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            return (.keyboard(keyCode: keyCode), type == .keyDown ? .down : .up, isAutorepeat)
        default:
            return nil
        }
    }
}
