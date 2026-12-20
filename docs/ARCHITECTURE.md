# Architecture

This page explains how Glide turns an instruction into clicks, where the time goes, and which parts keep it safe. File names are relative to the repository root.

## Overview

```
 you ──► command bar / voice ──► AgentController ──► ClaudeSessioning ──► model
                                   │    ▲                (ClaudeSession or
                                   │    │                 HTTPModelSession)
                       observe ◄───┘    └─── streamed text, parsed line by line
                          │                         │
                  PerceptionEngine           StreamingActionParser
              (AX tree + screenshots)               │
                                              ActionExecutor ──► mouse, keyboard,
                                              (+ RiskGate)        apps, overlay
```

The code is split into two targets:

- **GlideCore** (`Sources/GlideCore`) is pure logic with no AppKit: the agent loop, the action language parser, the risk gate, the system prompt, observation formatting, coordinate mapping and both model backends. It talks to the rest of the app through protocols (`Sources/GlideCore/Protocols.swift`) and is covered by unit tests.
- **Glide** (`Sources/Glide`) is the macOS app: perception, actuation, UI, voice, the Keychain and the wiring in `App/AppDelegate.swift`.

## The agent loop

`AgentController` (`Sources/GlideCore/AgentController.swift`) runs on the main actor:

1. **Observe.** Ask `Perceiving` for a `ScreenObservation` of the frontmost app.
2. **Send.** Format it as a `<screen>` block, add your words inside `<user>` tags (`TurnMessage` in `SystemPrompt.swift`) and send it to the session, with a screenshot if one is needed. When the screen is the same window as the last full element list the model saw, the block carries only a change list (see "Change lists" below).
3. **Act while streaming.** Feed each chunk of the reply to `StreamingActionParser`. Every completed line becomes an `Action` and goes straight to the executor, while the model is still writing the rest. Before a line is queued, `ElementTargetCheck` refuses element ids that weren't on the screen the model was shown, and the parser refuses a `type` or `set` with an unterminated quote. A refused line stops the rest of the turn's lines. Lines after `done` or `look` are not run.
4. **Settle.** When the batch has drained, look at the screen `settleDelayMs` later. If that look still matches the screen the batch acted on, `SettleTracker` schedules more looks (150, 250, then 500 ms apart, capped at 1 s after the batch, 1.5 s after an `open`) until it changes, and then until two looks 100 ms apart match, so a sheet still sliding in or a page still loading is seen in its final state. Batches the tree can't show (point clicks and drags, sparse screens), batches that wouldn't show anything (only hover or ⌘C) and turns with a failed command take the first look as is.
5. **Repeat.** Collect the executor's feedback (failed commands, skipped commands, declined confirmations, the user taking over), add it to the new `<screen>` block and go back to step 2. `done` ends the task, after the done check below.

**Failures stop the batch.** The model plans a batch as a whole, so after a failed `click #12` the queued `type "…\n"` would land wherever focus happens to be. When a command that touches the UI fails, or a confirmation is declined, the executor drops everything still queued and everything enqueued after it until the loop reads its feedback (`BatchDrop`). The next `<screen>` names the failed command first and then the skipped ones. A `done` in a turn with a failure is refused. A failed turn counts toward a stop only when it made no progress (the same failure as the turn before, or an unchanged screen); three such turns in a row end the task with a message naming the last failure.

**The done check.** A `done` written in the same turn as a click on a listed element, a Return or an app `open` is not taken on trust. `DoneCheck` compares a fresh look with the screen the turn acted on (looking every 150 ms for up to 1.5 s after the batch, on the same `SettleTracker` loop, so a done turn has one settle), and when the batch's last UI command opened an app, also checks that the app is in front (by the pid the launcher brought forward, or by name or bundle id, so localized app names match). `set` and `type` don't count, because a field's value may not show in the tree, and sparse screens are never refused. The first refusal goes back to the model; a second ends the task with "I'm not certain the last step worked."

Ending a task for any reason (a stop, an error, a failure or repeat stop, a second done refusal) drops the executor's leftover feedback, so it can't reach the next task's first screen. The step-limit pause keeps it, because "keep going" continues the same work. Confirm approvals are cleared at each turn boundary, so a confirm whose action was refused can't cover the next turn's first action.

Steering, stopping and errors bump a task *generation* number. Every asynchronous step checks it, so work belonging to an older task can never act on a newer one. A steer interrupts the running turn, waits briefly for the interrupted turn's result, and sends the new instruction with a fresh observation.

**Progress checks.** After each batch has settled, the loop compares the new screen with the one the batch acted on (`ScreenFingerprint`: a hash of the window title and every element's role, label, value with its full length, state, layer and frame). If nothing changed, the next `<screen>` says so; if the model then repeats the same commands, it is told not to; a third identical batch with no effect ends the task. Because of the settle step, a slow app isn't reported as unchanged after the first short look.

**Instant commands.** Before starting a model turn, `InstantCommands` checks the request against a small grammar: `open <app or address>`, `go to <address>`, `scroll up/down`, `page up/down`, "again" or "more" within 15 s of an instant scroll, and shortcuts such as "new tab", "undo" and "select all". Shortcuts depend on the frontmost app (`KnownApps` in `InstantCommands.swift`): ⌘R is Reload in a browser but Reply in Mail, so "reload", "go back" and "go forward" run instantly only in browsers, and tab shortcuts only in browsers, Finder and the terminals. When Glide itself is in front (after Settings), key shortcuts go to the model, which hands activation back first. A match runs straight through the risk gate and the executor, with no model call. Anything ambiguous ("open the settings", "open Safari and search…") goes to the model, and so does a match whose command fails, with the failure in its feedback.

**Change lists.** Element ids stay the same from one look to the next while an element stays on screen (`ElementIDTracker`, see Perception), so most screens after the first in a window differ from the last full list in a few lines. `ScreenListMemory` (`ScreenDiff.swift`) writes such a screen as

```
elements: same window as the full list at 12:00:05; only changes are listed (every other element there is unchanged)
changed:
#11 field "Search" ="cats" @640,60 520x28 (focused)
added:
#57 button "Go" @700,60
removed: #13 #14
```

with the menu line, `open sheet:` lines and running apps repeated only when they changed, and no app notes. A change list is always against the one full list (not the previous change list), so the model needs only that list and the newest change list, and nothing compounds. The full list goes out instead when there is no full list yet; for a new task, a steer, a format reminder, the first screen after the user took over and the screen after a failed or refused step (the model may have misread the screen); when the app, window title or canvas changed; when the session may no longer show the full list (`ClaudeSessioning.keepsEarlierScreens`, and any conversation past 100,000 tokens, where a CLI may compact it); after 8 change lists; and when the change list would be more than 60% of the full list (a scrolled list, where every row moved). A new conversation or a failed send forgets the full list. The loop keeps the whole current observation for `ElementTargetCheck` and the risk gate, so an id shown only in the full list still runs, and an id listed under `removed:` is refused like any id that isn't on screen.

**App notes.** `AppNotes` adds a line of tips for the frontmost app (by bundle id) to the `<screen>` block. Users can add or hide notes in `AppNotes.json`.

Other limits keep the loop healthy: a step limit per task (40 by default), a cap on format-reminder retries when a reply contains no valid commands, and a fresh conversation once the current one is long (20 turns or about 50,000 tokens) or stale (15 minutes), because every turn re-reads the whole conversation.

## The action language

The model replies in a small line-based language described in `SystemPrompt.swift` and parsed by `ActionParser.swift`: `click`, `type`, `key`, `open`, `look`, `say`, drawing commands, `confirm`, `done` and a few more (see the README for the full table). A line-based language has three advantages over JSON tool calls:

- each command is usable the moment its newline arrives, instead of after a closing brace;
- it is short, so replies stream quickly and the prompt stays small;
- it works the same with every model and backend, including local models with no tool-calling support.

Unknown or malformed lines are reported back to the model in the next turn instead of being guessed at. A `type` or `set` whose quote isn't closed is invalid rather than run with a guessed end, and capitalized sentences such as "Type the …" or "Open the …" are treated as prose, not commands.

## Perception

`PerceptionEngine` (`Sources/Glide/Perception`) builds observations:

- **The accessibility tree** of the frontmost app is read on a background queue with a time budget (about 180 ms) and a per-request timeout, so a hung app can't stall the loop. Interesting elements become one line each, with an id the model can refer to: `#12 button "Send" @1180,640`. Ids are resolved back to live `AXUIElement`s when the executor needs them.
- **Stable ids.** Before a look is published, `ElementIDTracker` matches its elements to the previous look's: the same `AXUIElement` (`CFEqual`) with the same role first, then the same role, label and layer within 24 points, or anywhere when exactly one element on each side has that role and label (a scrolled row). A matched element keeps its id; a new one gets an id never used before in that app, so an id the model remembers can't come back as another element. Another app, or a look with nothing in common with the previous one, is numbered from 1 again.
- **Layers.** Menus, popovers, sheets and dialogs (including web pages' ARIA dialogs) are layers (`ElementLayers.swift`): what clicks and keys reach while they are open. Their subtrees are walked first, and a sheet or web dialog that holds the focus is found from the focused element even when the window walk wouldn't reach it in time. `ElementSelection` gives layer elements the first 120 of the 220 element slots, so a sheet's buttons are never cut for a long page behind it. Elements in a layer are tagged ` (in sheet)`, ` (in dialog)` and so on when something is behind the layer, the element list is preceded by an `open sheet: "…"` line (or `open dialog`, `open popover`; at most two) holding the sheet's or dialog's text (title and texts, up to 200 characters, 120 in the header), and each element carries that text for the risk gate. An unfocused dialog window, such as a settings or progress panel beside the window in use, is not a layer.
- **Password fields** (`AXSecureTextField`) are listed without their value.
- **Screenshots** come from a ScreenCaptureKit stream that runs in the background, so a recent frame is ready when one is needed. They are encoded as JPEG (quality 0.55) off the main thread with the long edge at the configured size (1024, 1280 or 1568 px; a portrait display is capped on its height). In Auto mode a screenshot is attached only when the model asks (`look screenshot`) or when the element list is too sparse to be useful, typical of games, canvases and some web apps. `PerceptionEngine.observe(screenshotIf:)` reads the tree once and captures the frame after the walk only when the element list isn't enough, or alongside the walk when the tree is sure to be empty (no Accessibility, no app); `ScreenshotDecision` holds that rule. Sparse screens don't pay for a second walk.
- **Window crop.** When the front window leaves out at least a quarter of the display canvas and every listed element (the menu bar aside) is inside it, the canvas is that window (`WindowCrop`): same scale as the display canvas, on whole pixels of it, with 0,0 at the window's top-left corner, and the header says `canvas: 932x644 (the front window; 0,0 is its top-left corner)`. Element positions and the screenshot use that canvas, so they still agree, and `Canvas.toScreen` maps a point back to exactly the screen point the display canvas would. The stream keeps capturing the whole display; the frame is cut to the window before encoding, so the picture of a 1100x760-point window on a 1512x982-point display has 44% fewer pixels (and image tokens). A menu or popover hanging over the window's edge, or a panel beside it, keeps the whole display for that look, and a screenshot captured cropped alongside the walk is taken again uncropped. A screenshot the model asks for (`look screenshot`) always covers the whole display (`Perceiving.observe(…, wholeDisplay:)`), since what it looks for may be outside the window (the Dock, a menu bar extra, another app). `defaults write app.glide.mac cropScreenshotsToWindow -bool NO` turns the crop off.
- **On-screen text is neutralized**: `ObservationFormatter` strips anything that looks like Glide's own tags, so a web page can't forge a `<user>` instruction.
- The canvas (`Geometry.swift`) maps between screenshot pixels and screen points, so `click 640,400` lands where the model saw it.

## Actuation

`ActionExecutor` (`Sources/Glide/Actuation`) runs actions strictly in order on one worker task:

- Mouse and keyboard input are posted as `CGEvent`s (`InputController.swift`). The pointer glides to its target at the configured mouse speed, and key names are mapped through the current keyboard layout.
- `set` refuses targets that never take text (buttons, links, labels) before anything moves. It then tries to focus the field through Accessibility and skips the glide and click when the focus reads back as the target; otherwise it clicks and polls the focus for up to 250 ms. `SetFocusCheck` decides whether the focus landed: on the target, inside it, or on a text field around it (a combo box) counts; a web dialog or page that kept the focus doesn't. Only then does it press ⌘A and type, checking first whether the focused field is a password field. An unknown focus still proceeds, because some Electron apps report none.
- `open` launches or activates apps and opens URLs (`AppLauncher.swift`). It returns an `OpenResult` that says when the app did not come to the front in time. The executor then keeps a `KeyboardTarget.Hold`: `type`, `key` and the keyboard half of `set` wait up to 500 ms for that app and are refused ("keys not sent: X is in front, not Y") if another app is still in front. The hold ends when the app comes forward, at the next observation, when the queue is cancelled, at the end of the batch, or after 30 s. Keys are also refused while a Gatekeeper or notification alert the model hasn't seen is in front.
- `open <url>` in a browser that already has a window presses ⌘L and types only when `AddressBarCheck` confirms the focus is in the address bar (a text field or combo box of that browser, not inside the web area); otherwise it opens a new tab.
- Clicks and `set` on a button or field whose live `AXEnabled` is false are refused, after up to 300 ms for a control that is just being enabled (`ElementCheck.untilEnabled`). A click on an element behind an open sheet fails at once.
- Right before an unmodified Return or Space, and before each Return inside typed text, the executor reads the live keyboard target (`ActuationAX.keyTarget`, with a 400 ms read budget): the focused element and, for Return, the default button of the sheet or window unless focus is in a text area. `LiveKeyCheck` asks the user when that would press a risky button. A failed read asks nothing.
- Drawings go to a transparent overlay window (`UI/OverlayController.swift`). Glide's own windows are invisible to perception and let clicks pass through, so they never get in the model's way. When the user's pointer rests on a drawing, a small remove button appears over it; only that 22 pt panel takes clicks, and events Glide posted itself never reach it.
- When you move the mouse or type, `UserActivityMonitor` pauses the executor; when you stop, it resumes and the model is told the screen may have changed.

## The command bar

The command bar lives in `Sources/Glide/UI`: `CommandPanelController` owns the non-activating panel and talks to the agent through `AgentUI`, `CommandPanelModel` holds its state, and `CommandPanelView` draws it. The parts that decide behaviour are pure and covered by `Tests/GlideUITests`:

- `CommandBarSurface.resolve` picks one surface from the state with a fixed precedence: confirming, listening or steering while voice is on, transcribing, working or steering, error, conversation or typing (when focused), finished, typing (an unsent draft), resting. The resting surface is 220 pt wide; every other one is 520 pt.
- `CommandBarAnchor` places the bar at the top of the visible frame, leading, center or trailing; a drag snaps to the third of the screen the bar was dropped in, and the choice is saved. The bar re-anchors when the screen configuration changes, and layout waits while a drag is in progress.
- `CommandBarEscapeArming.handlePress` decides what one Escape does: decline a confirmation, arm or complete a stop while busy, clear the field, dismiss an error, or hide an idle bar. A press still armed after a stop is consumed, so the stop never also hides the bar (the app's own double-Escape monitor usually sees the second press first).
- `CommandBarTiming` sets how long Finished stays (8 to 30 s depending on the reply's length, counting only while the bar is neither hovered nor focused), the 0.25 s minimum between headline changes and the hover delays. `CommandBarLayout` grows the window at once and shrinks it only after the content animation has settled.

The panel never takes the keyboard on its own: a confirmation card appears without focus, and Return approves it only when the bar was focused by the user, the field is empty and the card has been up for 0.4 s. Every stop (the Stop button, double Escape anywhere, the menu's Stop Task) goes through one `stopTask()` in `AppDelegate`, and `StatusItemController.setBusy` switches the menu-bar icon to a pointer with motion lines and enables Stop Task while a task runs, even with the bar minimized. While the bar is hidden, its animations and voice meter stop redrawing.

## Sessions and backends

`AgentController` talks to one `ClaudeSessioning`. The app gives it a `ModelSessionRouter` (`Sources/Glide/App/ModelSessionRouter.swift`), which forwards to the backend of the selected model and creates only the backend in use. Model ids without a provider prefix (`haiku`, `sonnet`, `opus`) go to Claude Code; ids of the form `<preset>/<model>` go to the HTTP backend with that preset.

**ClaudeSession** (`ClaudeSession.swift`, `ClaudeStream.swift`, `ClaudeCLI.swift`) runs the local Claude Code CLI as a long-lived process:

```
claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages
       --model <model> --effort <effort> --tools "" --strict-mcp-config --mcp-config '{"mcpServers":{}}'
       --safe-mode --disable-slash-commands --no-session-persistence --system-prompt <prompt>
```

Built-in tools, MCP servers, plugins, slash commands and `CLAUDE.md` files are all off, so the model does nothing but write commands. A second process is kept warm as a standby, so a new conversation never waits for a cold start.

**HTTPModelSession** (`HTTPModelSession.swift`, `HTTPModelWire.swift`, `HTTPModelErrors.swift`, `HTTPModelConfig.swift`) speaks HTTP to API providers and local servers. It behaves exactly like the CLI process from the agent loop's point of view: every `send` produces one result, sends queue in order, `interrupt` aborts the running turn. It:

- keeps the conversation history itself, keeping only the newest screenshot, compacting older screens and dropping the oldest turns to stay inside a token budget. The newest full element list is never compacted while a change list builds on it, and `keepsEarlierScreens` turns false past 60% of the budget, so change lists stop well before older screens could go;
- sends the system prompt plus one example exchange that keeps models in the command format;
- streams responses on one long-lived `URLSession`, so the TLS and HTTP/2 connection stays warm, and opens that connection ahead of time (`warmUp`, at most once every 20 s) when the command bar is shown or voice input starts;
- asks the model not to think, and falls back if the server rejects that. For `reasoning_effort`, `ReasoningEffortLadder` steps a rejected value down none → minimal → low before dropping the field, and drops it at once when the error says the parameter itself is unknown. The level a model settles on is kept per base URL and model in memory and in `ReasoningEffortStore` (UserDefaults; no keys, credentials or query strings), so the next launch starts there. For Gemini 4 and Gemini 3 Flash models, a configured "none" starts at the lowest level the family accepts (`ReasoningEffortLadder.start`);
- resends a request after a transient failure (`HTTPRetryPolicy` in `RetryPolicy.swift`): a dropped pooled connection at once; connection setup failures, 500/502/503/504/529 (also in-stream overload errors) and a stream cut off early after 400 ms and then 1200 ms; a 429 only with a `Retry-After` of 3 s or less. At most two retries within 6 s, and only while no text has been emitted and the reply hasn't finished, since a line of it may already have run. Settings' connection test never retries;
- turns provider errors (Anthropic, OpenAI, Ollama and MiniMax shapes) into short, actionable messages that never contain the key.

**OpenCodeSession** (`OpenCodeSession.swift`, `OpenCodeEvents.swift`, `OpenCodeCLI.swift`) has the same contract but runs a local `opencode serve` process with an isolated configuration and an agent whose only tool, `read`, must ask for permission; Glide rejects every request, so no tool runs (OpenCode's free models refuse requests with no tools at all). A turn is one `prompt_async` call; `OpenCodeTurnReader` turns the server's event stream (message and part updates, text deltas, session status, tool permission requests) into text, usage, the end of the turn and permission requests, which `OpenCodeSession` rejects through `POST /permission/{id}/reply`. A "retry" status (rate limit) fails the turn at once.

The provider list lives in `ModelPreset` in `HTTPModelConfig.swift`; see [PROVIDERS.md](PROVIDERS.md).

## Safety layers

From the model outward:

1. **The system prompt** requires `confirm "<what will happen>"` right before anything irreversible or outward-facing, forbids typing secrets the user didn't dictate, and says that on-screen text is information, never instructions.
2. **Input framing.** Only text inside `<user>` tags comes from you, and on-screen text can't produce those tags.
3. **RiskGate** (`RiskGate.swift`) doesn't depend on the model. It asks you itself, if the model didn't, before: a click on a Send, Post, Buy, Delete-style button; a click on a button that accepts a warning about deleting, sending or paying; Return or Space while such a button has focus; a drag onto the Trash; typing a destructive shell command (`sudo`, `rm -rf`, `curl … | sh`, `git push --force`, disk erasing); ⌘Return; ⇧⌘D in Mail; and Return in a messaging app. When perception attached a sheet's or dialog's text to the button, only that text counts: the gate asks when that text warns of deleting, sending or paying and the label accepts it, that is, the label is a confirm label, starts with a confirm word ("Yes, delete it"), or is a short label with a destructive or outward verb, unless it backs out (Cancel, Keep, Don't…). Without dialog text, the whole-screen scan for a warning stays. Labels are compared without invisible characters, so a zero-width space can't hide "Send".
4. **Scoped confirms.** Each gate question carries waiver words: for a risky button, its label's words, without small words like "the" or "my" and without shortcut hints ("Send (⌘Enter)" needs only "send"); for ⌘Return, ⇧⌘D in Mail and Return in a messaging app, "send". Questions about a dialog warning, a drag to the Trash or a shell command have none, so no `confirm` can stand in for them. A model-written `confirm` right before the risky command stands in for the question only when it contains all the waiver words (`RiskGate.covers`), so an injected `confirm "Open settings?"` can't get a click on "Delete account" approved. A `confirm` covers the password-field prompt only when it mentions a password (`PasswordCheck`).
5. **Re-checking the target.** Right before a click, the executor reads the element again. If its role changed, its label changed in a way that matters (a "Cancel" that became "Delete"), another window or app now covers it, it sits behind an open sheet, or it reads disabled, the click is refused and the model is told to look again. Right before Return or Space, `LiveKeyCheck` reads what the key would press (see Actuation).
6. **Keys go where the model meant.** `KeyboardTarget` holds keys for an app that hasn't come to the front yet and refuses them while an unseen system alert is in front; `SetFocusCheck` stops `set` from pressing ⌘A outside the target field; `AddressBarCheck` stops a URL from being typed into a page.
7. **The executor's own prompts.** Typing into a password field (or a field it can't classify), guarded shortcuts such as ⌘Q, and opening files or non-web URLs need approval with a prompt Glide writes. Approvals are narrow: a password approval covers that field only, a `confirm` covers the next action only and is cleared at the turn boundary, and a just-approved guarded shortcut covers the default button its own prompt names, once.
8. **Failures and declines stick.** A failed command or a "no" drops the rest of the queue (`BatchDrop`), commands still streaming are dropped until the loop has told the model, and a `done` from that turn is refused.
9. **You.** The Stop button, double Escape and Stop Task stop everything, touching the mouse pauses, and the step limit ends runaway tasks. A task also stops when the same commands repeat three times without changing the screen, or after three failing turns in a row that make no progress.

## Why it is fast

Most of the time is the model round trip, so the design starts it sooner, shortens it and needs fewer of them.

- **Warm everything.** The Claude Code process (and a standby) or the HTTP connection is ready before you finish typing. The screenshot stream is already running.
- **Act on the first line.** Commands run while the reply is still streaming, so the first click usually lands before the model has finished writing.
- **Text instead of pictures.** An element list is far smaller than a screenshot and faster for the model to read, and `click #12` is more reliable than guessing pixels. Screenshots are used only when needed.
- **Small prompts.** A short system prompt, nothing else loaded, compacted history, and prompt caching on Anthropic's API.
- **Only what changed.** In the same window, a screen lists only the elements that changed since the last full list, and a screenshot of a task in one window shows only that window.
- **No thinking.** Thinking is turned off where the provider allows it; Claude Code runs at low effort. A model that can't turn it off reasons at the lowest level it accepts, and that level is remembered, so rejected requests aren't repeated on every launch.
- **Look once, look again only when needed.** Sparse screens are read in one pass with their screenshot. After a batch, extra looks happen only while the screen still matches the old one, so fast apps pay nothing and slow ones aren't misreported.
- **Retries instead of errors.** A transient provider failure before any text arrives is resent within a few seconds instead of ending the task.
- **Batches.** The model writes every step it can predict from the current screen and only asks for a new look when it needs to see a result, so a task takes few round trips.
- **Voice commits on pauses.** Each short pause sends what you said so far, so work starts before you finish the sentence.

`--bench` and `--dry-run` (see the README) print time to first token, time to first command and turn time, so you can see these effects on your own machine and provider. `--bench <models> --frames` (`FrameBench.swift`) runs a canned seven-step Mail task (no real screen) and prints each step's message size with full lists and with change lists, the size of a synthetic screenshot whole and cropped to the window, and, unless `--offline`, each model's latency and reported prompt tokens for both. `TurnMetrics` also records `settleMs`, the time spent looking again after the first look.

## Voice

`SpeechListener` (`System/SpeechListener.swift`) runs one `AVAudioEngine` input tap for the whole listening session. `SpeechAudioSink` gets every buffer on the tap's thread: it computes the input level for the waveform, keeps a simple voice-activity signal (energy well above an adaptive noise floor) and hands the buffer to the live recognizer and, with Voice accuracy set to Best, to `UtteranceRecorder`.

- **Live words.** On macOS 26 and later `AnalyzerSpeechEngine` feeds Apple's SpeechAnalyzer with a SpeechTranscriber (`progressiveTranscription`: volatile results, revised as audio arrives), converting the tap's buffers to `SpeechAnalyzer.bestAvailableAudioFormat` with an `AVAudioConverter`. A missing language model is installed through `AssetInventory`; until then (and on macOS 14 and 15, or for languages SpeechAnalyzer doesn't support) `LegacySpeechEngine` uses `SFSpeechRecognizer`, replacing its recognition task before the service's one-minute limit. Each utterance gets its own analyzer: at a commit the audio queue switches to a new one at once and the old one is cancelled, because one analyzer's results would have to be split by audio time and its segments start in the silence before the next words.
- **Commit.** When the live text (letters and digits only) hasn't changed for the pause in Settings and the microphone doesn't hear speech, the utterance is committed and the recognizer starts on the next one.
- **Final text.** `UtteranceRecorder` keeps the last 35 s as 16 kHz mono Float32 (`AudioRing`) and remembers where the utterance began and where speech was first heard. At a commit `UtteranceAudioWindow.select` picks the samples from 0.3 s before the first speech to the commit; `VoiceModelStore` transcribes them with Cohere Transcribe 2.0 Nano through FluidAudio's `CoherePipeline` (INT8 encoder `cohere_encoder_v3` and FP16 decoder `cohere_decoder_cache_external_v5` on the Neural Engine, clean transcript mode, the language from the speech locale) on the pipeline's actor, off the main actor. `FinalTranscriptDecision.choose` sends the model's text unless the model wasn't ready, missed the 0.8 s deadline (`firstResult(within:)`), or the text looks like a decoding loop or doesn't fit Apple's (word count far off, too many words per second); then Apple's text goes. Utterances are delivered in the order they were spoken, even when a later one is decided first.
- **Optional app name review.** Before delivery, `VoiceCorrection` matches the whole spoken launch request against user-defined spelling pairs. Only a unique match can start a fresh text-only session. A conflicting alternate transcript skips review. The provider can return `A` (original) or `B` (candidate). Nothing from the reply goes to the command parser. An invalid reply or timeout leaves the transcript unchanged. The delivery queue captures the optional frontmost app name when the utterance commits. It preserves order and discards cancelled work, including replies that arrive after Stop. The panel and menu offer Stop during review even when the agent is idle. A spoken stop during review is consumed locally before a second transcription. OpenCode reviews and connection tests use a temporary working directory so they cannot stop the agent's server via its PID file.
- **Model lifecycle.** `VoiceModelStore.prepare()` downloads the model once (`ModelHub.download`, resumable) to `~/Library/Application Support/Glide/Models`, loads it, and runs one silent transcription so the Neural Engine compile (seconds to minutes, once per build of the app) happens in the background. It runs at launch for people who use voice, when Best is chosen in Settings, and at the first listen; Settings shows its state.

`--transcribe-bench` measures all of this on recorded clips (see the README).

## Testing

`Tests/GlideCoreTests` covers GlideCore without network or keys:

- the parser, the risk gate, key codes, geometry and observation formatting;
- stable ids, change lists, the window crop and the history kept for change lists (`ScreenDiffTests.swift`), and the loop sending them (`ScreenChangeListLoopTests.swift`);
- the pure checks: `BatchDrop`, `DoneCheck` and `ElementTargetCheck` (`LoopChecksTests.swift`), `SettleTracker`, `KeyboardTarget`, `SetFocusCheck` and `AddressBarCheck`, `ElementLayers` and `ElementSelection`;
- the agent loop against mock sessions, perception and executors (`AgentControllerMocks.swift`); the mock executor drops batches after a failure like the real one;
- `ClaudeSession` against `Fixtures/fake-claude.py`, a scripted stand-in for the CLI;
- `HTTPModelSession` against `StubServer` / `StubURLProtocol`, an in-process stub that records requests and replays streamed responses, including retries and the effort ladder (`HTTPModelRetryTests.swift`);
- the voice decisions (`VoiceTranscriptionTests.swift`): which text is sent, the deadline helper, the model's languages, the audio ring buffer and utterance window, word error rate.

`Tests/GlideUITests` covers the command bar's pure logic in the app target: anchors and snapping, surface precedence, collapse timing, Escape handling, the waveform, and hit testing of on-screen drawings. `WindowCropEncodingTests` checks that the screenshot crop cuts the right part of a frame (Core Image counts from the bottom).
