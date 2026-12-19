@testable import BarTune
import XCTest

final class LRCParserTests: XCTestCase {
    func testParsesStandardLRCLinesInSortedOrder() {
        let lrc = """
        [00:12.50]Second line
        [00:05.00]First line
        """

        let lines = LRCParser.parse(lrc)
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0].text, "First line")
        XCTAssertEqual(lines[0].timestamp, 5.0, accuracy: 0.001)
        XCTAssertEqual(lines[1].text, "Second line")
        XCTAssertEqual(lines[1].timestamp, 12.5, accuracy: 0.001)
    }

    func testDropsTrailingNetEaseCreditLinesAfterTheLastSungLine() {
        let lrc = """
        [04:17.00]And you can never leave
        [04:20.09]Producer : Bill Szymczyk
        [04:21.18]Lead Vocals : Don Henley
        [04:22.25]12- & 6-String Electric Guitars : Don Felder
        [04:54.71]12-String Acoustic Guitar : Glenn Frey
        [06:31.28]Electric Guitar, Bass, Drums & Percussion, Backing Vocals
        """

        let lines = LRCParser.parse(lrc)
        XCTAssertEqual(lines.map(\.text), ["And you can never leave", ""])
        XCTAssertEqual(lines[1].timestamp, 260.09, accuracy: 0.001)
    }

    func testKeepsSungLinesThatMerelyLookLikeCredits() {
        let lrc = """
        [00:20.00]Producer of my heart
        [00:30.00]Drums
        [00:40.00]This night : 3:02 AM
        """

        let lines = LRCParser.parse(lrc)
        XCTAssertEqual(lines.map(\.text), ["Producer of my heart", "Drums", "This night : 3:02 AM"])
    }

    func testKeepsTrailingBareRoleWordLinesAsLyrics() {
        let lrc = """
        [04:17.00]And you can never leave
        [04:18.00]Bass, bass, bass
        [04:19.00]Drum drum drum
        [04:20.00]Piano, piano
        """

        let lines = LRCParser.parse(lrc)
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(lines.last?.text, "Piano, piano")
    }

    func testDropsCreditsBehindTrailingEmptyLines() {
        let lrc = """
        [04:17.00]And you can never leave
        [04:20.09]Producer : Bill Szymczyk
        [04:21.18]
        """

        let lines = LRCParser.parse(lrc)
        XCTAssertEqual(lines.map(\.text), ["And you can never leave", ""])
        XCTAssertEqual(lines[1].timestamp, 260.09, accuracy: 0.001)
    }

    func testKeepsTrailingEmptyLinesWhenThereAreNoCredits() {
        let lrc = """
        [04:17.00]And you can never leave
        [04:21.18]
        """

        let lines = LRCParser.parse(lrc)
        XCTAssertEqual(lines.count, 2)
    }

    func testKeepsTrailingTightColonLineAsLyrics() {
        let lrc = """
        [04:17.00]And you can never leave
        [04:20.00]Lead vocals: me, myself and I
        """

        let lines = LRCParser.parse(lrc)
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines.last?.text, "Lead vocals: me, myself and I")
    }

    func testDropsTrailingCreditLineWithFullWidthColon() {
        let lrc = """
        [04:17.00]And you can never leave
        [04:20.00]Vocal ： Don Henley
        """

        let lines = LRCParser.parse(lrc)
        XCTAssertEqual(lines.map(\.text), ["And you can never leave", ""])
        XCTAssertEqual(lines[1].timestamp, 260.0, accuracy: 0.001)
    }

    func testDropsTrailingCJKCreditLines() {
        let lrc = """
        [04:00.00]Last sung line
        [04:10.00]作词：Test Writer
        [04:20.00]作曲：Test Composer
        """

        let lines = LRCParser.parse(lrc)
        XCTAssertEqual(lines.map(\.text), ["Last sung line", ""])
        XCTAssertEqual(lines[1].timestamp, 244.5, accuracy: 0.001)
    }

    func testDropsTrailingCreditLinesFromWordTimedLyricsToo() {
        let yrc = """
        [245000,3000](245000,500,0)And you can never leave
        [260090,1000](260090,400,0)Producer : Bill Szymczyk
        """
        let lines = YRCParser.parse(yrc)
        XCTAssertEqual(lines.map(\.text), ["And you can never leave", ""])
        XCTAssertEqual(lines[1].timestamp, 260.09, accuracy: 0.001)
    }

    func testUntimedLastLineEndsSoonWhenTheCreditsComeMuchLater() {
        let lrc = """
        [04:17.00]but you can never leave
        [06:14.00]Producer : Bill Szymczyk
        [06:15.00]Lead Vocals : Don Henley
        [06:16.00]12-String Acoustic Guitar : Glenn Frey
        """
        let lines = LRCParser.parse(lrc)
        XCTAssertEqual(lines.map(\.text), ["but you can never leave", ""])
        XCTAssertEqual(lines[1].timestamp, 261.5, accuracy: 0.001)
    }

    func testEndMarkerLetsAnEnhancedLastLineSingItsLastWord() {
        let enhanced = LRCParser.parse("""
        [04:17.00]<04:17.00>but <04:19.00>you <04:23.00>can <04:25.00>never leave
        [04:28.00]Producer : Bill Szymczyk
        """)
        XCTAssertEqual(enhanced.map(\.text), ["but you can never leave", ""])
        XCTAssertEqual(enhanced[1].timestamp, 268.0, accuracy: 0.001)

        let farCredits = LRCParser.parse("""
        [04:17.00]<04:17.00>but <04:19.00>you <04:23.00>can <04:25.00>never leave
        [06:14.00]Producer : Bill Szymczyk
        """)
        XCTAssertEqual(farCredits[1].timestamp, 269.5, accuracy: 0.001)

        let endTagged = LRCParser.parse("""
        [04:17.00]<04:17.00>but <04:19.00>you <04:23.00>can <04:25.00>never leave <04:31.00>
        [04:30.00]Producer : Bill Szymczyk
        """)
        XCTAssertEqual(endTagged[1].timestamp, 271.0, accuracy: 0.001)
    }

    func testEndMarkerWaitsForTheLastSungLineToFinish() {
        let yrc = """
        [255000,6000](255000,500,0)And you can never leave
        [260090,1000](260090,400,0)Producer : Bill Szymczyk
        """
        let lines = YRCParser.parse(yrc)
        XCTAssertEqual(lines.map(\.text), ["And you can never leave", ""])
        XCTAssertEqual(lines[1].timestamp, 261.0, accuracy: 0.001)
    }

    func testParsesEnhancedWordTimestamps() {
        let lrc = "[00:10.00]<00:10.00>Hello <00:10.50>world"
        let lines = LRCParser.parse(lrc)

        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].text, "Hello world")
        XCTAssertEqual(lines[0].words.count, 2)
        XCTAssertEqual(lines[0].words[0].text, "Hello ")
        XCTAssertEqual(lines[0].words[1].text, "world")
        XCTAssertEqual(lines[0].words[1].timestamp, 10.5, accuracy: 0.001)
    }

    func testFileOffsetShiftsLinesAndWords() {
        let body = "[00:10.00]<00:10.25>Go"

        let advanced = LRCParser.parse("[offset:+500]\n" + body)
        XCTAssertEqual(advanced[0].timestamp, 9.5, accuracy: 0.001)
        XCTAssertEqual(advanced[0].words[0].timestamp, 9.75, accuracy: 0.001)

        let delayed = LRCParser.parse(body + "\n[offset:-500]")
        XCTAssertEqual(delayed[0].timestamp, 10.5, accuracy: 0.001)
        XCTAssertEqual(delayed[0].words[0].timestamp, 10.75, accuracy: 0.001)

        let clamped = LRCParser.parse("[offset:20000]\n" + body)
        XCTAssertEqual(clamped[0].timestamp, 0, accuracy: 0.001)
        XCTAssertEqual(clamped[0].words[0].timestamp, 0, accuracy: 0.001)
    }

    func testEnhancedPrefixAndTerminalBoundary() {
        let lines = LRCParser.parse("[00:10.00]Hello <00:10.50>world<00:11.00>")

        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].text, "Hello world")
        XCTAssertEqual(lines[0].words.map(\.text), ["Hello ", "world"])
        XCTAssertEqual(lines[0].words.map(\.timestamp), [10.0, 10.5])
        XCTAssertEqual(lines[0].words.last?.duration ?? 0, 0.5, accuracy: 0.001)
    }

    func testRepeatedEnhancedLineRebasesWordStarts() {
        let lines = LRCParser.parse("[00:10.00][00:30.00]<00:10.25>A <00:10.75>B")

        XCTAssertEqual(lines.map(\.timestamp), [10, 30])
        XCTAssertEqual(lines[0].words.map(\.timestamp), [10.25, 10.75])
        XCTAssertEqual(lines[1].words.map(\.timestamp), [30.25, 30.75])
    }

    func testYRCWordPreservesLiteralParentheses() {
        let lines = YRCParser.parse("[1000,1000](1000,500,0)Hi (echo) (1500,500,0)there")

        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].words.map(\.text), ["Hi (echo) ", "there"])
        XCTAssertEqual(lines[0].words.map(\.timestamp), [1.0, 1.5])
        XCTAssertEqual(lines[0].text, "Hi (echo) there")
    }

    func testParsesHundredMinuteTimestampsAndPreservesMidLineBracketTags() {
        let lrc = "[105:12.50]Concert [01:23] encore"
        let lines = LRCParser.parse(lrc)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].timestamp, 6312.5, accuracy: 0.001)
        XCTAssertEqual(lines[0].text, "Concert [01:23] encore")
    }

    func testTrailingWhitespaceAfterClosingWordTagSetsDurationWithoutEmptyWord() {
        let lines = LRCParser.parse("[00:10.00]<00:10.00>Hello <00:10.50>world<00:11.00>   ")
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].words.map(\.text), ["Hello ", "world"])
        XCTAssertEqual(lines[0].words.last?.duration ?? 0, 0.5, accuracy: 0.001)
    }
}
