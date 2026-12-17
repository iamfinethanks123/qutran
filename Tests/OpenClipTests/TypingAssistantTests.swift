import XCTest
@testable import OpenClip
@testable import Core

@MainActor
private struct StubChecker: SpellChecking {
    var completions: [String: [String]] = [:]
    var misspelled: [String: [String]] = [:]

    func completions(for partial: String, language: String) -> [String] { completions[partial] ?? [] }
    func isMisspelled(_ word: String, language: String) -> Bool { misspelled[word.lowercased()] != nil }
    func guesses(for word: String, language: String) -> [String] { misspelled[word.lowercased()] ?? [] }
}

/// Answers by the text before the range, like QuickType reading the sentence so far.
@MainActor
private struct StubPredictor: PredictiveText {
    var answers: [String: [String]]
    func candidates(in text: String, range: NSRange) async -> [String] {
        answers[(text as NSString).substring(to: range.location)] ?? []
    }
}

@MainActor
final class TypingAssistantTests: XCTestCase {
    private let stub = StubChecker(
        completions: ["appli": ["applied", "application", "appli", "appliance", "applicant"]],
        misspelled: ["recieve": ["receive", "relieve"]]
    )

    // MARK: - Word ranges

    func testCurrentWordEndsAtCaret() {
        let text = "I sent my appli" as NSString
        XCTAssertEqual(WordSuggester.currentWordRange(in: text, caret: text.length), NSRange(location: 10, length: 5))
    }

    func testNoCurrentWordInsideAWord() {
        let text = "application" as NSString
        XCTAssertNil(WordSuggester.currentWordRange(in: text, caret: 4))
    }

    func testPlainWordsOnly() {
        XCTAssertNil(WordSuggester.currentWordRange(in: "abc123" as NSString, caret: 6))
        XCTAssertNil(WordSuggester.currentWordRange(in: "翻譯中文" as NSString, caret: 4))
        XCTAssertNotNil(WordSuggester.currentWordRange(in: "don't" as NSString, caret: 5))
    }

    func testPreviousWordAfterOneEnder() {
        let text = "I recieve " as NSString
        XCTAssertEqual(WordSuggester.previousWordRange(in: text, caret: text.length), NSRange(location: 2, length: 7))
        XCTAssertNil(WordSuggester.previousWordRange(in: "I recieve  " as NSString, caret: 11))
    }

    // MARK: - Suggestions

    func testCompletionKeepsOnlyLongerMatchesUpToThree() throws {
        let suggestion = try XCTUnwrap(WordSuggester.suggestion(text: "my appli", caret: 8, language: "en", checker: stub))
        XCTAssertEqual(suggestion.kind, .completion)
        XCTAssertEqual(suggestion.range, NSRange(location: 3, length: 5))
        XCTAssertEqual(suggestion.words, ["applied", "application", "appliance"])
    }

    func testCompletionMatchesCapitalisation() throws {
        let title = try XCTUnwrap(WordSuggester.suggestion(text: "Appli", caret: 5, language: "en", checker: stub))
        XCTAssertEqual(title.words.first, "Applied")
        XCTAssertEqual(WordSuggester.matchCase(of: "APPLI", to: "application"), "APPLICATION")
    }

    func testShortPrefixGetsNothing() {
        XCTAssertNil(WordSuggester.suggestion(text: "ap", caret: 2, language: "en", checker: stub))
    }

    func testCorrectionForMisspelledFinishedWord() throws {
        let suggestion = try XCTUnwrap(WordSuggester.suggestion(text: "I recieve ", caret: 10, language: "en", checker: stub))
        XCTAssertEqual(suggestion.kind, .correction)
        XCTAssertEqual(suggestion.original, "recieve")
        XCTAssertEqual(suggestion.words, ["receive", "relieve"])
    }

    func testMisspellingIsFixedWhileStillTyping() throws {
        // "recieve" has no completions, so it is already wrong: no need to wait for the space.
        let suggestion = try XCTUnwrap(WordSuggester.suggestion(text: "to recieve", caret: 10, language: "en", checker: stub))
        XCTAssertEqual(suggestion.kind, .correction)
        XCTAssertEqual(suggestion.range, NSRange(location: 3, length: 7))
        XCTAssertEqual(suggestion.words.first, "receive")
    }

    func testUnfinishedValidPrefixStillCompletes() throws {
        let suggestion = try XCTUnwrap(WordSuggester.suggestion(text: "appli", caret: 5, language: "en", checker: stub))
        XCTAssertEqual(suggestion.kind, .completion)
    }

    func testShortUnknownPrefixIsNotJudgedYet() {
        let checker = StubChecker(misspelled: ["xyz": ["xyx"]])
        XCTAssertNil(WordSuggester.suggestion(text: "xyz", caret: 3, language: "en", checker: checker))
    }

    func testCorrectlySpelledFinishedWordGetsNothing() {
        XCTAssertNil(WordSuggester.suggestion(text: "I receive ", caret: 10, language: "en", checker: stub))
    }

    func testRealDictionaryCompletesAndCorrects() throws {
        let checker = SystemSpellChecker()
        let completion = try XCTUnwrap(WordSuggester.suggestion(text: "appli", caret: 5, language: "en", checker: checker))
        XCTAssertTrue(completion.words.contains("application"), "\(completion.words)")
        let correction = try XCTUnwrap(WordSuggester.suggestion(text: "definately ", caret: 11, language: "en", checker: checker))
        XCTAssertEqual(correction.words.first, "definitely")
        let typing = try XCTUnwrap(WordSuggester.suggestion(text: "I recieve", caret: 9, language: "en", checker: checker))
        XCTAssertEqual(typing.kind, .correction)
        XCTAssertEqual(typing.words.first, "receive")
        // A real word in progress keeps completing instead of being "corrected".
        let progress = try XCTUnwrap(WordSuggester.suggestion(text: "opportu", caret: 7, language: "en", checker: checker))
        XCTAssertEqual(progress.kind, .completion)
    }

    // MARK: - Context-aware prediction

    func testCompletionUsesSentenceContext() async throws {
        let predictor = StubPredictor(answers: ["I am looking forward to ": ["se ", "seeing ", "sending ", "see "]])
        let found = await WordSuggester.suggestion(
            text: "I am looking forward to se", caret: 26, language: "en", checker: stub, predictor: predictor, predictNextWord: true)
        let suggestion = try XCTUnwrap(found)
        XCTAssertEqual(suggestion.kind, .completion)
        XCTAssertEqual(suggestion.range, NSRange(location: 24, length: 2))
        XCTAssertEqual(suggestion.words, ["seeing", "sending", "see"], "the typed word itself is dropped, spaces trimmed")
    }

    func testCompletionFallsBackToDictionary() async throws {
        let predictor = StubPredictor(answers: [:])
        let found = await WordSuggester.suggestion(
            text: "my appli", caret: 8, language: "en", checker: stub, predictor: predictor, predictNextWord: true)
        let suggestion = try XCTUnwrap(found)
        XCTAssertEqual(suggestion.words, ["applied", "application", "appliance"])
    }

    func testNextWordAfterSpace() async throws {
        let predictor = StubPredictor(answers: ["See you ": ["tomorrow ", "soon ", "in ", "at "]])
        let found = await WordSuggester.suggestion(
            text: "See you ", caret: 8, language: "en", checker: stub, predictor: predictor, predictNextWord: true)
        let suggestion = try XCTUnwrap(found)
        XCTAssertEqual(suggestion.kind, .prediction)
        XCTAssertEqual(suggestion.range, NSRange(location: 8, length: 0))
        XCTAssertEqual(suggestion.words, ["tomorrow", "soon", "in"])
    }

    func testMisspellingBeatsNextWord() async throws {
        let predictor = StubPredictor(answers: ["I recieve ": ["it "]])
        let found = await WordSuggester.suggestion(
            text: "I recieve ", caret: 10, language: "en", checker: stub, predictor: predictor, predictNextWord: true)
        let suggestion = try XCTUnwrap(found)
        XCTAssertEqual(suggestion.kind, .correction)
    }

    func testNoNextWordWhenOffOrAfterPunctuation() async {
        let predictor = StubPredictor(answers: ["See you ": ["tomorrow "], "Done. ": ["Thanks "]])
        let off = await WordSuggester.suggestion(text: "See you ", caret: 8, language: "en", checker: stub, predictor: predictor, predictNextWord: false)
        XCTAssertNil(off)
        let afterStop = await WordSuggester.suggestion(text: "Done. ", caret: 6, language: "en", checker: stub, predictor: predictor, predictNextWord: true)
        XCTAssertNil(afterStop)
    }

    func testContextWindowIsBoundedAndOffset() {
        let long = String(repeating: "a ", count: 400) as NSString
        let (context, offset) = WordSuggester.contextWindow(long, caret: long.length)
        XCTAssertEqual((context as NSString).length, WordSuggester.contextLength)
        XCTAssertEqual(offset, long.length - WordSuggester.contextLength)
        XCTAssertEqual(WordSuggester.contextWindow("short" as NSString, caret: 5).1, 0)
    }

    func testRealQuickTypePredictsNextWord() async throws {
        let suggestion = await WordSuggester.suggestion(
            text: "See you ", caret: 8, language: "en", checker: SystemSpellChecker(), predictor: SystemPredictiveText(), predictNextWord: true)
        guard let suggestion else { throw XCTSkip("QuickType returned no candidates on this machine") }
        XCTAssertEqual(suggestion.kind, .prediction)
        XCTAssertTrue(suggestion.words.contains { ["tomorrow", "soon", "later"].contains($0.lowercased()) }, "\(suggestion.words)")
    }

    // MARK: - Where it runs

    func testPreferencesGateApps() {
        let prefs = TypingAssistantPreferences(enabled: true, skipAppleApps: true, excludedApps: ["com.tinyspeck.slackmacgap"])
        XCTAssertTrue(prefs.allows(bundleID: "com.google.Chrome", ownBundleID: "com.qutran.Qutran"))
        XCTAssertFalse(prefs.allows(bundleID: "com.apple.Notes", ownBundleID: "com.qutran.Qutran"))
        XCTAssertFalse(prefs.allows(bundleID: "com.tinyspeck.slackmacgap", ownBundleID: "com.qutran.Qutran"))
        XCTAssertFalse(prefs.allows(bundleID: "com.jetbrains.intellij", ownBundleID: "com.qutran.Qutran"))
        XCTAssertFalse(prefs.allows(bundleID: "com.qutran.Qutran", ownBundleID: "com.qutran.Qutran"))
        XCTAssertFalse(TypingAssistantPreferences(enabled: false).allows(bundleID: "com.google.Chrome", ownBundleID: nil))
        let appleAllowed = TypingAssistantPreferences(enabled: true, skipAppleApps: false)
        XCTAssertTrue(appleAllowed.allows(bundleID: "com.apple.TextEdit", ownBundleID: nil))
        XCTAssertFalse(appleAllowed.allows(bundleID: "com.apple.Terminal", ownBundleID: nil))
    }

    func testOffByDefault() {
        let defaults = UserDefaults(suiteName: "typing-tests-\(UUID().uuidString)")!
        let prefs = TypingAssistantPreferences(settingsStore: DefaultSettingsStore(userDefaults: defaults))
        XCTAssertFalse(prefs.enabled)
        // Once on, it pops up everywhere by default, Apple's own apps included.
        XCTAssertFalse(prefs.skipAppleApps)
        XCTAssertTrue(prefs.predictNextWord)
    }
}
