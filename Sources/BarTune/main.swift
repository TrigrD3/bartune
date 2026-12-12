import AppKit

MainActor.assumeIsolated {
    let app = NSApplication.shared
    #if DEBUG
    let fixture = DebugPlaybackFixture.fromEnvironment()
    fixture?.seedLyrics()
    let delegate = AppDelegate(spotifyMonitor: fixture.map { SpotifyMonitor(dependencies: $0.monitorDependencies()) })
    #else
    let delegate = AppDelegate()
    #endif
    app.delegate = delegate
    app.run()
}
