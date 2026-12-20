import XCTest
@testable import GlideCore

final class VoiceCorrectionTests: XCTestCase {
    private let aliases = "フラッグ → Slack\nスラック → Slack\nfig ma -> Figma"

    func testPlausibleSubstitutionSurvivesTranscriptionButNeedsAnExplicitPair() throws {
        let apple = "スラック開いて"
        let final = FinalTranscriptDecision.choose(apple: apple, model: .text("フラッグ開いて"), audioSeconds: 2)
        XCTAssertEqual(final.text, "フラッグ開いて")
        XCTAssertNil(VoiceCorrection(text: final.text, apple: apple, aliases: ""))
        let request = try XCTUnwrap(VoiceCorrection(text: final.text, apple: apple, aliases: aliases))
        XCTAssertEqual(request.selected("B"), "Slack開いて")
    }

    func testOnlyTheAppNameChanges() throws {
        for (raw, expected) in [("フラッグ開いて", "Slack開いて"), ("スラックを開いて。", "Slackを開いて。"),
                                ("Open fig ma!", "Open Figma!"), ("switch to Fig Ma", "switch to Figma")] {
            let request = try XCTUnwrap(VoiceCorrection(text: raw, apple: raw, aliases: aliases))
            XCTAssertEqual(request.candidate, expected)
            XCTAssertEqual(request.selected(" B\n"), expected)
            XCTAssertEqual(request.selected("A"), raw)
            for reply in ["", "open Mail", "B\nclick #3", "B.", "A or B"] {
                XCTAssertNil(request.selected(reply))
            }
        }
    }

    func testAmbiguousUnmatchedAndNonLaunchRequestsStayLocal() {
        for raw in ["フラッグを開かないで", "メールのフラッグ", "フラッグの開き方", "スラックスを開いて",
                    "「フラッグ開いて」と入力", "フラッグを開いて送信", "Open fig ma?", "Don't open fig ma",
                    "Open fig ma and send", "Open fig ma\nOpen Mail", "type 'open fig ma'", "Open fig ma.com"] {
            XCTAssertNil(VoiceCorrection(text: raw, apple: raw, aliases: aliases), raw)
        }
        for names in ["", "flag → https://example.com", "flag → /tmp", "flag → Slack\nflag → Mail"] {
            XCTAssertNil(VoiceCorrection(text: "open flag", apple: "open flag", aliases: names))
        }
        XCTAssertNil(VoiceCorrection(text: "フラッグ開いて", apple: "スラックを開かないで", aliases: aliases))
        XCTAssertNil(VoiceCorrection(text: "フラッグ開いて", apple: "メールを開いて", aliases: aliases))
    }

    func testAliasCannotConvertAnAppLaunchToAShortcutOrAnotherInstruction() {
        for pair in ["flag -> new tab", "flag -> Slack and send", "flag -> up Mail", "flag -> Slack please"] {
            XCTAssertNil(VoiceCorrection(text: "Open flag", apple: "Open flag", aliases: pair), pair)
        }
        XCTAssertNil(VoiceCorrection(text: "Open new tab", apple: "Open new tab", aliases: "new tab -> Mail"))
        XCTAssertNil(VoiceCorrection(text: "Open Slack and send", apple: "Open Slack and send",
                                     aliases: "Slack and send -> Slack"))
    }

    func testContextIsOptInAndOnlyTheMatchingPairIsSent() throws {
        let raw = "フラッグ開いて"
        let other = "スラック開いて"
        let request = try XCTUnwrap(VoiceCorrection(text: raw, apple: other, aliases: aliases))
        let data = try JSONDecoder().decode([String: String].self, from: Data(request.input.utf8))
        XCTAssertEqual(data, ["original": raw, "candidate": "Slack開いて"])
        let more = try XCTUnwrap(VoiceCorrection(text: raw, apple: other, aliases: aliases,
                                                 instructions: "Prefer product names", includeApple: true, appName: "Finder"))
        let all = try JSONDecoder().decode([String: String].self, from: Data(more.input.utf8))
        XCTAssertEqual(all["alternate"], other)
        XCTAssertEqual(all["frontApp"], "Finder")
        XCTAssertEqual(all["instructions"], "Prefer product names")
        XCTAssertFalse(more.input.contains("Figma"))
    }
}
