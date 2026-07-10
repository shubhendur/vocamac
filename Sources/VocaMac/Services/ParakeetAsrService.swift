// ParakeetAsrService.swift
// VocaMac
//
// Parakeet TDT v3 ASR powered by FluidAudio (native CoreML, Apple Neural Engine).
//
// Provides two modes:
//   • Batch     — transcribe a finished recording in one shot (AsrManager).
//   • Streaming — live transcription while the user speaks, via FluidAudio's
//                 SlidingWindowAsrManager, which performs VAD-style windowing
//                 and emits confirmed/volatile hypotheses as audio arrives.
//
// Parakeet is the best fit for live transcription on Apple Silicon (M1 Pro):
// the acoustic model runs on the ANE via CoreML and the TDT decoding is cheap,
// so latency stays low without the ONNX Runtime / manual EP wiring that a raw
// .onnx deployment would require.

import Foundation
import AVFoundation
import FluidAudio

// MARK: - ParakeetAsrError

enum ParakeetAsrError: LocalizedError {
    case modelNotLoaded
    case initializationFailed(reason: String)
    case transcriptionFailed(reason: String)
    case emptyAudio
    case macosVersionTooOld(required: String, current: String)

    var errorDescription: String? {
        switch self {
        case .modelNotLoaded:
            return "No Parakeet model is loaded. Please load a model first."
        case .initializationFailed(let reason):
            return "Failed to initialize Parakeet: \(reason)"
        case .transcriptionFailed(let reason):
            return "Transcription failed: \(reason)"
        case .emptyAudio:
            return "No audio data to transcribe."
        case .macosVersionTooOld(let required, let current):
            return "Parakeet requires macOS \(required) or later. Current version: \(current)."
        }
    }
}

// MARK: - ParakeetAsrService

final class ParakeetAsrService: @unchecked Sendable {

    // MARK: - Properties

    /// Loaded FluidAudio models.
    private var models: AsrModels?

    /// Batch transcription manager.
    private var asrManager: AsrManager?

    /// Whether model assets are downloaded and loaded into memory.
    private(set) var modelsReady: Bool = false

    /// Whether a model is currently loaded and ready.
    var isModelLoaded: Bool { models != nil && modelsReady }

    /// Name/variant of the currently loaded model.
    private(set) var loadedModelName: String?

    // MARK: - macOS Version Check

    /// FluidAudio's Parakeet CoreML pipeline requires macOS 14+.
    static func isMacOSVersionSupported() -> Bool {
        if #available(macOS 14.0, *) { return true }
        return false
    }

    static func requiredMacOSVersion() -> String { "14.0 (Sonoma)" }

    /// Whether the Parakeet v3 model assets are already downloaded on disk.
    static func areModelsDownloaded() -> Bool {
        AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: .v3), version: .v3)
    }

    // MARK: - Model Management

    /// Download (if needed) and load the Parakeet v3 model into memory.
    /// - Parameter onProgress: Optional progress callback (0.0 to 1.0).
    func downloadAndLoadModel(onProgress: (@Sendable (Double) -> Void)? = nil) async throws {
        guard Self.isMacOSVersionSupported() else {
            throw ParakeetAsrError.macosVersionTooOld(
                required: Self.requiredMacOSVersion(),
                current: Self.currentMacOSVersion()
            )
        }

        VocaLogger.info(.parakeet, "Downloading and loading Parakeet TDT v3 model...")
        let startTime = CFAbsoluteTimeGetCurrent()

        do {
            onProgress?(0.05)

            // downloadAndLoad handles fetch + CoreML compile in one call.
            // The progress handler reports download bytes; we surface a coarse
            // 0.05 → 0.9 range and reserve the tail for model compilation.
            let loaded = try await AsrModels.downloadAndLoad(version: .v3) { progress in
                onProgress?(0.05 + progress.fractionCompleted * 0.85)
            }

            let manager = AsrManager(config: .default)
            try await manager.loadModels(loaded)

            self.models = loaded
            self.asrManager = manager
            self.modelsReady = true
            self.loadedModelName = ModelSize.parakeetV3.rawValue

            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            VocaLogger.info(.parakeet, "Model loaded in \(String(format: "%.2f", elapsed))s")
            onProgress?(1.0)
        } catch {
            VocaLogger.error(.parakeet, "ERROR loading model: \(error)")
            throw ParakeetAsrError.initializationFailed(reason: error.localizedDescription)
        }
    }

    /// Unload the current model and free memory.
    func unloadModel() {
        asrManager = nil
        models = nil
        modelsReady = false
        loadedModelName = nil
        VocaLogger.info(.parakeet, "Model unloaded")
    }

    // MARK: - Batch Transcription

    /// Transcribe a finished recording in one shot.
    /// - Parameters:
    ///   - audioData: Float32 PCM samples at 16kHz mono.
    ///   - language: Ignored (Parakeet v3 is multilingual/auto).
    ///   - translate: Ignored (not supported by Parakeet).
    func transcribe(
        audioData: [Float],
        language: String? = nil,
        translate: Bool = false
    ) async throws -> VocaTranscription {
        guard let manager = asrManager, modelsReady else {
            throw ParakeetAsrError.modelNotLoaded
        }
        guard !audioData.isEmpty else {
            throw ParakeetAsrError.emptyAudio
        }

        let audioLengthSeconds = Double(audioData.count) / 16000.0
        VocaLogger.info(.parakeet, "Transcribing \(String(format: "%.1f", audioLengthSeconds))s of audio...")

        let startTime = CFAbsoluteTimeGetCurrent()
        do {
            let buffer = try Self.audioBuffer(from: audioData)
            let result = try await manager.transcribe(buffer, source: .microphone)
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime

            // Parakeet emits spoken-domain text ("two point one"). Apply inverse
            // text normalization so numbers/versions become digits ("2.1").
            let cleaned = Self.filterHallucinationTokens(result.text)
            let fullText = TextNormalizer.normalizeNumbers(in: cleaned)
            VocaLogger.info(.parakeet, "Transcription completed in \(String(format: "%.2f", elapsed))s")

            return VocaTranscription(
                text: fullText,
                duration: elapsed,
                detectedLanguage: language ?? "auto",
                audioLengthSeconds: audioLengthSeconds,
                modelUsed: .parakeetV3
            )
        } catch {
            throw ParakeetAsrError.transcriptionFailed(reason: error.localizedDescription)
        }
    }

    // MARK: - Audio Conversion

    /// Convert raw Float32 PCM samples to an AVAudioPCMBuffer (16kHz mono).
    private static func audioBuffer(from samples: [Float]) throws -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            throw ParakeetAsrError.transcriptionFailed(reason: "Failed to create audio buffer")
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { ptr in
            buffer.floatChannelData![0].update(from: ptr.baseAddress!, count: samples.count)
        }
        return buffer
    }

    // MARK: - Hallucination Filtering

    private static let hallucinationPatterns: [String] = [
        "[BLANK_AUDIO]", "(blank audio)", "[NO_SPEECH]", "(no speech)",
        "[ Silence ]", "[silence]", "(silence)",
        "[Music]", "(music)", "(applause)", "[Applause]",
    ]

    static func filterHallucinationTokens(_ text: String) -> String {
        var cleaned = text
        for pattern in hallucinationPatterns {
            cleaned = cleaned.replacingOccurrences(of: pattern, with: "", options: .caseInsensitive)
        }
        cleaned = cleaned.replacingOccurrences(of: "  +", with: " ", options: .regularExpression)
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Utilities

    private static func currentMacOSVersion() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    func systemInfo() -> String {
        if isModelLoaded {
            return "Parakeet loaded | Model: \(loadedModelName ?? "unknown") | macOS \(Self.currentMacOSVersion())"
        }
        return "Parakeet not loaded | macOS \(Self.currentMacOSVersion())"
    }
}
