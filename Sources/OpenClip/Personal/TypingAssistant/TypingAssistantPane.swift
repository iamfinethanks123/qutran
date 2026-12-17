// TypingAssistantPane.swift
// OpenClip
//
// Hub page for the typing assistant: switch, behaviour, language and excluded apps, in the hub's
// cream style.
import SwiftUI
import AppKit
import Core

@MainActor
final class TypingAssistantSettingsModel: ObservableObject {
    private let store: any SettingsStore

    @Published var enabled: Bool { didSet { store.set(.personalTypingEnabled, value: enabled) } }
    @Published var corrections: Bool { didSet { store.set(.personalTypingCorrections, value: corrections) } }
    @Published var predictNextWord: Bool { didSet { store.set(.personalTypingPredictNextWord, value: predictNextWord) } }
    @Published var learn: Bool { didSet { store.set(.personalTypingLearn, value: learn) } }
    @Published var skipAppleApps: Bool { didSet { store.set(.personalTypingSkipAppleApps, value: skipAppleApps) } }
    @Published var language: String { didSet { store.set(.personalTypingLanguage, value: language) } }
    @Published var excludedApps: [String] { didSet { store.set(.personalTypingExcludedApps, value: excludedApps) } }

    init(store: any SettingsStore = DefaultSettingsStore.shared) {
        self.store = store
        let prefs = TypingAssistantPreferences(settingsStore: store)
        enabled = prefs.enabled
        corrections = prefs.corrections
        predictNextWord = prefs.predictNextWord
        learn = prefs.learn
        skipAppleApps = prefs.skipAppleApps
        language = prefs.language
        excludedApps = prefs.excludedApps
    }

    /// Spell-checker languages installed on this Mac, named in the user's language.
    var languages: [(code: String, name: String)] {
        NSSpellChecker.shared.availableLanguages
            .map { ($0, Locale.current.localizedString(forIdentifier: $0) ?? $0) }
            .sorted { $0.1 < $1.1 }
    }

    /// Regular apps running now that could be excluded.
    var runningApps: [(bundleID: String, name: String)] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app in app.bundleIdentifier.map { ($0, app.localizedName ?? $0) } }
            .filter { $0.0 != Bundle.main.bundleIdentifier && !excludedApps.contains($0.0) }
            .sorted { $0.1 < $1.1 }
    }

    static func appName(_ bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}

struct TypingAssistantPane: View {
    @StateObject private var settings = TypingAssistantSettingsModel()
    @ObservedObject private var vocabulary = PersonalVocabularyStore.shared
    @State private var confirmClear = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                HStack(alignment: .lastTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("打字助手")
                            .font(HubTheme.display(28))
                            .foregroundStyle(HubTheme.ink)
                        Text("一路打字一路預測下一個字、補全同改正拼字，全部離線")
                            .font(.system(size: 12.5))
                            .foregroundStyle(HubTheme.inkSecondary)
                    }
                    Spacer()
                    Toggle("", isOn: $settings.enabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }

                preview

                card(title: "建議", footnote: "建議列出現時，⇥ Tab 揀第一個、⌥2 ⌥3 揀其他，Esc 收埋。冇建議時 Tab 照常用。") {
                    toggleRow("預測下一個字", detail: "撳完空格，根據前面嘅句子估你下一個字（例如 See you → tomorrow）", isOn: $settings.predictNextWord)
                    divider
                    toggleRow("改正拼錯嘅字", detail: "打緊或者打完嘅字拼錯，就建議正確寫法", isOn: $settings.corrections)
                    divider
                    row("語言", detail: "用 macOS 內置字典，離線運作") {
                        Picker("語言", selection: $settings.language) {
                            ForEach(settings.languages, id: \.code) { Text($0.name).tag($0.code) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }

                card(title: "學習", footnote: "只係喺呢部 Mac 記錄你用過嘅單字同次數，唔會記錄成句說話；密碼欄同排除咗嘅 App 唔會記錄。") {
                    toggleRow("跟我嘅打字學習", detail: "常用嘅字排前；你嘅名、專有名詞打幾次之後唔會再當拼錯", isOn: $settings.learn)
                    divider
                    row("已學習", detail: vocabulary.wordCount == 0 ? "未有記錄" : "\(vocabulary.wordCount) 個字") {
                        Button("清除學習記錄…") { confirmClear = true }
                            .controlSize(.small)
                            .disabled(vocabulary.wordCount == 0)
                    }
                }
                .confirmationDialog("清除學習記錄？", isPresented: $confirmClear) {
                    Button("清除", role: .destructive) { vocabulary.clear() }
                } message: {
                    Text("已學習嘅字、常用搭配同加入字典嘅字都會刪除，冇得復原。")
                }

                card(title: "喺邊度用", footnote: "終端機、程式編輯器同密碼管理工具一定唔會啟用；密碼欄同中文／日文輸入法組字時亦會自動暫停。") {
                    toggleRow("避開 Apple 自家 App", detail: "備忘錄、郵件等本身已有預測同拼字檢查，避免出現兩重建議", isOn: $settings.skipAppleApps)
                    divider
                    row("排除其他 App", detail: settings.excludedApps.isEmpty ? "未有" : "\(settings.excludedApps.count) 個") {
                        Menu {
                            ForEach(settings.runningApps, id: \.bundleID) { app in
                                Button(app.name) { settings.excludedApps.append(app.bundleID) }
                            }
                        } label: {
                            Label("加入", systemImage: "plus")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .menuStyle(.button)
                        .fixedSize()
                    }
                    ForEach(settings.excludedApps, id: \.self) { bundleID in
                        divider
                        HStack {
                            Text(TypingAssistantSettingsModel.appName(bundleID))
                                .font(.system(size: 13))
                                .foregroundStyle(HubTheme.ink)
                            Spacer()
                            Button {
                                settings.excludedApps.removeAll { $0 == bundleID }
                            } label: {
                                Image(systemName: "minus.circle")
                                    .foregroundStyle(HubTheme.inkTertiary)
                            }
                            .buttonStyle(.plain)
                            .help("移除")
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                    }
                }
            }
            .padding(.horizontal, 32)
            .padding(.top, 52)
            .padding(.bottom, 32)
        }
        .scrollIndicators(.never)
        .onAppear { vocabulary.loadIfNeeded() }
    }

    /// What the strip looks like, so the shortcut hints make sense before trying it.
    private var preview: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 0) {
                Text("I sent my appli")
                    .foregroundStyle(HubTheme.ink)
                Rectangle().fill(HubTheme.accent).frame(width: 1.5, height: 18)
            }
            .font(.system(size: 15))
            SuggestionStripView(
                suggestion: TypingSuggestion(kind: .completion, original: "appli", range: NSRange(location: 0, length: 5),
                                             words: ["application", "applied", "appliance"]),
                pick: { _ in }
            )
            .padding(-10)
            .allowsHitTesting(false)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(HubTheme.cardTint))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(HubTheme.hairline.opacity(0.6), lineWidth: 0.5))
        .opacity(settings.enabled ? 1 : 0.55)
    }

    private var divider: some View {
        Rectangle().fill(HubTheme.hairline.opacity(0.5)).frame(height: 0.5).padding(.leading, 20)
    }

    private func card<Content: View>(title: String, footnote: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .tracking(1.2)
                .foregroundStyle(HubTheme.inkTertiary)
                .padding(.leading, 4)
            VStack(spacing: 0, content: content)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(HubTheme.card))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(HubTheme.hairline.opacity(0.7), lineWidth: 0.5))
            Text(footnote)
                .font(.system(size: 11.5))
                .foregroundStyle(HubTheme.inkTertiary)
                .padding(.leading, 4)
        }
        .disabled(!settings.enabled)
        .opacity(settings.enabled ? 1 : 0.55)
    }

    private func row<Control: View>(_ title: String, detail: String, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(HubTheme.ink)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(HubTheme.inkTertiary)
            }
            Spacer()
            control()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func toggleRow(_ title: String, detail: String, isOn: Binding<Bool>) -> some View {
        row(title, detail: detail) {
            Toggle("", isOn: isOn).toggleStyle(.switch).labelsHidden().controlSize(.small)
        }
    }
}
