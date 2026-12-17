// PersonalVocabulary.swift
// OpenClip
//
// What the typing assistant learns from you, kept on this Mac only: how often you use each word,
// which word you tend to type after which, and words you told it are correct. Only single words
// and counts are stored, never sentences. Saved as ~/.openclip/personal/typing-vocabulary.json.
import Foundation
import Combine
import Core

/// The questions the suggester asks about your own vocabulary; the store in the app, a stub in tests.
@MainActor
protocol PersonalVocabulary {
    /// How often you have used `word` (0 when never).
    func usage(of word: String) -> Int
    /// Your own words starting with `prefix`, most used first.
    func completions(for prefix: String) -> [String]
    /// Words you often type after `previous`, most frequent first.
    func nextWords(after previous: String) -> [String]
    /// Whether `word` is yours even if the dictionary disagrees (a name, a product, jargon).
    func isKnown(_ word: String) -> Bool
}

@MainActor
final class PersonalVocabularyStore: ObservableObject, PersonalVocabulary {
    static let shared = PersonalVocabularyStore()

    /// Uses before a learned word ranks or completes: one stray word should not.
    static let minimumUsage = 2
    /// Uses before a word the dictionary rejects counts as yours.
    static let knownAfterUses = 3
    static let maxWords = 5_000
    static let maxPairs = 10_000

    private struct Snapshot: Codable {
        var words: [String: Entry] = [:]
        var pairs: [String: [String: Int]] = [:]
        var added: [String] = []
    }

    private struct Entry: Codable {
        var display: String
        var count: Int
        var lastUsed: Date
    }

    @Published private(set) var wordCount = 0

    private let fileURL: URL
    private var snapshot = Snapshot()
    private var loaded = false
    private var saveTask: Task<Void, Never>?

    init(fileURL: URL = URL(fileURLWithPath: ("~/.openclip/personal/typing-vocabulary.json" as NSString).expandingTildeInPath)) {
        self.fileURL = fileURL
    }

    // MARK: - Learning

    /// Counts `word` (typed or accepted), and the pair `previous → word`. `weight` 3 for accepted suggestions.
    func record(_ word: String, after previous: String?, weight: Int = 1) {
        guard Self.isLearnable(word) else { return }
        loadIfNeeded()
        let key = word.lowercased()
        var entry = snapshot.words[key] ?? Entry(display: word, count: 0, lastUsed: Date())
        entry.count += weight
        entry.lastUsed = Date()
        snapshot.words[key] = entry
        if let previous, Self.isLearnable(previous) {
            snapshot.pairs[previous.lowercased(), default: [:]][key, default: 0] += weight
        }
        pruneIfNeeded()
        changed()
    }

    /// "Add to dictionary": the word is never flagged as misspelled again.
    func add(_ word: String) {
        guard Self.isLearnable(word) else { return }
        loadIfNeeded()
        if !snapshot.added.contains(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) { snapshot.added.append(word) }
        record(word, after: nil, weight: Self.knownAfterUses)
    }

    func clear() {
        loadIfNeeded()
        snapshot = Snapshot()
        changed()
    }

    // MARK: - PersonalVocabulary

    func usage(of word: String) -> Int {
        loadIfNeeded()
        return snapshot.words[word.lowercased()]?.count ?? 0
    }

    func completions(for prefix: String) -> [String] {
        loadIfNeeded()
        let lower = prefix.lowercased()
        return snapshot.words
            .filter { $0.key.hasPrefix(lower) && $0.key != lower && $0.value.count >= Self.minimumUsage }
            .sorted { $0.value.count != $1.value.count ? $0.value.count > $1.value.count : $0.value.lastUsed > $1.value.lastUsed }
            .map(\.value.display)
    }

    func nextWords(after previous: String) -> [String] {
        loadIfNeeded()
        guard let followers = snapshot.pairs[previous.lowercased()] else { return [] }
        return followers
            .filter { $0.value >= Self.minimumUsage }
            .sorted { $0.value > $1.value }
            .compactMap { snapshot.words[$0.key]?.display ?? $0.key }
    }

    func isKnown(_ word: String) -> Bool {
        loadIfNeeded()
        if snapshot.added.contains(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) { return true }
        return (snapshot.words[word.lowercased()]?.count ?? 0) >= Self.knownAfterUses
    }

    // MARK: - Storage

    func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if let data = try? Data(contentsOf: fileURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            do {
                snapshot = try decoder.decode(Snapshot.self, from: data)
            } catch {
                Log.personal.error("Typing vocabulary decode failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        wordCount = snapshot.words.count
    }

    /// Writes immediately (tests, app quit). Normal changes are saved a moment later in a batch.
    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(snapshot).write(to: fileURL, options: .atomic)
            // Your word list: readable by you only.
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            Log.personal.error("Typing vocabulary save failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func changed() {
        wordCount = snapshot.words.count
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    /// Drops the least used, then oldest, entries past the caps.
    private func pruneIfNeeded() {
        if snapshot.words.count > Self.maxWords {
            let keep = snapshot.words.sorted {
                $0.value.count != $1.value.count ? $0.value.count > $1.value.count : $0.value.lastUsed > $1.value.lastUsed
            }.prefix(Self.maxWords * 9 / 10)
            snapshot.words = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        let pairTotal = snapshot.pairs.values.reduce(0) { $0 + $1.count }
        if pairTotal > Self.maxPairs {
            for (previous, followers) in snapshot.pairs {
                let kept = followers.filter { $0.value >= Self.minimumUsage }
                snapshot.pairs[previous] = kept.isEmpty ? nil : kept
            }
        }
    }

    /// Plain words only: letters (and an inner apostrophe), 2–30 long. No digits, codes or URLs.
    static func isLearnable(_ word: String) -> Bool {
        (2...30).contains(word.count) && WordSuggester.isPlainWord(word)
    }
}
