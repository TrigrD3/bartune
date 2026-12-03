import Foundation

/// In-memory `UserDefaults` substitute for isolated unit tests.
///
/// Using `UserDefaults(suiteName: ...)` with per-test UUIDs causes `cfprefsd` to persist
/// an empty plist file in `~/Library/Preferences/` even after
/// `removePersistentDomain(forName:)`. This subclass keeps all values in memory so test
/// runs never touch `~/Library/Preferences` or `defaults domains`.
final class InMemoryUserDefaults: UserDefaults {
    private let lock = NSLock()
    private var storage: [String: Any] = [:]
    private var registered: [String: Any] = [:]

    override init?(suiteName _: String?) {
        super.init(suiteName: nil)
    }

    override func object(forKey defaultName: String) -> Any? {
        lock.withLock { storage[defaultName] ?? registered[defaultName] }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.withLock {
            if let value {
                storage[defaultName] = value
            } else {
                _ = storage.removeValue(forKey: defaultName)
            }
        }
    }

    override func removeObject(forKey defaultName: String) {
        _ = lock.withLock { storage.removeValue(forKey: defaultName) }
    }

    override func register(defaults registrationDictionary: [String: Any]) {
        lock.withLock {
            for (key, value) in registrationDictionary {
                registered[key] = value
            }
        }
    }

    override func dictionaryRepresentation() -> [String: Any] {
        lock.withLock { registered.merging(storage) { _, current in current } }
    }

    override func persistentDomain(forName _: String) -> [String: Any]? {
        lock.withLock { storage.isEmpty ? nil : storage }
    }

    override func setPersistentDomain(_ domain: [String: Any], forName _: String) {
        lock.withLock { storage = domain }
    }

    override func removePersistentDomain(forName _: String) {
        lock.withLock { storage.removeAll() }
    }

    override func synchronize() -> Bool {
        true
    }
}
