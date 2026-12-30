import Foundation

struct TranscriptCorrection: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var heard: String
    var written: String
    var isEnabled: Bool

    init(id: UUID = UUID(), heard: String, written: String, isEnabled: Bool = true) {
        self.id = id
        self.heard = heard
        self.written = written
        self.isEnabled = isEnabled
    }
}

enum TranscriptPostProcessorError: Error, Equatable {
    case tooManyCorrections(Int)
    case tooManyEnabledCorrections(Int)
    case heardIsEmpty(index: Int)
    case writtenIsTooLong(index: Int, count: Int)
    case heardIsTooLong(index: Int, count: Int)
    case duplicateHeard(index: Int, duplicateOf: Int)
}

enum FuzzyCorrectionPreference {
    static let key = "fuzzyCorrectionTermsEnabled"
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: key) }
}

struct StageChange: Codable, Equatable, Sendable {
    let stage: String
    let count: Int
}

struct ProcessedTranscript: Equatable, Sendable {
    let rawText: String
    let finalText: String
    let stageChanges: [StageChange]
    /// IDs of the user's exact corrections that rewrote this transcript, one
    /// entry per replacement.
    let firedCorrectionIDs: [UUID]

    init(
        rawText: String,
        finalText: String,
        stageChanges: [StageChange] = [],
        firedCorrectionIDs: [UUID] = []
    ) {
        self.rawText = rawText
        self.finalText = finalText
        self.stageChanges = stageChanges
        self.firedCorrectionIDs = firedCorrectionIDs
    }
}

/// A bounded, immutable text cleanup pass for accepted ASR output.
///
/// Rules are compiled into token indexes at initialization. `process` only
/// tokenizes the input and walks those indexes; it does not construct regular
/// expressions, read settings, or recursively inspect replacement output.
struct TranscriptPostProcessor: Sendable {
    static let maxCorrections = 128
    static let maxEnabledCorrections = 128
    static let maxCorrectionCharacters = 128

    private let commandMatcher: CompiledMatcher
    private let correctionMatcher: CompiledMatcher
    /// Optional deterministic term rescue that runs before commands and
    /// exact corrections; nil keeps the pipeline byte-identical to before.
    private let phoneticCorrector: PhoneticCorrector?
    /// What the speech model should lean towards when it hears it.
    let expectedWords: [String]

    init() {
        self.commandMatcher = CompiledMatcher(rules: Self.commandRules)
        self.correctionMatcher = CompiledMatcher(rules: [])
        self.phoneticCorrector = nil
        self.expectedWords = []
    }

    init(corrections: [TranscriptCorrection]) throws {
        try self.init(corrections: corrections, phoneticTerms: [])
    }

    init(corrections: [TranscriptCorrection], phoneticTerms: [PhoneticTerm]) throws {
        guard corrections.count <= Self.maxCorrections else {
            throw TranscriptPostProcessorError.tooManyCorrections(corrections.count)
        }

        let enabledCount = corrections.reduce(into: 0) { count, correction in
            if correction.isEnabled {
                count += 1
            }
        }
        guard enabledCount <= Self.maxEnabledCorrections else {
            throw TranscriptPostProcessorError.tooManyEnabledCorrections(enabledCount)
        }

        var seen: [String: Int] = [:]
        var rules: [CompiledRule] = []
        rules.reserveCapacity(enabledCount)

        for (index, correction) in corrections.enumerated() {
            let heardCount = correction.heard.count
            let writtenCount = correction.written.count
            guard heardCount > 0 else {
                throw TranscriptPostProcessorError.heardIsEmpty(index: index)
            }
            guard heardCount <= Self.maxCorrectionCharacters else {
                throw TranscriptPostProcessorError.heardIsTooLong(index: index, count: heardCount)
            }
            guard writtenCount <= Self.maxCorrectionCharacters else {
                throw TranscriptPostProcessorError.writtenIsTooLong(index: index, count: writtenCount)
            }

            let tokens = Self.tokens(in: correction.heard)
            guard !tokens.isEmpty else {
                throw TranscriptPostProcessorError.heardIsEmpty(index: index)
            }
            let key = Self.ruleKey(tokens)
            if let previousIndex = seen[key] {
                throw TranscriptPostProcessorError.duplicateHeard(
                    index: index,
                    duplicateOf: previousIndex
                )
            }
            seen[key] = index

            guard correction.isEnabled else { continue }
            rules.append(
                CompiledRule(
                    tokens: tokens.map(\.normalized),
                    replacement: correction.written,
                    style: nil,
                    order: index,
                    correctionID: correction.id
                )
            )
        }

        self.commandMatcher = CompiledMatcher(rules: Self.commandRules)
        self.correctionMatcher = CompiledMatcher(rules: rules)
        self.phoneticCorrector = try PhoneticCorrector(terms: phoneticTerms)
        self.expectedWords = Self.expectedWords(for: corrections)
    }

    /// The names and terms the dictionary writes. Everyday words are left out,
    /// the model knows them, and so are sentences and very short words, which
    /// would match too much.
    static func expectedWords(for corrections: [TranscriptCorrection]) -> [String] {
        var seen: Set<String> = []
        return corrections.compactMap { correction in
            let words = correction.written.split(whereSeparator: \.isWhitespace)
            let written = words.joined(separator: " ")
            guard correction.isEnabled,
                  (1...3).contains(words.count),
                  written.count >= 3,
                  !PhoneticCorrector.commonWords.contains(written.lowercased()),
                  seen.insert(written).inserted else { return nil }
            return written
        }
    }

    /// Phonetic terms derived from the user's exact corrections for the
    /// optional fuzzy pass. Disabled rules, identity rules, and deletions
    /// (blank replacements) are skipped: fuzzy-matching toward an empty
    /// canonical would delete similar-sounding words, and the phonetic
    /// compiler rejects blank canonicals.
    static func phoneticTerms(for corrections: [TranscriptCorrection]) -> [PhoneticTerm] {
        corrections
            .filter {
                $0.isEnabled
                    && $0.heard != $0.written
                    && !$0.written.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            .map { PhoneticTerm(canonical: $0.written, spokenForms: [$0.heard]) }
    }

    func process(_ rawText: String) -> ProcessedTranscript {
        // Phonetic rescue runs on the raw transcript so misheard domain
        // terms become canonical words before command and exact matching.
        let phoneticText = phoneticCorrector?.correct(rawText) ?? rawText
        let commandText = rewriteCommands(in: phoneticText)
        let (finalText, fired) = correctionMatcher.rewrite(in: commandText)
        var changes: [StageChange] = []
        if phoneticText != rawText { changes.append(StageChange(stage: "phonetic", count: 1)) }
        if commandText != phoneticText { changes.append(StageChange(stage: "commands", count: 1)) }
        if finalText != commandText { changes.append(StageChange(stage: "exactCorrections", count: 1)) }
        return ProcessedTranscript(
            rawText: rawText,
            finalText: finalText,
            stageChanges: changes,
            firedCorrectionIDs: fired
        )
    }

    private func rewriteCommands(in text: String) -> String {
        let pieces = commandMatcher.rewritePieces(in: text)
        var output = ""
        var trimLeadingWhitespace = false

        for piece in pieces {
            switch piece {
            case .text(let value):
                if trimLeadingWhitespace {
                    output += String(value.drop(while: { $0.isWhitespace }))
                    trimLeadingWhitespace = false
                } else {
                    output += value
                }
            case .command(let rule):
                guard let style = rule.style else {
                    output += rule.replacement
                    trimLeadingWhitespace = false
                    continue
                }
                switch style {
                case .lineBreak:
                    Self.removeTrailingWhitespace(from: &output)
                    output += rule.replacement
                    trimLeadingWhitespace = true
                case .openingBracket:
                    Self.removeTrailingInlineWhitespace(from: &output)
                    output += rule.replacement
                    trimLeadingWhitespace = true
                case .closingBracket, .punctuation, .glue:
                    Self.removeTrailingInlineWhitespace(from: &output)
                    output += rule.replacement
                    trimLeadingWhitespace = rule.style == .glue
                }
            }
        }

        return output
    }

    private static let commandRules: [CompiledRule] = [
        command("new paragraph", replacement: "\n\n", style: .lineBreak),
        command("new line", replacement: "\n", style: .lineBreak),
        command("question mark", replacement: "?", style: .punctuation),
        command("exclamation point", replacement: "!", style: .punctuation),
        command("dot dot dot", replacement: "…", style: .punctuation),
        command("left parenthesis", replacement: "(", style: .openingBracket),
        command("right parenthesis", replacement: ")", style: .closingBracket),
        command("left bracket", replacement: "[", style: .openingBracket),
        command("right bracket", replacement: "]", style: .closingBracket),
        command("left brace", replacement: "{", style: .openingBracket),
        command("right brace", replacement: "}", style: .closingBracket),
        command("backslash", replacement: "\\", style: .glue),
        command("underscore", replacement: "_", style: .glue),
        command("slash", replacement: "/", style: .glue),
        command("comma", replacement: ",", style: .punctuation),
        command("colon", replacement: ":", style: .punctuation),
        command("semicolon", replacement: ";", style: .punctuation),
        command("plus sign", replacement: "+", style: .punctuation),
        command("minus sign", replacement: "-", style: .punctuation),
        command("equals sign", replacement: "=", style: .punctuation),
        command("percent sign", replacement: "%", style: .punctuation),
        command("ampersand", replacement: "&", style: .punctuation),
        command("asterisk", replacement: "*", style: .punctuation),
        command("at sign", replacement: "@", style: .punctuation),
        command("number sign", replacement: "#", style: .punctuation),
        command("hash sign", replacement: "#", style: .punctuation),
        command("dollar sign", replacement: "$", style: .punctuation),
    ]

    private static func command(
        _ heard: String,
        replacement: String,
        style: CommandStyle
    ) -> CompiledRule {
        CompiledRule(
            tokens: tokens(in: heard).map(\.normalized),
            replacement: replacement,
            style: style,
            order: 0
        )
    }

    private static func ruleKey(_ tokens: [Token]) -> String {
        tokens.map(\.normalized).joined(separator: "\u{1F}")
    }

    static func tokens(in text: String) -> [Token] {
        var tokens: [Token] = []
        var wordStart: String.Index?
        var index = text.startIndex

        func flushWord(endingAt end: String.Index) {
            guard let wordStart else { return }
            let value = String(text[wordStart..<end])
            tokens.append(Token(
                normalized: normalize(value),
                range: wordStart..<end
            ))
        }

        while index < text.endIndex {
            let next = text.index(after: index)
            let character = text[index]
            if character.isWhitespace {
                flushWord(endingAt: index)
                wordStart = nil
            } else if character.isLetter || character.isNumber {
                if wordStart == nil {
                    wordStart = index
                }
            } else {
                flushWord(endingAt: index)
                wordStart = nil
                tokens.append(Token(
                    normalized: normalize(String(character)),
                    range: index..<next
                ))
            }
            index = next
        }
        flushWord(endingAt: text.endIndex)
        return tokens
    }

    static func normalize(_ value: String) -> String {
        value
            .precomposedStringWithCompatibilityMapping
            .folding(
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            .precomposedStringWithCompatibilityMapping
    }

    // Trimming in place keeps each command O(trimmed) instead of copying
    // the whole output, which matters for long dictations with many commands.
    private static func removeTrailingWhitespace(from value: inout String) {
        while let last = value.last, last.isWhitespace {
            value.removeLast()
        }
    }

    private static func removeTrailingInlineWhitespace(from value: inout String) {
        while let last = value.last, last.isWhitespace, last != "\n", last != "\r" {
            value.removeLast()
        }
    }

    struct Token: Sendable {
        let normalized: String
        let range: Range<String.Index>

        var hasLetterOrNumber: Bool {
            !normalized.isEmpty && normalized.contains(where: { $0.isLetter || $0.isNumber })
        }
    }

    private enum CommandStyle: Sendable, Equatable {
        case lineBreak
        case openingBracket
        case closingBracket
        case punctuation
        case glue
    }

    private struct CompiledRule: Sendable {
        let tokens: [String]
        let replacement: String
        let style: CommandStyle?
        let order: Int
        /// Set for user corrections; nil for built-in commands.
        var correctionID: UUID?
    }

    private enum Piece {
        case text(String)
        case command(CompiledRule)
    }

    private struct Match {
        let rule: CompiledRule
        let tokenCount: Int
        let range: Range<String.Index>
    }

    private struct CompiledMatcher: Sendable {
        private let rulesByFirstToken: [String: [CompiledRule]]

        init(rules: [CompiledRule]) {
            var indexed: [String: [CompiledRule]] = [:]
            for rule in rules where !rule.tokens.isEmpty {
                indexed[rule.tokens[0], default: []].append(rule)
            }
            self.rulesByFirstToken = indexed
        }

        /// Rewritten text plus the correction IDs that fired, in order.
        func rewrite(in text: String) -> (text: String, fired: [UUID]) {
            guard !rulesByFirstToken.isEmpty else { return (text, []) }
            var output = ""
            var fired: [UUID] = []
            for piece in rewritePieces(in: text) {
                switch piece {
                case .text(let value):
                    output += value
                case .command(let rule):
                    output += rule.replacement
                    if let id = rule.correctionID { fired.append(id) }
                }
            }
            return (output, fired)
        }

        func rewritePieces(in text: String) -> [Piece] {
            guard !rulesByFirstToken.isEmpty else { return [.text(text)] }
            let inputTokens = TranscriptPostProcessor.tokens(in: text)
            guard !inputTokens.isEmpty else { return [.text(text)] }

            var pieces: [Piece] = []
            pieces.reserveCapacity(inputTokens.count + 1)
            var cursor = text.startIndex
            var tokenIndex = 0

            while tokenIndex < inputTokens.count {
                guard let match = longestMatch(in: text, tokens: inputTokens, at: tokenIndex) else {
                    tokenIndex += 1
                    continue
                }

                if cursor < match.range.lowerBound {
                    pieces.append(.text(String(text[cursor..<match.range.lowerBound])))
                }
                pieces.append(.command(match.rule))
                cursor = match.range.upperBound
                tokenIndex += match.tokenCount
            }

            if cursor < text.endIndex {
                pieces.append(.text(String(text[cursor..<text.endIndex])))
            }
            return pieces
        }

        private func longestMatch(
            in text: String,
            tokens: [Token],
            at index: Int
        ) -> Match? {
            guard let candidates = rulesByFirstToken[tokens[index].normalized] else {
                return nil
            }

            var best: Match?
            for rule in candidates {
                let count = rule.tokens.count
                guard index + count <= tokens.count else { continue }
                var matches = true
                if count > 1 {
                    for offset in 1..<count {
                        guard
                            tokens[index + offset].normalized == rule.tokens[offset],
                            gapIsWhitespace(
                                in: text,
                                between: tokens[index + offset - 1].range.upperBound,
                                and: tokens[index + offset].range.lowerBound
                            )
                        else {
                            matches = false
                            break
                        }
                    }
                }
                guard matches else { continue }

                let match = Match(
                    rule: rule,
                    tokenCount: count,
                    range: tokens[index].range.lowerBound..<tokens[index + count - 1].range.upperBound
                )
                if let currentBest = best {
                    if match.tokenCount > currentBest.tokenCount
                        || (match.tokenCount == currentBest.tokenCount && match.rule.order < currentBest.rule.order) {
                        best = match
                    }
                } else {
                    best = match
                }
            }
            return best
        }

        private func gapIsWhitespace(
            in text: String,
            between start: String.Index,
            and end: String.Index
        ) -> Bool {
            text[start..<end].allSatisfy(\.isWhitespace)
        }
    }
}
