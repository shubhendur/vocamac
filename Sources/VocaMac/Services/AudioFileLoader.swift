// AudioFileLoader.swift
// VocaMac
//
// Decodes an audio or video file of (almost) any AVFoundation-supported format
// into 16kHz mono Float32 PCM samples, ready for the transcription engines.
// Uses AVAssetReader, which handles decompression, resampling and downmixing —
// so mp3, m4a, wav, aac, caf, mov, mp4, m4v, etc. all work, including the audio
// track of a video file.

import Foundation
import AVFoundation

enum AudioFileError: LocalizedError {
    case noAudioTrack
    case decodeFailed(String)
    case emptyAudio

    var errorDescription: String? {
        switch self {
        case .noAudioTrack:
            return "The selected file has no audio track to transcribe."
        case .decodeFailed(let reason):
            return "Could not decode the file: \(reason)"
        case .emptyAudio:
            return "The file produced no audio samples."
        }
    }
}

enum AudioFileLoader {

    /// Target format for the transcription engines.
    private static let targetSampleRate: Double = 16000

    /// Load and convert a file's audio to 16kHz mono Float32 samples.
    static func loadSamples(from url: URL) async throws -> [Float] {
        let asset = AVURLAsset(url: url)

        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = audioTracks.first else {
            throw AudioFileError.noAudioTrack
        }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw AudioFileError.decodeFailed(error.localizedDescription)
        }

        // Linear PCM output settings force decode + resample + downmix to mono.
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: 1,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw AudioFileError.decodeFailed("Reader rejected the audio output configuration.")
        }
        reader.add(output)

        guard reader.startReading() else {
            throw AudioFileError.decodeFailed(reader.error?.localizedDescription ?? "unknown error")
        }

        var samples: [Float] = []
        while let sampleBuffer = output.copyNextSampleBuffer() {
            defer { CMSampleBufferInvalidate(sampleBuffer) }
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let length = CMBlockBufferGetDataLength(blockBuffer)
            guard length > 0 else { continue }

            var data = [UInt8](repeating: 0, count: length)
            let status = data.withUnsafeMutableBytes { raw -> OSStatus in
                CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else { continue }

            let floatCount = length / MemoryLayout<Float>.size
            data.withUnsafeBytes { raw in
                let floatPtr = raw.bindMemory(to: Float.self)
                samples.append(contentsOf: UnsafeBufferPointer(start: floatPtr.baseAddress, count: floatCount))
            }
        }

        if reader.status == .failed {
            throw AudioFileError.decodeFailed(reader.error?.localizedDescription ?? "read failed")
        }
        guard !samples.isEmpty else { throw AudioFileError.emptyAudio }
        return samples
    }
}
