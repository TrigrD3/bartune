import AppKit
import SwiftUI
@testable import BarTune
import XCTest

@MainActor
final class PasteLyricsSheetTests: XCTestCase {
    private var hostedWindows: [NSWindow] = []

    private static let timedLines = [
        LyricLine(id: 0, timestamp: 1.0, text: "First line"),
        LyricLine(id: 1, timestamp: 2.0, text: "Second line"),
        LyricLine(id: 2, timestamp: 3.0, text: "Third line"),
        LyricLine(id: 3, timestamp: 4.0, text: "Fourth line"),
        LyricLine(id: 4, timestamp: 5.0, text: "Fifth line"),
        LyricLine(id: 5, timestamp: 6.0, text: "Sixth line"),
    ]

    private func makeModel(lines: [LyricLine] = timedLines) -> (LyricsState, LyricTimingEditorModel) {
        let state = LyricsState(userDefaults: InMemoryUserDefaults())
        let track = TrackInfo(
            id: "paste-sheet-track",
            title: "Track",
            artist: "Artist",
            album: "",
            duration: 120,
            artworkURL: nil
        )
        state.setTrack(track, lyrics: lines)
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
        return (state, model)
    }

    private func host(_ model: LyricTimingEditorModel, state: LyricsState) -> NSWindow {
        let hosting = NSHostingController(rootView: LyricTimingEditorView(state: state, model: model))
        let window = LyricTimingEditorWindow(contentViewController: hosting)
        window.title = "Lyric Timing Editor"
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.setContentSize(NSSize(width: 900, height: 640))
        window.isReleasedWhenClosed = false
        window.keepBehindOtherAppsWindows()
        hostedWindows.append(window)
        return window
    }

    private func tearDownHostedWindows() {
        for window in hostedWindows {
            if let sheet = window.attachedSheet {
                if let alertSheet = sheet.attachedSheet {
                    sheet.endSheet(alertSheet)
                    alertSheet.orderOut(nil)
                }
                window.endSheet(sheet)
                sheet.orderOut(nil)
            }
            window.orderOut(nil)
        }
        hostedWindows.removeAll()
    }

    private func textViews(in root: NSView) -> [NSTextView] {
        var out: [NSTextView] = []
        func walk(_ view: NSView) {
            if let textView = view as? NSTextView { out.append(textView) }
            view.subviews.forEach(walk)
        }
        walk(root)
        return out
    }

    private func focusRingViews(in root: NSView) -> [NSView] {
        var out: [NSView] = []
        func walk(_ view: NSView) {
            if String(describing: type(of: view)) == "_FocusRingView" {
                out.append(view)
            }
            view.subviews.forEach(walk)
        }
        walk(root)
        return out.sorted { lhs, rhs in
            lhs.convert(lhs.bounds, to: nil).minX < rhs.convert(rhs.bounds, to: nil).minX
        }
    }

    private func linesPaneButtons(in window: NSWindow) -> [NSView] {
        window.layoutIfNeeded()
        let rings = focusRingViews(in: window.contentView ?? NSView())
            .filter { $0.superview !== window.contentView }
        let panes = Dictionary(grouping: rings) { ring in ring.superview.map(ObjectIdentifier.init) }
        let linesPane = panes.values.min { lhs, rhs in
            lhs[0].convert(lhs[0].bounds, to: nil).minX < rhs[0].convert(rhs[0].bounds, to: nil).minX
        } ?? []
        return linesPane.sorted { lhs, rhs in
            let lhsFrame = lhs.convert(lhs.bounds, to: nil)
            let rhsFrame = rhs.convert(rhs.bounds, to: nil)
            return lhsFrame.maxY != rhsFrame.maxY ? lhsFrame.maxY > rhsFrame.maxY : lhsFrame.minX < rhsFrame.minX
        }
    }

    private func button(titled title: String, in root: NSView) -> NSButton? {
        if let button = root as? NSButton, button.title == title {
            return button
        }
        for subview in root.subviews {
            if let found = button(titled: title, in: subview) {
                return found
            }
        }
        return nil
    }

    private func click(_ view: NSView, in window: NSWindow) {
        let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        if let down = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: point,
            modifierFlags: [],
            timestamp: timestamp,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ) {
            window.sendEvent(down)
        }
        if let up = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: point,
            modifierFlags: [],
            timestamp: timestamp + 0.01,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0
        ) {
            window.sendEvent(up)
        }
    }

    private func pasteSheetTextView(for editorWindow: NSWindow) -> NSTextView? {
        guard let contentView = editorWindow.attachedSheet?.contentView else { return nil }
        return textViews(in: contentView).first
    }

    func testFirstOpenPrefillsPasteSheetFromTimedLines() async throws {
        let (state, model) = makeModel()
        await model.customRecordLoad?.value
        let editorWindow = host(model, state: state)
        defer { tearDownHostedWindows() }

        _ = await waitUntil { self.linesPaneButtons(in: editorWindow).count == 2 }
        let headerButtons = linesPaneButtons(in: editorWindow)
        guard headerButtons.count == 2 else {
            XCTFail("Expected Paste Lyrics… and Add Line in the lines list, found \(headerButtons.count)")
            return
        }
        click(headerButtons[0], in: editorWindow)

        let sheetReady = await waitUntil {
            guard let contentView = editorWindow.attachedSheet?.contentView else { return false }
            return !self.textViews(in: contentView).isEmpty
                && !self.focusRingViews(in: contentView).isEmpty
        }
        XCTAssertTrue(sheetReady, "Paste Lyrics… must open the paste sheet")
        XCTAssertEqual(
            pasteSheetTextView(for: editorWindow)?.string,
            "First line\nSecond line\nThird line\nFourth line\nFifth line\nSixth line",
            "The sheet must open with the editor's current lines (#417)"
        )

        let sheetWindow = try XCTUnwrap(editorWindow.attachedSheet)
        let sheetContent = try XCTUnwrap(sheetWindow.contentView)
        sheetWindow.layoutIfNeeded()
        let rings = focusRingViews(in: sheetContent)
        guard rings.count == 2 else {
            XCTFail("Expected Cancel and Load Lines buttons in paste sheet, found \(rings.count)")
            return
        }
        click(rings[1], in: sheetWindow)

        let alertReady = await waitUntil {
            model.showPasteReplaceConfirmation && sheetWindow.attachedSheet?.contentView != nil
        }
        XCTAssertTrue(alertReady, "Load Lines must raise the Replace confirmation when lines are timed (#417)")

        let alertContent = try XCTUnwrap(sheetWindow.attachedSheet?.contentView)
        guard let replaceButton = button(titled: "Replace", in: alertContent) else {
            XCTFail("Replace button must appear in the confirmation alert (#417)")
            return
        }
        replaceButton.performClick(nil)

        let closed = await waitUntil { !model.showPasteSheet }
        XCTAssertTrue(closed, "Replace must close the paste sheet (#417)")
        XCTAssertEqual(
            model.statusMessage,
            "Loaded 6 lines. Click Stamp Lines to time them.",
            "Replace must load the sheet's lines (#417)"
        )
        XCTAssertFalse(model.showPasteSheet, "Replace must close the paste sheet (#417)")
    }

    func testLoadLinesWithoutTimingsAppliesTheBufferDirectly() async throws {
        let (state, model) = makeModel(lines: [])
        await model.customRecordLoad?.value
        let editorWindow = host(model, state: state)
        defer { tearDownHostedWindows() }

        _ = await waitUntil { self.linesPaneButtons(in: editorWindow).count == 3 }
        let paneButtons = linesPaneButtons(in: editorWindow)
        guard paneButtons.count == 3 else {
            XCTFail("Expected the header buttons and the empty-state Paste Lyrics…, found \(paneButtons.count)")
            return
        }
        click(paneButtons[2], in: editorWindow)
        let sheetReady = await waitUntil {
            guard let contentView = editorWindow.attachedSheet?.contentView else { return false }
            return !self.textViews(in: contentView).isEmpty
                && !self.focusRingViews(in: contentView).isEmpty
        }
        XCTAssertTrue(sheetReady)

        model.pasteBuffer = "One\nTwo"
        let bufferRendered = await waitUntil {
            self.pasteSheetTextView(for: editorWindow)?.string == "One\nTwo"
        }
        XCTAssertTrue(bufferRendered)

        let sheetWindow = try XCTUnwrap(editorWindow.attachedSheet)
        let sheetContent = try XCTUnwrap(sheetWindow.contentView)
        sheetWindow.layoutIfNeeded()
        let rings = focusRingViews(in: sheetContent)
        guard rings.count == 2 else {
            XCTFail("Expected Cancel and Load Lines buttons in paste sheet, found \(rings.count)")
            return
        }
        click(rings[1], in: sheetWindow)

        let closed = await waitUntil { !model.showPasteSheet }
        XCTAssertTrue(closed, "Load Lines must close the paste sheet (#417)")
        XCTAssertEqual(
            model.statusMessage,
            "Loaded 2 lines. Click Stamp Lines to time them.",
            "Load Lines must apply the buffer when nothing is timed (#417)"
        )
        XCTAssertFalse(model.showPasteSheet, "Load Lines must close the paste sheet (#417)")
    }
}
