import XCTest
import GlideCore
@testable import Glide

@MainActor
final class ModelChoiceTests: XCTestCase {
    func testClaudeCodeModelsAndTheirMenuTitles() {
        XCTAssertEqual(ModelChoice.claude.map(\.id), ["haiku", "sonnet", "opus", "fable"])
        XCTAssertEqual(ModelChoice.claude.map(\.menuTitle), [
            "Fastest: Claude Haiku 5.5", "Balanced: Claude Sonnet 5.6",
            "Smarter: Claude Opus 5.6", "Smartest: Claude Fable 5.2",
        ])
        XCTAssertTrue(ModelChoice.claude.allSatisfy { ModelChoice.apiPreset(for: $0.id) == nil })
    }

    func testFableIsRestoredWhenSwitchingBackToClaudeCode() throws {
        let suite = "app.glide.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.model = "fable"
        settings.selectProvider(ModelPreset.anthropic.id)
        XCTAssertNotNil(settings.apiPreset)
        settings.selectProvider(AppSettings.claudeProviderID)
        XCTAssertEqual(settings.model, "fable")
    }
}
