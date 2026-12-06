import Foundation

/// The app-wide ⌘⇧ keyboard shortcuts.
///
/// Matched by the character a key types in the current keyboard layout, not
/// by its physical key code: key codes name positions on a US keyboard, so on
/// Dvorak the code for "B" is the key labeled X, and on French AZERTY the
/// digits are the shifted characters of the top row.
enum GlobalShortcut: Equatable {
    case startBreak      // ⌘⇧B
    case startLongBreak  // ⌘⇧L
    case togglePause     // ⌘⇧P
    case postponeOneMinute   // ⌘⇧1
    case postponeFiveMinutes // ⌘⇧5

    private static let byCharacter: [String: GlobalShortcut] = [
        "b": .startBreak, "l": .startLongBreak, "p": .togglePause,
        "1": .postponeOneMinute, "5": .postponeFiveMinutes,
    ]

    /// US key positions of the same keys, used only when the layout types no
    /// ASCII character for the key at all (see `match`).
    private static let byUSKeyCode: [UInt16: GlobalShortcut] = [
        11: .startBreak, 37: .startLongBreak, 35: .togglePause,
        18: .postponeOneMinute, 23: .postponeFiveMinutes,
    ]

    /// - Parameters:
    ///   - unshifted: what the key types with ⌘ held, in the current layout
    ///     (`NSEvent.characters(byApplyingModifiers: .command)`). Applying ⌘
    ///     honors layouts with a Command-key layer, such as "Dvorak – QWERTY ⌘".
    ///   - shifted: what it types with ⌘⇧ — the digit on layouts like AZERTY.
    ///   - keyCode: the physical key. Only consulted when `unshifted` isn't
    ///     ASCII (Cyrillic, Greek, … layouts without a Command-key QWERTY
    ///     layer), where the US positions are the best guess.
    static func match(unshifted: String?, shifted: String?, keyCode: UInt16) -> GlobalShortcut? {
        for characters in [unshifted, shifted] {
            if let key = characters?.lowercased(), let shortcut = byCharacter[key] {
                return shortcut
            }
        }
        if let unshifted, !unshifted.isEmpty, unshifted.unicodeScalars.allSatisfy(\.isASCII) {
            return nil // a Latin layout that types some other character here
        }
        return byUSKeyCode[keyCode]
    }
}
