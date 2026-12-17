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
    }
}
