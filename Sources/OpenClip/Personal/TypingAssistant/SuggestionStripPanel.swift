// SuggestionStripPanel.swift
// OpenClip
//
// The small cream strip shown under the caret while typing: up to three suggestions, the first
// accepted with Tab, the others with ⌥2 / ⌥3, any of them by click. Non-activating, so the app
// being typed in keeps focus.
import AppKit
import SwiftUI

@MainActor
final class SuggestionStripController {
    private var panel: NSPanel?
    private var hosting: NSHostingView<SuggestionStripView>?
    private(set) var suggestion: TypingSuggestion?
    var onPick: ((Int) -> Void)?
    var onAddToDictionary: (() -> Void)?

    var isVisible: Bool { panel?.isVisible == true && suggestion != nil }

    /// Shows `suggestion` just below `caretRect` (AX coordinates, top-left origin).
    func show(_ suggestion: TypingSuggestion, below caretRect: CGRect) {
        self.suggestion = suggestion
        let view = SuggestionStripView(suggestion: suggestion,
                                       pick: { [weak self] index in self?.onPick?(index) },
                                       addToDictionary: { [weak self] in self?.onAddToDictionary?() })
        let panel = self.panel ?? makePanel()
        if let hosting {
            hosting.rootView = view
        } else {
            let hosting = NSHostingView(rootView: view)
            panel.contentView = hosting
            self.hosting = hosting
        }
        let size = hosting?.fittingSize ?? CGSize(width: 240, height: 36)
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height ?? 0
        // AX → Cocoa: flip y around the primary screen; sit 6pt under the caret line.
        var origin = CGPoint(x: caretRect.minX - 10, y: primaryHeight - caretRect.maxY - 6 - size.height)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: caretRect.minX, y: primaryHeight - caretRect.midY)) }) {
            let frame = screen.visibleFrame
            // No room below: go above the line instead.
            if origin.y < frame.minY { origin.y = primaryHeight - caretRect.minY + 6 }
            origin.x = min(max(origin.x, frame.minX + 4), frame.maxX - size.width - 4)
        }
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
    }

    func hide() {
        suggestion = nil
        panel?.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.appearance = NSAppearance(named: .aqua)
        self.panel = panel
        return panel
    }
}

struct SuggestionStripView: View {
    let suggestion: TypingSuggestion
    var pick: (Int) -> Void
    var addToDictionary: (() -> Void)?

    private static let hints = ["⇥", "⌥2", "⌥3"]

    var body: some View {
        HStack(spacing: 4) {
            if suggestion.kind == .correction {
                HStack(spacing: 5) {
                    Image(systemName: "textformat.abc.dottedunderline")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(HubTheme.accent)
                    Text(suggestion.original)
                        .strikethrough(color: HubTheme.accent.opacity(0.7))
                        .foregroundStyle(HubTheme.inkTertiary)
                }
                .font(.system(size: 13))
                .padding(.leading, 8)
                .padding(.trailing, 2)
            } else if suggestion.kind == .prediction {
                Image(systemName: "text.word.spacing")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(HubTheme.accent)
                    .padding(.leading, 8)
                    .help("預測下一個字")
            }
            ForEach(Array(suggestion.words.enumerated()), id: \.offset) { index, word in
                Button { pick(index) } label: {
                    HStack(spacing: 6) {
                        Text(word)
                            .font(.system(size: 13.5, weight: index == 0 ? .semibold : .regular))
                            .foregroundStyle(HubTheme.ink)
                        Text(Self.hints[index])
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .foregroundStyle(index == 0 ? HubTheme.accent : HubTheme.inkTertiary)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(Capsule().fill(index == 0 ? HubTheme.accentSoft : .clear))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            if suggestion.kind == .correction, let addToDictionary {
                Rectangle().fill(HubTheme.hairline).frame(width: 0.5, height: 16)
                Button(action: addToDictionary) {
                    Label("加入字典", systemImage: "book.closed")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(HubTheme.inkSecondary)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("呢個字冇錯：以後唔再當佢拼錯")
            }
        }
        .padding(4)
        .background(
            Capsule()
                .fill(HubTheme.card)
                .shadow(color: Color(red: 0.42, green: 0.33, blue: 0.20).opacity(0.16), radius: 10, y: 4)
        )
        .overlay(Capsule().strokeBorder(HubTheme.hairline, lineWidth: 0.5))
        .padding(10)
        .fixedSize()
    }
}
