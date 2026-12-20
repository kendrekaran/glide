import AVFoundation
import Foundation
import GlideCore
import os
import Speech

/// Errors thrown by `SpeechListener.start()`.
enum SpeechListenerError: LocalizedError {
    case speechRecognitionDenied
    case speechRecognitionRestricted
    case microphoneDenied
    case microphoneRestricted
    case recognizerUnavailable(language: String)
    case speechModelUnavailable(language: String, detail: String)
    case noInputDevice
    case audioEngineFailed(String)

    var errorDescription: String? {
        switch self {
        case .speechRecognitionDenied:
            return "Glide isn't allowed to use Speech Recognition. Turn it on in System Settings > Privacy & Security > Speech Recognition."
        case .speechRecognitionRestricted:
            return "Speech recognition is restricted on this Mac (for example by Screen Time or a configuration profile)."
        case .microphoneDenied:
            return "Glide isn't allowed to use the microphone. Turn it on in System Settings > Privacy & Security > Microphone."
        case .microphoneRestricted:
            return "Microphone access is restricted on this Mac (for example by Screen Time or a configuration profile)."
        case .recognizerUnavailable(let language):
            return "Speech recognition for \(language) isn't available right now. Check your internet connection, or download the language under System Settings > Keyboard > Dictation."
        case .speechModelUnavailable(let language, let detail):
            return "Couldn't download Apple's speech model for \(language) (\(detail)). Check your internet connection and try again."
        case .noInputDevice:
            return "No microphone was found. Connect one or choose an input device in System Settings > Sound."
        case .audioEngineFailed(let detail):
            return "Couldn't start the microphone: \(detail)"
        }
    }
}

/// A source of live words for the current utterance. All calls and callbacks are on the main actor.
@MainActor
protocol LiveSpeechEngine: AnyObject {
    /// The current utterance's text so far (replaces the previous value).
    var onText: ((String) -> Void)? { get set }
    /// Recognition can't continue; listening stops with this message.
    var onFailure: ((String) -> Void)? { get set }
    /// Starts taking audio from `sink`. Called again with a new sink after the audio engine restarts.
    func attach(_ sink: SpeechAudioSink)
    /// The words so far were sent: start the next utterance with no text.
    func startNextUtterance()
    func end()
}

/// Live dictation that commits on short pauses.
///
/// One `AVAudioEngine` input tap runs for the whole listening session. Its audio feeds the live
/// recognizer (Apple's SpeechAnalyzer on macOS 26 and later, `SFSpeechRecognizer` before that or when
/// SpeechAnalyzer has no model for the language), whose words are reported through `onPartial` as they
/// arrive. Once no new words have arrived for `AppSettings.voiceCommitPause` seconds, the utterance is
/// committed and the recognizer starts on the next one immediately, so the user can keep talking while
/// Glide already works on the first part.
///
/// With "Best" voice accuracy the tap also keeps the last 35 s of audio; a committed utterance's audio
/// is transcribed again by Cohere Transcribe 2.0 Nano on this Mac (`VoiceModelStore`) and that text goes
/// to `onUtterance`, unless the model isn't ready, takes longer than
/// `FinalTranscriptDecision.deadline`, or returns something implausible: then Apple's text does.
/// Utterances are delivered in the order they were spoken. Audio route changes restart the engine.
/// All callbacks run on the main actor.
@MainActor
final class SpeechListener: SpeechListening {

    var onPartial: ((String) -> Void)?
    var onUtterance: ((String) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onError: ((String) -> Void)?

    private(set) var isListening = false

    private enum Tuning {
        static let engineRestartAttempts = 4
        static let engineRestartDelay: Duration = .milliseconds(300)
        /// Lower bound for the commit pause, whatever the setting says.
        static let minimumCommitPause: TimeInterval = 0.25
        /// Speech energy this recent means the user is mid-word and the recognizer hasn't caught up.
        static let voiceHoldWindow: TimeInterval = 0.25
        /// Longest a commit is held for audible speech, so steady background noise can't block it.
        static let maxCommitHold: TimeInterval = 1.2
        /// Longest wait for SpeechAnalyzer's model after `SFSpeechRecognizer` stopped. Past it, listening stops
        /// and the model keeps downloading for next time.
        static let analyzerWaitLimit: Duration = .seconds(3)
    }

    private let settings: AppSettings
    private let voiceModel: VoiceModelStore
    private let log = Logger(subsystem: "app.glide", category: "speech")
    private let engine = AVAudioEngine()

    private var recognizer: LiveSpeechEngine?
    private var audioSink: SpeechAudioSink?
    /// Records audio for the on-device model; nil when Apple's text is used anyway.
    private var recorder: UtteranceRecorder?
    /// The on-device model's language for this session (nil: Apple's text).
    private var modelLanguage: String?
    nonisolated(unsafe) private var configurationObserver: NSObjectProtocol?

    /// Bumped by `start()` and `stop()` so an earlier `start()` still awaiting authorization gives up.
    private var startToken = 0

    /// The current utterance's text from the live recognizer.
    private var uncommittedText = ""
    private var lastDeliveredPartial = ""
    /// `uncommittedText` reduced to letters and digits; only changes here count as new speech.
    private var lastNormalizedText = ""

    /// The newest committed utterance still waiting for the on-device model; later ones wait for it.
    private var deliveryTail: Task<Void, Never>?

    private var commitTimer: Task<Void, Never>?
    private var engineRestartTimer: Task<Void, Never>?
    /// Waits for SpeechAnalyzer after `SFSpeechRecognizer` stopped.
    private var analyzerWait: Task<Void, Never>?
    private var analyzerWaitTimer: Task<Void, Never>?
    /// Why each engine stopped since listening started. Glide doesn't go back to these.
    private var stoppedEngines: [SpeechEngine: String] = [:]

    init(settings: AppSettings, voiceModel: VoiceModelStore) {
        self.settings = settings
        self.voiceModel = voiceModel
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    // MARK: - SpeechListening

    /// Asks for Speech Recognition and Microphone access if the user hasn't decided yet, then
    /// starts listening. Throws `SpeechListenerError` if access is denied or no recognizer or
    /// microphone is available. Returns without listening if `stop()` (or another `start()`)
    /// was called while waiting for the user to answer a permission prompt.
    func start() async throws {
        guard !isListening else { return }
        startToken &+= 1
        let token = startToken

        switch await SystemAuthorization.requestSpeechRecognition() {
        case .authorized: break
        case .restricted: throw SpeechListenerError.speechRecognitionRestricted
        default: throw SpeechListenerError.speechRecognitionDenied
        }
        switch await SystemAuthorization.requestMicrophone() {
        case .authorized: break
        case .restricted: throw SpeechListenerError.microphoneRestricted
        default: throw SpeechListenerError.microphoneDenied
        }
        guard token == startToken, !isListening, !Task.isCancelled else { return }

        let modelLanguage = settings.voiceModelLanguage
        // Download, compile and warm the model in the background; until it's ready Apple's text is sent.
        if modelLanguage != nil { voiceModel.prepare() }

        let recognizer = try await makeRecognizer(locale: settings.speechLocale)
        guard token == startToken, !isListening, !Task.isCancelled else {
            recognizer.end()
            return
        }
        let recorder = modelLanguage == nil ? nil : UtteranceRecorder()
        self.recorder = recorder
        self.modelLanguage = modelLanguage
        do {
            try startAudioEngine()
        } catch {
            recognizer.end()
            self.recorder = nil
            throw error
        }
        recorder?.restart()

        self.recognizer = recognizer
        isListening = true
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartAudioEngine(attempt: 1) }
        }
        connect(recognizer)
    }

    func stop() {
        startToken &+= 1
        guard isListening else { return }
        isListening = false

        for timer in [commitTimer, engineRestartTimer, analyzerWait, analyzerWaitTimer] { timer?.cancel() }
        commitTimer = nil
        engineRestartTimer = nil
        analyzerWait = nil
        analyzerWaitTimer = nil
        stoppedEngines = [:]

        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil

        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        recognizer?.end()
        recognizer = nil
        audioSink?.setConsumer(nil)
        audioSink = nil
        recorder = nil

        let hadPartial = !lastDeliveredPartial.isEmpty
        resetTranscript()
        if hadPartial { onPartial?("") }
        onLevel?(0)
    }

    /// Stops listening, first sending whatever was heard but not yet committed. Use this when
    /// the user turns the microphone off, so words spoken just before aren't lost.
    func stopAndCommit() {
        let pending = isListening ? uncommittedText : ""
        let audio = isListening && !pending.isEmpty ? recorder?.takeUtterance() : nil
        let language = modelLanguage
        stop()
        if !pending.isEmpty { deliver(appleText: pending, audio: audio, language: language) }
    }

    // MARK: - Setup

    /// SpeechAnalyzer when it can serve the language now (macOS 26+), else `SFSpeechRecognizer`. If
    /// SpeechAnalyzer's model for the language is missing it downloads in the background for next time;
    /// only when no `SFSpeechRecognizer` is available either does listening wait for that download.
    private func makeRecognizer(locale: Locale) async throws -> LiveSpeechEngine {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            do {
                if let analyzer = try await AnalyzerSpeechEngine.make(locale: locale, waitForModel: false) {
                    return analyzer
                }
            } catch {
                log.error("SpeechAnalyzer unavailable, using SFSpeechRecognizer: \(error.localizedDescription, privacy: .public)")
            }
        }
        #endif
        do {
            return LegacySpeechEngine(recognizer: try LegacySpeechEngine.makeRecognizer(locale: locale))
        } catch {
            #if compiler(>=6.2)
            if #available(macOS 26, *),
               let analyzer = try await AnalyzerSpeechEngine.make(locale: locale, waitForModel: true) {
                return analyzer
            }
            #endif
            throw error
        }
    }

    private func connect(_ recognizer: LiveSpeechEngine) {
        recognizer.onText = { [weak self] text in self?.recognized(text) }
        // Ignore a failure from an engine that was already swapped out.
        recognizer.onFailure = { [weak self, weak recognizer] message in
            guard let self, let recognizer, self.recognizer === recognizer else { return }
            self.recognizerFailed(message)
        }
        if let audioSink { recognizer.attach(audioSink) }
    }

    /// The engine stopped. Use another one and keep the words heard so far, or stop listening.
    /// `SpeechEngineSwitch` decides which.
    private func recognizerFailed(_ message: String) {
        guard isListening, let stoppedEngine = recognizer else { return }
        log.error("Live recognition failed: \(message, privacy: .public)")
        let engine: SpeechEngine = stoppedEngine is LegacySpeechEngine ? .legacy : .analyzer
        let fallback = engine == .legacy || stoppedEngines[.legacy] != nil
            ? nil : try? LegacySpeechEngine.makeRecognizer(locale: settings.speechLocale)
        var available: Set<SpeechEngine> = []
        if Self.hasAnalyzer { available.insert(.analyzer) }
        if fallback != nil { available.insert(.legacy) }
        let next = SpeechEngineSwitch.next(after: engine, stoppedWith: message, stoppedBefore: stoppedEngines,
                                           available: available)
        stoppedEngines[engine] = message
        switch next {
        case .use(.legacy):
            guard let fallback else {
                fail(with: message)
                return
            }
            stoppedEngine.end()
            let replacement = LegacySpeechEngine(recognizer: fallback, carriedText: uncommittedText)
            recognizer = replacement
            connect(replacement)
        case .use(.analyzer):
            switchToAnalyzer(legacyReason: message)
        case .stop(let reason):
            fail(with: reason)
        }
    }

    /// True on macOS 26 and later, when built with Swift 6.2 or later.
    private static var hasAnalyzer: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26, *) { return true }
        #endif
        return false
    }

    /// `SFSpeechRecognizer` stopped (say, because Siri and Dictation are off). Wait for SpeechAnalyzer's
    /// model, then keep listening with it. SpeechAnalyzer doesn't need Dictation, and its model is often
    /// already on the Mac, so the wait is short. The words heard so far are sent first, because
    /// SpeechAnalyzer starts with none.
    private func switchToAnalyzer(legacyReason: String) {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            recognizer?.end()
            recognizer = nil
            commitTimer?.cancel()
            commitUncommittedText()
            onLevel?(0)
            let token = startToken
            let locale = settings.speechLocale
            let log = self.log
            analyzerWaitTimer = Task { [weak self] in
                try? await Task.sleep(for: Tuning.analyzerWaitLimit)
                guard !Task.isCancelled else { return }
                let language = Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
                self?.fail(with: Self.message(for: SpeechListenerError.recognizerUnavailable(language: language)))
            }
            analyzerWait = Task { [weak self] in
                let analyzer: AnalyzerSpeechEngine?
                let analyzerError: String?
                do {
                    analyzer = try await AnalyzerSpeechEngine.make(locale: locale, waitForModel: true)
                    analyzerError = nil
                } catch {
                    log.error("SpeechAnalyzer couldn't start: \(error.localizedDescription, privacy: .public)")
                    analyzer = nil
                    analyzerError = Self.message(for: error)
                }
                guard let self, !Task.isCancelled, token == self.startToken, self.isListening, self.recognizer == nil else {
                    analyzer?.end()
                    return
                }
                self.analyzerWait = nil
                self.analyzerWaitTimer?.cancel()
                self.analyzerWaitTimer = nil
                guard let analyzer else {
                    // SpeechAnalyzer's reason says what to do (like going online), so it wins when it gives one.
                    self.fail(with: analyzerError ?? legacyReason)
                    return
                }
                log.info("Switched to SpeechAnalyzer after SFSpeechRecognizer stopped")
                self.recognizer = analyzer
                self.recorder?.restart()
                self.connect(analyzer)
            }
            return
        }
        #endif
        fail(with: legacyReason)
    }

    /// Installs the input tap (with a fresh sink) and starts the engine.
    private func startAudioEngine() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { throw SpeechListenerError.noInputDevice }

        let sink = SpeechAudioSink(recorder: recorder, levelHandler: Self.levelHandler(for: self))
        input.removeTap(onBus: 0)
        // nil format: tap in the bus's current format, which avoids a format-mismatch exception
        // if the device changes between reading the format and installing the tap.
        input.installTap(onBus: 0, bufferSize: 1024, format: nil, block: Self.tapBlock(feeding: sink))
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw SpeechListenerError.audioEngineFailed(error.localizedDescription)
        }
        audioSink = sink
    }

    /// Handles `AVAudioEngineConfigurationChange` (input device or sample rate changed): the
    /// engine has stopped itself, so reinstall the tap for the new format and start again.
    private func restartAudioEngine(attempt: Int) {
        engineRestartTimer?.cancel()
        engineRestartTimer = nil
        guard isListening else { return }

        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        audioSink?.setConsumer(nil)
        audioSink = nil
        do {
            try startAudioEngine()
            if let audioSink { recognizer?.attach(audioSink) }
        } catch {
            guard attempt < Tuning.engineRestartAttempts else {
                fail(with: Self.message(for: error))
                return
            }
            // Right after a route change the new device can briefly report no format; retry shortly.
            engineRestartTimer = Task { [weak self] in
                try? await Task.sleep(for: Tuning.engineRestartDelay)
                guard !Task.isCancelled else { return }
                self?.restartAudioEngine(attempt: attempt + 1)
            }
        }
    }

    // MARK: - Live words

    private func recognized(_ text: String) {
        guard isListening else { return }
        let full = text.trimmingCharacters(in: .whitespacesAndNewlines)
        uncommittedText = full
        if full != lastDeliveredPartial {
            lastDeliveredPartial = full
            onPartial?(full)
        }
        // Punctuation and capitalization that the recognizer adds after the fact are not new
        // speech and must not push the commit back.
        let normalized = full.lowercased().filter { $0.isLetter || $0.isNumber }
        guard normalized != lastNormalizedText else { return }
        lastNormalizedText = normalized
        if normalized.isEmpty {
            commitTimer?.cancel()
            commitTimer = nil
        } else {
            scheduleCommit()
        }
    }

    // MARK: - Commit

    private func scheduleCommit() {
        commitTimer?.cancel()
        let pause = max(Tuning.minimumCommitPause, settings.voiceCommitPause)
        commitTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(pause))
            // Live results lag the audio. If the microphone still hears speech, the user has
            // started the next words and committing now would cut them; wait for their words
            // (which reschedule this timer) or for real quiet.
            let holdUntil = ProcessInfo.processInfo.systemUptime + Tuning.maxCommitHold
            while !Task.isCancelled, ProcessInfo.processInfo.systemUptime < holdUntil, self?.isHearingSpeech == true {
                try? await Task.sleep(for: .milliseconds(80))
            }
            guard !Task.isCancelled else { return }
            self?.commitUncommittedText()
        }
    }

    private var isHearingSpeech: Bool {
        audioSink?.heardVoice(within: Tuning.voiceHoldWindow) ?? false
    }

    /// The user paused: send what they said and start listening for the next part right away.
    private func commitUncommittedText() {
        commitTimer = nil
        guard isListening else { return }
        let text = uncommittedText
        guard !text.isEmpty else { return }
        let audio = recorder?.takeUtterance()
        resetTranscript()
        recognizer?.startNextUtterance()
        deliver(appleText: text, audio: audio, language: modelLanguage)
    }

    /// Sends a committed utterance: with Apple's text at once, or after asking the on-device model
    /// (at most `FinalTranscriptDecision.deadline`). Keeps the order utterances were spoken in.
    private func deliver(appleText: String, audio: [Float]?, language: String?) {
        guard let language else {
            if deliveryTail == nil {
                emitUtterance(appleText) // Nothing pending: send synchronously, as before.
            } else {
                enqueueDelivery { appleText }
            }
            return
        }
        let seconds = Double(audio?.count ?? 0) / Double(UtteranceRecorder.sampleRate)
        let voiceModel = self.voiceModel
        let log = self.log
        enqueueDelivery {
            let outcome: ModelTranscriptOutcome
            if let audio {
                outcome = await voiceModel.transcribe(audio, language: language)
            } else {
                outcome = .audioUnavailable
            }
            let choice = FinalTranscriptDecision.choose(apple: appleText, model: outcome, audioSeconds: seconds)
            if let reason = choice.fallbackReason {
                log.info("Voice: sent Apple's text (\(reason, privacy: .public))")
            }
            return choice.text
        }
    }

    /// Works out an utterance's text (which may wait for the model) and sends it after every earlier one.
    private func enqueueDelivery(_ text: @escaping @MainActor () async -> String) {
        let previous = deliveryTail
        let task = Task { @MainActor [weak self] in
            let final = await text()
            await previous?.value
            self?.emitUtterance(final)
        }
        deliveryTail = task
        Task { @MainActor [weak self] in
            await task.value
            if self?.deliveryTail == task { self?.deliveryTail = nil }
        }
    }

    private func emitUtterance(_ text: String) {
        guard !text.isEmpty else { return }
        onUtterance?(text)
        // The panel clears the live words when an utterance arrives: show what's been said since.
        onPartial?(isListening ? lastDeliveredPartial : "")
    }

    private func resetTranscript() {
        commitTimer?.cancel()
        commitTimer = nil
        uncommittedText = ""
        lastDeliveredPartial = ""
        lastNormalizedText = ""
    }

    private func fail(with message: String) {
        stop()
        onError?(message)
    }

    private func deliverLevel(_ level: Float) {
        guard isListening, recognizer != nil else { return }
        onLevel?(level)
    }

    private static func message(for error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    // MARK: - Callback factories
    //
    // Built in nonisolated contexts so the closures don't inherit main-actor isolation: the tap
    // runs on an audio thread.

    nonisolated private static func tapBlock(feeding sink: SpeechAudioSink) -> AVAudioNodeTapBlock {
        { buffer, _ in sink.consume(buffer) }
    }

    nonisolated private static func levelHandler(for listener: SpeechListener) -> @Sendable (Float) -> Void {
        { [weak listener] level in
            // SpeechAudioSink always calls this on the main queue.
            MainActor.assumeIsolated { listener?.deliverLevel(level) }
        }
    }
}
