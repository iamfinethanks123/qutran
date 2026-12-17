import XCTest
@testable import OpenClip
@testable import Core

@MainActor
private struct DictionaryStub: SpellChecking {
    var known: Set<String> = ["application", "applied", "appliance", "the", "thanks", "team", "mate"]
    func completions(for partial: String, language: String) -> [String] { known.filter { $0.hasPrefix(partial) }.sorted() }
    func isMisspelled(_ word: String, language: String) -> Bool { !known.contains(word.lowercased()) }
    func guesses(for word: String, language: String) -> [String] { ["Quran"] }
}

@MainActor
private struct NoPredictions: PredictiveText {
    var answers: [String: [String]] = [:]
    func candidates(in text: String, range: NSRange) async -> [String] {
        answers[(text as NSString).substring(to: range.location)] ?? []
    }
}

@MainActor
final class PersonalVocabularyTests: XCTestCase {
    private var url: URL!
    private var store: PersonalVocabularyStore!

    override func setUp() async throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("vocab-\(UUID().uuidString).json")
        store = PersonalVocabularyStore(fileURL: url)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Store

    func testCountsWordsAndPairs() {
        store.record("thanks", after: nil)
        store.record("mate", after: "thanks")
        store.record("mate", after: "thanks", weight: 3)
        XCTAssertEqual(store.usage(of: "Mate"), 4)
        XCTAssertEqual(store.nextWords(after: "Thanks"), ["mate"])
        XCTAssertEqual(store.wordCount, 2)
    }

    func testCompletionsNeedRepeatedUse() {
        store.record("Qutran", after: nil)
        XCTAssertEqual(store.completions(for: "qut"), [], "one stray word does not complete")
        store.record("Qutran", after: nil)
        XCTAssertEqual(store.completions(for: "qut"), ["Qutran"])
    }

    func testWordBecomesKnownAfterThreeUsesOrWhenAdded() {
        store.record("Qutran", after: nil)
        store.record("Qutran", after: nil)
        XCTAssertFalse(store.isKnown("qutran"))
        store.record("Qutran", after: nil)
        XCTAssertTrue(store.isKnown("qutran"))
        store.add("Gavin")
        XCTAssertTrue(store.isKnown("gavin"))
    }

    func testOnlyPlainWordsAreLearned() {
        store.record("abc123", after: nil)
        store.record("a", after: nil)
        store.record("https", after: "x")
        XCTAssertEqual(store.usage(of: "abc123"), 0)
        XCTAssertEqual(store.usage(of: "a"), 0)
        XCTAssertEqual(store.usage(of: "https"), 1)
        XCTAssertEqual(store.nextWords(after: "x"), [], "a one-letter previous word is not paired")
    }

    func testPersistsAndClears() {
        store.record("thanks", after: nil, weight: 3)
        store.add("Qutran")
        store.saveNow()
        let permissions = try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)
        let reloaded = PersonalVocabularyStore(fileURL: url)
        XCTAssertEqual(reloaded.usage(of: "thanks"), 3)
        XCTAssertTrue(reloaded.isKnown("Qutran"))
        reloaded.clear()
        XCTAssertEqual(reloaded.wordCount, 0)
        XCTAssertFalse(reloaded.isKnown("Qutran"))
    }

    // MARK: - Suggestions use what was learned

    func testFrequentWordsRankFirst() async throws {
        store.record("appliance", after: nil, weight: 5)
        let found = await WordSuggester.suggestion(text: "my appli", caret: 8, language: "en", checker: DictionaryStub(),
                                                   predictor: NoPredictions(), predictNextWord: true, vocabulary: store)
        let suggestion = try XCTUnwrap(found)
        XCTAssertEqual(suggestion.words.first, "appliance")
    }

    func testYourOwnWordsCompleteAndAreNotCorrected() async throws {
        for _ in 0..<3 { store.record("Qutran", after: nil) }
        let completing = await WordSuggester.suggestion(text: "I use Qut", caret: 9, language: "en", checker: DictionaryStub(),
                                                        predictor: NoPredictions(), predictNextWord: true, vocabulary: store)
        XCTAssertEqual(completing?.words, ["Qutran"])
        let typed = await WordSuggester.suggestion(text: "I use Qutran", caret: 12, language: "en", checker: DictionaryStub(),
                                                   predictor: NoPredictions(), predictNextWord: true, vocabulary: store)
        XCTAssertNil(typed, "a learned name is not flagged as misspelled")
        let unlearned = await WordSuggester.suggestion(text: "I use Qutran", caret: 12, language: "en", checker: DictionaryStub(),
                                                       predictor: NoPredictions(), predictNextWord: true, vocabulary: nil)
        XCTAssertEqual(unlearned?.kind, .correction)
    }

    func testYourHabitsLeadNextWordPredictions() async throws {
        store.record("mate", after: "thanks", weight: 2)
        let predictor = NoPredictions(answers: ["thanks ": ["for ", "again ", "mate "]])
        let found = await WordSuggester.suggestion(text: "thanks ", caret: 7, language: "en", checker: DictionaryStub(),
                                                   predictor: predictor, predictNextWord: true, vocabulary: store)
        XCTAssertEqual(found?.kind, .prediction)
        XCTAssertEqual(found?.words, ["mate", "for", "again"])
    }

    // MARK: - What counts as a finished word

    func testFinishedWordAfterEnderAndWhileTypingNext() throws {
        let afterSpace = try XCTUnwrap(WordSuggester.finishedWord(in: "thanks mate " as NSString, caret: 12))
        XCTAssertEqual(afterSpace.word, "mate")
        XCTAssertEqual(afterSpace.previous, "thanks")
        let fast = try XCTUnwrap(WordSuggester.finishedWord(in: "thanks mate fo" as NSString, caret: 14))
        XCTAssertEqual(fast.word, "mate")
        XCTAssertEqual(fast.range, afterSpace.range)
        XCTAssertNil(WordSuggester.finishedWord(in: "mate" as NSString, caret: 4))
    }
}
