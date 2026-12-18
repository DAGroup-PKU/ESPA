// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import Foundation

/// Topic isolation for the phone's agent turns, after the ESPA server's `topic.mjs`: a message that starts an
/// unrelated request runs without the earlier turns, so an earlier task or search is not carried into it. Follow-ups
/// keep the whole history.
///
/// The rules are the server's (short replies and words that refer back continue). Where the server then asks the
/// local model, the phone compares the two requests' words instead, so no extra generation is spent per turn; when
/// in doubt the turn continues, as the server does when its judge fails.
public enum AgentTopicIsolation {
    static let shortFollowUp = #"^(?:好的?|行|可以|继续|然后呢?|接着|嗯+|对|是的?|不是|不对|确认|允许|总是允许|取消|不要|算了|ok(?:ay)?|yes|no|go on|continue|thanks?|谢谢)[。！!.,，\s]*$"#
    static let refersBack = #"刚才|刚刚|上面|上述|前面|之前|这个|那个|这封|那封|这件|那件|这些|那些|上一[封个条次]|它们?|他们?|她们?|继续|接着|再来|再发|再试|重新|改成|换成|改一下|补充|另外|还有|顺便|同样|一样的?|也(?:给|发|帮|把)|第[一二三四五六七八九十\d]+[条个篇项]|\b(?:it|that|this|them|again|also|instead)\b"#

    /// true: continue, false: new request, nil: the rules cannot tell.
    public static func quickRelation(previous: String, current: String) -> Bool? {
        let text = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return true }
        if text.range(of: shortFollowUp, options: [.regularExpression, .caseInsensitive]) != nil { return true }
        if text.range(of: refersBack, options: [.regularExpression, .caseInsensitive]) != nil { return true }
        return nil
    }

    /// Whether `current` continues `previous`.
    public static func related(previous: String, current: String) -> Bool {
        if let quick = quickRelation(previous: previous, current: current) { return quick }
        let a = terms(previous), b = terms(current)
        // Too little text to compare: keep the context.
        guard a.count >= 2, b.count >= 2 else { return true }
        return !a.isDisjoint(with: b)
    }

    /// The history an agent turn should see: the whole conversation for a follow-up, or only the current turn
    /// (and anything after it) when it starts an unrelated request.
    public static func history(_ messages: [Message], userTurnID: UUID) -> [Message] {
        guard let index = messages.firstIndex(where: { $0.id == userTurnID }),
              let previous = messages[..<index].last(where: { $0.role == .user })
        else { return messages }
        let current = messages[index].answer
        return related(previous: previous.answer, current: current) ? messages : Array(messages[index...])
    }

    /// Words of 2+ letters and every two-character run of Han text, lowercased; common function words dropped.
    static func terms(_ text: String) -> Set<String> {
        let stop: Set<String> = ["the", "and", "for", "what", "how", "is", "are", "you", "me", "my", "please",
                                 "帮我", "一下", "什么", "怎么", "是不是", "可以", "请问", "我们", "你们", "今天", "现在"]
        var out = Set<String>()
        var latin = ""
        var han: [Character] = []
        func flushLatin() { if latin.count >= 2, !stop.contains(latin) { out.insert(latin) }; latin = "" }
        func flushHan() {
            if han.count >= 2 {
                for i in 0..<(han.count - 1) {
                    let pair = String(han[i...(i + 1)])
                    if !stop.contains(pair) { out.insert(pair) }
                }
            }
            han = []
        }
        for ch in text.lowercased() {
            if ch.unicodeScalars.allSatisfy({ (0x4E00...0x9FFF).contains($0.value) }) {
                flushLatin(); han.append(ch)
            } else if ch.isLetter || ch.isNumber {
                flushHan(); latin.append(ch)
            } else {
                flushLatin(); flushHan()
            }
        }
        flushLatin(); flushHan()
        return out
    }
}
