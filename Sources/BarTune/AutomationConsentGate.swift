import AppKit
import ApplicationServices

final class AutomationConsentGate: @unchecked Sendable {
    private let lock = NSLock()
    private var grantedBundleIds: Set<String> = []
    private let requestConsent: @Sendable (String) -> Bool

    init(requestConsent: @escaping @Sendable (String) -> Bool = { bundleId in
        AutomationConsentGate.requestLiveConsent(bundleId: bundleId)
    }) {
        self.requestConsent = requestConsent
    }

    @discardableResult
    func ensureConsent(bundleId: String) -> Bool {
        let alreadyGranted = lock.withLock { grantedBundleIds.contains(bundleId) }
        if alreadyGranted {
            return true
        }
        let granted = requestConsent(bundleId)
        if granted {
            lock.withLock { _ = grantedBundleIds.insert(bundleId) }
        }
        return granted
    }

    static var alwaysGranted: AutomationConsentGate {
        AutomationConsentGate { _ in true }
    }

    nonisolated static func requestLiveConsent(bundleId: String) -> Bool {
        guard let descriptor = NSAppleEventDescriptor(bundleIdentifier: bundleId).aeDesc else { return false }
        let status = AEDeterminePermissionToAutomateTarget(
            descriptor,
            AEEventClass(typeWildCard),
            AEEventID(typeWildCard),
            true
        )
        return status == noErr
    }
}
