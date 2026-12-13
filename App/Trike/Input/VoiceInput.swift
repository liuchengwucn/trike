import AVFAudio
import Speech
import TrikeClient
import TrikeSession
import UIKit

/// Hold to talk: on-device speech recognition into text for the compose box. Audio
/// never leaves the phone (`requiresOnDeviceRecognition`); a language without on-device
/// recognition is reported (`unsupported`), never sent to a server instead.
///
/// The first press asks for the microphone and speech recognition and records nothing; the next
/// one listens. While listening the audio session is `.record` / `.measurement`; every way out
/// (`finish`, `cancel`, a failed start, an interruption, the app leaving the foreground) puts the
/// session back as it was (`restoreAudioSession`). The recognized text is never logged.
@MainActor
@Observable
final class VoiceInput {
    enum State: Equatable {
        case idle
        /// The first use: the permission prompts are up; nothing is recorded during this press.
        case asking
        case listening
        /// Released: the final text is on its way (at most `finalWait`).
        case finishing
        /// The language has no on-device recognition here; its name in the user's language.
        case unsupported(String)
        /// Microphone or speech recognition access is off.
        case denied
        /// Speech recognition is restricted on this device (Screen Time, a profile): Settings
        /// cannot turn it on for the app.
        case restricted
        /// Recognition could not start (the recognizer is unavailable, no audio input).
        case failed
    }

    private(set) var state: State = .idle
    /// What has been recognized so far (partial results, then the final one).
    private(set) var text = ""
    /// The finger is past the cancel line: a release now cancels.
    var releaseCancels = false

    /// Whether the overlay above the dock has something to show.
    var overlayShown: Bool {
        switch state {
        case .listening, .finishing, .unsupported, .failed, .restricted: true
        case .idle, .asking, .denied: false
        }
    }

    /// How long a release waits for the final result before it takes the last partial one.
    static let finalWait: Duration = .seconds(1)
    /// How long a message (unsupported, failed, restricted) stays after the finger lifts.
    static let messageLinger: Duration = .milliseconds(2500)

    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    /// The audio session as it was before `.record`, put back by `restoreAudioSession`.
    @ObservationIgnored private var savedSession:
        (
            category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions,
            haptics: Bool
        )?
    @ObservationIgnored private var sessionActive = false
    /// Bumped by every start and every way out, so a late callback of an earlier run is ignored.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var gotFinal = false
    @ObservationIgnored private var finalWaiter: (generation: Int, continuation: CheckedContinuation<Void, Never>)?
    @ObservationIgnored private var messageDismissal: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var observers: [any NSObjectProtocol] = []

    /// Cheap (a page makes one each time its view is built): the observers come with the first
    /// press (`observe`).
    init() {}

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    private func observe() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let stops: [Notification.Name] = [
            AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification,
            UIApplication.willResignActiveNotification,
        ]
        for name in stops {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.interrupted() }
                })
        }
    }

    // MARK: start, finish, cancel

    /// A press began: listens in `locale` (see `preferredLocale()`), or asks for the permissions
    /// the first time, or reports why it cannot (`denied`, `restricted`, `unsupported`, `failed`).
    /// Ignored while a release is still finishing (its text is on the way).
    func start(locale: Locale) {
        guard state != .finishing else { return }
        observe()
        cancel()
        generation += 1
        let run = generation
        let speech = SFSpeechRecognizer.authorizationStatus()
        let microphone = AVAudioApplication.shared.recordPermission
        if speech == .notDetermined || microphone == .undetermined {
            state = .asking
            Task {
                if speech == .notDetermined { _ = await Self.requestSpeechAuthorization() }
                if microphone == .undetermined { _ = await AVAudioApplication.requestRecordPermission() }
                // Answered: the next press listens (or, if refused, explains).
                if run == self.generation, self.state == .asking { self.state = .idle }
            }
            return
        }
        guard speech != .restricted else {
            state = .restricted
            return
        }
        guard speech == .authorized, microphone == .granted else {
            state = .denied
            return
        }
        let matched = Dictation.speechLocale(
            for: locale, among: SFSpeechRecognizer.supportedLocales(), deviceRegion: Locale.current.region,
            supportsOnDevice: { SFSpeechRecognizer(locale: $0)?.supportsOnDeviceRecognition == true })
        guard let matched, let recognizer = SFSpeechRecognizer(locale: matched) else {
            state = .unsupported(Self.languageName(locale))
            return
        }
        guard recognizer.isAvailable else {
            state = .failed
            return
        }
        do {
            try begin(recognizer, run: run)
            state = .listening
        } catch {
            TrikeLog.log("voice", "recognition did not start")
            teardown()
            state = .failed
        }
    }

    /// The finger lifted: stops listening and returns the text (the final result, or the last
    /// partial one after `finalWait`), trimmed; empty when nothing was heard or nothing ran.
    func finish() async -> String {
        guard state == .listening else {
            if state == .asking || state == .finishing { cancel() }
            return ""
        }
        state = .finishing
        releaseCancels = false
        let run = generation
        stopAudio()
        if !gotFinal, task != nil {
            await withCheckedContinuation { continuation in
                finalWaiter = (run, continuation)
                Task { [weak self] in
                    try? await Task.sleep(for: Self.finalWait)
                    self?.resumeWaiter(run)
                }
            }
        }
        // Cancelled while waiting (`cancel` cleaned up already).
        guard run == generation else { return "" }
        let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        cancel()
        return result
    }

    /// Stops without a result (a slide up, the gesture cancelled, the page gone) and clears any
    /// message. Safe to call in any state.
    func cancel() {
        generation += 1
        messageDismissal?.cancel()
        messageDismissal = nil
        if let waiter = finalWaiter {
            finalWaiter = nil
            waiter.continuation.resume()
        }
        teardown()
        text = ""
        releaseCancels = false
        gotFinal = false
        if state != .idle { state = .idle }
    }

    /// A message (unsupported, failed, denied) goes away after `messageLinger`, unless a new
    /// press comes first.
    func dismissMessageLater() {
        messageDismissal?.cancel()
        let run = generation
        messageDismissal = Task { [weak self] in
            try? await Task.sleep(for: Self.messageLinger)
            guard !Task.isCancelled, let self, run == self.generation else { return }
            self.cancel()
        }
    }

    // MARK: recognition

    private func begin(_ recognizer: SFSpeechRecognizer, run: Int) throws {
        let session = AVAudioSession.sharedInstance()
        savedSession = (
            session.category, session.mode, session.categoryOptions, session.allowHapticsAndSystemSoundsDuringRecording
        )
        try session.setCategory(.record, mode: .measurement)
        // The start haptic (and the cancel line's) still play while the microphone records.
        try session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try session.setActive(true)
        sessionActive = true

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        self.request = request

        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw VoiceInputError.noAudioInput }
        Self.installTap(on: input, format: format, feeding: request)
        engine.prepare()
        try engine.start()

        gotFinal = false
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            // Only plain values cross over; the text itself is never logged.
            let text = result?.bestTranscription.formattedString
            let done = (result?.isFinal ?? false) || error != nil
            Task { @MainActor in self?.received(text, done: done, run: run) }
        }
    }

    /// The microphone's buffers into the request, on the audio thread: nothing here may touch the
    /// main actor.
    nonisolated private static func installTap(
        on node: AVAudioInputNode, format: AVAudioFormat, feeding request: SFSpeechAudioBufferRecognitionRequest
    ) {
        nonisolated(unsafe) let request = request
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
    }

    private func received(_ newText: String?, done: Bool, run: Int) {
        guard run == generation else { return }
        if let newText, !newText.isEmpty { text = newText }
        guard done else { return }
        gotFinal = true
        // Broken off while held (an error): the audio stops; what was heard stays for the release.
        if state == .listening { stopAudio() }
        resumeWaiter(run)
    }

    private func resumeWaiter(_ run: Int) {
        guard let waiter = finalWaiter, waiter.generation == run else { return }
        finalWaiter = nil
        waiter.continuation.resume()
    }

    /// The microphone stops and the session is given back; the recognizer finishes what it has.
    private func stopAudio() {
        if let engine {
            if engine.isRunning { engine.stop() }
            engine.inputNode.removeTap(onBus: 0)
            self.engine = nil
        }
        request?.endAudio()
        restoreAudioSession()
    }

    /// Everything stops: the microphone, the recognizer, the audio session.
    private func teardown() {
        stopAudio()
        task?.cancel()
        task = nil
        request = nil
    }

    /// Deactivates the session (other apps' audio resumes) and puts back the category it had.
    private func restoreAudioSession() {
        let session = AVAudioSession.sharedInstance()
        if sessionActive {
            sessionActive = false
            do {
                try session.setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                TrikeLog.log("voice", "audio session did not deactivate")
            }
        }
        if let saved = savedSession {
            savedSession = nil
            do {
                try session.setCategory(saved.category, mode: saved.mode, options: saved.options)
                try session.setAllowHapticsAndSystemSoundsDuringRecording(saved.haptics)
            } catch {
                TrikeLog.log("voice", "audio session category not restored")
            }
        }
    }

    /// An audio interruption (a call, Siri), a media services reset, or the app leaving the
    /// foreground: whatever runs is dropped.
    private func interrupted() {
        switch state {
        case .listening, .finishing: cancel()
        default: break
        }
    }

    // MARK: language

    /// The language to listen in: the input language of the keyboard that has the keyboard now
    /// (the terminal with a hardware keyboard), else of the last one that did
    /// (`KeyboardLanguage`), else the first preferred language in the device's region, else the
    /// system's locale.
    static func preferredLocale() -> Locale {
        if let language = KeyboardLanguage.current() ?? KeyboardLanguage.shared.last {
            return Locale(identifier: language)
        }
        if let preferred = Locale.preferredLanguages.first {
            var components = Locale.Components(identifier: preferred)
            if components.region == nil { components.region = Locale.current.region }
            return Locale(components: components)
        }
        return Locale.current
    }

    /// `locale`'s language in the user's language ("Welsh", "威尔士语").
    static func languageName(_ locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier)
            ?? locale.language.languageCode.flatMap { Locale.current.localizedString(forLanguageCode: $0.identifier) }
            ?? locale.identifier
    }

    private nonisolated static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
    }

    #if DEBUG
        /// The heard text the debug states show (`TRIKE_DEBUG_VOICE_TEXT`, for screenshots in
        /// another language).
        private static var debugText: String {
            DebugLaunch.current.voiceText ?? "Run the tests again and fix the failing snapshot"
        }

        /// `TRIKE_DEBUG_VOICE`: the overlay as a press would show it, nothing recorded.
        func showDebugState(_ name: String) {
            switch name {
            case "listening":
                state = .listening
                text = Self.debugText
            case "cancel":
                state = .listening
                text = Self.debugText
                releaseCancels = true
            case "restricted":
                state = .restricted
            case "unsupported":
                state = .unsupported(Self.languageName(Locale(identifier: "cy-GB")))
            case "empty":
                state = .listening
            default:
                break
            }
        }
    #endif
}

private enum VoiceInputError: Error {
    case noAudioInput
}

/// The input language of the keyboard last in use (`UITextInputMode.primaryLanguage`, e.g.
/// "zh-Hans"), followed from launch: read from the first responder whenever a keyboard shows or
/// its input mode changes. The mic is in the dock, which shows while the software keyboard is
/// down, so the language the user last typed in is the one to listen for.
@MainActor
final class KeyboardLanguage {
    static let shared = KeyboardLanguage()

    private(set) var last: String?
    private var observers: [any NSObjectProtocol] = []

    private init() {}

    /// At launch (`AppModel`).
    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [UITextInputMode.currentInputModeDidChangeNotification, UIResponder.keyboardDidShowNotification] {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated {
                        if let language = KeyboardLanguage.current() { KeyboardLanguage.shared.last = language }
                    }
                })
        }
    }

    /// The first responder's input language now; nil without one, or for dictation and emoji.
    static func current() -> String? {
        FirstResponder.find()
        let language = FirstResponder.found?.textInputMode?.primaryLanguage
        FirstResponder.found = nil
        guard let language, language != "dictation", language != "emoji" else { return nil }
        return language
    }
}

/// Finds the first responder: an action sent to nil goes to it.
@MainActor
private enum FirstResponder {
    static weak var found: UIResponder?

    static func find() {
        found = nil
        UIApplication.shared.sendAction(#selector(UIResponder.trikeVoiceFindFirstResponder(_:)), to: nil, from: nil, for: nil)
    }
}

extension UIResponder {
    @objc fileprivate func trikeVoiceFindFirstResponder(_ sender: Any?) {
        FirstResponder.found = self
    }
}
