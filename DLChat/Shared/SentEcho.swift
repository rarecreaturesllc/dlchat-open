import Foundation

/// Keeps a sent message from coming back into the message box. Voice typing (the keyboard's
/// microphone) keeps its own copy of what it heard and writes it into the box again after Send has
/// emptied it, so the sent text "stays". A write of the same text just after sending is that echo.
struct SentEcho {
    private var text = ""
    // Wall-clock corrections must not extend the suppression window.
    private var at: ContinuousClock.Instant?
    /// A short window for the keyboard to finish writing back.
    static let window: Duration = .seconds(3)

    mutating func sent(_ text: String, now: ContinuousClock.Instant = .now) {
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        at = now
    }

    func isEcho(_ text: String, now: ContinuousClock.Instant = .now) -> Bool {
        guard let at, now >= at else { return false }
        return !self.text.isEmpty && at.duration(to: now) < Self.window
            && text.trimmingCharacters(in: .whitespacesAndNewlines) == self.text
    }

    /// Reject a replacement, but keep incremental edits. After sending "yes",
    /// typing "yesterday" reaches "yes" again on the third keystroke.
    func shouldIgnore(_ value: String, replacing previous: String) -> Bool {
        guard isEcho(value) else { return false }
        let old = previous.trimmingCharacters(in: .whitespacesAndNewlines)
        if old.isEmpty { return true }
        // Compare the raw edit. "gate " to "gate 1" adds one character,
        // while "sen" to "sent " is a replacement, not a keystroke.
        return old != text && previous != value.dropLast() && previous.dropLast() != value
    }
}

/// Direct and Mesh replace their text field after sending. A late write from
/// the old field must not replace the new draft, even if the keyboard revised it.
struct ChatDraft {
    private(set) var text = ""
    private(set) var field = 0
    private var echo = SentEcho()

    subscript(field id: Int) -> String {
        get { id == field ? text : "" }
        set {
            guard id == field, !echo.shouldIgnore(newValue, replacing: text) else { return }
            text = newValue
        }
    }

    mutating func sent() {
        echo.sent(text)
        text = ""
        field += 1
    }
}
