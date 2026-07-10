// ModelManager.swift
// VocaMac
//
// Manages WhisperKit model lifecycle (download/cache/discovery). Parakeet models
// are managed by FluidAudio via ParakeetAsrService, so this type only reports
// their status and cache location for the shared Models UI.

import Foundation
import WhisperKit
import FluidAudio

// MARK: - ModelManagerError

enum ModelManagerError: LocalizedError {
    case modelNotAvailable(String)
    case downloadFailed(reason: String)
    case deviceNotSupported(model: String)
    case engineMismatch

    var errorDescription: String? {
        switch self {
        case .modelNotAvailable(let name):
            return "Model '\(name)' is not available."
        case .downloadFailed(let reason):
            return "Model download failed: \(reason)"
        case .deviceNotSupported(let model):
            return "Model '\(model)' is too large for this device."
        case .engineMismatch:
            return "Model engine mismatch. Use the correct download method for the model type."
        }
    }
}

// MARK: - ModelManager

final class ModelManager {

    // MARK: - Properties

    /// HuggingFace repository for WhisperKit CoreML models
    private let whisperRepo = "argmaxinc/whisperkit-coreml"

    /// Local base directory passed to WhisperKit's downloadBase config.
    private var downloadBase: URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first!
        return appSupport
            .appendingPathComponent("VocaMac")
            .appendingPathComponent("models")
    }

    /// Actual directory where WhisperKit stores downloaded model files.
    private var whisperStorageBase: URL {
        downloadBase
            .appendingPathComponent("models")
            .appendingPathComponent(whisperRepo)
    }

    /// Directory where FluidAudio caches Parakeet v3 models.
    private var parakeetStorageBase: URL {
        AsrModels.defaultCacheDirectory(for: .v3)
    }

    // MARK: - Model Name Mapping

    /// Map a ModelSize enum to WhisperKit model variant name.
    /// Only valid for Whisper engine models.
    func whisperKitModelName(for size: ModelSize) -> String {
        switch size {
        case .tiny:    return "openai_whisper-tiny"
        case .base:    return "openai_whisper-base"
        case .small:   return "openai_whisper-small"
        case .medium:  return "openai_whisper-medium"
        case .largeV3: return "openai_whisper-large-v3"
        case .parakeetV3:
            fatalError("whisperKitModelName called for Parakeet model \(size.rawValue)")
        }
    }

    // MARK: - Model Discovery

    /// Get WhisperKit's recommendation for the current device
    func deviceRecommendation() -> (defaultModel: String, supported: [String], disabled: [String]) {
        let rec = WhisperKit.recommendedModels()
        return (
            defaultModel: rec.default,
            supported: rec.supported,
            disabled: rec.disabled
        )
    }

    /// Check if a model is downloaded locally (both WhisperKit and Parakeet)
    func isModelDownloaded(_ size: ModelSize) -> Bool {
        switch size.engine {
        case .whisper:
            let modelName = whisperKitModelName(for: size)
            let modelDir = whisperStorageBase.appendingPathComponent(modelName)
            return FileManager.default.fileExists(atPath: modelDir.path)
        case .parakeet:
            return ParakeetAsrService.areModelsDownloaded()
        }
    }

    /// Get the local folder path for a downloaded model (WhisperKit only)
    func modelFolder(for size: ModelSize) -> URL? {
        switch size.engine {
        case .whisper:
            let modelName = whisperKitModelName(for: size)
            let modelDir = whisperStorageBase.appendingPathComponent(modelName)
            return FileManager.default.fileExists(atPath: modelDir.path) ? modelDir : nil
        case .parakeet:
            return nil  // Managed by FluidAudio; load via ParakeetAsrService.
        }
    }

    /// List all downloaded models
    func downloadedModels() -> [ModelSize] {
        ModelSize.allCases.filter { isModelDownloaded($0) }
    }

    /// Check if a model size is supported on this device
    func isModelSupported(_ size: ModelSize) -> Bool {
        switch size.engine {
        case .whisper:
            let rec = WhisperKit.recommendedModels()
            return !rec.disabled.contains(where: { $0.contains(size.rawValue) })
        case .parakeet:
            return ParakeetAsrService.isMacOSVersionSupported()
        }
    }

    // MARK: - Whisper Model Download

    /// Download a Whisper model using WhisperKit's built-in download mechanism
    func downloadWhisperModel(
        size: ModelSize,
        onProgress: @escaping (Double) -> Void
    ) async throws {
        guard size.engine == .whisper else {
            throw ModelManagerError.engineMismatch
        }

        VocaLogger.info(.modelManager, "Downloading Whisper model: \(whisperKitModelName(for: size))")

        try FileManager.default.createDirectory(
            at: downloadBase,
            withIntermediateDirectories: true
        )

        do {
            let config = WhisperKitConfig(model: whisperKitModelName(for: size))
            config.downloadBase = downloadBase
            config.prewarm = false
            config.load = false

            onProgress(0.05)

            let progressTask = Task { @Sendable in
                var currentProgress = 0.05
                do {
                    while !Task.isCancelled && currentProgress < 0.90 {
                        try await Task.sleep(nanoseconds: 800_000_000)
                        guard !Task.isCancelled else { break }
                        currentProgress += Double.random(in: 0.03...0.08)
                        currentProgress = min(currentProgress, 0.90)
                        onProgress(currentProgress)
                    }
                } catch {
                    // Task was cancelled
                }
            }

            let _ = try await WhisperKit(config)

            progressTask.cancel()
            try? await Task.sleep(nanoseconds: 50_000_000)
            onProgress(1.0)
            VocaLogger.info(.modelManager, "Model '\(whisperKitModelName(for: size))' downloaded successfully")
        } catch {
            throw ModelManagerError.downloadFailed(reason: error.localizedDescription)
        }
    }

    // MARK: - Unified Download (routes to correct engine)

    /// Download a model. Parakeet is handled by ParakeetAsrService (via AppState),
    /// so only WhisperKit models are routed here.
    func downloadModel(
        size: ModelSize,
        onProgress: @escaping (Double) -> Void
    ) async throws {
        switch size.engine {
        case .whisper:
            try await downloadWhisperModel(size: size, onProgress: onProgress)
        case .parakeet:
            throw ModelManagerError.engineMismatch
        }
    }

    /// Cancel an active download
    func cancelDownload(for size: ModelSize) {
        VocaLogger.info(.modelManager, "Download cancellation requested for \(size.displayName)")
    }

    // MARK: - Model Deletion

    /// Delete a downloaded model's local files (both engines)
    func deleteModel(_ size: ModelSize) throws {
        let modelDir: URL
        switch size.engine {
        case .whisper:
            let modelName = whisperKitModelName(for: size)
            modelDir = whisperStorageBase.appendingPathComponent(modelName)
        case .parakeet:
            modelDir = parakeetStorageBase
        }

        if FileManager.default.fileExists(atPath: modelDir.path) {
            try FileManager.default.removeItem(at: modelDir)
            VocaLogger.info(.modelManager, "Deleted model: \(size.rawValue)")
        }
    }

    // MARK: - Utilities

    /// Get total disk space used by downloaded models (both engines)
    func totalDiskUsage() -> Int64 {
        var total: Int64 = 0
        let fm = FileManager.default

        if fm.fileExists(atPath: whisperStorageBase.path) {
            total += directorySize(whisperStorageBase)
        }
        if fm.fileExists(atPath: parakeetStorageBase.path) {
            total += directorySize(parakeetStorageBase)
        }

        return total
    }

    private func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var totalSize: Int64 = 0
        if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let fileURL as URL in enumerator {
                if let attrs = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
                   let size = attrs.fileSize {
                    totalSize += Int64(size)
                }
            }
        }
        return totalSize
    }

    /// Human-readable disk usage string
    func diskUsageDescription() -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: totalDiskUsage())
    }
}
