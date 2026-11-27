// SpeechSegmenting.swift
// VocaMac
//
// Common interface for VAD-based speech segmenters. Both the Silero backend
// (SpeechSegmenter, via FluidAudio) and the ten-vad backend (TenVadSegmenter)
// conform, so AppState can select a backend at runtime while the downstream
// transcription pipeline stays identical: feed 16kHz mono buffers via
// `append(_:)`, receive complete speech phrases via the `onSegment` callback,
// and flush any trailing phrase at stop via `finish()`.

import Foundation
import AVFoundation

protocol SpeechSegmenting: AnyObject, Sendable {
    /// Whether the model/engine has been loaded and is ready to run.
    var isReady: Bool { get }

    /// Load the underlying model/engine. Safe to call repeatedly.
    func prepare() async throws

    /// Begin a segmentation session. `onSegment` is called (off the main actor)
    /// with each complete speech phrase's 16kHz mono Float32 samples.
    func start(onSegment: @escaping @Sendable ([Float]) -> Void) async throws

    /// Feed a converted 16kHz mono buffer (called from the audio thread).
    func append(_ buffer: AVAudioPCMBuffer)

    /// Finish the session: drain queued audio and return any in-progress phrase
    /// that had no closing silence (user stopped mid-sentence), or nil.
    func finish() async -> [Float]?
}

/// Which neural VAD backend drives live segmentation.
enum VadBackend: String, CaseIterable, Sendable {
    case silero
    case tenVad

    var displayName: String {
        switch self {
        case .silero: return "Silero (FluidAudio)"
        case .tenVad: return "ten-vad (Agora)"
        }
    }
}

/// Phrase-boundary policy shared by both VAD backends.
///
/// Segments end where the speaker pauses, with an *adaptive* pause length:
/// a short phrase waits for a full `pauseBeforeTranscribe` (the speaker has
/// stopped), but the longer a phrase grows the shorter the pause needed to
/// close it — down to a breath-length gap. People breathe every 5–15 s, so
/// even minutes of non-stop speech are cut at natural word boundaries and
/// transcribed progressively while the speaker keeps talking.
///
/// `maxSegmentDuration` is only a fallback for audio with no detectable gap
/// at all: the cut goes at the quietest point near the limit and the
/// remainder stays buffered, so no audio is ever dropped. It is kept under
/// Whisper's 30 s window so pre-roll + post-roll still fit in one decode.
enum SegmentationPolicy {
    static let pauseBeforeTranscribe: TimeInterval = 2.0
    static let maxSegmentDuration: TimeInterval = 28.0

    /// Silence needed to close a segment that already holds `segmentSeconds`
    /// of audio.
    static func requiredPause(segmentSeconds: Double) -> TimeInterval {
        switch segmentSeconds {
        case ..<8:  return pauseBeforeTranscribe
        case ..<15: return 1.0
        case ..<22: return 0.5
        default:    return 0.25
        }
    }

    /// Whether a growing segment should be closed at the current pause.
    /// Only used for shortened pauses; the full 2 s pause is handled by each
    /// backend's normal end-of-speech logic.
    static func shouldSoftCut(segmentSamples: Int, trailingSilenceSamples: Int) -> Bool {
        let seconds = Double(segmentSamples) / Double(sampleRate)
        let pause = requiredPause(segmentSeconds: seconds)
        guard pause < pauseBeforeTranscribe else { return false }
        return Double(trailingSilenceSamples) / Double(sampleRate) >= pause
    }
    /// How far back from the limit to search for the quietest cut point.
    static let splitSearchWindow: TimeInterval = 4.0

    static let sampleRate = 16000
    static var maxSegmentSamples: Int { Int(maxSegmentDuration * Double(sampleRate)) }

    /// Index at which to split an over-long buffer: the centre of the
    /// lowest-energy 100 ms window inside the last `splitSearchWindow` seconds
    /// before `maxSegmentSamples`. Everything before it is emitted; everything
    /// from it onward is carried into the next segment.
    static func splitIndex(for samples: [Float]) -> Int {
        let limit = min(samples.count, maxSegmentSamples)
        let window = sampleRate / 10       // 100 ms
        let hop = window / 2               // 50 ms
        let searchStart = max(0, limit - Int(splitSearchWindow * Double(sampleRate)))
        var bestIndex = limit
        var bestEnergy = Float.greatestFiniteMagnitude
        var start = searchStart
        while start + window <= limit {
            var energy: Float = 0
            for i in start..<(start + window) { energy += samples[i] * samples[i] }
            if energy < bestEnergy {
                bestEnergy = energy
                bestIndex = start + window / 2
            }
            start += hop
        }
        return max(1, bestIndex)
    }
}
