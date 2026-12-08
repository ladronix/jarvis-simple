import AppKit
import JarvisCore
import Observation
import ServiceManagement
import SwiftUI
import UserNotifications

/// Application state machine and glue between hotkeys, the dictation pipeline, injection and UI.
/// Everything here is MainActor; the heavy work lives in `JarvisCore` actors.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    enum State: Equatable { case idle, recording, paused, processing }

    /// The text of the most recent dictation, kept in memory only so it can be copied again from
    /// the menu: after a cancel by mistake, or when it was inserted into the wrong window.
    struct LastDictation: Equatable {
        var text: String
        var cancelled: Bool
    }

    let settings = SettingsStore.shared
    let models: ModelManager
    let hotkeys = HotkeyManager()

    private(set) var state: State = .idle {
        didSet { if oldValue != state { updatePauseHotkey() } }
    }
    private(set) var lastInsertion: InsertionStrategy?
    private(set) var lastError: String?
    private(set) var lastLatencySeconds: Double?
    private(set) var permissions: [(Permission, PermissionState)] = []
    private(set) var silentInputDetected = false
    private(set) var inputDevices: [AudioInputDevice] = []
    var hotkeyError: String?
    private(set) var lastDictation: LastDictation?
    /// Cancelled recordings whose speech is still being transcribed for `lastDictation`.
    private(set) var recoveringCount = 0

    /// Bumped on every start and cancel. A finished session only acts if its generation matches.
    private var generation: UInt64 = 0
    private var session: DictationSession?
    /// Microphone transitions (start, pause, resume, the end of a cancelled recording) run one
    /// after another: sessions share one VAD chunker and one capture device.
    private var captureQueue: Task<Void, Never>?
    private var pauseHotkeyID: UInt32?
    private var permissionTimer: Timer?
    private var onboarding: OnboardingWindowController?

    private init() {
        models = ModelManager(vadConfig: SettingsStore.shared.vadConfig)
    }

    // MARK: - Lifecycle

    func launch() {
        Log.app.info(
            "Jarvis \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?", privacy: .public) launching"
        )
        refreshPermissions()
        refreshDevices()
        registerHotkeys()
        models.load(settings.model)
        // On the first launch the notification prompt waits until onboarding is finished, so it
        // does not cover the permission explanations.
        if settings.onboardingDone { requestNotificationAuthorization() }
        offerMoveToApplicationsIfNeeded()

        let missing = permissions.contains { $0.1 != .granted }
        if !settings.onboardingDone || missing {
            showOnboarding()
        }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshPermissions() }
        }
    }

    func shutdown() {
        hotkeys.unregisterAll()
        Task { await session?.cancel() }
    }

    // MARK: - Status for the menu bar

    /// Status-item image. Template (system-tinted) when idle, red microphone while recording,
    /// orange waveform while the last chunk is being transcribed and inserted.
    var menuBarImage: NSImage {
        let config = NSImage.SymbolConfiguration(textStyle: .body, scale: .large)
        switch state {
        case .idle:
            let name = permissionsMissing ? "exclamationmark.triangle" : (models.status.isReady ? "mic" : "mic.slash")
            let image = NSImage(systemSymbolName: name, accessibilityDescription: statusText)!
                .withSymbolConfiguration(config)!
            image.isTemplate = true
            return image
        case .recording:
            return Self.tintedSymbol("mic.fill", color: .systemRed, config: config, description: statusText)
        case .paused:
            return Self.tintedSymbol("pause.fill", color: .systemYellow, config: config, description: statusText)
        case .processing:
            return Self.tintedSymbol("waveform", color: .systemOrange, config: config, description: statusText)
        }
    }

    private static func tintedSymbol(
        _ name: String, color: NSColor, config: NSImage.SymbolConfiguration, description: String
    ) -> NSImage {
        let palette = config.applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description)!
            .withSymbolConfiguration(palette)!
        image.isTemplate = false
        return image
    }

    var statusSymbol: String {
        switch state {
        case .idle: return permissionsMissing ? "mic.badge.xmark" : (models.status.isReady ? "mic" : "mic.slash")
        case .recording: return "mic.fill"
        case .paused: return "pause.fill"
        case .processing: return "waveform"
        }
    }

    var statusText: String {
        switch state {
        case .idle:
            if permissionsMissing { return "Permissions needed" }
            if needsRelaunchForPermissions { return "Restart needed to apply permissions" }
            return models.status.isReady ? "Ready" : models.status.label
        case .recording: return "Recording…"
        case .paused: return "Paused (microphone off)"
        case .processing: return "Transcribing…"
        }
    }

    var permissionsMissing: Bool { permissions.contains { $0.1 != .granted } }

    // MARK: - Recording control

    /// Start a recording, or continue a paused one.
    func start() {
        if state == .paused {
            resume()
            return
        }
        guard state == .idle else { return }
        guard let transcriber = models.transcriber, let chunker = models.chunker else {
            notify(title: "Model not ready", body: models.status.label)
            Sounds.play(.error)
            return
        }
        guard Permissions.state(of: .microphone) != .denied else {
            notify(
                title: "Microphone access denied",
                body: "Enable Jarvis in System Settings → Privacy & Security → Microphone.")
            showOnboarding()
            return
        }

        generation += 1
        let gen = generation
        let device = AudioDevices.recordingDevice(
            uid: settings.deviceUID, name: settings.deviceName, preferBuiltIn: settings.preferBuiltInMic)
        let session = DictationSession(
            transcriber: transcriber,
            chunker: chunker,
            hint: settings.languageHint,
            prompt: settings.glossary.isEmpty ? nil : settings.glossary,
            device: device
        )
        self.session = session
        lastError = nil
        silentInputDetected = false
        state = .recording
        if settings.startSound { Sounds.play(.start) }

        let begun = enqueueCapture { [weak self] in
            do {
                try await session.start()
            } catch {
                guard let self, gen == self.generation else { return }
                self.state = .idle
                self.session = nil
                self.lastError = String(describing: error)
                Sounds.play(.error)
                self.notify(title: "Could not start recording", body: String(describing: error))
            }
        }
        Task {
            await begun.value
            guard gen == self.generation, self.session === session else { return }
            for await event in session.events {
                guard gen == self.generation else { break }
                switch event {
                case .partial: break
                case .chunk(let index, _, let audio, let decode):
                    Log.pipeline.debug(
                        "chunk \(index) \(audio, format: .fixed(precision: 1)) s audio in \(decode, format: .fixed(precision: 2)) s"
                    )
                case .silentInput:
                    self.silentInputDetected = true
                    self.notify(
                        title: "Microphone is silent",
                        body: "All-zero audio for 2 s. Check the input device and Microphone permission.")
                case .captureFailed(let message):
                    self.lastError = message
                    self.notify(title: "No audio from the microphone", body: message)
                    Sounds.play(.error)
                    self.cancel()
                }
            }
        }
    }

    /// Turn the microphone off and keep what was said. Start or Pause continues the same text,
    /// Stop inserts it, Cancel drops it.
    func pause() {
        guard state == .recording, let session else { return }
        state = .paused
        if settings.startSound { Sounds.play(.pause) }
        enqueueCapture { await session.pause() }
    }

    func resume() {
        guard state == .paused, let session else { return }
        let gen = generation
        lastError = nil
        state = .recording
        if settings.startSound { Sounds.play(.start) }
        enqueueCapture { [weak self] in
            do {
                try await session.resume()
            } catch {
                guard let self, gen == self.generation, self.state == .recording else { return }
                // Still paused: the text so far is not lost and Stop inserts it.
                self.state = .paused
                self.lastError = String(describing: error)
                Sounds.play(.error)
                self.notify(title: "Could not resume recording", body: String(describing: error))
            }
        }
    }

    func togglePause() {
        switch state {
        case .recording: pause()
        case .paused: resume()
        case .idle, .processing: break
        }
    }

    func stop() {
        guard state == .recording || state == .paused, let session else { return }
        let gen = generation
        state = .processing
        let clock = ContinuousClock()
        let started = clock.now
        let released = enqueueCapture { await session.stopCapture() }
        Task {
            await released.value
            let text = await session.finish()
            guard gen == self.generation else {
                // Cancelled while transcribing: nothing is inserted, the text stays recoverable.
                self.keep(text, cancelled: true)
                return
            }
            self.session = nil
            await self.deliver(text)
            self.lastLatencySeconds =
                Double((clock.now - started).components.seconds) + Double((clock.now - started).components.attoseconds)
                / 1e18
            self.state = .idle
        }
    }

    /// Stop without inserting anything. The speech is still transcribed in the background and
    /// offered in the menu ("Copy cancelled dictation"), in case the cancel was a mistake.
    func cancel() {
        guard state != .idle, let session else { return }
        let wasProcessing = state == .processing
        generation += 1
        self.session = nil
        state = .idle
        Sounds.play(.cancel)
        guard !wasProcessing else { return }  // the stop task hands its text to `keep`
        recoveringCount += 1
        let released = enqueueCapture { await session.stopCapture() }
        Task {
            await released.value
            let text = await session.finish()
            self.recoveringCount -= 1
            self.keep(text, cancelled: true)
        }
    }

    func toggle() {
        switch state {
        case .idle, .paused: start()
        case .recording: stop()
        case .processing: break
        }
    }

    /// Run a microphone transition after the ones already queued.
    @discardableResult
    private func enqueueCapture(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = captureQueue
        let task = Task {
            await previous?.value
            await operation()
        }
        captureQueue = task
        return task
    }

    // MARK: - Last dictation

    private func keep(_ text: String, cancelled: Bool) {
        guard !text.isEmpty else { return }
        lastDictation = LastDictation(text: text, cancelled: cancelled)
    }

    func copyLastDictation() {
        guard let lastDictation else { return }
        copyToClipboard(lastDictation.text)
        if settings.completionSound { Sounds.play(.done) }
    }

    func forgetLastDictation() { lastDictation = nil }

    // MARK: - Delivery

    private func deliver(_ text: String) async {
        guard !text.isEmpty else {
            lastInsertion = nil
            notify(title: "Nothing recognized", body: "No speech was detected.")
            return
        }
        keep(text, cancelled: false)
        switch settings.insertionMode {
        case .copyOnly:
            copyToClipboard(text)
            lastInsertion = .clipboard
        case .insert, .insertAndCopy:
            let report = await TextInjector.insert(text)
            lastInsertion = report.strategy
            if report.strategy == .clipboard {
                let blockedByPermission = report.attempts.contains { $0.1.contains("Accessibility not granted") }
                if blockedByPermission {
                    refreshPermissions()
                    if needsRelaunchForPermissions {
                        notify(
                            title: "Copied to clipboard. Restart Jarvis to insert at the cursor",
                            body:
                                "Accessibility was granted after Jarvis started; macOS applies it on the next launch. Use “Restart Jarvis” in the menu."
                        )
                    } else {
                        notify(
                            title: "Copied to clipboard. Accessibility needed",
                            body:
                                "Allow Jarvis under System Settings → Privacy & Security → Accessibility to insert at the cursor."
                        )
                        showOnboarding()
                    }
                } else {
                    notify(
                        title: "Copied to clipboard",
                        body:
                            "Could not insert into \(report.target.split(separator: " (").first ?? "the app"). Press ⌘V to paste."
                    )
                }
            } else if settings.insertionMode == .insertAndCopy {
                copyToClipboard(text)
            }
            Log.inject.info(
                "delivered via \(report.strategy.rawValue, privacy: .public) in \(String(describing: report.elapsed), privacy: .public)"
            )
        }
        if settings.completionSound { Sounds.play(.done) }
    }

    private func copyToClipboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    // MARK: - Settings actions

    func selectLanguage(_ id: String) { settings.language = id }

    func selectModel(_ model: WhisperModel) {
        settings.modelKey = model.id
        models.load(model)
    }

    /// A failed load that is not about the network or disk space may be a damaged download.
    var canRedownload: Bool {
        if case .other = models.lastFailure { return true }
        return false
    }

    func redownloadModel() { models.redownload(settings.model) }

    func selectDevice(_ device: AudioInputDevice?) {
        settings.deviceUID = device?.uid
        settings.deviceName = device?.name
    }

    func applyVADSettings() { models.updateVAD(settings.vadConfig) }

    func refreshDevices() { inputDevices = AudioDevices.inputDevices() }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                lastError = "Launch at login: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Hotkeys

    func registerHotkeys() {
        hotkeys.unregisterAll()
        pauseHotkeyID = nil
        var bindings: [(String, Hotkey, HotkeyManager.Handler)] = [
            ("Start", settings.hotkeyStart, { [weak self] phase in if phase == .pressed { self?.start() } }),
            ("Stop", settings.hotkeyStop, { [weak self] phase in if phase == .pressed { self?.stop() } }),
            ("Cancel", settings.hotkeyCancel, { [weak self] phase in if phase == .pressed { self?.cancel() } }),
        ]
        if settings.pushToTalkEnabled {
            bindings.append(
                ("Hold to talk", settings.hotkeyPushToTalk, { [weak self] phase in self?.pushToTalk(phase) }))
        }
        // Each shortcut on its own: one combination taken by another app must not disable the rest.
        var failures: [String] = []
        for (name, hotkey, handler) in bindings {
            do {
                _ = try hotkeys.register(hotkey, handler: handler)
            } catch {
                failures.append("\(name) (\(hotkey.display)): \(error)")
                Log.hotkey.error("\(name, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        hotkeyError = failures.isEmpty ? nil : failures.joined(separator: "\n")
        updatePauseHotkey()
    }

    /// The pause shortcut is held only while a recording is active, so its combination (⌘/ by
    /// default) stays free for other apps the rest of the time.
    private func updatePauseHotkey() {
        let wanted = state == .recording || state == .paused
        if wanted, pauseHotkeyID == nil {
            do {
                pauseHotkeyID = try hotkeys.register(settings.hotkeyPause) { [weak self] phase in
                    if phase == .pressed { self?.togglePause() }
                }
            } catch {
                Log.hotkey.error("Pause: \(String(describing: error), privacy: .public)")
                notify(
                    title: "Pause shortcut not available",
                    body:
                        "\(settings.hotkeyPause.display) is taken by another app. Use the menu, or change it in Settings → Hotkeys."
                )
            }
        } else if !wanted, let id = pauseHotkeyID {
            hotkeys.unregister(id)
            pauseHotkeyID = nil
        }
    }

    /// Release all global shortcuts while the Settings recorder listens for a new combination.
    func suspendHotkeys() {
        hotkeys.unregisterAll()
        pauseHotkeyID = nil
    }

    /// Whether another action already uses this combination.
    func isHotkeyInUse(_ hotkey: Hotkey) -> Bool {
        var used = [settings.hotkeyStart, settings.hotkeyStop, settings.hotkeyCancel, settings.hotkeyPause]
        if settings.pushToTalkEnabled { used.append(settings.hotkeyPushToTalk) }
        return used.contains(hotkey)
    }

    /// Hold to record, release to insert. A tap shorter than 300 ms is treated as accidental.
    private var pushToTalkPressedAt: ContinuousClock.Instant?
    private var pushToTalkActive = false

    private func pushToTalk(_ phase: HotkeyManager.Phase) {
        switch phase {
        case .pressed:
            guard state == .idle, !pushToTalkActive else { return }
            pushToTalkActive = true
            pushToTalkPressedAt = ContinuousClock.now
            start()
        case .released:
            guard pushToTalkActive else { return }
            pushToTalkActive = false
            let held = pushToTalkPressedAt.map { ContinuousClock.now - $0 } ?? .zero
            pushToTalkPressedAt = nil
            if state == .recording {
                if held < .milliseconds(300) { cancel() } else { stop() }
            }
        }
    }

    // MARK: - Permissions & onboarding

    /// True when Accessibility is granted but this process still cannot post keyboard events:
    /// macOS caches that decision at launch, so a grant made while Jarvis runs needs a relaunch.
    private(set) var needsRelaunchForPermissions = false

    func refreshPermissions() {
        permissions = Permissions.summary()
        let axGranted = permissions.first { $0.0 == .accessibility }?.1 == .granted
        if axGranted, !Permissions.canPostEvents {
            _ = CGRequestPostEventAccess()
            needsRelaunchForPermissions = !Permissions.canPostEvents
        } else {
            needsRelaunchForPermissions = false
        }
    }

    /// Start a fresh instance and quit this one (used after permissions change).
    func relaunch() {
        let url = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    func requestPermission(_ p: Permission) {
        Task {
            _ = await Permissions.request(p)
            refreshPermissions()
        }
    }

    func showOnboarding() {
        if onboarding == nil { onboarding = OnboardingWindowController(model: self) }
        onboarding?.show()
    }

    func finishOnboarding() {
        settings.onboardingDone = true
        onboarding?.close()
        requestNotificationAuthorization()
    }

    // MARK: - Install location

    /// Running from the mounted disk image (or a translocated copy) breaks once the image is
    /// ejected and confuses permissions and launch at login. Offer to move to Applications.
    private func offerMoveToApplicationsIfNeeded() {
        let path = Bundle.main.bundlePath
        guard path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/") else { return }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Move Jarvis Simple to Applications?"
        alert.informativeText =
            "Jarvis is running from the disk image. Move it to the Applications folder so it keeps working after the disk image is ejected and permissions stay in place."
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Not Now")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let fm = FileManager.default
        let system = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let user = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        let folder = fm.isWritableFile(atPath: system.path) ? system : user
        let destination = folder.appendingPathComponent(Bundle.main.bundleURL.lastPathComponent)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            if fm.fileExists(atPath: destination.path) {
                try fm.trashItem(at: destination, resultingItemURL: nil)
            }
            try fm.copyItem(at: Bundle.main.bundleURL, to: destination)
        } catch {
            lastError = "Could not move to \(folder.path): \(error.localizedDescription)"
            Log.app.error("move to Applications failed: \(String(describing: error), privacy: .public)")
            return
        }
        Log.app.info("moved to \(folder.path, privacy: .private)")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: destination, configuration: configuration) { _, _ in
            Task { @MainActor in NSApp.terminate(nil) }
        }
    }

    /// Issue tracker on GitHub. Pre-fills the environment so reporters do not have to.
    static let issuesURL = URL(string: "https://github.com/ladronix/jarvis-simple/issues")!

    /// Remove every downloaded model and quit; the next launch downloads again. Used to clean up
    /// before uninstalling.
    func deleteModelsAndQuit() {
        models.unload()
        ModelManager.deleteAllModels()
        NSApp.terminate(nil)
    }

    func reportIssue() {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let body = """
            **What happened**


            **Expected**


            ---
            Jarvis Simple \(version) · \(os) · model \(settings.model.variant) · engine \(models.status.label)
            """
        var components = URLComponents(
            url: Self.issuesURL.appendingPathComponent("new"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "body", value: body)]
        NSWorkspace.shared.open(components.url ?? Self.issuesURL)
    }

    // MARK: - Notifications

    private func requestNotificationAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { Log.app.notice("notification failed: \(error.localizedDescription, privacy: .public)") }
        }
    }
}
