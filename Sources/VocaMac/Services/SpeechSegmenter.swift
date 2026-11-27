// SpeechSegmenter.swift
// VocaMac
//
// Neural voice-activity detection (Silero VAD via FluidAudio). Unlike an energy
// threshold — which cannot tell steady background noise (e.g. a ceiling fan)
// from quiet speech — Silero scores the *probability that audio is speech*, so
// stationary noise is reliably ignored.
//
// Feed converted 16kHz mono buffers via `append(_:)`; complete speech phrases
// (bounded by Silero's start/end events) are delivered through `onSegment`.
//
// Robust-segmentation design (fixes dropped words + failure to resume after a
// long pause):
//   • Tuned hysteresis — a lower onset threshold (0.5) so quiet or resumed
//     speech still triggers, with a lower offset threshold (0.35) so brief dips
//     mid-word don't close the phrase. FluidAudio's `.default` (0.85) is tuned
//     for precision and misses soft dictation.
//   • Pre-roll ring buffer — we continuously retain the most recent ~300 ms of
//     audio even while idle, and prepend it when speech starts. Silero (like any
//     neural VAD) reports the onset a beat *after* speech actually begins, so
//     without pre-roll the first syllable/word is clipped.
//   • Hangover — `minSilenceDuration` (0.7 s) keeps the phrase open through
//     natural inter-word pauses instead of cutting the trailing word.
//   • Min-speech gating — phrases with less than `minSpeechDuration` of actual
//     speech are dropped as noise blips.
//   • Long-idle model reset — Silero's recurrent state is refreshed after a long
//     continuous silence so accumulated state drift can't suppress the next
//     onset (the "won't transcribe after a few minutes' pause" symptom).

import Foundation
import AVFoundation
import FluidAudio

final class SpeechSegmenter: SpeechSegmenting, @unchecked Sendable {

    // MARK: - Tuning

    /// Onset probability threshold — lower than FluidAudio's precision-tuned
    /// 0.85 so quiet/resumed speech still triggers a segment.
    static let onsetThreshold: Float = 0.5
    /// Offset = onset − offsetGap (0.35). Kept below onset for hysteresis so the
    /// phrase stays open through brief mid-word probability dips.
    static let offsetGap: Float = 0.15
    /// Trailing silence that must elapse before a phrase is closed (hangover).
    static let hangoverSilence: TimeInterval = SegmentationPolicy.pauseBeforeTranscribe
    /// Minimum real-speech duration to accept a phrase (rejects coughs/clicks).
    static let minSpeechDuration: TimeInterval = 0.2
    /// Audio retained before onset and prepended to each phrase (pre-roll).
    /// Must exceed one Silero chunk (256 ms): the onset is only detected on the
    /// chunk where probability crosses the threshold, and the soft start of the
    /// word usually sits in the chunk(s) *before* it.
    static let preRollDuration: TimeInterval = 0.6
    /// After this much continuous silence, refresh Silero's recurrent state to
    /// prevent drift that can suppress the next onset after a long pause.
    static let idleResetDuration: TimeInterval = 20.0
    /// Trailing silence kept on each phrase after the hangover is trimmed.
    static let postRollDuration: TimeInterval = 0.4

    private static let sampleRate = 16000

    private var preRollCapacity: Int { Int(Self.preRollDuration * Double(Self.sampleRate)) }
    private var minSpeechSamples: Int { Int(Self.minSpeechDuration * Double(Self.sampleRate)) }
    private var idleResetSamples: Int { Int(Self.idleResetDuration * Double(Self.sampleRate)) }

    /// Segmentation config passed to FluidAudio's streaming state machine. The
    /// onset threshold itself comes from the `VadManager`'s `VadConfig`.
    private let segmentationConfig = VadSegmentationConfig(
        minSpeechDuration: SpeechSegmenter.minSpeechDuration,
        minSilenceDuration: SpeechSegmenter.hangoverSilence,
        speechPadding: 0.1,
        negativeThresholdOffset: SpeechSegmenter.offsetGap
    )

    // MARK: - Properties

    private var vad: VadManager?
    private var state = VadStreamState.initial()
    private var speechBuffer: [Float] = []
    private var pending: [Float] = []
    private var triggered = false

    /// Rolling buffer of the most recent audio, maintained even while idle, so
    /// the pre-roll can be prepended to a phrase on speech onset.
    private var preRoll: [Float] = []
    /// Count of samples appended to `speechBuffer` before real speech began
    /// (i.e. the seeded pre-roll), so min-speech gating measures speech only.
    private var seededPreRoll = 0
    /// Chunks processed since the last speech event, used to trigger a model
    /// state refresh after a long idle stretch.
    private var idleSamples = 0
    /// Consecutive below-offset audio while a phrase is open (for adaptive cuts).
    private var trailingSilence = 0

    /// Silero operates on fixed 4096-sample (256ms @16kHz) chunks.
    private let chunkSize = VadManager.chunkSize

    private var continuation: AsyncStream<[Float]>.Continuation?
    private var task: Task<Void, Never>?
    private var onSegment: (@Sendable ([Float]) -> Void)?

    /// Whether a model has been loaded and the segmenter is ready to run.
    private(set) var isReady = false

    static func isSupported() -> Bool {
        if #available(macOS 14.0, *) { return true }
        return false
    }

    // MARK: - Lifecycle

    /// Load the Silero VAD model (downloads on first use). Safe to call repeatedly.
    func prepare() async throws {
        guard vad == nil else { return }
        // Lower the onset threshold from FluidAudio's precision-tuned default so
        // soft dictation and resumed speech reliably trigger.
        vad = try await VadManager(config: VadConfig(defaultThreshold: Self.onsetThreshold))
        isReady = true
        VocaLogger.info(.audioEngine, "Silero VAD model loaded (onset=\(Self.onsetThreshold))")
    }

    /// Begin a segmentation session. `onSegment` is called (off the main actor)
    /// with each complete speech phrase's samples.
    func start(onSegment: @escaping @Sendable ([Float]) -> Void) async throws {
        try await prepare()
        guard let vad = vad else { return }

        self.onSegment = onSegment
        self.state = await vad.makeStreamState()
        self.speechBuffer.removeAll(keepingCapacity: true)
        self.pending.removeAll(keepingCapacity: true)
        self.preRoll.removeAll(keepingCapacity: true)
        self.seededPreRoll = 0
        self.idleSamples = 0
        self.triggered = false
        self.trailingSilence = 0

        let (stream, cont) = AsyncStream<[Float]>.makeStream()
        self.continuation = cont
        task = Task { [weak self] in
            for await chunk in stream {
                await self?.process(chunk, vad: vad)
            }
        }
    }

    /// Feed a converted 16kHz mono buffer (called from the audio thread).
    func append(_ buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData else { return }
        let count = Int(buffer.frameLength)
        pending.append(contentsOf: UnsafeBufferPointer(start: channel[0], count: count))
        while pending.count >= chunkSize {
            let chunk = Array(pending.prefix(chunkSize))
            pending.removeFirst(chunkSize)
            continuation?.yield(chunk)
        }
    }

    /// Finish the session: drain queued audio and return any in-progress speech
    /// phrase that had no closing silence (i.e. the user stopped mid-sentence).
    func finish() async -> [Float]? {
        continuation?.finish()
        continuation = nil
        await task?.value
        task = nil

        var tail: [Float]? = nil
        if triggered {
            var samples = speechBuffer
            samples.append(contentsOf: pending)  // include the last partial chunk
            // Gate the trailing phrase on real-speech length too.
            // Exclude trailing silence so a buffer that is only silence (e.g.
            // left over after an adaptive cut) isn't sent to Whisper.
            if samples.count - seededPreRoll - trailingSilence >= minSpeechSamples, !samples.isEmpty {
                tail = samples
            }
        }
        speechBuffer.removeAll(keepingCapacity: true)
        pending.removeAll(keepingCapacity: true)
        preRoll.removeAll(keepingCapacity: true)
        seededPreRoll = 0
        trailingSilence = 0
        triggered = false
        onSegment = nil
        return tail
    }

    // MARK: - Processing

    private func process(_ chunk: [Float], vad: VadManager) async {
        do {
            // The pre-roll holds audio from *before* this chunk; this chunk is
            // added after processing. (Previously the chunk was in the pre-roll
            // and appended again on onset, duplicating 256 ms of audio and
            // leaving only ~44 ms of real lead-in — clipping soft word onsets.)
            defer { appendToPreRoll(chunk) }

            let result = try await vad.processStreamingChunk(
                chunk, state: state, config: segmentationConfig
            )
            state = result.state

            if let event = result.event {
                if event.isStart {
                    triggered = true
                    idleSamples = 0
                    // Seed the phrase with retained pre-roll audio so the leading
                    // word isn't clipped by Silero's onset latency, then add the
                    // triggering chunk.
                    speechBuffer.removeAll(keepingCapacity: true)
                    speechBuffer.append(contentsOf: preRoll)
                    seededPreRoll = preRoll.count
                    trailingSilence = 0
                    speechBuffer.append(contentsOf: chunk)
                } else if event.isEnd {
                    if triggered { speechBuffer.append(contentsOf: chunk) }
                    triggered = false
                    // The buffer ends with ~`hangoverSilence` of silence. Keep a
                    // short tail (word endings) and drop the rest: long silence
                    // makes Whisper hallucinate ("Thank you.") and slows decoding.
                    let trailing = min(speechBuffer.count, Int(Self.hangoverSilence * Double(Self.sampleRate)))
                    let keepTail = Int(Self.postRollDuration * Double(Self.sampleRate))
                    let segment = Array(speechBuffer.prefix(speechBuffer.count - max(0, trailing - keepTail)))
                    let speechLen = speechBuffer.count - seededPreRoll - trailing
                    speechBuffer.removeAll(keepingCapacity: true)
                    seededPreRoll = 0
                    idleSamples = 0
                    trailingSilence = 0
                    // Reject blips shorter than the minimum speech duration.
                    if speechLen >= minSpeechSamples, !segment.isEmpty {
                        onSegment?(segment)
                    }
                }
            } else if triggered {
                speechBuffer.append(contentsOf: chunk)
                if result.probability < Self.onsetThreshold - Self.offsetGap {
                    trailingSilence += chunk.count
                } else {
                    trailingSilence = 0
                }
                softCutIfPaused()
                flushIfTooLong()
            } else {
                // Idle (no active phrase). Refresh Silero's recurrent state after
                // a long continuous silence so accumulated drift can't suppress
                // the next onset — the "won't resume after minutes" failure.
                idleSamples += chunk.count
                if idleSamples >= idleResetSamples {
                    state.modelState = .initial()
                    idleSamples = 0
                }
            }
        } catch {
            VocaLogger.error(.audioEngine, "VAD processing failed: \(error.localizedDescription)")
        }
    }

    /// Long phrase + a shorter (breath-length) pause: emit it now. Silero's own
    /// state stays "in speech"; if the speaker really stopped, its end event
    /// later finds only silence in the buffer and the min-speech gate drops it.
    private func softCutIfPaused() {
        guard SegmentationPolicy.shouldSoftCut(segmentSamples: speechBuffer.count,
                                               trailingSilenceSamples: trailingSilence) else { return }
        let segment = speechBuffer
        speechBuffer.removeAll(keepingCapacity: true)
        seededPreRoll = 0
        trailingSilence = 0
        onSegment?(segment)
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

    /// Keep only the most recent `preRollCapacity` samples.
    private func appendToPreRoll(_ chunk: [Float]) {
        preRoll.append(contentsOf: chunk)
        let overflow = preRoll.count - preRollCapacity
        if overflow > 0 {
            preRoll.removeFirst(overflow)
        }
    }
}
