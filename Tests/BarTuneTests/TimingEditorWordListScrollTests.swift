@testable import BarTune
import XCTest

final class TimingEditorWordListScrollTests: XCTestCase {
    @MainActor
    private struct ScrollFixture {
        let controller: LyricTimingEditorWindowController
        let model: LyricTimingEditorModel
        let window: LyricTimingEditorWindow
    }

    @MainActor
    private func makeShownEditor() async throws -> ScrollFixture {
        let defaults = InMemoryUserDefaults()
        let state = LyricsState(userDefaults: defaults)
        let track = TrackInfo(id: "word-scroll", title: "Track", artist: "Artist", album: "", duration: 120, artworkURL: nil)
        state.setTrack(track, lyrics: [
            LyricLine(id: 0, timestamp: 3, text: (0..<14).map { "Word\($0)" }.joined(separator: " "), words: (0..<14).map {
                WordTimestamp(timestamp: 3 + Double($0) * 0.4, text: "Word\($0) ")
            }),
            LyricLine(id: 1, timestamp: 60, text: (0..<14).map { "Late\($0)" }.joined(separator: " "), words: (0..<14).map {
                WordTimestamp(timestamp: 60 + Double($0) * 0.4, text: "Late\($0) ")
            }),
        ])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let controller = LyricTimingEditorWindowController(
            state: state,
            customLyricsStore: CustomLyricsStore(directory: directory),
            onSeek: { _, _ in },
            onTogglePlayPause: { _ in },
            onSelectSource: { _, _, lines in lines ?? [] },
            onSaveCustom: { _, _, _ in },
            onDeleteCustom: { _ in [] }
        )
        controller.show()
        let model = try XCTUnwrap(controller.model)
        await model.customRecordLoad?.value
        let window = try XCTUnwrap(
            NSApp.windows.first { $0.delegate === controller } as? LyricTimingEditorWindow
        )
        model.selectedLineId = model.session.lines.first?.id
        return ScrollFixture(controller: controller, model: model, window: window)
    }

    @MainActor
    private func wordListScrollView(in window: NSWindow) -> NSScrollView? {
        func collect(_ view: NSView, into result: inout [NSScrollView]) {
            if let scrollView = view as? NSScrollView {
                result.append(scrollView)
            }
            for subview in view.subviews {
                collect(subview, into: &result)
            }
        }
        guard let contentView = window.contentView else { return nil }
        var scrollViews: [NSScrollView] = []
        collect(contentView, into: &scrollViews)
        let splitX = contentView.convert(contentView.bounds, to: nil).midX
        return scrollViews.first { $0.convert($0.bounds, to: nil).midX >= splitX }
    }

    @MainActor
    private func isWordTimeVisible(_ formattedTime: String, in scrollView: NSScrollView) -> Bool {
        func findTimeField(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.stringValue == formattedTime {
                return field
            }
            for subview in view.subviews {
                if let found = findTimeField(subview) {
                    return found
                }
            }
            return nil
        }
        guard let documentView = scrollView.documentView,
              let field = findTimeField(documentView)
        else { return false }
        let frameInDocument = field.convert(field.bounds, to: documentView)
        return scrollView.contentView.documentVisibleRect.intersects(frameInDocument)
    }

    @MainActor
    private func waitUntilWordListOverflows(_ window: NSWindow) async throws -> NSScrollView {
        let found = await waitUntil { self.wordListScrollView(in: window) != nil }
        XCTAssertTrue(found, "The Word Timing pane must host a scroll view")
        let scrollView = try XCTUnwrap(wordListScrollView(in: window))
        let overflows = await waitUntil {
            guard let documentView = scrollView.documentView else { return false }
            return documentView.frame.height > scrollView.contentView.bounds.height + 1
        }
        XCTAssertTrue(overflows, "The fixture's long line must overflow the Word Timing list")
        return scrollView
    }

    @MainActor
    private func scrollWordListToBottom(_ scrollView: NSScrollView) -> Bool {
        guard let documentView = scrollView.documentView else { return false }
        let bottomY = max(0, documentView.frame.height - scrollView.contentView.bounds.height)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: bottomY))
        return true
    }

    @MainActor
    func testStampingWordsScrollsTheWordListToTheWordBeingStamped() async throws {
        let fixture = try await makeShownEditor()
        defer { fixture.window.close() }
        let scrollView = try await waitUntilWordListOverflows(fixture.window)
        XCTAssertFalse(
            isWordTimeVisible(LyricTimingSession.formatTime(7.8), in: scrollView),
            "The next word's row starts below the visible list"
        )

        fixture.model.beginWordPass(forLine: 0)
        for _ in 0..<12 {
            XCTAssertTrue(fixture.model.canStampNow)
            fixture.model.stampNow()
        }
        XCTAssertEqual(fixture.model.session.nextWordIndex, 12, "The pass stamps every word in turn")

        let scrolled = await waitUntil {
            self.isWordTimeVisible(LyricTimingSession.formatTime(7.8), in: scrollView)
        }
        XCTAssertTrue(scrolled, "Stamping word 12 must scroll its orange row into view")
    }

    @MainActor
    func testAdvancingTheNextWordOutsideAWordPassDoesNotScrollTheWordList() async throws {
        let fixture = try await makeShownEditor()
        defer { fixture.window.close() }
        let scrollView = try await waitUntilWordListOverflows(fixture.window)
        XCTAssertFalse(
            isWordTimeVisible(LyricTimingSession.formatTime(5.0), in: scrollView),
            "Word 6 starts below the visible list"
        )

        fixture.model.session.nextWordIndex = 5
        await assertStaysTrue(for: .milliseconds(500)) {
            !self.isWordTimeVisible(LyricTimingSession.formatTime(5.0), in: scrollView)
        }
    }

    @MainActor
    func testSelectingAnotherLineScrollsTheWordListBackToTheTop() async throws {
        let fixture = try await makeShownEditor()
        defer { fixture.window.close() }
        let scrollView = try await waitUntilWordListOverflows(fixture.window)
        let scrolledDown = scrollWordListToBottom(scrollView)
        XCTAssertTrue(scrolledDown)
        let lastWordRevealed = await waitUntil {
            self.isWordTimeVisible(LyricTimingSession.formatTime(8.2), in: scrollView)
        }
        XCTAssertTrue(lastWordRevealed, "Scrolling to the bottom must reveal the last words")

        let secondLineID = fixture.model.session.lines[1].id
        fixture.model.selectedLineId = secondLineID
        let reset = await waitUntil {
            self.isWordTimeVisible(LyricTimingSession.formatTime(60), in: scrollView)
        }
        XCTAssertTrue(reset, "Selecting another line must scroll its first word into view (#462)")
    }
}
