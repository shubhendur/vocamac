// AudioEngine.swift
// VocaMac
//
// Real-time microphone audio capture using AVAudioEngine.
// Captures audio in the format required by whisper.cpp (16kHz, mono, Float32 PCM).

import Foundation
import AVFoundation
import Accelerate

final class AudioEngine {

    // MARK: - Properties

    private let engine = AVAudioEngine()
    private var audioBuffer: [Float] = []
    private var isCurrentlyRecording = false
    private let bufferQueue = DispatchQueue(label: "com.vocamac.audio-buffer", qos: .userInteractive)
    /// Serializes `processConverted` so the two producer threads in `.both`
    /// capture mode (mic tap + system-audio queue) can't mutate detection/live
    /// state concurrently. No contention for single-source capture.
    private let processingLock = NSLock()
    private var audioConverter: AVAudioConverter?
    private var converterKey: ConverterKey?

    // Capture source (mic / system audio / both)
    private let systemAudioCapture = SystemAudioCapture()
    private var captureSource: AudioCaptureSource = .microphone
    private var usingMic = false
    private var usingSystemAudio = false
    // Additive mixer FIFOs for the `.both` source (guarded by bufferQueue).
    private var micFIFO: [Float] = []
    private var sysFIFO: [Float] = []
    /// Max samples one FIFO may lead by before it is flushed unmixed (~1s @16kHz).
    private let mixerMaxLead = 16000

    // Silence detection
    private var lastSoundTime: Date = Date()
    private var silenceThreshold: Float = 0.01
    private var silenceDuration: Double = 2.0
    private var maxDuration: TimeInterval = 60.0

    /// Auto mic-off: stop after this many seconds with *no speech*. Continuous
    /// speech keeps resetting the timer, so it never cuts an active speaker.
    private var idleTimeout: TimeInterval = .greatestFiniteMagnitude
    private var idleTimeoutFired = false
    private var recordingStartTime: Date = Date()

    // Audio level throttling
    private var lastLevelReportTime: TimeInterval = 0
    private var lastReportedLevel: Float = 0.0
    private let levelReportInterval: TimeInterval = 1.0 / 8.0  // ~8 Hz
    private let levelReportDelta: Float = 0.03

    // Live transcription (VAD-gated chunking / streaming)
    private var liveMode: Bool = false
    /// Accumulates speech samples for the current live segment (WhisperKit path).
    private var liveSegment: [Float] = []
    /// True once the current live segment has captured any speech above threshold.
    private var liveSegmentHasSpeech = false
    /// Seconds of trailing silence that closes a live speech segment.
    private let liveSilenceGap: Double = SegmentationPolicy.pauseBeforeTranscribe
    /// Timestamp of the last above-threshold sample within the live segment.
    private var liveLastSpeechTime: Date = Date()
    /// Rolling buffer of the most recent pre-speech audio (~300ms @16kHz),
    /// prepended to a segment on speech onset so the leading word isn't clipped
    /// by energy-detector latency. Mirrors SpeechSegmenter's neural pre-roll.
    private var livePreRoll: [Float] = []
    private let livePreRollCapacity = 4800  // 300ms @ 16kHz

    /// The trailing speech segment captured at stop (no silence gap closed it).
    /// Read by the caller after `stopRecording()` to transcribe the final phrase.
    private(set) var finalLiveSegment: [Float]?

    // Adaptive noise floor (fallback energy VAD). Tracks the ambient level as a
    // slowly-rising envelope minimum so speech is detected relative to steady
    // background noise (e.g. a ceiling fan) rather than against a fixed threshold.
    private var noiseFloor: Float = 0.01
    private let noiseFloorCreep: Float = 1.04     // floor may rise ≤4% per frame
    private let noiseSpeechFactor: Float = 2.5    // speech must exceed floor × this
    private let noiseFloorMinMargin: Float = 0.006

    /// Target audio format for whisper.cpp
    static let whisperFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16000.0,
        channels: 1,
        interleaved: false
    )!

    private struct ConverterKey: Equatable {
        let sampleRate: Double
        let channelCount: AVAudioChannelCount
        let commonFormat: AVAudioCommonFormat

        init(_ format: AVAudioFormat) {
            self.sampleRate = format.sampleRate
            self.channelCount = format.channelCount
            self.commonFormat = format.commonFormat
        }
    }

    // MARK: - Callbacks

    /// Called with the current audio level (0.0 - 1.0) for UI visualization
    var onAudioLevel: ((Float) -> Void)?

    /// Called when silence is detected for the configured duration
    var onSilenceDetected: (() -> Void)?

    /// Called when max recording duration is reached
    var onMaxDurationReached: (() -> Void)?

    /// Called once when no speech has been detected for `idleTimeout` seconds.
    var onIdleTimeout: (() -> Void)?

    /// Live mode: called with every converted 16kHz mono buffer as it arrives.
    /// Used to feed FluidAudio's streaming (Parakeet) engine in real time.
    var onLiveBuffer: ((AVAudioPCMBuffer) -> Void)?

    /// Live mode: called with a completed speech segment (16kHz mono Float32)
    /// once a short trailing-silence gap is detected. Used for VAD-gated chunked
    /// transcription with batch engines (WhisperKit) that lack native streaming.
    var onSpeechSegment: (([Float]) -> Void)?

    // MARK: - Permission Handling

    /// Check current microphone permission status (tri-state)
    func checkPermissionStatus() -> PermissionStatus {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return .granted
        case .notDetermined:
            return .notDetermined
        case .denied, .restricted:
            return .denied
        @unknown default:
            return .denied
        }
    }

    /// Request microphone permission from the user
    func requestPermission(completion: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async {
                completion(granted)
            }
        }
    }

    // MARK: - Recording Control

    /// Start recording audio from the microphone
    /// - Parameters:
    ///   - silenceThreshold: RMS energy threshold below which audio is considered silence
    ///   - silenceDuration: Seconds of silence before triggering silence detection callback
    ///   - maxDuration: Maximum recording duration in seconds
    func startRecording(
        silenceThreshold: Float = 0.01,
        silenceDuration: Double = 2.0,
        maxDuration: TimeInterval = 60.0,
        idleTimeout: TimeInterval = .greatestFiniteMagnitude,
        liveMode: Bool = false,
        source: AudioCaptureSource = .microphone
    ) {
        guard !isCurrentlyRecording else { return }

        self.silenceThreshold = silenceThreshold
        self.silenceDuration = silenceDuration
        self.maxDuration = maxDuration
        self.idleTimeout = idleTimeout
        idleTimeoutFired = false
        self.liveMode = liveMode
        self.captureSource = source

        // Reset state
        bufferQueue.sync {
            audioBuffer.removeAll(keepingCapacity: true)
            micFIFO.removeAll(keepingCapacity: true)
            sysFIFO.removeAll(keepingCapacity: true)
        }
        lastLevelReportTime = 0
        lastReportedLevel = 0.0
        lastSoundTime = Date()
        recordingStartTime = Date()
        silenceCallbackFired = false
        maxDurationCallbackFired = false
        isCurrentlyRecording = true
        liveSegment.removeAll(keepingCapacity: true)
        liveSegmentHasSpeech = false
        liveLastSpeechTime = Date()
        livePreRoll.removeAll(keepingCapacity: true)
        noiseFloor = Float(silenceThreshold)  // re-calibrate ambient each session
        usingMic = source.needsMicrophone
        usingSystemAudio = source.needsSystemAudio

        // Microphone path via AVAudioEngine input tap.
        if usingMic {
            let inputNode = engine.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
                self?.processMicBuffer(buffer, inputFormat: inputFormat)
            }
            do {
                try engine.start()
            } catch {
                VocaLogger.error(.audioEngine, "Failed to start audio engine: \(error)")
                isCurrentlyRecording = false
                return
            }
        }

        // System audio path via ScreenCaptureKit.
        if usingSystemAudio {
            systemAudioCapture.onBuffer = { [weak self] buffer in
                self?.ingest(.systemAudio, buffer)
            }
            Task { [weak self] in
                do {
                    try await self?.systemAudioCapture.start()
                } catch {
                    VocaLogger.error(.audioEngine, "System audio capture failed: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Stop recording and return the captured audio samples
    /// - Returns: Array of Float32 PCM samples at 16kHz mono
    func stopRecording() -> [Float] {
        guard isCurrentlyRecording else { return [] }

        isCurrentlyRecording = false
        if usingMic {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        if usingSystemAudio {
            systemAudioCapture.stop()
            systemAudioCapture.onBuffer = nil
        }

        // Capture any trailing live speech segment that never hit a silence gap.
        // Returned via `finalLiveSegment` (read by the caller) rather than the
        // async callback, so the last phrase is handled deterministically at stop
        // instead of racing task scheduling during teardown. Guarded by
        // processingLock so it can't race an in-flight processConverted.
        processingLock.lock()
        if liveMode, !liveSegment.isEmpty, liveSegmentHasSpeech {
            finalLiveSegment = liveSegment
        } else {
            finalLiveSegment = nil
        }
        liveSegment.removeAll(keepingCapacity: true)
        liveSegmentHasSpeech = false
        liveMode = false
        processingLock.unlock()

        let samples: [Float] = bufferQueue.sync {
            let captured = audioBuffer
            audioBuffer = []
            audioBuffer.reserveCapacity(captured.count)
            return captured
        }

        return samples
    }

    // MARK: - Audio Processing

    /// Whether silence detection has already fired (prevents repeated callbacks)
    private var silenceCallbackFired = false

    /// Whether max duration callback has already fired
    private var maxDurationCallbackFired = false

    /// Process an incoming microphone buffer from AVAudioEngine: convert to the
    /// whisper format, then hand it to the shared ingest/mix pipeline.
    private func processMicBuffer(_ buffer: AVAudioPCMBuffer, inputFormat: AVAudioFormat) {
        guard isCurrentlyRecording else { return }
        guard let convertedBuffer = convertToWhisperFormat(buffer, from: inputFormat) else { return }
        ingest(.microphone, convertedBuffer)
    }

    /// Route a converted (16kHz mono) buffer from a source into the pipeline.
    /// For single-source capture the buffer is processed directly. For `.both`
    /// the two sources are additively mixed with sample-count alignment.
    private func ingest(_ from: AudioCaptureSource, _ convertedBuffer: AVAudioPCMBuffer) {
        guard isCurrentlyRecording else { return }

        if captureSource != .both {
            processConverted(convertedBuffer)
            return
        }

        guard let channelData = convertedBuffer.floatChannelData else { return }
        let count = Int(convertedBuffer.frameLength)
        let samples = Array(UnsafeBufferPointer(start: channelData[0], count: count))

        var mixed: [Float] = []
        var flushed: [Float] = []
        bufferQueue.sync {
            if from == .microphone { micFIFO.append(contentsOf: samples) }
            else { sysFIFO.append(contentsOf: samples) }

            // Emit as many time-aligned samples as both FIFOs currently hold.
            let n = min(micFIFO.count, sysFIFO.count)
            if n > 0 {
                mixed.reserveCapacity(n)
                for i in 0..<n {
                    mixed.append(max(-1.0, min(1.0, micFIFO[i] + sysFIFO[i])))
                }
                micFIFO.removeFirst(n)
                sysFIFO.removeFirst(n)
            }

            // If one source is silent/absent and its counterpart is running far
            // ahead, flush the lead unmixed so audio isn't held back indefinitely.
            if micFIFO.count - sysFIFO.count > mixerMaxLead {
                flushed = micFIFO; micFIFO.removeAll(keepingCapacity: true)
            } else if sysFIFO.count - micFIFO.count > mixerMaxLead {
                flushed = sysFIFO; sysFIFO.removeAll(keepingCapacity: true)
            }
        }

        if !mixed.isEmpty, let buf = Self.makeBuffer(from: mixed) { processConverted(buf) }
        if !flushed.isEmpty, let buf = Self.makeBuffer(from: flushed) { processConverted(buf) }
    }

    /// Build a 16kHz mono buffer from raw samples.
    private static func makeBuffer(from samples: [Float]) -> AVAudioPCMBuffer? {
        guard let buf = AVAudioPCMBuffer(pcmFormat: whisperFormat,
                                         frameCapacity: AVAudioFrameCount(samples.count)) else { return nil }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { ptr in
            buf.floatChannelData![0].update(from: ptr.baseAddress!, count: samples.count)
        }
        return buf
    }

    /// Process a converted (16kHz mono Float32) buffer: level metering, silence
    /// detection, buffering, and live-transcription outputs.
    private func processConverted(_ convertedBuffer: AVAudioPCMBuffer) {
        guard isCurrentlyRecording else { return }
        processingLock.lock()
        defer { processingLock.unlock() }

        // Calculate audio energy for level reporting and silence detection
        let energy = calculateRMSEnergy(convertedBuffer)
        let speaking = detectSpeech(energy: energy)

        // Report audio level (throttled)
        let now = CFAbsoluteTimeGetCurrent()
        let normalizedLevel = min(energy / 0.3, 1.0)  // Normalize to 0-1 range
        if Self.shouldReportAudioLevel(
            lastReportTime: lastLevelReportTime,
            now: now,
            lastReportedLevel: lastReportedLevel,
            currentLevel: normalizedLevel,
            minInterval: levelReportInterval,
            minDelta: levelReportDelta
        ) {
            lastLevelReportTime = now
            lastReportedLevel = normalizedLevel
            onAudioLevel?(normalizedLevel)
        }

        // Always append audio samples to the buffer BEFORE checking stop conditions.
        // This ensures no audio frames are discarded when silence or max duration
        // is detected — the triggering frame and any trailing audio are preserved.
        if let channelData = convertedBuffer.floatChannelData {
            let frameCount = Int(convertedBuffer.frameLength)
            bufferQueue.sync {
                audioBuffer.reserveCapacity(audioBuffer.count + frameCount)
                let samples = UnsafeBufferPointer(start: channelData[0], count: frameCount)
                audioBuffer.append(contentsOf: samples)
            }
        }

        // Live transcription outputs
        if liveMode {
            // Parakeet (native streaming): forward every converted buffer.
            if let onLiveBuffer = onLiveBuffer {
                onLiveBuffer(convertedBuffer)
            }

            // WhisperKit (VAD-gated chunking): accumulate speech, emit a segment
            // once a short trailing-silence gap follows detected speech.
            if onSpeechSegment != nil, let channelData = convertedBuffer.floatChannelData {
                let frameCount = Int(convertedBuffer.frameLength)
                let samples = Array(UnsafeBufferPointer(start: channelData[0], count: frameCount))
                if speaking {
                    // On onset, seed the segment with retained pre-roll so the
                    // leading word survives detector latency.
                    if !liveSegmentHasSpeech {
                        liveSegment.append(contentsOf: livePreRoll)
                    }
                    liveSegmentHasSpeech = true
                    liveLastSpeechTime = Date()
                    liveSegment.append(contentsOf: samples)
                    // Continuous speech: flush at the quietest point near 30 s,
                    // carrying the remainder forward so nothing is dropped.
                    if liveSegment.count >= SegmentationPolicy.maxSegmentSamples {
                        let cut = SegmentationPolicy.splitIndex(for: liveSegment)
                        let head = Array(liveSegment[..<cut])
                        liveSegment.removeFirst(cut)
                        onSpeechSegment?(head)
                    }
                } else if liveSegmentHasSpeech {
                    // Keep buffering trailing audio so word tails aren't clipped.
                    liveSegment.append(contentsOf: samples)
                    let silentFor = Date().timeIntervalSince(liveLastSpeechTime)
                    let pause = SegmentationPolicy.requiredPause(
                        segmentSeconds: Double(liveSegment.count) / Double(SegmentationPolicy.sampleRate))
                    if silentFor >= min(liveSilenceGap, pause) {
                        let segment = liveSegment
                        liveSegment.removeAll(keepingCapacity: true)
                        liveSegmentHasSpeech = false
                        onSpeechSegment?(segment)
                    }
                }

                // Maintain the pre-roll ring buffer while idle (no active
                // segment), retaining only the most recent samples.
                if !liveSegmentHasSpeech {
                    livePreRoll.append(contentsOf: samples)
                    let overflow = livePreRoll.count - livePreRollCapacity
                    if overflow > 0 { livePreRoll.removeFirst(overflow) }
                }
            }
        }

        // Check max duration (fire callback only once)
        let elapsed = Date().timeIntervalSince(recordingStartTime)
        if elapsed >= maxDuration && !maxDurationCallbackFired {
            maxDurationCallbackFired = true
            DispatchQueue.main.async { [weak self] in
                self?.onMaxDurationReached?()
            }
            return
        }

        // Silence detection
        if speaking {
            lastSoundTime = Date()
            silenceCallbackFired = false  // Reset so silence can be detected again after speech resumes
        } else if Date().timeIntervalSince(lastSoundTime) >= silenceDuration && !silenceCallbackFired {
            silenceCallbackFired = true
            DispatchQueue.main.async { [weak self] in
                self?.onSilenceDetected?()
            }
        }

        // Auto mic-off: only after `idleTimeout` seconds without speech.
        // `lastSoundTime` is refreshed on every speech frame above, so a
        // speaker who keeps talking never triggers this.
        if !idleTimeoutFired && Date().timeIntervalSince(lastSoundTime) >= idleTimeout {
            idleTimeoutFired = true
            DispatchQueue.main.async { [weak self] in
                self?.onIdleTimeout?()
            }
        }
    }

    /// Convert an audio buffer to whisper.cpp's required format (16kHz, mono, Float32)
    private func convertToWhisperFormat(
        _ buffer: AVAudioPCMBuffer,
        from inputFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let whisperFormat = AudioEngine.whisperFormat

        // If input is already in the right format, return as-is
        if inputFormat.sampleRate == whisperFormat.sampleRate
            && inputFormat.channelCount == whisperFormat.channelCount
            && inputFormat.commonFormat == whisperFormat.commonFormat {
            return buffer
        }

        // Create a converter
        let key = ConverterKey(inputFormat)
        if converterKey != key || audioConverter == nil {
            audioConverter = AVAudioConverter(from: inputFormat, to: whisperFormat)
            converterKey = key
        }

        guard let converter = audioConverter else {
            VocaLogger.error(.audioEngine, "Failed to create audio format converter")
            return nil
        }

        // Calculate output frame capacity based on sample rate ratio
        let ratio = whisperFormat.sampleRate / inputFormat.sampleRate
        let outputFrameCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio)

        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: whisperFormat,
            frameCapacity: outputFrameCapacity
        ) else {
            return nil
        }

        var error: NSError?
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            outStatus.pointee = .haveData
            return buffer
        }

        converter.convert(to: outputBuffer, error: &error, withInputFrom: inputBlock)

        if let error = error {
            VocaLogger.error(.audioEngine, "Conversion error: \(error)")
            return nil
        }

        return outputBuffer
    }

    /// Adaptive speech detection for the fallback energy VAD. Tracks the ambient
    /// noise floor as a slowly-rising envelope minimum and reports speech only
    /// when energy rises clearly above it. This keeps steady background noise
    /// (e.g. a ceiling fan) from being treated as speech, while still respecting
    /// the user's configured `silenceThreshold` as an absolute lower bound.
    private func detectSpeech(energy: Float) -> Bool {
        noiseFloor = min(energy, noiseFloor * noiseFloorCreep + 0.00005)
        let threshold = max(noiseFloor * noiseSpeechFactor,
                            noiseFloor + noiseFloorMinMargin,
                            silenceThreshold)
        return energy > threshold
    }

    /// Calculate the RMS (root mean square) energy of an audio buffer
    private func calculateRMSEnergy(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData else { return 0.0 }

        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return 0.0 }

        var rms: Float = 0.0
        vDSP_rmsqv(channelData[0], 1, &rms, vDSP_Length(frameCount))
        return rms
    }

    static func shouldReportAudioLevel(
        lastReportTime: TimeInterval,
        now: TimeInterval,
        lastReportedLevel: Float,
        currentLevel: Float,
        minInterval: TimeInterval,
        minDelta: Float
    ) -> Bool {
        let timeDelta = now - lastReportTime
        let levelDelta = abs(currentLevel - lastReportedLevel)
        return timeDelta >= minInterval || levelDelta >= minDelta
    }

    // MARK: - Audio Device Enumeration

    /// List available audio input devices
    static func availableInputDevices() -> [AudioDevice] {
        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        ).devices

        let defaultDevice = AVCaptureDevice.default(for: .audio)

        return devices.map { device in
            AudioDevice(
                id: device.uniqueID,
                name: device.localizedName,
                isDefault: device.uniqueID == defaultDevice?.uniqueID
            )
        }
    }
}

// MARK: - AudioDevice

/// Represents an available audio input device
struct AudioDevice: Identifiable, Hashable {
    let id: String
    let name: String
    let isDefault: Bool
}
