@testable import BarTune
import SwiftUI
import XCTest

final class TimingEditorLayoutTests: XCTestCase {
    @MainActor
    private func makeEditor() -> (LyricTimingEditorView, LyricTimingEditorModel) {
        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = LyricTimingEditorModel(
            state: state,
            customLyricsStore: CustomLyricsStore(directory: directory),
            onSeek: { _, _ in },
            onTogglePlayPause: { _ in },
            onSelectSource: { _, _, lines in lines ?? [] },
            onSaveCustom: { _, _, _ in },
            onDeleteCustom: { _ in [] }
        )
        return (LyricTimingEditorView(state: state, model: model), model)
    }

    @MainActor
    private func hostedSize(_ view: some View, width: CGFloat) -> NSSize {
        let hosting = NSHostingView(rootView: view.frame(width: width))
        hosting.layoutSubtreeIfNeeded()
        return hosting.fittingSize
    }

    @MainActor
    private func controlWidths(_ view: some View, width: CGFloat) -> [CGFloat] {
        let hosting = NSHostingView(rootView: view.frame(width: width))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 200),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        var widths: [CGFloat] = []
        func walk(_ subview: NSView) {
            if String(describing: type(of: subview)) == "_FocusRingView" {
                widths.append(subview.frame.width)
            }
            subview.subviews.forEach(walk)
        }
        walk(hosting)
        window.contentView = nil
        return widths
    }

    @MainActor
    private func textWidth(_ string: String) -> CGFloat {
        let hosting = NSHostingView(
            rootView: Text(string)
            .font(.system(.caption, design: .monospaced))
            .fixedSize()
        )
        hosting.layoutSubtreeIfNeeded()
        return hosting.fittingSize.width
    }

    @MainActor
    func testStampingBarStaysSingleLineAtDefaultAndMinimumWidths() {
        let (editor, model) = makeEditor()
        model.session = LyricTimingSession(lines: [
            LyricLine(
                id: 0,
                timestamp: 0,
                text: "pneumonoultramicroscopicsilicovolcanoconiosis",
                words: [WordTimestamp(timestamp: 0, text: "pneumonoultramicroscopicsilicovolcanoconiosis")]
            )
        ])
        model.beginWordPass(forLine: 0)
        let bar = editor.stampingBar
        let defaultHeight = hostedSize(bar, width: LyricTimingEditorLayout.defaultContentSize.width).height
        let minimumHeight = hostedSize(bar, width: 700).height

        XCTAssertLessThanOrEqual(
            defaultHeight,
            48,
            "The stamping bar is one line of controls at the default width (#395)"
        )
        XCTAssertEqual(
            minimumHeight,
            defaultHeight,
            "At the window's 700 pt minimum the status pill must truncate, never wrap the controls or itself (#395)"
        )
    }

    @MainActor
    func testDefaultEditorWidthFitsTheStampingBarAtNaturalSizes() {
        let (editor, _) = makeEditor()
        let hosting = NSHostingView(rootView: editor.stampingBar.fixedSize())
        hosting.layoutSubtreeIfNeeded()

        XCTAssertLessThanOrEqual(
            hosting.fittingSize.width,
            LyricTimingEditorLayout.defaultContentSize.width,
            "The default editor width must fit the stamping bar without clipping labels (#395)"
        )
    }

    @MainActor
    func testNarrowingTheBarSqueezesTheStatusPillNotTheControls() {
        let (editor, _) = makeEditor()
        let atDefault = controlWidths(editor.stampingBar, width: LyricTimingEditorLayout.defaultContentSize.width)
        let atMinimum = controlWidths(editor.stampingBar, width: 700)

        XCTAssertEqual(atDefault.count, 4, "The stamping bar hosts four bordered controls (#395)")
        XCTAssertEqual(
            atMinimum,
            atDefault,
            "Narrowing the window must compress the status pill, never the controls' natural widths (#395)"
        )
    }

    @MainActor
    func testWordEditorRowGivesItsTimestampFieldTheSharedWidth() throws {
        let row = WordEditorRow(
            word: EditableWord(text: "hello", timestamp: 16.85),
            wordNumber: 1,
            romajiPreview: "",
            highlight: EditorPlayingHighlight(),
            isNextStamp: false,
            isOutOfOrder: false,
            refusesFocus: false,
            onSelectForStamp: {},
            onNudge: { _ in },
            onSetTime: { _ in },
            onFieldEditingChanged: { _ in }
        )
        let hosting = NSHostingView(rootView: row)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 60),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        defer {
            window.contentView = nil
        }

        let field = try XCTUnwrap(
            Self.firstEditableTextField(in: hosting),
            "The word row must host a text field for its timestamp (#395)"
        )
        let chrome = 68 - textWidth("0:16.85")
        XCTAssertGreaterThanOrEqual(
            field.frame.width,
            textWidth(LyricTimingSession.formatTime(5999.99)) + chrome,
            "The real word row must give its timestamp field the shared width, which fits \"99:59.99\" (#395)"
        )
    }

    @MainActor
    private static func firstEditableTextField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable {
            return field
        }
        for subview in view.subviews {
            if let found = firstEditableTextField(in: subview) {
                return found
            }
        }
        return nil
    }

    @MainActor
    func testShowOpensTheWindowAtTheDefaultContentSize() async throws {
        let defaults = InMemoryUserDefaults()
        let state = LyricsState(userDefaults: defaults)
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
        defer {
            for win in NSApp.windows where win.delegate === controller {
                win.close()
            }
        }
        await controller.model?.customRecordLoad?.value

        let window = try XCTUnwrap(NSApp.windows.first { $0.delegate === controller })
        XCTAssertEqual(
            window.contentRect(forFrameRect: window.frame).size,
            LyricTimingEditorLayout.defaultContentSize,
            "show() must size the editor window to the default content size (#395)"
        )
    }

    @MainActor
    func testIdleStampingHintHidesWhenNoLinesAreLoaded() {
        XCTAssertNil(LyricTimingEditorView.idleStampingHint(hasLines: false))
        XCTAssertEqual(LyricTimingEditorView.idleStampingHint(hasLines: true), "Click Stamp Lines, then press Space")

        let (emptyEditor, _) = makeEditor()
        let emptyHosting = NSHostingView(rootView: emptyEditor.stampingBar.fixedSize())
        emptyHosting.layoutSubtreeIfNeeded()

        let (loadedEditor, loadedModel) = makeEditor()
        loadedModel.session = LyricTimingSession(lines: [LyricLine(id: 0, timestamp: 1, text: "Hello")])
        let loadedHosting = NSHostingView(rootView: loadedEditor.stampingBar.fixedSize())
        loadedHosting.layoutSubtreeIfNeeded()

        XCTAssertGreaterThan(loadedHosting.fittingSize.width, emptyHosting.fittingSize.width)
    }

    @MainActor
    private func renderedTimelineCanvas(
        words: [EditableWord],
        spans: [LyricTimingSession.DisplayWordSpan]
    ) throws -> NSBitmapImageRep {
        let line = EditableLine(text: words.map(\.text).joined(), timestamp: 0.0, words: words)
        let canvas = ViewportTimelineCanvas(
            lines: [line],
            nextLaterByStart: [:],
            nextWordStartsByLine: [:],
            selectedLineId: nil,
            selectedLineIndex: nil,
            vocalEnvelope: nil,
            viewportStart: 0.0,
            pixelsPerSecond: 160.0,
            playheadTime: 1.0,
            drawsPlayhead: false,
            lineLabel: { $0.text },
            wordSpans: { _ in spans }
        )
        let renderer = ImageRenderer(content: canvas.frame(width: 400, height: 96))
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.cgImage)
        return try XCTUnwrap(NSBitmapImageRep(cgImage: image))
    }

    @MainActor
    func testTimelineCanvasDrawsFirstTimedWordInsideLineClip() throws {
        let bitmap = try renderedTimelineCanvas(
            words: [EditableWord(text: "Fixture ", timestamp: 0.0), EditableWord(text: "line", timestamp: 1.0)],
            spans: [LyricTimingSession.DisplayWordSpan(label: "Fixture", previewText: "Fixture", sourceRange: 0...1)]
        )
        var firstInk: CGFloat = -1
        for x in 9..<180 {
            for y in 84..<186 {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.alphaComponent > 0.5, color.brightnessComponent < 0.6 {
                    firstInk = CGFloat(x) / 3.0
                    break
                }
            }
            if firstInk >= 0 { break }
        }
        XCTAssertGreaterThanOrEqual(firstInk, 5.5, "first word ink must start inside the clip inset, not on its edge (found \(firstInk) pt)")
    }

    @MainActor
    func testTimelineCanvasDrawsWordTickForLaterWords() throws {
        let bitmap = try renderedTimelineCanvas(
            words: [EditableWord(text: "Fixture ", timestamp: 0.0), EditableWord(text: "line", timestamp: 1.0)],
            spans: [
                LyricTimingSession.DisplayWordSpan(label: "Fixture", previewText: "Fixture", sourceRange: 0...0),
                LyricTimingSession.DisplayWordSpan(label: "line", previewText: "line", sourceRange: 1...1),
            ]
        )
        var foundTick = false
        for x in 477...483 {
            for y in 90..<180 {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.alphaComponent >= 0.24, color.alphaComponent <= 0.45, color.brightnessComponent < 0.6 {
                    foundTick = true
                }
            }
        }
        XCTAssertTrue(foundTick, "the later word's separator tick must draw at its word x")
    }

    @MainActor
    func testTimelineCanvasOmitsTickForWordAtLineStart() throws {
        let bitmap = try renderedTimelineCanvas(
            words: [EditableWord(text: "Fixture ", timestamp: 0.0), EditableWord(text: "line", timestamp: 0.0)],
            spans: [
                LyricTimingSession.DisplayWordSpan(label: "Fixture", previewText: "Fixture", sourceRange: 0...0),
                LyricTimingSession.DisplayWordSpan(label: "line", previewText: "line", sourceRange: 1...1),
            ]
        )
        var foundTick = false
        for x in 9...16 {
            for y in 90..<180 {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.alphaComponent >= 0.5, color.brightnessComponent < 0.9 {
                    foundTick = true
                }
            }
        }
        XCTAssertFalse(foundTick, "a word starting at the line start must not get a separator tick at the clip edge")
    }
}
