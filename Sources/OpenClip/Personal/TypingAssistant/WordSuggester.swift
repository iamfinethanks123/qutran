// WordSuggester.swift
// OpenClip
//
// Pure decision logic for the typing assistant: given a text field's value and caret, find the
// word being typed (to complete it), the word just finished (to correct it), or the gap after it
// (to predict the next word). Candidates come from macOS's offline QuickType engine, which reads
// the words before the caret, with the spell checker's dictionary as the fallback.
// UTF-16 offsets throughout, matching AX ranges.
import AppKit

/// What the suggestion strip offers.
struct TypingSuggestion: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// `range` is the partial word ending at the caret.
        case completion
        /// `range` is the misspelled word just before the caret.
        case correction
        /// `range` is the empty range at the caret, just after a space: the next word.
        case prediction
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

/// Context-aware candidates for a range of text: the QuickType engine in the app, a stub in tests.
@MainActor
protocol PredictiveText {
    /// Candidates for `range` of `text` (a partial word, or an empty range for the next word).
    func candidates(in text: String, range: NSRange) async -> [String]
}

@MainActor
struct SystemPredictiveText: PredictiveText {
    /// The engine answers in ~20–80 ms; give up rather than lag behind typing.
    static let timeout: TimeInterval = 0.2

    func candidates(in text: String, range: NSRange) async -> [String] {
        await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            NSSpellChecker.shared.requestCandidates(forSelectedRange: range, in: text, types: NSTextCheckingAllSystemTypes,
                                                    options: nil, inSpellDocumentWithTag: 0,
                                                    completionHandler: Self.handler(once))
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.timeout) { once.resume([]) }
        }
    }

    /// Built outside the main actor: the spell checker calls back on a background queue, and a
    /// closure formed in main-actor code would trap Swift's isolation check there.
    nonisolated private static func handler(_ once: ResumeOnce) -> @Sendable (Int, [NSTextCheckingResult]) -> Void {
        { _, results in once.resume(results.compactMap(\.replacementString)) }
    }
}

/// Resumes a continuation with the first value only (the answer or the timeout, whichever wins).
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[String], Never>?

    init(_ continuation: CheckedContinuation<[String], Never>) { self.continuation = continuation }

    func resume(_ value: [String]) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

@MainActor
enum WordSuggester {
    /// With sentence context two letters are enough ("forward to se" → seeing); the
    /// dictionary-only path keeps `minimumPrefix`.
    static let minimumContextPrefix = 2
    /// Text before the caret handed to the predictor: enough for sentence context, bounded for speed.
    static let contextLength = 400

    /// Full decision with context-aware predictions. Order: completion of the word being typed
    /// (QuickType, then dictionary), a fix for a misspelled word, then the next word after a space.
    static func suggestion(text: String, caret: Int, language: String, checker: any SpellChecking,
                           predictor: (any PredictiveText)?, predictNextWord: Bool,
                           vocabulary: (any PersonalVocabulary)? = nil) async -> TypingSuggestion? {
        let ns = text as NSString
        guard caret >= 0, caret <= ns.length else { return nil }
        let (context, offset) = contextWindow(ns, caret: caret)

        if let predictor, let range = currentWordRange(in: ns, caret: caret) {
            let prefix = ns.substring(with: range)
            if prefix.count >= minimumContextPrefix {
                let local = NSRange(location: range.location - offset, length: range.length)
                let typedCapital = prefix.contains { $0.isUppercase }
                let engine = cleaned(await predictor.candidates(in: context, range: local))
                    .filter { $0.count > prefix.count && $0.lowercased().hasPrefix(prefix.lowercased()) }
                    .map { typedCapital ? matchCase(of: prefix, to: $0) : $0 }
                let words = ranked(engine, completing: prefix, vocabulary: vocabulary, language: language, checker: checker)
                if !words.isEmpty {
                    return TypingSuggestion(kind: .completion, original: prefix, range: range, words: Array(words.prefix(maxSuggestions)))
                }
            }
        }

        if let dictionary = suggestion(text: text, caret: caret, language: language, checker: checker, vocabulary: vocabulary) {
            return dictionary
        }

        guard predictNextWord, let predictor, caret >= 2, ns.character(at: caret - 1) == 0x20,
              let previousRange = previousWordRange(in: ns, caret: caret) else { return nil }
        let engine = cleaned(await predictor.candidates(in: context, range: NSRange(location: caret - offset, length: 0)))
            .filter(isPlainWord)
        // Your own habits first ("thanks" → "mate" if that is what you write), then the engine.
        let yours = vocabulary?.nextWords(after: ns.substring(with: previousRange)) ?? []
        let words = unique(yours + ranked(engine, completing: nil, vocabulary: vocabulary, language: language, checker: checker))
        guard !words.isEmpty else { return nil }
        return TypingSuggestion(kind: .prediction, original: "", range: NSRange(location: caret, length: 0),
                                words: Array(words.prefix(maxSuggestions)))
    }

    /// The last `contextLength` UTF-16 units before the caret, cut on a character boundary, and
    /// the offset of its start in the full text.
    static func contextWindow(_ text: NSString, caret: Int) -> (String, Int) {
        guard caret > contextLength else { return (text.substring(to: caret), 0) }
        let start = text.rangeOfComposedCharacterSequence(at: caret - contextLength).location
        return (text.substring(with: NSRange(location: start, length: caret - start)), start)
    }

    /// Trimmed, non-empty, de-duplicated candidates (QuickType returns them with a trailing space).
    private static func cleaned(_ candidates: [String]) -> [String] {
        unique(candidates.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    /// Letters typed before completions appear ("app" → application).
    static let minimumPrefix = 3
    static let maxSuggestions = 3
    /// Characters that end a word and trigger a spelling check of it.
    static let wordEnders = CharacterSet(charactersIn: " \n\t.,!?;:)\"”’")

    /// Reorders candidates by how often you use them; when completing `prefix`, adds your own words
    /// starting with it (names, jargon) that the engine does not know.
    static func ranked(_ candidates: [String], completing prefix: String?, vocabulary: (any PersonalVocabulary)?,
                       language: String, checker: any SpellChecking) -> [String] {
        guard let vocabulary else { return candidates }
        var pool = candidates
        if let prefix {
            let typedCapital = prefix.contains { $0.isUppercase }
            let yours = vocabulary.completions(for: prefix).map { word -> String in
                // A common word learned at a sentence start stays lowercase; a name keeps its capital.
                if typedCapital { return matchCase(of: prefix, to: word) }
                let lower = word.lowercased()
                return checker.isMisspelled(lower, language: language) ? word : lower
            }
            pool = unique(pool + yours)
        }
        let used = pool.map { vocabulary.usage(of: $0) }
        return pool.indices
            .sorted { lhs, rhs in
                let left = used[lhs] >= PersonalVocabularyStore.minimumUsage ? used[lhs] : 0
                let right = used[rhs] >= PersonalVocabularyStore.minimumUsage ? used[rhs] : 0
                return left != right ? left > right : lhs < rhs
            }
            .map { pool[$0] }
    }

    /// Dictionary-only decision (no sentence context): completion, then corrections.
    static func suggestion(text: String, caret: Int, language: String, checker: any SpellChecking,
                           vocabulary: (any PersonalVocabulary)? = nil) -> TypingSuggestion? {
        let ns = text as NSString
        guard caret >= 0, caret <= ns.length else { return nil }

        if let range = currentWordRange(in: ns, caret: caret) {
            let prefix = ns.substring(with: range)
            guard prefix.count >= minimumPrefix else { return nil }
            let words = checker.completions(for: prefix.lowercased(), language: language)
                .filter { $0.count > prefix.count && $0.lowercased().hasPrefix(prefix.lowercased()) }
            let shaped = ranked(unique(words.map { matchCase(of: prefix, to: $0) }), completing: prefix,
                                vocabulary: vocabulary, language: language, checker: checker)
            if !shaped.isEmpty {
                return TypingSuggestion(kind: .completion, original: prefix, range: range, words: Array(shaped.prefix(maxSuggestions)))
            }
            // No word starts with what is typed, so it is already wrong: offer fixes now, the way
            // Word does, instead of waiting for the space. Unfinished but valid prefixes never get
            // here because they still have completions.
            guard prefix.count >= minimumCorrectionLength else { return nil }
            return correction(for: prefix, range: range, language: language, checker: checker, vocabulary: vocabulary)
        }

        if let range = previousWordRange(in: ns, caret: caret) {
            let word = ns.substring(with: range)
            guard word.count >= 2 else { return nil }
            return correction(for: word, range: range, language: language, checker: checker, vocabulary: vocabulary)
        }
        return nil
    }

    /// The word the user has just finished typing and the word before it, for learning. Handles
    /// both "word|" + ender at the caret and a fast typist already into the next word.
    static func finishedWord(in text: NSString, caret: Int) -> (word: String, range: NSRange, previous: String?)? {
        var range = previousWordRange(in: text, caret: caret)
        if range == nil, let current = currentWordRange(in: text, caret: caret) {
            range = previousWordRange(in: text, caret: current.location)
        }
        guard let range else { return nil }
        let previous = previousWordRange(in: text, caret: range.location).map { text.substring(with: $0) }
        return (text.substring(with: range), range, previous)
    }

    /// Letters before a word still being typed can be judged misspelled.
    static let minimumCorrectionLength = 4

    private static func correction(for word: String, range: NSRange, language: String, checker: any SpellChecking,
                                   vocabulary: (any PersonalVocabulary)?) -> TypingSuggestion? {
        // Your words (names, jargon, added to the dictionary) are never "wrong".
        guard vocabulary?.isKnown(word) != true, checker.isMisspelled(word, language: language) else { return nil }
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
    static func isPlainWord(_ word: String) -> Bool {
        guard let first = word.unicodeScalars.first, CharacterSet.letters.contains(first) else { return false }
        return word.unicodeScalars.allSatisfy { scalar in
            (scalar.isASCII && CharacterSet.letters.contains(scalar)) || ("\u{00C0}"..."\u{024F}").contains(scalar)
                || scalar == "'" || scalar == "’"
        }
    }
}
