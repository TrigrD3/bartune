@testable import BarTune
import XCTest

final class LyricsForcedAlignerTests: XCTestCase {
    private let vocabSize = 31
    private let ka = [14, 4] // "k", "a"

    /// Log-probs where each listed frame strongly favours one token and every other frame favours blank.
    private func emissions(frames: Int, peaks: [Int: Int]) -> [Float] {
        var values = [Float](repeating: -10, count: frames * vocabSize)
        for frame in 0..<frames {
            let token = peaks[frame] ?? CTCForcedAlignment.blank
            values[frame * vocabSize + token] = -0.01
        }
        return values
    }

    func testViterbiPlacesEachTokenOnItsPeakFrames() {
        let logProbs = emissions(frames: 20, peaks: [5: 14, 6: 14, 7: 4, 12: 14, 13: 4])
        let spans = CTCForcedAlignment.align(logProbs: logProbs, vocabSize: vocabSize, tokens: ka + ka)

        XCTAssertEqual(spans?.map(\.firstFrame), [5, 7, 12, 13])
        XCTAssertEqual(spans?.map(\.lastFrame), [6, 7, 12, 13])
    }

    func testViterbiSeparatesRepeatedTokensWithABlank() {
        // "aa" needs a blank between the two a's, so they land on frames 3 and 5.
        let logProbs = emissions(frames: 8, peaks: [3: 4, 5: 4])
        let spans = CTCForcedAlignment.align(logProbs: logProbs, vocabSize: vocabSize, tokens: [4, 4])
        XCTAssertEqual(spans?.map(\.firstFrame), [3, 5])
    }

    func testViterbiKeepsTokensInsideTheirAllowedFrames() {
        // The "ka" peak at frames 2-3 is outside the allowed range, so the later, weaker one wins.
        var logProbs = emissions(frames: 20, peaks: [2: 14, 3: 4])
        logProbs[14 * vocabSize + 14] = -2
        logProbs[15 * vocabSize + 4] = -2
        let spans = CTCForcedAlignment.align(
            logProbs: logProbs, vocabSize: vocabSize, tokens: ka, allowedFrames: [10...19, 10...19]
        )
        XCTAssertEqual(spans?.map(\.firstFrame), [14, 15])
    }

    func testViterbiReturnsNilWhenTokensCannotFit() {
        let logProbs = emissions(frames: 2, peaks: [:])
        XCTAssertNil(CTCForcedAlignment.align(logProbs: logProbs, vocabSize: vocabSize, tokens: [4, 4]))
        XCTAssertNil(CTCForcedAlignment.align(
            logProbs: emissions(frames: 10, peaks: [:]), vocabSize: vocabSize, tokens: ka, allowedFrames: [8...9, 0...1]
        ))
    }

    func testViterbiWildcardAbsorbsAdLibsBetweenLeadingAndTrailingLines() throws {
        let vocab = ForcedAlignmentText.vocabulary
        let k = try XCTUnwrap(vocab["k"])
        let a = try XCTUnwrap(vocab["a"])
        let t = try XCTUnwrap(vocab["t"])
        let o = try XCTUnwrap(vocab["o"])
        let h = try XCTUnwrap(vocab["h"])
        let y = try XCTUnwrap(vocab["y"])

        // Leading "k o h" (0..2), line 0 "ka" (5..6), inter-line "o h a" (9..11),
        // line 1 "ta" (15..16), trailing "y a h" (19..21).
        let logProbs = emissions(frames: 24, peaks: [
            0: k, 1: o, 2: h,
            5: k, 6: a,
            9: o, 10: h, 11: a,
            15: t, 16: a,
            19: y, 20: a, 21: h,
        ])
        let spans = CTCForcedAlignment.align(
            logProbs: logProbs,
            vocabSize: vocabSize,
            tokens: [k, a, t, a],
            wildcardPositions: [0, 2, 4]
        )

        XCTAssertEqual(spans?.map(\.firstFrame), [5, 6, 15, 16])
        XCTAssertEqual(spans?.map(\.lastFrame), [5, 6, 15, 16])
        for span in try XCTUnwrap(spans) {
            XCTAssertEqual(span.logProbability, -0.01, accuracy: 0.001)
        }
    }

    func testViterbiWildcardSkipsCleanlyForBackToBackLinesAndPreservesHeldVowels() throws {
        let vocab = ForcedAlignmentText.vocabulary
        let k = try XCTUnwrap(vocab["k"])
        let a = try XCTUnwrap(vocab["a"])
        let t = try XCTUnwrap(vocab["t"])

        // Immediate back-to-back transition across line boundary (no blank or ad-lib frames).
        let immediate = emissions(frames: 10, peaks: [3: k, 4: a, 5: t, 6: a])
        let immediateSpans = CTCForcedAlignment.align(
            logProbs: immediate,
            vocabSize: vocabSize,
            tokens: [k, a, t, a],
            wildcardPositions: [0, 2, 4]
        )
        XCTAssertEqual(immediateSpans?.map(\.firstFrame), [3, 4, 5, 6])
        XCTAssertEqual(immediateSpans?.map(\.lastFrame), [3, 4, 5, 6])

        // Held vowel at the end of line 0 stays on the lyric token instead of exiting to wildcard.
        let held = emissions(frames: 12, peaks: [2: k, 3: a, 4: a, 5: a, 8: t, 9: a])
        let heldSpans = CTCForcedAlignment.align(
            logProbs: held,
            vocabSize: vocabSize,
            tokens: [k, a, t, a],
            wildcardPositions: [0, 2, 4]
        )
        XCTAssertEqual(heldSpans?.map(\.firstFrame), [2, 3, 8, 9])
        XCTAssertEqual(heldSpans?.map(\.lastFrame), [2, 5, 8, 9])
    }

    func testEngineWildcardAbsorbsAdLibBetweenLinesWithoutStretchingWords() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let k = try XCTUnwrap(vocab["k"])
        let a = try XCTUnwrap(vocab["a"])
        let t = try XCTUnwrap(vocab["t"])
        let o = try XCTUnwrap(vocab["o"])
        let h = try XCTUnwrap(vocab["h"])
        let y = try XCTUnwrap(vocab["y"])

        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // Track time t = (frame - 600) * 0.02 s.
        // Leading ad-lib "k o h" at 4.00..4.06 s (frames 800..802),
        // Line 0 "ka" at 5.00..5.04 s (frames 850..851),
        // Inter-line ad-lib "o h a t" at 5.50..5.66 s (frames 875..882),
        // Line 1 "ta" at 7.00..7.04 s (frames 950..951),
        // Trailing ad-lib "y a h" at 8.00..8.06 s (frames 1000..1002).
        let peaks: [Int: Int] = [
            800: k, 801: o, 802: h,
            850: k, 851: a,
            875: o, 876: h, 877: o, 878: h, 879: a, 880: o, 881: h, 882: t,
            950: t, 951: a,
            1000: y, 1001: a, 1002: h,
        ]
        model.peaksForCall = [peaks]
        let lines = [
            LyricLine(id: 0, timestamp: 5.0, text: "ka"),
            LyricLine(id: 1, timestamp: 7.0, text: "ta"),
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model)

        let words = try await aligner.transcribe(chunk(start: 0, isFinal: true))

        XCTAssertEqual(words.map(\.sourceLineId), [0, 1])
        let first = try XCTUnwrap(words.first)
        let second = try XCTUnwrap(words.last)
        XCTAssertEqual(first.startTime, 5.0, accuracy: 0.01)
        XCTAssertEqual(first.duration, 0.04, accuracy: 0.01)
        XCTAssertEqual(second.startTime, 7.0, accuracy: 0.01)
        XCTAssertEqual(second.duration, 0.04, accuracy: 0.01)
        XCTAssertEqual(aligner.confidentLineIDs, [0, 1])
    }

    func testEngineAlignsBackToBackLinesWithoutAdLibsWhenWildcardsAreEnabled() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let k = try XCTUnwrap(vocab["k"])
        let a = try XCTUnwrap(vocab["a"])
        let t = try XCTUnwrap(vocab["t"])
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // Line 0 "ka" at 5.00..5.04 s (850..851), immediately followed by line 1 "ta" at 5.04..5.08 s (852..853).
        model.peaksForCall = [[850: k, 851: a, 852: t, 853: a]]
        let lines = [
            LyricLine(id: 0, timestamp: 5.0, text: "ka"),
            LyricLine(id: 1, timestamp: 5.04, text: "ta"),
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model)

        let words = try await aligner.transcribe(chunk(start: 0, isFinal: true))

        XCTAssertEqual(words.map(\.sourceLineId), [0, 1])
        XCTAssertEqual(words.first?.startTime ?? 0, 5.0, accuracy: 0.01)
        XCTAssertEqual(words.first?.duration ?? 0, 0.04, accuracy: 0.01)
        XCTAssertEqual(words.last?.startTime ?? 0, 5.04, accuracy: 0.01)
        XCTAssertEqual(words.last?.duration ?? 0, 0.04, accuracy: 0.01)
        XCTAssertEqual(aligner.confidentLineIDs, [0, 1])
    }

    func testEngineWildcardAbsorbsAStrippedBackingVocalInsideALine() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let k = try XCTUnwrap(vocab["k"])
        let a = try XCTUnwrap(vocab["a"])
        let t = try XCTUnwrap(vocab["t"])
        let o = try XCTUnwrap(vocab["o"])
        let h = try XCTUnwrap(vocab["h"])
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // "ka" at 5.00 s (850..851), the stripped "(ooh)" sung as "o h o h" (853..856), "ta" at 5.20 s (860..861).
        model.peaksForCall = [[850: k, 851: a, 853: o, 854: h, 855: o, 856: h, 860: t, 861: a]]
        let aligner = LyricsForcedAligner(lines: [LyricLine(id: 0, timestamp: 5.0, text: "ka (ooh) ta")], model: model)

        let words = try await aligner.transcribe(chunk(start: 0, isFinal: true))

        XCTAssertEqual(words.map(\.text), ["ka", "ta"])
        XCTAssertEqual(words.first?.startTime ?? 0, 5.0, accuracy: 0.01)
        XCTAssertEqual(words.first?.duration ?? 0, 0.04, accuracy: 0.01)
        XCTAssertEqual(words.last?.startTime ?? 0, 5.2, accuracy: 0.01)
        XCTAssertEqual(words.last?.duration ?? 0, 0.04, accuracy: 0.01)
    }

    func testRomanizedWordsKeepLyricTokensAndDropUnreadableOnes() {
        let words = ForcedAlignmentText.words(for: "駄目駄目", script: .japanese)
        XCTAssertEqual(words.map(\.display).joined(), "駄目駄目")
        XCTAssertEqual(words.map(\.reading).joined(), "damedame")

        XCTAssertEqual(ForcedAlignmentText.words(for: "Darling, BABY!", script: .latin).map(\.reading), ["darling", "baby"])
        XCTAssertEqual(ForcedAlignmentText.words(for: "Darling, BABY!", script: .latin).map(\.display), ["Darling,", "BABY!"])
        XCTAssertTrue(ForcedAlignmentText.words(for: "♪ …", script: .latin).isEmpty)
    }

    func testJapaneseAlignmentReadingsMapParticlesWoAndHeButKeepNonParticleHe() {
        XCTAssertEqual(ForcedAlignmentText.words(for: "空へ", script: .japanese).map(\.reading), ["sora", "e"])
        XCTAssertEqual(
            ForcedAlignmentText.words(for: "君を愛してる", script: .japanese).map(\.reading),
            ["kimi", "o", "aishi", "teru"]
        )
        XCTAssertEqual(ForcedAlignmentText.words(for: "海へ行く", script: .japanese).map(\.reading), ["umi", "e", "iku"])
        XCTAssertEqual(ForcedAlignmentText.words(for: "部屋へ", script: .japanese).map(\.reading), ["heya", "e"])
        XCTAssertEqual(ForcedAlignmentText.words(for: "平和を", script: .japanese).map(\.reading), ["heiwa", "o"])
    }

    func testLatinReadingsExpandNumbersSymbolsAndElisionsWithoutChangingDisplay() {
        let examples = [
            ("& 100% +", ["and", "onehundredpercent", "plus"]),
            (
                "24/7, 1776 1999 2000 2009 2010 2099",
                ["twentyfourseven", "seventeenseventysix", "nineteenninetynine", "twothousand", "twothousandnine", "twentyten", "twentyninetynine"]
            ),
            ("1st 2nd 3rd 4th 21st 100th", ["first", "second", "third", "fourth", "twentyfirst", "onehundredth"]),
            ("0 42 875 9999", ["zero", "fortytwo", "eighthundredseventyfive", "ninethousandninehundredninetynine"]),
            ("'bout ’cause 'cuz ‘til ’em 'round I'm", ["about", "cause", "cause", "until", "them", "around", "i'm"]),
        ]
        for (text, readings) in examples {
            let words = ForcedAlignmentText.words(for: text, script: .latin)
            XCTAssertEqual(words.map(\.reading), readings, text)
            XCTAssertEqual(words.map(\.display).joined(separator: " "), text)
        }
    }

    func testLatinReadingsExpandGroupedThousandsAsCardinalsWithoutChangingDisplay() {
        let examples = [
            ("1,000 miles", ["onethousand", "miles"]),
            ("2,500", ["twothousandfivehundred"]),
            ("10,000 1,000,000", ["tenthousand", "onemillion"]),
            ("1,776 2,010", ["onethousandsevenhundredseventysix", "twothousandten"]),
        ]
        for (text, readings) in examples {
            let words = ForcedAlignmentText.words(for: text, script: .latin)
            XCTAssertEqual(words.map(\.reading), readings, text)
            XCTAssertEqual(words.map(\.display).joined(separator: " "), text)
        }
    }

    func testOnlyLeadLyricsAreForcedWhenParenthesesContainBackingVocals() {
        let lead = ForcedAlignmentText.words(for: "(ooh) I'm on (yeah (oh) yeah) my way!", script: .latin)
        XCTAssertEqual(lead.map(\.display), ["I'm", "on", "my", "way!"])
        let parenthesized = ForcedAlignmentText.words(for: "(Ooh yeah) (oh!)", script: .latin)
        XCTAssertEqual(parenthesized.map(\.display), ["(Ooh", "yeah)", "(oh!)"])
        XCTAssertEqual(parenthesized.map(\.reading), ["ooh", "yeah", "oh"])
        XCTAssertEqual(ForcedAlignmentText.words(for: "sing (out", script: .latin).map(\.reading), ["sing", "out"])
    }

    func testRepeatedLeadEchoParentheticalsStayInForcedWordsWhileAdLibsStayStripped() {
        let fullEcho = ForcedAlignmentText.words(for: "I'm better off alone (I'm better off alone)", script: .latin)
        XCTAssertEqual(
            fullEcho.map(\.display),
            ["I'm", "better", "off", "alone", "(I'm", "better", "off", "alone)"]
        )

        let partialEcho = ForcedAlignmentText.words(for: "You could have the mountains, ah (have the mountains)", script: .latin)
        XCTAssertEqual(
            partialEcho.map(\.display),
            ["You", "could", "have", "the", "mountains,", "ah", "(have", "the", "mountains)"]
        )

        // Short ad-libs and unrelated backing vocals still stay stripped.
        let adLib = ForcedAlignmentText.words(for: "My heart is cold enough, ah (oh)", script: .latin)
        XCTAssertEqual(adLib.map(\.display), ["My", "heart", "is", "cold", "enough,", "ah"])

        let unrelated = ForcedAlignmentText.words(for: "No (I owe, I owe)", script: .latin)
        XCTAssertEqual(unrelated.map(\.display), ["No"])
    }

    func testAlignerMatchesLeadInsteadOfEchoAndLocksEvenWhenEchoIsWeak() async throws {
        // Simulates a call-and-response line where the lead vocal is sung at 10.0s and the
        // repeated backing echo at 11.2s is slightly louder (higher logProb / same tokens).
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let lines = [
            LyricLine(id: 0, timestamp: 10.0, text: "ka fi (ka fi)"),
            LyricLine(id: 1, timestamp: 14.0, text: "mu"),
        ]
        let ka = ForcedAlignmentText.words(for: "ka", script: .latin)[0].tokenIDs
        let fi = ForcedAlignmentText.words(for: "fi", script: .latin)[0].tokenIDs
        let mu = ForcedAlignmentText.words(for: "mu", script: .latin)[0].tokenIDs

        // Single 24s window covering t = 0..24s (1 frame = 20ms).
        // Lead "ka fi" at 10.00s (frames 500..503), echo "(ka fi)" at 11.20s (frames 560..563), next "mu" at 14.00s (frame 700).
        model.peaksForCall = [[
            500: ka[0], 501: ka[1], 502: fi[0], 503: fi[1],
            560: ka[0], 561: ka[1], 562: fi[0], 563: fi[1],
            700: mu[0], 701: mu[1],
        ]]
        model.weakFrames = [500, 501, 502, 503] // Lead slightly quieter than echo, yet still clear (> 0.15)
        model.weakLogProbability = -0.35

        let fullChunk = AudioSyncManager.AudioChunkRequest(
            samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: true
        )
        let aligner = LyricsForcedAligner(lines: lines, model: model)
        let words = try await aligner.transcribe(fullChunk)

        let line0Words = words.filter { $0.sourceLineId == 0 }
        XCTAssertEqual(line0Words.count, 4)
        guard line0Words.count == 4 else { return }
        // Lead must stay on the 10.0s vocal instead of latching onto the 11.2s echo.
        XCTAssertEqual(line0Words[0].startTime, 10.0, accuracy: 0.1)
        XCTAssertEqual(line0Words[2].startTime, 11.2, accuracy: 0.1)
        XCTAssertTrue(aligner.confidentLineIDs.contains(0))

        // When the echo is absent/silent in the center mix, lead still aligns at 10.0s and locks.
        let silentEchoModel = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        silentEchoModel.peaksForCall = [[
            500: ka[0], 501: ka[1], 502: fi[0], 503: fi[1],
            700: mu[0], 701: mu[1],
        ]]
        let silentEchoAligner = LyricsForcedAligner(lines: lines, model: silentEchoModel)
        let leadOnlyWords = try await silentEchoAligner.transcribe(fullChunk)
        let silentLine0 = leadOnlyWords.filter { $0.sourceLineId == 0 }
        XCTAssertEqual(silentLine0.count, 2)
        XCTAssertEqual(silentLine0.first?.startTime ?? 0, 10.0, accuracy: 0.1)
        XCTAssertTrue(silentEchoAligner.confidentLineIDs.contains(0))
    }

    func testOnlyStrippedBackingVocalsMarkAGapInsideALine() {
        let backing = ForcedAlignmentText.words(for: "(ooh) I'm on (yeah (oh) yeah) my way!", script: .latin)
        XCTAssertEqual(backing.map(\.followsBackingVocal), [false, false, true, false])
        let punctuation = ForcedAlignmentText.words(for: "hello - world", script: .latin)
        XCTAssertEqual(punctuation.map(\.display), ["hello", "world"])
        XCTAssertEqual(punctuation.map(\.followsBackingVocal), [false, false])
        XCTAssertEqual(ForcedAlignmentText.words(for: "駄目、駄目", script: .japanese).map(\.followsBackingVocal), [false, false])
    }

    func testEnglishWordsAreNormalizedInRomanizedLyrics() {
        for script in [ForcedAlignmentText.Script.japanese, .korean, .chinese] {
            let words = ForcedAlignmentText.words(for: "1999 '& 'bout", script: script)
            XCTAssertEqual(words.map(\.reading), ["nineteenninetynine", "'and", "about"])
        }
    }

    func testEngineSkipsStructuralRowsAndReturnsTheirNeighborsOriginalIDs() async throws {
        for tag in ["[Verse 1]", "[Intro: Singer]", "[Bridge]", "[Outro]", "[Instrumental]", "[Chorus x2]", "[Guitar Solo]"] {
            XCTAssertTrue(ForcedAlignmentText.words(for: tag, script: .latin).isEmpty, tag)
        }
        XCTAssertEqual(ForcedAlignmentText.words(for: "[ooh]", script: .latin).map(\.reading), ["ooh"])
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // Window starts at -12 s, giving two lead words at 5 s and 7 s.
        model.peaksForCall = [[850: 14, 851: 4, 950: 14, 951: 4]]
        let lines = [
            LyricLine(id: 2, timestamp: 3, text: "[Pre-Chorus]"),
            LyricLine(id: 7, timestamp: 5, text: "ka (yeah)"),
            LyricLine(id: 17, timestamp: 6, text: "(x2)"),
            LyricLine(id: 23, timestamp: 7, text: "(ka)"),
            LyricLine(id: 24, timestamp: 8, text: "(2x)"),
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model)

        let words = try await aligner.transcribe(chunk(start: 0, isFinal: true))

        XCTAssertEqual(words.map(\.text), ["ka", "(ka)"])
        XCTAssertEqual(words.map(\.sourceLineId), [7, 23])
        XCTAssertEqual(aligner.attemptedLineIDs, [7, 23])
        XCTAssertEqual(aligner.confidentLineIDs, [7, 23])
    }

    func testWordTimingPriorsPreferTheNearbyPeaksAfterShifting() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let lines = [
            LyricLine(id: 1, timestamp: 1, text: "prior anchor"),
            LyricLine(id: 2, timestamp: 4, text: "ka (ooh) ta", words: [
                WordTimestamp(timestamp: 4, duration: 0.2, text: "ka "),
                WordTimestamp(timestamp: 5, duration: 0.1, text: "(ooh) "),
                WordTimestamp(timestamp: 6, text: "ta"),
            ]),
        ]
        // Anchor moves the word priors +2 s. Strong 4 s and 6 s decoys remain in the raw window.
        model.peaksForCall = [[800: 14, 801: 4, 900: 14, 901: 4, 910: 10, 911: 4, 1000: 10, 1001: 4]]
        model.weakFrames = [900, 901, 1000, 1001]
        model.weakLogProbability = -1
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: [1: 3...3.4])

        let words = try await aligner.transcribe(chunk(start: 0, isFinal: true))

        XCTAssertEqual(words.map(\.text), ["ka", "ta"])
        XCTAssertEqual(words.first?.startTime ?? 0, 6, accuracy: 0.01)
        XCTAssertEqual(words.last?.startTime ?? 0, 8, accuracy: 0.01)
    }

    func testLeadAndSymbolOnlyWordsReachTheDisplayedLineAtTheirSungTimes() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // "ka" at 5 s, "and" at 5.8 s, and "ta" immediately after "and" at 5.86 s.
        model.peaksForCall = [[850: 14, 851: 4, 890: 4, 891: 7, 892: 16, 893: 10, 894: 4]]
        let line = LyricLine(id: 15, timestamp: 5, text: "(ka ooh yeah nah hey uh ah uh) ka & (ooh) ta (ta)")
        let aligner = LyricsForcedAligner(lines: [line], model: model)

        let heard = try await aligner.transcribe(chunk(start: 0, isFinal: true))
        XCTAssertEqual(heard.map(\.text), ["ka", "&", "ta"])
        XCTAssertEqual(aligner.confidentLineIDs, [15])

        let result = LyricsAudioAligner.align(lines: [line], recognizedWords: heard, regroupsCJKWords: false)
        let aligned = try XCTUnwrap(result.lines.first)
        XCTAssertEqual(result.matchedLineIDs, [15])
        XCTAssertEqual(result.matchedWordCount, 3)
        XCTAssertEqual(aligned.words.map(\.text).joined(), line.text)
        for (text, onset) in [("ka ", 5.0), ("& ", 5.8), ("ta ", 5.86)] {
            let word = try XCTUnwrap(aligned.words.last { $0.text == text })
            XCTAssertEqual(word.timestamp, onset, accuracy: 0.01)
        }
        let overlap = try XCTUnwrap(aligned.words.first { $0.text == "(ooh) " })
        XCTAssertEqual(try XCTUnwrap(overlap.duration), 0, accuracy: 0.01)
        XCTAssertTrue(AudioSyncManager.locks(aligned, confident: [15], nearlyConfident: [], envelope: VocalEnvelope()))
        XCTAssertEqual(AudioSyncManager.recognizedWords(of: [aligned]).map(\.text), ["ka", "&", "ta"])
        XCTAssertEqual(AudioSyncManager.sungSpan(of: aligned)?.lowerBound ?? 0, 5, accuracy: 0.01)
    }

    func testInvalidOrAcousticallyUnsupportedPriorsAllowTheFullLineWindow() async throws {
        let invalidTimings = [
            [WordTimestamp(timestamp: 7, text: "other")],
            [WordTimestamp(timestamp: .infinity, text: "ka")],
            [WordTimestamp(timestamp: Double.greatestFiniteMagnitude, text: "ka")],
            [WordTimestamp(timestamp: 10, duration: 0.1, text: "ka")],
        ]
        for timings in invalidTimings {
            let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
            model.peaksForCall = [[850: 14, 851: 4]]
            let line = LyricLine(id: 15, timestamp: 7, text: "ka", words: timings)
            let aligner = LyricsForcedAligner(lines: [line], model: model)

            let heard = try await aligner.transcribe(chunk(start: 0, isFinal: true))

            XCTAssertEqual(heard.first?.startTime ?? 0, 5, accuracy: 0.01, "\(timings)")
            XCTAssertEqual(aligner.confidentLineIDs, [15])
        }
    }

    func testBatchRetriesOnlyTheLineRejectedUnderWordPriors() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let lines = [
            LyricLine(id: 1, timestamp: 5, text: "ka", words: [WordTimestamp(timestamp: 5, text: "ka")]),
            LyricLine(id: 2, timestamp: 8, text: "ta", words: [WordTimestamp(timestamp: 11, text: "ta")]),
        ]
        // "ka" has a stronger decoy at 7.5 s. "ta" is sung at 8 s, outside its prior.
        model.peaksForCall = [[850: 14, 851: 4, 975: 14, 976: 4, 1000: 10, 1001: 4]]
        model.weakFrames = [850, 851]
        model.weakLogProbability = -1
        let aligner = LyricsForcedAligner(lines: lines, model: model)

        let heard = try await aligner.transcribe(chunk(start: 0, isFinal: true))

        XCTAssertEqual(heard.map(\.sourceLineId), [1, 2])
        XCTAssertEqual(heard.first?.startTime ?? 0, 5, accuracy: 0.01)
        XCTAssertEqual(heard.last?.startTime ?? 0, 8, accuracy: 0.01)
        XCTAssertEqual(aligner.confidentLineIDs, [1, 2])
    }

    func testRejectedLineRetriesAtTheEndOfAnAcceptedOneFrameWord() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let lines = [
            LyricLine(id: 1, timestamp: 5, text: "I", words: [WordTimestamp(timestamp: 5, text: "I")]),
            LyricLine(id: 2, timestamp: 5.02, text: "a", words: [WordTimestamp(timestamp: 7, text: "a")]),
        ]
        // "I" peaks at 5 s and "a" peaks on the next frame, before its word prior allows.
        model.peaksForCall = [[850: 5, 851: 4]]
        let aligner = LyricsForcedAligner(lines: lines, model: model, lineWindow: 0)

        let heard = try await aligner.transcribe(chunk(start: 0, isFinal: true))

        XCTAssertEqual(heard.map(\.sourceLineId), [1, 2])
        let first = try XCTUnwrap(heard.first)
        XCTAssertEqual(first.startTime, 5, accuracy: 0.001)
        XCTAssertEqual(first.duration, 0.02, accuracy: 0.001)
        let second = try XCTUnwrap(heard.first { $0.sourceLineId == 2 })
        XCTAssertEqual(second.startTime, first.startTime + first.duration, accuracy: 0.001)
        XCTAssertEqual(aligner.confidentLineIDs, [1, 2])
    }

    func testCoarseProbesIgnoreMappedWordPriors() async throws {
        let f = try XCTUnwrap(ForcedAlignmentText.vocabulary["f"])
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let lines = [
            LyricLine(id: 0, timestamp: 12, text: "ka", words: [WordTimestamp(timestamp: 15.7, text: "ka")]),
            LyricLine(id: 1, timestamp: 15, text: "fi", words: [WordTimestamp(timestamp: 18.7, text: "fi")]),
        ]
        // Capture starts after the raw onsets. The +6 s coarse probe hears stronger vocals at 17.5 s and 20.5 s.
        model.peaksForCall = [[625: 14, 626: 4, 675: 14, 676: 4, 775: f, 776: 5, 825: f, 826: 5, 875: 14, 876: 4, 1025: f, 1026: 5]]
        model.weakFrames = [625, 626, 775, 776, 875, 876, 1025, 1026]
        model.weakLogProbability = -1
        let aligner = LyricsForcedAligner(lines: lines, model: model)

        let heard = try await aligner.transcribe(chunk(start: 16, isFinal: true))

        XCTAssertEqual(heard.map(\.sourceLineId), [0, 1])
        XCTAssertEqual(heard.first?.startTime ?? 0, 17.5, accuracy: 0.01)
        XCTAssertEqual(heard.last?.startTime ?? 0, 20.5, accuracy: 0.01)
    }

    func testEngineReturnsLyricWordsAtTheirAlignedTrackTimes() async throws {
        // 100 frames per 24 s window -> one frame every 0.24 s of audio.
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        let lines = [
            LyricLine(id: 0, timestamp: 12.0, text: "ka"),
            LyricLine(id: 1, timestamp: 16.0, text: "ka"),
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model, lineWindow: 3.0, holdBack: 2.0)
        // Chunks start at track 10 s; the window's newest 12 s map to frames 50-99 (track 10-22 s).
        // "ka" of line 0 peaks at track 13.12 s (frame 63), line 1 at 17.2 s (frame 80).
        model.peaksForCall = [[63: 14, 64: 4, 80: 14, 81: 4], [:]]

        // The first chunk commits track 10-20 s (the newest 2 s wait for right-hand context).
        let first = try await aligner.transcribe(chunk(start: 10.0))
        XCTAssertTrue(first.isEmpty, "line 0's window (9-19 s) is covered, but line 1's (13-24 s) is not")

        let second = try await aligner.transcribe(chunk(start: 22.0))
        XCTAssertEqual(second.map(\.text), ["ka", "ka"])
        XCTAssertEqual(second.map(\.sourceLineId), [0, 1])
        XCTAssertEqual(second.first?.startTime ?? 0, 13.12, accuracy: 0.01)
        XCTAssertEqual(second.last?.startTime ?? 0, 17.2, accuracy: 0.01)

        let third = try await aligner.transcribe(chunk(start: 34.0))
        XCTAssertTrue(third.isEmpty, "a line is aligned only once")
    }

    func testEngineWaitsForTheNextLineSoALineCannotStretchIntoIt() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        let lines = [
            LyricLine(id: 0, timestamp: 11.0, text: "ka"),
            LyricLine(id: 1, timestamp: 13.0, text: "ka"),
            LyricLine(id: 2, timestamp: 40.0, text: "ka"),
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model, lineWindow: 3.0, holdBack: 2.0)
        // Line 0 sings "k" at 12.16 s and holds "a" until line 1's "ka" at 14.08 s.
        var peaks: [Int: Int] = [59: 14, 67: 14, 68: 4]
        for frame in 60...66 {
            peaks[frame] = 4
        }
        model.peaksForCall = [peaks, [:], [:]]

        // Committed audio ends at 20 s: line 0 waits for line 1's window before resolving its held tail.
        let first = try await aligner.transcribe(chunk(start: 10.0))
        XCTAssertTrue(first.isEmpty, "line 0 waits until line 1 can be aligned with it")

        let second = try await aligner.transcribe(chunk(start: 22.0))
        let third = try await aligner.transcribe(chunk(start: 34.0))
        XCTAssertEqual(second.map(\.sourceLineId), [0, 1])
        XCTAssertEqual(second.first?.startTime ?? 0, 12.16, accuracy: 0.01)
        XCTAssertLessThanOrEqual(second.first?.endTime ?? 99, second.last?.startTime ?? 0)
        XCTAssertTrue(third.isEmpty)
    }

    func testBlankMarkerBoundsSearchBeforeADistantVerseAndAllowsAHeldTail() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let lines = [
            LyricLine(id: 0, timestamp: 8, duration: 22, text: "ka"),
            LyricLine(id: 1, timestamp: 10, text: " "),
            LyricLine(id: 2, timestamp: 30, text: "ta"),
        ]
        // First window starts at -12 s, second at 0 s. The first vowel carries past the 10 s marker.
        model.peaksForCall = [[1080: 14], [520: 4, 521: 4, 522: 4]]
        let aligner = LyricsForcedAligner(lines: lines, model: model)

        let first = try await aligner.transcribe(chunk(start: 0))
        XCTAssertTrue(first.isEmpty)
        let words = try await aligner.transcribe(chunk(start: 12))

        XCTAssertEqual(words.map(\.sourceLineId), [0])
        XCTAssertEqual(words.first?.endTime ?? 0, 10.46, accuracy: 0.01)
        XCTAssertEqual(aligner.attemptedLineIDs, [0], "the next verse is still beyond capture")
    }

    func testRunawayGapBetweenWordsOrInsideAWordRejectsEvenStrongTokenMatches() async throws {
        let vocabulary = ForcedAlignmentText.vocabulary
        let k = try XCTUnwrap(vocabulary["k"])
        let a = try XCTUnwrap(vocabulary["a"])
        let t = try XCTUnwrap(vocabulary["t"])
        for lyric in ["ka ta", "kata"] {
            let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
            // "ka" at 5 s; "ta" at 9.5 s, after a long stretch of blank frames.
            model.peaksForCall = [[850: k, 851: a, 1075: t, 1076: a]]
            let aligner = LyricsForcedAligner(lines: [LyricLine(id: 0, timestamp: 5, text: lyric)], model: model)

            let words = try await aligner.transcribe(chunk(start: 0, isFinal: true))

            XCTAssertTrue(words.isEmpty, lyric)
            XCTAssertTrue(aligner.confidentLineIDs.isEmpty, lyric)
            XCTAssertEqual(aligner.attemptedLineIDs, [0])
        }
    }

    func testSquishedLowConfidenceWordsFallBackEvenWithoutAnOffset() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        model.peaksForCall = [[950: 5, 951: 4, 952: 5, 953: 4, 954: 5]]
        model.weakFrames = Set(950...954)
        let line = LyricLine(id: 0, timestamp: 7, text: "i a i a i")
        let aligner = LyricsForcedAligner(lines: [line], model: model)

        let words = try await aligner.transcribe(chunk(start: 0, isFinal: true))

        XCTAssertTrue(words.isEmpty)
        XCTAssertTrue(aligner.nearlyConfidentLineIDs.isEmpty)
        XCTAssertEqual(aligner.attemptedLineIDs, [0])
    }

    func testLowConfidenceMatchPinnedToTheIntroWindowIsRejected() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // The last token ends one frame before the captured audio runs out.
        model.peaksForCall = [[1197: 14, 1198: 4]]
        model.weakFrames = [1197, 1198]
        model.weakLogProbability = -3
        let aligner = LyricsForcedAligner(lines: [LyricLine(id: 0, timestamp: 7.04, text: "ka")], model: model)

        let words = try await aligner.transcribe(chunk(start: 0, isFinal: true))

        XCTAssertTrue(words.isEmpty, "weak peaks at the edge of the search window do not establish a match")
        XCTAssertEqual(aligner.attemptedLineIDs, [0])
    }

    func testWeakOnsetAdjacentToAnAnchorIsKept() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        model.peaksForCall = [[860: 14, 861: 4]]
        model.weakFrames = [860, 861]
        model.weakLogProbability = -3
        let lines = [
            LyricLine(id: 0, timestamp: 5, text: "ka"),
            LyricLine(id: 1, timestamp: 5.2, text: "ka"),
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: [0: 5...5.2])

        let words = try await aligner.transcribe(chunk(start: 0, isFinal: true))

        XCTAssertEqual(words.first?.startTime ?? 0, 5.2, accuracy: 0.01)
    }

    func testWeakOnsetAdjacentToEarlierAlignedWordIsKept() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        model.peaksForCall = [[860: 14, 861: 4, 862: 10, 863: 4], [550: 14, 551: 4]]
        model.weakFrames = [862, 863]
        model.weakLogProbability = -3
        let lines = [
            LyricLine(id: 0, timestamp: 5, text: "ka"),
            LyricLine(id: 1, timestamp: 5.24, text: "ta"),
            LyricLine(id: 2, timestamp: 5.3, text: " "),
            LyricLine(id: 3, timestamp: 11, text: "ka"),
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model)

        let first = try await aligner.transcribe(chunk(start: 0))
        let second = try await aligner.transcribe(chunk(start: 12, isFinal: true))

        XCTAssertEqual(first.map(\.sourceLineId), [0])
        XCTAssertEqual(second.first?.sourceLineId, 1)
        XCTAssertEqual(second.first?.startTime ?? 0, 5.24, accuracy: 0.01)
    }

    func testWeakWordEndingAtTheNextAnchorIsKept() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        model.peaksForCall = [[868: 14, 869: 4]]
        model.weakFrames = [868, 869]
        model.weakLogProbability = -3
        let lines = [
            LyricLine(id: 0, timestamp: 5, text: "ka"),
            LyricLine(id: 1, timestamp: 5.4, text: "ka"),
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: [1: 5.4...5.6])

        let words = try await aligner.transcribe(chunk(start: 0, isFinal: true))

        XCTAssertEqual(words.first?.startTime ?? 0, 5.36, accuracy: 0.01)
    }

    func testSeekAfterNegativelyShiftedVocalLeavesLineForReplay() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        model.peaksForCall = [[:]]
        let lines = [
            LyricLine(id: 0, timestamp: 4, text: "ka"),
            LyricLine(id: 1, timestamp: 5, text: "ka"),
            LyricLine(id: 2, timestamp: 10, text: "ka"),
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: [0: 0...0.2, 1: 1...1.2])

        let words = try await aligner.transcribe(chunk(start: 8, isFinal: true))

        XCTAssertTrue(words.isEmpty)
        XCTAssertTrue(aligner.attemptedLineIDs.isEmpty)
    }

    func testOneEarlyAnchorKeepsRawOnsetEligibleAfterASeek() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let lines = [LyricLine(id: 0, timestamp: 5, text: "ka"), LyricLine(id: 1, timestamp: 12, text: "ka")]
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: [0: 1...1.2])
        // Capture starts after the shifted 8 s onset and hears the vocal at the raw 12 s onset.
        model.peaksForCall = [[700: 14, 701: 4]]

        let words = try await aligner.transcribe(chunk(start: 10, isFinal: true))

        XCTAssertEqual(words.first?.startTime ?? 0, 12, accuracy: 0.01)
        XCTAssertEqual(aligner.attemptedLineIDs, [1])
        XCTAssertEqual(aligner.confidentLineIDs, [1])
    }

    func testReplayCanFindEarlyVocalsUsingLaterAnchors() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        model.peaksForCall = [[900: 14, 901: 4]]
        model.weakFrames = [900, 901]
        let lines = [
            LyricLine(id: 0, timestamp: 12, text: "ka"),
            LyricLine(id: 1, timestamp: 12.5, text: " "),
        ] + (20...23).map { LyricLine(id: $0 - 18, timestamp: Double($0), text: "ka") }
        let anchors: [Int: ClosedRange<Double>] = [
            2: 24...24.2,
            3: 25...25.2,
            4: 26...26.2,
            5: 27...27.2,
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: anchors)

        let words = try await aligner.transcribe(chunk(start: 10, isFinal: true))

        XCTAssertEqual(words.first?.startTime ?? 0, 16, accuracy: 0.01)
        XCTAssertEqual(aligner.nearlyConfidentLineIDs, [0])

        let rawModel = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        rawModel.peaksForCall = [[710: 14, 711: 4]]
        let rawAligner = LyricsForcedAligner(lines: lines, model: rawModel, anchors: anchors)
        let rawWords = try await rawAligner.transcribe(chunk(start: 10, isFinal: true))
        XCTAssertEqual(rawWords.first?.startTime ?? 0, 12.2, accuracy: 0.01)
    }

    func testLineBeforeMarkerlessInstrumentalBreakAlignsWithoutWaitingForNextVerse() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        model.peaksForCall = [[1050: 14, 1051: 4], [450: 14, 451: 4]]
        let lines = [
            LyricLine(id: 0, timestamp: 8, text: "ka"),
            LyricLine(id: 1, timestamp: 28, text: "ta"),
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model)

        _ = try await aligner.transcribe(chunk(start: 0))
        let words = try await aligner.transcribe(chunk(start: 12))

        XCTAssertEqual(words.map(\.sourceLineId), [0])
        XCTAssertEqual(words.first?.startTime ?? 0, 9, accuracy: 0.01)
        XCTAssertEqual(aligner.attemptedLineIDs, [0])
    }

    func testNineSecondFiveWordStretchIsRejected() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        model.peaksForCall = [
            [850: 4, 960: 4, 1070: 4, 1180: 4],
            [580: 4, 695: 4],
        ]
        let line = LyricLine(id: 0, timestamp: 5, duration: 9.5, text: "a a a a a")
        let aligner = LyricsForcedAligner(lines: [line], model: model)

        _ = try await aligner.transcribe(chunk(start: 0))
        let words = try await aligner.transcribe(chunk(start: 12, isFinal: true))

        XCTAssertTrue(words.isEmpty)
        XCTAssertTrue(aligner.confidentLineIDs.isEmpty)
        XCTAssertEqual(aligner.attemptedLineIDs, [0])
    }

    func testBlankOnlyFramesNeverEstablishALyricMatch() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let aligner = LyricsForcedAligner(lines: [LyricLine(id: 0, timestamp: 7.04, text: "ka")], model: model)

        let words = try await aligner.transcribe(chunk(start: 0, isFinal: true))

        XCTAssertTrue(words.isEmpty, "blank-only intro frames are not an accepted match")
        XCTAssertEqual(aligner.attemptedLineIDs, [0])
    }

    func testLateFirstLRCRowFindsVocalsMoreThanThreeSecondsEarly() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        model.peaksForCall = [[730: 14, 731: 4]]
        let aligner = LyricsForcedAligner(lines: [LyricLine(id: 0, timestamp: 7.04, text: "ka")], model: model)

        let words = try await aligner.transcribe(chunk(start: 0, isFinal: true))

        XCTAssertEqual(words.first?.startTime ?? 0, 2.60, accuracy: 0.01)
        XCTAssertEqual(aligner.confidentLineIDs, [0])
    }

    func testCoarseOffsetFindsEarlyVocalsWithOrWithoutTheFirstOnset() async throws {
        let onsets = (0..<6).map { 1.44 + Double($0) * 5 }
        for captureStart in [0.0, 2.0] {
            let (aligner, model) = offsetSong(sungAt: onsets, rawAt: onsets.map { $0 + 5.5 }, captureStart: captureStart)
            var words: [RecognizedAudioWord] = []
            for index in 0..<3 {
                words += try await aligner.transcribe(chunk(start: captureStart + Double(index) * 12))
            }
            let firstCaptured = captureStart == 0 ? 0 : 1
            XCTAssertTrue(aligner.confidentLineIDs.contains(firstCaptured + 1), "capture started at \(captureStart) s")
            words += try await aligner.transcribe(chunk(start: captureStart + 36, isFinal: true))

            XCTAssertEqual(words.compactMap(\.sourceLineId), Array(firstCaptured..<onsets.count))
            XCTAssertEqual(aligner.confidentLineIDs, Set(firstCaptured..<onsets.count))
            for word in words {
                let id = try XCTUnwrap(word.sourceLineId)
                XCTAssertEqual(word.startTime, onsets[id], accuracy: 0.03)
            }
            XCTAssertEqual(model.windows.count, 4, "each chunk is scored only once")
            if captureStart > 0 {
                XCTAssertFalse(aligner.attemptedLineIDs.contains(0))
                model.peaksForCall.append([672: 14, 673: 4])
                let replay = try await aligner.transcribe(chunk(start: 0, isFinal: true))
                XCTAssertEqual(replay.compactMap(\.sourceLineId), [0])
                XCTAssertEqual(replay.first?.startTime ?? 0, onsets[0], accuracy: 0.03)
            }
        }
    }

    func testCoarseOffsetKeepsCapturedVocalsWhenTheirWindowStartsBeforeCapture() async throws {
        let onsets = [3.0, 8, 13, 18]
        let captureStart = 7.0
        let (aligner, _) = offsetSong(sungAt: onsets, rawAt: onsets.map { $0 + 5.5 }, captureStart: captureStart)

        let first = try await aligner.transcribe(chunk(start: captureStart))
        let last = try await aligner.transcribe(chunk(start: captureStart + 12, isFinal: true))
        let words = first + last

        // The first onset was missed. The second is audible at 8 s even though its padded probe starts at 4.5 s.
        XCTAssertEqual(words.compactMap(\.sourceLineId), [1, 2, 3])
        XCTAssertEqual(words.first?.startTime ?? 0, 8, accuracy: 0.03)
        XCTAssertEqual(aligner.attemptedLineIDs, [1, 2, 3])
        XCTAssertEqual(aligner.confidentLineIDs, [1, 2, 3])
    }

    func testCoarseOffsetFindsLateVocalsAndLeavesTrailingLinesForTheNextChunk() async throws {
        let raw = (0..<6).map { 2.0 + Double($0) * 2.5 }
        let onsets = raw.map { $0 + 5.5 }
        let (aligner, model) = offsetSong(sungAt: onsets, rawAt: raw)

        let first = try await aligner.transcribe(chunk(start: 0))
        XCTAssertTrue(first.isEmpty)
        XCTAssertTrue(aligner.attemptedLineIDs.isEmpty)
        let second = try await aligner.transcribe(chunk(start: 12))
        XCTAssertEqual(second.compactMap(\.sourceLineId), [0, 1, 2])
        XCTAssertEqual(aligner.attemptedLineIDs, [0, 1, 2], "the trailing shifted windows need more audio")
        let third = try await aligner.transcribe(chunk(start: 24, isFinal: true))

        XCTAssertEqual(third.compactMap(\.sourceLineId), [3, 4, 5])
        XCTAssertEqual(aligner.confidentLineIDs, Set(onsets.indices))
        for word in second + third {
            let id = try XCTUnwrap(word.sourceLineId)
            XCTAssertEqual(word.startTime, onsets[id], accuracy: 0.03)
        }
        XCTAssertEqual(model.windows.count, 3)
    }

    func testPositiveCoarseProbeFindsVocalsAfterTheirRawOnsetsWereMissed() async throws {
        let (aligner, _) = offsetSong(sungAt: [11, 17.5, 20.5], rawAt: [5.5, 12, 15], captureStart: 16)

        let first = try await aligner.transcribe(chunk(start: 16))
        XCTAssertTrue(first.isEmpty)
        XCTAssertTrue(aligner.attemptedLineIDs.isEmpty)

        let last = try await aligner.transcribe(chunk(start: 28, isFinal: true))

        XCTAssertEqual(last.compactMap(\.sourceLineId), [1, 2])
        XCTAssertEqual(last.first?.startTime ?? 0, 17.5, accuracy: 0.01)
        XCTAssertEqual(last.last?.startTime ?? 0, 20.5, accuracy: 0.01)
        XCTAssertEqual(aligner.attemptedLineIDs, [1, 2], "the first row was missed even in the shifted window")
        XCTAssertEqual(aligner.confidentLineIDs, [1, 2])
    }

    func testCoarseProbeRequiresConsistentWordSupport() async throws {
        let lines = [12.0, 15.0].enumerated().map { LyricLine(id: $0, timestamp: $1, text: "i a i a i") }
        let cases: [([Float], Set<Int>)] = [
            ([0.91, 0.028, 0.028, 0.61, 0.028], []),
            ([0.21, 0.13, 0.17, 0.22, 0.16], [0, 1]),
        ]
        for (confidences, expectedLocks) in cases {
            let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
            var peaks: [Int: Int] = [:]
            // The window starts at 4 s. Both rows start 5.5 s after their uncaptured LRC onsets.
            for onsetFrame in [675, 825] {
                for (index, token) in [5, 4, 5, 4, 5].enumerated() {
                    let frame = onsetFrame + 12 * index
                    peaks[frame] = token
                    model.logProbabilityByFrame[frame] = log(confidences[index])
                }
            }
            model.peaksForCall = [peaks]
            let aligner = LyricsForcedAligner(lines: lines, model: model)

            let words = try await aligner.transcribe(chunk(start: 16, isFinal: true))

            XCTAssertEqual(aligner.confidentLineIDs, expectedLocks, "\(confidences)")
            XCTAssertTrue(aligner.nearlyConfidentLineIDs.isEmpty)
            XCTAssertEqual(words.count, expectedLocks.count * 5)
            if !expectedLocks.isEmpty {
                XCTAssertEqual(words.first?.startTime ?? 0, 17.5, accuracy: 0.01)
            }
        }
    }

    func testShortLineWithLowMedianConfidenceCanStillLockWithAnEstablishedOffset() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let lines = [
            LyricLine(id: 0, timestamp: 12, text: "ka"),
            LyricLine(id: 1, timestamp: 15, text: "i a i"),
        ]
        // The existing anchor places the 15 s row at 20.5 s. Its mean clears the normal lock threshold.
        model.peaksForCall = [[825: 5, 837: 4, 849: 5]]
        model.logProbabilityByFrame = [825: log(0.47), 837: log(0.047), 849: log(0.045)]
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: [0: 17.5...17.6])

        let words = try await aligner.transcribe(chunk(start: 16, isFinal: true))

        XCTAssertEqual(words.compactMap(\.sourceLineId), [1, 1, 1])
        XCTAssertEqual(words.first?.startTime ?? 0, 20.5, accuracy: 0.01)
        XCTAssertEqual(aligner.confidentLineIDs, [1])
    }

    func testSmallInitialLockClusterIsReleasedAfterSustainedMisses() async throws {
        let aligner = sessionWithMisses(Array(repeating: "zephyr", count: 8), laterShift: -5.5)

        _ = try await aligner.transcribe(chunk(start: 16))
        XCTAssertEqual(aligner.confidentLineIDs, [0, 1])
        XCTAssertFalse(aligner.discardStaleOffset(lockedLineIDs: [0, 1]))
        _ = try await aligner.transcribe(chunk(start: 28))
        XCTAssertEqual(aligner.confidentLineIDs, [0, 1], "The instrumental gap contains no attempted lines")
        XCTAssertEqual(aligner.attemptedLineIDs, [0, 1])
        XCTAssertFalse(aligner.discardStaleOffset(lockedLineIDs: [0, 1]))
        for start in [40.0, 52] {
            _ = try await aligner.transcribe(chunk(start: start))
            XCTAssertFalse(aligner.discardStaleOffset(lockedLineIDs: [0, 1]))
        }
        _ = try await aligner.transcribe(chunk(start: 64))
        XCTAssertEqual(aligner.attemptedLineIDs, Set(0...9))
        XCTAssertTrue(aligner.discardStaleOffset(lockedLineIDs: [0, 1]))
        XCTAssertTrue(aligner.confidentLineIDs.isEmpty)
        XCTAssertTrue(aligner.nearlyConfidentLineIDs.isEmpty)

        let recovered = try await aligner.transcribe(chunk(start: 76, isFinal: true))

        XCTAssertEqual(recovered.compactMap(\.sourceLineId), [20, 21])
        XCTAssertEqual(recovered.first?.startTime ?? 0, 74.5, accuracy: 0.01)
        XCTAssertEqual(aligner.confidentLineIDs, [20, 21])
    }

    func testEightNearlyConfidentLinesPreserveTheInitialLocks() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let verse = ["ka", "mu", "so", "la"].enumerated().map {
            LyricLine(id: $0, timestamp: 6 + Double($0 * 3), text: $1)
        }
        let chorus = ["fi", "do", "re", "mi", "sa", "nu", "go", "pe"].enumerated().map {
            LyricLine(id: $0 + 4, timestamp: 37.5 + Double($0 * 3), text: $1)
        }
        let lines = verse + [LyricLine(id: 12, timestamp: 16, text: "")] + chorus
        let aligner = LyricsForcedAligner(lines: lines, model: model)
        let locks = Set(0..<4)

        for start in [4.0, 16, 28, 40, 52, 64] {
            let windowStart = start - 12
            var peaks: [Int: Int] = [:]
            model.weakFrames = []
            for line in verse + chorus {
                let frame = Int(((line.timestamp + 5.5 - windowStart) * 50).rounded())
                let tokens = ForcedAlignmentText.words(for: line.text, script: .latin)[0].tokenIDs
                for (offset, token) in tokens.enumerated() {
                    peaks[frame + offset] = token
                    if !locks.contains(line.id) {
                        model.weakFrames.insert(frame + offset)
                    }
                }
            }
            model.peaksForCall = [peaks]
            _ = try await aligner.transcribe(chunk(start: start))
        }

        XCTAssertEqual(aligner.confidentLineIDs, locks)
        XCTAssertEqual(aligner.nearlyConfidentLineIDs, Set(4..<12))
        XCTAssertFalse(aligner.discardStaleOffset(lockedLineIDs: locks))
    }

    func testFourMissedAdLibLinesPreserveTheInitialLocks() async throws {
        let aligner = sessionWithMisses(Array(repeating: "(Ha-ah-oh-oh)", count: 4), laterShift: 5.5)

        _ = try await aligner.transcribe(chunk(start: 16))
        XCTAssertEqual(aligner.confidentLineIDs, [0, 1])
        for start in [28.0, 40, 52, 64, 76] {
            _ = try await aligner.transcribe(chunk(start: start))
            XCTAssertFalse(aligner.discardStaleOffset(lockedLineIDs: [0, 1]))
        }
        XCTAssertEqual(aligner.attemptedLineIDs, [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(aligner.confidentLineIDs, [0, 1])

        let resumed = try await aligner.transcribe(chunk(start: 88, isFinal: true))

        XCTAssertEqual(resumed.compactMap(\.sourceLineId), [20, 21])
        XCTAssertEqual(resumed.first?.startTime ?? 0, 85.5, accuracy: 0.01)
        XCTAssertEqual(aligner.confidentLineIDs, [0, 1, 20, 21])
    }

    func testFinalCoarseProbeClipsWindowsAtCaptureEnd() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let lines = [
            LyricLine(id: 0, timestamp: 12, text: "ka"),
            LyricLine(id: 1, timestamp: 15, text: "fi"),
        ]
        let ka = ForcedAlignmentText.words(for: "ka", script: .latin)[0].tokenIDs
        let fi = ForcedAlignmentText.words(for: "fi", script: .latin)[0].tokenIDs
        model.peaksForCall = [[875: ka[0], 876: ka[1], 1025: fi[0], 1026: fi[1]]]
        let aligner = LyricsForcedAligner(lines: lines, model: model)
        let finalChunk = AudioSyncManager.AudioChunkRequest(
            samples: [Float](repeating: 0.5, count: 8 * 16000),
            sampleRate: 16000,
            chunkStartTime: 16,
            playbackRate: 1,
            isFinal: true
        )

        let words = try await aligner.transcribe(finalChunk)

        XCTAssertEqual(words.compactMap(\.sourceLineId), [0, 1])
        XCTAssertEqual(words.first?.startTime ?? 0, 17.5, accuracy: 0.01)
        XCTAssertEqual(words.last?.startTime ?? 0, 20.5, accuracy: 0.01)
        XCTAssertEqual(aligner.confidentLineIDs, [0, 1])
    }

    func testCoarseOffsetKeepsRawTimingWhenShiftedRepeatIsEquallyClear() async throws {
        let onsets = (0..<6).map { 12.0 + Double($0) * 2.5 }
        let (aligner, model) = offsetSong(sungAt: onsets, rawAt: onsets, repeatsAt: onsets.map { $0 - 5.5 })
        model.weakFrames = Set(model.peaksForCall.flatMap(\.keys))
        model.weakLogProbability = -0.1

        var words = try await aligner.transcribe(chunk(start: 0))
        words += try await aligner.transcribe(chunk(start: 12))
        words += try await aligner.transcribe(chunk(start: 24, isFinal: true))

        XCTAssertEqual(words.compactMap(\.sourceLineId), Array(onsets.indices))
        XCTAssertEqual(aligner.confidentLineIDs, Set(onsets.indices))
        for word in words {
            let id = try XCTUnwrap(word.sourceLineId)
            XCTAssertEqual(word.startTime, onsets[id], accuracy: 0.03)
        }
        XCTAssertEqual(model.windows.count, 3)
    }

    func testMatchingPrefixAloneCannotLockALineOrShiftTheNextSearch() async throws {
        let lines = [
            LyricLine(id: 0, timestamp: 9, text: "All my demons run wild"),
            LyricLine(id: 1, timestamp: 10, text: ""),
            LyricLine(id: 2, timestamp: 25, text: "ka"),
        ]
        for wordConfidences: [Float] in [[0.36, 0.80, 0.18, 0.003, 0.006], [0.15, 0.20, 0.15, 0.003, 0.006]] {
            let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
            var peaks: [Int: Int] = [:]
            for (index, word) in ForcedAlignmentText.words(for: lines[0].text, script: .latin).enumerated() {
                let start = 850 + index * 18
                for (letter, token) in word.tokenIDs.enumerated() {
                    let frame = start + letter * 2
                    peaks[frame] = token
                    model.logProbabilityByFrame[frame] = log(wordConfidences[index])
                }
            }
            model.peaksForCall = [peaks, [1050: 14, 1051: 4], [:]]
            model.logProbabilityByFrame[1050] = -2
            model.logProbabilityByFrame[1051] = -2
            let aligner = LyricsForcedAligner(lines: lines, model: model)

            _ = try await aligner.transcribe(chunk(start: 0))
            let prefix = try await aligner.transcribe(chunk(start: 12))
            XCTAssertEqual(prefix.count, wordConfidences.count)
            for (word, confidence) in zip(prefix, wordConfidences) {
                XCTAssertEqual(word.confidence, Double(confidence), accuracy: 0.0001)
            }
            XCTAssertTrue(aligner.confidentLineIDs.isEmpty)
            XCTAssertTrue(aligner.nearlyConfidentLineIDs.isEmpty)
            let following = try await aligner.transcribe(chunk(start: 24, isFinal: true))
            XCTAssertTrue(following.isEmpty, "the prefix's −4 s offset must not shift the next search to the weak vocal at 21 s")
        }
    }

    func testFollowingBatchSearchesWhereRecentConfidentLinesPlaceTheVocals() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let lines = [2.0, 5.0, 7.0, 8.0, 30.0, 30.8].enumerated().map {
            LyricLine(id: $0, timestamp: $1, text: $0 == 3 ? "" : "ka")
        }
        // Early onsets lag by 2.4, 2.6 and 2.8 s. After the break, both are 4.5 s late.
        model.peaksForCall = [[820: 14, 821: 4, 980: 14, 981: 4, 1090: 14, 1091: 4], [:], [1125: 14, 1126: 4, 1165: 14, 1166: 4]]
        let aligner = LyricsForcedAligner(lines: lines, model: model)

        let first = try await aligner.transcribe(chunk(start: 0))
        let second = try await aligner.transcribe(chunk(start: 12))
        XCTAssertEqual((first + second).map(\.sourceLineId), [0, 1, 2])
        let last = try await aligner.transcribe(chunk(start: 24, isFinal: true))

        XCTAssertEqual(last.map(\.sourceLineId), [4, 5])
        XCTAssertEqual(last.first?.startTime ?? 0, 34.5, accuracy: 0.01)
        XCTAssertEqual(last.last?.startTime ?? 0, 35.3, accuracy: 0.01)
    }

    func testWeakMatchFollowsRecentAnchorsAsLyricsDriftAwayFromTheSongMedian() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let lines = [1.0, 2.0, 3.0, 4.0, 17.0, 18.0, 20.0].enumerated().map { LyricLine(id: $0, timestamp: $1, text: "ka") }
        let anchors = [0: 1.2...1.3, 1: 2.2...2.3, 2: 3.2...3.3, 3: 4.2...4.3, 4: 21.3...21.4, 5: 22.4...22.5]
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: anchors)
        // A chunk starting at 17 s scores a window starting at 5 s. The weak onset is at 24.5 s.
        model.peaksForCall = [[975: 14, 976: 4]]
        model.weakFrames = [975, 976]

        let words = try await aligner.transcribe(chunk(start: 17, isFinal: true))

        XCTAssertEqual(words.first?.startTime ?? 0, 24.5, accuracy: 0.01)
        XCTAssertEqual(aligner.nearlyConfidentLineIDs, [6])
    }

    func testDroppedLineCannotAdvanceTheFrameFloorPastTheNextOnset() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let t = try XCTUnwrap(ForcedAlignmentText.vocabulary["t"])
        let lines = [1.0, 2.0, 3.0, 4.0, 5.0, 7.0, 9.0].enumerated().map {
            LyricLine(id: $0, timestamp: $1, text: $0 == 4 ? "ta" : "ka")
        }
        // Line 4 is weak and 2.8 s late; line 5 (context in the first batch) really started at 7.2 s.
        model.peaksForCall = [
            [
                650: 14,
                651: 4,
                700: 14,
                701: 4,
                750: 14,
                751: 4,
                800: 14,
                801: 4,
                990: t,
                991: 4,
                960: 14,
                961: 4,
                1025: 14,
                1026: 4,
                1060: 14,
                1061: 4
            ],
            [:],
        ]
        model.weakFrames = [990, 991, 1025, 1026]
        let aligner = LyricsForcedAligner(lines: lines, model: model, lineWindow: 1)

        let first = try await aligner.transcribe(chunk(start: 0))
        XCTAssertEqual(first.map(\.sourceLineId), [0, 1, 2, 3])
        XCTAssertEqual(aligner.attemptedLineIDs, [0, 1, 2, 3, 4])
        let later = try await aligner.transcribe(chunk(start: 12, isFinal: true))

        XCTAssertEqual(later.map(\.sourceLineId), [5, 6])
        XCTAssertEqual(later.first?.startTime ?? 0, 7.2, accuracy: 0.01)
    }

    func testRejectedPredecessorLetsTheNextKeptLineRetryFromItsRealOnset() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let t = try XCTUnwrap(ForcedAlignmentText.vocabulary["t"])
        let lines = [
            LyricLine(id: 0, timestamp: 5, text: "ka"),
            LyricLine(id: 1, timestamp: 9.8, text: "ta"),
            LyricLine(id: 2, timestamp: 10.2, text: "ka"),
        ]
        // The joint path prefers weak "ta" at 11.2 s followed by a weak repeat of "ka" at 11.5 s.
        // Once "ta" is rejected, "ka" can use its strong onset at 10 s.
        model.peaksForCall = [[700: 14, 701: 4, 760: t, 761: 4, 775: 14, 776: 4]]
        model.logProbabilityByFrame = [760: -5.3, 761: -5.3, 775: -2, 776: -2]
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: [0: 5...5.1])

        let words = try await aligner.transcribe(chunk(start: 8, isFinal: true))

        XCTAssertEqual(words.compactMap(\.sourceLineId), [2])
        XCTAssertEqual(words.first?.startTime ?? 0, 10, accuracy: 0.01)
        XCTAssertEqual(aligner.attemptedLineIDs, [1, 2])
        XCTAssertEqual(aligner.confidentLineIDs, [2])
    }

    func testRetryStretchedBackOverEarlierSingingLeavesLineUnalignedAndKeepsLaterLines() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let vocabulary = ForcedAlignmentText.vocabulary
        let k = try XCTUnwrap(vocabulary["k"])
        let a = try XCTUnwrap(vocabulary["a"])
        let t = try XCTUnwrap(vocabulary["t"])
        let m = try XCTUnwrap(vocabulary["m"])
        let l = try XCTUnwrap(vocabulary["l"])
        let lines = [
            LyricLine(id: -1, timestamp: 5, text: "la"),
            LyricLine(id: 0, timestamp: 10, text: "ka", words: [WordTimestamp(timestamp: 10, text: "ka")]),
            LyricLine(id: 1, timestamp: 12, text: "ta"),
            LyricLine(id: 2, timestamp: 14, text: "ma"),
            LyricLine(id: 3, timestamp: 16, text: "la"),
        ]
        // Line 0 is only heard weakly at 10 s but strongly 2 s earlier; lines 1-3 sit on their LRC times.
        model.peaksForCall = [[250: l, 251: a, 400: k, 401: a, 500: k, 501: a, 600: t, 601: a, 700: m, 701: a, 800: l, 801: a]]
        model.logProbabilityByFrame = [500: -5.3, 501: -5.3]
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: [-1: 5...5.1], lineWindow: 3.0)

        let fullChunk = AudioSyncManager.AudioChunkRequest(
            samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: true
        )
        let words = try await aligner.transcribe(fullChunk)

        XCTAssertEqual(words.compactMap(\.sourceLineId), [1, 2, 3])
        XCTAssertEqual(words.first?.startTime ?? 0, 12, accuracy: 0.05)
    }

    func testWinningCoarseProbeRetriesTheSuffixAfterARejectedLine() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let vocabulary = ForcedAlignmentText.vocabulary
        let f = try XCTUnwrap(vocabulary["f"])
        let i = try XCTUnwrap(vocabulary["i"])
        let t = try XCTUnwrap(vocabulary["t"])
        let lines = [
            LyricLine(id: 0, timestamp: 4, text: "fi"),
            LyricLine(id: 1, timestamp: 6, text: "ta"),
            LyricLine(id: 2, timestamp: 7, text: "ka"),
        ]
        // The late probe hears "fi" at 9.5 s beyond the baseline window, but the weak "ta"
        // at 13.7 s forces the joint path to choose a repeat of "ka" at 14 s over its real onset at 12.5 s.
        model.peaksForCall = [[1075: f, 1076: i], [475: f, 476: i, 625: 14, 626: 4, 685: t, 686: 4, 700: 14, 701: 4]]
        model.logProbabilityByFrame = [685: -5.3, 686: -5.3, 700: -0.7, 701: -0.7]
        let aligner = LyricsForcedAligner(lines: lines, model: model)

        let first = try await aligner.transcribe(chunk(start: 0))
        let last = try await aligner.transcribe(chunk(start: 12, isFinal: true))
        let words = first + last

        XCTAssertEqual(words.compactMap(\.sourceLineId), [0, 2])
        XCTAssertEqual(words.first?.startTime ?? 0, 9.5, accuracy: 0.01)
        XCTAssertEqual(words.last?.startTime ?? 0, 12.5, accuracy: 0.01)
        XCTAssertEqual(aligner.attemptedLineIDs, [0, 1, 2])
        XCTAssertEqual(aligner.confidentLineIDs, [0, 2])
    }

    /// Lines 0-3 and 5 are heard 0.1-0.6 s after their LRC time; line 4 (16.5 s) lands 1.9 s late.
    private func alignOffsetSong(line4Heard weakly: Bool) async throws -> (words: [RecognizedAudioWord], confident: Set<Int>) {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        let lines = [10.5, 12.0, 13.5, 15.0, 16.5, 19.5].enumerated().map { LyricLine(id: $0, timestamp: $1, text: "ka") }
        let aligner = LyricsForcedAligner(lines: lines, model: model, lineWindow: 3.0, holdBack: 2.0)
        // First window: frame f is track -2 + 0.24 f. Second window: frame f is track 10 + 0.24 f.
        var first: [Int: Int] = [:]
        for frame in [54, 61, 67, 73, 85] {
            first[frame] = 14
            first[frame + 1] = 4
        }
        model.peaksForCall = [first, [42: 14, 43: 4]]
        if weakly { model.weakFrames = [85, 86] }

        var words = try await aligner.transcribe(chunk(start: 10.0))
        words += try await aligner.transcribe(chunk(start: 22.0))
        return (words, aligner.confidentLineIDs)
    }

    func testEngineDropsAnUnconfidentLineFarFromTheSongsOffsetSoItFallsBackToTheLRC() async throws {
        let (words, confident) = try await alignOffsetSong(line4Heard: true)

        XCTAssertEqual(words.count, 5)
        XCTAssertFalse(words.contains { abs($0.startTime - 18.4) < 0.5 }, "line 4 is 1.4 s off the 0.52 s median offset")
        XCTAssertEqual(words.last?.startTime ?? 0, 20.08, accuracy: 0.01)
        XCTAssertEqual(confident, [0, 1, 2, 3, 5])
    }

    func testEngineKeepsAConfidentLineFarFromTheSongsOffset() async throws {
        let (words, confident) = try await alignOffsetSong(line4Heard: false)

        XCTAssertEqual(words.first { abs($0.startTime - 18.4) < 0.01 }?.text, "ka", "a clearly heard line isn't judged by the others")
        XCTAssertEqual(confident, [0, 1, 2, 3, 4, 5])
    }

    func testEngineAlignsOnlyMissingLinesInsideTheGapTheirAlignedNeighboursLeave() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        let lines = [12.0, 14.0, 16.0].enumerated().map { LyricLine(id: $0, timestamp: $1, text: "ka") }
        // Lines 0 and 2 were aligned on an earlier play: sung 12.16-12.8 s and 16.24-17.0 s.
        let aligner = LyricsForcedAligner(
            lines: lines, model: model, anchors: [0: 12.16...12.8, 2: 16.24...17.0], lineWindow: 3.0, holdBack: 2.0
        )
        // Frame f is track -2 + 0.24 f. Line 0's own "ka" at 12.4 s (frame 60) is the strongest match for
        // line 1's window; line 1 is really sung at 14.8 s (frames 70-71), heard more weakly.
        model.peaksForCall = [[60: 14, 61: 4, 70: 14, 71: 4]]
        model.weakFrames = [70, 71]

        let words = try await aligner.transcribe(chunk(start: 10.0))

        XCTAssertEqual(words.count, 1, "the aligned lines are not aligned again")
        XCTAssertEqual(words.first?.startTime ?? 0, 14.8, accuracy: 0.01)
    }

    func testEngineReportsTheLinesItHeardAndWhichOfThemItHeardClearly() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        let lines = [12.0, 16.0, 21.0].enumerated().map { LyricLine(id: $0 + 10, timestamp: $1, text: "ka") }
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: [12: 21.2...21.6], lineWindow: 3.0, holdBack: 2.0)
        // Line 10 is heard clearly at 13.12 s; line 11's "ka" at 17.2 s only weakly.
        model.peaksForCall = [[63: 14, 64: 4, 80: 14, 81: 4], [:]]
        model.weakFrames = [80, 81]

        var words = try await aligner.transcribe(chunk(start: 10.0))
        words += try await aligner.transcribe(chunk(start: 22.0))

        XCTAssertEqual(words.count, 2, "an unconfident line is still shown")
        XCTAssertEqual(aligner.confidentLineIDs, [10])
        XCTAssertEqual(aligner.nearlyConfidentLineIDs, [11], "a weakly heard line may still lock on a vocal onset")
        XCTAssertEqual(aligner.attemptedLineIDs, [10, 11], "the anchor isn't attempted")
    }

    func testFinalChunkAlignsTheLinesItsAudioEndsOn() async throws {
        let lines = [LyricLine(id: 0, timestamp: 12.0, text: "ka"), LyricLine(id: 1, timestamp: 20.0, text: "ka")]
        // Frame f is track -2 + 0.24 f: line 1's "ka" at 20.8 s is in the newest 2 s a whole chunk holds back.
        let peaks = [63: 14, 64: 4, 95: 14, 96: 4]

        let waiting = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        waiting.peaksForCall = [peaks]
        let midSong = try await LyricsForcedAligner(lines: lines, model: waiting, lineWindow: 3.0, holdBack: 2.0)
            .transcribe(chunk(start: 10.0))
        XCTAssertTrue(midSong.isEmpty, "more audio would follow, so line 1's window isn't covered yet")

        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        model.peaksForCall = [peaks]
        let words = try await LyricsForcedAligner(lines: lines, model: model, lineWindow: 3.0, holdBack: 2.0)
            .transcribe(chunk(start: 10.0, isFinal: true))
        XCTAssertEqual(words.count, 2)
        XCTAssertEqual(words.last?.startTime ?? 0, 20.8, accuracy: 0.01)
    }

    func testFinishRunAlignsAudioTheLastNonFinalChunkHeldBack() async throws {
        let lines = [LyricLine(id: 0, timestamp: 12.0, text: "ka"), LyricLine(id: 1, timestamp: 20.0, text: "ka")]
        // Frame f is track -2 + 0.24 f: line 1's "ka" at 20.8 s is in the newest 2 s the chunk holds back.
        let peaks = [63: 14, 64: 4, 95: 14, 96: 4]
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        model.peaksForCall = [peaks, peaks]
        let aligner = LyricsForcedAligner(lines: lines, model: model, lineWindow: 3.0, holdBack: 2.0)

        let midSong = try await aligner.transcribe(chunk(start: 10.0))
        XCTAssertTrue(midSong.isEmpty)
        XCTAssertTrue(aligner.hasHeldAudio)

        // The track switched away before another chunk, so the held frames are aligned without more audio.
        let words = try aligner.finishRun()
        XCTAssertEqual(words.map(\.sourceLineId), [0, 1])
        XCTAssertEqual(words.last?.startTime ?? 0, 20.8, accuracy: 0.01)
        XCTAssertEqual(aligner.attemptedLineIDs, [0, 1])
        XCTAssertFalse(aligner.hasHeldAudio)

        XCTAssertTrue(try aligner.finishRun().isEmpty)
        XCTAssertEqual(model.windows.count, 1, "held-back frames are reused without re-scoring")
    }

    func testFinishRunScoresAWindowWhoseFinalPredictionFailed() async throws {
        let lines = [LyricLine(id: 0, timestamp: 12.0, text: "ka")]
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        model.failingCalls = [0]
        model.peaksForCall = [[63: 14, 64: 4]]
        let aligner = LyricsForcedAligner(lines: lines, model: model, lineWindow: 3.0, holdBack: 2.0)

        do {
            _ = try await aligner.transcribe(chunk(start: 10.0, isFinal: true))
            XCTFail("the first prediction fails")
        } catch {}
        XCTAssertTrue(aligner.hasHeldAudio, "the unscored window stays pending")

        let words = try aligner.finishRun()
        XCTAssertEqual(words.map(\.sourceLineId), [0])
        XCTAssertEqual(words.first?.startTime ?? 0, 13.12, accuracy: 0.01)
        XCTAssertEqual(model.windows.count, 2)
        XCTAssertEqual(model.windows.first, model.windows.last, "the retained samples are not appended again")
        XCTAssertFalse(aligner.hasHeldAudio)
    }

    func testFinishRunBeforeAGapLeavesAMissAtItsEdgeForTheNextSpan() async throws {
        let lines = [LyricLine(id: 0, timestamp: 2.0, text: "ka"), LyricLine(id: 1, timestamp: 11.5, text: "ka")]
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        // Run 1 frame f is track 0.24 (f - 50): line 0 is heard 1.12 s late, so line 1 may start after 12 s.
        // Run 2 frame f is track 12.1 + 0.24 (f - 50): line 1 is heard at 12.58 s.
        model.peaksForCall = [[63: 14, 64: 4], [52: 14, 53: 4]]
        let aligner = LyricsForcedAligner(lines: lines, model: model, lineWindow: 3.0, holdBack: 2.0)

        _ = try await aligner.transcribe(chunk(start: 0))
        let beforeGap = try aligner.finishRun(continuesAfterGap: true)
        XCTAssertEqual(beforeGap.map(\.sourceLineId), [0], "a match before the gap is kept")
        XCTAssertEqual(aligner.attemptedLineIDs, [0], "line 1's onset window reaches past the gap")

        let afterGap = try await aligner.transcribe(chunk(start: 12.1, isFinal: true, startsNewSpan: true))
        XCTAssertEqual(afterGap.map(\.sourceLineId), [1])
        XCTAssertEqual(afterGap.first?.startTime ?? 0, 12.58, accuracy: 0.01)
        XCTAssertEqual(aligner.attemptedLineIDs, [0, 1])
    }

    func testFinishRunAfterFinalChunkDoesNotScoreAgain() async throws {
        let lines = [LyricLine(id: 0, timestamp: 12.0, text: "ka")]
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        model.peaksForCall = [[63: 14, 64: 4]]
        let aligner = LyricsForcedAligner(lines: lines, model: model, lineWindow: 3.0, holdBack: 2.0)

        _ = try await aligner.transcribe(chunk(start: 10.0, isFinal: true))
        XCTAssertFalse(aligner.hasHeldAudio)
        XCTAssertTrue(try aligner.finishRun().isEmpty)
        XCTAssertEqual(model.windows.count, 1)
    }

    func testFinalChunkRetriesClearLineWhenItsSuccessorCannotFit() async throws {
        let model = FakeAcousticModel(windowSampleCount: 2 * 16000, frameCount: 20)
        let lines = [
            LyricLine(id: 0, timestamp: 10, text: "ka"),
            LyricLine(id: 1, timestamp: 10.6, text: "tonight again"),
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model, lineWindow: 0)
        // The final second supplies 10 frames. The successor alone needs 12 token frames.
        model.peaksForCall = [[12: ka[0], 13: ka[1]]]

        let words = try await aligner.transcribe(AudioSyncManager.AudioChunkRequest(
            samples: [Float](repeating: 0.1, count: 16000), sampleRate: 16000,
            chunkStartTime: 10, playbackRate: 1, isFinal: true
        ))

        XCTAssertEqual(words.map(\.sourceLineId), [0])
        XCTAssertEqual(words.first?.startTime ?? 0, 10.2, accuracy: 0.01)
        XCTAssertEqual(aligner.attemptedLineIDs, [0, 1])
    }

    func testLineSungBeforeCaptureOnAPlayFromTheStartAlignsAfterASeekBack() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        let lines = [0.4, 2.0, 4.0, 40.0].enumerated().map { LyricLine(id: $0, timestamp: $1, text: "ka") }
        let aligner = LyricsForcedAligner(lines: lines, model: model, lineWindow: 3.0, holdBack: 2.0)
        // Seek back to 0: frame f is track -12 + 0.24 f, so "ka" at frames 53-54 is sung at 0.72 s.
        model.peaksForCall = [[:], [53: 14, 54: 4]]

        // Capture starts once the lyrics and model load, after line 0 is sung.
        let first = try await aligner.transcribe(chunk(start: 7.3))
        XCTAssertTrue(first.isEmpty)

        let words = try await aligner.transcribe(chunk(start: 0.0))
        XCTAssertEqual(words.first?.startTime ?? 0, 0.72, accuracy: 0.01)
    }

    func testEngineStartsOverAfterASeek() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        let aligner = LyricsForcedAligner(
            lines: [LyricLine(id: 0, timestamp: 12.0, text: "ka"), LyricLine(id: 1, timestamp: 70.0, text: "ka")],
            model: model, lineWindow: 3.0, holdBack: 2.0
        )
        model.peaksForCall = [[:], [:]]
        _ = try await aligner.transcribe(chunk(start: 10.0))
        // A jump to 60 s: the earlier audio must not be stitched onto the new position.
        _ = try await aligner.transcribe(chunk(start: 60.0))

        let half = 12 * 16000
        XCTAssertEqual(model.windows.count, 2)
        XCTAssertEqual(Set(model.windows[1].prefix(half)).count, 1, "the new run's window is padded, not filled with pre-seek audio")
    }

    func testLatinWordsSplitAtTheirVowelGroups() {
        let cases: [String: [String]] = [
            "tonight": ["to", "night"],
            "away": ["a", "way"],
            "singing": ["sin", "ging"],
            "beautiful": ["beau", "ti", "ful"],
            "mother": ["mo", "ther"],
            "children": ["chil", "dren"],
            "picking": ["pick", "ing"],
            "little": ["lit", "tle"],
            "lyrics": ["ly", "rics"],
            "beyond": ["be", "yond"],
            "selamanya": ["se", "la", "ma", "nya"],
            "bernyanyi": ["ber", "nya", "nyi"],
            "Forever,": ["Fo", "re", "ver,"],
        ]
        for (word, syllables) in cases {
            XCTAssertEqual(LatinSyllabifier.split(word), syllables, word)
        }
    }

    func testNgBeforeAConsonantClosesTheSyllable() {
        XCTAssertEqual(LatinSyllabifier.split("memanggil"), ["me", "mang", "gil"])
        XCTAssertEqual(LatinSyllabifier.split("hungry"), ["hun", "gry"], "an onset pair still wins")
    }

    func testIndonesianRulesSoundEveryVowelAndKeepNgTogether() {
        let cases: [String: [String]] = [
            "Suara": ["Su", "a", "ra"],
            "dia": ["di", "a"],
            "biasa": ["bi", "a", "sa"],
            "kau": ["kau"],
            "pulau": ["pu", "lau"],
            "dengar": ["de", "ngar"],
            "ingin": ["i", "ngin"],
            "memanggil": ["me", "mang", "gil"],
            "bernyanyi": ["ber", "nya", "nyi"],
            "sate": ["sa", "te"],
            "saya": ["sa", "ya"],
        ]
        for (word, syllables) in cases {
            XCTAssertEqual(LatinSyllabifier.split(word, rules: .indonesian), syllables, word)
        }
        XCTAssertEqual(LatinSyllabifier.split("Suara"), ["Sua", "ra"], "standard rules keep a vowel run together")
    }

    func testIndonesianLyricsUseIndonesianRules() {
        let indonesian = ["Dan terjadi lagi", "Kisah lama yang terulang kembali", "Kau terluka lagi", "Dari cinta rumit yang kau jalani"]
        let english = ["And it happened again", "An old story that repeats itself", "You are hurt again"]
        XCTAssertEqual(LatinSyllabifier.Rules.detect(in: indonesian.enumerated().map { LyricLine(id: $0, timestamp: 0, text: $1) }), .indonesian)
        XCTAssertEqual(LatinSyllabifier.Rules.detect(in: english.enumerated().map { LyricLine(id: $0, timestamp: 0, text: $1) }), .standard)
    }

    func testSilentFinalEKeepsAWordWhole() {
        for word in ["love", "smile", "loved", "times", "the", "don't", "strong"] {
            XCTAssertEqual(LatinSyllabifier.split(word), [word], word)
        }
        XCTAssertEqual(LatinSyllabifier.split("wanted"), ["wan", "ted"], "-ted is sounded")
        XCTAssertEqual(LatinSyllabifier.split("roses"), ["ro", "ses"], "-ses is sounded")
    }

    func testSyllablesSpellTheWordsReadingInEachScript() {
        func syllables(_ text: String, _ script: ForcedAlignmentText.Script) -> [String] {
            ForcedAlignmentText.words(for: text, script: script).flatMap {
                ForcedAlignmentText.syllables(of: $0, script: script).map(\.display)
            }
        }
        XCTAssertEqual(syllables("사랑해", .korean), ["사", "랑", "해"])
        XCTAssertEqual(syllables("你好，", .chinese), ["你", "好，"])
        XCTAssertEqual(syllables("(tonight", .latin), ["(to", "night"], "punctuation rides with a syllable")
        XCTAssertTrue(syllables("大好き", .japanese).isEmpty, "a kanji's reading spans several morae")
        XCTAssertTrue(syllables("love", .latin).isEmpty, "one syllable needs no split")

        let word = ForcedAlignmentText.words(for: "beautiful", script: .latin)[0]
        let pieces = ForcedAlignmentText.syllables(of: word, script: .latin)
        XCTAssertEqual(pieces.map(\.letterCount), [4, 2, 3])
        XCTAssertEqual(pieces.map(\.letterCount).reduce(0, +), word.reading.count)
    }

    func testEngineStartsEachSyllableAtItsFirstAlignedLetter() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        let aligner = LyricsForcedAligner(lines: [LyricLine(id: 0, timestamp: 12.0, text: "kaka")], model: model)
        // Frame f is track 10 + 0.24 (f - 50): "ka" at 13.12 s, then "ka" at 13.84 s.
        model.peaksForCall = [[63: 14, 64: 4, 66: 14, 67: 4]]

        let words = try await aligner.transcribe(chunk(start: 10.0))

        let syllables = try XCTUnwrap(words.first?.syllables)
        XCTAssertEqual(syllables.map(\.text), ["ka", "ka"])
        XCTAssertEqual(syllables[0].startTime, words[0].startTime)
        XCTAssertEqual(syllables[1].startTime, 13.84, accuracy: 0.01)
    }

    func testEngineSplitsIndonesianLyricsByIndonesianRules() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        // Earlier lines (sung before this run's audio) only tell the aligner the song is Indonesian.
        let context = ["Dan terjadi lagi", "Kisah lama yang terulang kembali", "Kau terluka lagi", "Dari cinta rumit yang kau jalani"]
        let lines = context.enumerated().map { LyricLine(id: $0, timestamp: Double($0 + 1), text: $1) }
            + [LyricLine(id: 9, timestamp: 12.0, text: "dia")]
        let aligner = LyricsForcedAligner(lines: lines, model: model)
        // "d" "i" at 13.12 s, "a" at 13.84 s.
        model.peaksForCall = [[63: 16, 64: 5, 66: 4]]

        let words = try await aligner.transcribe(chunk(start: 10.0))

        XCTAssertEqual(words.map(\.text), ["dia"])
        XCTAssertEqual(words.first?.syllables?.map(\.text), ["di", "a"])
        XCTAssertEqual(words.first?.syllables?.last?.startTime ?? 0, 13.84, accuracy: 0.01)
    }

    func testEngineIgnoresAudioAtAnotherSampleRate() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        let aligner = LyricsForcedAligner(lines: [LyricLine(id: 0, timestamp: 1, text: "ka")], model: model)
        let words = try await aligner.transcribe(AudioSyncManager.AudioChunkRequest(
            samples: [Float](repeating: 0.1, count: 48000), sampleRate: 48000, chunkStartTime: 0, playbackRate: 1
        ))
        XCTAssertTrue(words.isEmpty)
        XCTAssertTrue(model.windows.isEmpty)
    }

    func testAnchoredUpperBoundMakesLongDeclaredLineReadyAtAnchor() async throws {
        // Line 0 starts at 12.0 s with a 40 s declared duration (end 52.0 s), while line 1 is already
        // locked at 16.5...18.5 s. Committed audio through 20.08 s covers line 0's window ending at 16.5 s
        // instead of waiting for 55.0 s.
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        let lines = [
            LyricLine(id: 0, timestamp: 12.0, duration: 40.0, text: "ka"),
            LyricLine(id: 1, timestamp: 52.0, duration: 2.0, text: "ta"),
        ]
        let aligner = LyricsForcedAligner(
            lines: lines,
            model: model,
            anchors: [1: 16.5...18.5]
        )
        // Frame f is track -2 + 0.24 f, so the word starts at 13.12 s.
        model.peaksForCall = [[63: 14, 64: 4]]

        let words = try await aligner.transcribe(chunk(start: 10.0))
        XCTAssertEqual(words.map(\.text), ["ka"])
        XCTAssertEqual(words.first?.sourceLineId, 0)
        XCTAssertEqual(words.first?.startTime ?? 0, 13.12, accuracy: 0.01)
    }

    func testLongDeclaredLineUsesNextRowForReadinessAndSearchesBeyondIt() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        let lines = [
            LyricLine(id: 0, timestamp: 12, duration: 40, text: "ka"),
            LyricLine(id: 1, timestamp: 16, text: "ka"),
            LyricLine(id: 2, timestamp: 24, text: "ka"),
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model)
        // Second window: frame f is track 6 + 0.24 f. The first "ka" is held past 16 + 3 s.
        model.peaksForCall = [[:], [52: 14, 53: 4, 54: 4, 55: 4, 56: 4, 57: 4, 58: 4, 64: 14, 65: 4]]
        let first = try await aligner.transcribe(chunk(start: 6))
        XCTAssertTrue(first.isEmpty)

        let words = try await aligner.transcribe(chunk(start: 18))
        XCTAssertEqual(words.map(\.sourceLineId), [0], "the second row provides context by 27 s")
        let word = try XCTUnwrap(words.first)
        XCTAssertEqual(word.startTime, 18.48, accuracy: 0.01)
        XCTAssertEqual(word.startTime + word.duration, 20.16, accuracy: 0.01)
    }

    func testAnchorWindowMissedOnSeekRemainsEligibleOnReplay() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        let lines = [
            LyricLine(id: 7, timestamp: 17, text: "ka"),
            LyricLine(id: 8, timestamp: 22, text: "ta"),
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: [8: 15...16])
        model.peaksForCall = [[:], [92: 14, 93: 4]]
        // The LRC start lies in the run, but the entire allowed 14...15 s interval precedes it.
        let missed = try await aligner.transcribe(chunk(start: 16))
        XCTAssertTrue(missed.isEmpty)
        XCTAssertTrue(aligner.attemptedLineIDs.isEmpty)

        // The replay ends at 16 s and covers the whole window before the 17 s LRC start.
        let words = try await aligner.transcribe(chunk(start: 4, isFinal: true))
        XCTAssertEqual(words.map(\.sourceLineId), [7])
        XCTAssertEqual(words.first?.startTime ?? 0, 14.08, accuracy: 0.01)
        XCTAssertEqual(aligner.attemptedLineIDs, [7])
    }

    func testSubFrameOverlapWithAnchorCappedWindowDoesNotMarkLineDone() async throws {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        let lines = [
            LyricLine(id: 7, timestamp: 17, text: "ka"),
            LyricLine(id: 8, timestamp: 22, text: "ta"),
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: [8: 15...16])
        model.peaksForCall = [[:], [92: 14, 93: 4]]
        // Overlap with the 14...15 s effective window is only 0.05 s (< 1 frame of 0.24 s);
        // align() cannot score a single frame so line 7 must remain eligible on replay.
        let missed = try await aligner.transcribe(chunk(start: 14.95))
        XCTAssertTrue(missed.isEmpty)
        XCTAssertTrue(aligner.attemptedLineIDs.isEmpty)

        let words = try await aligner.transcribe(chunk(start: 4, isFinal: true))
        XCTAssertEqual(words.map(\.sourceLineId), [7])
        XCTAssertEqual(aligner.attemptedLineIDs, [7])
    }

    func testConsecutiveLongDeclaredRowsWaitForCoveredContextBeforeCommitting() async throws {
        // Two consecutive long-duration rows (L0 at 12 s dur 40 s, L1 at 16 s dur 40 s) followed by
        // normal row L2 at 17 s (so L1 reaches readyAt = 17 + 3 = 20 s inside chunk 1's 20.08 s coverage,
        // exercising the batch-pruning loop while L1's own 59 s search window is still uncovered).
        let k = try XCTUnwrap(ForcedAlignmentText.vocabulary["k"])
        let a = try XCTUnwrap(ForcedAlignmentText.vocabulary["a"])
        let t = try XCTUnwrap(ForcedAlignmentText.vocabulary["t"])
        let n = try XCTUnwrap(ForcedAlignmentText.vocabulary["n"])
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        let lines = [
            LyricLine(id: 0, timestamp: 12, duration: 40, text: "ka"),
            LyricLine(id: 1, timestamp: 16, duration: 40, text: "ta"),
            LyricLine(id: 2, timestamp: 17, text: "na"),
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model)
        // Window 1 (start 10, frame f = -2 + 0.24 f, retained frames 50..91 -> 10.0..20.08 s):
        //   L0 "k" at frame 90 (19.60 s), "a" starts at frame 91 (19.84 s).
        // Window 2 (start 22, frame f = 10 + 0.24 f, retained frames 42..91 -> 20.08..32.08 s):
        //   L0 sustained "a" through frame 45 (20.80 s), L1 "ta" at frames 60..61 (24.40 s), L2 "na" at frames 70..71 (26.80 s).
        model.peaksForCall = [
            [90: k, 91: a],
            [42: a, 43: a, 44: a, 45: a, 60: t, 61: a, 70: n, 71: a],
        ]
        let first = try await aligner.transcribe(chunk(start: 10))
        XCTAssertTrue(first.isEmpty, "L0 must wait while ready context line L1 still has uncovered audio")
        XCTAssertTrue(aligner.attemptedLineIDs.isEmpty)

        let second = try await aligner.transcribe(chunk(start: 22))
        let l0Word = try XCTUnwrap(second.first { $0.sourceLineId == 0 })
        let l1Word = try XCTUnwrap(second.first { $0.sourceLineId == 1 })
        XCTAssertEqual(l0Word.startTime, 19.60, accuracy: 0.05)
        XCTAssertEqual(l1Word.startTime, 24.40, accuracy: 0.05)
    }

    func testLongLineNextToLaterAnchorWaitsUntilAnchorCapIsCovered() async throws {
        // L0 fetched at 12 s with 40 s duration; L1 fetched at 16 s is anchored at 23..25 s.
        // L0's readyAt is 19 s, but its anchor-capped windowEnd is 23 s. Chunk 1 (coveredEnd 20.08 s)
        // must not commit L0 early via done.contains(1); chunk 2 captures L0's onset at 21.52 s.
        let k = try XCTUnwrap(ForcedAlignmentText.vocabulary["k"])
        let a = try XCTUnwrap(ForcedAlignmentText.vocabulary["a"])
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 100)
        let lines = [
            LyricLine(id: 0, timestamp: 12, duration: 40, text: "ka"),
            LyricLine(id: 1, timestamp: 16, text: "ta"),
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: [1: 23...25])
        // Window 2 (frame f = 10 + 0.24 f): frame 48 is 21.52 s.
        model.peaksForCall = [
            [:],
            [48: k, 49: a],
        ]

        let first = try await aligner.transcribe(chunk(start: 10))
        XCTAssertTrue(first.isEmpty, "must wait until anchor-capped windowEnd (23 s) is covered")
        XCTAssertTrue(aligner.attemptedLineIDs.isEmpty)

        let second = try await aligner.transcribe(chunk(start: 22))
        let word = try XCTUnwrap(second.first { $0.sourceLineId == 0 })
        XCTAssertEqual(word.startTime, 21.52, accuracy: 0.05)
    }

    func testModelInstallVerifiesTheArchiveAndReplacesAStaleCompiledModel() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = try makeModelArchive(in: root)
        let digest = try AppUpdateService.sha256Hex(ofFileAt: archive)

        let models = root.appendingPathComponent("Models")
        let stale = models.appendingPathComponent(LyricsAlignerModel.compiledName)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)

        XCTAssertThrowsError(try LyricsAlignerModel.install(archive: archive, expectedSHA256: String(repeating: "0", count: 64), into: models))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stale.path), "a bad archive changes nothing")
        XCTAssertFalse(LyricsAlignerModel.isLegacyInstalled(in: models.appendingPathComponent("none")))

        try LyricsAlignerModel.install(archive: archive, expectedSHA256: digest, into: models)
        let installed = models.appendingPathComponent("\(LyricsAlignerModel.packageName)/Manifest.json")
        XCTAssertEqual(try String(contentsOf: installed, encoding: .utf8), "weights")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path), "the old compiled model must be rebuilt from the new package")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: models.path), [LyricsAlignerModel.packageName])
    }

    func testModelInstallPublishesCompiledModelWithoutKeepingSourcePackage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = try makeModelArchive(in: root)
        let digest = try AppUpdateService.sha256Hex(ofFileAt: archive)
        let models = root.appendingPathComponent("Models")
        let package = models.appendingPathComponent(LyricsAlignerModel.packageName)
        let compiled = models.appendingPathComponent(LyricsAlignerModel.compiledName)

        // Pre-populate a legacy .mlpackage to confirm install removes redundant source packages too.
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("legacy".utf8).write(to: package.appendingPathComponent("Manifest.json"))

        try LyricsAlignerModel.install(archive: archive, expectedSHA256: digest, into: models, compile: { source, output in
            let manifest = try String(contentsOf: source.appendingPathComponent("Manifest.json"), encoding: .utf8)
            try Data("compiled \(manifest)".utf8).write(to: output)
        })

        XCTAssertFalse(FileManager.default.fileExists(atPath: package.path))
        XCTAssertEqual(try String(contentsOf: compiled, encoding: .utf8), "compiled weights")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: models.path), [compiled.lastPathComponent])
        XCTAssertTrue(LyricsAlignerModel.isLegacyInstalled(in: models))
    }

    func testPrepareCompiledModelCompilesAndRemovesRedundantPackage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("Models")
        let package = models.appendingPathComponent(LyricsAlignerModel.packageName)
        let compiled = models.appendingPathComponent(LyricsAlignerModel.compiledName)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: package.appendingPathComponent("Manifest.json"))

        // If compilation fails, the source package must remain intact for a retry.
        XCTAssertNil(LyricsAlignerModel.prepareCompiledModel(in: models, compile: { _ in
            throw CocoaError(.fileWriteNoPermission)
        }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: package.path))

        let prepared = LyricsAlignerModel.prepareCompiledModel(in: models, compile: { _ in
            let tempCompiled = root.appendingPathComponent("temp-\(UUID().uuidString).mlmodelc")
            try FileManager.default.createDirectory(at: tempCompiled, withIntermediateDirectories: true)
            try Data("compiled-weights".utf8).write(to: tempCompiled.appendingPathComponent("weights.bin"))
            return tempCompiled
        })

        XCTAssertEqual(prepared?.standardizedFileURL, compiled.standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: compiled.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: package.path))
        XCTAssertTrue(LyricsAlignerModel.isLegacyInstalled(in: models))
    }

    func testLegacyPackageIsCleanedUpWhenCompiledModelAlreadyExists() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("Models")
        let package = models.appendingPathComponent(LyricsAlignerModel.packageName)
        let compiled = models.appendingPathComponent(LyricsAlignerModel.compiledName)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("legacy-package-bytes".utf8).write(to: package.appendingPathComponent("Manifest.json"))
        try FileManager.default.createDirectory(at: compiled, withIntermediateDirectories: true)
        try Data("compiled-bytes".utf8).write(to: compiled.appendingPathComponent("weights.bin"))

        let prepared = LyricsAlignerModel.prepareCompiledModel(in: models, compile: { _ in
            XCTFail("must not recompile when compiled model already exists")
            throw CocoaError(.fileNoSuchFile)
        })

        XCTAssertEqual(prepared?.standardizedFileURL, compiled.standardizedFileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: package.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: compiled.path))
        XCTAssertTrue(LyricsAlignerModel.isLegacyInstalled(in: models))
    }

    func testModelInstallRestoresExistingArtifactsWhenPreparationOrSwapFails() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = try makeModelArchive(in: root)
        let digest = try AppUpdateService.sha256Hex(ofFileAt: archive)
        let models = root.appendingPathComponent("Models")
        let package = models.appendingPathComponent(LyricsAlignerModel.packageName)
        let compiled = models.appendingPathComponent(LyricsAlignerModel.compiledName)
        let oldManifest = package.appendingPathComponent("Manifest.json")
        let oldWeights = compiled.appendingPathComponent("weights")
        for artifact in [package, compiled] {
            try FileManager.default.createDirectory(at: artifact, withIntermediateDirectories: true)
        }
        try Data("previous package".utf8).write(to: oldManifest)
        try Data("previous compiled model".utf8).write(to: oldWeights)

        let backupFailure = FailingModelMoveFileManager { source, _ in source.path == compiled.path }
        let compiledReplacementFailure = FailingModelMoveFileManager { source, destination in
            destination.path == compiled.path && source.deletingLastPathComponent().lastPathComponent.hasPrefix(".staging-")
        }
        let compile: (URL, URL) throws -> Void = { _, output in
            try Data("new compiled model".utf8).write(to: output)
        }
        let failCompilation: (URL, URL) throws -> Void = { _, output in
            try Data("partial compilation".utf8).write(to: output)
            throw CocoaError(.fileWriteNoPermission)
        }
        let failureCases: [(FileManager, (URL, URL) throws -> Void)] = [
            (.default, failCompilation),
            (backupFailure, compile),
            (compiledReplacementFailure, compile),
        ]
        for (fileManager, prepare) in failureCases {
            XCTAssertThrowsError(
                try LyricsAlignerModel.install(archive: archive, expectedSHA256: digest, into: models, fileManager: fileManager, compile: prepare)
            ) { error in
                XCTAssertEqual((error as? CocoaError)?.code, .fileWriteNoPermission)
            }

            XCTAssertEqual(try String(contentsOf: oldManifest, encoding: .utf8), "previous package")
            XCTAssertEqual(try String(contentsOf: oldWeights, encoding: .utf8), "previous compiled model")
            XCTAssertEqual(
                try Set(fileManager.contentsOfDirectory(atPath: models.path)),
                Set([LyricsAlignerModel.packageName, LyricsAlignerModel.compiledName])
            )
        }
    }

    private func makeModelArchive(in root: URL) throws -> URL {
        let source = root.appendingPathComponent("src/\(LyricsAlignerModel.packageName)")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: source.appendingPathComponent("Manifest.json"))
        let archive = root.appendingPathComponent("model.zip")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--keepParent", source.path, archive.path]
        try ditto.run()
        ditto.waitUntilExit()
        XCTAssertEqual(ditto.terminationStatus, 0)
        return archive
    }

    private final class FailingModelMoveFileManager: FileManager, @unchecked Sendable {
        private let shouldFail: (URL, URL) -> Bool

        init(shouldFail: @escaping (URL, URL) -> Bool) {
            self.shouldFail = shouldFail
            super.init()
        }

        override func moveItem(at srcURL: URL, to dstURL: URL) throws {
            if shouldFail(srcURL, dstURL) { throw CocoaError(.fileWriteNoPermission) }
            try super.moveItem(at: srcURL, to: dstURL)
        }
    }

    func testAcousticModelCacheReusesModelAcrossTracksAndInvalidatesOnChangeOrRelease() throws {
        let cache = AcousticModelCache()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LyricsAligner.mlmodelc")
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        var loadCount = 0

        let first = try XCTUnwrap(cache.load(compiledURL: url, modificationDate: t1) { _ in
            loadCount += 1
            return FakeAcousticModel(windowSampleCount: 16000, frameCount: 50)
        })
        let second = try XCTUnwrap(cache.load(compiledURL: url, modificationDate: t1) { _ in
            loadCount += 1
            return FakeAcousticModel(windowSampleCount: 16000, frameCount: 50)
        })
        XCTAssertEqual(loadCount, 1, "same URL and modification date must reuse the cached acoustic model")
        XCTAssertIdentical(first, second)

        let reloadedAfterMod = try XCTUnwrap(cache.load(compiledURL: url, modificationDate: t2) { _ in
            loadCount += 1
            return FakeAcousticModel(windowSampleCount: 16000, frameCount: 50)
        })
        XCTAssertEqual(loadCount, 2, "a changed modification date must reload the acoustic model")
        XCTAssertNotIdentical(first, reloadedAfterMod)

        cache.invalidate()
        let reloadedAfterInvalidate = try XCTUnwrap(cache.load(compiledURL: url, modificationDate: t2) { _ in
            loadCount += 1
            return FakeAcousticModel(windowSampleCount: 16000, frameCount: 50)
        })
        XCTAssertEqual(loadCount, 3, "explicit invalidation must release and reload the cached model")
        XCTAssertNotIdentical(reloadedAfterMod, reloadedAfterInvalidate)
    }

    func testConcurrentAcousticModelLoadsShareTheBlockedLoader() {
        let cache = AcousticModelCache()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LyricsAligner.mlmodelc")
        let date = Date()
        let model = FakeAcousticModel(windowSampleCount: 16000, frameCount: 50)
        let firstStarted = expectation(description: "First loader started")
        let firstFinished = expectation(description: "First lookup returned")
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let first = cache.load(compiledURL: url, modificationDate: date) { _ in
                firstStarted.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
                return model
            }
            XCTAssertIdentical(first, model)
            firstFinished.fulfill()
        }
        wait(for: [firstStarted], timeout: 2)

        let secondStarted = expectation(description: "Concurrent lookup started")
        let secondFinished = expectation(description: "Concurrent lookup returned")
        let duplicateLoad = expectation(description: "Concurrent lookup invoked its loader")
        duplicateLoad.isInverted = true
        DispatchQueue.global().async {
            secondStarted.fulfill()
            let second = cache.load(compiledURL: url, modificationDate: date) { _ in
                duplicateLoad.fulfill()
                return FakeAcousticModel(windowSampleCount: 16000, frameCount: 50)
            }
            XCTAssertIdentical(second, model)
            secondFinished.fulfill()
        }
        wait(for: [secondStarted], timeout: 2)
        wait(for: [duplicateLoad], timeout: 0.1)
        release.signal()
        wait(for: [firstFinished, secondFinished], timeout: 2)
    }

    func testInvalidatingDuringAnAcousticModelLoadPreventsStalePublication() {
        let cache = AcousticModelCache()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LyricsAligner.mlmodelc")
        let date = Date()
        let started = expectation(description: "Loader started")
        let finished = expectation(description: "Invalidated load finished")
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = cache.load(compiledURL: url, modificationDate: date) { _ in
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
                return FakeAcousticModel(windowSampleCount: 16000, frameCount: 50)
            }
            finished.fulfill()
        }
        wait(for: [started], timeout: 2)
        cache.invalidate()
        release.signal()
        wait(for: [finished], timeout: 2)

        let replacement = FakeAcousticModel(windowSampleCount: 16000, frameCount: 50)
        XCTAssertIdentical(cache.load(compiledURL: url, modificationDate: date) { _ in replacement }, replacement)
    }

    func testFailedAcousticModelReloadEvictsThePreviousVersion() {
        let cache = AcousticModelCache()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LyricsAligner.mlmodelc")
        let date = Date()
        weak var previous: FakeAcousticModel?
        _ = cache.load(compiledURL: url, modificationDate: date) { _ in
            let model = FakeAcousticModel(windowSampleCount: 16000, frameCount: 50)
            previous = model
            return model
        }
        XCTAssertNotNil(previous)
        XCTAssertNil(cache.load(compiledURL: url, modificationDate: date.addingTimeInterval(1)) { _ in nil })
        XCTAssertNil(previous, "A failed reload must release the stale model")
    }

    private func offsetSong(
        sungAt onsets: [Double],
        rawAt timestamps: [Double],
        captureStart: Double = 0,
        repeatsAt repeats: [Double] = []
    ) -> (LyricsForcedAligner, FakeAcousticModel) {
        let texts = ["ka", "fi", "mu", "so", "te", "no"]
        let lines = timestamps.enumerated().map { LyricLine(id: $0, timestamp: $1, text: texts[$0]) }
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        for index in 0..<4 {
            let windowStart = captureStart + Double(index - 1) * 12
            var peaks: [Int: Int] = [:]
            for (line, onset) in Array(onsets.enumerated()) + Array(repeats.enumerated()) {
                let start = Int(((onset - windowStart) * 50).rounded())
                for (letter, token) in ForcedAlignmentText.words(for: texts[line], script: .latin)[0].tokenIDs.enumerated() {
                    peaks[start + letter] = token
                }
            }
            model.peaksForCall.append(peaks)
        }
        return (LyricsForcedAligner(lines: lines, model: model), model)
    }

    private func sessionWithMisses(_ missedLyrics: [String], laterShift: Double) -> LyricsForcedAligner {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let missed = missedLyrics.enumerated().map { LyricLine(id: $0 + 2, timestamp: 37 + Double($0 * 3), text: $1) }
        let lines = [
            LyricLine(id: 0, timestamp: 12, text: "ka"),
            LyricLine(id: 1, timestamp: 15, text: "fi"),
            LyricLine(id: 18, timestamp: 16, text: ""),
        ] + missed + [
            LyricLine(id: 19, timestamp: (missed.last?.timestamp ?? 37) + 1, text: ""),
            LyricLine(id: 20, timestamp: 80, text: "mu"),
            LyricLine(id: 21, timestamp: 83, text: "so"),
        ]
        let vocals = [(17.5, "ka"), (20.5, "fi"), (80 + laterShift, "mu"), (83 + laterShift, "so")]
        for index in 0..<7 {
            let windowStart = 4 + Double(index * 12)
            var peaks: [Int: Int] = [:]
            for (onset, lyric) in vocals {
                let firstFrame = Int(((onset - windowStart) * 50).rounded())
                for (letter, token) in ForcedAlignmentText.words(for: lyric, script: .latin)[0].tokenIDs.enumerated() {
                    peaks[firstFrame + letter] = token
                }
            }
            model.peaksForCall.append(peaks)
        }
        return LyricsForcedAligner(lines: lines, model: model)
    }

    func testPriorUnlockedLineGuidesSearchBeyondRawLRCWindowAndFallsBackWhenOff() async throws {
        // Raw LRC puts line 0 at 1.0 s, but Pass 1 heard it at 7.0 s (outside the ±3 s raw window).
        // With `priorLines`, Pass 2 expands to cover 7.0 s and uses its word intervals directly.
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // Window for chunk(start: 0, isFinal: true) covers [-12 s, 12 s]; track time t -> frame 600 + t * 50.
        model.peaksForCall = [[950: 14, 951: 4]] // 7.00 s
        let rawLine = LyricLine(id: 0, timestamp: 1.0, text: "ka")
        let priorLine = LyricLine(
            id: 0,
            timestamp: 7.0,
            duration: 0.2,
            text: "ka",
            words: [WordTimestamp(timestamp: 7.0, duration: 0.2, text: "ka")]
        )
        let aligner = LyricsForcedAligner(lines: [rawLine], model: model, priorLines: [0: priorLine], lineWindow: 3.0)

        let words = try await aligner.transcribe(chunk(start: 0, isFinal: true))
        XCTAssertEqual(words.map(\.sourceLineId), [0])
        XCTAssertEqual(words.first?.startTime ?? 0, 7.0, accuracy: 0.02)
    }

    func testBracketBetweenLockedAnchorsSearchesFullGapWhenRawLRCIsOff() async throws {
        // Anchors at id=0 (1.0...1.2) and id=2 (11.0...11.2) bracket id=1.
        // Raw LRC puts id=1 at 2.0 s, but the actual vocal is at 9.5 s (> 3 s past raw LRC, still inside [1.2, 11.0]).
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // Track time 9.5 s -> frame 600 + 475 = 1075.
        model.peaksForCall = [[1075: 14, 1076: 4]]
        let lines = [
            LyricLine(id: 0, timestamp: 1.0, text: "ka"),
            LyricLine(id: 1, timestamp: 2.0, text: "ka"),
            LyricLine(id: 2, timestamp: 11.0, text: "ka"),
        ]
        let aligner = LyricsForcedAligner(
            lines: lines,
            model: model,
            anchors: [0: 1.0...1.2, 2: 11.0...11.2],
            lineWindow: 3.0
        )

        let words = try await aligner.transcribe(chunk(start: 0, isFinal: true))
        XCTAssertEqual(words.map(\.sourceLineId), [1])
        XCTAssertEqual(words.first?.startTime ?? 0, 9.5, accuracy: 0.02)
    }

    func testNeedsAudioSkipsAlreadyLockedStretchesFarFromUnlockedLines() {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let lines = [
            LyricLine(id: 0, timestamp: 10, text: "ka"),
            LyricLine(id: 1, timestamp: 20, text: "ka"),
            LyricLine(id: 2, timestamp: 80, text: "ka"),
        ]
        // Pass 1 (no anchors): always needs audio.
        let pass1 = LyricsForcedAligner(lines: lines, model: model)
        XCTAssertTrue(pass1.needsAudio(from: 0, to: 12))

        // Pass 2: lines 0 and 1 are locked, only line 2 at 80 s is unlocked.
        let pass2 = LyricsForcedAligner(lines: lines, model: model, anchors: [0: 10...12, 1: 20...22])
        XCTAssertFalse(pass2.needsAudio(from: 0, to: 12), "chunk far before unlocked line should be skipped")
        XCTAssertFalse(pass2.needsAudio(from: 12, to: 24), "chunk covering only locked lines should be skipped")
        XCTAssertTrue(pass2.needsAudio(from: 66, to: 78), "leading context chunk before unlocked line must be scored")
        XCTAssertTrue(pass2.needsAudio(from: 78, to: 90), "chunk covering unlocked line must be scored")
        XCTAssertTrue(pass2.needsAudio(from: 89, to: 101), "chunk within hold-back after window end must be scored")
        XCTAssertFalse(pass2.needsAudio(from: 95, to: 107), "chunk well past window end + hold-back should be skipped")
    }

    func testShortCTCWordFollowedByTrailingBlanksExtendsThroughHeldNoteOnCompressedMix() async throws {
        let k = try XCTUnwrap(ForcedAlignmentText.vocabulary["k"])
        let a = try XCTUnwrap(ForcedAlignmentText.vocabulary["a"])
        let t = try XCTUnwrap(ForcedAlignmentText.vocabulary["t"])
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // Window starts at -12 s (0.02 s/frame): "ka" peaks at 2.00..2.04 s (frames 700..701) followed by
        // trailing blank frames during the held note; "ta" peaks at 3.50..3.54 s (frames 775..776).
        model.peaksForCall = [[700: k, 701: a, 775: t, 776: a]]
        let lines = [
            LyricLine(id: 0, timestamp: 2.0, text: "ka"),
            LyricLine(id: 1, timestamp: 3.5, text: "ta"),
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model)
        let heard = try await aligner.transcribe(chunk(start: 0, isFinal: true))
        XCTAssertEqual(heard.map(\.text), ["ka", "ta"])
        XCTAssertEqual(heard[0].duration, 0.04, accuracy: 0.001)

        // Compressed mix (< 15 dB dynamic range): 0.08 floor, 0.6 onset at 2.00..2.04 s, 0.22 held note
        // until 3.20 s, 0.08 quiet gap until 3.50 s, and 0.5 for "ta" at 3.50..3.54 s.
        let sampleRate = 16000.0
        func tone(_ seconds: Double, amplitude: Float) -> [Float] {
            (0..<Int(seconds * sampleRate)).map { amplitude * sin(2 * .pi * 440 * Float($0) / Float(sampleRate)) }
        }
        var envelope = VocalEnvelope()
        let samples = tone(2.0, amplitude: 0.08)
            + tone(0.04, amplitude: 0.6)
            + tone(1.16, amplitude: 0.22)
            + tone(0.30, amplitude: 0.08)
            + tone(0.04, amplitude: 0.5)
            + tone(2.46, amplitude: 0.08)
        envelope.append(mid: samples, side: [], sampleRate: sampleRate, startTime: 0, rate: 1)

        let refined = WaveformTimingRefiner.refine(heard, envelope: envelope, timingError: 0.06).words
        XCTAssertEqual(refined.count, 2)
        XCTAssertEqual(refined[0].endTime, 3.20, accuracy: 0.04)
        XCTAssertLessThan(refined[0].endTime, refined[1].startTime)
        XCTAssertEqual(refined[1].endTime, 3.54, accuracy: 0.01)
    }

    private func alignTargetWithAnchoredOffsets(
        _ offsets: [Double],
        strongDecoyTime: Double? = nil,
        targetPeakTime: Double
    ) async throws -> [RecognizedAudioWord] {
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let chunkStart = 34.0
        var peaks: [Int: Int] = [:]
        var weakFrames: Set<Int> = []
        let targetFrame = 600 + Int(((targetPeakTime - chunkStart) * 50).rounded())
        peaks[targetFrame] = 14
        peaks[targetFrame + 1] = 4
        if let decoyTime = strongDecoyTime {
            let decoyFrame = 600 + Int(((decoyTime - chunkStart) * 50).rounded())
            peaks[decoyFrame] = 14
            peaks[decoyFrame + 1] = 4
            weakFrames.formUnion([targetFrame, targetFrame + 1])
            model.weakLogProbability = -1
        }
        model.peaksForCall = [peaks]
        model.weakFrames = weakFrames

        var lines: [LyricLine] = []
        var anchors: [Int: ClosedRange<Double>] = [:]
        for (index, offset) in offsets.enumerated() {
            let timestamp = 10.0 + Double(index * 5)
            lines.append(LyricLine(id: index, timestamp: timestamp, text: "ka"))
            anchors[index] = (timestamp + offset)...(timestamp + offset + 0.2)
        }
        let targetID = offsets.count
        lines.append(LyricLine(id: targetID, timestamp: 40.0, text: "ka"))
        lines.append(LyricLine(id: targetID + 1, timestamp: 40.5, text: " "))

        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: anchors)
        return try await aligner.transcribe(chunk(start: chunkStart, isFinal: true))
    }

    func testSearchWindowKeepsFullThreeSecondsWithFewerThanFourLocks() async throws {
        // 3 locked offsets with tight MAD = 0.05 s and median = 1.0 s -> still uses full ±3.0 s window.
        let words = try await alignTargetWithAnchoredOffsets(
            [0.95, 1.00, 1.05],
            targetPeakTime: 38.2 // 40.0 + 1.0 - 2.8 s (outside ±1.5 s, inside ±3.0 s)
        )
        XCTAssertEqual(words.map(\.sourceLineId), [3])
        XCTAssertEqual(words.first?.startTime ?? 0, 38.2, accuracy: 0.02)
    }

    func testSearchWindowNarrowsToOneSecondWhenFourLocksAreTightlyClustered() async throws {
        // 4 locked offsets [0.95, 0.95, 1.05, 1.05]: median = 1.0 s, MAD = 0.05 s -> clamp(0.15, 1.0, 3.0) = 1.0 s.
        // Local offset around line 4 is 1.0 s (center = 41.0 s), so ±1.0 s covers [40.0, 42.5].
        // A strong decoy at 39.5 s (-1.5 s) falls outside ±1.0 s; the weaker target at 40.2 s (-0.8 s) wins.
        let words = try await alignTargetWithAnchoredOffsets(
            [0.95, 0.95, 1.05, 1.05],
            strongDecoyTime: 39.5,
            targetPeakTime: 40.2
        )
        XCTAssertEqual(words.map(\.sourceLineId), [4])
        XCTAssertEqual(words.first?.startTime ?? 0, 40.2, accuracy: 0.02)
    }

    func testSearchWindowUsesThreeTimesMADForModeratelySpreadLocks() async throws {
        // 4 locked offsets [0.5, 1.5, 0.5, 1.5]: median = 1.0 s, MAD = 0.5 s -> clamp(1.5, 1.0, 3.0) = 1.5 s.
        // Local offset around line 4 (last 3: [1.5, 0.5, 1.5]) is 1.5 s (center = 41.5 s), so ±1.5 s covers [40.0, 43.5].
        // A strong decoy at 39.5 s (-2.0 s) falls outside ±1.5 s; the weaker target at 40.2 s (-1.3 s) wins.
        let words = try await alignTargetWithAnchoredOffsets(
            [0.5, 1.5, 0.5, 1.5],
            strongDecoyTime: 39.5,
            targetPeakTime: 40.2
        )
        XCTAssertEqual(words.map(\.sourceLineId), [4])
        XCTAssertEqual(words.first?.startTime ?? 0, 40.2, accuracy: 0.02)
    }

    func testIntroAndAnchorBracketRulesStayIntactWhenSearchWindowNarrows() async throws {
        // Intro rule: line 0 at 6.0 s (<= maxIntroStart) keeps rawStart = 0 even with 4 tight later locks (MAD = 0.05 s).
        let introModel = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        introModel.peaksForCall = [[650: 14, 651: 4]] // 1.0 s in chunk(start: 0)
        let introLines = [
            LyricLine(id: 0, timestamp: 6.0, text: "ka"),
            LyricLine(id: 1, timestamp: 20.0, text: "ka"),
            LyricLine(id: 2, timestamp: 25.0, text: "ka"),
            LyricLine(id: 3, timestamp: 30.0, text: "ka"),
            LyricLine(id: 4, timestamp: 35.0, text: "ka"),
        ]
        let introAnchors: [Int: ClosedRange<Double>] = [
            1: 20.95...21.15,
            2: 25.95...26.15,
            3: 31.05...31.25,
            4: 36.05...36.25,
        ]
        let introAligner = LyricsForcedAligner(lines: introLines, model: introModel, anchors: introAnchors)
        let introWords = try await introAligner.transcribe(chunk(start: 0, isFinal: true))
        XCTAssertEqual(introWords.map(\.sourceLineId), [0])
        XCTAssertEqual(introWords.first?.startTime ?? 0, 1.0, accuracy: 0.02)

        // Anchor bracket rule: 4 tight anchors (MAD = 0.05 s) still widen a bracketed line to lowerBound...upperBound.
        let bracketModel = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // chunk(start: 10) -> track 19.5 s is frame 600 + 9.5 * 50 = 1075.
        bracketModel.peaksForCall = [[1075: 14, 1076: 4]]
        let bracketLines = [
            LyricLine(id: 0, timestamp: 2.0, text: "ka"),
            LyricLine(id: 1, timestamp: 5.0, text: "ka"),
            LyricLine(id: 2, timestamp: 10.0, text: "ka"),
            LyricLine(id: 3, timestamp: 12.0, text: "ka"),
            LyricLine(id: 4, timestamp: 22.0, text: "ka"),
        ]
        let bracketAnchors: [Int: ClosedRange<Double>] = [
            0: 1.95...2.15,
            1: 4.95...5.15,
            2: 10.05...10.25,
            4: 22.05...22.25,
        ]
        let bracketAligner = LyricsForcedAligner(lines: bracketLines, model: bracketModel, anchors: bracketAnchors)
        let bracketWords = try await bracketAligner.transcribe(chunk(start: 10, isFinal: true))
        XCTAssertEqual(bracketWords.map(\.sourceLineId), [3])
        XCTAssertEqual(bracketWords.first?.startTime ?? 0, 19.5, accuracy: 0.02)
    }

    func testRepeatOfLockedLineReceivesShiftedWordPriorsAndIgnoresDecoyOutsideBand() async throws {
        let t = try XCTUnwrap(ForcedAlignmentText.vocabulary["t"])
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let lines = [
            LyricLine(id: 0, timestamp: 2.0, text: "Ka, ta!"),
            LyricLine(id: 1, timestamp: 6.0, text: ""),
            LyricLine(id: 2, timestamp: 15.0, text: "ka ta"),
        ]
        // Chunk 1 ([-12, 12] s): "Ka," at 3.0 s (frame 750) and "ta!" at 5.5 s (frame 875), offset +1.0 s.
        // Chunk 2 ([0, 24] s): repeat "ka" at 16.0 s (frame 800). Strong decoy "ta" at 17.2 s (frame 860)
        // is outside the shifted [17.50...19.54] s band; real "ta" at 18.8 s (frame 940) is inside it.
        // The decoy also sits past "ka"'s band, so the leading wildcard cannot trade "ka" onto it.
        model.peaksForCall = [
            [750: 14, 751: 4, 875: t, 876: 4],
            [800: 14, 801: 4, 860: t, 861: 4, 940: t, 941: 4],
        ]
        model.weakFrames = [940, 941]
        model.weakLogProbability = -1
        let aligner = LyricsForcedAligner(lines: lines, model: model)

        let first = try await aligner.transcribe(chunk(start: 0))
        XCTAssertEqual(first.map(\.sourceLineId), [0, 0])
        XCTAssertEqual(aligner.confidentLineIDs, [0])

        let second = try await aligner.transcribe(chunk(start: 12, isFinal: true))
        XCTAssertEqual(second.map(\.sourceLineId), [2, 2])
        XCTAssertEqual(second.first?.startTime ?? 0, 16.0, accuracy: 0.02)
        XCTAssertEqual(second.last?.startTime ?? 0, 18.8, accuracy: 0.02)
    }

    func testLineWithSourceWordIntervalsKeepsSourcePriorsOverLockedRepeat() async throws {
        let t = try XCTUnwrap(ForcedAlignmentText.vocabulary["t"])
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let lines = [
            LyricLine(id: 0, timestamp: 2.0, text: "ka ta"),
            LyricLine(id: 1, timestamp: 6.0, text: ""),
            LyricLine(
                id: 2,
                timestamp: 15.0,
                text: "ka ta",
                words: [
                    WordTimestamp(timestamp: 15.0, duration: 0.04, text: "ka "),
                    WordTimestamp(timestamp: 18.0, duration: 0.04, text: "ta"),
                ]
            ),
        ]
        // Line 0 locks with "ka" at 3.0 s and "ta" at 4.5 s (relative +1.5 s).
        // Line 2 has its own source priors putting "ta" at +3.0 s (19.0 s after +1.0 s offset).
        // Strong decoy "ta" at 17.5 s (frame 875) sits at the repeat prior, outside source [18.0...20.04] s.
        model.peaksForCall = [
            [750: 14, 751: 4, 825: t, 826: 4],
            [800: 14, 801: 4, 875: t, 876: 4, 950: t, 951: 4],
        ]
        model.weakFrames = [950, 951]
        model.weakLogProbability = -1
        let aligner = LyricsForcedAligner(lines: lines, model: model)

        _ = try await aligner.transcribe(chunk(start: 0))
        XCTAssertEqual(aligner.confidentLineIDs, [0])

        let second = try await aligner.transcribe(chunk(start: 12, isFinal: true))
        XCTAssertEqual(second.map(\.sourceLineId), [2, 2])
        XCTAssertEqual(second.first?.startTime ?? 0, 16.0, accuracy: 0.02)
        XCTAssertEqual(second.last?.startTime ?? 0, 19.0, accuracy: 0.02)
    }

    func testMismatchedTextOrWordCountDoesNotReceiveRepeatPriors() async throws {
        let t = try XCTUnwrap(ForcedAlignmentText.vocabulary["t"])
        let f = try XCTUnwrap(ForcedAlignmentText.vocabulary["f"])
        let n = try XCTUnwrap(ForcedAlignmentText.vocabulary["n"])
        let d = try XCTUnwrap(ForcedAlignmentText.vocabulary["d"])

        // 1. Different normalized text with the same word count ("ka fi" vs locked "ka ta").
        do {
            let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
            let lines = [
                LyricLine(id: 0, timestamp: 2.0, text: "ka ta"),
                LyricLine(id: 1, timestamp: 6.0, text: ""),
                LyricLine(id: 2, timestamp: 15.0, text: "ka fi"),
            ]
            // If line 2 wrongly received line 0's [16.5...18.54] s band for word 2, it would pick the weak
            // 17.5 s decoy (frame 875) over the strong 19.2 s vocal (frame 960). The decoy is a lone "f"
            // so the trailing wildcard cannot absorb the real vocal more cheaply than a blank absorbs it.
            model.peaksForCall = [
                [750: 14, 751: 4, 825: t, 826: 4],
                [800: 14, 801: 4, 875: f, 960: f, 961: 5],
            ]
            model.weakFrames = [875]
            model.weakLogProbability = -1
            let aligner = LyricsForcedAligner(lines: lines, model: model)

            _ = try await aligner.transcribe(chunk(start: 0))
            let second = try await aligner.transcribe(chunk(start: 12, isFinal: true))
            XCTAssertEqual(second.map(\.sourceLineId), [2, 2])
            XCTAssertEqual(second.last?.startTime ?? 0, 19.2, accuracy: 0.02)
        }

        // 2. Mismatched word count ("ka & ta" has 3 forced words vs locked "ka ta"'s 2,
        // even though alphanumeric tokens match).
        do {
            let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
            let lines = [
                LyricLine(id: 0, timestamp: 2.0, text: "ka ta"),
                LyricLine(id: 1, timestamp: 6.0, text: ""),
                LyricLine(id: 2, timestamp: 15.0, text: "ka & ta"),
            ]
            model.peaksForCall = [
                [750: 14, 751: 4, 825: t, 826: 4],
                [800: 14, 801: 4, 840: 4, 841: n, 842: d, 960: t, 961: 4],
            ]
            let aligner = LyricsForcedAligner(lines: lines, model: model)

            _ = try await aligner.transcribe(chunk(start: 0))
            let second = try await aligner.transcribe(chunk(start: 12, isFinal: true))
            XCTAssertEqual(second.map(\.text), ["ka", "&", "ta"])
            XCTAssertEqual(second.last?.startTime ?? 0, 19.2, accuracy: 0.02)
        }
    }

    func testAnchoredLockedLineWithPriorWordsGuidesRepeatOnReplay() async throws {
        let t = try XCTUnwrap(ForcedAlignmentText.vocabulary["t"])
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        let lines = [
            LyricLine(id: 0, timestamp: 2.0, text: "ka ta"),
            LyricLine(id: 1, timestamp: 15.0, text: "ka ta"),
        ]
        let lockedLine = LyricLine(
            id: 0,
            timestamp: 3.0,
            duration: 2.54,
            text: "ka ta",
            words: [
                WordTimestamp(timestamp: 3.0, duration: 0.04, text: "ka "),
                WordTimestamp(timestamp: 5.5, duration: 0.04, text: "ta"),
            ]
        )
        // Chunk(start: 12, isFinal: true) covers [0, 24] s (0.02 s/frame):
        // "ka" at 16.0 s (frame 800), decoy "ta" at 17.2 s (frame 860), real "ta" at 18.8 s (frame 940).
        model.peaksForCall = [[800: 14, 801: 4, 860: t, 861: 4, 940: t, 941: 4]]
        model.weakFrames = [940, 941]
        model.weakLogProbability = -1
        let aligner = LyricsForcedAligner(
            lines: lines,
            model: model,
            anchors: [0: 3.0...5.54],
            priorLines: [0: lockedLine]
        )

        let words = try await aligner.transcribe(chunk(start: 12, isFinal: true))
        XCTAssertEqual(words.map(\.sourceLineId), [1, 1])
        XCTAssertEqual(words.first?.startTime ?? 0, 16.0, accuracy: 0.02)
        XCTAssertEqual(words.last?.startTime ?? 0, 18.8, accuracy: 0.02)
    }

    func testAlignerThrowsInsteadOfCrashingOnEmptyOrNonFiniteLogProbs() async {
        final class BrokenModel: CTCAcousticModel, @unchecked Sendable {
            let windowSampleCount = 16000
            let frameCount = 50
            let vocabSize = 31
            var output: [Float]

            init(output: [Float]) {
                self.output = output
            }

            func logProbabilities(window: [Float]) -> [Float] {
                output
            }
        }

        let lines = [LyricLine(id: 0, timestamp: 1.0, text: "hello world")]
        let emptyModel = BrokenModel(output: [])
        let emptyAligner = LyricsForcedAligner(lines: lines, model: emptyModel)
        do {
            _ = try await emptyAligner.transcribe(chunk(start: 0, isFinal: true))
            XCTFail("Expected empty logProbs to throw")
        } catch {
            // Expected
        }

        let nanModel = BrokenModel(output: [Float](repeating: .nan, count: 50 * 31))
        let nanAligner = LyricsForcedAligner(lines: lines, model: nanModel)
        do {
            _ = try await nanAligner.transcribe(chunk(start: 0, isFinal: true))
            XCTFail("Expected non-finite logProbs to throw")
        } catch {
            // Expected
        }
    }

    func testFailedPredictionAfterSuccessfulOneLeavesNoStaleTailForFinishRun() async throws {
        // 24 s windows of 1200 frames (20 ms each) with a 2 s hold-back.
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // Call 0 (0-12 s) hears nothing; call 1 (12-24 s) fails; the rescore in finishRun hears "ka" at 18 s.
        model.peaksForCall = [[:], [900: 14, 901: 4]]
        model.failingCalls = [1]
        let aligner = LyricsForcedAligner(
            lines: [LyricLine(id: 0, timestamp: 18.0, text: "ka")],
            model: model,
            lineWindow: 3.0,
            holdBack: 2.0
        )

        // Call 0 keeps 0-10 s and holds back the 10-12 s tail.
        _ = try await aligner.transcribe(chunk(start: 0))
        do {
            _ = try await aligner.transcribe(chunk(start: 12))
            XCTFail("Expected the second prediction to fail")
        } catch {}

        // A stale 10-12 s tail from call 0 would be committed instead of rescoring 12-24 s, losing the line.
        let words = try aligner.finishRun()
        XCTAssertEqual(model.windows.count, 3, "finishRun must rescore the window whose prediction failed")
        XCTAssertEqual(words.compactMap(\.sourceLineId), [0])
        XCTAssertEqual(try XCTUnwrap(words.first?.startTime), 18.0, accuracy: 0.05)
    }

    func testWeakInternalBlankStretchRejectsLineInsteadOfPullingOnsetEarly() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let t = try XCTUnwrap(vocab["t"])
        let a = try XCTUnwrap(vocab["a"])
        let k = try XCTUnwrap(vocab["k"])
        let e = try XCTUnwrap(vocab["e"])
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // Track time t = frame * 0.02 s for a single 24 s final window.
        // First letter 't' latches weakly at 8.00 s (frame 400), followed by 1.2 s of blank frames,
        // then "ake" at 9.20..9.24 s (frames 460..462); total word span is 1.26 s (< maxWordSpan).
        let weakFrames = Set([400, 460, 461, 462])
        model.peaksForCall = [[400: t, 460: a, 461: k, 462: e]]
        model.weakFrames = weakFrames
        model.weakLogProbability = -3.2 // conf ≈ 0.04 (< onsetLockConfidence)

        let aligner = LyricsForcedAligner(
            lines: [LyricLine(id: 0, timestamp: 9.2, text: "take")],
            model: model
        )
        let fullChunk = AudioSyncManager.AudioChunkRequest(
            samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: true
        )
        let words = try await aligner.transcribe(fullChunk)

        XCTAssertTrue(words.isEmpty, "a weak word stretched over a long internal blank void must be rejected")
        XCTAssertEqual(aligner.attemptedLineIDs, [0])

        // An unconfident word (< lockConfidence) with a > 0.75 s internal blank void must also be rejected.
        let moderateModel = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        moderateModel.peaksForCall = [[400: t, 442: a, 443: k, 444: e]]
        moderateModel.weakFrames = Set([400, 442, 443, 444])
        moderateModel.weakLogProbability = -2.1 // conf ≈ 0.12 (< lockConfidence)
        let moderateAligner = LyricsForcedAligner(
            lines: [LyricLine(id: 0, timestamp: 9.0, text: "take")],
            model: moderateModel
        )
        let moderateWords = try await moderateAligner.transcribe(fullChunk)
        XCTAssertTrue(moderateWords.isEmpty, "an unconfident word stretched across > 0.75 s internal blank must be rejected")
    }

    func testWeakLeadingWordAcrossGapTrimsPrefixWithoutPoisoningOffset() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let k = try XCTUnwrap(vocab["k"])
        let a = try XCTUnwrap(vocab["a"])
        let t = try XCTUnwrap(vocab["t"])
        let f = try XCTUnwrap(vocab["f"])
        let i = try XCTUnwrap(vocab["i"])
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // Track time t = frame * 0.02 s:
        // Weak "ka" latches 1.7 s early at 8.30 s (frames 415..416), followed by 1.8 s of blank frames,
        // while strong "ta fi" starts at 10.20 s (frames 510..513).
        model.peaksForCall = [[415: k, 416: a, 510: t, 511: a, 512: f, 513: i]]
        model.weakFrames = [415, 416]
        model.weakLogProbability = -3.5 // conf ≈ 0.03

        let aligner = LyricsForcedAligner(
            lines: [LyricLine(id: 0, timestamp: 10.0, text: "ka ta fi")],
            model: model
        )
        let fullChunk = AudioSyncManager.AudioChunkRequest(
            samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: true
        )
        let words = try await aligner.transcribe(fullChunk)

        XCTAssertEqual(words.map(\.text), ["ta", "fi"])
        XCTAssertEqual(words.first?.startTime ?? 0, 10.20, accuracy: 0.02)
        XCTAssertTrue(aligner.confidentLineIDs.isEmpty, "a line missing its weak leading word must not lock a biased offset")
    }

    func testWeakLineAfterOneStrayLeadingWordKeepsItsRemainingWordsOnlyWhereAnchorsAgree() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let letters = try ["k", "a", "m", "u", "t", "f", "i"].map { try XCTUnwrap(vocab[$0]) }
        let (k, a, m, u, t, f, i) = (letters[0], letters[1], letters[2], letters[3], letters[4], letters[5], letters[6])
        let fullChunk = AudioSyncManager.AudioChunkRequest(
            samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: true
        )
        let anchoredLines = (0..<4).map { LyricLine(id: $0, timestamp: 1.0 + Double($0) * 1.5, text: "lo") }
        func anchors(offset: Double) -> [Int: ClosedRange<Double>] {
            Dictionary(uniqueKeysWithValues: anchoredLines.map { ($0.id, ($0.timestamp + offset)...($0.timestamp + offset + 0.3)) })
        }
        // Weak "ka" latches 0.95 s early; the rest of the line is weak too (conf ≈ 0.05) and starts at 10.20 s.
        func align(
            _ text: String, peaks: [Int: Int], anchors: [Int: ClosedRange<Double>], logProbability: Float = -3.0
        ) async throws -> [RecognizedAudioWord] {
            let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
            model.peaksForCall = [peaks]
            model.weakFrames = Set(peaks.keys)
            model.weakLogProbability = logProbability
            let lines = anchoredLines + [LyricLine(id: 4, timestamp: 10.0, text: text)]
            let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: anchors)
            let words = try await aligner.transcribe(fullChunk)
            XCTAssertFalse(aligner.confidentLineIDs.contains(4))
            return words.filter { $0.sourceLineId == 4 }
        }
        let strayFirstWord = [460: k, 461: a, 510: t, 511: a, 512: f, 513: i]

        let kept = try await align("ka ta fi", peaks: strayFirstWord, anchors: anchors(offset: 0.2))
        XCTAssertEqual(kept.map(\.text), ["ta", "fi"])
        XCTAssertEqual(kept.first?.startTime ?? 0, 10.20, accuracy: 0.02)

        let noAnchors = try await align("ka ta fi", peaks: strayFirstWord, anchors: [:])
        XCTAssertTrue(noAnchors.isEmpty, "without anchors nothing vouches for a weak line: \(noAnchors.map(\.text))")

        let disagreeing = try await align("ka ta fi", peaks: strayFirstWord, anchors: anchors(offset: 1.2))
        XCTAssertTrue(disagreeing.isEmpty, "anchors 1 s away from the line's offset: \(disagreeing.map(\.text))")

        let nearChance = try await align("ka ta fi", peaks: strayFirstWord, anchors: anchors(offset: 0.2), logProbability: -3.5)
        XCTAssertTrue(nearChance.isEmpty, "a near-chance line (conf ≈ 0.03) keeps the even sweep: \(nearChance.map(\.text))")

        // Matching would take the later "ka" as the start of the line.
        let repeated = try await align(
            "ka ta ka,", peaks: [460: k, 461: a, 510: t, 511: a, 512: k, 513: a], anchors: anchors(offset: 0.2)
        )
        XCTAssertTrue(repeated.isEmpty, "\(repeated.map(\.text))")

        // Matching also takes a longer word that starts with the stray one ("kafi" … "kafita").
        let prefixRepeat = try await align(
            "kafi ta kafita",
            peaks: [457: k, 458: a, 459: f, 460: i, 510: t, 511: a, 513: k, 514: a, 515: f, 516: i, 517: t, 518: a],
            anchors: anchors(offset: 0.2)
        )
        XCTAssertTrue(prefixRepeat.isEmpty, "\(prefixRepeat.map(\.text))")

        // Cutting more than the first word leaves too little of a weak line to place it.
        let cutTwo = try await align(
            "ka mu ta fi", peaks: [458: k, 459: a, 460: m, 461: u, 510: t, 511: a, 512: f, 513: i], anchors: anchors(offset: 0.2)
        )
        XCTAssertTrue(cutTwo.isEmpty, "\(cutTwo.map(\.text))")
    }

    func testWeakLastWordThatDriftsPastAGapIsHeldInsteadOfDroppingTheLine() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let letters = try ["k", "a", "t", "f", "i", "m", "u"].map { try XCTUnwrap(vocab[$0]) }
        let (k, a, t, f, i, m, u) = (letters[0], letters[1], letters[2], letters[3], letters[4], letters[5], letters[6])
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // "ka ta fi" is heard from 10.00 s; the weak "mu" (conf ≈ 0.03) drifts 1.5 s past "fi".
        model.peaksForCall = [[500: k, 501: a, 510: t, 511: a, 520: f, 521: i, 597: m, 598: u]]
        model.weakFrames = [597, 598]
        model.weakLogProbability = -3.5
        let aligner = LyricsForcedAligner(lines: [LyricLine(id: 0, timestamp: 10.0, text: "ka ta fi mu")], model: model)
        let words = try await aligner.transcribe(AudioSyncManager.AudioChunkRequest(
            samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: true
        ))

        XCTAssertEqual(words.map(\.text), ["ka", "ta", "fi", "mu"])
        let fi = try XCTUnwrap(words.first { $0.text == "fi" })
        let mu = try XCTUnwrap(words.last)
        XCTAssertEqual(mu.startTime, fi.endTime, accuracy: 0.001, "the drifted word is held from the word before it")
        XCTAssertLessThan(mu.startTime + mu.duration, 11.96, "but not stretched all the way to where it drifted")
    }

    func testStrongLineKeepsAQuietWordAfterASungPause() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let letters = try ["k", "a", "t", "f", "i", "m", "u"].map { try XCTUnwrap(vocab[$0]) }
        let (k, a, t, f, i, m, u) = (letters[0], letters[1], letters[2], letters[3], letters[4], letters[5], letters[6])
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // "ka ta" from 10.00 s, a 0.9 s pause, then a quiet "fi" (conf ≈ 0.03) and a strong "mu ki".
        model.peaksForCall = [[500: k, 501: a, 510: t, 511: a, 557: f, 558: i, 565: m, 566: u, 575: k, 576: i]]
        model.weakFrames = [557, 558]
        model.weakLogProbability = -3.5
        let aligner = LyricsForcedAligner(lines: [LyricLine(id: 0, timestamp: 10.0, text: "ka ta fi mu ki")], model: model)
        let words = try await aligner.transcribe(AudioSyncManager.AudioChunkRequest(
            samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: true
        ))

        XCTAssertEqual(words.map(\.text), ["ka", "ta", "fi", "mu", "ki"], "strong words on both sides vouch for the line")
        XCTAssertEqual(words.first?.startTime ?? 0, 10.0, accuracy: 0.03)
    }

    func testShortLineCarriedByOneStrongWordStaysNearItsLockedNeighbors() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let letters = try ["k", "a", "t", "f", "i", "m", "u"].map { try XCTUnwrap(vocab[$0]) }
        let (k, a, t, f, i, m, u) = (letters[0], letters[1], letters[2], letters[3], letters[4], letters[5], letters[6])
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // Four lines are heard on time; the last line's strong "mu" and weak "fi" sit 2.7 s past its LRC time,
        // where a backing echo of the same words would be.
        model.peaksForCall = [[
            100: k, 101: a, 200: t, 201: a, 300: k, 301: i, 400: t, 401: i,
            635: m, 636: u, 645: f, 646: i,
        ]]
        model.weakFrames = [645, 646]
        model.weakLogProbability = -3.5
        let aligner = LyricsForcedAligner(
            lines: [
                LyricLine(id: 0, timestamp: 2.0, text: "ka"),
                LyricLine(id: 1, timestamp: 4.0, text: "ta"),
                LyricLine(id: 2, timestamp: 6.0, text: "ki"),
                LyricLine(id: 3, timestamp: 8.0, text: "ti"),
                LyricLine(id: 4, timestamp: 10.0, text: "mu fi"),
            ],
            model: model
        )
        let words = try await aligner.transcribe(AudioSyncManager.AudioChunkRequest(
            samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: true
        ))

        XCTAssertEqual(Set(words.compactMap(\.sourceLineId)), [0, 1, 2, 3], "one strong word cannot vouch for a 2.7 s jump")
    }

    func testOnsetShiftMovesWordStartsButNotWordEnds() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let k = try XCTUnwrap(vocab["k"])
        let a = try XCTUnwrap(vocab["a"])
        func align(shift: Double) async throws -> RecognizedAudioWord {
            let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
            model.onsetShift = shift
            model.peaksForCall = [[500: k, 501: a, 502: a, 503: a]]
            let aligner = LyricsForcedAligner(lines: [LyricLine(id: 0, timestamp: 10.0, text: "ka")], model: model)
            let words = try await aligner.transcribe(AudioSyncManager.AudioChunkRequest(
                samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
                sampleRate: 16000,
                chunkStartTime: 0,
                playbackRate: 1,
                isFinal: true
            ))
            return try XCTUnwrap(words.first)
        }
        let plain = try await align(shift: 0)
        let shifted = try await align(shift: -0.06)

        XCTAssertEqual(shifted.startTime, plain.startTime - 0.06, accuracy: 0.001)
        XCTAssertEqual(shifted.startTime + shifted.duration, plain.startTime + plain.duration, accuracy: 0.001)
    }

    func testSpikeAllowanceHoldsAWordTowardTheNextWordWithoutPassingIt() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let letters = try ["k", "a", "t"].map { try XCTUnwrap(vocab[$0]) }
        let (k, a, t) = (letters[0], letters[1], letters[2])
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        model.spikeAllowance = 0.5
        // "ka" spikes at 10.00 s, "ta" 0.3 s later, and "ta" is the last word.
        model.peaksForCall = [[500: k, 501: a, 515: t, 516: a]]
        let aligner = LyricsForcedAligner(lines: [LyricLine(id: 0, timestamp: 10.0, text: "ka ta")], model: model)
        let words = try await aligner.transcribe(AudioSyncManager.AudioChunkRequest(
            samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: true
        ))

        XCTAssertEqual(words.map(\.text), ["ka", "ta"])
        let ka = try XCTUnwrap(words.first), ta = try XCTUnwrap(words.last)
        XCTAssertEqual(ka.startTime + ka.duration, ta.startTime, accuracy: 0.001, "held up to the next word's onset")
        XCTAssertEqual(ta.duration, 0.04 + 0.5, accuracy: 0.001, "the last word is held for the full allowance")
    }

    func testModelVocabularyMapsOntoAlignerLettersWithTheSeparatorAsBlank() throws {
        let mapping = try XCTUnwrap(CoreMLAcousticModel.tokenMapping(
            vocabularyJSON: #"{"<blank>": 0, "|": 1, "a": 2, "k": 3, "1": 4}"#, separator: "|"
        ))
        let a = try XCTUnwrap(ForcedAlignmentText.vocabulary["a"])
        let k = try XCTUnwrap(ForcedAlignmentText.vocabulary["k"])
        XCTAssertEqual(mapping.count, ForcedAlignmentText.vocabularySize)
        XCTAssertEqual(mapping[CTCForcedAlignment.blank], [0, 1])
        XCTAssertEqual(mapping[a], [2])
        XCTAssertEqual(mapping[k], [3])
        XCTAssertTrue(try mapping[XCTUnwrap(ForcedAlignmentText.vocabulary["t"])].isEmpty, "a letter the model lacks stays unmapped")
        XCTAssertNil(CoreMLAcousticModel.tokenMapping(vocabularyJSON: nil, separator: "|"))

        // One frame: blank and separator each at log(0.25), "a" at log(0.5).
        let values: [Float] = [log(0.25), log(0.25), log(0.5), -9, -9]
        let mapped = CoreMLAcousticModel.mappedToAlignerTokens(
            values, frameCount: 1, sourceWidth: 5, tokenMap: mapping
        )
        XCTAssertEqual(mapped[CTCForcedAlignment.blank], log(0.5), accuracy: 1e-5, "separator probability joins blank")
        XCTAssertEqual(mapped[a], log(0.5), accuracy: 1e-5)
        XCTAssertEqual(try mapped[XCTUnwrap(ForcedAlignmentText.vocabulary["t"])], -50)
    }

    func testAccentedTokensFoldIntoBaseAlignerLetterViaLogSumExp() throws {
        let mapping = try XCTUnwrap(CoreMLAcousticModel.tokenMapping(
            vocabularyJSON: #"{"<blank>": 0, "e": 1, "é": 2, "è": 3, "ø": 4}"#, separator: nil
        ))
        let e = try XCTUnwrap(ForcedAlignmentText.vocabulary["e"])
        let o = try XCTUnwrap(ForcedAlignmentText.vocabulary["o"])

        let logE = log(Float(0.05))
        let logEAcute = log(Float(0.75))
        let logEGrave = log(Float(0.10))
        let logOSlash = log(Float(0.08))
        let values: [Float] = [log(Float(0.02)), logE, logEAcute, logEGrave, logOSlash]
        let mapped = CoreMLAcousticModel.mappedToAlignerTokens(
            values, frameCount: 1, sourceWidth: 5, tokenMap: mapping
        )

        let expectedE = log(exp(logE) + exp(logEAcute) + exp(logEGrave))
        XCTAssertEqual(mapped[e], expectedE, accuracy: 1e-4)
        XCTAssertEqual(mapped[o], logOSlash, accuracy: 1e-4)
    }

    func testPlainLetterVocabularyMatchesDirectMappingAcrossFrames() throws {
        let mapping = try XCTUnwrap(CoreMLAcousticModel.tokenMapping(
            vocabularyJSON: #"{"<blank>": 0, "|": 1, "a": 2, "e": 3, "t": 4}"#, separator: "|"
        ))
        let a = try XCTUnwrap(ForcedAlignmentText.vocabulary["a"])
        let e = try XCTUnwrap(ForcedAlignmentText.vocabulary["e"])
        let t = try XCTUnwrap(ForcedAlignmentText.vocabulary["t"])
        let k = try XCTUnwrap(ForcedAlignmentText.vocabulary["k"])

        let values: [Float] = [
            -2.0, -3.0, -0.5, -4.0, -5.0,
            -1.0, -1.0, -6.0, -0.2, -3.5,
        ]
        let mapped = CoreMLAcousticModel.mappedToAlignerTokens(
            values, frameCount: 2, sourceWidth: 5, tokenMap: mapping
        )
        let width = ForcedAlignmentText.vocabularySize
        XCTAssertEqual(mapped[0 * width + a], -0.5)
        XCTAssertEqual(mapped[0 * width + e], -4.0)
        XCTAssertEqual(mapped[0 * width + t], -5.0)
        XCTAssertEqual(mapped[0 * width + k], -50)
        XCTAssertEqual(mapped[1 * width + CTCForcedAlignment.blank], log(exp(-1.0) + exp(-1.0)), accuracy: 1e-5)
        XCTAssertEqual(mapped[1 * width + e], -0.2)
    }

    func testSharpSAndMultiLetterTokensAreIgnored() throws {
        let mapping = try XCTUnwrap(CoreMLAcousticModel.tokenMapping(
            vocabularyJSON: #"{"<blank>": 0, "s": 1, "e": 2, "ß": 3, "es": 4, "[e]": 5}"#, separator: nil
        ))
        let s = try XCTUnwrap(ForcedAlignmentText.vocabulary["s"])
        let e = try XCTUnwrap(ForcedAlignmentText.vocabulary["e"])

        let values: [Float] = [-10, log(Float(0.1)), log(Float(0.2)), log(Float(0.4)), log(Float(0.2)), log(Float(0.1))]
        let mapped = CoreMLAcousticModel.mappedToAlignerTokens(
            values, frameCount: 1, sourceWidth: 6, tokenMap: mapping
        )
        XCTAssertEqual(mapped[s], log(Float(0.1)), accuracy: 1e-5)
        XCTAssertEqual(mapped[e], log(Float(0.2)), accuracy: 1e-5)
    }

    // MARK: - Native script alignment

    func testModelVocabularyAlphabetTakesEverySingleTokenLetter() throws {
        let alphabet = try XCTUnwrap(AlignerAlphabet.model(
            vocabularyJSON: #"{"<blank>": 0, "|": 1, "<unk>": 2, "あ": 3, "ᄂ": 4, "ᅡ": 5, "一": 6, "a": 7}"#,
            separator: "|"
        ))
        XCTAssertTrue(alphabet.isModelVocabulary)
        XCTAssertEqual(alphabet.ids["あ"], 3)
        XCTAssertEqual(alphabet.ids["ᄂ"], 4)
        XCTAssertEqual(alphabet.ids["一"], 6)
        XCTAssertNil(alphabet.ids["|"], "the separator joins blank, not a letter")
        XCTAssertNil(alphabet.ids["<"], "multi-token specials like <unk> stay out")
        XCTAssertEqual(alphabet.size, 8)
        XCTAssertNil(AlignerAlphabet.model(vocabularyJSON: nil, separator: "|"))
        XCTAssertNil(AlignerAlphabet.model(vocabularyJSON: #"{"a": 1}"#, separator: nil), "no <blank>")
    }

    func testModelVocabularyAlphabetRejectsVocabulariesThatWouldMisalign() throws {
        // Viterbi reads <blank> from row 0: a letter sharing row 0, a negative index, or a
        // negative <blank> would silently misalign, so the alphabet is nil and the caller falls
        // back to the MMS letters.
        XCTAssertNil(
            AlignerAlphabet.model(vocabularyJSON: #"{"<blank>": 0, "a": 0}"#, separator: nil),
            "a letter sharing the blank row"
        )
        XCTAssertNil(
            AlignerAlphabet.model(vocabularyJSON: #"{"<blank>": -1, "a": 1}"#, separator: nil),
            "a negative <blank> index"
        )
        XCTAssertNil(
            AlignerAlphabet.model(vocabularyJSON: #"{"<blank>": 2, "a": -1}"#, separator: nil),
            "a negative letter index"
        )
        // A <blank> elsewhere is fine: row 0 stays the blank row and letters keep their own rows.
        let alphabet = try XCTUnwrap(
            AlignerAlphabet.model(vocabularyJSON: #"{"<blank>": 2, "|": 0, "a": 1}"#, separator: "|")
        )
        XCTAssertEqual(alphabet.ids["a"], 1)
        XCTAssertEqual(alphabet.size, 3)
    }

    func testNativeAlphabetPrecomposesCombiningMarksIntoTheirBaseLetters() throws {
        let alphabet = try XCTUnwrap(AlignerAlphabet.model(
            vocabularyJSON: #"{"<blank>": 0, "|": 1, "c": 2, "a": 3, "f": 4, "e": 5, "é": 6, "か": 7, "が": 8}"#,
            separator: "|"
        ))
        // NFD input: the combining marks must precompose into the letters the model knows
        // ("café", "が") instead of being dropped as scalars of their own.
        let latin = ForcedAlignmentText.words(for: "cafe\u{0301}", script: .latin, alphabet: alphabet)
        XCTAssertEqual(latin.first?.reading, "café")
        XCTAssertEqual(latin.first?.tokenIDs, [2, 3, 4, 6])
        let kana = ForcedAlignmentText.words(for: "か\u{3099}", script: .japanese, alphabet: alphabet)
        XCTAssertEqual(kana.first?.reading, "が")
        XCTAssertEqual(kana.first?.tokenIDs, [8])
    }

    func testTokenMappingWithModelVocabularyAlphabetIsIdentityPlusSeparator() throws {
        let json = #"{"<blank>": 0, "|": 1, "あ": 2, "ᄀ": 3, "<unk>": 4}"#
        let alphabet = try XCTUnwrap(AlignerAlphabet.model(vocabularyJSON: json, separator: "|"))
        let mapping = try XCTUnwrap(
            CoreMLAcousticModel.tokenMapping(vocabularyJSON: json, separator: "|", alphabet: alphabet)
        )
        XCTAssertEqual(mapping.count, alphabet.size)
        XCTAssertEqual(mapping[CTCForcedAlignment.blank], [0, 1])
        XCTAssertEqual(mapping[2], [2], "a letter the model knows maps to its own token")
        XCTAssertEqual(mapping[3], [3])
    }

    func testNativeAlphabetReadsHangulAsDecomposedJamo() throws {
        let alphabet = try XCTUnwrap(AlignerAlphabet.model(
            vocabularyJSON: #"{"<blank>": 0, "|": 1, "ᄂ": 2, "ᅡ": 3, "ᄋ": 4}"#,
            separator: "|"
        ))
        // 나 = ㄴㅏ and 아 = ㅇㅏ: the syllables decompose to the jamo tokens the model reads.
        let words = ForcedAlignmentText.words(for: "나아", script: .korean, alphabet: alphabet)
        XCTAssertEqual(words.count, 1)
        XCTAssertEqual(words.first?.reading, "나아")
        XCTAssertEqual(words.first?.tokenIDs, [2, 3, 4, 3])
    }

    func testNativeAlphabetFallsBackToKanaForKanjiItDoesNotKnow() throws {
        let alphabet = try XCTUnwrap(AlignerAlphabet.model(
            vocabularyJSON: #"{"<blank>": 0, "|": 1, "夢": 2, "あ": 3, "う": 4, "つ": 5}"#,
            separator: "|"
        ))
        let words = ForcedAlignmentText.words(for: "夢 鬱", script: .japanese, alphabet: alphabet)
        XCTAssertEqual(words.count, 2)
        XCTAssertEqual(words.first?.reading, "夢", "a Han character the model knows passes through")
        XCTAssertEqual(words.last?.reading, "うつ", "鬱 is not in the vocabulary: its kana reading")
        XCTAssertEqual(words.last?.tokenIDs, [4, 5])
    }

    func testNativeAlphabetFallsBackToPinyinForChineseHanItDoesNotKnow() throws {
        let alphabet = try XCTUnwrap(AlignerAlphabet.model(
            vocabularyJSON: #"{"<blank>": 0, "|": 1, "y": 2, "i": 3, "n": 4, "m": 5, "e": 6, "g": 7}"#,
            separator: "|"
        ))
        // 银 is not in the vocabulary: its pinyin reading in Latin letters the model reads.
        let words = ForcedAlignmentText.words(for: "银 梦", script: .chinese, alphabet: alphabet)
        XCTAssertEqual(words.count, 2)
        XCTAssertEqual(words.first?.reading, "yin")
        XCTAssertEqual(words.last?.reading, "meng")
    }

    func testNativeAlphabetReadsNonLatinScriptsNatively() throws {
        let alphabet = try XCTUnwrap(AlignerAlphabet.model(
            vocabularyJSON: #"{"<blank>": 0, "|": 1, "п": 2, "р": 3, "и": 4, "в": 5, "е": 6, "т": 7}"#,
            separator: "|"
        ))
        let words = ForcedAlignmentText.words(for: "привет", script: .latin, alphabet: alphabet)
        XCTAssertEqual(words.first?.reading, "привет", "the letters are kept, not romanized")
        XCTAssertEqual(words.first?.tokenIDs, [2, 3, 4, 5, 6, 7])
    }

    func testMMSAlphabetRomanizesScriptsWithoutARomanizer() {
        // Cyrillic, Greek, Arabic, Hebrew and Thai reach the MMS letters through ICU's Any-Latin.
        XCTAssertEqual(ForcedAlignmentText.words(for: "привет", script: .latin).first?.reading, "privet")
        XCTAssertEqual(ForcedAlignmentText.words(for: "πάθος", script: .latin).first?.reading, "pathos")
        XCTAssertEqual(ForcedAlignmentText.words(for: "حب", script: .latin).first?.reading, "hb")
        XCTAssertEqual(ForcedAlignmentText.words(for: "שלום", script: .latin).first?.reading, "slwm")
        XCTAssertEqual(ForcedAlignmentText.words(for: "รัก", script: .latin).first?.reading, "rak")
    }

    func testNativeAlphabetKeepsAccentedLatinTheModelReads() throws {
        let alphabet = try XCTUnwrap(AlignerAlphabet.model(
            vocabularyJSON: #"{"<blank>": 0, "|": 1, "c": 2, "a": 3, "f": 4, "é": 5, "o": 6, "h": 7}"#,
            separator: "|"
        ))
        let words = ForcedAlignmentText.words(for: "café ooooooh", script: .latin, alphabet: alphabet)
        XCTAssertEqual(words.first?.reading, "café", "the model's own é token is kept, not folded to e")
        XCTAssertEqual(words.last?.reading, "ooh", "elongation collapsing still applies")
    }

    func testNativeSyllablesSplitHangulBlocksAndKanaMorae() throws {
        let hangul = try XCTUnwrap(AlignerAlphabet.model(
            vocabularyJSON: #"{"<blank>": 0, "|": 1, "ᄂ": 2, "ᅡ": 3}"#,
            separator: "|"
        ))
        let words = ForcedAlignmentText.words(for: "나나", script: .korean, alphabet: hangul)
        let hangulWord = try XCTUnwrap(words.first)
        let syllables = ForcedAlignmentText.syllables(of: hangulWord, script: .korean, alphabet: hangul)
        XCTAssertEqual(syllables.map(\.display), ["나", "나"])
        XCTAssertEqual(syllables.map(\.letterCount), [2, 2])
        XCTAssertEqual(syllables.reduce(0) { $0 + $1.letterCount }, words.first?.reading.unicodeScalars.count)

        let kana = try XCTUnwrap(AlignerAlphabet.model(
            vocabularyJSON: #"{"<blank>": 0, "|": 1, "あ": 2, "り": 3, "が": 4, "と": 5, "う": 6}"#,
            separator: "|"
        ))
        let jaWords = ForcedAlignmentText.words(for: "ありがとう", script: .japanese, alphabet: kana)
        let kanaWord = try XCTUnwrap(jaWords.first)
        let morae = ForcedAlignmentText.syllables(of: kanaWord, script: .japanese, alphabet: kana)
        XCTAssertEqual(morae.map(\.display), ["あ", "り", "が", "と", "う"])
        XCTAssertEqual(morae.reduce(0) { $0 + $1.letterCount }, jaWords.first?.reading.unicodeScalars.count)
    }

    func testNativeModelAlignsWordsSpelledInTheirOwnScript() async throws {
        let alphabet = try XCTUnwrap(AlignerAlphabet.model(
            vocabularyJSON: #"{"<blank>": 0, "|": 1, "ᄂ": 2, "ᅡ": 3}"#,
            separator: "|"
        ))
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200, vocabSize: 4)
        model.alphabet = alphabet
        // "나" sung at 5.00..5.04 s (frames 850..851): its jamo, not a romanization.
        model.peaksForCall = [[850: 2, 851: 3]]
        let aligner = LyricsForcedAligner(lines: [LyricLine(id: 0, timestamp: 5.0, text: "나")], model: model)

        let words = try await aligner.transcribe(chunk(start: 0, isFinal: true))

        XCTAssertEqual(words.map(\.text), ["나"])
        XCTAssertEqual(words.first?.startTime ?? 0, 5.0, accuracy: 0.01)
        XCTAssertEqual(words.first?.duration ?? 0, 0.04, accuracy: 0.01)
        XCTAssertEqual(aligner.confidentLineIDs, [0])
    }

    func testUltraLowConfidenceOutlierFarFromExpectedOffsetIsDroppedBeforeFourLocks() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let k = try XCTUnwrap(vocab["k"])
        let a = try XCTUnwrap(vocab["a"])
        let t = try XCTUnwrap(vocab["t"])
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // Line 0 ("ka", raw 10.0 s) aligns weakly near raw at 10.30 s (conf ≈ 0.06), leaving 0 locks.
        // Line 1 ("ta", raw 12.0 s) has ultra-low-confidence noise 1.7 s early at 10.34 s (conf ≈ 0.015).
        model.peaksForCall = [[515: k, 516: a, 517: t, 518: a]]
        model.logProbabilityByFrame = [515: -2.8, 516: -2.8, 517: -4.2, 518: -4.2]

        let aligner = LyricsForcedAligner(
            lines: [
                LyricLine(id: 0, timestamp: 10.0, text: "ka"),
                LyricLine(id: 1, timestamp: 12.0, text: "ta"),
            ],
            model: model
        )
        let fullChunk = AudioSyncManager.AudioChunkRequest(
            samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: true
        )
        let words = try await aligner.transcribe(fullChunk)

        XCTAssertEqual(words.compactMap(\.sourceLineId), [0])
        XCTAssertEqual(words.first?.startTime ?? 0, 10.30, accuracy: 0.02)

        // With >= 2 coherent neighbors around 0 s and 0 locks, an unconfident -1.53 s outlier (conf ≈ 0.12) is dropped.
        let m = try XCTUnwrap(vocab["m"])
        let u = try XCTUnwrap(vocab["u"])
        let clusterModel = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        clusterModel.peaksForCall = [[
            500: k, 501: a,
            600: t, 601: a,
            623: m, 624: u,
        ]]
        clusterModel.logProbabilityByFrame = [
            500: -2.8, 501: -2.8, // 10.00 s vs raw 10.00 s (0.00 s)
            600: -2.8, 601: -2.8, // 12.00 s vs raw 12.00 s (0.00 s)
            623: -2.1, 624: -2.1, // 12.46 s vs raw 14.00 s (-1.54 s, unconfident outlier < 0.15)
        ]
        let clusterAligner = LyricsForcedAligner(
            lines: [
                LyricLine(id: 0, timestamp: 10.0, text: "ka"),
                LyricLine(id: 1, timestamp: 12.0, text: "ta"),
                LyricLine(id: 2, timestamp: 14.0, text: "mu"),
            ],
            model: clusterModel
        )
        let clusterWords = try await clusterAligner.transcribe(fullChunk)
        XCTAssertEqual(clusterWords.compactMap(\.sourceLineId), [0, 1])

        // A single bogus lock alone must not reject the rest of the batch when offsets.count == 1.
        let singleLockModel = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        singleLockModel.peaksForCall = [[
            425: k, 426: a, // 8.50 s vs raw 10.00 s (-1.50 s lock)
            600: t, 601: a, // 12.00 s vs raw 12.00 s (0.00 s, conf ≈ 0.06)
            700: m, 701: u, // 14.00 s vs raw 14.00 s (0.00 s, conf ≈ 0.06)
        ]]
        singleLockModel.weakFrames = [600, 601, 700, 701]
        singleLockModel.weakLogProbability = -2.8
        let singleLockAligner = LyricsForcedAligner(
            lines: [
                LyricLine(id: 0, timestamp: 10.0, text: "ka"),
                LyricLine(id: 1, timestamp: 12.0, text: "ta"),
                LyricLine(id: 2, timestamp: 14.0, text: "mu"),
            ],
            model: singleLockModel
        )
        let singleLockWords = try await singleLockAligner.transcribe(fullChunk)
        XCTAssertEqual(Set(singleLockWords.compactMap(\.sourceLineId)), [0, 1, 2])
    }

    func testInlineEchoOverlappingNextLineDoesNotDelayFollowingLine() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let k = try XCTUnwrap(vocab["k"])
        let a = try XCTUnwrap(vocab["a"])
        let f = try XCTUnwrap(vocab["f"])
        let i = try XCTUnwrap(vocab["i"])
        let m = try XCTUnwrap(vocab["m"])
        let u = try XCTUnwrap(vocab["u"])
        let t = try XCTUnwrap(vocab["t"])
        let lines = [
            LyricLine(id: -1, timestamp: 5.0, text: "la"),
            LyricLine(id: 0, timestamp: 9.0, text: "ka fi (ka fi)"),
            LyricLine(id: 1, timestamp: 11.4, text: "mu"),
            LyricLine(id: 2, timestamp: 14.2, text: "ti"),
            LyricLine(id: 3, timestamp: 20.0, text: "ta"),
        ]
        let anchors: [Int: ClosedRange<Double>] = [-1: 5.0...5.1]

        // Same-batch check: line 0 lead at 9.00..9.08 s and echo at 11.92..12.00 s (overlap),
        // while line 1 ("mu") is clearly sung at 11.50 s and only a weak decoy sits at 12.20 s.
        let sameBatchModel = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        sameBatchModel.peaksForCall = [[
            450: k, 451: a, 452: f, 453: i,
            575: m, 576: u,
            596: k, 597: a, 598: f, 599: i,
            610: m, 611: u,
            710: t, 711: i,
            1000: t, 1001: a,
        ]]
        sameBatchModel.weakFrames = [610, 611]
        sameBatchModel.weakLogProbability = -3.0

        let fullChunk = AudioSyncManager.AudioChunkRequest(
            samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: true
        )
        let sameBatchAligner = LyricsForcedAligner(lines: lines, model: sameBatchModel, anchors: anchors, lineWindow: 1.5, holdBack: 2.0)
        let sameBatchWords = try await sameBatchAligner.transcribe(fullChunk)
        let line1SameBatch = sameBatchWords.first { $0.sourceLineId == 1 }
        XCTAssertEqual(sameBatchWords.filter { $0.sourceLineId == 0 }.count, 4)
        XCTAssertEqual(line1SameBatch?.startTime ?? 0, 11.50, accuracy: 0.04)

        // Across-batch check: when line 0 commits in batch 1 with its echo ending at 12.00 s,
        // `alignedUntilFrame` stays at line 0's lead end (9.08 s) so batch 2 still finds line 1 at 11.50 s.
        let splitModel = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // Call 0 scores 0..<18 s (window start = -6 s, track t = (f - 300) * 0.02 s).
        splitModel.peaksForCall = [
            [
                750: k, 751: a, 752: f, 753: i,
                875: m, 876: u,
                896: k, 897: a, 898: f, 899: i,
                1010: t, 1011: i,
            ],
            [:],
        ]
        let splitAligner = LyricsForcedAligner(lines: lines, model: splitModel, anchors: anchors, lineWindow: 1.5, holdBack: 2.0)
        let firstChunk = AudioSyncManager.AudioChunkRequest(
            samples: (0..<(18 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: false
        )
        let firstWords = try await splitAligner.transcribe(firstChunk)
        let secondWords = try await splitAligner.transcribe(chunk(start: 18, isFinal: true))
        let allSplitWords = firstWords + secondWords
        XCTAssertEqual(allSplitWords.filter { $0.sourceLineId == 0 }.count, 4)
        let line1Split = allSplitWords.first { $0.sourceLineId == 1 }
        XCTAssertEqual(line1Split?.startTime ?? 0, 11.50, accuracy: 0.04)
    }

    func testUncrowdEchoSuffixesRecoversModerateFollowerAcrossMultipleEchoes() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let k = try XCTUnwrap(vocab["k"])
        let a = try XCTUnwrap(vocab["a"])
        let f = try XCTUnwrap(vocab["f"])
        let i = try XCTUnwrap(vocab["i"])
        let m = try XCTUnwrap(vocab["m"])
        let u = try XCTUnwrap(vocab["u"])
        let l = try XCTUnwrap(vocab["l"])
        let t = try XCTUnwrap(vocab["t"])
        let lines = [
            LyricLine(id: -1, timestamp: 5.0, text: "la"),
            LyricLine(id: 0, timestamp: 9.0, text: "ka fi (ka fi)"),
            LyricLine(id: 1, timestamp: 11.4, text: "mu"),
            LyricLine(id: 2, timestamp: 13.0, text: "la ta (la ta)"),
            LyricLine(id: 3, timestamp: 14.6, text: "ti"),
            LyricLine(id: 4, timestamp: 20.0, text: "ta"),
        ]
        let anchors: [Int: ClosedRange<Double>] = [-1: 5.0...5.1]

        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // Line 0 echo (11.92..12.00 s) pushes line 1 ("mu") to weak decoy at 12.20 s; real moderate "mu"
        // (conf ≈ 0.055 < onsetLockConfidence) is at 11.50 s. Later in the same batch, line 2 echo (15.20..15.28 s)
        // pushes line 3 ("ti") to 15.50 s while real moderate "ti" (conf ≈ 0.055) is at 14.70 s.
        model.peaksForCall = [[
            450: k, 451: a, 452: f, 453: i,
            575: m, 576: u,
            596: k, 597: a, 598: f, 599: i,
            610: m, 611: u,
            650: l, 651: a, 652: t, 653: a,
            735: t, 736: i,
            760: l, 761: a, 762: t, 763: a,
            775: t, 776: i,
            1000: t, 1001: a,
        ]]
        model.logProbabilityByFrame = [
            575: -2.9, 576: -2.9, // conf ≈ 0.055 >= minUncrowdConfidence (0.03), < onsetLockConfidence (0.08)
            610: -3.1, 611: -3.1, // conf ≈ 0.045
            735: -2.9, 736: -2.9,
            775: -3.1, 776: -3.1,
        ]
        let fullChunk = AudioSyncManager.AudioChunkRequest(
            samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: true
        )
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: anchors, lineWindow: 1.5, holdBack: 2.0)
        let words = try await aligner.transcribe(fullChunk)
        XCTAssertEqual(words.first { $0.sourceLineId == 1 }?.startTime ?? 0, 11.50, accuracy: 0.04)
        XCTAssertEqual(words.first { $0.sourceLineId == 3 }?.startTime ?? 0, 14.70, accuracy: 0.04)

        // A weak retry jumping > 0.5 s early before expectedOnset must still be rejected.
        let decoyModel = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        decoyModel.peaksForCall = [[
            450: k, 451: a, 452: f, 453: i,
            540: m, 541: u, // 10.80 s = -0.60 s before expected 11.40 s, conf ≈ 0.055 (< onsetLockConfidence)
            596: k, 597: a, 598: f, 599: i,
            605: m, 606: u, // 12.10 s, conf ≈ 0.045
            650: l, 651: a, 652: t, 653: a,
            735: t, 736: i,
            1000: t, 1001: a,
        ]]
        decoyModel.logProbabilityByFrame = [
            540: -2.9, 541: -2.9,
            605: -3.1, 606: -3.1,
        ]
        let decoyAligner = LyricsForcedAligner(lines: lines, model: decoyModel, anchors: anchors, lineWindow: 1.5, holdBack: 2.0)
        let decoyWords = try await decoyAligner.transcribe(fullChunk)
        XCTAssertEqual(decoyWords.first { $0.sourceLineId == 1 }?.startTime ?? 0, 12.10, accuracy: 0.04)
    }

    func testUncrowdEchoSuffixesDoesNotYankOnTimeFollowerOntoSequentialEcho() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let k = try XCTUnwrap(vocab["k"])
        let a = try XCTUnwrap(vocab["a"])
        let f = try XCTUnwrap(vocab["f"])
        let i = try XCTUnwrap(vocab["i"])
        let m = try XCTUnwrap(vocab["m"])
        let u = try XCTUnwrap(vocab["u"])
        let t = try XCTUnwrap(vocab["t"])
        let lines = [
            LyricLine(id: -1, timestamp: 5.0, text: "la"),
            LyricLine(id: 0, timestamp: 9.0, text: "ka fi (ka fi)"),
            LyricLine(id: 1, timestamp: 11.4, text: "ma tu"),
            LyricLine(id: 2, timestamp: 16.0, text: "ta"),
        ]
        let anchors: [Int: ClosedRange<Double>] = [-1: 5.0...5.1]

        // Line 0 lead at 9.00..9.08 s and its real sequential echo at 10.70..11.24 s (echoEnd - leadEnd >= 0.4 s).
        // Line 1 is already sung on time right after the echo at 11.30..11.36 s (<= expectedOnset 11.4 + 0.4 s),
        // while a strong single syllable "m a" inside the echo at 10.76 s + weak "t u" at 10.90 s gives a higher
        // opening word confidence (>= 0.08) without reaching onsetLockConfidence overall (< 0.08).
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        model.peaksForCall = [[
            450: k, 451: a, 452: f, 453: i,
            535: k, 536: a,
            538: m, 539: a,
            545: t, 546: u,
            560: f, 561: i,
            565: m, 566: a, 567: t, 568: u,
            800: t, 801: a,
        ]]
        model.logProbabilityByFrame = [
            538: -2.0, 539: -2.0, // "ma" opening fluke conf ≈ 0.135 (>= 0.08) inside echo
            545: -3.7, 546: -3.7, // "tu" weak conf ≈ 0.025 (mean ≈ 0.08? keep mean < 0.08)
            565: -2.9, 566: -2.9, 567: -2.9, 568: -2.9, // real on-time "ma tu" conf ≈ 0.055
        ]
        // Make "t u" slightly weaker (-4.2 -> 0.015) so line 1 retry mean = (0.135 + 0.015)/2 = 0.075 (< 0.08),
        // yet higher than on-time mean (0.055) while retriedFirst (10.76) sits > 0.5 s before expectedOnset (11.4).
        model.logProbabilityByFrame[545] = -4.2
        model.logProbabilityByFrame[546] = -4.2

        let fullChunk = AudioSyncManager.AudioChunkRequest(
            samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: true
        )
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: anchors, lineWindow: 1.5, holdBack: 2.0)
        let words = try await aligner.transcribe(fullChunk)
        XCTAssertEqual(words.filter { $0.sourceLineId == 0 }.count, 4)
        XCTAssertEqual(words.first { $0.sourceLineId == 1 }?.startTime ?? 0, 11.30, accuracy: 0.04)
    }

    func testTrailingSustainedVowelBlankIsKeptWhileStretchedWeakOpeningWordIsRejected() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let k = try XCTUnwrap(vocab["k"])
        let a = try XCTUnwrap(vocab["a"])
        let t = try XCTUnwrap(vocab["t"])
        let fullChunk = AudioSyncManager.AudioChunkRequest(
            samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: true
        )

        // Multi-word line whose trailing held word "ta" bridges a 0.90 s vowel sustain (<= maxOffsetDeviation)
        // keeps the cleanly aligned phrase when the leading word starts on time.
        let sustainedModel = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        sustainedModel.peaksForCall = [[
            500: k, 501: a, // 10.00..10.04 s
            510: t, 556: a, // 10.20..11.14 s (45 blank frames = 0.90 s internal blank in trailing word)
        ]]
        sustainedModel.logProbabilityByFrame = [
            500: -2.8, 501: -2.8, // conf ≈ 0.06
            510: -2.8, 556: -2.8,
        ]
        let sustainedAligner = LyricsForcedAligner(
            lines: [LyricLine(id: 0, timestamp: 10.0, text: "ka ta")],
            model: sustainedModel
        )
        let sustainedWords = try await sustainedAligner.transcribe(fullChunk)
        XCTAssertEqual(sustainedWords.map(\.text), ["ka", "ta"])
        XCTAssertEqual(sustainedWords.first?.startTime ?? 0, 10.00, accuracy: 0.02)

        // An ultra-weak (< 0.02) stretched opening word (> 0.75 s duration, >= 0.45 s internal blank)
        // pulling line onset early before a following word must be rejected.
        let f = try XCTUnwrap(vocab["f"])
        let m = try XCTUnwrap(vocab["m"])
        let u = try XCTUnwrap(vocab["u"])
        let ghostOpeningModel = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // Opening word "muf" spans 8.30..9.12 s (duration 0.82 s > 0.75 s) with a 0.50 s internal blank gap
        // (>= 0.45 s, <= 0.60 s) at ultra-weak confidence (< 0.02) before "ta" at 9.20 s (raw 9.2 s).
        ghostOpeningModel.peaksForCall = [[
            415: m, 441: u, 455: f,
            460: t, 461: a,
        ]]
        ghostOpeningModel.logProbabilityByFrame = [
            415: -4.2, 441: -4.2, 455: -4.2, // conf ≈ 0.015
            460: -2.8, 461: -2.8,
        ]
        let ghostOpeningAligner = LyricsForcedAligner(
            lines: [LyricLine(id: 0, timestamp: 9.2, text: "muf ta")],
            model: ghostOpeningModel
        )
        let ghostOpeningWords = try await ghostOpeningAligner.transcribe(fullChunk)
        XCTAssertTrue(ghostOpeningWords.isEmpty, "an ultra-weak stretched opening word bridging a long gap must be rejected")
    }

    func testUncrowdEchoSuffixesKeepsTrailingContextLineToPreventDriftRejection() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let k = try XCTUnwrap(vocab["k"])
        let a = try XCTUnwrap(vocab["a"])
        let f = try XCTUnwrap(vocab["f"])
        let i = try XCTUnwrap(vocab["i"])
        let m = try XCTUnwrap(vocab["m"])
        let u = try XCTUnwrap(vocab["u"])
        let t = try XCTUnwrap(vocab["t"])
        let o = try XCTUnwrap(vocab["o"])
        let lines = [
            LyricLine(id: -1, timestamp: 5.0, text: "ka"),
            LyricLine(id: 0, timestamp: 9.0, text: "ka fi (ka fi)"),
            LyricLine(id: 1, timestamp: 11.4, text: "mu"),
            LyricLine(id: 2, timestamp: 12.6, text: "to ma"),
            LyricLine(id: 3, timestamp: 13.8, text: "a tu"),
            LyricLine(id: 4, timestamp: 14.2, text: "ta"),
            LyricLine(id: 5, timestamp: 17.5, text: "la"),
        ]
        let anchors: [Int: ClosedRange<Double>] = [-1: 5.0...5.1]

        // Chunk 0 covers 0..<18 s with holdBack 2.0 s -> coveredEnd ≈ 15.98 s.
        // Batch is [0, 1, 2, 3], kept is [0, 1, 2], and line 3 ("a tu") is the unkept trailing context.
        // Call 0 scores 0..<18 s (window start = -6 s, frame = 300 + t / 0.02):
        //   line 0 lead at 9.00..9.08 s (750..753), echo overlapping line 1 at 11.92..12.00 s (896..899),
        //   line 1 ("mu") moderate at 11.50 s (875..876) & weak decoy at 12.20 s (910..911),
        //   line 2 ("to ma") at 12.60..12.68 s (930..933) with strong "m" and weak final "a",
        //   line 3 ("a tu") at 14.30..14.34 s (1015..1017) starting with strong "a" that stretches line 2's
        //   final "ma" across a >1.25 s internal blank gap if uncrowd drops line 3 from its retry batch.
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        model.peaksForCall = [
            [
                750: k, 751: a, 752: f, 753: i,
                875: m, 876: u,
                896: k, 897: a, 898: f, 899: i,
                910: m, 911: u,
                930: t, 931: o, 932: m,
                1015: a, 1016: t, 1017: u,
            ],
            [:],
        ]
        model.secondaryPeaksForCall = [
            [933: (token: a, logProbability: -4.5)],
            [:],
        ]
        model.logProbabilityByFrame = [
            875: -2.9, 876: -2.9, // conf ≈ 0.055 (real line 1, rescued by uncrowd)
            910: -3.2, 911: -3.2, // conf ≈ 0.041 (decoy after echo)
            930: -2.4, 931: -2.4, // "to" moderate so baseline line 2 isn't locked
            932: -2.4, 933: -0.2, // "m" anchored at 12.64 s, frame 933 prefers blank (-0.2) over weak "a" (-4.5)
            1015: -1.8, // line 3's "a" at 14.30 s (< lockConfidence if stolen by "ma", beats -4.5 at 933)
        ]
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: anchors, lineWindow: 1.5, holdBack: 2.0)
        let firstChunk = AudioSyncManager.AudioChunkRequest(
            samples: (0..<(18 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: false
        )
        let firstWords = try await aligner.transcribe(firstChunk)
        XCTAssertEqual(firstWords.first { $0.sourceLineId == 1 }?.startTime ?? 0, 11.50, accuracy: 0.04)
        let line2Words = firstWords.filter { $0.sourceLineId == 2 }
        XCTAssertEqual(line2Words.map(\.text), ["to", "ma"])
        XCTAssertEqual(line2Words.first?.startTime ?? 0, 12.60, accuracy: 0.04)
    }

    func testUncrowdEchoSuffixesDoesNotYankEchoAdjacentFollowerOntoKeptEchoWhenOffsetIsEarly() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let k = try XCTUnwrap(vocab["k"])
        let a = try XCTUnwrap(vocab["a"])
        let f = try XCTUnwrap(vocab["f"])
        let i = try XCTUnwrap(vocab["i"])
        let m = try XCTUnwrap(vocab["m"])
        let t = try XCTUnwrap(vocab["t"])
        let u = try XCTUnwrap(vocab["u"])
        let lines = [
            LyricLine(id: -1, timestamp: 5.0, text: "ka"),
            LyricLine(id: 0, timestamp: 9.5, text: "ka fi (ka fi)"),
            LyricLine(id: 1, timestamp: 11.4, text: "ma tu"),
            LyricLine(id: 2, timestamp: 16.0, text: "ta"),
        ]
        // Negative anchor offset (-0.50 s) makes line 1's expectedOnset = 10.90 s, which sits inside line 0's
        // kept sequential echo (10.70..11.24 s). True line 1 sits right after echoEnd at 11.34 s (> 10.90 + 0.4).
        let anchors: [Int: ClosedRange<Double>] = [-1: 4.5...4.6]
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        model.peaksForCall = [[
            450: k, 451: a, 452: f, 453: i,
            535: k, 536: a,
            538: m, 539: a,
            545: t, 546: u,
            560: f, 561: i,
            567: m, 568: a, 569: t, 570: u,
            800: t, 801: a,
        ]]
        model.logProbabilityByFrame = [
            538: -1.5, 539: -1.5, // unlocked fluke inside line 0's echo (mean ~0.125 < lockConfidence 0.15)
            545: -3.6, 546: -3.6,
            567: -2.9, 568: -2.9, 569: -2.9, 570: -2.9,
        ]
        let fullChunk = AudioSyncManager.AudioChunkRequest(
            samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: true
        )
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: anchors, lineWindow: 1.5, holdBack: 2.0)
        let words = try await aligner.transcribe(fullChunk)
        XCTAssertEqual(words.filter { $0.sourceLineId == 0 }.count, 4)
        XCTAssertEqual(words.first { $0.sourceLineId == 1 }?.startTime ?? 0, 11.34, accuracy: 0.04)
    }

    func testMinimumWordRateLineAtFloatBoundaryIsNotDroppedAsSquished() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let k = try XCTUnwrap(vocab["k"])
        let a = try XCTUnwrap(vocab["a"])
        let f = try XCTUnwrap(vocab["f"])
        let i = try XCTUnwrap(vocab["i"])
        let m = try XCTUnwrap(vocab["m"])
        let u = try XCTUnwrap(vocab["u"])
        let t = try XCTUnwrap(vocab["t"])
        let l = try XCTUnwrap(vocab["l"])
        // Mirror 95.00 s chunk offset where 40 frames (0.80 s = 5 * 0.16) evaluates to 0.7999999999999972 s in Double.
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        // Chunk [95..119] -> runFrame f aligns at t = 95.0 + f * 0.02.
        // Choose f = 400 (103.00 s) .. f = 439 (end 440 = 103.80 s): 40 frames -> diff = 0.7999999999999972 < 0.80.
        model.peaksForCall = [[
            400: k, 401: a,
            408: f, 409: i,
            416: m, 417: u,
            424: t, 425: a,
            438: l, 439: a,
        ]]
        model
            .logProbabilityByFrame = Dictionary(
                uniqueKeysWithValues: [400, 401, 408, 409, 416, 417, 424, 425, 438, 439]
            .map { ($0, -2.5) }
            ) // conf ≈ 0.082 < lockConfidence
        let aligner = LyricsForcedAligner(lines: [LyricLine(id: 0, timestamp: 103.0, text: "ka fi mu ta la")], model: model)
        let fullChunk = AudioSyncManager.AudioChunkRequest(
            samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 95.0,
            playbackRate: 1,
            isFinal: true
        )
        let words = try await aligner.transcribe(fullChunk)
        XCTAssertEqual(words.map(\.text), ["ka", "fi", "mu", "ta", "la"])
    }

    private func chunk(start: Double, isFinal: Bool = false, startsNewSpan: Bool = false) -> AudioSyncManager.AudioChunkRequest {
        AudioSyncManager.AudioChunkRequest(
            samples: (0..<(12 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: start,
            playbackRate: 1,
            isFinal: isFinal,
            startsNewSpan: startsNewSpan
        )
    }

    func testLatinReadingsAndSyllablesExpandSpelledInitialisms() {
        let takeLine = ForcedAlignmentText.words(for: "T-A-K-E, take me", script: .latin)
        XCTAssertEqual(takeLine.map(\.reading), ["tiakai", "take", "me"])
        XCTAssertEqual(takeLine.map(\.display), ["T-A-K-E,", "take", "me"])
        XCTAssertEqual(
            ForcedAlignmentText.syllables(of: takeLine[0], script: .latin),
            [
                .init(display: "T-", letterCount: 2),
                .init(display: "A-", letterCount: 1),
                .init(display: "K-", letterCount: 2),
                .init(display: "E,", letterCount: 1),
            ]
        )

        let examples = [
            ("Y-M-C-A", ["waiemsia"]),
            ("B-T-S", ["bities"]),
            ("S-O-S", ["esoes"]),
            ("O-K", ["oka"]),
            ("D-J", ["dije"]),
            ("(O-K!)", ["oka"]),
            // Non-initialisms keep normal pronunciation: compound words, stutters, and exclamations.
            ("T-shirt x-ray C-C-COLD A-A-A O-O-H o-o-h", ["tshirt", "xray", "ccold", "aa", "ooh", "ooh"]),
        ]
        for (text, expected) in examples {
            let words = ForcedAlignmentText.words(for: text, script: .latin)
            XCTAssertEqual(words.map(\.reading), expected, text)
            XCTAssertEqual(words.map(\.display).joined(separator: " "), text)
        }
    }

    func testSpelledInitialismStopsPrecedingRepeatedWordsFromStealingFollowingLineBeat() async throws {
        let vocab = ForcedAlignmentText.vocabulary
        let g = try XCTUnwrap(vocab["g"])
        let o = try XCTUnwrap(vocab["o"])
        let n = try XCTUnwrap(vocab["n"])
        let a = try XCTUnwrap(vocab["a"])
        let d = try XCTUnwrap(vocab["d"])
        let t = try XCTUnwrap(vocab["t"])
        let i = try XCTUnwrap(vocab["i"])
        let k = try XCTUnwrap(vocab["k"])
        let e = try XCTUnwrap(vocab["e"])
        let m = try XCTUnwrap(vocab["m"])
        let lines = [
            LyricLine(id: -1, timestamp: 5.0, text: "la"),
            LyricLine(id: 0, timestamp: 9.0, text: "go on, and on, and on"),
            LyricLine(id: 1, timestamp: 10.2, text: "T-A-K-E, take me"),
            LyricLine(id: 2, timestamp: 16.0, text: "ta"),
        ]
        let anchors: [Int: ClosedRange<Double>] = [-1: 5.0...5.1]

        // Line 0 ("go on, and on, and on") sings moderately through 9.10..10.02 s, followed immediately by
        // crisp spelled "T-A-K-E" at 10.30..10.70 s and "take me" at 10.80..10.94 s.
        // Without spelled initialism expansion, "T-A-K-E," and "take" collide on [t, a, k, e], letting
        // line 0's trailing "on, and on" latch onto 10.42..10.70 s and delay line 1 past "T-A-K-E".
        let model = FakeAcousticModel(windowSampleCount: 24 * 16000, frameCount: 1200)
        model.peaksForCall = [[
            455: g, 456: o,
            460: o, 464: n,
            470: a, 471: n, 472: d,
            477: o, 481: n,
            487: a, 488: n, 489: d,
            494: o, 500: n,
            515: t, 517: i,
            521: a,
            526: k, 527: a,
            535: i,
            540: t, 541: a, 542: k, 543: e,
            546: m, 547: e,
            800: t, 801: a,
        ]]
        for f in [455, 456, 460, 464, 470, 471, 472, 477, 481, 487, 488, 489, 494, 500] {
            model.logProbabilityByFrame[f] = -2.4
        }
        // Make "a" (521, 527) and "i" (535) strongly resonant while "take me" (540..547) is clear (-1.0)
        for f in [515, 517, 521, 526, 527, 535] {
            model.logProbabilityByFrame[f] = -0.3
        }
        // Extra "e" at 536 so literal "take" could also steal 535/536 while leaving "a","n","d" attractive to line 0
        model.peaksForCall[0][522] = n
        model.logProbabilityByFrame[522] = -0.4
        model.peaksForCall[0][528] = n
        model.logProbabilityByFrame[528] = -0.4
        model.peaksForCall[0][536] = e
        model.logProbabilityByFrame[536] = -0.4
        for f in [540, 541, 542, 543, 546, 547] {
            model.logProbabilityByFrame[f] = -1.0
        }

        let fullChunk = AudioSyncManager.AudioChunkRequest(
            samples: (0..<(24 * 16000)).map { Float($0 % 7 + 1) / 8 },
            sampleRate: 16000,
            chunkStartTime: 0,
            playbackRate: 1,
            isFinal: true
        )
        let aligner = LyricsForcedAligner(lines: lines, model: model, anchors: anchors, lineWindow: 1.5, holdBack: 2.0)
        let words = try await aligner.transcribe(fullChunk)
        let line0LastEnd = words.filter { $0.sourceLineId == 0 }.map { $0.startTime + $0.duration }.max() ?? 0
        let line1First = words.first { $0.sourceLineId == 1 }
        XCTAssertLessThanOrEqual(line0LastEnd, 10.10)
        XCTAssertEqual(line1First?.startTime ?? 0, 10.30, accuracy: 0.04)
        XCTAssertEqual(line1First?.syllables?.map(\.text), ["T-", "A-", "K-", "E,"])
    }
}

private enum FakeAcousticModelError: Error {
    case predictionFailed
}

private final class FakeAcousticModel: CTCAcousticModel, @unchecked Sendable {
    let windowSampleCount: Int
    let frameCount: Int
    let vocabSize: Int
    var alphabet: AlignerAlphabet = .mms
    var spikeAllowance = 0.0
    var onsetShift = 0.0
    /// Peak frames (frame -> token) per call, in call order; later calls get all-blank output.
    var peaksForCall: [[Int: Int]] = []
    /// Optional non-primary token log-probabilities (frame -> (token, logProb)) per call.
    var secondaryPeaksForCall: [[Int: (token: Int, logProbability: Float)]] = []
    /// Peak frames heard only weakly.
    var weakFrames: Set<Int> = []
    var weakLogProbability: Float = -2
    var logProbabilityByFrame: [Int: Float] = [:]
    /// Zero-based calls that throw instead of predicting; they keep `peaksForCall` for the next call.
    var failingCalls: Set<Int> = []
    private(set) var windows: [[Float]] = []

    init(windowSampleCount: Int, frameCount: Int, vocabSize: Int = 31) {
        self.windowSampleCount = windowSampleCount
        self.frameCount = frameCount
        self.vocabSize = vocabSize
    }

    func logProbabilities(window: [Float]) throws -> [Float] {
        windows.append(window)
        if failingCalls.contains(windows.count - 1) { throw FakeAcousticModelError.predictionFailed }
        let peaks = peaksForCall.isEmpty ? [:] : peaksForCall.removeFirst()
        let secondary = secondaryPeaksForCall.isEmpty ? [:] : secondaryPeaksForCall.removeFirst()
        var values = [Float](repeating: -10, count: frameCount * vocabSize)
        for frame in 0..<frameCount {
            let defaultProbability = weakFrames.contains(frame) ? weakLogProbability : -0.01
            values[frame * vocabSize + (peaks[frame] ?? CTCForcedAlignment.blank)] = logProbabilityByFrame[frame] ?? defaultProbability
            if let extra = secondary[frame] {
                values[frame * vocabSize + extra.token] = extra.logProbability
            }
        }
        return values
    }
}
