import XCTest
import GlideCore
@testable import Glide

@MainActor final class CorrectionSettingsTests: XCTestCase {
    func testUpgradeProviderSwitchingAndPersistence() async throws {
        let domain = "CorrectionTest." + UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { store.removePersistentDomain(forName: domain) }
        let s = AppSettings(defaults: store)
        XCTAssertFalse(s.correction.enabled)
        XCTAssertEqual(s.correction.model, "")
        XCTAssertFalse(s.correction.includeApple)
        XCTAssertFalse(s.correction.includeApp)
        s.customInstructions = "Use keyboard"
        s.correction.aliases = "fig ma → Figma"
        s.correction.instructions = "Prefer product names"
        s.correction.model = "opus"
        s.correction.select(ModelPreset.opencode.id)
        XCTAssertEqual(s.correction.model, ModelChoice.apiID(preset: .opencode, model: "deepseek-v4.1-flash-free"))
        s.correction.model = ModelChoice.apiID(preset: .opencode, model: "vendor/test")
        s.correction.select(ModelPreset.ollama.id)
        XCTAssertEqual(s.correction.providerID, ModelPreset.ollama.id)
        s.correction.includeApple = true
        s.correction.includeApp = true
        let copy = AppSettings(defaults: store)
        XCTAssertEqual(copy.correction, s.correction)
        copy.correction.select("claude")
        XCTAssertEqual(copy.correction.model, "opus")
        copy.correction.select(ModelPreset.opencode.id)
        XCTAssertEqual(ModelChoice.apiModel(for: copy.correction.model), "vendor/test")
        XCTAssertEqual(copy.model, "haiku")
        XCTAssertEqual(copy.customInstructions, "Use keyboard")
        XCTAssertFalse(copy.providerModels.values.contains("vendor/test"))
        copy.selectProvider(ModelPreset.deepseek.id)
        XCTAssertEqual(copy.correction.providerID, ModelPreset.opencode.id)
    }

    func testEnablingReviewAloneDoesNotChooseACloudProvider() {
        var options = CorrectionSettings()
        options.enabled = true
        options.aliases = "fig ma -> Figma"
        XCTAssertEqual(options.providerID, "")
        XCTAssertNil(options.request("Open fig ma", apple: "Open fig ma", app: nil))
        options.select("claude")
        XCTAssertNotNil(options.request("Open fig ma", apple: "Open fig ma", app: nil))
    }

    func testFrontmostAppLookupIsOptIn() async throws {
        var options = CorrectionSettings()
        options.select("claude")
        options.aliases = "slack app → Slack"
        var reads = 0
        func current() -> String? { reads += 1; return "Finder" }
        let phrase = "Open slack app"
        let original = try XCTUnwrap(options.request(phrase, apple: phrase, app: current()))
        XCTAssertEqual(reads, 0)
        XCTAssertFalse(original.input.contains("Finder"))
        options.includeApp = true
        let reviewed = try XCTUnwrap(options.request(phrase, apple: phrase, app: current()))
        XCTAssertEqual(reads, 1)
        XCTAssertTrue(reviewed.input.contains("Finder"))
    }
}
