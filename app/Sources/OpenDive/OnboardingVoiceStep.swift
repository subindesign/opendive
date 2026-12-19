import AppKit
import Foundation
import HotkeyCore
import SwiftUI

// MARK: - Speech model catalogue and installer state

/// One model from `opendive speech-model status`'s `catalogue <json>` lines.
struct OnboardingSpeechCatalogueEntry: Identifiable, Equatable {
    let spec: String
    let name: String
    let size: String
    let bytes: Int
    let recommended: Bool
    let note: String

    var id: String { spec }

    init(
        spec: String, name: String, size: String = "", bytes: Int = 0, recommended: Bool = false,
        note: String = ""
    ) {
        self.spec = spec
        self.name = name
        self.size = size
        self.bytes = bytes
        self.recommended = recommended
        self.note = note
    }

    init?(json: String) {
        guard let data = json.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let spec = object["spec"] as? String, !spec.isEmpty,
            let name = object["name"] as? String
        else { return nil }
        self.spec = spec
        self.name = name
        self.size = object["size"] as? String ?? ""
        self.bytes = (object["bytes"] as? NSNumber)?.intValue ?? 0
        self.recommended = object["recommended"] as? Bool ?? false
        self.note = object["note"] as? String ?? ""
    }
}

/// One line of `opendive speech-model install` output.
enum OnboardingSpeechModelState: Equatable {
    case checking, unavailable, missing, ready
    case downloading(Double)
    case failed(String)

    init?(line: String) {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        switch parts.first {
        case "unavailable": self = .unavailable
        case "missing": self = .missing
        case "ready": self = .ready
        case "progress":
            guard parts.count == 2, let value = Double(parts[1]) else { return nil }
            self = .downloading(min(1, max(0, value)))
        case "error":
            self = .failed(parts.count == 2 ? parts[1] : "The speech model could not be installed.")
        default: return nil
        }
    }
}

/// One machine-readable line of `opendive speech-model ...`.
enum OnboardingSpeechLineEvent: Equatable {
    case unavailable
    case needsRuntime
    case catalogue(OnboardingSpeechCatalogueEntry)
    case state(spec: String, state: OnboardingSpeechModelState)
    case progress(Double)
    case error(String)

    static func parse(_ line: String) -> OnboardingSpeechLineEvent? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed == "unavailable" { return .unavailable }
        if trimmed == "needs-runtime" { return .needsRuntime }
        if trimmed.hasPrefix("catalogue ") {
            let json = String(trimmed.dropFirst("catalogue ".count))
            return OnboardingSpeechCatalogueEntry(json: json).map { .catalogue($0) }
        }
        if trimmed.hasPrefix("error") {
            let why = trimmed.dropFirst("error".count).trimmingCharacters(in: .whitespaces)
            return .error(why.isEmpty ? "The speech model could not be installed." : why)
        }
        if trimmed.hasPrefix("progress ") {
            guard let value = Double(trimmed.dropFirst("progress ".count)) else { return nil }
            return .progress(min(1, max(0, value)))
        }
        let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0].contains(":"),
            let state = OnboardingSpeechModelState(line: parts[1])
        else { return nil }
        return .state(spec: parts[0], state: state)
    }
}

/// The on-device speech installer as a pure state machine: one model at a
/// time, fed by `opendive speech-model`. Nothing downloads until the user
/// picks a model.
/// A download that stops before `ready` is a failure, a cancelled one is
/// missing again, and a finished one is the model to use.
struct OnboardingSpeechInstallFlow: Equatable {
    private(set) var states: [String: OnboardingSpeechModelState] = [:]
    private(set) var working: String?
    private(set) var catalogue: [OnboardingSpeechCatalogueEntry] = []

    func state(_ id: String) -> OnboardingSpeechModelState { states[id] ?? .checking }

    var installed: [String] { catalogue.map(\.spec).filter { states[$0] == .ready } }

    mutating func apply(_ event: OnboardingSpeechLineEvent) {
        switch event {
        case .catalogue(let entry):
            if let index = catalogue.firstIndex(where: { $0.spec == entry.spec }) {
                catalogue[index] = entry
            } else {
                catalogue.append(entry)
            }
        case .state(let spec, let state):
            if spec == working {
                // A running download keeps its progress: only a terminal
                // answer (ready / failed) replaces it.
                switch state {
                case .ready, .failed: states[spec] = state
                default: break
                }
            } else {
                states[spec] = state
            }
        case .progress(let value):
            guard let id = working else { return }
            if case .downloading(let before)? = states[id], value < before { return }
            states[id] = .downloading(value)
        case .error(let why):
            if let id = working { states[id] = .failed(why) }
        case .unavailable, .needsRuntime:
            break
        }
    }

    /// The user picked a model to download. Refused while another one is
    /// downloading, for an unknown model, or for one already here.
    @discardableResult
    mutating func begin(_ id: String) -> Bool {
        guard working == nil, catalogue.contains(where: { $0.spec == id }), states[id] != .ready
        else { return false }
        working = id
        states[id] = .downloading(0)
        return true
    }

    /// The install tool ended. Returns the model to use when it is ready.
    @discardableResult
    mutating func ended() -> String? {
        guard let id = working else { return nil }
        working = nil
        switch states[id] {
        case .ready?: return id
        case .failed?: return nil
        default:
            states[id] = .failed("The download stopped. Try again.")
            return nil
        }
    }

    /// The user cancelled: the partial download is dropped (the brain keeps
    /// only files whose hash matched), and the model is missing again.
    mutating func cancel() {
        guard let id = working else { return }
        working = nil
        states[id] = .missing
    }

    /// The model was removed from disk.
    mutating func removed(_ id: String) {
        guard id != working else { return }
        states[id] = .missing
    }

    /// The row's progress, 0...1, while downloading.
    func progress(_ id: String) -> Double? {
        if case .downloading(let value) = state(id) { return value }
        return nil
    }
}

/// Why `speech-model remove` failed, or nil when it removed the model.
enum OnboardingSpeechRemoval {
    static func error(succeeded: Bool, output: [String]) -> String? {
        if succeeded { return nil }
        for line in output.reversed() where line.hasPrefix("error ") {
            if case .error(let why)? = OnboardingSpeechLineEvent.parse(line), !why.isEmpty {
                return why
            }
        }
        return "The speech model could not be removed."
    }
}

/// Asks the brain's `opendive speech-model` command to check, download or
/// remove models, one at a time, and follows its machine-readable lines.
/// Used by the onboarding Voice page (Settings > Voice can reuse it).
final class OnboardingSpeechModelsModel: ObservableObject {
    @Published private(set) var flow = OnboardingSpeechInstallFlow()
    @Published var available = true
    @Published var needsRuntime = false
    @Published private(set) var removing: String?
    @Published private(set) var removalErrors: [String: String] = [:]

    private var process: Process?
    private var presetDone = false

    /// Test/preview state: no `speech-model status` process runs.
    func preset(
        catalogue: [OnboardingSpeechCatalogueEntry],
        states: [String: OnboardingSpeechModelState] = [:]
    ) {
        presetDone = true
        for entry in catalogue { flow.apply(.catalogue(entry)) }
        for (spec, state) in states {
            if case .downloading(let progress) = state {
                if flow.begin(spec) { flow.apply(.progress(progress)) }
            } else {
                flow.apply(.state(spec: spec, state: state))
            }
        }
    }

    /// The command line for `speech-model ...`; a fake tool in tests.
    var tool: ([String]) throws -> (executable: String, arguments: [String]) = { arguments in
        (BrainModel.brainPath, arguments)
    }

    func state(_ id: String) -> OnboardingSpeechModelState { flow.state(id) }

    /// The model being downloaded or removed.
    var working: String? { flow.working ?? removing }

    func refresh() {
        guard !presetDone else { return }
        needsRuntime = false
        run(["status"]) { [weak self] line in
            guard let self, let event = OnboardingSpeechLineEvent.parse(line) else { return }
            switch event {
            case .unavailable:
                self.available = false
            case .needsRuntime:
                self.needsRuntime = true
            case .catalogue:
                self.flow.apply(event)
            case .state:
                self.flow.apply(event)
            default:
                break
            }
        } end: { _ in }
    }

    /// Downloads one model (only when the user picked it); `done` gets it once ready.
    func install(_ id: String, then done: @escaping () -> Void) {
        guard process == nil, flow.begin(id) else { return }
        removalErrors[id] = nil
        run(["install", id]) { [weak self] line in
            guard let event = OnboardingSpeechLineEvent.parse(line) else { return }
            self?.flow.apply(event)
        } end: { [weak self] _ in
            if self?.flow.ended() == id { done() }
        }
    }

    func remove(_ id: String) {
        guard process == nil, working == nil else { return }
        removing = id
        removalErrors[id] = nil
        var output: [String] = []
        run(["remove", id]) { output.append($0) } end: { [weak self] ok in
            guard let self else { return }
            self.removing = nil
            if let why = OnboardingSpeechRemoval.error(succeeded: ok, output: output) {
                // Files may remain: show why, and re-read what is really on disk.
                self.removalErrors[id] = why
                self.refresh()
            } else {
                self.flow.removed(id)
            }
        }
    }

    func cancel() {
        process?.terminate()
        process = nil
        removing = nil
        flow.cancel()
    }

    /// Runs the tool off the main thread; `line` and `end` come on the main
    /// thread, and not at all once cancelled.
    private func run(
        _ action: [String], line: @escaping (String) -> Void, end: @escaping (Bool) -> Void
    ) {
        guard process == nil else { return }
        guard let command = try? tool(["speech-model"] + action) else {
            available = false
            return end(false)
        }
        let proc = Process()
        let out = Pipe()
        proc.executableURL = URL(fileURLWithPath: command.executable)
        proc.arguments = command.arguments
        proc.environment = BrainModel.childEnvironment()
        proc.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice
        process = proc
        func onMain(_ work: @escaping () -> Void) {
            DispatchQueue.main.async { [weak self] in
                if self?.process === proc { work() }
            }
        }
        DispatchQueue.global(qos: .utility).async {
            var ok = false
            if (try? proc.run()) != nil {
                var buffer = Data()
                while case let data = out.fileHandleForReading.availableData, !data.isEmpty {
                    buffer.append(data)
                    while let newline = buffer.firstIndex(of: 10) {
                        let text = String(decoding: buffer[..<newline], as: UTF8.self)
                        buffer.removeSubrange(...newline)
                        onMain { line(text) }
                    }
                }
                if !buffer.isEmpty, let text = String(data: buffer, encoding: .utf8) {
                    onMain { line(text) }
                }
                proc.waitUntilExit()
                ok = proc.terminationStatus == 0
            }
            onMain { [weak self] in
                self?.process = nil
                end(ok)
            }
        }
    }
}

/// A thin progress bar drawn in SwiftUI.
struct OnboardingSpeechProgressBar: View {
    let value: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: geometry.size.width * min(1, max(0, value)))
            }
        }
        .frame(height: 6)
        .accessibilityElement(children: .ignore)
        .onboardingLabel("Download progress")
        .accessibilityValue(Text("\(Int(value * 100)) percent"))
    }
}

// MARK: - Voice page copy

enum OnboardingVoiceCopy {
    static let title = "Talk to it"
    static let subtitle =
        "Pick a speech model to keep your voice on this Mac. Answers appear written on screen."
    static let speechNoteCloud =
        "Nothing downloads until you pick a model. You can continue without one and pick it later in Settings > Voice."
    static let speechNoteLocal =
        "Your voice stays on this Mac, so Live mode stays off. The text of what you say still goes to your model."
    static let cloudNote = "No download. Your voice goes with your request, to the companies you agreed to."
    static let noRuntime =
        "On-device speech is not part of this install (the local-stt extra is missing). You can still use the cloud."
    static let unsupported =
        "On-device speech needs Python 3.12 or 3.13 in this brain. You can still use the cloud, or set it up later in Settings > Voice."
    static let speakRepliesDetail =
        "Off by default. Answers are always written on screen; this reads them out loud too."

    /// "Nothing downloads..." when cloud is selected, "Your voice stays..."
    /// when a local model is in use.
    static func speechNote(selectedModel: String) -> String {
        selectedModel.isEmpty ? speechNoteCloud : speechNoteLocal
    }

    /// The reply-voice engine note.
    static func voiceNote(engine: String, openAIKeySaved: Bool) -> String {
        if engine != "openai" { return "Spoken on this Mac. Nothing leaves it." }
        return openAIKeySaved
            ? "Each reply's text goes to OpenAI."
            : "Needs an OpenAI key. Until then it speaks on this Mac."
    }

    /// The keycaps for "Hold ... to talk": the two-key form for the default
    /// chord, one keycap for a recorded shortcut.
    static func talkKeycaps(_ spec: HotkeySpec) -> [String] {
        if spec == HotkeySpec.optionSpace { return ["⌥ option", "space"] }
        if spec == HotkeySpec.controlShiftSpace { return ["⌃ control", "⇧ shift", "space"] }
        return [spec.symbol]
    }

    static func talkLabel(_ spec: HotkeySpec) -> String {
        "Hold " + talkKeycaps(spec).joined(separator: " + ") + " to talk, in any app."
    }
}

// MARK: - The Voice step

/// Step 3 (Voice page body): the talk shortcut keycaps, "Speech to text" (the
/// four on-device models from `opendive speech-model status` — size,
/// recommended flag, note, Download / progress + % + Cancel / Try again /
/// Use / In use — and the Cloud row), the state note, and "Also speak
/// replies" with the reply-voice engine segments, Play a test reply and the
/// engine note. Self-contained: the shell owns the title, subtitle and footer.
struct OnboardingVoiceStepView: View {
    @AppStorage("opendive.speechModel") private var speechModel = ""
    @AppStorage(SpeechSpeaker.speakRepliesKey) private var speakReplies = false
    @AppStorage("opendive.voiceEngine") private var voiceEngine = "system"

    @StateObject private var speech = OnboardingSpeechModelsModel()
    @State private var hotkey = HotkeySpec.current()

    init(preview: OnboardingSpeechModelsModel? = nil) {
        _speech = StateObject(wrappedValue: preview ?? OnboardingSpeechModelsModel())
    }

    private var openAIKeySaved: Bool { Keychain.get("OPENAI_API_KEY") != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            talkLine
            speechModelList
            speakRepliesSection
        }
        .onAppear { speech.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: HotkeySpec.didChangeNotification)) { _ in
            hotkey = HotkeySpec.current()
        }
    }

    // MARK: Talk shortcut

    private var talkLine: some View {
        let keycaps = OnboardingVoiceCopy.talkKeycaps(hotkey)
        return HStack(spacing: 10) {
            Text("Hold").font(.title3.weight(.semibold))
            ForEach(keycaps.indices, id: \.self) { index in
                let keycap = keycaps[index]
                if index > 0 {
                    Text("+").font(.title3).foregroundStyle(.secondary)
                }
                Text(keycap)
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 9)
                    .frame(minHeight: 26)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.12)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3), lineWidth: 1))
            }
            Text("to talk, in any app.").font(.title3.weight(.semibold))
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .onboardingLabel(OnboardingVoiceCopy.talkLabel(hotkey) + " Change it in Settings > Shortcuts.")
    }

    // MARK: Speech to text

    private var speechModelList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Speech to text")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            if !speech.available {
                Text(OnboardingVoiceCopy.unsupported)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if speech.needsRuntime {
                Text(OnboardingVoiceCopy.noRuntime)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 0) {
                if speech.flow.catalogue.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Looking for on-device speech models").font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 10)
                } else {
                    ForEach(speech.flow.catalogue.indices, id: \.self) { index in
                        let model = speech.flow.catalogue[index]
                        if index > 0 {
                            Divider().padding(.leading, 14)
                        }
                        speechRow(model)
                    }
                    Divider().padding(.leading, 14)
                }
                cloudRow
            }
            .background(RoundedRectangle(cornerRadius: 14).fill(Color(NSColor.controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.2), lineWidth: 1))
            Text(OnboardingVoiceCopy.speechNote(selectedModel: speechModel))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func speechRow(_ model: OnboardingSpeechCatalogueEntry) -> some View {
        let state = speech.state(model.spec)
        let inUse = speechModel == model.spec && state == .ready
        return HStack(spacing: 12) {
            Image(systemName: inUse ? "checkmark.circle.fill" : "waveform")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(inUse ? Color.accentColor : Color.secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(model.name).font(.body.weight(.semibold))
                    Text(model.recommended ? "Recommended · \(model.size)" : model.size)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if case .downloading(let progress) = state {
                    HStack(spacing: 8) {
                        OnboardingSpeechProgressBar(value: progress).frame(width: 180)
                        Text("Downloading \(Int(progress * 100))%")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else if case .failed(let why) = state {
                    Text(why)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(model.note)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            speechAction(model, state, inUse: inUse)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func speechAction(
        _ model: OnboardingSpeechCatalogueEntry, _ state: OnboardingSpeechModelState, inUse: Bool
    ) -> some View {
        switch state {
        case .checking, .unavailable:
            if speech.available && !speech.needsRuntime {
                ProgressView().controlSize(.small)
            }
        case .missing, .failed:
            let label = state == .missing ? "Download \(model.name)" : "Try downloading \(model.name) again"
            Button(state == .missing ? "Download" : "Try again") {
                speech.install(model.spec) { speechModel = model.spec }
            }
            .buttonStyle(.bordered)
            .disabled(speech.working != nil || speech.needsRuntime || !speech.available)
            .onboardingControl(
                label,
                hint:
                    "Downloads \(model.size) once from Hugging Face, checks every file, then keeps your voice on this Mac"
            )
        case .downloading:
            Button("Cancel") { speech.cancel() }
                .buttonStyle(.bordered)
                .onboardingControl(
                    "Cancel download",
                    hint: "Stops the \(model.name) download. Nothing half-downloaded is kept.")
        case .ready:
            if inUse {
                Label("In use", systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(OnboardingStyle.ok)
                    .onboardingLabel("\(model.name): in use")
            } else {
                Button("Use") { speechModel = model.spec }
                    .buttonStyle(.bordered)
                    .onboardingControl(
                        "Use \(model.name)",
                        hint: "Already on this Mac. Turns your speech into text here.")
            }
        }
    }

    private var cloudRow: some View {
        let on = speechModel.isEmpty
        return HStack(spacing: 12) {
            Image(systemName: on ? "checkmark.circle.fill" : "cloud")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(on ? Color.accentColor : Color.secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Cloud").font(.body.weight(.semibold))
                Text(OnboardingVoiceCopy.cloudNote)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if on {
                Label("In use", systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(OnboardingStyle.ok)
                    .onboardingLabel("Cloud speech to text: in use")
            } else {
                Button("Use") { speechModel = "" }
                    .buttonStyle(.bordered)
                    .onboardingControl(
                        "Use cloud speech to text",
                        hint: "Sends your voice with your request instead of keeping it on this Mac")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: Also speak replies

    private var speakRepliesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $speakReplies) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Also speak replies").font(.body.weight(.semibold))
                    Text(OnboardingVoiceCopy.speakRepliesDetail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)
            .onboardingControl(
                "Also speak replies",
                hint: "Turns spoken replies on or off. Answers stay written on screen either way.",
                value: speakReplies ? "On" : "Off")
            if speakReplies {
                HStack(spacing: 12) {
                    Picker("Reply voice", selection: $voiceEngine) {
                        Text("On this Mac").tag("system")
                        Text("OpenAI").tag("openai")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 240)
                    .onboardingControl(
                        "Reply voice",
                        hint: "Chooses whether replies are spoken on this Mac or by OpenAI.",
                        value: voiceEngine == "openai" ? "OpenAI" : "On this Mac")
                    Button {
                        SpeechSpeaker.shared.speak("Found one result: Jev Lindqvist.")
                    } label: {
                        Label("Play a test reply", systemImage: "speaker.wave.2.fill")
                            .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(.bordered)
                    .onboardingControl(
                        "Play a test reply",
                        hint: "Speaks one sample line in the chosen voice. No microphone needed.")
                }
                Text(
                    OnboardingVoiceCopy.voiceNote(engine: voiceEngine, openAIKeySaved: openAIKeySaved)
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
