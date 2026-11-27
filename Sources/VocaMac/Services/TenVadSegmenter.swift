// TenVadSegmenter.swift
// VocaMac
//
// Voice-activity detection via Agora's ten-vad (prebuilt native macOS
// framework). ten-vad is a lightweight neural VAD with very low speech↔silence
// transition latency — its headline advantage over Silero for not clipping word
// boundaries.
//
// ten-vad exposes only a per-frame probability (16-bit PCM, fixed hop size), so
// the full segmentation state machine — onset/offset hysteresis, pre-roll ring
// buffer, hangover, and min-speech gating — is implemented here, mirroring the
// tuning in `SpeechSegmenter` so the two backends behave interchangeably.
//
// Selectable as an alternative to the Silero backend via Settings.

import Foundation
import AVFoundation
import ten_vad

final class TenVadSegmenter: SpeechSegmenting, @unchecked Sendable {

    // MARK: - Tuning (mirrors SpeechSegmenter)

    static let onsetThreshold: Float = 0.5
    static let offsetThreshold: Float = 0.35
    static let hangoverSilence: TimeInterval = SegmentationPolicy.pauseBeforeTranscribe
    static let minSpeechDuration: TimeInterval = 0.2
    static let preRollDuration: TimeInterval = 0.4
    /// Recreate the ten-vad handle after this much continuous idle silence so
    /// internal state can't drift and suppress the next onset.
    static let idleResetDuration: TimeInterval = 20.0

    private static let sampleRate = 16000
    /// ten-vad analysis hop: 256 samples = 16 ms @ 16 kHz.
    private static let hopSize = 256

    private var preRollCapacity: Int { Int(Self.preRollDuration * Double(Self.sampleRate)) }
    private var minSpeechSamples: Int { Int(Self.minSpeechDuration * Double(Self.sampleRate)) }
    private var hangoverSamples: Int { Int(Self.hangoverSilence * Double(Self.sampleRate)) }
    private var idleResetSamples: Int { Int(Self.idleResetDuration * Double(Self.sampleRate)) }

    // MARK: - Engine state

    private var handle: ten_vad_handle_t?

    // MARK: - Segmentation state

    private var pending: [Float] = []          // sub-hop remainder awaiting a full frame
    private var preRoll: [Float] = []          // rolling pre-onset audio
    private var speechBuffer: [Float] = []      // current phrase
    private var triggered = false
    private var seededPreRoll = 0               // pre-roll samples seeded into the phrase
    private var trailingSilence = 0             // consecutive below-offset samples while triggered
    private var idleSamples = 0                 // consecutive idle samples (for handle refresh)

    private var frameInt16 = [Int16](repeating: 0, count: TenVadSegmenter.hopSize)

    private var continuation: AsyncStream<[Float]>.Continuation?
    private var task: Task<Void, Never>?
    private var onSegment: (@Sendable ([Float]) -> Void)?

    private(set) var isReady = false

    static func isSupported() -> Bool { true }  // native framework, macOS 14+ (package floor)

    // MARK: - Lifecycle

    func prepare() async throws {
        guard handle == nil else { return }
        try createHandle()
        isReady = true
        let version = ten_vad_get_version().map { String(cString: $0) } ?? "unknown"
        VocaLogger.info(.audioEngine, "ten-vad loaded (v\(version), onset=\(Self.onsetThreshold))")
    }

    private func createHandle() throws {
        var newHandle: ten_vad_handle_t?
        // Create with the onset threshold; we read the raw probability and apply
        // our own hysteresis, so the built-in flag is unused.
        let rc = ten_vad_create(&newHandle, Self.hopSize, Self.onsetThreshold)
        guard rc == 0, newHandle != nil else {
            throw NSError(domain: "TenVad", code: Int(rc),
                          userInfo: [NSLocalizedDescriptionKey: "ten_vad_create failed (rc=\(rc))"])
        }
        handle = newHandle
    }

    private func destroyHandle() {
        if handle != nil {
            ten_vad_destroy(&handle)
            handle = nil
        }
    }

    func start(onSegment: @escaping @Sendable ([Float]) -> Void) async throws {
        try await prepare()
        self.onSegment = onSegment
        pending.removeAll(keepingCapacity: true)
        preRoll.removeAll(keepingCapacity: true)
        speechBuffer.removeAll(keepingCapacity: true)
        triggered = false
        seededPreRoll = 0
        trailingSilence = 0
        idleSamples = 0

        let (stream, cont) = AsyncStream<[Float]>.makeStream()
        self.continuation = cont
        task = Task { [weak self] in
            for await frame in stream {
                self?.process(frame)
            }
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData else { return }
        let count = Int(buffer.frameLength)
        pending.append(contentsOf: UnsafeBufferPointer(start: channel[0], count: count))
        while pending.count >= Self.hopSize {
            let frame = Array(pending.prefix(Self.hopSize))
            pending.removeFirst(Self.hopSize)
            continuation?.yield(frame)
        }
    }

    func finish() async -> [Float]? {
        continuation?.finish()
        continuation = nil
        await task?.value
        task = nil

        var tail: [Float]? = nil
        if triggered {
            let segment = speechBuffer
            if segment.count - seededPreRoll - trailingSilence >= minSpeechSamples, !segment.isEmpty {
                tail = segment
            }
        }
        speechBuffer.removeAll(keepingCapacity: true)
        preRoll.removeAll(keepingCapacity: true)
        pending.removeAll(keepingCapacity: true)
        triggered = false
        seededPreRoll = 0
        trailingSilence = 0
        onSegment = nil
        return tail
    }

    deinit { destroyHandle() }

    // MARK: - Processing

    /// Process exactly one hop-sized frame of 16kHz mono Float32 samples.
    private func process(_ frame: [Float]) {
        guard let handle = handle else { return }

        // Float32 → Int16 for ten-vad.
        for i in 0..<Self.hopSize {
            let clamped = max(-1.0, min(1.0, frame[i]))
            frameInt16[i] = Int16(clamped * 32767.0)
        }

        var probability: Float = 0
        var flag: Int32 = 0
        let rc = frameInt16.withUnsafeBufferPointer { ptr in
            ten_vad_process(handle, ptr.baseAddress, Self.hopSize, &probability, &flag)
        }
        guard rc == 0 else {
            VocaLogger.error(.audioEngine, "ten_vad_process failed (rc=\(rc))")
            return
        }

        // Pre-roll holds audio from before this frame (added after processing),
        // so the onset frame isn't duplicated in the phrase.
        defer { appendToPreRoll(frame) }

        if probability >= Self.onsetThreshold {
            // Confident speech.
            trailingSilence = 0
            idleSamples = 0
            if !triggered {
                triggered = true
                speechBuffer.removeAll(keepingCapacity: true)
                speechBuffer.append(contentsOf: preRoll)  // pre-roll prevents leading-word clip
                seededPreRoll = preRoll.count
            }
            speechBuffer.append(contentsOf: frame)
            flushIfTooLong()
        } else if probability < Self.offsetThreshold {
            // Confident silence.
            if triggered {
                // Keep buffering trailing audio (natural post-roll) during hangover.
                speechBuffer.append(contentsOf: frame)
                trailingSilence += frame.count
                if trailingSilence >= hangoverSamples
                    || SegmentationPolicy.shouldSoftCut(segmentSamples: speechBuffer.count,
                                                        trailingSilenceSamples: trailingSilence) {
                    closeSegment()
                }
            } else {
                maybeRefreshOnIdle(frame.count)
            }
        } else {
            // Hysteresis hold band (offset ≤ prob < onset): sustain the phrase
            // without counting toward the hangover so a brief dip mid-word
            // doesn't split it.
            if triggered {
                speechBuffer.append(contentsOf: frame)
                trailingSilence = 0
                flushIfTooLong()
            } else {
                maybeRefreshOnIdle(frame.count)
            }
        }
    }

    private func closeSegment() {
        // Trim the hangover silence down to a short post-roll (see SpeechSegmenter).
        let keepTail = Int(0.4 * Double(Self.sampleRate))
        let segment = Array(speechBuffer.prefix(speechBuffer.count - max(0, trailingSilence - keepTail)))
        let speechLen = segment.count - seededPreRoll - trailingSilence
        speechBuffer.removeAll(keepingCapacity: true)
        triggered = false
        seededPreRoll = 0
        trailingSilence = 0
        idleSamples = 0
        // Reject blips shorter than the minimum speech duration.
        if speechLen >= minSpeechSamples, !segment.isEmpty {
            onSegment?(segment)
        }
    }

    /// Continuous speech with no detectable pause: emit up to the quietest point near
    /// the 30 s limit and keep the rest buffered (phrase stays open, no loss).
    private func flushIfTooLong() {
        guard speechBuffer.count >= SegmentationPolicy.maxSegmentSamples else { return }
        let cut = SegmentationPolicy.splitIndex(for: speechBuffer)
        let head = Array(speechBuffer[..<cut])
        speechBuffer.removeFirst(cut)
        seededPreRoll = 0
        onSegment?(head)
    }

    private func maybeRefreshOnIdle(_ sampleCount: Int) {
        idleSamples += sampleCount
        guard idleSamples >= idleResetSamples else { return }
        idleSamples = 0
        // Recreate the handle so internal state drift can't suppress the next
        // onset after a long pause.
        destroyHandle()
        try? createHandle()
    }

    private func appendToPreRoll(_ frame: [Float]) {
        preRoll.append(contentsOf: frame)
        let overflow = preRoll.count - preRollCapacity
        if overflow > 0 { preRoll.removeFirst(overflow) }
    }
}
