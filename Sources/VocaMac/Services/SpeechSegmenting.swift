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
