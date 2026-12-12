import XCTest
@testable import BarTune

@MainActor
final class BackingVocalSweepTests: XCTestCase {
    private func makeIsolatedState(
        separateBackingVocalSweep: Bool = true
    ) -> LyricsState {
        let ud = InMemoryUserDefaults()
        ud.set(separateBackingVocalSweep, forKey: "separateBackingVocalSweep")
        let state = LyricsState(userDefaults: ud)
        state.isEnabled = true
        return state
    }

    // MARK: - VocalRoleClassifier

    func testWholeLineParentheticalDetection() {
        XCTAssertTrue(VocalRoleClassifier.isWholeLineParenthetical("(yeah, yeah)"))
        XCTAssertTrue(VocalRoleClassifier.isWholeLineParenthetical("（ハモリ）"))
        XCTAssertTrue(VocalRoleClassifier.isWholeLineParenthetical("(ooh) (aah)"))

        XCTAssertFalse(VocalRoleClassifier.isWholeLineParenthetical("(x2)"))
        XCTAssertFalse(VocalRoleClassifier.isWholeLineParenthetical("(Chorus)"))
        XCTAssertFalse(VocalRoleClassifier.isWholeLineParenthetical("(Verse 1)"))
        XCTAssertFalse(VocalRoleClassifier.isWholeLineParenthetical("Hello (world)"))
        XCTAssertFalse(VocalRoleClassifier.isWholeLineParenthetical(""))
    }

    func testClassifyLinesMarksWholeLineParensAndOverlappingShorterLinesAsBacking() {
        let lines = [
            LyricLine(id: 0, timestamp: 10.0, duration: 4.0, text: "Walking down the empty street"),
            LyricLine(id: 1, timestamp: 12.0, duration: 1.2, text: "empty street"),
            LyricLine(id: 2, timestamp: 15.0, duration: 2.0, text: "(ooh, ooh)"),
            LyricLine(id: 3, timestamp: 18.0, duration: 3.0, text: "Nothing left to say"),
        ]
        let classified = VocalRoleClassifier.classifyLines(lines)
        XCTAssertEqual(classified.map(\.effectiveVocalRole), [.lead, .backing, .backing, .lead])
    }

    func testSplitInlineBackingLineOnlyInterpolatesAndSkipsFuriganaAndStructuralTags() {
        let line = LyricLine(
            id: 3,
            timestamp: 10.0,
            duration: 4.0,
            text: "今日(きょう) I am here (yeah, yeah) (x2)"
        )
        let split = VocalRoleClassifier.splitInlineBacking(from: line, nextTimestamp: 14.0)
        XCTAssertNotNil(split)
        guard let split else { return }

        XCTAssertEqual(split.lead.text, "今日(きょう) I am here (x2)")
        XCTAssertEqual(split.lead.effectiveVocalRole, .lead)
        XCTAssertEqual(split.backing.count, 1)

        let backing = split.backing[0]
        XCTAssertEqual(backing.id, -((3 + 1) * 100 + 0 + 1))
        XCTAssertEqual(backing.parentLineId, 3)
        XCTAssertEqual(backing.text, "yeah, yeah")
        XCTAssertEqual(backing.vocalRole, .backing)
        XCTAssertGreaterThan(backing.timestamp, 10.0)
        XCTAssertLessThan(backing.timestamp, 14.0)
    }

    func testSplitInlineBackingPreservesWordTimestampsWhenWordsCoverText() {
        let words = [
            WordTimestamp(timestamp: 10.0, duration: 0.5, text: "Stay "),
            WordTimestamp(timestamp: 10.5, duration: 0.6, text: "with "),
            WordTimestamp(timestamp: 11.1, duration: 0.4, text: "me "),
            WordTimestamp(timestamp: 11.5, duration: 0.4, text: "(stay "),
            WordTimestamp(timestamp: 11.9, duration: 0.6, text: "here)"),
        ]
        let line = LyricLine(
            id: 2,
            timestamp: 10.0,
            duration: 2.5,
            text: "Stay with me (stay here)",
            words: words
        )
        let split = VocalRoleClassifier.splitInlineBacking(from: line, nextTimestamp: 13.0)
        XCTAssertNotNil(split)
        guard let split else { return }

        XCTAssertEqual(split.lead.text, "Stay with me")
        XCTAssertEqual(split.backing.count, 1)
        let backing = split.backing[0]
        XCTAssertEqual(backing.id, -((2 + 1) * 100 + 0 + 1))
        XCTAssertEqual(backing.parentLineId, 2)
        // Inner range (16..<25) slices "(stay " at offset 1/6 and "here)" at 4/5.
        XCTAssertEqual(backing.timestamp, 11.5 + 0.4 * (1.0 / 6.0), accuracy: 0.001)
        XCTAssertEqual(backing.duration ?? 0, (11.9 + 0.6 * 0.8) - (11.5 + 0.4 / 6.0), accuracy: 0.001)
        XCTAssertEqual(backing.words.count, 2)
        XCTAssertEqual(backing.words.map(\.text), ["stay ", "here"])
        XCTAssertEqual(split.lead.words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines), split.lead.text)
    }

    func testCreditLinesFilteredOnlyWhenEarlyAndRealLyricsExist() {
        let lrc = """
        [00:01.00]作词：Test Writer
        [00:02.00]Lyrics by: Someone
        [00:12.00]Real first lyric line
        [00:20.00]Composed by: Late Credit
        """
        let lines = LRCParser.parse(lrc)
        XCTAssertEqual(lines.map(\.text), ["Real first lyric line", "Composed by: Late Credit"])

        let onlyCredits = LRCParser.parse("[00:01.00]Lyrics by: Only Credit")
        XCTAssertEqual(onlyCredits.map(\.text), ["Lyrics by: Only Credit"])
    }

    func testUnsortedMultiTimestampLRCAndWhitespacePrefixAndYRCBoundaryTrim() {
        let lrc = "[00:30.00][00:10.00]   <00:30.25>Hello <00:30.75>world"
        let lrcLines = LRCParser.parse(lrc)
        XCTAssertEqual(lrcLines.map(\.timestamp), [10.0, 30.0])
        XCTAssertEqual(lrcLines[0].words.map(\.text), ["Hello ", "world"])
        XCTAssertEqual(lrcLines[0].words[0].timestamp, 10.25, accuracy: 0.001)
        XCTAssertEqual(lrcLines[1].words[0].timestamp, 30.25, accuracy: 0.001)

        let yrcLines = YRCParser.parse("[1000,1000](1000,500,0)  Hi (1500,500,0)there  ")
        XCTAssertEqual(yrcLines.count, 1)
        XCTAssertEqual(yrcLines[0].text, "Hi there")
        XCTAssertEqual(yrcLines[0].words.map(\.text).joined(), yrcLines[0].text)
    }

    // MARK: - Dual-Slot Tracking & Playback Extrapolation

    func testDualSlotTrackingDoesNotEvictLeadAndClearsAtBackingEnd() {
        let state = makeIsolatedState(separateBackingVocalSweep: true)

        let lines = [
            LyricLine(id: 0, timestamp: 10.0, duration: 5.0, text: "Lead line", vocalRole: .lead),
            LyricLine(id: 1, timestamp: 11.5, duration: 1.5, text: "(echo)", vocalRole: .backing),
            LyricLine(id: 2, timestamp: 16.0, duration: 3.0, text: "Next lead", vocalRole: .lead),
        ]
        state.setTrack(
            TrackInfo(id: "t1", title: "Song", artist: "Artist", album: "Album", duration: 180, artworkURL: nil),
            lyrics: lines
        )

        // At 12.0s, both lead (10..15) and backing (11.5..13.0) are active.
        state.updatePlayback(isPlaying: true, position: 12.0)
        XCTAssertEqual(state.activeLine?.id, 0)
        XCTAssertEqual(state.currentText, "Lead line")
        XCTAssertEqual(state.activeBackingLine?.id, 1)
        XCTAssertEqual(state.activeBackingText, "(echo)")
        XCTAssertEqual(state.activeBackingLineId, 1)
        XCTAssertEqual(state.activeBackingEndTimestamp, 13.0, accuracy: 0.001)

        // At 13.1s, backing has ended; lead remains active while backing clears.
        state.updatePlayback(isPlaying: true, position: 13.1)
        XCTAssertEqual(state.activeLine?.id, 0)
        XCTAssertNil(state.activeBackingLine)
        XCTAssertEqual(state.activeBackingText, "")
        XCTAssertEqual(state.activeBackingLineId, -1)
    }

    func testDisablingSeparateBackingVocalSweepRevertsToSingleTrack() {
        let state = makeIsolatedState(separateBackingVocalSweep: true)

        let lines = [
            LyricLine(id: 0, timestamp: 10.0, duration: 5.0, text: "Lead line", vocalRole: .lead),
            LyricLine(id: 1, timestamp: 11.5, duration: 1.5, text: "(echo)", vocalRole: .backing),
        ]
        state.setTrack(
            TrackInfo(id: "t1", title: "Song", artist: "Artist", album: "Album", duration: 180, artworkURL: nil),
            lyrics: lines
        )

        state.updatePlayback(isPlaying: true, position: 12.0)
        XCTAssertEqual(state.activeLine?.id, 0)
        XCTAssertEqual(state.activeBackingLine?.id, 1)

        state.separateBackingVocalSweep = false
        XCTAssertNil(state.activeBackingLine)
        XCTAssertEqual(state.activeLine?.id, 1)
    }

    func testNextLineTransitionIntervalWakesOnBackingStartAndEndWithoutTwoSecondClamp() {
        let state = makeIsolatedState(separateBackingVocalSweep: true)

        let lines = [
            LyricLine(id: 0, timestamp: 0.0, duration: 20.0, text: "Long lead line", vocalRole: .lead),
            LyricLine(id: 1, timestamp: 6.0, duration: 1.5, text: "(backing)", vocalRole: .backing),
        ]
        state.setTrack(
            TrackInfo(id: "t1", title: "Song", artist: "Artist", album: "Album", duration: 180, artworkURL: nil),
            lyrics: lines
        )

        let t0 = PlaybackClock.now()
        // At 1.0s, next boundary is backing start at 6.0s (5.0s away, > 2.0s).
        state.updatePlayback(isPlaying: true, position: 1.0, sampledAt: t0)
        let toBackingStart = state.nextLineTransitionInterval(at: t0)
        XCTAssertNotNil(toBackingStart)
        XCTAssertGreaterThan(toBackingStart ?? 0, 4.9)

        // At 6.2s, backing is active until 7.5s, so next boundary is backing end (1.3s away).
        let t1 = t0.addingTimeInterval(5.2)
        state.updatePlayback(isPlaying: true, position: 6.2, sampledAt: t1)
        let toBackingEnd = state.nextLineTransitionInterval(at: t1)
        XCTAssertNotNil(toBackingEnd)
        XCTAssertEqual(toBackingEnd ?? 0, 1.3, accuracy: 0.01)
    }

    func testUpdatePlaybackUsesExtrapolatedPositionWithinDeadband() {
        let state = makeIsolatedState(separateBackingVocalSweep: true)

        let lines = [
            LyricLine(id: 0, timestamp: 10.0, duration: 5.0, text: "First"),
            LyricLine(id: 1, timestamp: 12.02, duration: 3.0, text: "Second"),
        ]
        state.setTrack(
            TrackInfo(id: "t1", title: "Song", artist: "Artist", album: "Album", duration: 180, artworkURL: nil),
            lyrics: lines
        )

        let t0 = PlaybackClock.now()
        state.updatePlayback(isPlaying: true, position: 12.0, playbackRate: 1.0, sampledAt: t0)
        XCTAssertEqual(state.activeLine?.id, 0)

        // 50ms later, extrapolated position is ~12.05 (past 12.02), while reported poll position
        // is 11.99 (within 0.075s deadband of ~12.05, so keepsClock == true).
        let t1 = t0.addingTimeInterval(0.05)
        state.updatePlayback(isPlaying: true, position: 11.99, playbackRate: 1.0, sampledAt: t1)
        XCTAssertEqual(state.activeLine?.id, 1)
    }

    func testLineZeroInlineBackingIdDoesNotCollideWithSentinelMinusOne() {
        let line = LyricLine(id: 0, timestamp: 5.0, duration: 3.0, text: "Hello (echo)")
        let split = VocalRoleClassifier.splitInlineBacking(from: line, nextTimestamp: 8.0)
        XCTAssertNotNil(split)
        XCTAssertEqual(split?.backing.first?.id, -101)
        XCTAssertNotEqual(split?.backing.first?.id, -1)
    }

    func testClassifyLinesDoesNotMisclassifyMinorTailOverlapLeadLineAsBacking() {
        let lines = [
            LyricLine(id: 0, timestamp: 10.0, duration: 4.0, text: "First longer lead line here"),
            // Overlaps first line's tail by 0.25s (13.75..14.0), but extends 2.75s past it.
            LyricLine(id: 1, timestamp: 13.75, duration: 3.0, text: "Next lead line"),
        ]
        let classified = VocalRoleClassifier.classifyLines(lines)
        XCTAssertEqual(classified.map(\.effectiveVocalRole), [.lead, .lead])
    }

    func testSplitInlineBackingCollapsesSpacesAndPreservesNestedParens() {
        let words = [
            WordTimestamp(timestamp: 10.0, duration: 0.4, text: "Stay "),
            WordTimestamp(timestamp: 10.4, duration: 0.6, text: "(oh "),
            WordTimestamp(timestamp: 11.0, duration: 0.6, text: "(yeah))"),
            WordTimestamp(timestamp: 11.6, duration: 0.4, text: " with "),
            WordTimestamp(timestamp: 12.0, duration: 0.4, text: "me"),
        ]
        let line = LyricLine(
            id: 1,
            timestamp: 10.0,
            duration: 2.4,
            text: "Stay (oh (yeah)) with me",
            words: words
        )
        let split = VocalRoleClassifier.splitInlineBacking(from: line, nextTimestamp: 13.0)
        XCTAssertNotNil(split)
        guard let split else { return }

        XCTAssertEqual(split.lead.text, "Stay with me")
        XCTAssertEqual(split.lead.words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines), "Stay with me")
        XCTAssertEqual(split.backing.first?.text, "oh (yeah)")
        XCTAssertEqual(split.backing.first?.words.map(\.text).joined(), "oh (yeah)")
    }

    func testOverdueNextLineTransitionIntervalReturnsMinimumDelay() {
        let state = makeIsolatedState(separateBackingVocalSweep: false)

        let lines = [
            LyricLine(id: 0, timestamp: 10.0, duration: 2.0, text: "First"),
            LyricLine(id: 1, timestamp: 12.0, duration: 2.0, text: "Second"),
        ]
        state.setTrack(
            TrackInfo(id: "t1", title: "Song", artist: "Artist", album: "Album", duration: 180, artworkURL: nil),
            lyrics: lines
        )

        // Anchor at 11.0s, then advance clock past 12.0s without another poll.
        let pastAnchor = PlaybackClock.now().addingTimeInterval(-1.5)
        state.updatePlayback(isPlaying: true, position: 11.0, playbackRate: 1.0, sampledAt: pastAnchor)
        XCTAssertEqual(state.nextLineTransitionInterval(), 0.02)
    }

    // MARK: - Review Fixes Regression Tests

    func testSameStartHarmoniesClassifyIndependentlyOfSourceOrderAndKeepAmbiguousTiesAsLead() {
        let leadFirst = [
            LyricLine(id: 0, timestamp: 10.0, duration: 4.0, text: "Main long lead phrase"),
            LyricLine(id: 1, timestamp: 10.0, duration: 1.0, text: "Yeah"),
        ]
        let backingFirst = [
            LyricLine(id: 0, timestamp: 10.0, duration: 1.0, text: "Yeah"),
            LyricLine(id: 1, timestamp: 10.0, duration: 4.0, text: "Main long lead phrase"),
        ]

        let c1 = VocalRoleClassifier.classifyLines(leadFirst)
        let c2 = VocalRoleClassifier.classifyLines(backingFirst)
        XCTAssertEqual(c1[0].effectiveVocalRole, .lead)
        XCTAssertEqual(c1[1].effectiveVocalRole, .backing)
        XCTAssertEqual(c2[0].effectiveVocalRole, .backing)
        XCTAssertEqual(c2[1].effectiveVocalRole, .lead)

        // Ambiguous ties remain .lead rather than guessing.
        let tied = [
            LyricLine(id: 0, timestamp: 10.0, duration: 2.0, text: "Line one"),
            LyricLine(id: 1, timestamp: 10.0, duration: 2.0, text: "Line two"),
        ]
        let cTied = VocalRoleClassifier.classifyLines(tied)
        XCTAssertEqual(cTied.map(\.effectiveVocalRole), [.lead, .lead])
    }

    func testLRCParserKeepsFirstListedTagAsWordTimingAnchor() {
        let lrc = "[00:20.00][00:10.00]<00:20.50>Go<00:21.00>"
        let parsed = LRCParser.parse(lrc)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].timestamp, 10.0, accuracy: 0.01)
        XCTAssertEqual(parsed[0].words.first?.timestamp ?? -1, 10.5, accuracy: 0.01)
        XCTAssertEqual(parsed[1].timestamp, 20.0, accuracy: 0.01)
        XCTAssertEqual(parsed[1].words.first?.timestamp ?? -1, 20.5, accuracy: 0.01)
    }

    func testLyricTimingSessionRemapsParentLineIdOnExportAndClearsOrphanedLinks() {
        let source = [
            LyricLine(id: 10, timestamp: 5.0, duration: 2.0, text: "Lead", vocalRole: .lead),
            LyricLine(id: 20, timestamp: 5.5, duration: 1.0, text: "(Ooh)", vocalRole: .backing, parentLineId: 10),
        ]
        var session = LyricTimingSession(lines: source)
        let exported = session.buildLyricLines()
        XCTAssertEqual(exported.count, 2)
        XCTAssertEqual(exported[0].id, 0)
        XCTAssertEqual(exported[1].parentLineId, 0)

        // Removing parent clears orphaned parentLineId.
        session.lines.removeFirst()
        let orphanExported = session.buildLyricLines()
        XCTAssertEqual(orphanExported.count, 1)
        XCTAssertNil(orphanExported[0].parentLineId)
    }

    func testBackingSweepUsesUnadvancedTimeAndPreservesBackingAcrossRomanizationAndTranslation() {
        let state = makeIsolatedState(separateBackingVocalSweep: true)

        state.romanizeKorean = true
        state.lineTransitionStyle = .subtle
        state.lineTransitionDuration = 0.28
        state.lineTransitionStartsEarly = true
        let track = TrackInfo(id: "t-ko", title: "Track", artist: "Artist", album: "Album", duration: 120, artworkURL: nil)
        let lines = [
            LyricLine(
                id: 0,
                timestamp: 10.0,
                duration: 2.0,
                text: "사랑해 (oh)",
                words: [
                    WordTimestamp(timestamp: 10.0, duration: 0.8, text: "사랑해 "),
                    WordTimestamp(timestamp: 10.8, duration: 0.2, text: "(oh)"),
                ]
            ),
            LyricLine(id: 1, timestamp: 12.0, duration: 2.0, text: "다음"),
        ]
        state.setTrack(track, lyrics: lines)

        // Position 10.92s (with ~0.02-0.06s output latency, displayPos ~10.86-10.90) keeps
        // short backing cue [10.8, 11.0] active even when 280ms lead (11.20 > 11.0) would expire it.
        state.updatePlayback(isPlaying: true, position: 10.92, playbackRate: 1.0)
        XCTAssertEqual(state.activeBackingText, "oh")
        XCTAssertEqual(state.activeBackingLine?.words.first?.timestamp ?? -1, 10.85, accuracy: 0.01)

        // Translation that drops parentheses still preserves the backing slot from source.
        state.translateLyrics = true
        state.setTranslatedLines([
            LyricLine(id: 0, timestamp: 10.0, duration: 2.0, text: "I love you"),
            LyricLine(id: 1, timestamp: 12.0, duration: 2.0, text: "Next"),
        ])
        state.updatePlayback(isPlaying: true, position: 10.92, playbackRate: 1.0)
        XCTAssertEqual(state.currentText, "I love you")
        XCTAssertEqual(state.activeBackingText, "oh")
    }

    func testYRCParserStripsMultipleLeadingAndTrailingWhitespaceTokens() {
        let yrc = "[1000,2000](1000,100,0) (1100,100,0)  (1200,500,0)Hello (1700,100,0) (1800,100,0) "
        let lines = YRCParser.parse(yrc)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].text, "Hello")
        XCTAssertEqual(lines[0].words.map(\.text), ["Hello"])
    }

    func testClassifyLinesSelectsDeterministicSameStartLead() {
        let shortLead = LyricLine(id: 0, timestamp: 10.0, duration: 2.0, text: "Short", vocalRole: .lead)
        let longLead = LyricLine(id: 1, timestamp: 10.0, duration: 5.0, text: "Longer lead line", vocalRole: .lead)
        let overlapLine = LyricLine(id: 2, timestamp: 13.0, duration: 1.0, text: "echo")

        let forward = VocalRoleClassifier.classifyLines([shortLead, longLead, overlapLine])
        let reversed = VocalRoleClassifier.classifyLines([longLead, shortLead, overlapLine])
        XCTAssertEqual(forward[2].effectiveVocalRole, .backing)
        XCTAssertEqual(reversed[2].effectiveVocalRole, .backing)
    }

    func testProjectDisplayTracksSkipsStaleTranslationAndPreservesDirectBackingTranslation() {
        let state = makeIsolatedState(separateBackingVocalSweep: true)

        let track = TrackInfo(id: "t-stale", title: "Song", artist: "Artist", album: "Album", duration: 60, artworkURL: nil)
        let lines = [
            LyricLine(id: 0, timestamp: 10.0, duration: 3.0, text: "Original lead", vocalRole: .lead),
            LyricLine(id: 1, timestamp: 10.5, duration: 1.5, text: "(backing)", vocalRole: .backing, parentLineId: 0),
        ]
        state.setTrack(track, lyrics: lines)
        state.translateLyrics = true
        state.setTranslatedLines([
            LyricLine(id: 0, timestamp: 10.0, duration: 3.0, text: "Translated lead (parent echo)"),
            LyricLine(id: 1, timestamp: 10.5, duration: 1.5, text: "(translated echo)", vocalRole: .backing, parentLineId: 0),
        ])
        state.updatePlayback(isPlaying: true, position: 10.8, playbackRate: 1.0)
        XCTAssertEqual(state.activeBackingText, "(translated echo)")
    }

    func testAudioSyncedLyricsRecordRemappedUpdatesVocalRoleAndParentLineId() {
        let oldLines = [
            LyricLine(id: 0, timestamp: 10.0, duration: 2.0, text: "(oh)", vocalRole: .lead),
        ]
        let newLines = [
            LyricLine(id: 0, timestamp: 10.0, duration: 2.0, text: "(oh)", vocalRole: .backing, parentLineId: 99),
        ]
        let record = AudioSyncedLyricsRecord(
            trackId: "t-remap",
            engine: .lyricsAlignment,
            syncedAt: Date(),
            medianOffset: 0,
            alignedLineCount: 1,
            alignedLineIDs: [0],
            sourceLineCount: 1,
            lines: oldLines
        )
        let remapped = record.remapped(to: newLines)
        XCTAssertEqual(remapped.lines.first?.vocalRole, .backing)
        XCTAssertEqual(remapped.lines.first?.parentLineId, 99)
    }

    func testSplitInlineBackingFallsBackToProportionalTimingWhenBackingWordsCollapsed() {
        // Simulates a cached audio-synced line where the last lead word stretched across
        // the backing vocal and trailing inline backing tokens were crushed against the next line.
        let words = [
            WordTimestamp(timestamp: 99.77, duration: 0.08, text: "I'm "),
            WordTimestamp(timestamp: 99.89, duration: 0.34, text: "better "),
            WordTimestamp(timestamp: 100.25, duration: 0.22, text: "off "),
            WordTimestamp(timestamp: 100.55, duration: 1.28, text: "alone "),
            WordTimestamp(timestamp: 101.83, duration: 0.02, text: "(I'm "),
            WordTimestamp(timestamp: 101.85, duration: 0.0, text: "better "),
            WordTimestamp(timestamp: 101.85, duration: 0.0, text: "off "),
            WordTimestamp(timestamp: 101.85, duration: 0.0, text: "alone)"),
        ]
        let line = LyricLine(
            id: 39,
            timestamp: 99.77,
            duration: 2.08,
            text: "I'm better off alone (I'm better off alone)",
            words: words
        )

        let split = VocalRoleClassifier.splitInlineBacking(from: line, nextTimestamp: 101.85)
        XCTAssertNotNil(split)
        guard let split else { return }

        XCTAssertEqual(split.lead.text, "I'm better off alone")
        XCTAssertEqual(
            split.lead.words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines),
            split.lead.text
        )
        XCTAssertEqual(split.backing.count, 1)

        let backing = split.backing[0]
        XCTAssertEqual(backing.text, "I'm better off alone")
        // Must fall back to proportional timing (~100.78s, dur ~1.07s) rather than 101.83s / 0.2s.
        XCTAssertLessThan(backing.timestamp, 101.2)
        XCTAssertGreaterThan(backing.duration ?? 0, 0.8)
    }

    func testSplitInlineBackingRejectsCompressedTailSliverAndNeverBleedsPastLineEnd() {
        // Simulates a line where 4 backing words were squeezed into 0.16s at the very end
        // of a 1.14s line (no 0s words, but compressed <40% of proportional duration).
        let words = [
            WordTimestamp(timestamp: 102.28, duration: 0.12, text: "I'm "),
            WordTimestamp(timestamp: 102.48, duration: 0.28, text: "better "),
            WordTimestamp(timestamp: 102.80, duration: 0.26, text: "off "),
            WordTimestamp(timestamp: 103.12, duration: 0.14, text: "alone "),
            WordTimestamp(timestamp: 103.26, duration: 0.05, text: "(I'm "),
            WordTimestamp(timestamp: 103.31, duration: 0.05, text: "better "),
            WordTimestamp(timestamp: 103.36, duration: 0.05, text: "off "),
            WordTimestamp(timestamp: 103.41, duration: 0.01, text: "alone)"),
        ]
        let line = LyricLine(
            id: 39,
            timestamp: 102.28,
            duration: 1.14,
            text: "I'm better off alone (I'm better off alone)",
            words: words
        )

        let split = VocalRoleClassifier.splitInlineBacking(from: line, nextTimestamp: 103.42)
        XCTAssertNotNil(split)
        guard let split else { return }

        let backing = split.backing[0]
        // Must fall back to proportional timing (~102.84..103.42) and never bleed past 103.42.
        XCTAssertLessThan(backing.timestamp, 103.0)
        XCTAssertLessThanOrEqual(backing.timestamp + (backing.duration ?? 0), 103.421)
    }
}
