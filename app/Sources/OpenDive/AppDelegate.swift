import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import DisclosureCore
import HotkeyCore
import SwiftUI

extension Notification.Name {
    /// Posted by the window's Settings… button: AppDelegate opens (or brings
    /// back) the Settings window — the menu-bar item that also offers it can
    /// be hidden by macOS 26.
    static let opendiveOpenSettings = Notification.Name("opendive.openSettings")
    /// Posted by Settings > General > Run onboarding again (or any other
    /// surface): AppDelegate opens the onboarding window from the Agent page
    /// with the stored consent kept.
    static let opendiveOpenOnboarding = Notification.Name("opendive.openOnboarding")
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem?
    /// SH-1: the menu-bar icon reflects the activity (working / listening / waiting).
    private var menuActivity: MenuBarActivityController?
    private var window: NSWindow?
    /// The Settings window (⌘,), built on first use and reused after that.
    private var settingsWindow: NSWindow?
    /// The History window (⌘Y), built on first use and reused after that.
    private var historyWindow: NSWindow?
    /// The diagnostic report window (Diagnostic Report…), built on first use.
    private var reportWindow: NSWindow?
    /// First-run onboarding, its own 720 x 700 window with a hidden title bar
    /// (ONB-1). Built on demand and reused while open.
    private var onboardingWindow: NSWindow?
    /// Keeps the menu-bar sentence (SH-2) in step with the app state.
    private var indicatorObserver: AnyCancellable?
    /// Re-reads the private-mode target name when an app launches or quits.
    private var indicatorWorkspaceWatch: [NSObjectProtocol] = []
    /// Left-click menu-bar popover with quick actions; right-click shows the
    /// status menu (SH-5).
    private var popover: NSPopover?
    /// SH-4: the command box as a floating panel when the menu-bar icon cannot
    /// hold the popover (hidden behind the notch or dropped by macOS).
    private var commandPanel: NSPanel?
    private var popoverWatch: [NSObjectProtocol] = []
    private var panelWatch: [NSObjectProtocol] = []
    /// SH-5: drives the status menu's update item and the rollback item.
    private var updates: UpdateController?
    private let updateItem = NSMenuItem(title: "Check for Updates…", action: nil, keyEquivalent: "")
    private let model = BrainModel()
    private let overlay = OverlayController()
    private let voice = VoiceCapture()
    /// The Skydive-style always-listening blob (shown while `opendive live` runs).
    private lazy var mascot = MascotController(model: model)
    /// The bottom bubble: the live model's spoken feedback.
    private let bubble = SpeechBubbleController()
    private var hotkey: HotkeyTap?
    /// SHR-4: the optional global "Open the command box" tap (default ⇧⌘Space).
    private var openHotkey: HotkeyTap?
    private var hotkeyPausedForRecording = false
    private var listening = false
    private var tourLevelTimer: Timer?

    /// A Dock app shows a menu bar: the app menu (About, Settings…, Quit), Edit
    /// (so text fields get ⌘C/⌘V/⌘A) and Window.
    private func installMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(
            NSMenuItem(
                title: "About OpenDive",
                action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                keyEquivalent: ""))
        updateItem.target = updates
        updateItem.action = #selector(UpdateController.menuAction)
        updateItem.title = updates?.menuTitle ?? "Check for Updates…"
        updateItem.isEnabled = updates?.menuEnabled ?? true
        appMenu.addItem(updateItem)
        appMenu.addItem(NSMenuItem.separator())
        let settings = NSMenuItem(
            title: "Settings…", action: #selector(openSettings(_:)), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(settings)
        appMenu.addItem(NSMenuItem.separator())
        let quit = NSMenuItem(
            title: "Quit OpenDive", action: #selector(quitApp(_:)), keyEquivalent: "q")
        quit.target = self
        appMenu.addItem(quit)
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        editMenu.addItem(NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"))
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(
            NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(
            NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(
            NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(
            NSMenuItem(
                title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = editMenu

        let windowItem = NSMenuItem()
        main.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(
            NSMenuItem(
                title: "Minimize", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m"))
        windowMenu.addItem(
            NSMenuItem(
                title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowItem.submenu = windowMenu

        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // SH-5 / UPD-1: wire the update controller so the status menu's first
        // item follows its phase and a staged rollback offers "Go back to …".
        let updateController = UpdateController(model: model)
        updateController.changed = { [weak self] in self?.refreshUpdateMenu() }
        updates = updateController
        updateController.start()
        installMainMenu()
        // A menu-bar item (macOS may hide it in its menu-bar management) ...
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            // The Maltipoo menu-bar mark: an 18 pt template image, so the
            // system picks its colour for the bar it sits in.
            if let icon = NSImage(named: "MenuBarIcon") {
                icon.size = NSSize(width: 18, height: 18)
                icon.isTemplate = true
                button.image = icon
            } else {
                button.title = "OpenDive"
            }
        }
        // Left click opens the command box; right click (or Control-click)
        // pops the status menu built fresh each time (SH-5), so its update and
        // rollback items mirror the update controller's current phase.
        if let button = item.button {
            button.action = #selector(statusItemClicked(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
        menuActivity = MenuBarActivityController(statusItem: item, model: model)

        // ... and a normal window, so the app is visible the moment it opens.
        let content = NSHostingView(rootView: ContentView().environmentObject(model))
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "OpenDive"
        win.contentView = content
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        win.makeKeyAndOrderFront(nil)
        window = win
        NSApp.activate(ignoringOtherApps: true)

        wire()
        // On-device speech fallback notice (shown once per session).
        voice.onNotice = { [weak self] text in self?.bubble.show(chunk: text) }
        // FM-2: fast first-model pick at launch, then the slow re-pick off the
        // main thread (skips a pinned provider, a user choice, an existing install).
        FirstModelLaunch.bootstrap(model: model)

        // The window's Settings… button posts this (AppDelegate owns the
        // window, so the button does not need a reference to it).
        NotificationCenter.default.addObserver(
            forName: .opendiveOpenSettings, object: nil, queue: .main
        ) { [weak self] _ in
            self?.openSettings(nil)
        }
        // Settings > About's "Open report…" button posts this.
        NotificationCenter.default.addObserver(
            forName: .opendiveOpenReport, object: nil, queue: .main
        ) { [weak self] _ in
            self?.openReport(nil)
        }
        // Settings > General > Run onboarding again (or the status menu) posts this.
        NotificationCenter.default.addObserver(
            forName: .opendiveOpenOnboarding, object: nil, queue: .main
        ) { [weak self] _ in
            self?.openOnboarding(nil)
        }

        // Smoke-test hook: OPENDIVE_AUTORUN=1 starts a run once the app is up
        // (with OPENDIVE_TASK=... and OPENDIVE_PROVIDER=... if set);
        // OPENDIVE_AUTORUN_COUNT=N repeats it every 3 s on the same session.
        if ProcessInfo.processInfo.environment["OPENDIVE_AUTORUN"] == "1" {
            let task = ProcessInfo.processInfo.environment["OPENDIVE_TASK"] ?? "demo"
            if ProcessInfo.processInfo.environment["OPENDIVE_LIVE"] == "1" { model.mode = "drive" }
            if let mode = ProcessInfo.processInfo.environment["OPENDIVE_MODE"], !mode.isEmpty {
                model.mode = mode
            }
            let count = Int(ProcessInfo.processInfo.environment["OPENDIVE_AUTORUN_COUNT"] ?? "") ?? 1
            for attempt in 0..<max(1, count) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 + Double(attempt) * 3.0) {
                    [weak self] in
                    self?.model.run(taskText: task)
                }
            }
        }

        // Overlay tour hook: OPENDIVE_OVERLAY_TOUR=1 walks the companion
        // through all seven states, a few seconds each, for screenshots
        // (scripts/overlay_tour.sh).
        if ProcessInfo.processInfo.environment["OPENDIVE_OVERLAY_TOUR"] == "1" {
            startOverlayTour()
        } else if ProcessInfo.processInfo.environment["OPENDIVE_AUTORUN"] != "1",
            model.alwaysListen
        {
            // Always listening (Skydive-style): the live session starts with
            // the app. Skips the smoke-test hooks so their runs stay scripted.
            model.startLive()
        }

        // Panel hooks for screenshots and smoke checks (the status item can be
        // hidden by macOS 26): open the popover, report or Settings shortly
        // after launch when the matching variable is 1.
        let hooks = ProcessInfo.processInfo.environment
        if hooks["OPENDIVE_SHOW_POPOVER"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.openCommandBox()
            }
        }
        if hooks["OPENDIVE_SHOW_COMMAND_PANEL"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.showCommandPanel()
            }
        }
        if hooks["OPENDIVE_SHOW_REPORT"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.openReport(nil)
            }
        }
        if hooks["OPENDIVE_SHOW_SETTINGS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.openSettings(nil)
            }
        }
        // ONB-1: the first launch (when `opendive.onboarded` is false) opens
        // the dedicated onboarding window; closing it leaves the app usable.
        // A rerun (hook here, Settings or the status menu) starts fresh.
        if hooks["OPENDIVE_OVERLAY_TOUR"] != "1", hooks["OPENDIVE_AUTORUN"] != "1" {
            if !UserDefaults.standard.bool(forKey: ConsentStore.onboardedKey) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    self?.openOnboarding(nil)
                }
            } else if hooks["OPENDIVE_SHOW_ONBOARDING"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    self?.openOnboarding(nil)
                }
            }
        }

        askForPermissions()
        VoiceCapture.requestPermission { [weak self] granted in
            AppLog.log("microphone permission: \(granted)")
            if !granted { self?.overlay.fail("Microphone permission is needed to talk") }
        }
    }

    private func wire() {
        model.onEvent = { [weak self] type, dict in
            guard let self else { return }
            self.overlay.handle(type, dict)
            // The character pill is the indicator for both Talk and Live: a
            // task run (pressed Talk, or a typed task) shows it too — "Thinking…"
            // on start, Working/say/outcome through the run, Listening at the end.
            if type == "start" { self.mascot.show() }
            self.mascot.handle(type, dict)
            if type == "end", !self.model.liveRunning, !self.model.alwaysListen {
                self.mascot.hide()
            }
        }
        model.onLiveSpeech = { [weak self] text in self?.bubble.show(chunk: text) }
        overlay.bubble = bubble  // one bubble for say/done, transcripts and live chunks
        overlay.onStop = { [weak self] in
            guard let self else { return }
            if self.model.running {
                self.model.stop()
            } else if self.model.stopBusyExecution(reason: "Stop") {
                // stopped a client-executor plan posting outside a task run
            } else if self.model.liveRunning {
                self.model.alwaysListen = false
            }
        }
        PopoverActivity.shared.attach(to: model)  // POP-12/13 state for the popover cards
        // CON-1/CON-2: the consent window opens when a run, live session or
        // connection needs a recipient the user has not agreed to yet.
        ConsentWindowController.shared.onDecline = { [weak self] in self?.model.consentDeclined() }
        model.onNeedsConsent = { [weak self] in
            guard let self else { return }
            ConsentWindowController.shared.show(model: self.model)
        }
        model.onPaused = { [weak self] in self?.overlay.paused() }
        model.onLiveChange = { [weak self] running in
            guard let self else { return }
            if running {
                self.mascot.show()
            } else {
                self.mascot.hide()
                if !self.model.running { self.overlay.hide() }
            }
        }
        overlay.onAnswer = { [weak self] yes in self?.model.answer(yes) }
        model.onTalkToggle = { [weak self] in
            guard let self else { return }
            if self.listening { self.endListening() } else { self.beginListening() }
        }
        voice.onPartial = { [weak self] text in self?.overlay.listening(transcript: text) }
        voice.onLevel = { [weak self] level in self?.overlay.setLevel(level) }
        AppLog.log("accessibility trusted: \(AXIsProcessTrusted())")
        installHotkey()
        NotificationCenter.default.addObserver(
            self, selector: #selector(hotkeyDidChange(_:)),
            name: HotkeySpec.didChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(hotkeyRecordingDidChange(_:)),
            name: HotkeySpec.recordingDidChangeNotification, object: nil)
        observeIndicator()
        refreshIndicator()
    }

    /// Builds a fresh tap for the current shortcut and starts it, keeping the
    /// same press/release/escape callbacks. Called at launch and whenever the
    /// recorder in Settings saves a new chord.
    private func installHotkey() {
        if listening { endListening() }
        hotkey?.stop()
        let tap = HotkeyTap(spec: HotkeySpec.current())
        tap.onPress = { [weak self] in self?.beginListening() }
        tap.onRelease = { [weak self] in self?.endListening() }
        // Esc×2 (the kill-switch chord) stops the current run at once (the
        // companion shows paused) and cuts any spoken reply.
        tap.onEscapeTwice = { [weak self] in self?.killSwitch() }
        hotkey = tap
        if tap.start() {
            AppLog.log("hotkey tap started (\(tap.spec.symbol))")
        } else {
            AppLog.log("hotkey tap FAILED (no Accessibility permission)")
            overlay.fail(
                "Grant Accessibility to OpenDive to use the \(tap.spec.symbol) talk key")
        }
        installOpenHotkey(talk: tap.spec)
    }

    /// SHR-4: the optional global "Open the command box" chord, stored apart
    /// from the talk chord (ShortcutStore.open, default ⇧⌘Space). Refused when
    /// it equals talk/stop, uses Esc, or is held by macOS; another app already
    /// holding it also shows as a problem. The shared state feeds the popover
    /// note and Settings; Settings and onboarding read `workingOpenShortcut`.
    private func installOpenHotkey(talk: HotkeySpec) {
        openHotkey?.stop()
        openHotkey = nil
        let stop = ShortcutStore.stop
        let open = ShortcutStore.open
        let held =
            open.map {
                CommandBox.systemHolds(
                    $0, inputSourceCount: HotkeySpec.enabledKeyboardInputSourceCount())
            } ?? false
        var problem = CommandBox.openShortcutProblem(
            open: open, talk: talk, stop: stop, systemHeld: held)
        var working: HotkeySpec?
        if let open, problem == nil {
            let tap = HotkeyTap(spec: open)
            tap.onPress = { [weak self] in self?.openCommandBox() }
            // No Esc×2 here: the talk tap already owns the kill-switch chord.
            if tap.start() {
                openHotkey = tap
                working = open
                AppLog.log("open command box hotkey started (\(open.symbol))")
            } else {
                if !AXIsProcessTrusted() {
                    problem =
                        "\(open.symbol) needs Accessibility permission. Grant it to OpenDive in "
                        + "System Settings > Privacy & Security > Accessibility."
                } else {
                    problem = CommandBox.openShortcutProblem(
                        open: open, talk: talk, stop: stop, systemHeld: held, registered: false)
                }
                AppLog.log("open command box hotkey FAILED (\(open.symbol))")
            }
        }
        if let problem { AppLog.log("open command box shortcut: \(problem)") }
        OpenShortcutState.shared.update(spec: open, problem: problem, working: working)
    }

    /// Esc × 2 (the kill-switch chord): cut any spoken reply and stop the run
    /// at once; the companion shows the paused state.
    private func killSwitch() {
        SpeechSpeaker.shared.stop()
        if listening {
            listening = false
            model.listening = false
            voice.cancel()
            overlay.paused()
            if !model.liveRunning { mascot.hide() }
        } else if model.running {
            model.stop()  // onPaused → overlay.paused()
        } else if model.stopBusyExecution(reason: "Esc twice") {
            // stopped a client-executor plan posting outside a task run
        } else if model.liveRunning {
            model.alwaysListen = false  // didSet → stopLive(); stays off until re-enabled
        } else if overlay.isActive {
            overlay.paused()
        }
    }

    @objc private func hotkeyDidChange(_ notification: Notification) {
        guard !hotkeyPausedForRecording else { return }
        installHotkey()
    }

    /// The Settings recorder pauses the tap so the chord being recorded is
    /// not swallowed by the current shortcut, then resumes with the new one.
    @objc private func hotkeyRecordingDidChange(_ notification: Notification) {
        let active =
            notification.userInfo?[HotkeySpec.recordingActiveUserInfoKey] as? Bool ?? false
        if active {
            hotkeyPausedForRecording = true
            if listening { endListening() }
            hotkey?.stop()
            // SHR-4: pause the open-command-box tap too, so the chord being
            // recorded is not swallowed by either global shortcut.
            openHotkey?.stop()
            openHotkey = nil
        } else if hotkeyPausedForRecording {
            hotkeyPausedForRecording = false
            installHotkey()
        }
    }

    private func beginListening() {
        // The talk shortcut cuts a spoken reply at once, even mid-run (when
        // listening itself waits for the run to finish).
        SpeechSpeaker.shared.stop()
        guard !model.running, !listening else { return }
        AppLog.log("talk key down")
        listening = true
        model.listening = true
        overlay.listening(transcript: "")
        mascot.show()  // the same Listening character the live session shows
        do {
            try voice.start()
        } catch {
            listening = false
            model.listening = false
            AppLog.log("microphone error: \(error.localizedDescription)")
            overlay.fail("microphone: \(error.localizedDescription)")
        }
    }

    private func endListening() {
        guard listening else { return }
        listening = false
        model.listening = false
        voice.stop { [weak self] text in
            guard let self else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            AppLog.log("transcript: \(trimmed)")
            if trimmed.isEmpty {
                self.overlay.hide()
                if !self.model.liveRunning { self.mascot.hide() }
                return
            }
            self.overlay.thinking(detail: trimmed)
            self.model.run(taskText: trimmed)
        }
    }

    // MARK: overlay tour (OPENDIVE_OVERLAY_TOUR=1)

    /// Walks the companion through all seven states, a few seconds each, so
    /// screenshots can be taken: idle → listening → thinking → working →
    /// paused → error → done. Each step logs `overlay tour: <state>`.
    private func startOverlayTour() {
        AppLog.log("overlay tour: starting")
        let start = 1.5
        let step = 3.2
        func at(_ index: Int, _ body: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + start + Double(index) * step) {
                body()
            }
        }
        at(0) { [weak self] in
            AppLog.log("overlay tour: idle")
            self?.overlay.idle()
        }
        at(1) { [weak self] in
            AppLog.log("overlay tour: listening")
            self?.overlay.listening(transcript: "open the search field")
            self?.startTourLevels()
        }
        at(2) { [weak self] in
            AppLog.log("overlay tour: thinking")
            self?.stopTourLevels()
            self?.overlay.thinking(detail: "open the search field")
        }
        at(3) { [weak self] in
            AppLog.log("overlay tour: working")
            guard let self else { return }
            self.overlay.handle("frame", ["width": 1280.0, "height": 720.0])
            self.overlay.working(caption: "Writing the draft", detail: "click 640 360")
            // Emit the command just before the screenshot lands so the ring
            // and the trail are at full strength in the capture.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.emitTourCommand()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.9) { [weak self] in
                self?.emitTourCommand()
            }
        }
        at(4) { [weak self] in
            AppLog.log("overlay tour: paused")
            self?.overlay.paused()
        }
        at(5) { [weak self] in
            AppLog.log("overlay tour: error")
            self?.overlay.fail("Could not reach the brain")
        }
        at(6) { [weak self] in
            AppLog.log("overlay tour: done")
            self?.overlay.handle("end", ["stop": "done", "turns": 3, "commands": 5])
        }
        at(7) { [weak self] in
            AppLog.log("overlay tour: finished")
            self?.stopTourLevels()
            self?.overlay.hide()
        }
    }

    /// Simulated voice levels for the tour's listening step (real mic runs use
    /// VoiceCapture's onLevel callback through the same overlay.setLevel).
    private func startTourLevels() {
        stopTourLevels()
        let started = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            let level = Float(0.2 + 0.65 * abs(sin(elapsed * 3.2)))
            self.overlay.setLevel(level)
        }
        RunLoop.main.add(timer, forMode: .common)
        tourLevelTimer = timer
    }

    private func stopTourLevels() {
        tourLevelTimer?.invalidate()
        tourLevelTimer = nil
    }

    private func emitTourCommand() {
        overlay.handle("command", ["line": "click 640 360"])
    }

    /// The permissions the brain child process inherits from us (the app is the
    /// responsible process for TCC). Prompts once per permission.
    private func askForPermissions() {
        if !AXIsProcessTrusted() {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
        }
    }

    /// SH-6: opening OpenDive again (Dock, Finder, Spotlight) opens the
    /// command box once the user has finished onboarding; on first run it
    /// opens onboarding instead, and never leaves the user with no visible
    /// surface.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        switch CommandBox.reopen(
            onboarded: UserDefaults.standard.bool(forKey: ConsentStore.onboardedKey),
            hasWindow: window != nil
        ) {
        case .onboarding: openOnboarding(nil)
        case .window: showWindow(nil)
        case .commandBox: openCommandBox()
        }
        return false
    }

    // MARK: status item: left click command box, right click menu (SH-4, SH-5)

    @objc private func statusItemClicked(_ sender: Any?) {
        let event = NSApp.currentEvent
        let rightClick =
            event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        if rightClick, let button = statusItem?.button {
            popover?.performClose(nil)
            buildStatusMenu().popUp(
                positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
        } else if popover?.isShown == true {
            popover?.performClose(nil)
        } else if let panel = commandPanel, panel.isVisible {
            panel.close()
        } else {
            showCommandBox()
        }
    }

    /// SH-5: the right-click status menu. Its first item mirrors the update
    /// controller's phase (title, enabled), a "Go back to …" item appears only
    /// while a rollback is staged, then the extra entries, Settings… and Quit.
    private func buildStatusMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let items = ShellMenu.statusMenu(
            updateTitle: updates?.menuTitle ?? ODUpdate.menuTitle(.idle),
            updateEnabled: updates?.menuEnabled ?? true,
            rollbackTitle: updates?.rollbackMenuTitle)
        for item in items {
            switch item.kind {
            case .separator:
                menu.addItem(.separator())
            case .update:
                let entry = NSMenuItem(
                    title: item.title, action: #selector(UpdateController.menuAction),
                    keyEquivalent: "")
                if let updates {
                    entry.target = updates
                } else {
                    entry.target = self
                    entry.action = #selector(checkForUpdates(_:))
                }
                entry.isEnabled = item.enabled
                menu.addItem(entry)
            case .rollback:
                let entry = NSMenuItem(
                    title: item.title, action: #selector(UpdateController.rollbackAction),
                    keyEquivalent: "")
                entry.target = updates
                entry.isEnabled = item.enabled
                menu.addItem(entry)
            case .show:
                let entry = NSMenuItem(
                    title: item.title, action: #selector(showWindow(_:)), keyEquivalent: "")
                entry.target = self
                menu.addItem(entry)
            case .history:
                let entry = NSMenuItem(
                    title: item.title, action: #selector(openHistory(_:)), keyEquivalent: "y")
                entry.keyEquivalentModifierMask = [.command]
                entry.target = self
                menu.addItem(entry)
            case .report:
                let entry = NSMenuItem(
                    title: item.title, action: #selector(openReport(_:)), keyEquivalent: "")
                entry.target = self
                menu.addItem(entry)
            case .onboarding:
                let entry = NSMenuItem(
                    title: item.title, action: #selector(openOnboarding(_:)), keyEquivalent: "")
                entry.target = self
                menu.addItem(entry)
            case .settings:
                let entry = NSMenuItem(
                    title: item.title, action: #selector(openSettings(_:)), keyEquivalent: ",")
                entry.target = self
                menu.addItem(entry)
            case .quit:
                let entry = NSMenuItem(
                    title: item.title, action: #selector(quitApp(_:)), keyEquivalent: "q")
                entry.target = self
                menu.addItem(entry)
            }
        }
        return menu
    }

    /// SH-5: keep the app menu's update item in step with the update phase.
    private func refreshUpdateMenu() {
        guard let updates else { return }
        updateItem.title = updates.menuTitle
        updateItem.isEnabled = updates.menuEnabled
    }

    // MARK: command box (SH-4): popover or floating panel

    /// Opens the command box from the open shortcut, Dock reopen or a hook:
    /// activate the app first so typing and Esc reach the box even when it
    /// opens while another app is in front.
    private func openCommandBox() {
        NSApp.activate(ignoringOtherApps: true)
        showCommandBox()
    }

    /// The menu-bar click, the open shortcut and reopen all come here. The
    /// popover is sized for the screen of the icon before it is shown and
    /// checked once shown: if the icon is hidden/notched or any of the
    /// popover lies outside that screen's visible frame, the floating panel
    /// opens on that screen instead.
    private func showCommandBox() {
        guard popover?.isShown != true else { return }
        if let panel = commandPanel, panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        // One surface at a time: the command box replaces the main window
        // (Show window in the box, or the Dock icon, brings the window back).
        if window?.isVisible == true { window?.orderOut(nil) }
        guard commandBoxPresentation == .popover, let button = statusItem?.button,
            let screen = button.window?.screen
        else {
            AppLog.log("command box: floating panel (status icon hidden or behind the notch)")
            showCommandPanel()
            return
        }
        commandPanel?.close()
        let pop = popover ?? makePopover()
        pop.contentViewController = makePopoverController(on: screen)
        pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makePopover() -> NSPopover {
        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self
        popover = pop
        return pop
    }

    private func commandView(on screen: NSScreen) -> PopoverView {
        PopoverView(
            openWindow: { [weak self] in self?.showWindow(nil) },
            openSettings: { [weak self] in self?.openSettings(nil) },
            openHistory: { [weak self] in self?.openHistory(nil) },
            openReport: { [weak self] in self?.openReport(nil) },
            maximumHeight: CommandBox.maxHeight(visibleFrame: screen.visibleFrame),
            closePopover: { [weak self] in self?.closePopover() })
    }

    private func makePopoverController(on screen: NSScreen) -> NSHostingController<AnyView> {
        commandView(on: screen).makeController(model: model)
    }

    /// Watches the shown popover's window; AppKit can move or grow it after
    /// it opens (the opening animation, content that grows).
    func popoverDidShow(_ notification: Notification) {
        guard let window = popover?.contentViewController?.view.window else { return }
        stopPopoverWatch()
        let center = NotificationCenter.default
        popoverWatch = [NSWindow.didResizeNotification, NSWindow.didMoveNotification].map {
            name in
            center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                self?.keepPopoverOnScreen()
            }
        }
        keepPopoverOnScreen()
    }

    func popoverDidClose(_ notification: Notification) {
        stopPopoverWatch()
    }

    private func stopPopoverWatch() {
        popoverWatch.forEach(NotificationCenter.default.removeObserver)
        popoverWatch = []
    }

    /// The popover's content (the box under its arrow) must lie inside the
    /// visible frame of its screen; otherwise it gives way to the floating
    /// panel there, which is always placed inside it.
    private func keepPopoverOnScreen() {
        guard popover?.isShown == true, let view = popover?.contentViewController?.view,
            let window = view.window,
            let screen = window.screen ?? statusItem?.button?.window?.screen
        else { return }
        let content = window.convertToScreen(view.convert(view.bounds, to: nil))
        if CommandBox.fits(content, in: screen.visibleFrame) { return }
        popover?.performClose(nil)
        showCommandPanel(on: screen)
    }

    /// Whether the open shortcut uses the menu-bar popover or the floating
    /// panel: the popover only when the status item's button is visible, on
    /// its screen and clear of the camera notch.
    private var commandBoxPresentation: CommandBox.Presentation {
        guard let button = statusItem?.button, let window = button.window else { return .floating }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = window.screen
        let notch = screen.flatMap {
            CommandBox.notch(
                leftArea: $0.auxiliaryTopLeftArea, rightArea: $0.auxiliaryTopRightArea)
        }
        return CommandBox.presentation(
            button: frame, visible: window.occlusionState.contains(.visible),
            screen: screen?.frame, notch: notch)
    }

    /// SH-4: the floating command box, on `screen` or else the screen the
    /// pointer is on, sized for it and placed inside its visible frame.
    /// Stays inside the frame when its content grows (an NSWindow grows up
    /// from its bottom edge) and closes on toggle.
    private func showCommandPanel(on screen: NSScreen? = nil) {
        NSApp.activate(ignoringOtherApps: true)
        popover?.performClose(nil)
        if let panel = commandPanel, panel.isVisible, screen == nil || panel.screen == screen {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        commandPanel?.close()
        let screens = NSScreen.screens
        let pointer = CommandBox.visibleFrame(
            at: NSEvent.mouseLocation, screens: screens.map { ($0.frame, $0.visibleFrame) })
        guard
            let target =
                screen
                ?? screens.first(where: { $0.visibleFrame == pointer })
                ?? NSScreen.main
        else { return }
        let host = NSHostingController(
            rootView: commandView(on: target)
                .background(Color(nsColor: .windowBackgroundColor))
                .environmentObject(model))
        host.sizingOptions = [.preferredContentSize]
        host.view.setFrameSize(host.preferredContentSize)  // placed from its real size, as the popover
        let panel = NSPanel(contentViewController: host)
        panel.styleMask = [.titled, .closable, .fullSizeContentView]
        panel.title = "OpenDive"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.setAccessibilityLabel("OpenDive command box")
        panel.setFrameOrigin(
            CommandBox.floatingOrigin(size: panel.frame.size, visibleFrame: target.visibleFrame))
        stopPanelWatch()
        let center = NotificationCenter.default
        panelWatch = [
            center.addObserver(
                forName: NSWindow.didResizeNotification, object: panel, queue: .main
            ) { [weak panel] _ in
                guard let panel else { return }
                let inside = CommandBox.clamped(
                    panel.frame, to: (panel.screen ?? target).visibleFrame)
                if inside != panel.frame { panel.setFrame(inside, display: true) }
            },
            center.addObserver(
                forName: NSWindow.willCloseNotification, object: panel, queue: .main
            ) { [weak self] note in
                // Only this window's close: a replaced window's close must not
                // drop the new one's watch.
                guard let self, (note.object as? NSWindow) === self.commandPanel else { return }
                self.stopPanelWatch()
            },
        ]
        commandPanel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    private func stopPanelWatch() {
        panelWatch.forEach(NotificationCenter.default.removeObserver)
        panelWatch = []
    }

    private func closePopover() {
        popover?.performClose(nil)
        commandPanel?.close()
    }

    @objc private func showWindow(_ sender: AnyObject?) {
        closePopover()
        guard let win = window else { return }
        win.makeKeyAndOrderFront(sender)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Status-menu "Settings…" (⌘,): a second window hosting the tabbed
    /// SettingsView, built once and brought back to the front on later uses.
    /// SH-8: 700×520, hidden titlebar, full-size content, fixed size, last
    /// position restored or centred on first show.
    @objc private func openSettings(_ sender: Any?) {
        closePopover()
        if settingsWindow == nil {
            let content = NSHostingView(rootView: SettingsView().environmentObject(model))
            settingsWindow = makeFixedWindow(
                ShellWindow.settings, title: "OpenDive Settings", content: content)
        }
        settingsWindow?.makeKeyAndOrderFront(sender)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Status-menu "History…" (⌘Y): a reusable window hosting HistoryView.
    /// SH-8: 780×520, hidden titlebar, full-size content, fixed size.
    @objc private func openHistory(_ sender: Any?) {
        closePopover()
        if historyWindow == nil {
            let content = NSHostingView(rootView: HistoryView().environmentObject(model))
            historyWindow = makeFixedWindow(
                ShellWindow.history, title: "OpenDive History", content: content)
        }
        historyWindow?.makeKeyAndOrderFront(sender)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// SH-8: a fixed-size window with a hidden titlebar and full-size content;
    /// its last position is restored by the autosave name, or it is centred on
    /// first show.
    private func makeFixedWindow(
        _ spec: ShellWindow.Spec, title: String, content: NSView
    ) -> NSWindow {
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: spec.size),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false)
        win.title = title
        win.titlebarAppearsTransparent = spec.hiddenTitlebar
        win.titleVisibility = spec.hiddenTitlebar ? .hidden : .visible
        win.isReleasedWhenClosed = false
        win.contentMinSize = spec.size
        win.contentMaxSize = spec.size
        win.contentView = content
        if !win.setFrameAutosaveName(spec.autosaveName) { win.center() }
        return win
    }

    /// Status-menu "Diagnostic Report…": a reusable window hosting ShareView
    /// (the report text with Copy and Save).
    @objc private func openReport(_ sender: Any?) {
        closePopover()
        if reportWindow == nil {
            let content = NSHostingView(rootView: DiagnosticReportWindow().environmentObject(model))
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 560, height: 460),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            win.title = "OpenDive Diagnostic Report"
            win.contentView = content
            win.isReleasedWhenClosed = false
            win.center()
            reportWindow = win
        }
        reportWindow?.makeKeyAndOrderFront(sender)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func quitApp(_ sender: Any?) {
        NSApp.terminate(nil)
    }

    // MARK: onboarding window (ONB-1)

    /// First run (or "Run onboarding again" from Settings > General / the
    /// status menu): the dedicated 720 x 700 onboarding window with a hidden
    /// title bar. A first run resumes where it left off; a rerun starts from
    /// the Agent page and keeps the stored consent
    /// (`opendive.consentRecipients`).
    @objc private func openOnboarding(_ sender: Any?) {
        closePopover()
        if let existing = onboardingWindow {
            existing.makeKeyAndOrderFront(sender)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let defaults = UserDefaults.standard
        let onboarded = defaults.bool(forKey: ConsentStore.onboardedKey)
        let facts = OnboardingFlow.Facts(
            consentCovered: ConsentStore.load().covers(ConsentStore.currentRecipients(model: model)),
            permissionsGranted: ConsentStore.allPermissionsGranted)
        let flow =
            onboarded
            ? OnboardingFlow()
            : OnboardingFlow.resume(saved: defaults.string(forKey: ConsentStore.resumeStepKey), facts)
        let content = NSHostingView(
            rootView: OnboardingView(
                flow: flow,
                finish: { [weak self] in self?.closeOnboarding() }
            ).environmentObject(model))
        let win = makeFixedWindow(ShellWindow.onboarding, title: "OpenDive", content: content)
        win.delegate = self
        win.makeKeyAndOrderFront(nil)
        onboardingWindow = win
        NSApp.activate(ignoringOtherApps: true)
        AppLog.log("onboarding: opened (onboarded=\(onboarded), step=\(flow.step.key))")
    }

    private func closeOnboarding() {
        onboardingWindow?.close()
        onboardingWindow = nil
    }

    // MARK: menu-bar sentence (SH-2)

    /// Keep the status item's sentence, tooltip and accessibility label in
    /// step with the brain connection, runs, provider, mode, Live state,
    /// private app, hotkey and the stored consent.
    private func observeIndicator() {
        let changes: [AnyPublisher<Void, Never>] = [
            model.$connection.map { _ in () }.eraseToAnyPublisher(),
            model.$running.map { _ in () }.eraseToAnyPublisher(),
            model.$liveRunning.map { _ in () }.eraseToAnyPublisher(),
            model.$provider.map { _ in () }.eraseToAnyPublisher(),
            model.$mode.map { _ in () }.eraseToAnyPublisher(),
            model.$alwaysListen.map { _ in () }.eraseToAnyPublisher(),
            model.$privateAppName.map { _ in () }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .map { _ in () }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: HotkeySpec.didChangeNotification)
                .map { _ in () }.eraseToAnyPublisher(),
        ]
        indicatorObserver = Publishers.MergeMany(changes)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshIndicator() }
        // PRIV-1: the private-mode title names the target app only while it
        // runs, so re-read it when an app launches or quits ("Private mode:
        // pick an app" once it has quit).
        let workspace = NSWorkspace.shared.notificationCenter
        indicatorWorkspaceWatch = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
        ].map { name in
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refreshIndicator()
            }
        }
    }

    /// PRIV-1 / SH-2: the status-item title and tooltip for the current
    /// settings. The title uses `ConsentStatus.menuBarTitle` ("Private: Safari
    /// only, shared with OpenAI when you ask", "Safari → OpenAI", "Private
    /// mode: pick an app" or the whole-screen wording); the tooltip carries
    /// the full `ConsentStatus.banner` sentence. Pure so `ConsentWiringTests`
    /// pins the private-mode wording without a status item.
    static func indicatorText(
        capture: CaptureMode, targetApp: String?, recipients: [String], active: Bool,
        voiceLocal: Bool, talk: String
    ) -> (title: String, sentence: String, tooltip: String) {
        let title = ConsentStatus.menuBarTitle(
            capture: capture, targetApp: targetApp, recipients: recipients, active: active)
        let sentence = ConsentStatus.banner(
            capture: capture, targetApp: targetApp, recipients: recipients, active: active,
            voiceLocal: voiceLocal)
        return (" \(title)", sentence, "\(sentence). Hold \(talk) to talk.")
    }

    /// SH-2: "Shared with OpenAI when you ask" (idle), "Screen → OpenAI"
    /// (working), "Stays on this Mac" (local) or "Private: Safari only, shared
    /// with OpenAI when you ask" as the title; the full indicator sentence as
    /// tooltip and accessibility label. The bare icon while not connected.
    private func refreshIndicator() {
        guard let item = statusItem, let button = item.button else { return }
        let recipients = ConsentStore.currentRecipients(model: model)
        let privateBundle = BrainModel.privateAppBundleID
        let capture: CaptureMode = privateBundle.isEmpty ? .screen : .app
        let targetApp: String? =
            capture == .app
            ? ConsentStatus.targetAppName(
                bundleID: privateBundle, running: ConsentStatus.runningAppNames())
            : nil
        let active = model.running || model.liveRunning
        let voiceLocal = ConsentStore.currentVoiceLocal(model: model)
        let talk = HotkeySpec.current().symbol
        if model.connection == .connected {
            let text = AppDelegate.indicatorText(
                capture: capture, targetApp: targetApp, recipients: recipients, active: active,
                voiceLocal: voiceLocal, talk: talk)
            item.length = NSStatusItem.variableLength
            button.imagePosition = .imageLeading
            button.title = text.title
            button.toolTip = text.tooltip
            button.setAccessibilityLabel("OpenDive. \(text.sentence)")
        } else {
            item.length = NSStatusItem.squareLength
            button.title = ""
            button.imagePosition = .imageOnly
            button.toolTip = "OpenDive: hold \(talk) to talk. Not sending anything."
            button.setAccessibilityLabel("OpenDive")
        }
    }

    /// Status-menu "Check for Updates…": ask the release feed and show the window
    /// (the banner or the one-line answer lives there).
    @objc private func checkForUpdates(_ sender: Any?) {
        model.checkForUpdate(manual: true)
        showWindow(sender as AnyObject?)
    }

    func applicationWillTerminate(_ notification: Notification) {
        SpeechSpeaker.shared.stop()
        updates?.stop()
        // The process exits right after this: held keys/buttons must be let go
        // synchronously (a queued release would never run).
        model.stop(synchronously: true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // The onboarding window really closes (closing it leaves the app
        // usable); closing the main window hides it, the app stays in the menu bar.
        if sender === onboardingWindow { return true }
        sender.orderOut(nil)
        return false
    }

    func windowWillClose(_ notification: Notification) {
        if let win = notification.object as? NSWindow, win === onboardingWindow {
            onboardingWindow = nil
        }
    }
}
