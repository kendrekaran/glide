import AppKit
import GlideCore

/// `Glide --bench [haiku,sonnet,opus,fable,<preset>/<model>,…] [--base-url <url>]`: measures real model
/// latency with the exact setup Glide uses (the Claude Code CLI, or the HTTP backend for API models),
/// on a canned screen. Prints a small table and exits. `--base-url` replaces the provider's base URL for
/// every API model in the run (e.g. a self-hosted server).
///
/// Uses a few hundred tokens per model from your Claude plan or API account. With `--frames`, measures
/// change lists and window crops on a canned multi-step task instead (see `FrameBench`).
@MainActor
enum LatencyBench {
    static func run(arguments: [String], settings: AppSettings) async -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)  // stream lines even when stdout is a file (open --stdout)
        let options = DebugOptions(arguments: arguments)
        if let problem = options.problem {
            print(problem)
            return 2
        }
        var models = [options.modelID ?? settings.model]
        if let list = DebugOptions.value(after: "--bench", in: arguments) {
            models = list.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        if arguments.contains("--frames") {
            return await FrameBench.run(arguments: arguments, models: models, options: options, settings: settings)
        }
        let needsCLI = models.contains { ModelChoice.apiPreset(for: $0) == nil && !$0.contains("/") }
        _ = await ClaudeCLI.status(override: settings.claudePath) // finds the CLI off the main thread
        let base = ClaudeCLI.makeLaunchConfig(settings: settings.agentSettings)
        if needsCLI, base == nil {
            print("Claude Code CLI not found. Install Claude Code, then run claude in Terminal once to sign in.")
            return 1
        }
        print("Glide latency bench" + (needsCLI ? base.map { ": \($0.executablePath)" } ?? "" : ""))
        print("Each model gets a fresh, pre-warmed session (idle \(Int(warmIdleSeconds)) s, as in the app), then \(tasks.count) instructions.")
        let width = min(max(9, models.map(\.count).max() ?? 0), 40)
        print("model".padding(toLength: width, withPad: " ", startingAt: 0) + " turn  first token  first command  turn total  commands")
        var failed = false
        for model in models {
            let result: Outcome
            let api = DebugOptions.apiConfig(for: model, baseURL: options.baseURL, settings: settings)
            if let problem = api.problem {
                result = .failure(problem)
            } else if let config = api.config {
                print("# \(model): \(config.providerName) at \(config.baseURL.absoluteString), screenshots \(config.sendsImages ? "on" : "off")")
                result = await measure { makeAPISession(config) }
            } else if var config = base {
                config.model = model
                let launch = config
                result = await measure { ClaudeSession(configProvider: { launch }, prewarmStandby: false) }
            } else {
                result = .failure("Claude Code CLI not found")
            }
            switch result {
            case let .success(rows):
                for (i, row) in rows.enumerated() {
                    let name = (i == 0 ? model : "").padding(toLength: width, withPad: " ", startingAt: 0)
                    print("\(name) \(String(i + 1).leftPad(4))  \(fmt(row.firstTokenMs).leftPad(11))  \(fmt(row.firstCommandMs).leftPad(13))  \(fmt(row.turnMs).leftPad(10))  \(row.commands.joined(separator: " | "))")
                }
            case let .failure(message):
                failed = true
                print("\(model): \(message)")
            }
        }
        return failed ? 1 : 0
    }

    /// The app spawns Claude Code long before the first instruction; the CLI only finishes starting
    /// (and emits system/init) once the first message arrives, so the bench idles like the app does.
    private static let warmIdleSeconds: Double = 3
    private static let turnTimeoutSeconds: UInt64 = 60

    private struct Row {
        var firstTokenMs: Int?
        var firstCommandMs: Int?
        var turnMs: Int?
        var commands: [String]
    }

    private enum Outcome {
        case success([Row])
        case failure(String)
    }

    private static let screen = """
    <screen time="12:00:00">
    app: Safari  window: "Start Page"
    canvas: 1280x800  cursor: 640,400
    menu: #1 Safari  #2 File  #3 Edit  #4 View  #5 History  #6 Bookmarks  #7 Window  #8 Help
    elements:
    #9 button "Back" @22,60 (disabled)
    #10 button "Forward" @50,60 (disabled)
    #11 field "Smart Search Field" @640,60 520x28 (focused)
    #12 button "New Tab" @1250,60
    #13 heading "Favorites" @200,180
    #14 link "Apple" @180,240
    #15 link "Wikipedia" @300,240
    running apps: Safari, Finder, Notes, Mail
    </screen>
    """

    private static let tasks = [
        "search the web for the weather in Paris",
        "open Wikipedia",
        "open a new tab",
    ]

    private static func measure(makeSession: () -> ClaudeSessioning) async -> Outcome {
        let session = makeSession()
        defer { session.shutdown() }

        var rows: [Row] = []
        var current: Row?
        var notice: String?
        var sentAt = DispatchTime.now()
        var parser = StreamingActionParser()
        var resultContinuation: CheckedContinuation<TurnResult?, Never>?

        func ms(since t: DispatchTime) -> Int { Int((DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1_000_000) }

        func take(_ results: [ParseResult]) {
            for r in results {
                switch r {
                case let .action(a):
                    if current?.firstCommandMs == nil { current?.firstCommandMs = ms(since: sentAt) }
                    current?.commands.append(a.shortDescription)
                case let .prose(text):
                    current?.commands.append("(prose) \(text.prefix(60))")
                case let .invalid(line, reason):
                    current?.commands.append("(invalid: \(reason)) \(line.prefix(60))")
                }
            }
        }

        session.eventHandler = { event in
            switch event {
            case let .assistant(text, synthetic):
                if synthetic, !text.isEmpty { notice = text }
            case .messageStart:
                parser.reset()
            case let .textDelta(t):
                if current?.firstTokenMs == nil { current?.firstTokenMs = ms(since: sentAt) }
                take(parser.feed(t))
            case .messageStop:
                take(parser.finish())
            case let .result(r):
                take(parser.finish())
                current?.turnMs = ms(since: sentAt)
                resultContinuation?.resume(returning: r)
                resultContinuation = nil
            default:
                break
            }
        }
        session.terminationHandler = { message in
            resultContinuation?.resume(returning: TurnResult(isError: true, subtype: "exited", text: message ?? "the model session ended"))
            resultContinuation = nil
        }

        do {
            try session.start()
        } catch {
            return .failure("could not start the session: \(error.localizedDescription)")
        }
        try? await Task.sleep(nanoseconds: UInt64(warmIdleSeconds * 1_000_000_000))
        for task in tasks {
            current = Row(commands: [])
            notice = nil
            sentAt = DispatchTime.now()
            do {
                try session.send(text: TurnMessage.task(task, observation: screen), imageJPEG: nil, priority: nil)
            } catch {
                return .failure("send failed: \(error.localizedDescription)")
            }
            let timeout = Task { @MainActor in
                try? await Task.sleep(nanoseconds: turnTimeoutSeconds * 1_000_000_000)
                guard !Task.isCancelled else { return }
                resultContinuation?.resume(returning: TurnResult(isError: true, subtype: "timeout",
                                                                 text: "no reply within \(turnTimeoutSeconds) s"))
                resultContinuation = nil
            }
            let result = await withCheckedContinuation { resultContinuation = $0 }
            timeout.cancel()
            if let notice, current?.commands.isEmpty ?? true {
                let lower = notice.lowercased()
                let auth = lower.contains("login") || lower.contains("log in") || lower.contains("sign in") || lower.contains("auth")
                return .failure(notice + (auth ? " (Claude Code can't use its sign-in from here: run claude in Terminal and sign in)" : ""))
            }
            if let result, result.isError {
                let hint = result.looksLikeAuthError ? " (Claude rejected the sign-in: run claude in Terminal and sign in again)" : ""
                return .failure((result.text ?? "error") + hint)
            }
            if let row = current { rows.append(row) }
        }
        return .success(rows)
    }

    private static func fmt(_ ms: Int?) -> String {
        guard let ms else { return "—" }
        return ms >= 1000 ? String(format: "%.2f s", Double(ms) / 1000) : "\(ms) ms"
    }
}

private extension String {
    func leftPad(_ width: Int) -> String {
        count >= width ? self : String(repeating: " ", count: width - count) + self
    }
}
