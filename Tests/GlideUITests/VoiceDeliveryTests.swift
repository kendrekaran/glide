import XCTest
import GlideCore
@testable import Glide

@MainActor
final class VoiceDeliveryTests: XCTestCase {
    private func listener(_ enabled: Bool, includeApp: Bool = false,
                          review: @escaping @MainActor (VoiceCorrection) async -> String?) throws -> SpeechListener {
        let domain = "GlideVoiceTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = AppSettings(defaults: defaults)
        XCTAssertFalse(settings.correction.enabled)
        settings.correction.enabled = enabled
        settings.correction.includeApp = includeApp
        settings.correction.select("claude")
        settings.correction.aliases = "fig ma → Figma"
        XCTAssertEqual(AppSettings(defaults: defaults).correction.enabled, enabled)
        return SpeechListener(settings: settings, voiceModel: VoiceModelStore.shared, review: review)
    }

    func testOrderedCorrectionAndBypass() async throws {
        for active in [false, true] {
            let done = expectation(description: "delivered")
            done.expectedFulfillmentCount = 2
            var output: [String] = []
            let speech = try listener(active) { choice in
                XCTAssertTrue(active)
                await Task.yield()
                return choice.candidate
            }
            var states: [String?] = []
            speech.onReviewChanged = { states.append($0) }
            speech.onUtterance = { output.append($0); done.fulfill() }
            speech.enqueueDelivery(apple: "Open Figma") { "Open fig ma" }
            speech.enqueueDelivery(apple: "Next") { "Next" }
            await fulfillment(of: [done], timeout: 2)
            XCTAssertEqual(states, active ? ["Haiku", nil] : [])
            XCTAssertEqual(output, [active ? "Open Figma" : "Open fig ma", "Next"])
        }
    }

    func testAppContextIsCapturedAtCommitOnlyWhenEnabled() async throws {
        for include in [false, true] {
            var app = "Finder"
            var reads = 0
            func frontApp() -> String { reads += 1; return app }
            let checked = expectation(description: "reviewed")
            let speech = try listener(true, includeApp: include) { choice in
                XCTAssertEqual(choice.input.contains("Finder"), include)
                XCTAssertFalse(choice.input.contains("Mail"))
                checked.fulfill()
                return choice.original
            }
            speech.enqueueDelivery(apple: "Open fig ma", app: frontApp()) {
                app = "Mail"
                return "Open fig ma"
            }
            await fulfillment(of: [checked], timeout: 2)
            XCTAssertEqual(reads, include ? 1 : 0)
        }
    }

    func testNoDecisionDeliversTheOriginalOnce() async throws {
        let speech = try listener(true) { _ in nil }
        let done = expectation(description: "original")
        speech.onUtterance = { text in
            XCTAssertEqual(text, "Open fig ma")
            done.fulfill()
        }
        speech.enqueueDelivery(apple: "Open Figma") { "Open fig ma" }
        await fulfillment(of: [done], timeout: 2)
    }

    func testSpokenStopCancelsLocallyBeforeSecondTranscription() async throws {
        let speech = try listener(true) { _ in XCTFail("Cancelled command reached review"); return nil }
        var stops = 0
        speech.onStopRequested = { stops += 1 }
        speech.onUtterance = { _ in XCTFail("Stop must not become a new task") }
        speech.enqueueDelivery(apple: "Open fig ma") { "Open fig ma" }
        speech.enqueueDelivery(apple: "Stop.") {
            XCTFail("Stop was transcribed again")
            return "Open Mail"
        }
        XCTAssertEqual(stops, 1)
        XCTAssertFalse(speech.hasPendingDelivery)
    }

    func testCancelDropsInFlightAndQueuedUtterances() async throws {
        let started = expectation(description: "choosing")
        let finished = expectation(description: "late result")
        var wait: CheckedContinuation<Void, Never>?
        let speech = try listener(true) { choice in
            await withCheckedContinuation { wait = $0; started.fulfill() }
            finished.fulfill()
            return choice.candidate
        }
        let panel = CommandPanelModel(modelID: "haiku")
        speech.onReviewChanged = { panel.reviewLabel = $0 }
        XCTAssertFalse(panel.canStop)
        speech.onUtterance = { _ in XCTFail("Stopped task was delivered") }
        speech.enqueueDelivery(apple: "Open fig ma") { "Open fig ma" }
        speech.enqueueDelivery(apple: "Next") { "Next" }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(panel.phase, .idle)
        XCTAssertTrue(panel.canStop)
        XCTAssertEqual(panel.surface, .working)
        XCTAssertTrue(panel.headline.text.contains("Haiku"))
        panel.isListening = true
        XCTAssertEqual(panel.surface, .steering)
        speech.cancelPendingDeliveries()
        XCTAssertFalse(panel.canStop)
        XCTAssertEqual(panel.surface, .listening)
        wait?.resume()
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertFalse(speech.hasPendingDelivery)
    }
}
