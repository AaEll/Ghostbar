import Foundation

// Decides when the other side has asked something worth answering.
// - While they speak, a question cue in the live text emits `.cue` (shown as "question detected").
// - After they pause, it waits for the transcript to catch up (or `endpointWait`), then emits `.ask`.
// - If the corrected final text differs from what was sent, it emits a revised `.ask`.
// All methods must be called on the main thread.
final class QuestionDetector {
    struct Ask { let question: String; let context: String; let isRevision: Bool }
    enum Event { case cue(String), cleared, ask(Ask) }

    var onEvent: ((Event) -> Void)?
    var endpointWait = 1.2      // max seconds to wait for text after a pause
    var revisionWindow = 5.0    // seconds after an ask in which a corrected final may resend it
    var dedupWindow = 30.0      // don't resend the same question within this many seconds
    var contextWindow = 120.0   // seconds of earlier transcript sent as context

    private var finals: [TranscriptUpdate] = []
    private var volatile: TranscriptUpdate?
    private var latestEnd = 0.0
    private var turnStart = 0.0
    private var awaitingTurn = true
    private var pendingEnd: Double?
    private var pendingToken = 0
    private var cueShown = false
    private var lastAsk: (words: [String], start: Double, end: Double, at: Date)?

    func transcript(_ u: TranscriptUpdate) {
        latestEnd = max(latestEnd, u.end)
        if u.isFinal {
            finals.append(u)
            volatile = nil
            finals.removeAll { $0.end < latestEnd - contextWindow * 1.5 }
        } else {
            volatile = u
        }

        if pendingEnd == nil && !awaitingTurn {
            let live = text(from: turnStart, through: .infinity)
            if cueShown || Self.hasCue(live) {
                cueShown = true
                onEvent?(.cue(live))
            }
        }
        if let e = pendingEnd, latestEnd >= e { fire() }
        if u.isFinal { checkRevision() }
    }

    func speechStarted(at t: Double) {
        if pendingEnd != nil {
            // They kept talking after a short pause: same turn continues.
            pendingEnd = nil
            pendingToken += 1
        } else if awaitingTurn {
            awaitingTurn = false
            turnStart = t
            cueShown = false
        }
        Log.listen.notice("speech started at \(t, format: .fixed(precision: 2))")
    }

    func speechEnded(at e: Double) {
        guard !awaitingTurn else { return }
        Log.listen.notice("speech ended at \(e, format: .fixed(precision: 2))")
        pendingEnd = e
        pendingToken += 1
        let token = pendingToken
        DispatchQueue.main.asyncAfter(deadline: .now() + endpointWait) { [weak self] in
            guard let self, self.pendingToken == token, self.pendingEnd != nil else { return }
            Log.listen.notice("transcript did not catch up; firing on timeout")
            self.fire()
        }
        if latestEnd >= e { fire() }
    }

    private func fire() {
        guard let e = pendingEnd else { return }
        pendingEnd = nil
        pendingToken += 1
        awaitingTurn = true
        let wasCue = cueShown
        cueShown = false

        let q = text(from: turnStart, through: e)
        guard Self.shouldAsk(q) else {
            Log.listen.notice("turn ignored (\(Self.words(q).count) words, cue=\(Self.hasCue(q)))")
            if wasCue { onEvent?(.cleared) }
            return
        }
        let w = Self.words(q)
        if let l = lastAsk, l.words.joined() == w.joined(), Date().timeIntervalSince(l.at) < dedupWindow {
            Log.listen.notice("duplicate question suppressed")
            return
        }
        lastAsk = (w, turnStart, e, Date())
        Log.listen.notice("ask: \(Self.words(q).count) words")
        onEvent?(.ask(Ask(question: q, context: context(before: turnStart), isRevision: false)))
    }

    private func checkRevision() {
        guard let l = lastAsk, Date().timeIntervalSince(l.at) < revisionWindow else { return }
        let q = text(from: l.start, through: l.end)
        let w = Self.words(q)
        guard Self.shouldAsk(q), Self.isMeaningfulRevision(of: l.words, to: w) else { return }
        lastAsk = (w, l.start, l.end, l.at)
        Log.listen.notice("final text changed; resending")
        onEvent?(.ask(Ask(question: q, context: context(before: l.start), isRevision: true)))
    }

    // Text of segments that end after `start` and begin before speech ended at `end`.
    private func text(from start: Double, through end: Double) -> String {
        var segs = finals.filter { $0.end > start + 0.1 && $0.start < end - 0.05 }
        if let v = volatile, v.end > start + 0.1, v.start < end - 0.05 { segs.append(v) }
        return segs.map(\.text).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func context(before start: Double) -> String {
        finals.filter { $0.end <= start + 0.1 && $0.end >= start - contextWindow }
            .map(\.text).joined(separator: " ")
    }

    // MARK: - Text heuristics

    private static let cue = try! NSRegularExpression(
        pattern: #"(^|[.?!,]\s*)(so,?\s+|and\s+|but\s+)?(what|how|why|when|where|who|which|can|could|would|will|do|does|did|is|are|have|has|should)\b|walk (me|us) through|tell (me|us) about|your (take|thoughts|view|opinion)|thoughts on|\?"#,
        options: [.caseInsensitive])

    static func hasCue(_ s: String) -> Bool {
        cue.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    static func words(_ s: String) -> [String] {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    // A corrected final is worth resending unless it only adds a word or two at the end
    // (e.g. "…the launch" → "…the launch date"). Joining words ignores "on to" vs "onto".
    static func isMeaningfulRevision(of old: [String], to new: [String]) -> Bool {
        let o = old.joined(), n = new.joined()
        if o == n { return false }
        if n.hasPrefix(o) && new.count - old.count <= 2 { return false }
        return true
    }

    // Cued turns of 3+ words, anything ending in "?", or longer turns (the model decides those).
    static func shouldAsk(_ q: String) -> Bool {
        let n = words(q).count
        return (hasCue(q) && n >= 3) || q.trimmingCharacters(in: .whitespaces).hasSuffix("?") || n >= 8
    }
}
