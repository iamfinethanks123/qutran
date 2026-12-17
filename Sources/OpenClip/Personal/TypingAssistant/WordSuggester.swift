// WordSuggester.swift
// OpenClip
//
// Pure decision logic for the typing assistant: given a text field's value and caret, find the
// word being typed (to complete it) or the word just finished (to correct it), and ask an offline
// spell checker for candidates. UTF-16 offsets throughout, matching AX ranges.
import AppKit

/// What the suggestion strip offers.
struct TypingSuggestion: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// `range` is the partial word ending at the caret.
        case completion
        /// `range` is the misspelled word just before the caret.
        case correction
    }

    let kind: Kind
    let original: String
    let range: NSRange
    let words: [String]
}

/// The spell-checker calls the suggester needs; NSSpellChecker in the app, a stub in tests.
@MainActor
protocol SpellChecking {
    func completions(for partial: String, language: String) -> [String]
    func isMisspelled(_ word: String, language: String) -> Bool
    func guesses(for word: String, language: String) -> [String]
}

@MainActor
struct SystemSpellChecker: SpellChecking {
    private var checker: NSSpellChecker { .shared }

    func completions(for partial: String, language: String) -> [String] {
        checker.completions(forPartialWordRange: NSRange(location: 0, length: partial.utf16.count),
                            in: partial, language: language, inSpellDocumentWithTag: 0) ?? []
    }

    func isMisspelled(_ word: String, language: String) -> Bool {
        checker.checkSpelling(of: word, startingAt: 0, language: language, wrap: false,
                              inSpellDocumentWithTag: 0, wordCount: nil).location != NSNotFound
    }

    func guesses(for word: String, language: String) -> [String] {
        checker.guesses(forWordRange: NSRange(location: 0, length: word.utf16.count), in: word,
                        language: language, inSpellDocumentWithTag: 0) ?? []
    }
}

@MainActor
enum WordSuggester {
    /// Letters typed before completions appear ("app" → application).
    static let minimumPrefix = 3
    static let maxSuggestions = 3
    /// Characters that end a word and trigger a spelling check of it.
    static let wordEnders = CharacterSet(charactersIn: " \n\t.,!?;:)\"”’")

    static func suggestion(text: String, caret: Int, language: String, checker: any SpellChecking) -> TypingSuggestion? {
        let ns = text as NSString
        guard caret >= 0, caret <= ns.length else { return nil }

        if let range = currentWordRange(in: ns, caret: caret) {
            let prefix = ns.substring(with: range)
            guard prefix.count >= minimumPrefix else { return nil }
            let words = checker.completions(for: prefix.lowercased(), language: language)
                .filter { $0.count > prefix.count && $0.lowercased().hasPrefix(prefix.lowercased()) }
            let shaped = unique(words.map { matchCase(of: prefix, to: $0) })
            if !shaped.isEmpty {
                return TypingSuggestion(kind: .completion, original: prefix, range: range, words: Array(shaped.prefix(maxSuggestions)))
            }
            // No word starts with what is typed, so it is already wrong: offer fixes now, the way
            // Word does, instead of waiting for the space. Unfinished but valid prefixes never get
            // here because they still have completions.
            guard prefix.count >= minimumCorrectionLength else { return nil }
            return correction(for: prefix, range: range, language: language, checker: checker)
        }

        if let range = previousWordRange(in: ns, caret: caret) {
            let word = ns.substring(with: range)
            guard word.count >= 2 else { return nil }
            return correction(for: word, range: range, language: language, checker: checker)
        }
        return nil
    }

    /// Letters before a word still being typed can be judged misspelled.
    static let minimumCorrectionLength = 4

    private static func correction(for word: String, range: NSRange, language: String, checker: any SpellChecking) -> TypingSuggestion? {
        guard checker.isMisspelled(word, language: language) else { return nil }
        let guesses = unique(checker.guesses(for: word, language: language).map { matchCase(of: word, to: $0) })
            .filter { $0 != word }
        guard !guesses.isEmpty else { return nil }
        return TypingSuggestion(kind: .correction, original: word, range: range, words: Array(guesses.prefix(maxSuggestions)))
    }

    /// The Latin word that ends exactly at the caret (the caret is not inside a word).
    static func currentWordRange(in text: NSString, caret: Int) -> NSRange? {
        if caret < text.length, isWordCharacter(text.character(at: caret)) { return nil }
        var start = caret
        while start > 0, isWordCharacter(text.character(at: start - 1)) { start -= 1 }
        guard start < caret else { return nil }
        let range = NSRange(location: start, length: caret - start)
        return isPlainWord(text.substring(with: range)) ? range : nil
    }

    /// The word just finished: the caret sits right after one word-ending character.
    static func previousWordRange(in text: NSString, caret: Int) -> NSRange? {
        guard caret >= 2 else { return nil }
        let ender = text.character(at: caret - 1)
        guard let scalar = Unicode.Scalar(ender), wordEnders.contains(scalar) else { return nil }
        return currentWordRange(in: text, caret: caret - 1)
    }

    /// Keeps the user's capitalisation: "Appli" → "Application", "APPLI" → "APPLICATION".
    static func matchCase(of typed: String, to word: String) -> String {
        if typed.count > 1, typed == typed.uppercased(), typed != typed.lowercased() { return word.uppercased() }
        if let first = typed.first, first.isUppercase {
            return word.prefix(1).uppercased() + word.dropFirst()
        }
        return word
    }

    private static func unique(_ words: [String]) -> [String] {
        var seen = Set<String>()
        return words.filter { seen.insert($0.lowercased()).inserted }
    }

    private static func isWordCharacter(_ unit: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return CharacterSet.letters.contains(scalar) || scalar == "'" || scalar == "’" || CharacterSet.decimalDigits.contains(scalar)
    }

    /// Latin letters (and inner apostrophes) only: no digits, no CJK, no mixed tokens.
    private static func isPlainWord(_ word: String) -> Bool {
        guard let first = word.unicodeScalars.first, CharacterSet.letters.contains(first) else { return false }
        return word.unicodeScalars.allSatisfy { scalar in
            (scalar.isASCII && CharacterSet.letters.contains(scalar)) || ("\u{00C0}"..."\u{024F}").contains(scalar)
                || scalar == "'" || scalar == "’"
        }
    }
}
