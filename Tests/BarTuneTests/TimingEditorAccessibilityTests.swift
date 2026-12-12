@testable import BarTune
import SwiftUI
import XCTest

final class TimingEditorAccessibilityTests: XCTestCase {
    func testRowButtonLabelsNameTheRowAndDirection() {
        XCTAssertEqual(TimingEditorAccessibility.seekLabel(line: 3), "Seek to line 3")
        XCTAssertEqual(TimingEditorAccessibility.nudgeLabel(line: 3, by: -0.1), "Nudge line 3 earlier by 0.1 seconds")
        XCTAssertEqual(TimingEditorAccessibility.nudgeLabel(line: 3, by: 0.1), "Nudge line 3 later by 0.1 seconds")
        XCTAssertEqual(TimingEditorAccessibility.nudgeLabel(word: 2, by: -0.1), "Nudge word 2 earlier by 0.1 seconds")
        XCTAssertEqual(TimingEditorAccessibility.nudgeLabel(word: 2, by: 0.1), "Nudge word 2 later by 0.1 seconds")
        XCTAssertEqual(TimingEditorAccessibility.insertBelowLabel(line: 3), "Insert line below line 3")
        XCTAssertEqual(TimingEditorAccessibility.deleteLabel(line: 3), "Delete line 3")
    }

    func testTimelineBlocksListVisibleLinesThenSelectedLineWords() {
        let first = EditableLine(
            text: "  Hello there ",
            timestamp: 12.0,
            words: [
                EditableWord(text: "Hello ", timestamp: 12.0),
                EditableWord(text: "there", timestamp: 12.6),
            ]
        )
        let blank = EditableLine(text: " ", timestamp: 14.0)
        let offscreen = EditableLine(text: "Far away", timestamp: 90.0)
        let untimed = EditableLine(text: "Not stamped")
        let lines = [first, blank, offscreen, untimed]

        let blocks = TimingEditorAccessibility.timelineBlocks(
            lines: lines,
            selectedLineIndex: 0,
            viewportStart: 10.0,
            pixelsPerSecond: 80.0,
            viewportWidth: 600
        )

        XCTAssertEqual(blocks.map(\.label), ["Line 1, Hello there", "Line 2", "Word 1, Hello", "Word 2, there"])
        XCTAssertEqual(blocks.map(\.value), ["0:12.00", "0:14.00", "0:12.00", "0:12.60"])
        XCTAssertEqual(blocks.map(\.target), [
            .line(id: first.id),
            .line(id: blank.id),
            .word(lineId: first.id, wordId: first.words[0].id),
            .word(lineId: first.id, wordId: first.words[1].id),
        ])
        XCTAssertEqual(
            blocks[0].rect,
            TimelineLayoutMath.lineBlockRect(start: 12.0, duration: 2.0, viewportStart: 10.0, pixelsPerSecond: 80.0)
        )
        XCTAssertEqual(
            blocks[3].rect,
            TimelineLayoutMath.wordBlockRect(start: 12.6, duration: 14.0 - 12.6, viewportStart: 10.0, pixelsPerSecond: 80.0)
        )

        let unselected = TimingEditorAccessibility.timelineBlocks(
            lines: lines,
            selectedLineIndex: nil,
            viewportStart: 10.0,
            pixelsPerSecond: 80.0,
            viewportWidth: 600
        )
        XCTAssertEqual(unselected.map(\.label), ["Line 1, Hello there", "Line 2"])
    }

    func testAdjustingTimelineBlocksNudgesThemByATenthOfASecond() {
        XCTAssertEqual(TimingEditorAccessibility.nudgeDelta(for: .increment), 0.1)
        XCTAssertEqual(TimingEditorAccessibility.nudgeDelta(for: .decrement), -0.1)

        let words = [
            EditableWord(text: "Hello ", timestamp: 12.0, preservedDuration: 0.3),
            EditableWord(text: "there", timestamp: 12.6, preservedDuration: 0.25),
        ]
        let line = EditableLine(text: "Hello there", timestamp: 12.0, endTimestamp: 14.0, words: words)
        var session = LyricTimingSession(editableLines: [line])

        session.nudgeTimelineBlock(.line(id: line.id), by: -0.1)
        XCTAssertEqual(session.lines[0].timestamp ?? -1, 11.9, accuracy: 0.0001)
        XCTAssertEqual(session.lines[0].endTimestamp ?? -1, 13.9, accuracy: 0.0001)
        XCTAssertEqual(session.lines[0].words[1].timestamp ?? -1, 12.5, accuracy: 0.0001)

        // Like dragging a word block, the nudge keeps the word's imported length.
        session.nudgeTimelineBlock(.word(lineId: line.id, wordId: words[1].id), by: 0.1)
        XCTAssertEqual(session.lines[0].words[1].timestamp ?? -1, 12.6, accuracy: 0.0001)
        XCTAssertEqual(session.lines[0].words[1].preservedDuration, 0.25)
        XCTAssertEqual(session.lines[0].words[0].timestamp ?? -1, 11.9, accuracy: 0.0001)
    }
}
