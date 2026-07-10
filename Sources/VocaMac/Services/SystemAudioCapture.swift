// SystemAudioCapture.swift
// VocaMac
//
// Captures the Mac's system audio output (what plays through the speakers) using
// ScreenCaptureKit, and emits 16kHz mono Float32 buffers matching the format used
// by the transcription pipeline. Requires Screen Recording permission.

import Foundation
import AVFoundation
import ScreenCaptureKit

final class SystemAudioCapture: NSObject, @unchecked Sendable {

    // MARK: - Properties

    private var stream: SCStream?
    private var converter: AVAudioConverter?
    private let sampleQueue = DispatchQueue(label: "com.vocamac.system-audio", qos: .userInteractive)
    private var isRunning = false

    /// Target format for the transcription pipeline (16kHz mono Float32).
    private static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16000.0,
        channels: 1,
        interleaved: false
    )!

    /// Called on the sample queue with each converted 16kHz mono buffer.
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?

    // MARK: - Permission

    /// Whether Screen Recording permission has been granted (required for audio).
    /// Querying shareable content triggers the permission prompt on first use.
    static func isScreenRecordingAuthorized() async -> Bool {
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Capture Control

    /// Begin capturing system audio. Throws if no display is available or
    /// Screen Recording permission is denied.
    func start() async throws {
        guard !isRunning else { return }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw NSError(domain: "SystemAudioCapture", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No display available for audio capture."])
        }

        // Capture audio only — video is required by SCStream but we keep it minimal.
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true  // don't record our own sounds
        config.sampleRate = 48000
        config.channelCount = 2
        // Keep video overhead tiny — we discard video frames.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
        try await stream.startCapture()

        self.stream = stream
        self.isRunning = true
        VocaLogger.info(.audioEngine, "System audio capture started")
    }

    /// Stop capturing system audio.
    func stop() {
        guard isRunning, let stream = stream else { return }
        isRunning = false
        self.stream = nil
        Task {
            try? await stream.stopCapture()
            VocaLogger.info(.audioEngine, "System audio capture stopped")
        }
    }

    // MARK: - Conversion

    /// Convert a captured audio CMSampleBuffer to 16kHz mono Float32.
    private func convert(_ sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              var asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee,
              let sourceFormat = AVAudioFormat(streamDescription: &asbd) else {
            return nil
        }

        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0,
              let sourceBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat,
                                                  frameCapacity: AVAudioFrameCount(frameCount)) else {
            return nil
        }
        sourceBuffer.frameLength = AVAudioFrameCount(frameCount)

        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frameCount),
            into: sourceBuffer.mutableAudioBufferList
        )
        guard status == noErr else { return nil }

        if converter == nil || converter?.inputFormat != sourceFormat {
            converter = AVAudioConverter(from: sourceFormat, to: Self.targetFormat)
        }
        guard let converter = converter else { return nil }

        let ratio = Self.targetFormat.sampleRate / sourceFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(frameCount) * ratio) + 1
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: capacity) else {
            return nil
        }

        var consumed = false
        var error: NSError?
        converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return sourceBuffer
        }
        if error != nil || outBuffer.frameLength == 0 { return nil }
        return outBuffer
    }
}

// MARK: - SCStreamOutput

extension SystemAudioCapture: SCStreamOutput {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, isRunning,
              CMSampleBufferDataIsReady(sampleBuffer),
              let converted = convert(sampleBuffer) else {
            return
        }
        onBuffer?(converted)
    }
}
