import AppKit
import ApplicationServices

enum AutomationConsentDecision: Sendable, Equatable {
    case granted
    case wouldRequireUserConsent
    case denied
}

final class AutomationConsentGate: @unchecked Sendable {
    nonisolated static let defaultProbeTimeout: TimeInterval = 1.0

    private enum TargetState {
        case idle
        case probing
        case prompting
        case probeTimedOut
        case granted
    }

    private final class TargetSlot {
        let generation: UInt64
        let processIdentifier: pid_t?
        let probeQueue: DispatchQueue
        var state: TargetState = .idle

        init(bundleId: String, processIdentifier: pid_t?, generation: UInt64) {
            self.generation = generation
            self.processIdentifier = processIdentifier
            self.probeQueue = DispatchQueue(label: "com.arya.bartune.consent.\(bundleId).\(generation)", qos: .utility)
        }
    }

    private final class ProbeResult: @unchecked Sendable {
        private let lock = NSLock()
        private var decision: AutomationConsentDecision?
        private var timedOut = false

        func store(_ value: AutomationConsentDecision) -> Bool {
            lock.withLock {
                decision = value
                return timedOut
            }
        }

        func takeOrMarkTimedOut() -> AutomationConsentDecision? {
            lock.withLock {
                if let decision {
                    return decision
                }
                timedOut = true
                return nil
            }
        }

        func current() -> AutomationConsentDecision? {
            lock.withLock { decision }
        }
    }

    private let lock = NSLock()
    private var slots: [String: TargetSlot] = [:]
    private var nextGeneration: UInt64 = 0
    private let processIdentifier: @Sendable (String) -> pid_t?
    private let probeConsent: @Sendable (String, pid_t?) -> AutomationConsentDecision
    private let promptConsent: @Sendable (String, pid_t?) -> Bool
    private let probeTimeout: TimeInterval

    init(
        probeTimeout: TimeInterval = defaultProbeTimeout,
        processIdentifier: @escaping @Sendable (String) -> pid_t? = AutomationConsentGate.liveProcessIdentifier,
        probeConsent: @escaping @Sendable (String, pid_t?) -> AutomationConsentDecision = { bundleId, pid in
            AutomationConsentGate.determineLiveConsent(
                bundleId: bundleId,
                asksUserIfNeeded: false,
                processIdentifier: { _ in pid }
            )
        },
        promptConsent: @escaping @Sendable (String, pid_t?) -> Bool = { bundleId, pid in
            AutomationConsentGate.requestLiveConsent(
                bundleId: bundleId,
                processIdentifier: { _ in pid }
            )
        }
    ) {
        self.probeTimeout = max(0, probeTimeout)
        self.processIdentifier = processIdentifier
        self.probeConsent = probeConsent
        self.promptConsent = promptConsent
    }

    convenience init(requestConsent: @escaping @Sendable (String) -> Bool) {
        self.init(
            probeConsent: { bundleId, _ in
                requestConsent(bundleId) ? .granted : .denied
            },
            promptConsent: { bundleId, _ in
                requestConsent(bundleId)
            }
        )
    }

    @discardableResult
    func ensureConsent(bundleId: String) -> Bool {
        let currentPid = processIdentifier(bundleId)
        let start: (slot: TargetSlot?, immediateResult: Bool) = lock.withLock {
            if let existing = slots[bundleId], existing.processIdentifier == currentPid {
                switch existing.state {
                case .granted, .probeTimedOut:
                    return (nil, true)
                case .probing, .prompting:
                    return (nil, false)
                case .idle:
                    existing.state = .probing
                    return (existing, false)
                }
            }
            nextGeneration &+= 1
            let slot = TargetSlot(bundleId: bundleId, processIdentifier: currentPid, generation: nextGeneration)
            slot.state = .probing
            slots[bundleId] = slot
            return (slot, false)
        }
        guard let slot = start.slot else {
            return start.immediateResult
        }

        let semaphore = DispatchSemaphore(value: 0)
        let probeResult = ProbeResult()
        let probeConsent = self.probeConsent
        let generation = slot.generation

        slot.probeQueue.async { [weak self] in
            let decision = probeConsent(bundleId, currentPid)
            let didTimeOut = probeResult.store(decision)
            semaphore.signal()
            if didTimeOut, let self {
                self.lock.withLock {
                    guard let current = self.slots[bundleId], current.generation == generation else { return }
                    switch decision {
                    case .granted:
                        current.state = .granted
                    case .wouldRequireUserConsent:
                        current.state = .idle
                    case .denied:
                        break
                    }
                }
            }
        }

        let decision: AutomationConsentDecision
        if semaphore.wait(timeout: .now() + probeTimeout) == .success, let resolved = probeResult.current() {
            decision = resolved
        } else if let resolved = probeResult.takeOrMarkTimedOut() {
            decision = resolved
        } else {
            lock.withLock {
                guard let current = slots[bundleId], current.generation == generation else { return }
                current.state = .probeTimedOut
            }
            return true
        }

        switch decision {
        case .granted:
            lock.withLock {
                guard let current = slots[bundleId], current.generation == generation else { return }
                current.state = .granted
            }
            return true
        case .denied:
            lock.withLock {
                guard let current = slots[bundleId], current.generation == generation else { return }
                current.state = .idle
            }
            return false
        case .wouldRequireUserConsent:
            let stillCurrent = lock.withLock { () -> Bool in
                guard let current = slots[bundleId], current.generation == generation else { return false }
                current.state = .prompting
                return true
            }
            guard stillCurrent else { return false }
            let granted = promptConsent(bundleId, currentPid)
            lock.withLock {
                guard let current = slots[bundleId], current.generation == generation else { return }
                current.state = granted ? .granted : .idle
            }
            return granted
        }
    }

    func reset(bundleId: String) {
        lock.withLock {
            _ = slots.removeValue(forKey: bundleId)
        }
    }

    static var alwaysGranted: AutomationConsentGate {
        AutomationConsentGate(
            probeConsent: { _, _ in .granted },
            promptConsent: { _, _ in true }
        )
    }

    nonisolated static func liveProcessIdentifier(for bundleId: String) -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
            .first { !$0.isTerminated }?
            .processIdentifier
    }

    nonisolated static func consentDecision(for status: OSStatus) -> AutomationConsentDecision {
        switch status {
        case noErr:
            .granted
        case OSStatus(errAEEventWouldRequireUserConsent):
            .wouldRequireUserConsent
        default:
            .denied
        }
    }

    nonisolated static func determineLiveConsent(
        bundleId: String,
        asksUserIfNeeded: Bool,
        processIdentifier: (String) -> pid_t? = liveProcessIdentifier,
        determineStatus: (UnsafePointer<AEAddressDesc>, Bool) -> OSStatus = { descriptor, asksUser in
            AEDeterminePermissionToAutomateTarget(
                descriptor,
                AEEventClass(typeWildCard),
                AEEventID(typeWildCard),
                asksUser
            )
        }
    ) -> AutomationConsentDecision {
        guard let pid = processIdentifier(bundleId),
              let descriptor = NSAppleEventDescriptor(processIdentifier: pid).aeDesc
        else { return .denied }
        return consentDecision(for: determineStatus(descriptor, asksUserIfNeeded))
    }

    nonisolated static func requestLiveConsent(
        bundleId: String,
        processIdentifier: (String) -> pid_t? = liveProcessIdentifier,
        determinePermission: (UnsafePointer<AEAddressDesc>, Bool) -> Bool = { descriptor, asksUserIfNeeded in
            AEDeterminePermissionToAutomateTarget(
                descriptor,
                AEEventClass(typeWildCard),
                AEEventID(typeWildCard),
                asksUserIfNeeded
            ) == noErr
        }
    ) -> Bool {
        guard let pid = processIdentifier(bundleId),
              let descriptor = NSAppleEventDescriptor(processIdentifier: pid).aeDesc
        else { return false }
        return determinePermission(descriptor, true)
    }
}
