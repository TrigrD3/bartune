import AppKit

@MainActor
struct WindowPresentation {
    enum Action: Equatable {
        case makeKeyAndOrderFront
        case orderBack
        case activateApp
    }

    static let environmentKey = "BARTUNE_BACKGROUND_WINDOWS"
    static let current = Self(
        environment: ProcessInfo.processInfo.environment,
        isTestRun: NSClassFromString("XCTestCase") != nil
    )

    let staysInBackground: Bool
    var perform: (Action, NSWindow?) -> Void = { action, window in
        switch action {
        case .makeKeyAndOrderFront: window?.makeKeyAndOrderFront(nil)
        case .orderBack: window?.orderBack(nil)
        case .activateApp: NSApp.activate(ignoringOtherApps: true)
        }
    }

    init(staysInBackground: Bool) {
        self.staysInBackground = staysInBackground
    }

    init(environment: [String: String], isTestRun: Bool = false) {
        var staysInBackground = false
#if DEBUG
        staysInBackground = isTestRun || environment[Self.environmentKey] == "1"
#endif
        self.init(staysInBackground: staysInBackground)
    }

    func present(_ window: NSWindow) {
        if staysInBackground {
            perform(.orderBack, window)
            return
        }
        perform(.makeKeyAndOrderFront, window)
        perform(.activateApp, nil)
    }

    func refocus(_ window: NSWindow?) {
        guard !staysInBackground else { return }
        perform(.makeKeyAndOrderFront, window)
    }

    func activateForAlert() {
        guard !staysInBackground else { return }
        perform(.activateApp, nil)
    }
}
