// FocusedTextAccess.swift
// OpenClip
//
// Accessibility access to the text field the user is typing in (another app): its value, caret and
// caret rectangle, and replacing a range of it. Never targets this process: AX requests answered
// in-process run our main-actor views off the main thread (see MacSelectionMonitor.touchesOwnUI).
import AppKit
import ApplicationServices

/// A snapshot of the focused text field. AXUIElement is an immutable CF reference, safe to pass on.
struct FocusedText: @unchecked Sendable {
    let element: AXUIElement
    let pid: pid_t
    let text: String
    let caret: Int
    /// Caret rectangle in AX screen coordinates (origin top-left of the primary screen).
    let caretRect: CGRect?
    /// The field's own frame (AX coordinates), used to place the strip when the caret has no bounds.
    let fieldFrame: CGRect?
}

/// Why no field could be read; logged (never with text) to explain a missing strip.
enum FocusedTextMiss: String, Sendable {
    case ownProcess, noFocusedElement, notTextField, secureField, noValue, tooLong, noCaret, hasSelection
}

enum FocusedTextAccess {
    /// Short: a slow app must not make suggestions lag behind typing.
    static let timeout: Float = 0.12
    static let maxTextLength = 50_000
    private static let editableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    /// Marks keystrokes we synthesise so the typing monitor ignores them.
    static let syntheticEventTag: Int64 = 0x5175_7472 // "Qutr"

    /// Reads the focused, editable, non-secure text field of app `pid` with a collapsed caret.
    static func read(pid: pid_t) -> Result<FocusedText, FocusedTextMissError> {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return .failure(.init(.ownProcess)) }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        guard let element = elementAttribute(kAXFocusedUIElementAttribute, of: app) else { return .failure(.init(.noFocusedElement)) }
        AXUIElementSetMessagingTimeout(element, timeout)
        if stringAttribute(kAXSubroleAttribute, of: element) == "AXSecureTextField" { return .failure(.init(.secureField)) }
        let role = stringAttribute(kAXRoleAttribute, of: element) ?? ""
        // Web and rich editors (Chrome, Electron) may expose other roles; a readable value plus a
        // text selection range is what actually matters.
        guard let selection = rangeAttribute(kAXSelectedTextRangeAttribute, of: element) else {
            return .failure(.init(editableRoles.contains(role) ? .noCaret : .notTextField, role: role))
        }
        guard let text = stringAttribute(kAXValueAttribute, of: element) else { return .failure(.init(.noValue, role: role)) }
        guard (text as NSString).length <= maxTextLength else { return .failure(.init(.tooLong, role: role)) }
        guard selection.length == 0 else { return .failure(.init(.hasSelection, role: role)) }
        return .success(FocusedText(element: element, pid: pid, text: text, caret: selection.location,
                                    caretRect: caretRect(of: element, caret: selection.location),
                                    fieldFrame: frame(of: element)))
    }

    struct FocusedTextMissError: Error, Sendable {
        let reason: FocusedTextMiss
        let role: String
        init(_ reason: FocusedTextMiss, role: String = "") {
            self.reason = reason
            self.role = role
        }
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var position = CGPoint.zero, size = CGSize.zero
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &value) == .success,
              let positionValue = value, CFGetTypeID(positionValue) == AXValueGetTypeID(),
              // swiftlint:disable:next force_cast
              AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &value) == .success,
              let sizeValue = value, CFGetTypeID(sizeValue) == AXValueGetTypeID(),
              // swiftlint:disable:next force_cast
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size), size.width > 0 else { return nil }
        return CGRect(origin: position, size: size)
    }

    /// Replaces `range` (UTF-16, in `field.text`) with `replacement`, leaving the caret after it.
    /// Uses AX when the app supports it, otherwise deletes and retypes with synthetic keystrokes.
    static func replace(_ range: NSRange, in field: FocusedText, with replacement: String) {
        let ns = field.text as NSString
        guard NSMaxRange(range) <= ns.length, range.location <= field.caret else { return }
        // Whatever sits between the word and the caret (the space after a misspelling) is kept.
        let tail = ns.substring(with: NSRange(location: NSMaxRange(range), length: max(0, field.caret - NSMaxRange(range))))

        if replaceWithAX(range, in: field, with: replacement + tail) { return }
        let deleteCount = field.caret - range.location
        typeBackspaces(deleteCount)
        type(replacement + tail)
    }

    private static func replaceWithAX(_ range: NSRange, in field: FocusedText, with text: String) -> Bool {
        let element = field.element
        AXUIElementSetMessagingTimeout(element, 0.3)
        var cfRange = CFRange(location: range.location, length: field.caret - range.location)
        guard let rangeValue = AXValueCreate(.cfRange, &cfRange),
              AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, rangeValue) == .success,
              AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success
        else { return false }
        // Some apps accept the call but ignore it: confirm the text really changed.
        guard let after = stringAttribute(kAXValueAttribute, of: element) else { return false }
        let expected = (field.text as NSString).replacingCharacters(in: NSRange(location: range.location, length: field.caret - range.location), with: text)
        if after == expected { return true }
        // Undo a half-applied selection change so the keystroke fallback starts from the caret.
        var caret = CFRange(location: field.caret, length: 0)
        if let caretValue = AXValueCreate(.cfRange, &caret) {
            AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, caretValue)
        }
        return after != field.text
    }

    // MARK: - Synthetic keystrokes

    private static func typeBackspaces(_ count: Int) {
        guard count > 0, let source = CGEventSource(stateID: .hidSystemState) else { return }
        for _ in 0..<count {
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: down) else { continue }
                event.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
                event.post(tap: .cghidEventTap)
            }
        }
    }

    private static func type(_ text: String) {
        guard !text.isEmpty, let source = CGEventSource(stateID: .hidSystemState) else { return }
        let units = Array(text.utf16)
        // Posted in chunks: some apps drop long unicode payloads.
        stride(from: 0, to: units.count, by: 16).forEach { start in
            let chunk = Array(units[start..<min(start + 16, units.count)])
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                event.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
                event.post(tap: .cghidEventTap)
            }
        }
    }

    // MARK: - AX helpers

    private static func caretRect(of element: AXUIElement, caret: Int) -> CGRect? {
        // Bounds of the character before the caret (a zero-length range has no bounds in many apps).
        var cfRange = CFRange(location: max(0, caret - 1), length: caret > 0 ? 1 : 0)
        guard let rangeValue = AXValueCreate(.cfRange, &cfRange) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString,
                                                         rangeValue, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        // swiftlint:disable:next force_cast
        guard AXValueGetValue(value as! AXValue, .cgRect, &rect), rect.height > 0 else { return nil }
        if caret > 0 { rect.origin.x = rect.maxX; rect.size.width = 1 }
        return rect
    }

    private static func elementAttribute(_ name: String, of element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast
        return (value as! AXUIElement)
    }

    private static func stringAttribute(_ name: String, of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func rangeAttribute(_ name: String, of element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        // swiftlint:disable:next force_cast
        return AXValueGetValue(value as! AXValue, .cfRange, &range) ? range : nil
    }
}
