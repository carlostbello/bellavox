import Foundation
import LVCore

/// Recognises conferencing links: browser tab URLs (call auto-detection) and join links in a
/// calendar event's URL, location or notes. Pure string work: nothing is opened or resolved.
public enum CallLinkParser {
    /// Provider for a URL, or nil when it is not a recognised call page.
    ///
    /// Google Meet requires a meeting code path (`/abc-defg-hij`), so the Meet landing page with
    /// the mic test does not count as a call. Other providers are matched on host plus, where the
    /// host also serves non-call pages, a call path prefix.
    public static func provider(for url: URL) -> CallProvider? {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            if url.scheme?.lowercased() == "facetime" { return .faceTime }
            if ["zoommtg", "zoomus"].contains(url.scheme?.lowercased() ?? "") { return .zoom }
            if url.scheme?.lowercased() == "msteams" { return .microsoftTeams }
            return nil
        }
        guard let rawHost = url.host?.lowercased(), !rawHost.isEmpty else { return nil }
        let host = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        let path = url.path.lowercased()

        func on(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }

        if host == "meet.google.com" {
            return isMeetCode(path) ? .googleMeet : nil
        }
        if on("zoom.us") || on("zoomgov.com") {
            // Join links (/j/, /my/, /s/, /w/) and the web client (/wc/).
            let prefixes = ["/j/", "/my/", "/s/", "/w/", "/wc/"]
            return prefixes.contains(where: path.hasPrefix) ? .zoom : nil
        }
        if host == "teams.microsoft.com" || host == "teams.live.com" || host == "teams.cloud.microsoft" {
            return .microsoftTeams
        }
        if on("webex.com") { return .webex }
        if host == "app.slack.com" {
            return path.hasPrefix("/huddle") || path.hasPrefix("/client") ? .slack : nil
        }
        if host == "facetime.apple.com" { return .faceTime }
        if host == "discord.com" || host == "discordapp.com" || host == "ptb.discord.com" || host == "canary.discord.com" {
            return path.hasPrefix("/channels") || path.hasPrefix("/app") ? .discord : nil
        }
        if host == "web.whatsapp.com" || host == "call.whatsapp.com" { return .whatsApp }
        if on("tuple.app") { return .tuple }
        if host == "around.co" || on("around.co") { return .around }
        if host == "web.skype.com" || host == "join.skype.com" { return .skype }
        if on("gotomeeting.com") || host == "meet.goto.com" || host == "app.goto.com" { return .goToMeeting }
        if host == "chime.aws" || host == "app.chime.aws" { return .amazonChime }
        if host == "meet.jit.si" { return path.count > 1 ? .jitsi : nil }
        if host == "web.telegram.org" { return .telegram }
        return nil
    }

    /// First recognised call link in free text (calendar URL, location or notes), in order of
    /// appearance. Scans `http(s)://` and app-scheme tokens; never decodes HTML beyond stripping
    /// common delimiters.
    public static func firstCallLink(in text: String) -> (provider: CallProvider, url: URL)? {
        for candidate in linkCandidates(in: text) {
            guard let url = URL(string: candidate), let provider = provider(for: url) else { continue }
            return (provider, url)
        }
        return nil
    }

    /// `/abc-defg-hij` (lowercase letters), optionally followed by a query or trailing slash.
    static func isMeetCode(_ path: String) -> Bool {
        var trimmed = Substring(path)
        if trimmed.hasPrefix("/") { trimmed = trimmed.dropFirst() }
        if trimmed.hasSuffix("/") { trimmed = trimmed.dropLast() }
        let parts = trimmed.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.map(\.count) == [3, 4, 3] else { return false }
        return parts.allSatisfy { $0.allSatisfy { $0.isASCII && $0.isLetter && $0.isLowercase } }
    }

    private static let schemes = ["https://", "http://", "zoommtg://", "zoomus://", "msteams:", "facetime://"]
    private static let terminators: Set<Character> = [" ", "\t", "\n", "\r", "<", ">", "\"", "'", "`", "|", "\\", "^", "{", "}", "[", "]", "(", ")", ","]

    static func linkCandidates(in text: String) -> [String] {
        var results: [String] = []
        var index = text.startIndex
        while index < text.endIndex {
            let rest = text[index...]
            guard let scheme = schemes.first(where: { hasPrefixIgnoringCase(rest, $0) }) else {
                index = text.index(after: index)
                continue
            }
            // A scheme never contains a terminator, so the scan always advances past it.
            var end = index
            while end < text.endIndex, !terminators.contains(text[end]) {
                end = text.index(after: end)
            }
            var token = String(text[index..<end])
            while let last = token.last, ".;:!?".contains(last) { token.removeLast() }
            if token.count > scheme.count { results.append(token) }
            index = end
        }
        return results
    }

    /// ASCII case-insensitive prefix test (`prefix` is lowercase ASCII).
    private static func hasPrefixIgnoringCase(_ text: Substring, _ prefix: String) -> Bool {
        var i = text.startIndex
        for p in prefix {
            guard i < text.endIndex else { return false }
            let c = text[i]
            guard c == p || (c.isASCII && c.lowercased() == String(p)) else { return false }
            i = text.index(after: i)
        }
        return true
    }
}
