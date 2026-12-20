import SwiftUI
import GlideCore

/// Uses the provider's saved credentials and endpoint, but never its action model or agent prompt.
struct CorrectionSection: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject private var keys = APIKeyStore.shared
    @StateObject private var provider = UIProviderSetupState()
    @State private var sample = "Open fig ma"
    @State private var result = ""
    @State private var test: Task<Void, Never>?

    private var options: CorrectionSettings { settings.correction }

    var body: some View {
        Section {
            Toggle("Check app names with a separate model", isOn: $settings.correction.enabled)
            if settings.correction.enabled {
                providerRows
                if !options.providerID.isEmpty {
                    promptRows
                    testRows
                }
            }
        } header: {
            Text("App names in voice commands")
        } footer: {
            if settings.correction.enabled {
                Text("For each match or test, the provider receives both phrases, review instructions and any context selected above. No audio, screenshots or chat history. Charges may apply. If review fails, Glide uses the original words.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { resetProvider() }
        .onChange(of: options.providerID) { _, _ in resetProvider() }
        .onChange(of: options) { _, _ in clearTest() }
        .onChange(of: sample) { _, _ in clearTest() }
        .onChange(of: settings.providerBaseURLs) { _, _ in clearTest() }
        .onChange(of: settings.claudePath) { _, _ in clearTest() }
        .onDisappear { clearTest() }
    }

    @ViewBuilder private var providerRows: some View {
        Picker("Provider", selection: Binding(get: { options.providerID }, set: { settings.correction.select($0) })) {
            if options.providerID.isEmpty { Text("Choose a provider").tag("") }
            Text("Claude Code (subscription)").tag(AppSettings.claudeProviderID)
            Divider()
            ForEach(ModelPreset.all) { Text($0.title).tag($0.id) }
        }
        if let preset = options.preset {
            if preset.backend != .openCode {
                Text("Set up the key and server address for this provider in AI provider. Both models use those settings.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            UIProviderSetup(preset: preset, settings: settings, keys: keys, state: provider, correction: true)
                .id(preset.id)
        } else if options.providerID == AppSettings.claudeProviderID {
            Picker("Model", selection: $settings.correction.model) {
                ForEach(ModelChoice.claude) { Text($0.id.capitalized).tag($0.id) }
            }
        }
    }

    @ViewBuilder private var promptRows: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("App names")
            TextEditor(text: $settings.correction.aliases)
                .font(.body).frame(minHeight: 56).padding(4)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.secondary.opacity(0.3)))
            Text("Enter one pair per line, for example fig ma → Figma. Only direct English and Japanese launch requests are checked.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        TextField("Review instructions", text: $settings.correction.instructions,
                  prompt: Text("Optional spelling preferences"), axis: .vertical)
            .lineLimit(1...4)
        Toggle("Include Apple’s transcript when it differs", isOn: $settings.correction.includeApple)
        Toggle("Include the frontmost app’s name", isOn: $settings.correction.includeApp)
    }

    private var example: VoiceCorrection? {
        options.request(sample, apple: sample, app: "Glide")
    }

    @ViewBuilder private var testRows: some View {
        TextField("Sample phrase", text: $sample).textFieldStyle(.roundedBorder)
        if let example {
            DisclosureGroup("Preview what will be sent") {
                Text(VoiceCorrection.prompt + "\n\n" + example.input)
                    .font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(test == nil ? "Test without opening" : "Checking…") { runTest(example) }.disabled(test != nil)
                if !result.isEmpty { Text(result).textSelection(.enabled) }
            }
        } else {
            Text("No matching app name in this sample. Nothing will be sent.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func resetProvider() {
        if let preset = options.preset { provider.reset(for: preset, settings: settings) }
    }

    private func clearTest() {
        test?.cancel()
        test = nil
        result = ""
    }

    private func runTest(_ example: VoiceCorrection) {
        result = ""
        let chosen = options
        test = Task { @MainActor in
            let reply = await chosen.review(example, settings: settings)
            guard !Task.isCancelled else { return }
            result = reply.map { $0 == example.original ? "Keep original" : $0 } ?? "No decision. Check the model and connection."
            test = nil
        }
    }
}
