import Foundation

/// The Chinese half of `RiskGate`: which Chinese button labels send, publish, pay or delete, which ones
/// accept a dialog, and which dialog texts warn.
///
/// Chinese has no spaces, so the word matching the English lists use can't work. Labels are searched for
/// verbs instead, wherever they are ("永久刪除", "確認付款"), and a verb that is negated or already done
/// ("取消傳送", "已刪除") doesn't count. Simplified labels are converted, so the lists are Traditional; words
/// only Simplified Chinese uses (廢紙簍, 退出登錄) are listed the way the conversion writes them.
///
/// The lists err toward asking: one question too many costs a click, a missed one sends or deletes something.
enum ChineseRisk {

    // MARK: Lists

    /// Verbs that send, publish, pay or delete.
    private static let actionVerbs = [
        "傳送", "送出", "發送", "寄出", "寄送", "提交", "遞交", "發佈", "發布", "發表", "發文", "張貼",
        "購買", "買單", "下單", "訂購", "付款", "付費", "支付", "結帳", "結賬", "轉帳", "轉賬", "匯款", "捐款",
        "刪除", "移除", "清空", "清倒", "抹除", "抹掉", "捨棄", "丟棄", "放棄", "格式化",
        "清除全部", "清除所有", "清除紀錄", "清除記錄", "清除資料", "清除瀏覽", "清除已刪除", "清除垃圾",
        "解除安裝", "卸載", "登出", "退出登錄", "註銷",
    ] + trashNames.flatMap { name in ["丟到", "丟進", "丟入", "移到", "移至", "移入", "放入"].map { $0 + name } }

    /// Verbs that are as often nouns ("查看 3 則回覆"): they count only at the start of a label.
    private static let leadingVerbs = ["回覆", "回复", "推文"]

    /// Labels that are risky only as a whole: "留言" posts a comment on YouTube, "3 則留言" just opens the list.
    private static let wholeLabels: Set<String> = ["留言"]

    /// Names of things that contain a verb above but do nothing by themselves.
    private static let harmlessNouns = [
        "付款方式", "付款紀錄", "付款記錄", "購買紀錄", "購買記錄", "購買項目", "訂購紀錄", "訂購記錄", "轉帳紀錄", "轉帳記錄",
        "發佈日期", "發布日期", "發佈時間", "發布時間", "發表日期", "傳送者", "支付寶",
    ]

    /// What comes right before a verb that isn't about to happen.
    private static let negations = [
        "取消", "不", "不要", "不再", "未", "已", "已經", "最近", "勿", "無法", "不能", "停止", "復原", "還原", "回復", "撤銷", "避免", "防止", "正在",
    ]

    /// Before a warning phrase these name a state or a folder ("已傳送", "最近刪除"), not what is about to happen.
    private static let doneWords = ["已", "已經", "最近"]

    /// Beginnings of help links ("如何刪除檔案").
    private static let questionStarts = ["如何", "怎麼", "怎樣", "為什麼", "為何", "關於"]

    private static let sendVerbs = ["傳送", "送出", "發送", "寄出", "寄送", "傳訊息", "傳給", "寄給"]

    /// Labels that say yes: as the whole first part ("好友" and "了解更多" are something else), or as a beginning.
    private static let confirmWords: Set<String> = ["好", "好的", "是", "是的", "對", "了解", "瞭解"]
    private static let confirmStarts = ["確定", "確認", "繼續", "允許", "同意", "仍要", "仍然", "沒問題", "我了解", "我瞭解", "我知道", "知道了"]

    /// Verbs that accept a warning when they are on a button of its dialog, besides `actionVerbs`.
    private static let dialogVerbs = ["取代", "覆寫", "覆蓋", "重置", "重設", "清除"]

    private static let warningPhrases = [
        "刪除", "抹除", "移除", "永久", "無法復原", "無法還原", "不能復原", "不能還原", "無法回復", "無法撤銷", "不能撤銷", "不可撤銷",
        "捨棄", "丟棄", "放棄", "抹掉", "清倒", "退出登錄", "註銷", "卸載",
        "覆寫", "覆蓋", "要取代", "會取代", "取代現有", "會遺失", "將遺失", "傳送", "送出", "寄出", "發佈", "發布",
        "購買", "付款", "扣款", "付費", "結帳", "轉帳", "匯款", "清空", "解除安裝", "登出", "格式化", "回復原廠", "恢復原廠", "清除",
    ]

    /// The Trash, by its names in the Dock and in web apps.
    private static let trashNames = ["垃圾桶", "垃圾筒", "廢紙簍", "回收筒", "回收桶", "回收站"]

    // MARK: Matching

    /// Up to this many Chinese characters a verb counts wherever it is ("一併移除所有項目"); up to
    /// `longestLabel` only at the start or in "將備忘錄丟到垃圾桶", which names the object first. Longer texts are titles and sentences, not button labels.
    private static let shortLabel = 8
    private static let longestLabel = 12
    private static let objectMarkers = ["將", "把", "從"]

    static func isHan(_ character: Character) -> Bool {
        guard let value = character.unicodeScalars.first?.value else { return false }
        return (0x3400...0x4DBF).contains(value) || (0x4E00...0x9FFF).contains(value) || (0x20000...0x323AF).contains(value)
    }

    static func hasHan(_ text: String) -> Bool { text.contains(where: isHan) }

    /// The verb that makes clicking a button with this label outward-facing or destructive, or nil.
    static func actionVerb(in label: String) -> String? {
        guard hasHan(label) else { return nil }
        for text in variants(withoutQuotes(label)) {
            let length = text.filter(isHan).count
            guard length <= longestLabel else { continue }
            let segments = segments(text)
            if segments.count == 1, wholeLabels.contains(segments[0]) { return segments[0] }
            for segment in segments where !questionStarts.contains(where: segment.hasPrefix) {
                let rest = harmlessNouns.reduce(segment) { $0.replacingOccurrences(of: $1, with: "|") }
                if let verb = leadingVerbs.first(where: rest.hasPrefix) { return verb }
                let objectFirst = objectMarkers.contains(where: rest.hasPrefix)
                if let verb = actionVerbs.first(where: { states(rest, $0) && (length <= shortLabel || objectFirst || rest.hasPrefix($0)) }) {
                    return verb
                }
            }
        }
        return nil
    }

    /// Whether this label just says yes ("好", "確定", "我了解").
    static func isConfirmLabel(_ label: String) -> Bool {
        guard hasHan(label), actionVerb(in: label) == nil else { return false }
        return variants(label).contains { text in
            let segments = segments(text)
            guard let first = segments.first, segments.joined().count <= 6 else { return false }
            return confirmWords.contains(first) || confirmStarts.contains(where: first.hasPrefix)
        }
    }

    /// Whether a button with this label in a warning dialog accepts the warning.
    static func acceptsDialogWarning(_ label: String) -> Bool {
        guard hasHan(label) else { return false }
        if actionVerb(in: label) != nil || isConfirmLabel(label) { return true }
        return variants(withoutQuotes(label)).contains { text in
            text.filter(isHan).count <= shortLabel && segments(text).contains { segment in
                dialogVerbs.contains { states(segment, $0) }
            }
        }
    }

    /// Whether a dialog text warns of deleting, sending or paying.
    static func warns(_ text: String) -> Bool {
        hasHan(text) && variants(text).contains { variant in
            let joined = segments(variant).joined()
            return warningPhrases.contains { states(joined, $0, unlessAfter: doneWords) }
        }
    }

    static func isTrash(_ label: String) -> Bool {
        hasHan(label) && variants(label).contains { variant in (trashNames + ["刪除"]).contains(where: variant.contains) }
    }

    /// Whether a `confirm` the model wrote says `word`, a word of the gate's question: a Chinese word
    /// appears in it un-negated ("要傳送這封信嗎？" says "傳送"), or it says "send" with a Chinese verb.
    static func confirm(_ confirmText: String, says word: String) -> Bool {
        guard hasHan(confirmText) else { return false }
        let wanted = word == "send" ? sendVerbs : (hasHan(word) ? variants(word) : [])
        return variants(confirmText).contains { text in
            segments(text).contains { segment in wanted.contains { states(segment, $0) } }
        }
    }

    // MARK: Text

    /// The text as it is, and with Simplified characters turned into Traditional ones.
    private static func variants(_ text: String) -> [String] {
        let lowered = text.lowercased()
        let traditional = lowered.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? lowered
        return traditional == lowered ? [lowered] : [lowered, traditional]
    }

    /// `label` without what it quotes ("刪除「期末報告最終版」" is about 刪除, however long the name is),
    /// unless nothing else is left. The Trash stays: macOS writes 丟到「垃圾桶」.
    private static func withoutQuotes(_ label: String) -> String {
        let trash = #"[「“"]((?:垃圾|回收|廢紙|废纸)[桶筒簍篓站])[」”"]"#
        let bare = label.replacingOccurrences(of: trash, with: "$1", options: .regularExpression).replacingOccurrences(of: #"「[^」]*」|『[^』]*』|“[^”]*”|"[^"]*"|《[^》]*》"#, with: " ",
                                              options: .regularExpression)
        return hasHan(bare) ? bare : label
    }

    /// Runs of letters, with spaces and invisible characters removed and punctuation as a boundary: in
    /// "不，刪除" the "不" doesn't negate the verb.
    private static func segments(_ text: String) -> [String] {
        let visible = String(String.UnicodeScalarView(text.unicodeScalars.filter { $0.properties.generalCategory != .format }))
        return visible.filter { !$0.isWhitespace }.split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// Whether `phrase` appears in `segment` at least once without one of `words` right before it.
    private static func states(_ segment: String, _ phrase: String, unlessAfter words: [String] = negations) -> Bool {
        var start = segment.startIndex
        while let range = segment.range(of: phrase, range: start..<segment.endIndex) {
            let before = segment[..<range.lowerBound]
            if !words.contains(where: before.hasSuffix) { return true }
            start = range.upperBound
        }
        return false
    }
}
