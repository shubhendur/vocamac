// TranscriptFilter.swift
// VocaMac
//
// Removes non-speech annotations from ASR output before it is injected.
//
// Whisper (and occasionally Parakeet) describe background sounds instead of
// staying silent: "[coughing]", "(door slams)", "{sneezes}", "*laughs*",
// "[BLANK_AUDIO]". None of this is dictated text, so anything enclosed in
// (), [], {} or <> — and *starred* sound cues — is stripped.

import Foundation

enum TranscriptFilter {

    /// Innermost bracketed spans. Applied repeatedly so nested spans like
    /// "[music (soft)]" are fully removed.
    private static let bracketRegex = try! NSRegularExpression(
        pattern: #"\[[^\[\]]*\]|\([^()]*\)|\{[^{}]*\}|<[^<>]*>|［[^［］]*］|（[^（）]*）"#
    )
    /// Whisper's "*sound*" style cues (single words/short phrases only).
    private static let starRegex = try! NSRegularExpression(pattern: #"\*[^*\n]{1,40}\*"#)
    /// Leftover unmatched bracket characters (e.g. a cue cut at a chunk boundary).
    private static let strayBracketRegex = try! NSRegularExpression(pattern: #"[\[\]{}()<>［］（）]"#)

    static func removeBracketedAnnotations(_ text: String) -> String {
        var s = text
        var previous: String
        repeat {
            previous = s
            s = replace(bracketRegex, in: s, with: " ")
        } while s != previous
        s = replace(starRegex, in: s, with: " ")
        s = replace(strayBracketRegex, in: s, with: " ")
        // Tidy whitespace left behind, and spaces before punctuation.
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #" +([.,!?;:])"#, with: "$1", options: .regularExpression)
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        // A result that is only punctuation (e.g. "[coughs]." -> ".") is noise.
        if s.unicodeScalars.allSatisfy({ CharacterSet.punctuationCharacters.union(.symbols).contains($0) }) {
            return ""
        }
        return s
    }

    private static func replace(_ regex: NSRegularExpression, in s: String, with t: String) -> String {
        regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: t)
    }
}
