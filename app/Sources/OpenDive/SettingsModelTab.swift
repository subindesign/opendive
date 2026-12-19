import ModelCore
import SwiftUI

/// Settings > Model: the planner provider/model pickers, the ChatGPT plan
/// row, API keys (SET-26..29) and the Live (realtime) model.
struct SettingsModelTab: View {
    @EnvironmentObject var model: BrainModel

    /// Vendors that serve realtime (Live) sessions.
    static let liveVendors = ["gemini-live", "openai-realtime"]

    @StateObject private var modelCatalog = ModelCatalogModel()
    @StateObject private var liveCatalog = ModelCatalogModel()
    @StateObject private var chatGPT = ChatGPTPlanModel()
    @StateObject private var picksModel = OnboardingModelPicksModel()
    @State private var vendorChoice = ""
    @State private var modelChoice = ""
    @State private var modelFilter = ""
    @State private var liveVendorChoice = ""
    @State private var liveModelChoice = ""

    // SET-26..28: the key account picker, "Saved in Keychain" + Replace.
    @State private var keyAccount = "OPENAI_API_KEY"
    @State private var keyText = ""
    @State private var keyReplacing = false
    /// Whether the selected account has a key in the Keychain right now.
    @State private var keyExists = false
    @State private var keyMessage: String?
    @State private var keyMessageIsError = false

    /// Planner vendors: everything the CLI knows except the live-only ones.
    private var vendorOptions: [ModelVendor] {
        modelCatalog.vendors.filter { !Self.liveVendors.contains($0.vendor) }
    }

    private var filteredModels: [String] {
        let query = modelFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return modelCatalog.models }
        return modelCatalog.models.filter { $0.lowercased().contains(query) }
    }

    /// `chatgpt:` — a vendor-only spec: the vendor picks the model (the
    /// ChatGPT plan runs the Codex CLI default).
    private var vendorDefault: Bool {
        ModelCatalog.split(model.provider) == nil
            && ModelCatalog.pickerChoice(model.provider) != nil
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 8) {
                    Text("Current:")
                    Text(model.provider)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if vendorDefault {
                        Text("· default model")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    Picker("Vendor", selection: $vendorChoice) {
                        if vendorChoice.isEmpty { Text("—").tag("") }
                        if !vendorChoice.isEmpty,
                            !vendorOptions.contains(where: { $0.vendor == vendorChoice })
                        {
                            Text(vendorChoice).tag(vendorChoice)
                        }
                        ForEach(vendorOptions, id: \.vendor) { vendor in
                            Text(vendor.title).tag(vendor.vendor)
                        }
                    }
                    .frame(width: 220)
                    .onChange(of: vendorChoice) { _, new in
                        modelCatalog.loadModels(vendor: new)
                    }
                    Button("Refresh") { modelCatalog.loadModels(vendor: vendorChoice) }
                        .controlSize(.small)
                    if modelCatalog.loading { ProgressView().controlSize(.small) }
                    Spacer(minLength: 0)
                }
                TextField("", text: $modelFilter, prompt: Text("filter models…"))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                    .frame(width: 200)
                HStack(spacing: 8) {
                    Picker("Model", selection: $modelChoice) {
                        if modelChoice.isEmpty { Text("— pick a model —").tag("") }
                        if !modelChoice.isEmpty && !filteredModels.contains(modelChoice) {
                            Text(modelChoice).tag(modelChoice)
                        }
                        ForEach(filteredModels, id: \.self) { id in
                            Text(id).tag(id)
                        }
                    }
                    .frame(width: 280)
                    .onChange(of: modelChoice) { _, new in
                        guard !new.isEmpty, !vendorChoice.isEmpty else { return }
                        // A vendor-only spec (`chatgpt:`) already means this
                        // vendor's default model — don't rewrite it to `:default`.
                        if new == ModelCatalog.defaultModelName,
                            model.provider == "\(vendorChoice):"
                        {
                            return
                        }
                        model.provider = ModelCatalog.spec(vendor: vendorChoice, model: new)
                    }
                    Spacer(minLength: 0)
                }
                if let error = modelCatalog.error {
                    Text(error).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                SettingsSectionHeader("Model")
            }

            Section {
                TextField("provider", text: $model.provider)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                SettingsNote(
                    "vendor:model — e.g. ollama-cloud:minimax-m3.1-flash, openai:gpt-6-luna, "
                        + "anthropic:claude-sonnet-4-5, ollama:llama3.2")
                // SET-12: the same benchmark lines as onboarding (ONB-12).
                OnboardingModelPicksNote(
                    picks: picksModel.picks,
                    vendor: OnboardingBenchPicks.vendor(of: model.provider),
                    name: model.provider)
            } header: {
                SettingsSectionHeader("Or type it")
            }

            Section {
                ChatGPTPlanRow(plan: chatGPT)
            } header: {
                SettingsSectionHeader("ChatGPT plan (Codex CLI)")
            }

            Section {
                Picker("Key account", selection: $keyAccount) {
                    ForEach(Keychain.accounts, id: \.self) { account in
                        Text(account).font(.system(size: 11, design: .monospaced)).tag(account)
                    }
                    if !Keychain.accounts.contains(keyAccount) {
                        Text(keyAccount).font(.system(size: 11, design: .monospaced)).tag(keyAccount)
                    }
                }
                .frame(width: 320)
                .onChange(of: keyAccount) { _, _ in
                    resetKeyDraft()
                    refreshKeyState()
                }
                if keyExists && !keyReplacing {
                    SettingsRow(title: "Saved in Keychain") {
                        Button("Replace") {
                            keyReplacing = true
                            keyText = ""
                            keyMessage = nil
                        }
                        .controlSize(.small)
                    }
                } else {
                    HStack(spacing: 8) {
                        SecureField("Paste the key", text: $keyText)
                            .textFieldStyle(.roundedBorder)
                        Button("Save") { saveKey() }
                            .controlSize(.small)
                            .disabled(keyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if keyReplacing {
                            Button("Cancel") {
                                keyReplacing = false
                                keyText = ""
                                keyMessage = nil
                            }
                            .controlSize(.small)
                        }
                    }
                }
                if let message = keyMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(keyMessageIsError ? .red : .green)
                        .fixedSize(horizontal: false, vertical: true)
                }
                SettingsNote(
                    "Keys stay in your login Keychain. OpenDive hands the selected model's key (and the "
                        + "OpenAI key, for voice) only to the brain it starts on this Mac, as that process's "
                        + "environment: never over the network, never to files or logs. Saving a key or "
                        + "changing the model restarts that brain. A brain you start yourself, or a remote "
                        + "one, uses its own environment.")
            } header: {
                SettingsSectionHeader("API keys")
            }

            Section {
                HStack(spacing: 8) {
                    Picker("Live vendor", selection: $liveVendorChoice) {
                        if liveVendorChoice.isEmpty { Text("—").tag("") }
                        ForEach(Self.liveVendors, id: \.self) { vendor in
                            Text(vendor).tag(vendor)
                        }
                    }
                    .frame(width: 240)
                    .onChange(of: liveVendorChoice) { _, new in
                        liveCatalog.loadModels(vendor: new)
                    }
                    Button("Refresh") { liveCatalog.loadModels(vendor: liveVendorChoice) }
                        .controlSize(.small)
                    if liveCatalog.loading { ProgressView().controlSize(.small) }
                    Spacer(minLength: 0)
                }
                Picker("Live model", selection: $liveModelChoice) {
                    if liveModelChoice.isEmpty { Text("— pick a model —").tag("") }
                    if !liveModelChoice.isEmpty && !liveCatalog.models.contains(liveModelChoice) {
                        Text(liveModelChoice).tag(liveModelChoice)
                    }
                    ForEach(liveCatalog.models, id: \.self) { id in
                        Text(id).tag(id)
                    }
                }
                .frame(width: 280)
                .onChange(of: liveModelChoice) { _, new in
                    guard !new.isEmpty, !liveVendorChoice.isEmpty else { return }
                    model.liveProvider = ModelCatalog.spec(vendor: liveVendorChoice, model: new)
                }
                if let error = liveCatalog.error {
                    Text(error).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                TextField("gemini-live:gemini-4-live", text: $model.liveProvider)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                SettingsNote(
                    "gemini-live:<model> or openai-realtime:<model> — the always-on Live session. "
                        + "Needs GEMINI_API_KEY / OPENAI_API_KEY in ~/.opendive/.env or the Keychain.")
            } header: {
                SettingsSectionHeader("Live model")
            }
        }
        .formStyle(.grouped)
        .onAppear {
            modelCatalog.loadVendors()
            syncModelPickers()
            let account = Keychain.accountName(forProvider: model.provider)
            if keyAccount == "OPENAI_API_KEY", account != keyAccount,
                Keychain.accounts.contains(account)
            {
                keyAccount = account
            }
            refreshKeyState()
            picksModel.refresh()
        }
        .onChange(of: model.provider) { _, _ in
            syncModelPickers()
            let account = Keychain.accountName(forProvider: model.provider)
            if keyAccount != account, Keychain.accounts.contains(account) {
                keyAccount = account
            }
        }
    }

    /// Point the vendor/model pickers at whatever `model.provider` and
    /// `liveProvider` hold now — also after a manual edit in the text field.
    private func syncModelPickers() {
        if let parts = ModelCatalog.pickerChoice(model.provider) {
            if vendorChoice != parts.vendor {
                vendorChoice = parts.vendor
                modelCatalog.loadModels(vendor: parts.vendor)
            } else if modelCatalog.models.isEmpty && modelCatalog.error == nil {
                modelCatalog.loadModels(vendor: parts.vendor)
            }
            if modelChoice != parts.model { modelChoice = parts.model }
        }
        if let liveParts = ModelCatalog.split(model.liveProvider) {
            if liveVendorChoice != liveParts.vendor {
                liveVendorChoice = liveParts.vendor
                liveCatalog.loadModels(vendor: liveParts.vendor)
            } else if liveCatalog.models.isEmpty && liveCatalog.error == nil {
                liveCatalog.loadModels(vendor: liveParts.vendor)
            }
            if liveModelChoice != liveParts.model { liveModelChoice = liveParts.model }
        }
    }

    // MARK: API keys

    private func refreshKeyState() {
        keyExists = Keychain.get(keyAccount) != nil
    }

    private func resetKeyDraft() {
        keyText = ""
        keyReplacing = false
        keyMessage = nil
        keyMessageIsError = false
    }

    private func saveKey() {
        let account = keyAccount
        if Keychain.set(keyText, for: account) {
            keyText = ""
            keyReplacing = false
            keyExists = Keychain.get(account) != nil
            keyMessage = "Saved in Keychain."
            keyMessageIsError = false
        } else {
            keyMessage = "Could not save to Keychain. Try again."
            keyMessageIsError = true
        }
    }
}
