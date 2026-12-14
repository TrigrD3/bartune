@testable import BarTune
import SwiftUI
import XCTest

/// Pins the #395 layout fixes by hosting the real views: the stamping bar must
/// stay a single line at the default and the minimum window widths, and the
/// real word row's timestamp field must fit the widest formatted time.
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

    /// Lays the real view out at `width` and reports its rendered size.
    @MainActor
    private func hostedSize(_ view: some View, width: CGFloat) -> NSSize {
        let hosting = NSHostingView(rootView: view.frame(width: width))
        hosting.layoutSubtreeIfNeeded()
        return hosting.fittingSize
    }

    /// Lays the real bar out at `width` and reports the rendered widths of its
    /// four bordered controls (each renders as a `_FocusRingView`).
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
        // A word pass with a long word makes the status pill far wider than the
        // space left at 700 pt, the situation that squeezed the buttons in #395.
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
        // The QA VM measured 64 pt clipping "0:16.85" while 68 pt fit it, so
        // the rounded-border chrome is at most 68 − the text width.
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
}
