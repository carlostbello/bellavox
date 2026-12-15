import Foundation
import LVCore
import LVMeetings

// Stemmed, fuzzy, BM25-ranked search over meetings (titles, notes, chapters, transcript
// segments) and dictation history. Behavioral port of Hex's `src/meeting/query.rs` (MIT,
// reference only): implemented independently, no code copied.
//
// Pure value type: build it from a snapshot of the corpus and query it as often as needed.
// Never logs; never touches the network.

// MARK: - Corpus records

/// A meeting flattened for search and read-only export: resolved speaker labels and edited text.
/// Notes and chapters are the canonical `LVCore.MeetingNotes` / `LVCore.MeetingChapter` stored on
/// `MeetingHeader`, so the app UI, BM25 search and MCP all read the same source of truth.
public struct MeetingRecord: Sendable, Equatable {
    public struct Segment: Sendable, Equatable {
        public let id: String
        public let start: Double
        public let end: Double
        /// Display label after renames, merges and reassignment (e.g. "Speaker 2", "Ana").
        public let speaker: String
        /// Capture source raw value (`microphone` / `systemAudio`).
        public let source: String
        public let text: String
        public let speakerKey: SpeakerKey?
        public let segmentIDs: [String]
        public init(id: String, start: Double, end: Double, speaker: String, source: String, text: String, speakerKey: SpeakerKey? = nil) {
            self.init(id: id, start: start, end: end, speaker: speaker, source: source, text: text, speakerKey: speakerKey, segmentIDs: [id])
        }

        private init(id: String, start: Double, end: Double, speaker: String, source: String, text: String,
                     speakerKey: SpeakerKey?, segmentIDs: [String]) {
            self.id = id
            self.start = start
            self.end = end
            self.speaker = speaker
            self.source = source
            self.text = text
            self.speakerKey = speakerKey
            self.segmentIDs = segmentIDs
        }

        static func turns(_ segments: [Self], maxWords: Int? = nil) -> [Self] {
            let entries = segments.map {
                TranscriptTurn(id: $0.id, source: $0.source, speaker: $0.speakerKey, speakerLabel: $0.speaker,
                               start: $0.start, end: $0.end, text: $0.text)
            }
            return TranscriptTurnBuilder.build(entries, maxWords: maxWords).map {
                Self(id: $0.id, start: $0.start, end: $0.end, speaker: $0.speakerLabel, source: $0.source,
                     text: $0.text, speakerKey: $0.speaker, segmentIDs: $0.segmentIDs)
            }
        }
    }

    public let id: MeetingID
    public let title: String
    public let createdAt: Date
    public let endedAt: Date?
    public let tags: [String]
    public let notes: MeetingNotes?
    /// Ordered by start time.
    public let chapters: [MeetingChapter]
    public let segments: [Segment]

    // Live / final transcript metadata (see `docs/meetings-parity-plan.md` §3.3).
    /// Which transcript `segments` come from and how settled it is.
    public let transcriptState: MeetingTranscriptState
    /// True iff the meeting's `active.lock` is held (recording right now).
    public let inProgress: Bool
    /// Settled coverage in seconds (rolling coverage while live; last segment end when final).
    public let coveredSeconds: Double?
    /// Opaque identity of the transcript `segments` come from: `rolling-<sessionID>`,
    /// `final-<runID>`, `empty`, or `final` for records built without that detail.
    public let generation: String
    /// Rolling draft revision while live; 0 for an immutable final run.
    public let revision: Int
    /// Rolling revision at which earlier segments were last rewritten (0 = never).
    public let lastRewriteRevision: Int
    /// Earliest time (seconds) affected by that rewrite.
    public let lastRewriteFromSeconds: Double?
    /// Every rewrite after `rewriteHistoryBaseRevision` (rolling drafts that record it); nil for
    /// older drafts, whose readers are reset conservatively.
    public let rewriteHistory: [RollingRewrite]?
    public let rewriteHistoryBaseRevision: Int?
    /// Non-fatal, content-free rolling transcription status, when any.
    public let rollingError: String?

    /// True while `segments` are a live or interrupted draft rather than a finalized run.
    public var isProvisional: Bool { transcriptState == .inProgress || transcriptState == .interrupted }

    public static let emptyGeneration = "empty"
    public static let defaultFinalGeneration = "final"
    public static func rollingGeneration(_ sessionID: UUID) -> String { "rolling-\(sessionID.uuidString)" }
    public static func finalGeneration(_ runID: UUID) -> String { "final-\(runID.uuidString)" }

    /// `final-<runID>-<fingerprint>`: the fingerprint covers exactly what is served (ids, times,
    /// speaker labels, sources, text after the user's edits), so an edit, delete, restore,
    /// rename, merge or reassignment that changes the output gives a new generation and stale
    /// cursors reset, while an unchanged transcript keeps its generation across reloads.
    public static func finalGeneration(_ runID: UUID, segments: [Segment]) -> String {
        "\(finalGeneration(runID))-\(contentFingerprint(segments))"
    }

    /// The run id part of a `final-*` generation (with or without a content fingerprint).
    static func finalRunPart(_ generation: String) -> Substring? {
        guard generation.hasPrefix("final-") else { return nil }
        return generation.dropFirst("final-".count).prefix(36)
    }

    /// Deterministic 64-bit FNV-1a over the served fields (stable across processes, unlike
    /// `Hasher`). Hex, 16 characters.
    static func contentFingerprint(_ segments: [Segment]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ text: String) {
            for byte in text.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
            hash ^= 0x1f
            hash = hash &* 0x0000_0100_0000_01b3
        }
        for segment in segments {
            mix(segment.id)
            if let speakerKey = segment.speakerKey { mix(speakerKey.description) }
            mix(String(Int64((segment.start * 1000).rounded())))
            mix(String(Int64((segment.end * 1000).rounded())))
            mix(segment.speaker)
            mix(segment.source)
            mix(segment.text)
            hash ^= 0x1e
        }
        return String(format: "%016llx", hash)
    }

    /// When `transcriptState` is nil it is inferred: `.inProgress` if `inProgress`, else `.final`
    /// when there are segments or the meeting ended, else `.none`.
    public init(id: MeetingID, title: String, createdAt: Date, endedAt: Date? = nil, notes: MeetingNotes? = nil, chapters: [MeetingChapter] = [], segments: [Segment] = [],
                transcriptState: MeetingTranscriptState? = nil, inProgress: Bool = false, coveredSeconds: Double? = nil,
                generation: String = MeetingRecord.defaultFinalGeneration, revision: Int = 0, lastRewriteRevision: Int = 0,
                lastRewriteFromSeconds: Double? = nil, rewriteHistory: [RollingRewrite]? = nil,
                rewriteHistoryBaseRevision: Int? = nil, rollingError: String? = nil, tags: [String] = []) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.endedAt = endedAt
        self.tags = MeetingHeader.normalizedTags(tags)
        self.notes = notes
        self.chapters = chapters.sorted { $0.startSeconds < $1.startSeconds }
        self.segments = segments
        if let transcriptState {
            self.transcriptState = transcriptState
        } else if inProgress {
            self.transcriptState = .inProgress
        } else {
            self.transcriptState = (!segments.isEmpty || endedAt != nil) ? .final : .none
        }
        self.inProgress = inProgress
        self.coveredSeconds = coveredSeconds
        self.generation = generation
        self.revision = revision
        self.lastRewriteRevision = lastRewriteRevision
        self.lastRewriteFromSeconds = lastRewriteFromSeconds
        self.rewriteHistory = rewriteHistory
        self.rewriteHistoryBaseRevision = rewriteHistoryBaseRevision
        self.rollingError = rollingError
    }

    /// Projects title, dates, notes and chapters straight from the meeting header.
    public init(header: MeetingHeader, segments: [Segment] = [],
                transcriptState: MeetingTranscriptState? = nil, inProgress: Bool = false, coveredSeconds: Double? = nil,
                generation: String = MeetingRecord.defaultFinalGeneration, revision: Int = 0, lastRewriteRevision: Int = 0,
                lastRewriteFromSeconds: Double? = nil, rewriteHistory: [RollingRewrite]? = nil,
                rewriteHistoryBaseRevision: Int? = nil, rollingError: String? = nil) {
        self.init(id: header.id, title: header.title, createdAt: header.createdAt, endedAt: header.endedAt,
                  notes: header.notes, chapters: header.chapters ?? [], segments: segments,
                  transcriptState: transcriptState, inProgress: inProgress, coveredSeconds: coveredSeconds,
                  generation: generation, revision: revision, lastRewriteRevision: lastRewriteRevision,
                  lastRewriteFromSeconds: lastRewriteFromSeconds, rewriteHistory: rewriteHistory,
                  rewriteHistoryBaseRevision: rewriteHistoryBaseRevision, rollingError: rollingError, tags: header.tags ?? [])
    }

    /// Projects a loaded document with full live/final metadata. `segments` must be the
    /// document's display rows: from `derived` when present, else from `rolling`.
    ///
    /// - Finalized (`derived != nil`): `.final`, generation `final-<runID>-<content fingerprint>`
    ///   (changes when the user's edits change the served rows), revision 0, coverage = last
    ///   segment end.
    /// - Rolling draft only: `.inProgress` while the lock is held, else `.interrupted` (stopped or
    ///   crashed before finalize); generation `rolling-<sessionID>` with the draft's revision,
    ///   coverage, rewrite markers and error message.
    /// - Neither: the document's own state (`.inProgress` / `.interrupted` / `.none`), `empty`.
    public init(document: MeetingDocument, segments: [Segment]) {
        let header = document.header
        if let derived = document.derived {
            self.init(header: header, segments: segments, transcriptState: .final, inProgress: document.isRecordingActive,
                      coveredSeconds: segments.map(\.end).max(), generation: Self.finalGeneration(derived.runID, segments: segments))
        } else if let rolling = document.rolling {
            self.init(header: header, segments: segments,
                      transcriptState: document.isRecordingActive ? .inProgress : .interrupted,
                      inProgress: document.isRecordingActive, coveredSeconds: rolling.coveredSeconds,
                      generation: Self.rollingGeneration(rolling.sessionID), revision: rolling.revision,
                      lastRewriteRevision: rolling.lastRewriteRevision, lastRewriteFromSeconds: rolling.lastRewriteFromSeconds,
                      rewriteHistory: rolling.rewriteHistory, rewriteHistoryBaseRevision: rolling.rewriteHistoryBaseRevision,
                      rollingError: rolling.errorMessage)
        } else {
            self.init(header: header, segments: segments, transcriptState: document.transcriptState,
                      inProgress: document.isRecordingActive, generation: Self.emptyGeneration)
        }
    }

    /// The generated summary, trimmed; nil when there is none (e.g. a provisional title-only result).
    public var notesText: String? {
        guard let summary = notes?.summary.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty else { return nil }
        return summary
    }

    /// Wall-clock duration when ended, else the end of the last segment.
    public var durationSeconds: Double? {
        if let endedAt { return max(0, endedAt.timeIntervalSince(createdAt)) }
        return segments.map(\.end).max()
    }

    /// Distinct speaker labels in order of first appearance.
    public var speakers: [String] {
        var seen: Set<String> = []
        var ordered: [String] = []
        for s in segments where seen.insert(s.speaker).inserted { ordered.append(s.speaker) }
        return ordered
    }
}

// MARK: - Documents, queries and hits

public struct SearchDocument: Sendable, Equatable {
    public enum Kind: String, Sendable, Codable, CaseIterable {
        case title, notes, chapter, segment, dictation
    }

    public let kind: Kind
    /// Nil for dictation history entries.
    public let meetingID: MeetingID?
    public let meetingTitle: String?
    /// Dictation entry id (history documents only).
    public let entryID: UUID?
    /// Transcript segment id (segment documents only).
    public let segmentID: String?
    /// Meeting `createdAt` or dictation `createdAt`; used by `since` / `until`.
    public let date: Date
    /// Seconds from the meeting origin (segments and chapters).
    public let start: Double?
    public let end: Double?
    public let speaker: String?
    public let text: String

    public init(kind: Kind, meetingID: MeetingID? = nil, meetingTitle: String? = nil, entryID: UUID? = nil, segmentID: String? = nil, date: Date, start: Double? = nil, end: Double? = nil, speaker: String? = nil, text: String) {
        self.kind = kind
        self.meetingID = meetingID
        self.meetingTitle = meetingTitle
        self.entryID = entryID
        self.segmentID = segmentID
        self.date = date
        self.start = start
        self.end = end
        self.speaker = speaker
        self.text = text
    }
}

public struct SearchQuery: Sendable, Equatable {
    public static let defaultLimit = 20
    public static let maxLimit = 500

    public var text: String
    public var meetingID: MeetingID?
    /// Inclusive bounds on the document date.
    public var since: Date?
    public var until: Date?
    /// Case- and accent-insensitive substring match on the speaker label.
    public var speaker: String?
    public var limit: Int
    /// Restricts results to these document kinds (nil = all).
    public var kinds: Set<SearchDocument.Kind>?
    public var fuzzy = true

    public init(_ text: String, meetingID: MeetingID? = nil, since: Date? = nil, until: Date? = nil, speaker: String? = nil, limit: Int = SearchQuery.defaultLimit, kinds: Set<SearchDocument.Kind>? = nil) {
        self.text = text
        self.meetingID = meetingID
        self.since = since
        self.until = until
        self.speaker = speaker
        self.limit = limit
        self.kinds = kinds
    }
}

public struct SearchHit: Sendable, Equatable {
    public let document: SearchDocument
    public let snippet: String
    public let score: Double

    public var kind: SearchDocument.Kind { document.kind }
    public var meetingID: MeetingID? { document.meetingID }
    public var start: Double? { document.start }
    public var speaker: String? { document.speaker }
}

// MARK: - Index

public struct TranscriptSearchIndex: Sendable {
    public static let k1 = 1.2
    public static let b = 0.75
    /// Score multiplier for a fuzzy (edit-distance) match relative to an exact stem match.
    static let fuzzyWeight: [Int: Double] = [0: 1.0, 1: 0.6, 2: 0.35]
    static let snippetLength = 160

    public let documents: [SearchDocument]
    /// stem -> (document index -> term frequency)
    let postings: [String: [Int: Int]]
    let lengths: [Int]
    let averageLength: Double
    /// Vocabulary bucketed by length for bounded fuzzy scans.
    let vocabularyByLength: [Int: [[Unicode.Scalar]]]

    public init(documents: [SearchDocument]) {
        self.documents = documents
        var postings: [String: [Int: Int]] = [:]
        var lengths: [Int] = []
        lengths.reserveCapacity(documents.count)
        for (index, doc) in documents.enumerated() {
            let terms = TextNormalizer.terms(doc.text)
            lengths.append(terms.count)
            for term in terms { postings[term, default: [:]][index, default: 0] += 1 }
        }
        self.postings = postings
        self.lengths = lengths
        let total = lengths.reduce(0, +)
        self.averageLength = documents.isEmpty ? 0 : Double(total) / Double(documents.count)
        var buckets: [Int: [[Unicode.Scalar]]] = [:]
        for term in postings.keys {
            let scalars = Array(term.unicodeScalars)
            buckets[scalars.count, default: []].append(scalars)
        }
        self.vocabularyByLength = buckets
    }

    /// Indexes meeting titles, notes, chapters and segments, plus dictation history.
    public init(meetings: [MeetingRecord], history: [DictationEntry] = []) {
        var docs: [SearchDocument] = []
        for m in meetings {
            docs.append(SearchDocument(kind: .title, meetingID: m.id, meetingTitle: m.title, date: m.createdAt, text: m.title))
            if let notes = m.notesText {
                docs.append(SearchDocument(kind: .notes, meetingID: m.id, meetingTitle: m.title, date: m.createdAt, text: notes))
            }
            for c in m.chapters {
                let text = [c.title, c.summary].compactMap { $0 }.joined(separator: "\n")
                docs.append(SearchDocument(kind: .chapter, meetingID: m.id, meetingTitle: m.title, date: m.createdAt, start: c.startSeconds, end: c.endSeconds, text: text))
            }
            // Hex src/meeting/query.rs uses up to 60 words from adjacent sentences per search passage.
            let sorted = m.segments.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map(\.element)
            for s in MeetingRecord.Segment.turns(sorted, maxWords: 60) {
                docs.append(SearchDocument(kind: .segment, meetingID: m.id, meetingTitle: m.title, segmentID: s.id, date: m.createdAt,
                                           start: s.start, end: s.end, speaker: s.speaker, text: s.text))
            }
        }
        for e in history {
            docs.append(SearchDocument(kind: .dictation, entryID: e.id, date: e.createdAt, text: e.finalText))
        }
        self.init(documents: docs)
    }

    /// Ranked hits, best first (ties: newer document first, then corpus order).
    public func search(_ query: SearchQuery) -> [SearchHit] {
        let limit = min(max(query.limit, 0), SearchQuery.maxLimit)
        guard limit > 0, !documents.isEmpty else { return [] }
        var terms: [String] = []
        var required: [[String]] = []
        for (index, part) in query.text.components(separatedBy: "\"").enumerated() {
            if index.isMultiple(of: 2) {
                terms.append(part)
            } else {
                let phrase = TextNormalizer.tokens(part).map { TextNormalizer.stem($0.normalized) }
                if !phrase.isEmpty { required.append(phrase) }
            }
        }
        let queryTerms = TextNormalizer.queryTerms(terms.joined(separator: " "))
        guard !queryTerms.isEmpty || !required.isEmpty else { return [] }
        let speakerNeedle = query.speaker.map(TextNormalizer.fold).flatMap { $0.isEmpty ? nil : $0 }

        func passes(_ index: Int) -> Bool {
            let doc = documents[index]
            if let kinds = query.kinds, !kinds.contains(doc.kind) { return false }
            if let id = query.meetingID, doc.meetingID != id { return false }
            if let since = query.since, doc.date < since { return false }
            if let until = query.until, doc.date > until { return false }
            if let speakerNeedle {
                guard let speaker = doc.speaker, TextNormalizer.fold(speaker).contains(speakerNeedle) else { return false }
            }
            return true
        }

        let n = Double(documents.count)
        var scores: [Int: Double] = [:]
        var matchedStems: [Int: Set<String>] = [:]
        // A phrase is a hard constraint, including stopwords. Unquoted terms only rank
        // the matching passages. Tokenize once per candidate document, even for multiple phrases.
        if !required.isEmpty {
            for index in documents.indices where passes(index) {
                let stems = TextNormalizer.tokens(documents[index].text).map { TextNormalizer.stem($0.normalized) }
                guard required.allSatisfy({ stems.contains($0) }) else { continue }
                scores[index] = Double(required.count)
                matchedStems[index] = Set(required.joined())
            }
            guard !scores.isEmpty else { return [] }
        }
        // A repeated query term counts once.
        var seenQueryStems: Set<String> = []
        for q in queryTerms where seenQueryStems.insert(q.stem).inserted {
            // Best contribution per document for this query term (exact beats fuzzy; no double count).
            var best: [Int: (score: Double, stem: String)] = [:]
            for (stem, distance) in candidateStems(for: q, fuzzy: query.fuzzy) {
                guard let posting = postings[stem], let weight = Self.fuzzyWeight[distance] else { continue }
                let df = Double(posting.count)
                let idf = log(1 + (n - df + 0.5) / (df + 0.5))
                for (doc, tf) in posting where required.isEmpty ? passes(doc) : scores[doc] != nil {
                    let tfd = Double(tf)
                    let norm = Self.k1 * (1 - Self.b + Self.b * Double(lengths[doc]) / max(averageLength, 1e-9))
                    let s = weight * idf * (tfd * (Self.k1 + 1)) / (tfd + norm)
                    if s > (best[doc]?.score ?? 0) { best[doc] = (s, stem) }
                }
            }
            for (doc, value) in best {
                scores[doc, default: 0] += value.score
                matchedStems[doc, default: []].insert(value.stem)
            }
        }

        let ranked = scores.filter { $0.value > 0 }.sorted { a, b in
            if a.value != b.value { return a.value > b.value }
            let da = documents[a.key].date, db = documents[b.key].date
            if da != db { return da > db }
            return a.key < b.key
        }
        return ranked.prefix(limit).map { index, score in
            let doc = documents[index]
            return SearchHit(document: doc, snippet: Self.snippet(doc.text, matching: matchedStems[index] ?? []), score: score)
        }
    }

    /// Stems in the vocabulary that match `q`: the exact stem (distance 0) and, for long enough
    /// words, stems within the bounded Levenshtein distance.
    func candidateStems(for q: TextNormalizer.QueryTerm, fuzzy: Bool = true) -> [(String, Int)] {
        var result: [(String, Int)] = []
        if postings[q.stem] != nil { result.append((q.stem, 0)) }
        // Bound by the shorter of word and stem so short stems ("mak") never fuzz into noise.
        let maxDistance = TextNormalizer.maxEditDistance(forWordLength: min(q.wordLength, q.stem.unicodeScalars.count))
        guard fuzzy, maxDistance > 0 else { return result }
        let target = Array(q.stem.unicodeScalars)
        for length in max(1, target.count - maxDistance)...(target.count + maxDistance) {
            for candidate in vocabularyByLength[length] ?? [] {
                guard let d = TextNormalizer.boundedLevenshtein(target, candidate, max: maxDistance), d > 0 else { continue }
                var s = String.UnicodeScalarView()
                s.append(contentsOf: candidate)
                result.append((String(s), d))
            }
        }
        return result
    }

    /// Up to `snippetLength` characters around the first matching word, single-line, with
    /// ellipses where text was cut.
    static func snippet(_ text: String, matching stems: Set<String>) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard flat.count > snippetLength else { return flat }
        var anchor = flat.startIndex
        for token in TextNormalizer.tokens(flat) where stems.contains(TextNormalizer.stem(token.normalized)) {
            anchor = token.range.lowerBound
            break
        }
        let lead = snippetLength / 4
        var start = flat.index(anchor, offsetBy: -lead, limitedBy: flat.startIndex) ?? flat.startIndex
        let end = flat.index(start, offsetBy: snippetLength, limitedBy: flat.endIndex) ?? flat.endIndex
        if end == flat.endIndex {
            start = flat.index(flat.endIndex, offsetBy: -snippetLength, limitedBy: flat.startIndex) ?? flat.startIndex
        }
        // Avoid cutting words at the edges.
        if start != flat.startIndex, let space = flat[start..<anchor].firstIndex(of: " ") {
            start = flat.index(after: space)
        }
        var cutEnd = end
        if end != flat.endIndex, let space = flat[anchor..<end].lastIndex(of: " ") { cutEnd = space }
        var out = String(flat[start..<cutEnd]).trimmingCharacters(in: .whitespaces)
        if start != flat.startIndex { out = "…" + out }
        if cutEnd != flat.endIndex { out += "…" }
        return out
    }
}

// MARK: - Normalization, stemming, fuzzy matching

public enum TextNormalizer {
    public struct Token: Sendable, Equatable {
        public let normalized: String
        public let range: Range<String.Index>
    }

    struct QueryTerm: Sendable, Equatable {
        let stem: String
        /// Length of the normalized (unstemmed) word; drives the fuzzy distance bound.
        let wordLength: Int
    }

    static let stopwords: Set<String> = [
        "a", "an", "and", "are", "as", "at", "be", "but", "by", "for", "if", "in", "into", "is", "it",
        "its", "no", "not", "of", "on", "or", "so", "such", "that", "the", "their", "then", "there",
        "these", "they", "this", "to", "was", "were", "will", "with", "um", "uh",
    ]

    /// Case- and diacritic-insensitive folding ("Café" -> "cafe").
    public static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current).lowercased()
    }

    /// Word tokens (letters and digits; inner apostrophes dropped) with their source ranges.
    public static func tokens(_ text: String) -> [Token] {
        var result: [Token] = []
        var start: String.Index?
        var current = ""
        func flush(_ end: String.Index) {
            if let s = start, !current.isEmpty {
                result.append(Token(normalized: fold(current), range: s..<end))
            }
            start = nil
            current = ""
        }
        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            if c.isLetter || c.isNumber {
                if start == nil { start = i }
                current.append(c)
            } else if (c == "'" || c == "\u{2019}"), start != nil {
                // "don't" -> "dont": skip the apostrophe, keep the word going.
            } else {
                flush(i)
            }
            i = text.index(after: i)
        }
        flush(text.endIndex)
        return result
    }

    /// Indexed terms: normalized, stopwords removed, stemmed.
    public static func terms(_ text: String) -> [String] {
        tokens(text).compactMap { stopwords.contains($0.normalized) ? nil : stem($0.normalized) }
    }

    static func queryTerms(_ text: String) -> [QueryTerm] {
        tokens(text).compactMap { token in
            stopwords.contains(token.normalized) ? nil : QueryTerm(stem: stem(token.normalized), wordLength: token.normalized.count)
        }
    }

    /// Fuzzy tolerance for ASR mishearings: ≤ 1 edit for words of ≥ 4 characters, ≤ 2 for ≥ 7.
    public static func maxEditDistance(forWordLength length: Int) -> Int {
        if length >= 7 { return 2 }
        if length >= 4 { return 1 }
        return 0
    }

    /// Levenshtein distance, or nil once it is certain to exceed `max` (banded early exit).
    public static func boundedLevenshtein(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar], max limit: Int) -> Int? {
        if abs(a.count - b.count) > limit { return nil }
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            var rowMin = current[0]
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = Swift.min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
                rowMin = Swift.min(rowMin, current[j])
            }
            if rowMin > limit { return nil }
            swap(&previous, &current)
        }
        return previous[b.count] <= limit ? previous[b.count] : nil
    }

    public static func boundedLevenshtein(_ a: String, _ b: String, max limit: Int) -> Int? {
        boundedLevenshtein(Array(a.unicodeScalars), Array(b.unicodeScalars), max: limit)
    }

    /// Lightweight English suffix stemmer for already-folded words. Not Porter: a small,
    /// predictable rule set that maps common inflections to a shared stem
    /// ("meetings"/"meeting"/"meet" -> "meet", "making"/"make" -> "mak", "studies"/"study" -> "studi").
    public static func stem(_ word: String) -> String {
        var w = Array(word.unicodeScalars)
        guard w.count > 3, w.allSatisfy({ $0.properties.isAlphabetic }) else { return word }

        func ends(_ suffix: String) -> Bool {
            let s = Array(suffix.unicodeScalars)
            return w.count >= s.count && Array(w.suffix(s.count)) == s
        }
        func replace(_ suffix: String, with replacement: String, minStem: Int) -> Bool {
            let n = suffix.unicodeScalars.count
            guard ends(suffix), w.count - n >= minStem else { return false }
            w.removeLast(n)
            w.append(contentsOf: replacement.unicodeScalars)
            return true
        }
        func isVowel(_ c: Unicode.Scalar) -> Bool { "aeiou".unicodeScalars.contains(c) }

        // 1. Plurals.
        if ends("sses") {
            w.removeLast(2)
        } else if ends("ies") {
            _ = replace("ies", with: "y", minStem: 2)
        } else if ends("s"), !ends("ss"), !ends("us"), !ends("is"), w.count >= 4 {
            w.removeLast()
        }

        // 2. One derivational / inflectional suffix, longest first.
        let rules: [(String, String, Int)] = [
            ("ational", "ate", 2), ("ization", "ize", 2), ("fulness", "ful", 2), ("ousness", "ous", 2),
            ("iveness", "ive", 2), ("tional", "tion", 2), ("ation", "ate", 2), ("ingly", "", 3),
            ("ness", "", 3), ("ment", "", 4), ("edly", "", 3), ("ied", "y", 2), ("ing", "", 3), ("ed", "", 3), ("ly", "", 3),
        ]
        for (suffix, replacement, minStem) in rules where ends(suffix) {
            if replace(suffix, with: replacement, minStem: minStem) {
                // "running" -> "run", but keep "call", "miss", "buzz".
                if (suffix == "ing" || suffix == "ed" || suffix == "ingly" || suffix == "edly"), w.count >= 2,
                   w[w.count - 1] == w[w.count - 2], !isVowel(w[w.count - 1]), !"lsz".unicodeScalars.contains(w[w.count - 1]) {
                    w.removeLast()
                }
            }
            break
        }

        // 3. Terminal y after a consonant -> i ("happy"/"happiness", "study"/"studies").
        if w.count > 3, w.last == "y", !isVowel(w[w.count - 2]) {
            w[w.count - 1] = "i"
        }
        // 4. Terminal e ("make"/"making", "create"/"created").
        if w.count >= 4, w.last == "e" {
            w.removeLast()
        }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: w)
        return String(out)
    }
}

// MARK: - Date filters

public enum SearchDateParser {
    public enum Bound: Sendable { case lower, upper }

    /// Parses a `since` / `until` value:
    /// - `today`, `yesterday` (start of day for a lower bound, end of day for an upper bound),
    /// - relative `30m`, `36h`, `7d`, `2w` (that long before `now`),
    /// - `YYYY-MM-DD` (local day; start or end by bound),
    /// - ISO-8601 date-time (`2026-11-30T09:00:00Z`, fractional seconds and offsets allowed).
    /// Returns nil for anything else.
    public static func parse(_ raw: String, bound: Bound, now: Date = Date(), calendar: Calendar = .current) -> Date? {
        let value = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard !value.isEmpty else { return nil }

        func dayBound(_ day: Date) -> Date? {
            let start = calendar.startOfDay(for: day)
            switch bound {
            case .lower: return start
            case .upper:
                guard let next = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
                return next.addingTimeInterval(-0.001)
            }
        }

        switch value {
        case "today":
            return dayBound(now)
        case "now":
            return now
        case "yesterday":
            return calendar.date(byAdding: .day, value: -1, to: now).flatMap(dayBound)
        default:
            break
        }

        if let unit = value.last, "mhdw".contains(unit), let amount = Double(value.dropLast()), amount >= 0, amount.isFinite {
            let seconds: Double
            switch unit {
            case "m": seconds = amount * 60
            case "h": seconds = amount * 3600
            case "d": seconds = amount * 86_400
            default: seconds = amount * 7 * 86_400
            }
            return now.addingTimeInterval(-seconds)
        }

        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
           let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) {
            var components = DateComponents()
            components.year = y
            components.month = m
            components.day = d
            guard let date = calendar.date(from: components),
                  calendar.component(.month, from: date) == m, calendar.component(.day, from: date) == d else { return nil }
            return dayBound(date)
        }

        let original = raw.trimmingCharacters(in: .whitespaces)
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: original) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: original) { return date }
        // Date-time without an offset: interpret in the calendar's time zone.
        let local = ISO8601DateFormatter()
        local.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate]
        local.timeZone = calendar.timeZone
        return local.date(from: original)
    }
}
