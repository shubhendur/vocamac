// TextNormalizer.swift
// VocaMac
//
// Inverse Text Normalization (ITN) for spoken-domain ASR output.
//
// Models like Parakeet (NVIDIA NeMo) transcribe in the "spoken domain": they
// emit "one hundred twenty three" instead of "123", "two point one" instead of
// "2.1". Whisper is trained on written-form text and does this implicitly, which
// is why Whisper "just works" on numbers and Parakeet does not.
//
// The NeMo world solves this with the Python `nemo_text_processing` library.
// That isn't available in a native Swift / CoreML app, so this file implements a
// pragmatic English ITN pass covering the cases that matter for dictation:
// cardinals (up to trillions), decimals via "point", and simple ordinals.
//
// This is intentionally scoped to numbers — the highest-value, lowest-risk part
// of ITN. Dates, currency, and units are deliberately left as spoken words to
// avoid mis-conversions in free-form dictation.

import Foundation

enum TextNormalizer {

    // MARK: - Public API

    /// Apply inverse text normalization to a transcription string, converting
    /// spoken number words into digits ("two point one" -> "2.1").
    static func normalizeNumbers(in text: String) -> String {
        guard !text.isEmpty else { return text }

        let tokens = tokenize(text)
        var output: [String] = []
        var i = 0

        while i < tokens.count {
            let token = tokens[i]

            if token.isWord, isNumberStart(token.text) {
                // Greedily consume the longest run of number words starting here,
                // stepping over the single-space separators between them. `j`
                // advances to the token just past the last consumed number word.
                var run: [String] = []
                var j = i
                var lastNumberEnd = i
                while j < tokens.count {
                    let t = tokens[j]
                    if t.isWord {
                        if isNumberWord(t.text) {
                            run.append(t.text)
                            j += 1
                            lastNumberEnd = j
                        } else {
                            break
                        }
                    } else if t.text == " " {
                        // Allow a single space between number words; stop on
                        // punctuation or newlines so numbers don't span clauses.
                        j += 1
                    } else {
                        break
                    }
                }

                if let converted = convertRun(run) {
                    output.append(converted)
                    i = lastNumberEnd
                    continue
                }
            }

            output.append(token.text)
            i += 1
        }

        return reassemble(output, from: tokens)
    }

    // MARK: - Tokenization

    private struct Token {
        let text: String
        let isWord: Bool          // true = alphanumeric word, false = whitespace/punctuation
    }

    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var current = ""
        var currentIsWord = false

        func flush() {
            if !current.isEmpty {
                tokens.append(Token(text: current, isWord: currentIsWord))
                current = ""
            }
        }

        for ch in text {
            let isWordChar = ch.isLetter || ch.isNumber
            if current.isEmpty {
                current.append(ch)
                currentIsWord = isWordChar
            } else if isWordChar == currentIsWord {
                current.append(ch)
            } else {
                flush()
                current.append(ch)
                currentIsWord = isWordChar
            }
        }
        flush()
        return tokens
    }

    /// Reassemble output words while preserving the original inter-word
    /// separators (spaces/punctuation) that were not part of number runs.
    /// Because runs collapse multiple word-tokens into one, we simply re-join the
    /// resulting sequence, inserting a single space between adjacent word-like
    /// tokens and emitting separators verbatim.
    private static func reassemble(_ output: [String], from _: [Token]) -> String {
        var result = ""
        for (idx, piece) in output.enumerated() {
            if idx > 0 {
                let prev = output[idx - 1]
                let needsSpace = isWordLike(prev) && isWordLike(piece)
                if needsSpace { result += " " }
            }
            result += piece
        }
        // Collapse any accidental double spaces.
        return result.replacingOccurrences(of: "  +", with: " ", options: .regularExpression)
    }

    private static func isWordLike(_ s: String) -> Bool {
        guard let first = s.first else { return false }
        return first.isLetter || first.isNumber
    }

    // MARK: - Number vocabulary

    private static let units: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
        "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14,
        "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18,
        "nineteen": 19,
    ]

    private static let tens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
        "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]

    private static let scales: [String: Int] = [
        "hundred": 100, "thousand": 1000, "million": 1_000_000,
        "billion": 1_000_000_000, "trillion": 1_000_000_000_000,
    ]

    /// Ordinal words -> cardinal value (we emit the digit form, e.g. "third" -> "3").
    private static let ordinals: [String: Int] = [
        "zeroth": 0, "first": 1, "second": 2, "third": 3, "fourth": 4,
        "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9,
        "tenth": 10, "eleventh": 11, "twelfth": 12, "thirteenth": 13,
        "fourteenth": 14, "fifteenth": 15, "sixteenth": 16, "seventeenth": 17,
        "eighteenth": 18, "nineteenth": 19, "twentieth": 20, "thirtieth": 30,
        "fortieth": 40, "fiftieth": 50, "sixtieth": 60, "seventieth": 70,
        "eightieth": 80, "ninetieth": 90, "hundredth": 100, "thousandth": 1000,
    ]

    private static func key(_ s: String) -> String { s.lowercased() }

    private static func isNumberWord(_ s: String) -> Bool {
        let k = key(s)
        return units[k] != nil || tens[k] != nil || scales[k] != nil
            || ordinals[k] != nil || k == "point" || k == "and"
    }

    /// A number run must START with a value word (not "and"/"point"/scale) so we
    /// don't swallow leading conjunctions like "and" in normal prose.
    private static func isNumberStart(_ s: String) -> Bool {
        let k = key(s)
        return units[k] != nil || tens[k] != nil || ordinals[k] != nil
    }

    // MARK: - Run conversion

    /// Convert a run of number words to its digit form. Returns nil if the run
    /// isn't a valid number (so the original words are left untouched).
    private static func convertRun(_ words: [String]) -> String? {
        // Trim trailing "and"/"point" with no operand, which aren't real numbers.
        var words = words.map { key($0) }
        while let last = words.last, last == "and" || last == "point" {
            words.removeLast()
        }
        guard !words.isEmpty else { return nil }

        // Split on "point" for decimals: integer part + fractional digit string.
        if let pIdx = words.firstIndex(of: "point") {
            let intWords = Array(words[..<pIdx])
            let fracWords = Array(words[(pIdx + 1)...])
            guard let intVal = parseCardinal(intWords.isEmpty ? ["zero"] : intWords) else { return nil }
            guard let frac = parseDigitSequence(fracWords), !frac.isEmpty else { return nil }
            return "\(intVal).\(frac)"
        }

        // Pure single-digit runs are almost always dictated digit strings
        // (phone numbers, PINs, "one two three" -> "123"), not a cardinal sum.
        let digitOnly = words.filter { $0 != "and" }
        if digitOnly.count >= 2, digitOnly.allSatisfy({ (units[$0] ?? 99) <= 9 }) {
            return digitOnly.map { String(units[$0]!) }.joined()
        }

        // Ordinal handling: a single trailing ordinal word ("twenty first").
        if let last = words.last, let ordVal = ordinals[last] {
            let head = Array(words.dropLast())
            if head.isEmpty {
                return String(ordVal)
            }
            // e.g. "twenty" + "first" -> 21
            if let headVal = parseCardinal(head) {
                // Only combine when it forms a sensible tens+unit ordinal.
                if headVal % 100 == 0 || tens.values.contains(headVal) {
                    return String(headVal + ordVal)
                }
            }
            return nil
        }

        return parseCardinal(words).map(String.init)
    }

    /// Parse a sequence of digit words as literal digits ("one four" -> "14"),
    /// used for the fractional part after "point".
    private static func parseDigitSequence(_ words: [String]) -> String? {
        var digits = ""
        for w in words {
            if w == "and" { continue }
            guard let v = units[w], v <= 9 else {
                // Allow small compound like "point twenty five" -> ".25"
                if let t = parseCardinal([w]) ?? tens[w] {
                    digits += String(t)
                    continue
                }
                return nil
            }
            digits += String(v)
        }
        return digits.isEmpty ? nil : digits
    }

    /// Classic word-to-number parser for cardinals (handles scale composition).
    private static func parseCardinal(_ words: [String]) -> Int? {
        var total = 0
        var current = 0
        var consumedAny = false

        for w in words {
            if w == "and" { continue }
            if let u = units[w] {
                current += u
                consumedAny = true
            } else if let t = tens[w] {
                current += t
                consumedAny = true
            } else if let s = scales[w] {
                consumedAny = true
                if s == 100 {
                    current = (current == 0 ? 1 : current) * 100
                } else {
                    current = (current == 0 ? 1 : current) * s
                    total += current
                    current = 0
                }
            } else {
                return nil
            }
        }

        guard consumedAny else { return nil }
        return total + current
    }
}
