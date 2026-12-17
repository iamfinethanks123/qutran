// TypingAssistantSettings.swift
// OpenClip
//
// Preferences for the typing assistant (word completion and spelling fixes while typing) and the
// rule for which apps it may run in.
import AppKit
import Core

extension SettingKey where Value == Bool {
    /// Off until the user turns it on: the assistant watches typing in other apps.
    static var personalTypingEnabled: SettingKey<Bool> { SettingKey<Bool>("personal.typing.enabled", defaultValue: false) }
    /// Offer fixes for the word just typed when it is misspelled.
    static var personalTypingCorrections: SettingKey<Bool> { SettingKey<Bool>("personal.typing.corrections", defaultValue: true) }
    /// Learn the words you use (counts only, on this Mac) to rank suggestions and stop flagging your names.
    static var personalTypingLearn: SettingKey<Bool> { SettingKey<Bool>("personal.typing.learn", defaultValue: true) }
    /// After a space, predict the next word from the words before it.
    static var personalTypingPredictNextWord: SettingKey<Bool> { SettingKey<Bool>("personal.typing.predictNextWord", defaultValue: true) }
    /// Optional: Apple's own apps already show inline predictions and spelling. Off by default so
    /// suggestions pop up everywhere.
    static var personalTypingSkipAppleApps: SettingKey<Bool> { SettingKey<Bool>("personal.typing.skipAppleApps", defaultValue: false) }
}

extension SettingKey where Value == String {
    /// Spell-checker language code (e.g. "en", "en_GB", "fr").
    static var personalTypingLanguage: SettingKey<String> { SettingKey<String>("personal.typing.language", defaultValue: "en") }
}

extension SettingKey where Value == [String] {
    /// Bundle IDs the user excluded.
    static var personalTypingExcludedApps: SettingKey<[String]> { SettingKey<[String]>("personal.typing.excludedApps", defaultValue: []) }
}

struct TypingAssistantPreferences: Sendable, Equatable {
    var enabled: Bool
    var corrections: Bool
    var predictNextWord: Bool
    var learn: Bool
    var skipAppleApps: Bool
    var language: String
    var excludedApps: [String]

    /// Apps where Tab, typing and secrets matter more than completions: terminals, editors, password managers.
    static let builtinExclusions = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty",
        "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.apple.dt.Xcode", "com.jetbrains.*",
        "com.sublimetext.*", "com.1password.*", "com.agilebits.*", "com.bitwarden.desktop",
        "com.apple.keychainaccess", "com.apple.Passwords",
    ]

    init(enabled: Bool, corrections: Bool = true, predictNextWord: Bool = true, learn: Bool = true, skipAppleApps: Bool = false,
         language: String = "en", excludedApps: [String] = []) {
        self.learn = learn
        self.enabled = enabled
        self.corrections = corrections
        self.predictNextWord = predictNextWord
        self.skipAppleApps = skipAppleApps
        self.language = language.isEmpty ? "en" : language
        self.excludedApps = excludedApps
    }

    init(settingsStore: any SettingsStore = DefaultSettingsStore.shared) {
        self.init(
            enabled: settingsStore.get(.personalTypingEnabled),
            corrections: settingsStore.get(.personalTypingCorrections),
            predictNextWord: settingsStore.get(.personalTypingPredictNextWord),
            learn: settingsStore.get(.personalTypingLearn),
            skipAppleApps: settingsStore.get(.personalTypingSkipAppleApps),
            language: settingsStore.get(.personalTypingLanguage),
            excludedApps: settingsStore.get(.personalTypingExcludedApps)
        )
    }

    /// Whether the assistant may work in the app with `bundleID`.
    func allows(bundleID: String?, ownBundleID: String? = Bundle.main.bundleIdentifier) -> Bool {
        guard enabled, let bundleID, bundleID != ownBundleID else { return false }
        if skipAppleApps && bundleID.hasPrefix("com.apple.") { return false }
        let patterns = Self.builtinExclusions + excludedApps
        return !patterns.contains { pattern in
            pattern.hasSuffix(".*") ? bundleID.hasPrefix(String(pattern.dropLast(1))) : bundleID == pattern
        }
    }
}
