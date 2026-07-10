// Logger.swift
// VocaMac
//
// Lightweight logging via os.Logger (Console.app / unified logging).
// No log files are written to disk — nothing is persisted by the app.

import Foundation
import os

/// Log categories for different services and components
enum LogCategory: String {
    case appState = "AppState"
    case audioEngine = "AudioEngine"
    case whisperService = "WhisperService"
    case parakeet = "Parakeet"
    case hotKeyManager = "HotKeyManager"
    case modelManager = "ModelManager"
    case soundManager = "SoundManager"
    case textInjector = "TextInjector"
    case cursorOverlay = "CursorOverlay"
    case onboarding = "Onboarding"
    case general = "General"
}

/// Log levels for filtering and categorization
enum LogLevel: String {
    case debug = "DEBUG"
    case info = "INFO"
    case warning = "WARNING"
    case error = "ERROR"
}

/// Logging framework for VocaMac. Routes messages to the OS unified logging
/// system only (viewable in Console.app / `log stream`). Does not create,
/// write, or rotate any log files on disk.
final class VocaLogger {
    // MARK: - Singleton

    static let shared = VocaLogger()

    // MARK: - Properties

    private let osLogger: os.Logger
    private var currentLogLevel: LogLevel = .info

    // MARK: - Initialization

    private init() {
        self.osLogger = os.Logger(subsystem: "com.vocamac", category: "general")
    }

    // MARK: - Public API

    /// Set the global log level for console output
    static func setLogLevel(_ level: LogLevel) {
        VocaLogger.shared.currentLogLevel = level
    }

    static func debug(_ category: LogCategory, _ message: String) {
        VocaLogger.shared.log(message, level: .debug, category: category)
    }

    static func info(_ category: LogCategory, _ message: String) {
        VocaLogger.shared.log(message, level: .info, category: category)
    }

    static func warning(_ category: LogCategory, _ message: String) {
        VocaLogger.shared.log(message, level: .warning, category: category)
    }

    static func error(_ category: LogCategory, _ message: String) {
        VocaLogger.shared.log(message, level: .error, category: category)
    }

    // MARK: - Private

    private func log(_ message: String, level: LogLevel, category: LogCategory) {
        guard shouldLog(level: level) else { return }

        let formattedMessage = "[\(level.rawValue)] [\(category.rawValue)] \(message)"
        let osLogType: OSLogType = level == .error ? .error : (level == .warning ? .default : .info)
        osLogger.log(level: osLogType, "\(formattedMessage)")
    }

    private func shouldLog(level: LogLevel) -> Bool {
        switch (currentLogLevel, level) {
        case (.debug, _):
            return true
        case (.info, .debug):
            return false
        case (.info, _):
            return true
        case (.warning, .debug), (.warning, .info):
            return false
        case (.warning, _):
            return true
        case (.error, .error):
            return true
        case (.error, _):
            return false
        }
    }
}
