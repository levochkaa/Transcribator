import AppKit
import OSLog
import ServiceManagement
import TranscribatorCore

private let logger = Logger(subsystem: "com.levochkaa.Transcribator", category: "app")

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum Status {
        case idle
        case done(String)
        case failed(String)
        case notice(String)
    }

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let recorder = Recorder()
    private var config = Config()
    private var hotKey: HotKey?
    private var hotKeyError: String?
    private var recordingEntry: URL?
    private var isStarting = false
    private var askedForTrust = false
    private var recordingTimer: Timer?
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private var stage: Stage?
    private var status = Status.idle
    private var lastResult: TranscriptionResult?
    private var lastAudio: (audio: URL, entry: URL)?
    private var live: LiveRecording?
    /// Rows of the open menu that change in place when a toggle is clicked.
    private var toggleViews: [MenuToggleView] = []
    private var dynamicTitles: [(item: NSMenuItem, title: () -> String)] = []
    private var liveText = ""
    private var syncTask: Task<Void, Never>?
    /// Another sync was requested while one was running.
    private var syncPending = false
    private var syncError: String?

    private struct LiveRecording {
        let session: LiveSession
        let microphone: LiveMicrophone
        let entry: URL
        let startedAt: Date
        /// Typing needs Accessibility; without it the text only goes to the clipboard at the end.
        let types: Bool
    }

    private var isRecording: Bool { recorder.isRecording || live != nil }
    private var recordingStartedAt: Date? { live?.startedAt ?? recorder.startedAt }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        reloadConfig()
        updateIcon()
        sync()
    }

    // MARK: Config

    private func reloadConfig() {
        do {
            config = try Config.load()
        } catch {
            status = .failed(error.localizedDescription)
        }
        guard hotKey?.spec != config.hotkey else { return }
        hotKey?.unregister()
        hotKey = HotKey(spec: config.hotkey) { [weak self] in self?.toggleRecording() }
        hotKeyError = hotKey == nil ? "Cannot register hotkey \(config.hotkey)" : nil
        logger.notice("Hotkey \(self.config.hotkey, privacy: .public): \(self.hotKey == nil ? "failed" : "registered", privacy: .public)")
    }

    private func updateConfig(_ change: (inout Config) -> Void) {
        reloadConfig()
        change(&config)
        do { try config.save() } catch { status = .failed(error.localizedDescription) }
        sync()
    }

    // MARK: Sync

    /// Syncs the shared settings with the server in the background. Never blocks the menu or a recording.
    private func sync() {
        guard config.syncEnabled else {
            syncError = nil
            return
        }
        guard syncTask == nil else {
            syncPending = true
            return
        }
        syncTask = Task { [weak self] in
            repeat {
                self?.syncPending = false
                await self?.syncOnce()
            } while self?.syncPending == true
            self?.syncTask = nil
        }
    }

    private func syncOnce() async {
        do {
            let report = try await SettingsSync.run()
            syncError = nil
            guard let report, !report.pulled.isEmpty else { return }
            logger.notice("Sync: from the server: \(report.pulled.joined(separator: ", "), privacy: .public)")
            reloadConfig()
            refreshToggles()
        } catch {
            syncError = error.localizedDescription
            logger.error("\(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Recording

    @objc private func toggleRecording() {
        if live != nil {
            stopLive()
        } else if recorder.isRecording {
            stopRecording()
        } else {
            Task { await startRecording() }
        }
    }

    private func startRecording() async {
        guard !isRecording, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        guard await Recorder.requestAccess() else {
            status = .failed("Microphone access denied. Allow Transcribator in System Settings → Privacy & Security → Microphone.")
            NSSound(named: "Basso")?.play()
            updateIcon()
            return
        }
        reloadConfig()
        do {
            let entry = try History.newEntry()
            NSSound(named: "Tink")?.play()
            if config.mode == .live {
                try await startLive(entry: entry)
            } else {
                try recorder.start(to: entry.appendingPathComponent("audio.m4a"))
                recordingEntry = entry
            }
            status = .idle
            recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateIcon() }
            }
            sync()
        } catch {
            status = .failed(error.localizedDescription)
            NSSound(named: "Basso")?.play()
        }
        updateIcon()
    }

    private func stopRecording() {
        recordingTimer?.invalidate()
        recordingTimer = nil
        guard let (audio, duration) = recorder.stop(), let entry = recordingEntry else { return }
        recordingEntry = nil
        NSSound(named: "Pop")?.play()
        if duration < 0.5 {
            try? FileManager.default.removeItem(at: entry)
            status = .notice("Recording too short")
            updateIcon()
            return
        }
        transcribe(audio: audio, entry: entry)
    }

    // MARK: Live

    private func startLive(entry: URL) async throws {
        let types = config.pasteResult && Paster.isTrusted
        if config.pasteResult, !Paster.isTrusted, !askedForTrust {
            askedForTrust = true
            Paster.requestTrust()
        }
        // Deltas arrive in order from the session; the main queue keeps that order, unlike separate Tasks.
        let session = try LiveSession(config: config) { [weak self] delta in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receiveLive(delta) } }
        }
        let microphone = LiveMicrophone()
        await session.start()
        do {
            try microphone.start(savingTo: entry.appendingPathComponent("audio.m4a")) { session.append($0) }
        } catch {
            await session.cancel()
            throw error
        }
        liveText = ""
        live = LiveRecording(session: session, microphone: microphone, entry: entry, startedAt: Date(), types: types)
    }

    private func receiveLive(_ delta: String) {
        guard let live else { return }
        // The first delta starts with a space; deltas never contain line breaks that should press Return.
        var text = liveText.isEmpty ? String(delta.drop { $0.isWhitespace }) : delta
        text = text.replacingOccurrences(of: "\n", with: " ")
        guard !text.isEmpty else { return }
        liveText += text
        if live.types { Paster.type(text) }
    }

    private func stopLive() {
        guard let live else { return }
        self.live = nil
        recordingTimer?.invalidate()
        recordingTimer = nil
        live.microphone.stop()
        NSSound(named: "Pop")?.play()
        let id = UUID()
        let config = config
        jobs[id] = Task { [weak self] in
            do {
                let text = try await live.session.finish()
                self?.finishLive(text, live: live, config: config)
            } catch is CancellationError {
            } catch {
                self?.status = .failed(error.localizedDescription)
                NSSound(named: "Basso")?.play()
            }
            self?.jobs[id] = nil
            self?.updateIcon()
        }
        updateIcon()
    }

    private func finishLive(_ text: String, live: LiveRecording, config: Config) {
        // Type whatever the deltas did not cover. In testing their concatenation always matched the final text.
        let typed = liveText.trimmingCharacters(in: .whitespaces)
        if live.types, text.hasPrefix(typed), text.count > typed.count {
            Paster.type(String(text.dropFirst(typed.count)))
        }
        let candidate = Candidate(model: config.liveModel, text: text, seconds: Date().timeIntervalSince(live.startedAt))
        let result = TranscriptionResult(source: "microphone", text: text, candidates: [candidate], createdAt: Date())
        History.save(result, in: live.entry)
        History.prune(keeping: config.historyLimit)
        lastResult = result
        lastAudio = (live.entry.appendingPathComponent("audio.m4a"), live.entry)
        guard !text.isEmpty else {
            status = .notice("Nothing recognized")
            return
        }
        Paster.copy(text)
        status = config.pasteResult && !live.types
            ? .notice("Copied. Allow Transcribator in Accessibility to type while you speak.")
            : .done(text)
    }

    @objc private func cancel() {
        if let live {
            self.live = nil
            recordingTimer?.invalidate()
            recordingTimer = nil
            live.microphone.stop()
            Task { await live.session.cancel() }
            try? FileManager.default.removeItem(at: live.entry)
        }
        if recorder.isRecording {
            recordingTimer?.invalidate()
            recordingTimer = nil
            recorder.stop()
            if let recordingEntry { try? FileManager.default.removeItem(at: recordingEntry) }
            recordingEntry = nil
        }
        jobs.values.forEach { $0.cancel() }
        jobs.removeAll()
        stage = nil
        status = .notice("Cancelled")
        updateIcon()
    }

    // MARK: Transcription

    private func transcribe(audio: URL, entry: URL) {
        lastAudio = (audio, entry)
        let id = UUID()
        let config = config
        jobs[id] = Task { [weak self] in
            do {
                let result = try await Pipeline(config: config).run(audio) { stage in
                    Task { @MainActor in
                        self?.stage = stage
                        self?.updateIcon()
                    }
                }
                History.save(result, in: entry)
                History.prune(keeping: config.historyLimit)
                self?.deliver(result, paste: config.pasteResult)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self?.status = .failed(error.localizedDescription)
                NSSound(named: "Basso")?.play()
            }
            self?.jobs[id] = nil
            if self?.jobs.isEmpty == true { self?.stage = nil }
            self?.updateIcon()
        }
        updateIcon()
    }

    private func deliver(_ result: TranscriptionResult, paste: Bool) {
        lastResult = result
        guard !result.text.isEmpty else {
            status = .notice("Nothing recognized")
            return
        }
        Paster.copy(result.text)
        if paste, Paster.isTrusted { Paster.paste() }
        if paste, !Paster.isTrusted {
            if !askedForTrust { Paster.requestTrust() }
            askedForTrust = true
            status = .notice("Copied. Allow Transcribator in Accessibility to paste automatically.")
        } else if let error = result.mergeError {
            let model = result.candidates.first { $0.text?.isEmpty == false }?.model ?? "first model"
            status = .notice("Merge failed, used \(model): \(error)")
        } else {
            status = .done(result.text)
        }
    }

    @objc private func retryLast() {
        guard let lastAudio else { return }
        reloadConfig()
        transcribe(audio: lastAudio.audio, entry: lastAudio.entry)
    }

    @objc private func copyLast() {
        guard let text = lastResult?.text else { return }
        Paster.copy(text)
    }

    // MARK: UI

    private func updateIcon() {
        guard let button = statusItem.button else { return }
        let symbol: String
        var color: NSColor?
        var title = ""
        if isRecording {
            symbol = live != nil ? "waveform.circle.fill" : "record.circle.fill"
            color = .systemRed
            let elapsed = Int(Date().timeIntervalSince(recordingStartedAt ?? Date()))
            title = String(format: " %d:%02d", elapsed / 60, elapsed % 60)
        } else if !jobs.isEmpty {
            symbol = "ellipsis.bubble"
        } else if case .failed = status {
            symbol = "exclamationmark.triangle"
        } else {
            symbol = "waveform"
        }
        var image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Transcribator")
        if let color {
            image = image?.withSymbolConfiguration(.init(paletteColors: [color]))
            image?.isTemplate = false
        } else {
            image?.isTemplate = true
        }
        button.image = image
        button.imagePosition = .imageLeading
        button.title = title
        button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        // Rows with custom views do not redraw on their own when the menu highlights them.
        for view in toggleViews where view.enclosingMenuItem?.menu === menu {
            view.isHighlightedRow = view.enclosingMenuItem === item
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Submenus share this delegate for highlighting but are built together with the main menu.
        guard menu === statusItem.menu else { return }
        reloadConfig()
        menu.removeAllItems()
        toggleViews.removeAll()
        dynamicTitles.removeAll()

        // A blank state image makes the menu reserve the checkmark column, so native rows line up with toggle rows.
        let statusRow = disabled(statusLine())
        statusRow.state = .on
        statusRow.onStateImage = NSImage(size: MenuToggleView.checkImage?.size ?? NSSize(width: 9, height: 9))
        menu.addItem(statusRow)
        if let hotKeyError { menu.addItem(disabled("⚠︎ \(hotKeyError)")) }
        if let syncError { menu.addItem(disabled("⚠︎ \(truncate(syncError, 90))")) }
        menu.addItem(.separator())

        let hotKeyHint = hotKey.map { " (\($0.display))" } ?? ""
        menu.addItem(item(isRecording ? "Stop Dictation\(hotKeyHint)" : "Start Dictation\(hotKeyHint)", #selector(toggleRecording)))
        if isRecording || !jobs.isEmpty { menu.addItem(item("Cancel", #selector(cancel))) }
        menu.addItem(.separator())

        if let text = lastResult?.text, !text.isEmpty {
            menu.addItem(item("Copy Last: \(truncate(text, 40))", #selector(copyLast)))
        }
        if lastAudio != nil { menu.addItem(item("Retry Last Recording", #selector(retryLast))) }
        menu.addItem(item("Show History in Finder", #selector(showHistory)))
        menu.addItem(.separator())

        menu.addItem(toggle({ "Paste into Active App" }, isOn: { [unowned self] in config.pasteResult }) { [unowned self] in togglePaste() })
        menu.addItem(submenu({ [unowned self] in "Mode: \(config.mode == .live ? "Live" : "Batch")" }, modeItems()))
        menu.addItem(submenu({ "Transcription Models" }, modelItems()))
        menu.addItem(submenu({ [unowned self] in "Post-processing: \(mergerTitle(config.merger))" }, mergerItems()))
        menu.addItem(toggle({ "Launch at Login" }, isOn: { SMAppService.mainApp.status == .enabled }) { [unowned self] in toggleLaunchAtLogin() })
        menu.addItem(item("Edit Config…", #selector(editConfig)))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Transcribator", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        // The open menu shows the local settings; toggles refresh if the server had newer ones.
        sync()
    }

    private func statusLine() -> String {
        if live != nil {
            return liveText.isEmpty ? "Live: listening…" : "Live: …\(String(liveText.suffix(50)))"
        }
        if recorder.isRecording { return "Recording… press \(hotKey?.display ?? "Stop") to finish" }
        switch jobs.isEmpty ? nil : stage {
        case .preparing?: return "Preparing audio…"
        case .transcribing?: return "Transcribing with \(config.activeModels.count) models…"
        case .merging(let model)?: return "Merging with \(model)…"
        case nil: break
        }
        switch status {
        case .idle: return "Ready"
        case .done(let text): return "Done: \(truncate(text, 50))"
        case .failed(let text), .notice(let text): return truncate(text, 90)
        }
    }

    private func truncate(_ text: String, _ length: Int) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > length ? String(flat.prefix(length)) + "…" : flat
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    /// A checkmark row that keeps the menu open when clicked.
    private func toggle(
        _ title: @escaping () -> String,
        isOn: @escaping () -> Bool,
        isEnabled: @escaping () -> Bool = { true },
        action: @escaping () -> Void
    ) -> NSMenuItem {
        let item = NSMenuItem()
        let view = MenuToggleView(title: title, isOn: isOn, isEnabled: isEnabled) { [unowned self] in
            action()
            refreshToggles()
        }
        item.view = view
        toggleViews.append(view)
        return item
    }

    private func refreshToggles() {
        toggleViews.forEach { $0.refresh() }
        for (item, title) in dynamicTitles { item.title = title() }
    }

    private func submenu(_ title: @escaping () -> String, _ items: [NSMenuItem]) -> NSMenuItem {
        let item = NSMenuItem(title: title(), action: nil, keyEquivalent: "")
        let menu = NSMenu()
        menu.delegate = self
        items.forEach(menu.addItem)
        item.submenu = menu
        dynamicTitles.append((item, title))
        return item
    }

    private func modeItems() -> [NSMenuItem] {
        Mode.allCases.map { mode in
            toggle({ [unowned self] in
                switch mode {
                case .batch: "Batch — record, then \(config.activeModels.count) models + post-processing"
                case .live: "Live — \(config.liveModel) types while you speak"
                }
            }, isOn: { [unowned self] in config.mode == mode }) { [unowned self] in
                updateConfig { $0.mode = mode }
            }
        }
    }

    private func modelItems() -> [NSMenuItem] {
        let models = Config.knownModels + config.activeModels.filter { !Config.knownModels.contains($0) }
        return models.map { model in
            toggle(
                { Config.title(of: model) },
                isOn: { [unowned self] in config.activeModels.contains(model) },
                // At least one model has to stay on.
                isEnabled: { [unowned self] in config.activeModels != [model] }
            ) { [unowned self] in
                updateConfig { $0.setModel(model, enabled: !$0.activeModels.contains(model)) }
            }
        }
    }

    private func mergerItems() -> [NSMenuItem] {
        Merger.allCases.map { merger in
            toggle({ [unowned self] in
                switch merger {
                case .codex: "\(mergerTitle(merger)) — \(config.codexModel) via Codex"
                case .claude: "\(mergerTitle(merger)) — \(config.claudeModel) via Claude Code"
                case .off: "Off — use \(config.activeModels[0]) as is"
                }
            }, isOn: { [unowned self] in config.merger == merger }) { [unowned self] in
                updateConfig { $0.merger = merger }
            }
        }
    }

    private func mergerTitle(_ merger: Merger) -> String {
        switch merger {
        case .codex: return config.codexModel.contains("luna") ? "Luna" : config.codexModel
        case .claude: return config.claudeModel.contains("haiku") ? "Haiku" : config.claudeModel
        case .off: return "Off"
        }
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func togglePaste() {
        updateConfig { $0.pasteResult.toggle() }
        if config.pasteResult, !Paster.isTrusted { Paster.requestTrust() }
    }

    private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            status = .failed("Launch at Login: \(error.localizedDescription)")
        }
    }

    @objc private func editConfig() {
        if !FileManager.default.fileExists(atPath: Config.fileURL.path) {
            try? config.save()
        }
        NSWorkspace.shared.open(Config.fileURL)
    }

    @objc private func showHistory() {
        try? FileManager.default.createDirectory(at: History.directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(History.directory)
    }
}
