import XCTest
@testable import GlideCore

final class VoiceTranscriptionTests: XCTestCase {

    // MARK: Languages

    func testModelLanguageForLocaleIdentifiers() {
        XCTAssertEqual(VoiceModelLanguages.language(forLocaleIdentifier: "en-US"), "en")
        XCTAssertEqual(VoiceModelLanguages.language(forLocaleIdentifier: "en_IN"), "en")
        XCTAssertEqual(VoiceModelLanguages.language(forLocaleIdentifier: "en_IN@rg=inzzzz"), "en")
        XCTAssertEqual(VoiceModelLanguages.language(forLocaleIdentifier: "pt-BR"), "pt")
        XCTAssertEqual(VoiceModelLanguages.language(forLocaleIdentifier: "zh-Hans-CN"), "zh")
        XCTAssertEqual(VoiceModelLanguages.language(forLocaleIdentifier: "JA"), "ja")
        XCTAssertEqual(VoiceModelLanguages.language(forLocaleIdentifier: " de "), "de")
        XCTAssertNil(VoiceModelLanguages.language(forLocaleIdentifier: "hi-IN"), "Hindi isn't covered")
        XCTAssertNil(VoiceModelLanguages.language(forLocaleIdentifier: "yue-HK"))
        XCTAssertNil(VoiceModelLanguages.language(forLocaleIdentifier: ""))
        XCTAssertEqual(VoiceModelLanguages.supported.count, 14)
    }

    // MARK: Which text wins

    func testModelTextWinsWhenPlausible() {
        let choice = FinalTranscriptDecision.choose(
            apple: "open safari and search for flights to mumbai",
            model: .text(" Open Safari and search for flights to Mumbai. "), audioSeconds: 3.2)
        XCTAssertEqual(choice, .init(text: "Open Safari and search for flights to Mumbai.", source: .model, fallbackReason: nil))
    }

    func testAppleTextWhenTheModelCannotAnswer() {
        for outcome: ModelTranscriptOutcome in [.notReady, .timedOut, .audioUnavailable, .failed("boom"), .text("  ")] {
            let choice = FinalTranscriptDecision.choose(apple: " reply to Priya ", model: outcome, audioSeconds: 2)
            XCTAssertEqual(choice.text, "reply to Priya", "\(outcome)")
            XCTAssertEqual(choice.source, .apple)
            XCTAssertNotNil(choice.fallbackReason)
        }
    }

    func testLoopingOutputFallsBackToApple() {
        let looped = FinalTranscriptDecision.choose(
            apple: "close the window", model: .text("I'm sorry. I'm sorry. I'm sorry. I'm sorry."), audioSeconds: 2)
        XCTAssertEqual(looped.source, .apple)
        XCTAssertEqual(looped.fallbackReason, "repeated phrase")

        let stutter = FinalTranscriptDecision.choose(apple: "go go", model: .text("go go go go go"), audioSeconds: 2)
        XCTAssertEqual(stutter.fallbackReason, "repeated words")

        let dots = FinalTranscriptDecision.choose(apple: "scroll down", model: .text("... !!! ..."), audioSeconds: 1)
        XCTAssertEqual(dots.fallbackReason, "empty")
    }

    func testTooManyWordsForTheAudioFallsBack() {
        let text = (1...30).map { "word\($0)" }.joined(separator: " ")
        XCTAssertEqual(FinalTranscriptDecision.implausibility(of: text, apple: "", audioSeconds: 2),
                       "too many words for the audio")
        XCTAssertNil(FinalTranscriptDecision.implausibility(of: text, apple: "", audioSeconds: 6))
    }

    func testLengthChecksAgainstAppleText() {
        let apple = "open the downloads folder in finder please now"
        XCTAssertEqual(FinalTranscriptDecision.implausibility(of: "open", apple: apple, audioSeconds: 4),
                       "much shorter than Apple's text")
        // The clean transcript dropping fillers is fine.
        XCTAssertNil(FinalTranscriptDecision.implausibility(
            of: "Open the Downloads folder in Finder.", apple: "um open the uh downloads folder in finder",
            audioSeconds: 4))
        let long = (1...24).map { "w\($0)" }.joined(separator: " ")
        XCTAssertEqual(FinalTranscriptDecision.implausibility(of: long, apple: "one two three four", audioSeconds: 20),
                       "much longer than Apple's text")
    }

    func testNormalRepeatsAreNotLoops() {
        XCTAssertNil(FinalTranscriptDecision.implausibility(
            of: "Scroll down, down, down to the bottom.", apple: "scroll down down down to the bottom", audioSeconds: 3))
        XCTAssertNil(FinalTranscriptDecision.implausibility(
            of: "Very very good", apple: "very very good", audioSeconds: 2))
    }

    func testDeadlineIsAboutEightHundredMilliseconds() {
        XCTAssertEqual(FinalTranscriptDecision.deadline, .milliseconds(800))
    }

    // MARK: Words and WER

    func testWordSplitting() {
        XCTAssertEqual(TranscriptWords.split("Reply to Priya: \"I'll be late\" at 5 p.m."),
                       ["reply", "to", "priya", "i'll", "be", "late", "at", "5", "pm"])
        XCTAssertEqual(TranscriptWords.split("follow-up / notes’ —"), ["follow", "up", "notes"])
        XCTAssertEqual(TranscriptWords.split(""), [])
    }

    func testWordErrorRate() {
        XCTAssertEqual(WordErrorRate.rate(reference: "Open Safari.", hypothesis: "open safari"), 0)
        XCTAssertEqual(WordErrorRate.rate(reference: "set a timer for five minutes", hypothesis: "Set a timer for 5 minutes."), 0)
        // One substitution in four words.
        XCTAssertEqual(WordErrorRate.rate(reference: "reply to priya now", hypothesis: "reply to maria now"), 0.25)
        // Deletion and insertion.
        XCTAssertEqual(WordErrorRate.counts(reference: "a b c", hypothesis: "a c d").errors, 2)
        XCTAssertEqual(WordErrorRate.editDistance([], ["x", "y"]), 2)
        XCTAssertEqual(WordErrorRate.editDistance(["x"], []), 1)
        XCTAssertEqual(WordErrorRate.rate(reference: "", hypothesis: ""), 0)
    }

    // MARK: Ring buffer

    func testRingKeepsTheMostRecentSamples() {
        var ring = AudioRing(capacity: 5)
        ring.append([1, 2, 3] as [Float])
        XCTAssertEqual(ring.samples(in: 0..<3), [1, 2, 3])
        ring.append([4, 5, 6, 7] as [Float])
        XCTAssertEqual(ring.totalWritten, 7)
        XCTAssertEqual(ring.oldestAvailable, 2)
        XCTAssertEqual(ring.samples(in: 2..<7), [3, 4, 5, 6, 7])
        XCTAssertEqual(ring.samples(in: 4..<6), [5, 6])
        XCTAssertNil(ring.samples(in: 1..<4), "position 1 was overwritten")
        XCTAssertNil(ring.samples(in: 5..<8), "position 7 isn't written yet")
        XCTAssertEqual(ring.samples(in: 7..<7), [])
    }

    func testRingAppendLongerThanCapacity() {
        var ring = AudioRing(capacity: 4)
        ring.append((1...10).map(Float.init))
        XCTAssertEqual(ring.totalWritten, 10)
        XCTAssertEqual(ring.samples(in: 6..<10), [7, 8, 9, 10])
        ring.append([11] as [Float])
        XCTAssertEqual(ring.samples(in: 7..<11), [8, 9, 10, 11])
    }

    // MARK: Utterance window

    func testWindowStartsJustBeforeTheFirstVoice() {
        let rate = 16_000
        let selection = UtteranceAudioWindow.select(utteranceStart: 0, firstVoice: 160_000, end: 200_000,
                                                    oldestAvailable: 0, sampleRate: rate)
        XCTAssertEqual(selection, .samples((160_000 - 32_000)..<200_000), "2 s before the first speech")
        // Pre-roll never reaches back into the previous utterance.
        XCTAssertEqual(UtteranceAudioWindow.select(utteranceStart: 150_000, firstVoice: 160_000, end: 200_000,
                                                   oldestAvailable: 0, sampleRate: rate),
                       .samples(150_000..<200_000))
    }

    func testWindowUnavailableWhenSpeechIsLongerThanTheModelWindow() {
        let rate = 16_000
        XCTAssertEqual(UtteranceAudioWindow.select(utteranceStart: 0, firstVoice: 0, end: 36 * 16_000,
                                                   oldestAvailable: 0, sampleRate: rate), .unavailable)
        // The start of the speech was already dropped from the buffer.
        XCTAssertEqual(UtteranceAudioWindow.select(utteranceStart: 0, firstVoice: 1_000, end: 600_000,
                                                   oldestAvailable: 40_000, sampleRate: rate), .unavailable)
        XCTAssertEqual(UtteranceAudioWindow.select(utteranceStart: 500, firstVoice: nil, end: 500,
                                                   oldestAvailable: 0, sampleRate: rate), .unavailable)
    }

    func testWindowKeepsSpeechThatFitsEvenWhenThePreRollWouldNot() {
        let rate = 16_000
        let end: Int64 = 50 * 16_000
        let firstVoice = end - 34 * 16_000
        XCTAssertEqual(UtteranceAudioWindow.select(utteranceStart: 0, firstVoice: firstVoice, end: end,
                                                   oldestAvailable: end - 35 * 16_000, sampleRate: rate),
                       .samples((end - 35 * 16_000)..<end))
    }

    func testWindowWithoutDetectedVoiceTakesTheLastWindow() {
        let rate = 16_000
        XCTAssertEqual(UtteranceAudioWindow.select(utteranceStart: 0, firstVoice: nil, end: 1_000_000,
                                                   oldestAvailable: 440_000, sampleRate: rate),
                       .samples(440_000..<1_000_000))
        XCTAssertEqual(UtteranceAudioWindow.select(utteranceStart: 100, firstVoice: nil, end: 50_000,
                                                   oldestAvailable: 0, sampleRate: rate),
                       .samples(100..<50_000))
    }

    // MARK: Model state

    func testModelStateText() {
        XCTAssertEqual(VoiceModelState.downloading(0.4242).statusText, "Downloading voice model… 42%")
        XCTAssertEqual(VoiceModelState.downloading(1.7).statusText, "Downloading voice model… 100%")
        XCTAssertEqual(VoiceModelState.preparing.statusText, "Preparing…")
        XCTAssertEqual(VoiceModelState.ready.statusText, "Ready")
        XCTAssertTrue(VoiceModelState.preparing.isBusy)
        XCTAssertFalse(VoiceModelState.failed("x").isBusy)
        XCTAssertEqual(VoiceModelState.downloadFraction(fromRepoProgress: 0.21), 0.42, accuracy: 1e-9)
        XCTAssertEqual(VoiceModelState.downloadFraction(fromRepoProgress: 0.9), 1)
    }

    func testAccuracyDefaultsAndNames() {
        XCTAssertEqual(VoiceAccuracy(rawValue: "best"), .best)
        XCTAssertEqual(VoiceAccuracy.best.displayName, "Best (Cohere Transcribe on your Mac)")
        XCTAssertEqual(VoiceAccuracy.appleOnly.displayName, "Apple only")
    }

    // MARK: Engine switch

    private let dictationOff = "Siri and Dictation are disabled"
    private let analyzerBroke = "Audio format changed"

    func testLegacyStoppingSwitchesToAnalyzer() {
        let next = SpeechEngineSwitch.next(after: .legacy, stoppedWith: dictationOff, stoppedBefore: [:],
                                           available: [.analyzer, .legacy])
        XCTAssertEqual(next, .use(.analyzer))
    }

    func testAnalyzerStoppingSwitchesToLegacy() {
        let next = SpeechEngineSwitch.next(after: .analyzer, stoppedWith: analyzerBroke, stoppedBefore: [:],
                                           available: [.analyzer, .legacy])
        XCTAssertEqual(next, .use(.legacy))
    }

    func testStopsWithItsOwnReasonWhenNoOtherEngineWorks() {
        // An empty set is macOS 14 and 15 after SFSpeechRecognizer stops: no SpeechAnalyzer there.
        for engine in SpeechEngine.allCases {
            for available: Set<SpeechEngine> in [[engine], []] {
                let next = SpeechEngineSwitch.next(after: engine, stoppedWith: dictationOff, stoppedBefore: [:],
                                                   available: available)
                XCTAssertEqual(next, .stop(dictationOff), "\(engine), available: \(available)")
            }
        }
    }

    func testStopsWithSpeechAnalyzersReasonOnceBothStopped() {
        let legacyLast = SpeechEngineSwitch.next(after: .legacy, stoppedWith: dictationOff,
                                                 stoppedBefore: [.analyzer: analyzerBroke],
                                                 available: [.analyzer, .legacy])
        XCTAssertEqual(legacyLast, .stop(analyzerBroke))
        let analyzerLast = SpeechEngineSwitch.next(after: .analyzer, stoppedWith: analyzerBroke,
                                                   stoppedBefore: [.legacy: dictationOff],
                                                   available: [.analyzer, .legacy])
        XCTAssertEqual(analyzerLast, .stop(analyzerBroke))
    }

    func testEachEngineGetsOneTry() {
        // Every engine keeps failing: listening tries each engine once, then stops.
        for first in SpeechEngine.allCases {
            var stopped: [SpeechEngine: String] = [:]
            var engine = first
            var tries = 1
            while case .use(let nextEngine) = SpeechEngineSwitch.next(
                after: engine, stoppedWith: "\(engine) stopped", stoppedBefore: stopped,
                available: Set(SpeechEngine.allCases)) {
                stopped[engine] = "\(engine) stopped"
                engine = nextEngine
                tries += 1
                XCTAssertLessThanOrEqual(tries, SpeechEngine.allCases.count, "starting with \(first)")
                if tries > SpeechEngine.allCases.count { break }
            }
            XCTAssertEqual(tries, SpeechEngine.allCases.count, "starting with \(first)")
        }
    }

    // MARK: Deadline

    func testFirstResultReturnsAFastValue() async {
        let value = await firstResult(within: .seconds(2)) { 42 }
        XCTAssertEqual(value, 42)
    }

    func testFirstResultGivesUpOnASlowOperation() async {
        let started = ContinuousClock.now
        let value: Int? = await firstResult(within: .milliseconds(50)) {
            // Ignores cancellation, like a Core ML prediction.
            usleep(500_000)
            return 1
        }
        XCTAssertNil(value)
        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(400))
    }
}
