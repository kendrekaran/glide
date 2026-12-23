import CoreGraphics
import XCTest
@testable import GlideCore

final class ChineseRiskTests: XCTestCase {
    private let canvas = Canvas(displayFrame: CGRect(x: 0, y: 0, width: 1280, height: 800), size: CGSize(width: 1280, height: 800))

    private func screen(app: String = "Mail", bundleID: String? = "com.apple.mail", _ elements: [UIElementInfo] = []) -> ScreenObservation {
        ScreenObservation(appName: app, bundleID: bundleID, canvas: canvas, elements: elements)
    }

    private func element(_ id: Int, _ label: String, role: String = "AXButton", dialog: String? = nil) -> UIElementInfo {
        var e = UIElementInfo(id: id, role: role, label: label, frame: CGRect(x: 0, y: 0, width: 60, height: 20))
        e.dialog = dialog
        return e
    }

    private func asks(_ label: String, role: String = "AXButton", dialog: String? = nil, others: [UIElementInfo] = []) -> Bool {
        let s = screen([element(1, label, role: role, dialog: dialog)] + others)
        return RiskGate.question(for: .click(.element(1), button: .left, count: 1, modifiers: []), screen: s, openedApp: nil) != nil
    }

    func testButtonsThatSendPayOrDeleteAsk() {
        for label in ["傳送", "送出", "寄出", "發佈", "發布貼文", "回覆", "留言", "購買", "立即購買", "付款", "確認付款", "前往結帳", "確認轉帳",
                      "刪除", "刪除⋯", "永久刪除", "全部刪除", "確定刪除", "個別刪除", "移除", "清空垃圾桶⋯", "丟到垃圾桶", "移到垃圾桶", "解除安裝", "登出",
                      "傳送 (⌘Enter)", "傳送 \u{202A}(Ctrl-Enter)\u{202C}", "傳\u{200B}送", "刪除 3 個項目", "刪除「二○二六年期末報告最終確認版本第三版」",
                      "不，刪除", "刪除付款方式", "刪除購買紀錄", "取消訂單並刪除",
                      "发送", "删除", "购买", "支付", "发布", "回复", "卸载"] {
            XCTAssertTrue(asks(label), label)
        }
    }

    func testOtherButtonsDontAsk() {
        for label in ["取消", "儲存", "關閉", "編輯", "搜尋", "取消傳送", "不刪除", "不要刪除", "已傳送", "已刪除的項目", "最近刪除", "復原刪除", "付款方式", "購買紀錄",
                      "發佈日期", "傳送者", "查看 3 則回覆", "所有回覆", "3 則留言", "如何刪除檔案", "好", "確定", "全部清除", "加號", "下一步", "好友",
                      "刪除檔案之後該怎麼把重要的資料救回來"] {
            XCTAssertFalse(asks(label), label)
        }
        XCTAssertFalse(asks("傳送訊息", role: "AXTextArea"), "a chat field's placeholder is not a send button")
        XCTAssertFalse(asks("傳送", role: "AXStaticText"))
    }

    /// Words macOS itself uses, from its own Simplified and Traditional strings.
    func testSystemWording() {
        for label in ["移到废纸篓", "将项目移到废纸篓", "清倒废纸篓…", "丟到「垃圾桶」", "將備忘錄丟到「垃圾桶」", "移到“废纸篓”", "移到回收站", "退出登录…",
                      "注销", "放弃更改", "抹掉垃圾邮件", "清除已删除项目", "从个人收藏中移除", "从相簿移除所有项目", "将所选项移到废纸篓"] {
            XCTAssertTrue(asks(label), label)
        }
        for label in ["前往废纸篓", "废纸篓", "停止清倒废纸篓", "撤销删除", "回復刪除動作", "不发送", "取消删除", "正在发送…", "最近删除", "已发送"] {
            XCTAssertFalse(asks(label), label)
        }
        for warning in ["此操作不能撤销。", "此操作无法撤销。", "此操作将文件拷贝到图库且不可撤销。", "這個動作無法還原。"] {
            XCTAssertTrue(asks("好", dialog: warning), warning)
        }
        let dock = screen(app: "访达", bundleID: "com.apple.finder", [element(1, "报告.pdf", role: "AXImage"), element(2, "废纸篓", role: "AXDockItem")])
        XCTAssertNotNil(RiskGate.question(for: .drag(from: .element(1), to: .element(2)), screen: dock, openedApp: nil))
    }

    func testFolderNamesAreNotWarnings() {
        for name in ["已傳送", "最近刪除", "已發佈", "已发送", "最近删除", "已經付款"] {
            XCTAssertFalse(asks("好", others: [element(2, name, role: "AXStaticText")]), name)
        }
        XCTAssertTrue(asks("好", others: [element(2, "已傳送", role: "AXStaticText"), element(3, "確定要刪除這封信嗎？", role: "AXStaticText")]))
        XCTAssertTrue(asks("好", others: [element(2, "已刪除的項目無法還原。", role: "AXStaticText")]))
    }

    func testAcceptingAChineseWarningAsks() {
        let warning = "你確定要刪除這 3 個項目嗎？此動作無法復原。"
        for label in ["好", "確定", "繼續", "是，繼續", "仍要繼續", "取代", "刪除", "OK"] {
            XCTAssertTrue(asks(label, dialog: warning), label)
        }
        for label in ["取消", "不刪除", "保留", "稍後", "顯示詳細資訊", "了解更多"] {
            XCTAssertFalse(asks(label, dialog: warning), label)
        }
        XCTAssertFalse(asks("好", dialog: "有可用的軟體更新項目。"))
        XCTAssertTrue(asks("好", others: [element(2, "確定要永久抹除「垃圾桶」裡的項目嗎？", role: "AXStaticText")]))
        XCTAssertFalse(asks("好", others: [element(2, "歡迎使用", role: "AXStaticText")]))
    }

    func testReturnOnAChineseDefaultButtonAsks() {
        let delete = LiveKeyCheck.Target(focused: nil, defaultButton: element(1, "刪除"))
        XCTAssertNotNil(LiveKeyCheck.question(key: "return", target: delete, appName: "Finder"))
        let ok = element(1, "好")
        XCTAssertTrue(LiveKeyCheck.needsContainerText(key: "return", focused: nil, defaultButton: ok))
        XCTAssertNotNil(LiveKeyCheck.question(key: "return", target: .init(focused: nil, defaultButton: ok, containerText: "這會刪除所有資料。"),
                                              appName: "Finder"))
        XCTAssertNil(LiveKeyCheck.question(key: "return", target: .init(focused: nil, defaultButton: element(1, "儲存"), containerText: "要儲存嗎？"),
                                           appName: "Finder"))
    }

    func testTrashAndAppNames() {
        let dock = screen(app: "Finder", bundleID: "com.apple.finder", [
            element(1, "報告.pdf", role: "AXImage"), element(2, "垃圾桶", role: "AXDockItem"), element(3, "文件", role: "AXDockItem"),
        ])
        XCTAssertNotNil(RiskGate.question(for: .drag(from: .element(1), to: .element(2)), screen: dock, openedApp: nil))
        XCTAssertNil(RiskGate.question(for: .drag(from: .element(1), to: .element(3)), screen: dock, openedApp: nil))
        let notes = screen(app: "Notes", bundleID: "com.apple.Notes")
        XCTAssertNotNil(RiskGate.question(for: .type("嗨\n"), screen: notes, openedApp: "訊息"))
        XCTAssertNil(RiskGate.question(for: .type("嗨\n"), screen: notes, openedApp: "備忘錄"))
        XCTAssertNotNil(RiskGate.question(for: .key([KeyCombo(modifiers: [.command, .shift], key: "d")]), screen: notes, openedApp: "郵件"))
    }

    /// An approved question about the same step isn't asked twice, and one about another step doesn't count.
    func testChineseConfirmsCoverTheSameStepOnly() {
        func covers(_ confirm: String, _ label: String) -> Bool {
            RiskGate.covers(confirm, .init(text: "", waiverWords: RiskGate.waiverWords(label)))
        }
        XCTAssertTrue(covers("要傳送這封信給小明嗎？", "傳送"))
        XCTAssertTrue(covers("要傳送這封信給小明嗎？", "Send"))
        XCTAssertTrue(covers("要刪除這個檔案嗎？", "刪除"))
        XCTAssertFalse(covers("要打開設定嗎？", "刪除"))
        XCTAssertFalse(covers("要取消傳送嗎？", "傳送"))
        XCTAssertFalse(covers("要移除這則通知嗎？", "刪除帳號"))
        XCTAssertFalse(covers("要傳送嗎？", "Delete"))
    }

    func testLabelChanges() {
        func matters(_ old: String, _ new: String) -> Bool { ElementCheck.labelChangeMatters(role: "AXButton", old: old, new: new) }
        XCTAssertTrue(matters("取消", "刪除"))
        XCTAssertTrue(matters("傳送", "刪除"))
        XCTAssertFalse(matters("傳送", "傳送訊息"))
        XCTAssertFalse(matters("編輯", "完成"))
    }
}
