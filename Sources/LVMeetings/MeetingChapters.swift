import Foundation
import LVCore

/// Live chapter segmentation over settled transcript, in fixed windows (~3 minutes).
///
/// Pure value: no model, no clock. The caller ingests settled lines, asks for the next ready
/// window, obtains a judgement (`MeetingTopicJudging`, usually on-device Foundation Models) and
/// applies it. Chapters are contiguous, with confirmed changes snapped to nearby speech onsets.
///
/// Judgement handling:
/// - `.newChapter(title)` with no chapter yet opens the first chapter at the start of the
///   uncovered span; otherwise it closes the current chapter near the window start and opens a new
///   one (a title equal to the current one, ignoring case, is treated as a continuation).
/// - `.continued` extends the current chapter.
/// - `nil` (model unavailable, timed out, invalid) extends the current chapter, or leaves the
///   span uncovered if no chapter exists yet, so a later valid judgement still covers it.
///   With Apple Intelligence off the detector yields no chapters rather than invented ones.
/// - A window with no settled text never calls the judge and is treated as a continuation.
public struct MeetingChapterDetector: Sendable {
    public struct Configuration: Sendable, Equatable {
        public var windowSeconds: Double
        /// The trailing partial window is judged at finish only if at least this long.
        public var minimumFinalWindowSeconds: Double
        public var maximumExcerptCharacters: Int
        public var previousExcerptCharacters: Int
        public var maximumChapters: Int
        public var maximumTitleCharacters: Int
        public init(windowSeconds: Double = 180, minimumFinalWindowSeconds: Double = 45, maximumExcerptCharacters: Int = 2_400, previousExcerptCharacters: Int = 500, maximumChapters: Int = 60, maximumTitleCharacters: Int = 60) {
            self.windowSeconds = max(windowSeconds, 1)
            self.minimumFinalWindowSeconds = minimumFinalWindowSeconds
            self.maximumExcerptCharacters = maximumExcerptCharacters
            self.previousExcerptCharacters = previousExcerptCharacters
            self.maximumChapters = max(maximumChapters, 1)
            self.maximumTitleCharacters = max(maximumTitleCharacters, 1)
        }
    }

    public let configuration: Configuration
    public private(set) var chapters: [MeetingChapter] = []
    /// Start of the next window to judge (seconds from meeting origin).
    public private(set) var windowStart: Double = 0
    public private(set) var settledThrough: Double = 0
    /// Start of the span not yet covered by any chapter (only meaningful while `chapters` is empty).
    private var uncoveredStart: Double = 0
    private var pending: [MeetingTranscriptLine] = []
    private var previousExcerpt = ""
    private var precedingSpeechEnd: Double = 0
    public private(set) var isFinished = false

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// Adds settled lines. `settledThrough` defaults to the latest line end; it never moves back.
    /// Lines that start before the current window (already judged) are ignored.
    public mutating func ingest(_ lines: [MeetingTranscriptLine], settledThrough: Double? = nil) {
        guard !isFinished else { return }
        let fresh = lines.filter { $0.start >= windowStart && $0.end >= $0.start }
        pending.append(contentsOf: fresh)
        pending.sort { ($0.start, $0.end) < ($1.start, $1.end) }
        let latest = settledThrough ?? fresh.map(\.end).max() ?? self.settledThrough
        self.settledThrough = max(self.settledThrough, latest)
    }

    /// The next full window, if the settled transcript has reached its end.
    public func nextWindow() -> MeetingTopicWindow? {
        guard !isFinished else { return nil }
        let end = windowStart + configuration.windowSeconds
        guard settledThrough >= end else { return nil }
        return window(until: end)
    }

    /// The trailing partial window at meeting end, if long enough and non-empty.
    public func finalWindow(endSeconds: Double) -> MeetingTopicWindow? {
        guard !isFinished, endSeconds - windowStart >= configuration.minimumFinalWindowSeconds else { return nil }
        let candidate = window(until: endSeconds)
        return candidate.excerpt.isEmpty ? nil : candidate
    }

    private func window(until end: Double) -> MeetingTopicWindow {
        // Hex src/meeting/chapters.rs coalesces the selected window. Sentences after the
        // boundary remain available for the next window, even during a long monologue.
        let entries = pending.prefix { $0.start < end }.enumerated().map { index, line in
            TranscriptTurn(id: String(index), source: line.source?.rawValue ?? String(index),
                           speaker: line.speaker, speakerLabel: line.speakerLabel ?? "",
                           start: line.start, end: line.end, text: line.text)
        }
        let lines = TranscriptTurnBuilder.build(entries).map(\.line)
        return MeetingTopicWindow(
            currentChapterTitle: chapters.last?.title,
            previousExcerpt: previousExcerpt,
            excerpt: MeetingExcerpt.lines(lines, maxCharacters: configuration.maximumExcerptCharacters),
            windowStart: windowStart,
            windowEnd: end
        )
    }

    /// Applies a judgement for `window`. Stale windows (already applied) are ignored.
    public mutating func apply(_ judgement: MeetingTopicJudgement?, to window: MeetingTopicWindow) {
        guard !isFinished, window.windowStart == windowStart, window.windowEnd > windowStart else { return }
        let end = window.windowEnd

        switch window.excerpt.isEmpty ? nil : judgement {
        case .newChapter(let rawTitle):
            let title = sanitizeTitle(rawTitle)
            if title.isEmpty {
                extendCurrent(to: end)
            } else if let current = chapters.last {
                if current.title.caseInsensitiveCompare(title) == .orderedSame || chapters.count >= configuration.maximumChapters {
                    extendCurrent(to: end)
                } else {
                    let boundary = refinedBoundary(for: window)
                    chapters[chapters.count - 1].endSeconds = boundary
                    chapters.append(MeetingChapter(id: MeetingChapter.stableID(startSeconds: boundary), title: title, startSeconds: boundary, endSeconds: end))
                }
            } else {
                chapters.append(MeetingChapter(id: MeetingChapter.stableID(startSeconds: uncoveredStart), title: title, startSeconds: uncoveredStart, endSeconds: end))
            }
        case .continued, .none:
            extendCurrent(to: end)
        }

        if !window.excerpt.isEmpty {
            previousExcerpt = String(window.excerpt.suffix(configuration.previousExcerptCharacters))
        }
        for line in pending.prefix(while: { $0.start < end }) where !line.text.allSatisfy(\.isWhitespace) {
            precedingSpeechEnd = max(precedingSpeechEnd, line.end)
        }
        pending.removeAll { $0.start < end }
        windowStart = end
    }

    /// Look in the leading part of the judged window for an onset after a pause. Keep the
    /// nominal cut when it is already between lines and there is no clear pause nearby.
    private func refinedBoundary(for window: MeetingTopicWindow) -> Double {
        let start = window.windowStart
        let lookahead = min(30, (window.windowEnd - start) / 4)
        var speechEnd = precedingSpeechEnd
        for line in pending.prefix(while: { $0.start <= start + lookahead })
        where line.end > line.start && !line.text.allSatisfy(\.isWhitespace) {
            if line.start >= speechEnd, line.start - speechEnd >= 3 || precedingSpeechEnd > start {
                return line.start
            }
            speechEnd = max(speechEnd, line.end)
        }
        return start
    }

    /// Closes the last chapter at `endSeconds` and stops accepting input.
    @discardableResult
    public mutating func finish(endSeconds: Double) -> [MeetingChapter] {
        guard !isFinished else { return chapters }
        if let last = chapters.indices.last {
            chapters[last].endSeconds = max(chapters[last].endSeconds, endSeconds)
        }
        isFinished = true
        pending.removeAll()
        return chapters
    }

    private mutating func extendCurrent(to end: Double) {
        guard let last = chapters.indices.last else { return }
        chapters[last].endSeconds = max(chapters[last].endSeconds, end)
    }

    func sanitizeTitle(_ raw: String) -> String {
        var title = MeetingExcerpt.collapseWhitespace(raw)
        let quotes: Set<Character> = ["\"", "'", "“", "”", "‘", "’", "`", "*", "#"]
        while let first = title.first, quotes.contains(first) { title.removeFirst() }
        while let last = title.last, quotes.contains(last) || last == "." { title.removeLast() }
        title = title.trimmingCharacters(in: .whitespaces)
        if title.count > configuration.maximumTitleCharacters {
            title = String(title.prefix(configuration.maximumTitleCharacters)).trimmingCharacters(in: .whitespaces)
        }
        return title
    }
}

// MARK: - Post-finalize

extension MeetingChapterDetector {
    /// Chapters for a finished transcript, without a live rolling transcript: feeds every line as
    /// settled, judges each full window in order, then the trailing partial window, and closes the
    /// last chapter at `endSeconds` (default: the latest line end). Same rules as the live path,
    /// so a judge that is unavailable yields no chapters rather than invented ones.
    public static func detectChapters(
        from lines: [MeetingTranscriptLine],
        judge: any MeetingTopicJudging,
        configuration: Configuration = Configuration(),
        endSeconds: Double? = nil
    ) async -> [MeetingChapter] {
        let visible = lines.filter { $0.end >= $0.start && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let latest = visible.map(\.end).max() else { return [] }
        let end = max(endSeconds ?? latest, 0)
        let tracker = LiveChapterTracker(judge: judge, configuration: configuration)
        await tracker.ingest(visible, settledThrough: end)
        return await tracker.finish(endSeconds: end)
    }

    /// Chapters for finalized derived segments (e.g. `DerivedTranscript.segments`).
    public static func detectChapters(
        from segments: [TranscriptSegment],
        judge: any MeetingTopicJudging,
        configuration: Configuration = Configuration(),
        endSeconds: Double? = nil
    ) async -> [MeetingChapter] {
        await detectChapters(from: segments.map(MeetingTranscriptLine.init), judge: judge, configuration: configuration, endSeconds: endSeconds)
    }

    /// Chapters for the visible transcript of a document (user edits applied, deleted rows
    /// excluded), e.g. `MeetingDocumentModel.rows`.
    public static func detectChapters(
        from rows: [MeetingRow],
        judge: any MeetingTopicJudging,
        configuration: Configuration = Configuration(),
        endSeconds: Double? = nil
    ) async -> [MeetingChapter] {
        let lines = rows.map { TranscriptTurn($0).line }
        return await detectChapters(from: lines, judge: judge, configuration: configuration, endSeconds: endSeconds)
    }
}

/// Drives a `MeetingChapterDetector` with a topic judge. Judgements run one at a time in window
/// order; concurrent `ingest` calls only add lines and let the in-flight drain pick them up.
public actor LiveChapterTracker {
    private var detector: MeetingChapterDetector
    private let judge: any MeetingTopicJudging
    private var draining = false
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    public init(judge: any MeetingTopicJudging, configuration: MeetingChapterDetector.Configuration = MeetingChapterDetector.Configuration()) {
        self.judge = judge
        self.detector = MeetingChapterDetector(configuration: configuration)
    }

    public var chapters: [MeetingChapter] { detector.chapters }

    /// Adds settled lines and judges every window that became ready. Returns the chapters.
    @discardableResult
    public func ingest(_ lines: [MeetingTranscriptLine], settledThrough: Double? = nil) async -> [MeetingChapter] {
        detector.ingest(lines, settledThrough: settledThrough)
        guard !draining else { return detector.chapters }
        draining = true
        while let window = detector.nextWindow() {
            await judgeAndApply(window)
        }
        markIdle()
        return detector.chapters
    }

    /// Judges the trailing partial window (if long enough), then closes the last chapter.
    @discardableResult
    public func finish(endSeconds: Double) async -> [MeetingChapter] {
        while draining { await waitUntilIdle() }
        draining = true
        // Full windows first (input may have arrived without an ingest drain), then the tail.
        while let window = detector.nextWindow(), window.windowEnd <= endSeconds {
            await judgeAndApply(window)
        }
        if let tail = detector.finalWindow(endSeconds: endSeconds) {
            await judgeAndApply(tail)
        }
        let result = detector.finish(endSeconds: endSeconds)
        markIdle()
        return result
    }

    private func judgeAndApply(_ window: MeetingTopicWindow) async {
        let judgement: MeetingTopicJudgement? = window.excerpt.isEmpty ? nil : await judge.judge(window)
        detector.apply(judgement, to: window)
    }

    private func waitUntilIdle() async {
        guard draining else { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    private func markIdle() {
        draining = false
        let waiters = idleWaiters
        idleWaiters = []
        for waiter in waiters { waiter.resume() }
    }
}
