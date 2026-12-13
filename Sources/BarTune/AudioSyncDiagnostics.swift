import AppKit
import Foundation
import os

/// Snapshot of one live audio sync session, shown under Settings → Audio Sync → Advanced.
struct AudioSyncDiagnostics: Equatable, Sendable {
    struct LineResult: Equatable, Sendable {
        let text: String
        let sourceTimestamp: Double
        let alignedTimestamp: Double
        let matched: Bool
    }

    static let maxStoredWords = 200

    var engine: AudioSyncEngine
    var trackDescription: String
    var localeIdentifier: String?
    /// Seconds of player audio captured, updated in whole seconds.
    var audioSeconds = 0
    var resultCount = 0
    var totalRecognizedWords = 0
    /// The most recent recognized words, oldest first, capped at `maxStoredWords`.
    var recentWords: [RecognizedAudioWord] = []
    var matchedLineCount = 0
    var matchedWordCount = 0
    var chorusRecoveredCount = 0
    var totalLines = 0
    var medianOffset: Double?
    var lineResults: [LineResult] = []
    var note: String?
    /// Latest delay between a captured sample and its delivery to BarTune, corrected for in word timings.
    var captureDelay: Double?
    var captureSampleRate: Double?
    /// Time spent isolating vocals for the latest chunk, nil when alignment used the full mix.
    var vocalSeparationSeconds: Double?
    /// Word timings changed by vocal loudness and harmonicity on the latest alignment.
    var waveformRefinement: WaveformTimingRefiner.Stats?
    var voicedFramePercent: Float?
    var updatedAt = Date()

    mutating func record(words: [RecognizedAudioWord], replacing: Bool) {
        resultCount += 1
        if replacing {
            totalRecognizedWords = words.count
            recentWords = Array(words.suffix(Self.maxStoredWords))
        } else {
            totalRecognizedWords += words.count
            recentWords = Array((recentWords + words).suffix(Self.maxStoredWords))
        }
        updatedAt = Date()
    }

    mutating func record(alignment result: AudioAlignmentResult, sourceLines: [LyricLine]) {
        matchedLineCount = result.matchedLineCount
        matchedWordCount = result.matchedWordCount
        medianOffset = result.medianOffset
        let matchedIds = Set(result.matchedLineIDs)
        let alignedById = Dictionary(result.lines.map { ($0.id, $0.timestamp) }, uniquingKeysWith: { first, _ in first })
        lineResults = sourceLines.map { line in
            LineResult(
                text: line.text,
                sourceTimestamp: line.timestamp,
                alignedTimestamp: alignedById[line.id] ?? line.timestamp,
                matched: matchedIds.contains(line.id)
            )
        }
        totalLines = sourceLines.count
        updatedAt = Date()
    }

    static func formatTime(_ seconds: Double) -> String {
        String(format: "%.2fs", seconds)
    }

    static func formatOffset(_ offset: Double?) -> String {
        guard let offset else { return "—" }
        return String(format: "%+.2fs", offset)
    }

    func formattedLineResults() -> String {
        lineResults
            .map { line in
                let mark = line.matched ? "✓" : "·"
                return "\(mark) \(Self.formatTime(line.sourceTimestamp)) → \(Self.formatTime(line.alignedTimestamp))  \(line.text)"
            }
            .joined(separator: "\n")
    }

    /// Plain-text report copied by "Copy Diagnostics".
    func report() -> String {
        var out: [String] = []
        out.append("BarTune audio sync diagnostics")
        out.append("Track: \(trackDescription)")
        out.append("Engine: \(engine.title)")
        out.append("Locale: \(localeIdentifier ?? "—")")
        out.append("Audio received: \(audioSeconds)s")
        out.append("Recognizer results: \(resultCount)")
        out.append("Words heard: \(totalRecognizedWords)")
        out.append("Lines matched: \(matchedLineCount)/\(totalLines)")
        out.append("Words matched: \(matchedWordCount)")
        if chorusRecoveredCount > 0 {
            out.append("Repeated lines recovered: \(chorusRecoveredCount)")
        }
        out.append("Measured offset: \(Self.formatOffset(medianOffset))")
        out.append("Capture delay: \(captureDelay.map(Self.formatTime) ?? "—")")
        let captureRate = captureSampleRate.map { String(format: "%.0f Hz", $0) } ?? "—"
        out.append("Capture sample rate: \(captureRate)")
        let isolation = vocalSeparationSeconds.map { "\(Self.formatTime($0)) per chunk" } ?? "—"
        out.append("Vocal separation: \(isolation)")
        if let waveformRefinement {
            out.append(
                "Waveform refinement: \(waveformRefinement.extended) notes held, "
                    + "\(waveformRefinement.dropped) words in silence dropped"
            )
        }
        if let trimmed = waveformRefinement?.harmonicityTrimmed, trimmed > 0 {
            out.append("Held notes trimmed by harmonicity: \(trimmed)")
        }
        if let voicedFramePercent {
            out.append("Voiced frames: \(String(format: "%.1f", voicedFramePercent))%")
        }
        if let note {
            out.append("Note: \(note)")
        }
        out.append("")
        out.append("Recent words (track time, confidence):")
        for word in recentWords {
            out.append("  \(Self.formatTime(word.startTime))  \(word.text)  (\(String(format: "%.2f", word.confidence)))")
        }
        out.append("")
        out.append("Lines (source → aligned):")
        for line in lineResults {
            let mark = line.matched ? "✓" : "·"
            out.append("  \(mark) \(Self.formatTime(line.sourceTimestamp)) → \(Self.formatTime(line.alignedTimestamp))  \(line.text)")
        }
        return out.joined(separator: "\n")
    }
}

@MainActor
final class AudioSyncDiagnosticsModel: ObservableObject {
    @Published private(set) var snapshot: AudioSyncDiagnostics?

    /// While true, the Copy Diagnostics button reads "Copied" as click feedback.
    @Published private(set) var reportIsCopied = false

    static let logger = Logger(subsystem: "com.arya.BarTune", category: "audio-sync")

    private var resetReportCopiedTask: Task<Void, Never>?

    /// How long "Copied" stays on the button after a copy click. Tests inject a
    /// shorter duration; production uses the 2-second default.
    let copiedLabelDuration: Duration

    init(copiedLabelDuration: Duration = .seconds(2)) {
        self.copiedLabelDuration = copiedLabelDuration
    }

    func clear() {
        snapshot = nil
    }

    func begin(engine: AudioSyncEngine, track: TrackInfo, totalLines: Int) {
        var fresh = AudioSyncDiagnostics(engine: engine, trackDescription: "\(track.artist) — \(track.title)")
        fresh.totalLines = totalLines
        snapshot = fresh
        reportIsCopied = false
        Self.logger.info("Live sync started: engine=\(engine.rawValue, privacy: .public) lines=\(totalLines, privacy: .public)")
    }

    func update(_ change: (inout AudioSyncDiagnostics) -> Void) {
        guard var current = snapshot else { return }
        change(&current)
        snapshot = current
    }

    func recordAudio(totalSeconds: Double) {
        let whole = Int(totalSeconds)
        guard let current = snapshot, whole != current.audioSeconds else { return }
        update { $0.audioSeconds = whole }
    }

    /// Records the capture delay when it changes by 10 ms or more, so the snapshot isn't republished per buffer.
    func recordCaptureDelay(_ delay: Double) {
        guard let current = snapshot, abs((current.captureDelay ?? -1) - delay) >= 0.01 else { return }
        update { $0.captureDelay = delay }
    }

    func recordCaptureSampleRate(_ rate: Double) {
        guard snapshot?.captureSampleRate != rate else { return }
        update { $0.captureSampleRate = rate }
    }

    func note(_ message: String) {
        update { $0.note = message }
        Self.logger.notice("\(message, privacy: .public)")
    }

    /// Copies the diagnostics report to the pasteboard and shows "Copied" for
    /// `copiedLabelDuration`. Each click restarts the window, so a stale timer
    /// never resets the label early.
    func copyReport(statusLabel: String, report: String, to pasteboard: NSPasteboard = .general) {
        let text = "Status: \(statusLabel)\n" + report
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else { return }
        reportIsCopied = true
        let duration = copiedLabelDuration
        resetReportCopiedTask?.cancel()
        resetReportCopiedTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.reportIsCopied = false
        }
    }
}
