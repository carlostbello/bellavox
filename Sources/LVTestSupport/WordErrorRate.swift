/// Word error rate on lowercased, punctuation-stripped words.
public func wordErrorRate(reference: String, hypothesis: String) -> Double {
    func words(_ s: String) -> [String] {
        let kept: [Character] = s.lowercased().map { (c: Character) -> Character in
            (c.isLetter || c.isNumber || c == "'") ? c : " "
        }
        return String(kept).split(separator: " ").map { String($0) }
    }
    let r = words(reference), h = words(hypothesis)
    if r.isEmpty { return h.isEmpty ? 0 : 1 }
    var previous = Array(0...h.count)
    for i in 1...r.count {
        var current = [i] + Array(repeating: 0, count: h.count)
        for j in 1...max(1, h.count) where j <= h.count {
            current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (r[i - 1] == h[j - 1] ? 0 : 1))
        }
        previous = current
    }
    return Double(previous[h.count]) / Double(r.count)
}
