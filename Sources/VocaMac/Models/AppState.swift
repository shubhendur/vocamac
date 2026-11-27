// AppState.swift
// VocaMac
//
// Central observable state for the entire application.
// All UI and services react to changes in AppState.

import Foundation
import SwiftUI
import Combine
import ServiceManagement

// MARK: - Enums

/// Application status representing the current state of the transcription pipeline
enum AppStatus: String {
    case idle          // Ready for input, not recording
    case recording     // Actively capturing microphone audio
    case processing    // Transcribing audio via WhisperKit
    case error         // Something went wrong
}

/// How recording is activated by the user
enum ActivationMode: String, CaseIterable, Codable, Identifiable {
    case pushToTalk       // Hold key to record, release to stop
    case doubleTapToggle  // Double-tap key to start/stop

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .pushToTalk:      return "Push to Talk (Hold)"
        case .doubleTapToggle: return "Double-Tap Toggle"
        }
    }

    var description: String {
        switch self {
        case .pushToTalk:
            return "Hold the hotkey to record. Release to stop and transcribe."
        case .doubleTapToggle:
            return "Double-tap the hotkey to start recording. Double-tap again to stop."
        }
    }
}

/// Where transcription audio is captured from.
enum AudioCaptureSource: String, CaseIterable, Codable, Identifiable {
    case microphone   // Laptop mic (your voice)
    case systemAudio  // Speaker output (what the Mac plays)
    case both         // Mic + system audio mixed together

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .microphone:  return "Microphone"
        case .systemAudio: return "System Audio (Speaker)"
        case .both:        return "Microphone + System Audio"
        }
    }

    var description: String {
        switch self {
        case .microphone:
            return "Transcribe your voice from the microphone."
        case .systemAudio:
            return "Transcribe audio playing through your Mac (calls, videos). Requires Screen Recording permission."
        case .both:
            return "Transcribe your voice and system audio together — useful for meetings. Requires Screen Recording permission."
        }
    }

    /// Whether this source needs ScreenCaptureKit (and Screen Recording permission).
    var needsSystemAudio: Bool { self != .microphone }

    /// Whether this source needs the microphone.
    var needsMicrophone: Bool { self != .systemAudio }
}

/// Permission status for system permissions
enum PermissionStatus: String {
    case notDetermined
    case granted
    case denied
}

// MARK: - AppState

@MainActor
final class AppState: ObservableObject {

    // MARK: - Published State

    /// Current application status
    @Published var appStatus: AppStatus = .idle

    /// Whether the app is actively recording audio
    @Published var isRecording: Bool = false

    /// Current audio input level (0.0 - 1.0) for visual feedback
    @Published var audioLevel: Float = 0.0

    /// The most recent transcription result
    @Published var lastTranscription: VocaTranscription?

    // MARK: - File Transcription State

    /// Whether a file transcription is currently running.
    @Published var fileTranscriptionInProgress = false
    /// Status text shown while a file is being transcribed.
    @Published var fileTranscriptionStatus: String = ""
    /// The transcribed text of the most recently processed file.
    @Published var fileTranscriptionResult: String = ""
    /// Error message from the last file transcription, if any.
    @Published var fileTranscriptionError: String?
    /// Name of the file most recently transcribed.
    @Published var fileTranscriptionFileName: String = ""

    /// Error message to display, if any
    @Published var errorMessage: String?

    /// Currently loaded/active whisper model info
    @Published var currentModel: WhisperModelInfo?

    /// All available models and their statuses
    @Published var availableModels: [WhisperModelInfo] = []

    /// Microphone permission status
    @Published var micPermission: PermissionStatus = .notDetermined

    /// Accessibility permission status
    @Published var accessibilityPermission: PermissionStatus = .notDetermined

    /// Input Monitoring permission status
    @Published var inputMonitoringPermission: PermissionStatus = .notDetermined

    /// Detected system capabilities
    @Published var systemCapabilities: SystemCapabilities?

    /// WhisperKit's recommended model for this device
    @Published var deviceRecommendedModel: String?

    /// Active ASR engine, derived from the currently selected model so that
    /// picking a Parakeet model in the list switches the engine automatically.
    var activeEngine: AsrEngine {
        ModelSize(rawValue: selectedModelSize)?.engine ?? .whisper
    }

    /// Whether Parakeet is supported on this macOS version
    var isParakeetSupported: Bool {
        ParakeetAsrService.isMacOSVersionSupported()
    }

    /// Whether the active engine + settings enable live (streaming) transcription.
    var isLiveModeActive: Bool {
        liveTranscriptionEnabled && (activeEngine != .parakeet || isParakeetSupported)
    }

    // MARK: - User Settings (persisted via UserDefaults)

    @AppStorage("vocamac.hasCompletedOnboarding") var hasCompletedOnboarding: Bool = false
    @AppStorage("vocamac.activationMode") var activationMode: ActivationMode = .pushToTalk
    @AppStorage("vocamac.hotKeyCode") var hotKeyCode: Int = 61  // Right Option
    @AppStorage("vocamac.doubleTapThreshold") var doubleTapThreshold: Double = 0.4
    @AppStorage("vocamac.silenceThreshold") var silenceThreshold: Double = 0.01
    @AppStorage("vocamac.silenceDuration") var silenceDuration: Double = 3.0
    @AppStorage("vocamac.autoStopOnSilenceEnabled") var autoStopOnSilenceEnabled: Bool = false

    /// Safety backstop for recording length. Not user-configurable — VAD/silence
    /// (or releasing the key in push-to-talk) is the normal way recording ends;
    /// this only guards against a lost key-up or a runaway session.
    let maxRecordingSeconds: TimeInterval = 1800  // 30 minutes

    /// User-configurable "turn the mic off after N seconds with no speech".
    /// Measured from the last detected speech, not from recording start, so
    /// continuous speech never triggers it.
    @AppStorage("vocamac.autoMicOffEnabled") var autoMicOffEnabled: Bool = false
    @AppStorage("vocamac.autoMicOffSeconds") var autoMicOffSeconds: Double = 120

    /// Silence (no-speech) time after which the mic turns off, or nil if off.
    var effectiveAutoMicOffSeconds: TimeInterval? {
        guard autoMicOffEnabled, autoMicOffSeconds > 0 else { return nil }
        return min(max(autoMicOffSeconds, 5), maxRecordingSeconds)
    }
    @AppStorage("vocamac.selectedModelSize") var selectedModelSize: String = ModelSize.tiny.rawValue
    @AppStorage("vocamac.selectedLanguage") var selectedLanguage: String = "auto"
    @AppStorage("vocamac.selectedEngine") var selectedEngine: String = AsrEngine.whisper.rawValue
    @AppStorage("vocamac.launchAtLogin") var launchAtLogin: Bool = false
    @AppStorage("vocamac.preserveClipboard") var preserveClipboard: Bool = true
    @AppStorage("vocamac.soundEffectsEnabled") var soundEffectsEnabled: Bool = true
    @AppStorage("vocamac.showCursorIndicator") var showCursorIndicator: Bool = true
    @AppStorage("vocamac.translationEnabled") var translationEnabled: Bool = false
    @AppStorage("vocamac.liveTranscriptionEnabled") var liveTranscriptionEnabled: Bool = false
    @AppStorage("vocamac.vadBackend") var vadBackend: String = VadBackend.silero.rawValue
    @AppStorage("vocamac.audioCaptureSource") var audioCaptureSource: AudioCaptureSource = .microphone
    @AppStorage("vocamac.logLevel") var logLevel: String = "info"

    // MARK: - Services

    let audioEngine = AudioEngine()
    let whisperService = WhisperService()
    let parakeetService = ParakeetAsrService()
    let speechSegmenter = SpeechSegmenter()
    let tenVadSegmenter = TenVadSegmenter()

    /// Neural VAD backend that drives live segmentation.
    var activeSegmenter: SpeechSegmenting {
        VadBackend(rawValue: vadBackend) == .tenVad ? tenVadSegmenter : speechSegmenter
    }
    let textInjector = TextInjector()
    let hotKeyManager = HotKeyManager()
    let modelManager = ModelManager()
    let soundManager = SoundManager()
    let cursorOverlay = CursorOverlayManager()

    // MARK: - Private

    private var cancellables = Set<AnyCancellable>()

    /// Whether the current recording is running in live (streaming) mode.
    private var isLiveSession = false

    /// Whether the current live session uses Silero VAD (vs. the energy fallback).
    private var liveUsingNeuralVad = false

    /// Tail of the serialized live-chunk transcription chain (keeps segments
    /// transcribing and injecting strictly in order).
    private var liveChunkTail: Task<Void, Never>?

    /// Recent text injected in this live session, passed to Whisper as a
    /// prompt so each chunk is decoded with the preceding sentence as context.
    private var liveContext: String = ""

    /// Timer that periodically polls permissions until all are granted.
    /// Accessibility and Input Monitoring don't have callback-based APIs,
    /// so we must poll to detect when the user grants them in System Settings.
    private var permissionPollTimer: Timer?

    // MARK: - Initialization

    /// Whether `performStartup()` has already run. Guards against duplicate calls
    /// if SwiftUI re-evaluates the body of the `App` struct.
    private var hasStarted = false

    init() {
        VocaLogger.info(.appState, "Initializing...")
        syncLaunchAtLogin()
        setupServices()
        // NOTE: performStartup() is NOT called here. SwiftUI may instantiate
        // AppState more than once (the discarded instance's deinit tears down
        // the event tap that the surviving instance just created). Instead,
        // startup is triggered from onAppear/task in VocaMacApp to ensure it
        // only runs on the instance SwiftUI actually keeps.
    }

    /// Called once from the SwiftUI lifecycle to complete initialization.
    /// Safe to call multiple times — only the first call takes effect.
    func triggerStartupIfNeeded() {
        guard !hasStarted else {
            VocaLogger.debug(.appState, "triggerStartupIfNeeded called again — skipping (already started)")
            return
        }
        hasStarted = true
        Task {
            await performStartup()
        }
    }

    // MARK: - Launch at Login

    /// Sync the persisted launchAtLogin preference with SMAppService.
    /// Called once on init to reconcile state (e.g. if the user toggled it
    /// in System Settings directly, or if the app was re-installed).
    private func syncLaunchAtLogin() {
        let currentStatus = SMAppService.mainApp.status
        let isRegistered = currentStatus == .enabled

        if launchAtLogin && !isRegistered {
            // User wants launch-at-login but it's not registered — register now
            setLaunchAtLogin(true)
        } else if !launchAtLogin && isRegistered {
            // Persisted preference says disabled but system says enabled — unregister
            setLaunchAtLogin(false)
        }
    }

    /// Register or unregister the app as a login item via SMAppService.
    /// Updates the persisted `launchAtLogin` preference to match.
    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
                VocaLogger.info(.appState, "Registered as login item")
            } else {
                try SMAppService.mainApp.unregister()
                VocaLogger.info(.appState, "Unregistered as login item")
            }
            launchAtLogin = enabled
        } catch {
            VocaLogger.error(.appState, "Failed to \(enabled ? "register" : "unregister") login item: \(error.localizedDescription)")
            // Revert the preference to match the actual system state
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    // MARK: - Setup

    private func setupServices() {
        // Detect system capabilities
        systemCapabilities = SystemInfo.detect()

        // Get WhisperKit's device recommendation
        let recommendation = modelManager.deviceRecommendation()
        deviceRecommendedModel = recommendation.defaultModel

        // Initialize available models list (WhisperKit + Parakeet engines)
        availableModels = ModelSize.allCases.map { size in
            makeModelInfo(for: size)
        }

        // Setup audio level reporting
        audioEngine.onAudioLevel = { [weak self] level in
            Task { @MainActor in
                self?.audioLevel = level
                self?.cursorOverlay.updateAudioLevel(level)
            }
        }

        // Setup silence detection callback
        audioEngine.onSilenceDetected = { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                guard self.autoStopOnSilenceEnabled else { return }  // disabled → never auto-stop
                guard !self.isLiveSession else { return }  // live mode is always continuous
                if self.activationMode == .doubleTapToggle && self.isRecording {
                    VocaLogger.info(.appState, "Silence detected — auto-stopping recording (double-tap mode)")
                    await self.stopRecordingAndTranscribe()
                }
            }
        }

        // Setup max recording duration callback — a safety backstop only.
        // AudioEngine fires this when a recording reaches maxRecordingSeconds.
        // The HotKeyManager safety timer (maxRecordingSeconds + 5s) is a further
        // backstop in case this callback fails or a key-up event is lost.
        audioEngine.onMaxDurationReached = { [weak self] in
            Task { @MainActor in
                guard let self = self, self.isRecording else { return }
                VocaLogger.info(.appState, "Max recording duration (\(Int(self.maxRecordingSeconds))s) reached — auto-stopping mic")
                await self.stopRecordingAndTranscribe()
            }
        }

        // Auto mic-off: fires only after the configured time with no speech.
        audioEngine.onIdleTimeout = { [weak self] in
            Task { @MainActor in
                guard let self = self, self.isRecording else { return }
                VocaLogger.info(.appState, "No speech for \(Int(self.effectiveAutoMicOffSeconds ?? 0))s — auto mic off")
                await self.stopRecordingAndTranscribe()
            }
        }

        // Setup hotkey callbacks
        hotKeyManager.onRecordingStart = { [weak self] in
            Task { @MainActor in
                await self?.startRecording()
            }
        }

        hotKeyManager.onRecordingStop = { [weak self] in
            Task { @MainActor in
                await self?.stopRecordingAndTranscribe()
            }
        }

        // Check permissions
        checkPermissions()
    }

    // MARK: - Permission Handling

    func checkPermissions() {
        // Check microphone permission (tri-state: notDetermined, granted, denied)
        micPermission = audioEngine.checkPermissionStatus()

        // Check accessibility permission
        let accessibilityGranted = HotKeyManager.checkAccessibilityPermission(prompt: false)
        accessibilityPermission = accessibilityGranted ? .granted : .denied

        // Check input monitoring permission
        // If we can successfully create an event tap (even briefly), Input Monitoring is granted.
        // CGPreflightListenEventAccess() is available on macOS 15+, so we use a tap test as fallback.
        let inputMonitoringGranted = checkInputMonitoringPermission()
        inputMonitoringPermission = inputMonitoringGranted ? .granted : .denied
    }

    /// Start polling permissions every 3 seconds until all are granted.
    /// This is necessary because Accessibility and Input Monitoring permissions
    /// don't have callback-based APIs — we must poll to detect changes.
    func startPermissionPolling() {
        // Don't start if already polling
        guard permissionPollTimer == nil else { return }

        // Don't start if all permissions are already granted
        guard !allPermissionsGranted else { return }

        VocaLogger.debug(.appState, "Starting permission polling")
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkPermissions()

                // If a permission was just granted, try to start the hotkey listener
                // (it may have failed earlier due to missing permissions)
                if let self = self, self.accessibilityPermission == .granted &&
                    self.inputMonitoringPermission == .granted && !self.hotKeyManager.isListening {
                    self.hotKeyManager.startListening(
                        keyCode: self.hotKeyCode,
                        mode: self.activationMode,
                        doubleTapThreshold: self.doubleTapThreshold,
                        safetyTimeout: self.maxRecordingSeconds + 5.0
                    )
                    VocaLogger.info(.appState, "Hotkey listener started after permission grant")
                }

                // Stop polling once all permissions are granted
                if self?.allPermissionsGranted == true {
                    self?.stopPermissionPolling()
                }
            }
        }
    }

    /// Stop the permission polling timer
    func stopPermissionPolling() {
        VocaLogger.debug(.appState, "Stopping permission polling — all permissions granted")
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
    }

    /// Whether all required permissions are granted
    var allPermissionsGranted: Bool {
        micPermission == .granted &&
        accessibilityPermission == .granted &&
        inputMonitoringPermission == .granted
    }

    /// Check Input Monitoring permission.
    /// Uses multiple strategies since no single approach is 100% reliable:
    /// 1. If HotKeyManager created a tap, check if macOS has disabled it (revocation)
    /// 2. If HotKeyManager failed to create a tap, permission is likely denied
    /// 3. Try creating a fresh .cghidEventTap (same type HotKeyManager uses)
    private func checkInputMonitoringPermission() -> Bool {
        // Strategy 1: If HotKeyManager has an active tap, check if macOS disabled it.
        // macOS disables existing taps when Input Monitoring is revoked.
        if hotKeyManager.isListening, let tap = hotKeyManager.activeEventTap {
            return CGEvent.tapIsEnabled(tap: tap)
        }

        // Strategy 2: Try creating a fresh .cghidEventTap — the same type
        // HotKeyManager uses. This is more accurate than .cgSessionEventTap
        // which may inherit Terminal's permissions when launched from CLI.
        let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(1 << CGEventType.keyDown.rawValue),
            callback: { _, _, event, _ in Unmanaged.passRetained(event) },
            userInfo: nil
        )
        if let tap = tap {
            CFMachPortInvalidate(tap)
            return true
        }
        return false
    }

    func requestMicrophonePermission() {
        if micPermission == .denied {
            // Already denied — re-requesting won't show the prompt again.
            // Open System Settings so the user can manually enable it.
            openMicrophoneSettings()
            return
        }

        // First time or notDetermined — trigger the system permission prompt
        audioEngine.requestPermission { [weak self] granted in
            Task { @MainActor in
                self?.micPermission = granted ? .granted : .denied
            }
        }
    }

    /// Open the Microphone privacy pane in System Settings
    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
        // Re-check after user has time to toggle
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.checkPermissions()
        }
    }

    func requestAccessibilityPermission() {
        let _ = HotKeyManager.checkAccessibilityPermission(prompt: true)
        // Start polling to detect when user grants permission in System Settings
        startPermissionPolling()
    }

    func requestInputMonitoringPermission() {
        // Attempting to create an event tap triggers macOS to auto-add
        // the app to the Input Monitoring list in System Settings.
        // Use .cghidEventTap (same as HotKeyManager) for consistent behavior.
        let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(1 << CGEventType.keyDown.rawValue),
            callback: { _, _, event, _ in Unmanaged.passRetained(event) },
            userInfo: nil
        )
        if let tap = tap {
            CFMachPortInvalidate(tap)
        }

        // Open Input Monitoring settings pane
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }

        // Start polling to detect when user grants permission in System Settings
        startPermissionPolling()
    }

    // MARK: - Recording Flow

    func startRecording() async {
        // If we're already recording, this is a recovery attempt — the user
        // pressed the hotkey again because a previous key-up was missed.
        // Stop the current recording and transcribe what we have.
        if appStatus == .recording || isRecording {
            VocaLogger.warning(.appState, "startRecording called while already recording — treating as stop (recovery)")
            await stopRecordingAndTranscribe()
            return
        }

        guard appStatus == .idle else {
            VocaLogger.warning(.appState, "startRecording called in non-idle state: \(appStatus.rawValue) — ignoring")
            return
        }
        if audioCaptureSource.needsMicrophone && micPermission != .granted {
            errorMessage = "Microphone permission is required. Please grant access in System Settings."
            appStatus = .error
            return
        }

        appStatus = .recording
        isRecording = true
        errorMessage = nil

        // Show cursor indicator
        if showCursorIndicator {
            cursorOverlay.show()
        }

        // Decide whether this session runs live (streaming) transcription.
        isLiveSession = isLiveModeActive
        await setupLivePipeline()

        // setupLivePipeline can suspend (loading the neural VAD). If the user
        // released/toggled to stop during that suspension, a stop already ran —
        // don't start the mic (it would run with no way to stop it).
        guard isRecording, appStatus == .recording else {
            VocaLogger.info(.appState, "Recording cancelled during live setup — aborting start")
            await teardownLivePipeline()
            cursorOverlay.hide()
            return
        }

        // Start recording immediately for instant responsiveness.
        // The start sound is played concurrently — any brief bleed into the
        // mic buffer is negligible and handled well by WhisperKit's noise model.
        // When auto-stop is disabled, use an effectively infinite silence window
        // so the recording never stops on silence (double-tap toggles it off).
        // Live transcription is inherently continuous — VAD segments phrases and
        // the user stops explicitly — so auto-stop-on-silence is forced off for
        // live sessions regardless of the persisted setting.
        let autoStopActive = autoStopOnSilenceEnabled && !isLiveSession
        let effectiveSilenceDuration = autoStopActive ? silenceDuration : .greatestFiniteMagnitude
        VocaLogger.info(.appState, "Recording — silence auto-stop: \(autoStopActive ? "\(silenceDuration)s" : "off")")

        audioEngine.startRecording(
            silenceThreshold: Float(silenceThreshold),
            silenceDuration: effectiveSilenceDuration,
            maxDuration: maxRecordingSeconds,
            idleTimeout: effectiveAutoMicOffSeconds ?? .greatestFiniteMagnitude,
            liveMode: isLiveSession,
            source: audioCaptureSource
        )

        // Play start sound after mic is active (fire-and-forget)
        if soundEffectsEnabled {
            soundManager.playStartSound()
        }
    }

    // MARK: - Live Transcription Pipeline

    /// Configure audio callbacks for live mode. Both engines use VAD-gated
    /// chunking: each complete phrase (bounded by a short silence gap, plus the
    /// final segment flushed at stop) is transcribed once and injected.
    ///
    /// This replaces Parakeet's sliding-window streaming for push-to-talk, which
    /// re-decodes overlapping windows and produced duplicated/reordered text on
    /// short utterances. Transcribing whole phrases once is accurate and has no
    /// overlap artifacts, at the cost of text appearing per-pause rather than
    /// word-by-word.
    private func setupLivePipeline() async {
        // Clear any stale live callbacks first.
        audioEngine.onLiveBuffer = nil
        audioEngine.onSpeechSegment = nil
        liveChunkTail = nil
        liveUsingNeuralVad = false
        liveContext = ""

        guard isLiveSession else { return }

        // Preferred: Silero neural VAD — distinguishes speech from steady noise
        // (e.g. a ceiling fan), which an energy threshold cannot. Only use it if
        // the model is already loaded, so we never block mic start (and lose the
        // first words) while it downloads. If not ready, warm it up in the
        // background and use the energy fallback for this session.
        let backend = VadBackend(rawValue: vadBackend) ?? .silero
        let segmenter = activeSegmenter
        if SpeechSegmenter.isSupported() {
            if segmenter.isReady {
                do {
                    try await segmenter.start { [weak self] samples in
                        Task { @MainActor in self?.enqueueLiveChunk(samples) }
                    }
                    audioEngine.onLiveBuffer = { [weak segmenter] buffer in
                        segmenter?.append(buffer)
                    }
                    liveUsingNeuralVad = true
                    VocaLogger.info(.appState, "Live \(activeEngine.displayName) via \(backend.displayName) VAD")
                    return
                } catch {
                    VocaLogger.warning(.appState, "\(backend.displayName) VAD failed (\(error.localizedDescription)) — using energy VAD")
                }
            } else {
                Task { try? await segmenter.prepare() }  // warm up for next time
                VocaLogger.info(.appState, "\(backend.displayName) VAD warming up — using energy VAD this session")
            }
        }

        // Fallback: adaptive energy-based segmentation in AudioEngine.
        audioEngine.onSpeechSegment = { [weak self] samples in
            Task { @MainActor in self?.enqueueLiveChunk(samples) }
        }
        VocaLogger.info(.appState, "Live \(activeEngine.displayName) via energy VAD")
    }

    /// Chain live chunks so they transcribe and inject strictly in order.
    private func enqueueLiveChunk(_ samples: [Float]) {
        let previous = liveChunkTail
        liveChunkTail = Task { @MainActor [weak self] in
            _ = await previous?.value
            await self?.transcribeLiveChunk(samples)
        }
    }

    /// Transcribe a single VAD-gated speech segment with the active engine.
    private func transcribeLiveChunk(_ samples: [Float]) async {
        guard !samples.isEmpty else { return }
        do {
            let language = selectedLanguage == "auto" ? nil : selectedLanguage
            let result: VocaTranscription
            switch activeEngine {
            case .whisper:
                result = try await whisperService.transcribe(
                    audioData: samples, language: language, translate: translationEnabled,
                    contextPrompt: liveContext
                )
            case .parakeet:
                result = try await parakeetService.transcribe(
                    audioData: samples, language: language, translate: translationEnabled
                )
            }
            let text = TranscriptFilter.removeBracketedAnnotations(result.text)
            if !text.isEmpty {
                injectLiveText(text + " ")
                liveContext = String((liveContext + " " + text).suffix(300))
            }
        } catch {
            VocaLogger.error(.appState, "Live chunk transcription failed: \(error.localizedDescription)")
        }
    }

    /// Inject incremental live text at the cursor.
    private func injectLiveText(_ text: String) {
        guard !text.isEmpty else { return }
        textInjector.inject(text: text, preserveClipboard: self.preserveClipboard)
    }

    /// Tear down live callbacks, drain any in-flight mid-stream chunks, then
    /// transcribe the final trailing phrase (captured deterministically by the
    /// audio engine at stop) so it's injected before we go idle.
    private func teardownLivePipeline() async {
        audioEngine.onSpeechSegment = nil
        audioEngine.onLiveBuffer = nil
        guard isLiveSession else { return }
        isLiveSession = false

        // Neural VAD path: flush the segmenter to get any trailing phrase, then
        // drain in-order. Energy path: the trailing phrase comes from AudioEngine.
        let finalSegment: [Float]?
        if liveUsingNeuralVad {
            finalSegment = await activeSegmenter.finish()
        } else {
            finalSegment = audioEngine.finalLiveSegment
        }
        liveUsingNeuralVad = false

        // Drain mid-stream chunks (those emitted at pauses during the hold).
        await liveChunkTail?.value
        liveChunkTail = nil

        // Then the final phrase that had no closing silence gap, in order.
        if let finalSegment = finalSegment, !finalSegment.isEmpty {
            await transcribeLiveChunk(finalSegment)
        }
    }

    func stopRecordingAndTranscribe() async {
        // Accept stop if we're recording OR if the audio engine thinks
        // it's recording (covers stuck-state recovery scenarios where
        // isRecording and appStatus may be out of sync).
        guard isRecording || appStatus == .recording else { return }

        let wasLive = isLiveSession
        let audioData = audioEngine.stopRecording()
        isRecording = false
        audioLevel = 0.0

        // Play stop sound
        if soundEffectsEnabled {
            soundManager.playStopSound()
        }

        // Transition cursor indicator to processing state (red -> purple)
        // Keeps the overlay visible so the user knows text is on its way
        cursorOverlay.transitionToProcessing()

        // Live mode: text was injected incrementally as the user spoke.
        // Finish the stream, inject any trailing text, and we're done.
        if wasLive {
            appStatus = .processing
            await teardownLivePipeline()
            cursorOverlay.hide()
            appStatus = .idle
            return
        }

        guard !audioData.isEmpty else {
            cursorOverlay.hide()
            appStatus = .idle
            return
        }

        appStatus = .processing

        do {
            let language = selectedLanguage == "auto" ? nil : selectedLanguage
            let result: VocaTranscription

            switch activeEngine {
            case .whisper:
                result = try await whisperService.transcribe(
                    audioData: audioData,
                    language: language,
                    translate: translationEnabled
                )
            case .parakeet:
                result = try await parakeetService.transcribe(
                    audioData: audioData,
                    language: language,
                    translate: translationEnabled
                )
            }

            lastTranscription = result

            // Inject text at cursor position (text is already filtered
            // by WhisperService to remove hallucination tokens like [BLANK_AUDIO])
            // Also drop non-speech annotations like "[coughing]", "(door closes)".
            let trimmedText = TranscriptFilter.removeBracketedAnnotations(result.text)
            if !trimmedText.isEmpty {
                VocaLogger.debug(.appState, "Injecting text with preserveClipboard=\(self.preserveClipboard)")
                textInjector.inject(
                    text: trimmedText,
                    preserveClipboard: self.preserveClipboard
                )
            } else {
                VocaLogger.info(.appState, "Transcription produced no usable text (silence or blank audio)")
            }

            cursorOverlay.hide()
            appStatus = .idle
        } catch {
            cursorOverlay.hide()
            errorMessage = "Transcription failed: \(error.localizedDescription)"
            appStatus = .error

            // Auto-recover after 3 seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                if self?.appStatus == .error {
                    self?.appStatus = .idle
                    self?.errorMessage = nil
                }
            }
        }
    }

    // MARK: - Model Management

    /// Build a WhisperModelInfo with engine-aware download/support status.
    private func makeModelInfo(for size: ModelSize) -> WhisperModelInfo {
        switch size.engine {
        case .whisper:
            return WhisperModelInfo(
                size: size,
                filePath: modelManager.modelFolder(for: size),
                isDownloaded: modelManager.isModelDownloaded(size),
                isActive: size.rawValue == selectedModelSize,
                isSupported: modelManager.isModelSupported(size)
            )
        case .parakeet:
            return WhisperModelInfo(
                size: size,
                filePath: nil,
                isDownloaded: ParakeetAsrService.areModelsDownloaded(),
                isActive: size.rawValue == selectedModelSize,
                isSupported: isParakeetSupported
            )
        }
    }

    func loadModel(_ size: ModelSize? = nil) async {
        // Parakeet models are managed by FluidAudio, not WhisperKit.
        if let size = size, size.engine == .parakeet {
            await loadParakeetModel(size)
            return
        }

        let modelName: String?
        if let size = size {
            modelName = modelManager.whisperKitModelName(for: size)
        } else {
            modelName = nil  // Let WhisperKit auto-select
        }

        // Resolve which ModelSize we're loading. When size is nil (auto-select),
        // we don't know yet — we'll detect it after loading completes.
        let targetSize = size

        // Mark the model as loading in the UI
        if let targetSize = targetSize, let idx = availableModels.firstIndex(where: { $0.size == targetSize }) {
            availableModels[idx].isLoading = true
            availableModels[idx].loadingStatus = "Preparing…"
        }

        do {
            // If model is downloaded locally, use the local folder
            let folder = targetSize.flatMap { modelManager.modelFolder(for: $0) }

            // Update status: unpacking
            if let targetSize = targetSize, let idx = availableModels.firstIndex(where: { $0.size == targetSize }) {
                availableModels[idx].loadingStatus = "Unpacking model…"
            }

            // Load model with status callback
            try await whisperService.loadModel(name: modelName, folder: folder) { [weak self] phase in
                Task { @MainActor in
                    guard let self = self else { return }
                    if let targetSize = targetSize,
                       let idx = self.availableModels.firstIndex(where: { $0.size == targetSize }) {
                        self.availableModels[idx].loadingStatus = phase
                    }
                }
            }

            // Determine which ModelSize was actually loaded.
            // When auto-selecting, WhisperKit chooses the model and we need
            // to detect which one it picked by inspecting the loaded model name.
            let resolvedSize: ModelSize
            if let targetSize = targetSize {
                resolvedSize = targetSize
            } else {
                let loadedName = (whisperService.loadedModelName ?? "").lowercased()
                // Check from largest to smallest to avoid "base" matching inside "large-v3"
                if loadedName.contains("large") {
                    resolvedSize = .largeV3
                } else if loadedName.contains("medium") {
                    resolvedSize = .medium
                } else if loadedName.contains("small") {
                    resolvedSize = .small
                } else if loadedName.contains("base") {
                    resolvedSize = .base
                } else {
                    resolvedSize = .tiny
                }
                VocaLogger.info(.appState, "Auto-selected model resolved to: \(resolvedSize.displayName) (from '\(whisperService.loadedModelName ?? "unknown")')")
            }

            // Persist the resolved model as the user's preference
            selectedModelSize = resolvedSize.rawValue

            // Update model states — clear all, then mark the loaded one as active
            for i in availableModels.indices {
                let matches = availableModels[i].size == resolvedSize
                availableModels[i].isActive = matches
                availableModels[i].isLoading = false
                availableModels[i].loadingStatus = "Loading…"
                if matches {
                    // Refresh download status in case the auto-select downloaded it
                    availableModels[i].isDownloaded = modelManager.isModelDownloaded(resolvedSize)
                    currentModel = availableModels[i]
                }
            }

            VocaLogger.info(.appState, "Model ready: \(resolvedSize.displayName)")
        } catch {
            // Clear loading state on error for all models (covers auto-select case)
            for i in availableModels.indices {
                availableModels[i].isLoading = false
                availableModels[i].loadingStatus = "Loading…"
            }
            errorMessage = "Failed to load model: \(error.localizedDescription)"
            VocaLogger.error(.appState, "Failed to load model: \(error.localizedDescription)")
        }
    }

    /// Load a Parakeet model via FluidAudio (download-if-needed + load).
    private func loadParakeetModel(_ size: ModelSize) async {
        guard isParakeetSupported else {
            errorMessage = "Parakeet requires macOS \(ParakeetAsrService.requiredMacOSVersion())."
            return
        }

        if let idx = availableModels.firstIndex(where: { $0.size == size }) {
            availableModels[idx].isLoading = true
            availableModels[idx].loadingStatus = "Preparing…"
        }

        do {
            try await parakeetService.downloadAndLoadModel { [weak self] progress in
                Task { @MainActor in
                    guard let self = self,
                          let idx = self.availableModels.firstIndex(where: { $0.size == size }) else { return }
                    self.availableModels[idx].loadingStatus = progress < 1.0
                        ? "Downloading model… (\(Int(progress * 100))%)"
                        : "Compiling neural engine…"
                }
            }

            selectedModelSize = size.rawValue
            for i in availableModels.indices {
                let matches = availableModels[i].size == size
                availableModels[i].isActive = matches
                availableModels[i].isLoading = false
                availableModels[i].loadingStatus = "Loading…"
                if matches {
                    availableModels[i].isDownloaded = true
                    currentModel = availableModels[i]
                }
            }
            VocaLogger.info(.appState, "Parakeet model ready: \(size.displayName)")
        } catch {
            if let idx = availableModels.firstIndex(where: { $0.size == size }) {
                availableModels[idx].isLoading = false
            }
            errorMessage = "Failed to load Parakeet model: \(error.localizedDescription)"
            VocaLogger.error(.appState, "Failed to load Parakeet model: \(error.localizedDescription)")
        }
    }

    func downloadModel(_ size: ModelSize) async {
        // Parakeet download is handled together with load by FluidAudio.
        if size.engine == .parakeet {
            await loadParakeetModel(size)
            return
        }

        guard let index = availableModels.firstIndex(where: { $0.size == size }) else { return }

        availableModels[index].downloadProgress = 0.0

        do {
            try await modelManager.downloadModel(size: size) { [weak self] progress in
                Task { @MainActor in
                    guard let self = self else { return }
                    if let idx = self.availableModels.firstIndex(where: { $0.size == size }) {
                        // Only update progress if we haven't already completed (1.0)
                        // This prevents race conditions with the simulated progress task
                        if progress >= 1.0 || self.availableModels[idx].downloadProgress != nil {
                            self.availableModels[idx].downloadProgress = progress
                        }
                    }
                }
            }

            // Small delay to let the final progress (1.0) callback settle on MainActor
            try? await Task.sleep(nanoseconds: 100_000_000)  // 100ms

            // Refresh all model statuses to ensure previously downloaded models are preserved
            refreshModelStatuses()
        } catch {
            if let idx = availableModels.firstIndex(where: { $0.size == size }) {
                availableModels[idx].downloadProgress = nil
            }
            errorMessage = "Download failed: \(error.localizedDescription)"
        }
    }

    /// Refresh the download status of all models
    /// This ensures that all previously downloaded models are detected and marked correctly
    private func refreshModelStatuses() {
        for i in availableModels.indices {
            let size = availableModels[i].size
            availableModels[i].downloadProgress = nil
            switch size.engine {
            case .whisper:
                availableModels[i].isDownloaded = modelManager.isModelDownloaded(size)
                availableModels[i].filePath = modelManager.modelFolder(for: size)
            case .parakeet:
                availableModels[i].isDownloaded = ParakeetAsrService.areModelsDownloaded()
            }
        }
    }

    // MARK: - File Transcription

    /// Transcribe an audio or video file with the chosen model.
    /// Loads the model first if it isn't already active (this also makes it the
    /// active model for dictation). Handles any AVFoundation-supported format.
    func transcribeFile(url: URL, using size: ModelSize) async {
        fileTranscriptionInProgress = true
        fileTranscriptionError = nil
        fileTranscriptionResult = ""
        fileTranscriptionFileName = url.lastPathComponent
        fileTranscriptionStatus = "Reading file…"

        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
            fileTranscriptionInProgress = false
            fileTranscriptionStatus = ""
        }

        do {
            let samples = try await AudioFileLoader.loadSamples(from: url)

            // Ensure the requested model is loaded before transcribing.
            let engineLoaded = size.engine == .whisper ? whisperService.isModelLoaded : parakeetService.isModelLoaded
            if selectedModelSize != size.rawValue || !engineLoaded {
                fileTranscriptionStatus = "Loading \(size.displayName)…"
                await loadModel(size)
            }

            fileTranscriptionStatus = "Transcribing…"
            let language = selectedLanguage == "auto" ? nil : selectedLanguage
            let result: VocaTranscription
            switch size.engine {
            case .whisper:
                result = try await whisperService.transcribe(
                    audioData: samples, language: language, translate: translationEnabled
                )
            case .parakeet:
                result = try await parakeetService.transcribe(
                    audioData: samples, language: language, translate: translationEnabled
                )
            }

            fileTranscriptionResult = TranscriptFilter.removeBracketedAnnotations(result.text)
            lastTranscription = result
            if fileTranscriptionResult.isEmpty {
                fileTranscriptionError = "No speech detected in the file."
            }
            VocaLogger.info(.appState, "File transcription complete: \(url.lastPathComponent)")
        } catch {
            fileTranscriptionError = error.localizedDescription
            VocaLogger.error(.appState, "File transcription failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Startup

    func performStartup() async {
        VocaLogger.info(.appState, "performStartup beginning...")

        // 1. Detect hardware
        systemCapabilities = SystemInfo.detect()
        let sysInfo = systemCapabilities
        VocaLogger.info(.appState, "System: \(sysInfo?.processorName ?? "unknown") | \(sysInfo?.physicalMemoryGB ?? 0) GB RAM | \(sysInfo?.coreCount ?? 0) cores")

        // 2. Check/request permissions
        checkPermissions()
        VocaLogger.info(.appState, "Mic permission: \(micPermission.rawValue) | Accessibility: \(accessibilityPermission.rawValue) | Input Monitoring: \(inputMonitoringPermission.rawValue)")

        // Auto-prompt for microphone permission on first launch
        if micPermission == .notDetermined {
            VocaLogger.info(.appState, "Mic permission not determined — requesting...")
            requestMicrophonePermission()
        }

        // Start polling if any permission is still missing
        startPermissionPolling()

        // 3. Load the user's preferred model.
        // On first launch the preferred model (tiny by default) won't be
        // downloaded yet. We download it explicitly so the UI can show real
        // progress, rather than delegating to WhisperKit's opaque auto-select
        // which provides no progress callbacks and may pick a different model.
        let preferredSize = ModelSize(rawValue: selectedModelSize) ?? .tiny

        if preferredSize.engine == .parakeet {
            // loadParakeetModel downloads-if-needed and loads in one step.
            VocaLogger.info(.appState, "Loading Parakeet model: \(preferredSize.displayName)...")
            await loadModel(preferredSize)
            NSLog("[AppState] Parakeet model loaded: %@", parakeetService.loadedModelName ?? "none")
        } else {
            if !modelManager.isModelDownloaded(preferredSize) {
                VocaLogger.info(.appState, "Preferred model \(preferredSize.displayName) not downloaded — downloading now...")
                await downloadModel(preferredSize)
            }

            VocaLogger.info(.appState, "Loading model: \(preferredSize.displayName)...")
            await loadModel(preferredSize)
            NSLog("[AppState] Model loaded: %@", whisperService.loadedModelName ?? "none")
        }

        // 4. Always attempt to start hotkey listener
        // The event tap creation itself will fail if permissions aren't granted,
        // and we handle that gracefully in HotKeyManager.
        VocaLogger.info(.appState, "Attempting to start hotkey listener...")
        hotKeyManager.startListening(
            keyCode: hotKeyCode,
            mode: activationMode,
            doubleTapThreshold: doubleTapThreshold,
            safetyTimeout: maxRecordingSeconds + 5.0
        )
        if hotKeyManager.isListening {
            VocaLogger.info(.appState, "Hotkey listener active (keyCode=\(hotKeyCode), mode=\(activationMode.rawValue))")
        } else {
            VocaLogger.warning(.appState, "Hotkey listener failed to start. Check Accessibility & Input Monitoring permissions.")
        }

        // Prewarm the neural VAD model so the first live recording uses it
        // immediately (rather than falling back to energy VAD while it loads).
        if liveTranscriptionEnabled && SpeechSegmenter.isSupported() {
            let segmenter = activeSegmenter
            Task.detached { try? await segmenter.prepare() }
        }

        VocaLogger.info(.appState, "Startup complete!")
    }
    func completeOnboarding() {
        hasCompletedOnboarding = true
        NSLog("[AppState] Onboarding completed!")
    }
}
