// SpeechAnalyzer and SpeechTranscriber ship in the macOS 26 SDK (Swift 6.2 toolchains). Older
// toolchains build without this file's contents and always use `LegacySpeechEngine`.
#if compiler(>=6.2)
import AVFoundation
import CoreMedia
import Foundation
import os
import Speech

/// Live words from Apple's SpeechAnalyzer + SpeechTranscriber (macOS 26 and later): on-device, with
/// volatile results that are replaced as more audio arrives, and no per-task time limit (so, unlike
/// `LegacySpeechEngine`, nothing is rotated).
///
/// The tap's buffers are converted to the transcriber's preferred format and queued for the current
/// utterance's analyzer. Each utterance gets its own analyzer: at a commit the queue is switched to a
/// fresh one at once (audio that arrives while it starts up waits in its queue, so nothing is lost) and
/// the old one is cancelled. One analyzer for the whole session would have to split its results at the
/// commit by audio time, and its segments start in the silence before the next words, which cut or
/// garbled those words in testing. With `modelRetention: .lingering` the model stays loaded, so a new
/// analyzer is ready within milliseconds.
@available(macOS 26, *)
@MainActor
final class AnalyzerSpeechEngine: LiveSpeechEngine {
    var onText: ((String) -> Void)?
    var onFailure: ((String) -> Void)?

    private static let log = Logger(subsystem: "app.glide", category: "speech")
    private static let options = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .lingering)

    private let locale: Locale
    private let format: AVAudioFormat
    private let feeder: AnalyzerFeeder
    private weak var sink: SpeechAudioSink?
    private var analyzer: SpeechAnalyzer?
    private var resultsTask: Task<Void, Never>?
    /// Identifies the current utterance's analyzer; results of earlier ones are ignored.
    private var generation = 0
    private var ended = false

    /// Finished text of the current utterance (results the analyzer won't revise).
    private var finalizedText = ""
    /// The latest guess for the audio after that, replaced by every new volatile result.
    private var volatileText = ""

    private init(locale: Locale, format: AVAudioFormat, feeder: AnalyzerFeeder) {
        self.locale = locale
        self.format = format
        self.feeder = feeder
    }

    // MARK: - Setup

    /// An engine for `locale`, or nil when SpeechAnalyzer can't serve it right now: no transcriber for
    /// the language, or its model isn't installed yet. In that case the model starts downloading in the
    /// background (for next time) unless `waitForModel` is set, which waits for the download and throws
    /// a `SpeechListenerError` if it fails.
    static func make(locale: Locale, waitForModel: Bool) async throws -> AnalyzerSpeechEngine? {
        guard SpeechTranscriber.isAvailable,
              let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { return nil }
        let probe = makeTranscriber(locale: supported)

        switch await AssetInventory.status(forModules: [probe]) {
        case .installed:
            break
        case .unsupported:
            return nil
        case .supported, .downloading:
            let install = SpeechModelInstaller.install(for: probe, locale: supported)
            guard waitForModel else { return nil }
            do {
                try await install.value
            } catch {
                let language = Locale.current.localizedString(forIdentifier: supported.identifier) ?? supported.identifier
                throw SpeechListenerError.speechModelUnavailable(language: language, detail: error.localizedDescription)
            }
        @unknown default:
            return nil
        }
        guard !Task.isCancelled else { return nil }

        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [probe]) else { return nil }
        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .unbounded)
        let engine = AnalyzerSpeechEngine(locale: supported, format: format,
                                          feeder: AnalyzerFeeder(format: format, continuation: continuation))
        // The first analyzer is started before listening begins, so a failure falls back to SFSpeechRecognizer.
        let transcriber = makeTranscriber(locale: supported)
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: options)
        try await analyzer.prepareToAnalyze(in: format)
        engine.readResults(of: transcriber, generation: engine.generation)
        do {
            try await analyzer.start(inputSequence: stream)
        } catch {
            engine.end()
            throw error
        }
        engine.analyzer = analyzer
        log.info("SpeechAnalyzer live transcription for \(supported.identifier, privacy: .public)")
        return engine
    }

    /// Volatile results as the audio arrives (fast, then revised), on-device.
    private static func makeTranscriber(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
    }

    private func readResults(of transcriber: SpeechTranscriber, generation: Int) {
        let results = transcriber.results
        resultsTask?.cancel()
        resultsTask = Task { [weak self] in
            do {
                for try await result in results {
                    self?.handle(result, generation: generation)
                }
            } catch {
                guard !Task.isCancelled, self?.generation == generation else { return }
                self?.failIfRunning("Speech recognition stopped: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - LiveSpeechEngine

    func attach(_ sink: SpeechAudioSink) {
        self.sink = sink
        // The feeder converts whatever format the (possibly new) microphone delivers.
        sink.setConsumer(Self.consumer(feeding: feeder))
    }

    func startNextUtterance() {
        guard !ended else { return }
        generation &+= 1
        finalizedText = ""
        volatileText = ""
        // From now on audio queues for the next analyzer; the old one's queue ends here.
        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .unbounded)
        feeder.redirect(to: continuation)
        resultsTask?.cancel()
        resultsTask = nil
        if let old = analyzer {
            analyzer = nil
            Task { await old.cancelAndFinishNow() }
        }

        let generation = self.generation
        let transcriber = Self.makeTranscriber(locale: locale)
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: Self.options)
        self.analyzer = analyzer
        readResults(of: transcriber, generation: generation)
        let format = self.format
        Task { [weak self] in
            do {
                try await analyzer.prepareToAnalyze(in: format)
                try await analyzer.start(inputSequence: stream)
            } catch {
                guard self?.generation == generation else { return }
                self?.failIfRunning("Speech recognition stopped: \(error.localizedDescription)")
            }
        }
    }

    func end() {
        guard !ended else { return }
        ended = true
        sink?.setConsumer(nil)
        feeder.finish()
        resultsTask?.cancel()
        resultsTask = nil
        if let analyzer {
            self.analyzer = nil
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    // MARK: - Results

    private func handle(_ result: SpeechTranscriber.Result, generation: Int) {
        guard !ended, generation == self.generation else { return }
        let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        if result.isFinal {
            finalizedText = Self.join(finalizedText, text)
            volatileText = ""
        } else {
            volatileText = text
        }
        onText?(Self.join(finalizedText, volatileText))
    }

    private func failIfRunning(_ message: String) {
        guard !ended else { return }
        onFailure?(message)
    }

    private static func join(_ first: String, _ second: String) -> String {
        if first.isEmpty { return second }
        if second.isEmpty { return first }
        return first + " " + second
    }

    nonisolated private static func consumer(feeding feeder: AnalyzerFeeder) -> SpeechAudioSink.Consumer {
        { buffer in feeder.consume(buffer) }
    }
}

/// Converts tap buffers to the analyzer's format and queues them, with their time on the current
/// analyzer's audio timeline, for the current analyzer. Called on the tap's thread; `redirect` and
/// `finish` on the main actor.
@available(macOS 26, *)
private final class AnalyzerFeeder: @unchecked Sendable {
    private let lock = NSLock()
    private let converter: StreamingAudioConverter
    private let timescale: CMTimeScale
    // Guarded by `lock`.
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var framesFed: Int64 = 0

    init(format: AVAudioFormat, continuation: AsyncStream<AnalyzerInput>.Continuation) {
        converter = StreamingAudioConverter(outputFormat: format)
        self.continuation = continuation
        timescale = CMTimeScale(format.sampleRate.rounded())
    }

    func consume(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard let continuation, let converted = converter.convert(buffer) else { return }
        let start = CMTime(value: framesFed, timescale: timescale)
        framesFed += Int64(converted.frameLength)
        continuation.yield(AnalyzerInput(buffer: converted, bufferStartTime: start))
    }

    /// Ends the current queue and sends what follows to `next`, on a timeline starting at zero.
    func redirect(to next: AsyncStream<AnalyzerInput>.Continuation) {
        lock.lock()
        let previous = continuation
        continuation = next
        framesFed = 0
        lock.unlock()
        previous?.finish()
    }

    func finish() {
        lock.lock()
        let previous = continuation
        continuation = nil
        lock.unlock()
        previous?.finish()
    }
}

/// Downloads SpeechTranscriber language models, one download per locale at a time.
@available(macOS 26, *)
@MainActor
enum SpeechModelInstaller {
    private static var installs: [String: Task<Void, Error>] = [:]
    private static let log = Logger(subsystem: "app.glide", category: "speech")

    /// The running (or a new) download of `transcriber`'s model.
    static func install(for transcriber: SpeechTranscriber, locale: Locale) -> Task<Void, Error> {
        let key = locale.identifier
        if let running = installs[key] { return running }
        let task = Task<Void, Error> {
            defer { installs[key] = nil }
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                log.info("Downloading the speech model for \(key, privacy: .public)")
                try await request.downloadAndInstall()
            }
        }
        installs[key] = task
        return task
    }
}
#endif
