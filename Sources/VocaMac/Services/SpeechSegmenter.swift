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

import Foundation
import AVFoundation
import FluidAudio

final class SpeechSegmenter: @unchecked Sendable {

    // MARK: - Properties

    private var vad: VadManager?
    private var state = VadStreamState.initial()
    private var speechBuffer: [Float] = []
    private var pending: [Float] = []
    private var triggered = false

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
        vad = try await VadManager(config: .default)
        isReady = true
        VocaLogger.info(.audioEngine, "Silero VAD model loaded")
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
        self.triggered = false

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
            if !samples.isEmpty { tail = samples }
        }
        speechBuffer.removeAll(keepingCapacity: true)
        pending.removeAll(keepingCapacity: true)
        triggered = false
        onSegment = nil
        return tail
    }

    // MARK: - Processing

    private func process(_ chunk: [Float], vad: VadManager) async {
        do {
            let result = try await vad.processStreamingChunk(chunk, state: state)
            state = result.state

            if let event = result.event {
                if event.isStart {
                    triggered = true
                    speechBuffer.removeAll(keepingCapacity: true)
                    speechBuffer.append(contentsOf: chunk)
                } else if event.isEnd {
                    if triggered { speechBuffer.append(contentsOf: chunk) }
                    triggered = false
                    let segment = speechBuffer
                    speechBuffer.removeAll(keepingCapacity: true)
                    if !segment.isEmpty { onSegment?(segment) }
                }
            } else if triggered {
                speechBuffer.append(contentsOf: chunk)
            }
        } catch {
            VocaLogger.error(.audioEngine, "VAD processing failed: \(error.localizedDescription)")
        }
    }
}
