// TypingAssistant.swift
// OpenClip
//
// Word completion and spelling fixes while typing in other apps, fully offline. A keyboard event
// tap watches keystrokes; after each pause it reads the focused field through Accessibility, asks
// WordSuggester for candidates and shows the strip under the caret. While the strip is up, Tab
// (first suggestion) and ⌥2 / ⌥3 are consumed to accept; every other key passes through untouched.
// Nothing typed is stored. Secure input, input methods (Chinese, Japanese…) and excluded apps are skipped.
import AppKit
import Carbon.HIToolbox
import Combine
import Core

@MainActor
final class TypingAssistant {
    static let shared = TypingAssistant()

    /// Pause after a keystroke before reading the field again.
    static let refreshDelay: Duration = .milliseconds(70)

    private let strip = SuggestionStripController()
    private let axQueue = DispatchQueue(label: "com.qutran.typing.ax", qos: .userInitiated)
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var refreshTask: Task<Void, Never>?
    private var field: FocusedText?
    private var preferences = TypingAssistantPreferences(enabled: false)
    private var observers = Set<AnyCancellable>()

    private init() {
        strip.onPick = { [weak self] index in self?.accept(index) }
        strip.onAddToDictionary = { [weak self] in self?.addToDictionary() }
    }

    private var vocabulary: PersonalVocabularyStore? { preferences.learn ? PersonalVocabularyStore.shared : nil }
    /// Last learned word position, so repeated reads of the same field do not count it twice.
    private var lastLearned: String?

    /// Follows the enable switch: starts or stops the tap when settings change.
    func configure(settingsStore: any SettingsStore = DefaultSettingsStore.shared) {
        apply(TypingAssistantPreferences(settingsStore: settingsStore))
        // Learned words are saved in batches; flush the last ones on quit.
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { _ in MainActor.assumeIsolated { PersonalVocabularyStore.shared.saveNow() } }
            .store(in: &observers)
        let keys: [AnyPublisher<Void, Never>] = [
            settingsStore.publisher(for: .personalTypingEnabled).map { _ in () }.eraseToAnyPublisher(),
            settingsStore.publisher(for: .personalTypingCorrections).map { _ in () }.eraseToAnyPublisher(),
            settingsStore.publisher(for: .personalTypingPredictNextWord).map { _ in () }.eraseToAnyPublisher(),
            settingsStore.publisher(for: .personalTypingLearn).map { _ in () }.eraseToAnyPublisher(),
            settingsStore.publisher(for: .personalTypingSkipAppleApps).map { _ in () }.eraseToAnyPublisher(),
            settingsStore.publisher(for: .personalTypingLanguage).map { _ in () }.eraseToAnyPublisher(),
            settingsStore.publisher(for: .personalTypingExcludedApps).map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(keys)
            .receive(on: DispatchQueue.main)
            .sink { _ in
                MainActor.assumeIsolated { TypingAssistant.shared.apply(TypingAssistantPreferences(settingsStore: settingsStore)) }
            }
            .store(in: &observers)
    }

    private func apply(_ preferences: TypingAssistantPreferences) {
        self.preferences = preferences
        if preferences.enabled { startTap() } else { stopTap() }
    }

    // MARK: - Event tap

    private func startTap() {
        guard tap == nil, NSClassFromString("XCTestCase") == nil else { return }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: CGEventMask(mask), callback: typingTapCallback, userInfo: nil) else {
            Log.personal.error("Typing assistant: event tap unavailable (Accessibility not granted?)")
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        tapSource = source
        Log.personal.info("Typing assistant started")
    }

    private func stopTap() {
        refreshTask?.cancel()
        strip.hide()
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        self.tap = nil
        tapSource = nil
        Log.personal.info("Typing assistant stopped")
    }

    fileprivate func reenableTap() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
    }

    /// Returns true to swallow the event.
    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .leftMouseDown || type == .rightMouseDown {
            // A click moves the caret or picks a strip chip; the chip's own button handles picking.
            if !isPointerOverStrip(event.location) { dismiss() }
            return false
        }
        guard type == .keyDown else { return false }
        if event.getIntegerValueField(.eventSourceUserData) == FocusedTextAccess.syntheticEventTag { return false }

        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
        if strip.isVisible, let words = strip.suggestion?.words {
            if keyCode == kVK_Tab, flags.isEmpty {
                accept(0)
                return true
            }
            let optionDigits = [kVK_ANSI_2: 1, kVK_ANSI_3: 2]
            if flags == .maskAlternate, let index = optionDigits[keyCode], index < words.count {
                accept(index)
                return true
            }
            if keyCode == kVK_Escape {
                dismiss()
                return false
            }
        }
        // Shortcuts and navigation change context without typing: just hide.
        if flags.contains(.maskCommand) || flags.contains(.maskControl) {
            dismiss()
            return false
        }
        scheduleRefresh()
        return false
    }

    // MARK: - Suggesting

    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: Self.refreshDelay)
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    private func refresh() async {
        guard let app = NSWorkspace.shared.frontmostApplication else { return dismiss() }
        let appID = app.bundleIdentifier ?? "?"
        guard preferences.allows(bundleID: app.bundleIdentifier) else { return skip("app not allowed", appID) }
        guard !IsSecureEventInputEnabled() else { return skip("secure input", appID) }
        guard Self.isPlainKeyboardLayout() else { return skip("input method active", appID) }
        let pid = app.processIdentifier
        let read = await withCheckedContinuation { continuation in
            axQueue.async { continuation.resume(returning: FocusedTextAccess.read(pid: pid)) }
        }
        guard !Task.isCancelled else { return }
        let field: FocusedText
        switch read {
        case .success(let value): field = value
        case .failure(let miss): return skip("field \(miss.reason.rawValue) role=\(miss.role)", appID)
        }
        learnFinishedWord(in: field)
        let found = await WordSuggester.suggestion(text: field.text, caret: field.caret, language: preferences.language,
                                                   checker: SystemSpellChecker(), predictor: SystemPredictiveText(),
                                                   predictNextWord: preferences.predictNextWord, vocabulary: vocabulary)
        guard !Task.isCancelled else { return }
        guard let suggestion = found, suggestion.kind != .correction || preferences.corrections else { return dismiss() }
        // No caret bounds (some web and Electron fields): sit under the field, else by the pointer.
        guard let anchor = field.caretRect ?? field.fieldFrame.map(Self.bottomLeftLine) ?? Self.pointerLine() else {
            return skip("no anchor", appID)
        }
        self.field = field
        lastSkip = nil
        strip.show(suggestion, below: anchor)
    }

    private var lastSkip: String?

    /// Hides the strip and logs why (app ID and reason only, never text), once per change.
    private func skip(_ reason: String, _ appID: String) {
        dismiss()
        let entry = "\(appID): \(reason)"
        guard entry != lastSkip else { return }
        lastSkip = entry
        Log.personal.info("Typing assistant idle in \(appID, privacy: .public): \(reason, privacy: .public)")
    }

    /// A one-line rectangle at the bottom-left of a field frame (AX coordinates).
    private static func bottomLeftLine(_ frame: CGRect) -> CGRect {
        CGRect(x: frame.minX + 8, y: frame.maxY - 18, width: 1, height: 16)
    }

    /// A one-line rectangle at the mouse pointer, in AX coordinates.
    private static func pointerLine() -> CGRect? {
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height ?? 0
        let mouse = NSEvent.mouseLocation
        return CGRect(x: mouse.x, y: primaryHeight - mouse.y - 8, width: 1, height: 16)
    }

    private func accept(_ index: Int) {
        guard let suggestion = strip.suggestion, let field, index < suggestion.words.count else { return dismiss() }
        // A chosen suggestion is a strong signal: count it more than a typed word.
        let text = field.text as NSString
        let before = WordSuggester.previousWordRange(in: text, caret: suggestion.range.location)
            ?? WordSuggester.currentWordRange(in: text, caret: max(0, suggestion.range.location - 1))
        vocabulary?.record(suggestion.words[index], after: before.map { text.substring(with: $0) }, weight: 3)
        lastLearned = "\(field.pid):\(suggestion.range.location)"
        // A predicted next word comes with its trailing space, like the iPhone keyboard.
        let word = suggestion.words[index] + (suggestion.kind == .prediction ? " " : "")
        dismiss()
        let chainsPrediction = word.hasSuffix(" ") && preferences.predictNextWord
        axQueue.async {
            FocusedTextAccess.replace(suggestion.range, in: field, with: word)
            // After inserting a word and its space, offer the next one straight away (Tab, Tab…).
            guard chainsPrediction else { return }
            Task { @MainActor in TypingAssistant.shared.scheduleRefresh() }
        }
    }

    /// Counts the word just finished (once per position), with the word before it.
    private func learnFinishedWord(in field: FocusedText) {
        guard let vocabulary, let finished = WordSuggester.finishedWord(in: field.text as NSString, caret: field.caret) else { return }
        let key = "\(field.pid):\(finished.range.location)"
        guard key != lastLearned else { return }
        lastLearned = key
        vocabulary.record(finished.word, after: finished.previous)
    }

    /// "加入字典" on a correction: the word is yours, stop flagging it.
    private func addToDictionary() {
        guard let suggestion = strip.suggestion, suggestion.kind == .correction else { return }
        PersonalVocabularyStore.shared.add(suggestion.original)
        dismiss()
    }

    private func dismiss() {
        refreshTask?.cancel()
        field = nil
        strip.hide()
    }

    private func isPointerOverStrip(_ cgPoint: CGPoint) -> Bool {
        guard strip.isVisible else { return false }
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height ?? 0
        let cocoa = CGPoint(x: cgPoint.x, y: primaryHeight - cgPoint.y)
        return NSApp.windows.contains { $0.isVisible && $0.level == .popUpMenu && $0.frame.contains(cocoa) }
    }

    /// Input methods (Chinese, Japanese, Korean…) compose text themselves: stay out of their way.
    static func isPlainKeyboardLayout() -> Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceType) else { return true }
        let type = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
        return type == (kTISTypeKeyboardLayout as String)
    }
}

/// Runs on the main run loop (the tap's source is added there).
private func typingTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        MainActor.assumeIsolated { TypingAssistant.shared.reenableTap() }
        return Unmanaged.passUnretained(event)
    }
    // Already on the main thread (the tap's run-loop source is on the main run loop), so the event
    // never actually crosses threads.
    nonisolated(unsafe) let event = event
    let swallow = MainActor.assumeIsolated { TypingAssistant.shared.handle(type, event) }
    return swallow ? nil : Unmanaged.passUnretained(event)
}
