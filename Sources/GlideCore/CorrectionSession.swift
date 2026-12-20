import Foundation

extension VoiceCorrection {
    /// Use the existing, tool-free Claude Code transport without a standby process.
    @MainActor public func reviewClaude(model: String, override: String) async -> String? {
        guard let path = await ClaudeCLI.resolve(override: override), !Task.isCancelled else { return nil }
        let config = ClaudeLaunchConfig(executablePath: path, model: model, effort: "low",
                                        systemPrompt: Self.prompt, workingDirectory: ClaudeCLI.defaultWorkingDirectory())
        return await reviewOnce(ClaudeSession(configProvider: { config }, prewarmStandby: false))
    }

    /// Single-turn, text-only classification. Never send Glide's agent prompt, history or examples.
    @MainActor public func reviewAPI(_ config: HTTPModelConfig, urlSession: URLSession? = nil) async -> String? {
        var review = config
        review.systemPrompt = Self.prompt
        review.exampleUser = ""
        review.exampleReply = ""
        review.sendsImages = false
        review.disableThinking = true
        review.promptCaching = false
        review.maxTokens = review.backend == .openAI ? 512 : 64
        review.requestTimeout = 10
        let session: ClaudeSessioning = review.backend == .openCode
            ? OpenCodeSession(standalone: true, configProvider: { review })
            : HTTPModelSession(configProvider: { review }, urlSession: urlSession)
        return await reviewOnce(session)
    }

    @MainActor func reviewOnce(_ session: ClaudeSessioning, timeout: Duration = .seconds(12)) async -> String? {
        guard !Task.isCancelled else { return nil }
        let (stream, channel) = AsyncStream<String>.makeStream()
        session.eventHandler = { event in
            guard case .result(let result) = event else { return }
            if !result.isError, result.subtype == "success", result.terminalReason != TurnResult.outputLimitReason,
               let text = result.text { channel.yield(text) }
            channel.finish()
        }
        session.terminationHandler = { _ in channel.finish() }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            channel.finish()
        }
        defer {
            timer.cancel()
            session.eventHandler = nil
            session.terminationHandler = nil
            session.shutdown()
        }
        do { try session.send(text: input, imageJPEG: nil, priority: nil) } catch { return nil }
        for await text in stream { return Task.isCancelled ? nil : selected(text) }
        return nil
    }
}
