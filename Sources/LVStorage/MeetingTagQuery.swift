import LVCore

/// Tag queries over the same meeting snapshot used for listing and transcript search.
public enum MeetingTagQuery {
    private static func key(_ label: String) -> String {
        MeetingHeader.tagKey(label.split(whereSeparator: \.isWhitespace).joined(separator: " "))
    }

    public static func matches(_ meeting: MeetingRecord, tag: String?) -> Bool {
        guard let tag else { return true }
        let needle = key(tag)
        return meeting.tags.contains { MeetingHeader.tagKey($0) == needle }
    }

    /// One entry per case-insensitive label, using the newest meeting's spelling.
    public static func catalog(_ meetings: [MeetingRecord], prefix: String? = nil) -> MCPValue {
        let prefix = key(prefix ?? "")
        var tags: [String: (name: String, count: Int)] = [:]
        let newestFirst = meetings.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.id.description < $1.id.description
        }
        for meeting in newestFirst {
            for label in meeting.tags {
                let key = MeetingHeader.tagKey(label)
                guard prefix.isEmpty || key.hasPrefix(prefix) else { continue }
                tags[key, default: (label, 0)].count += 1
            }
        }
        let rows: [MCPValue] = tags.sorted { $0.key < $1.key }.map { _, tag in
            ["name": .string(tag.name), "meetings": .int(tag.count)]
        }
        return ["tags": .array(rows)]
    }
}
