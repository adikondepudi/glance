import XCTest
@testable import glance

/// `GlobalShortcut.match` is fed the characters a key types in the current
/// layout; these cases stand in for real layouts so the test doesn't depend
/// on the machine's input source.
final class GlobalShortcutTests: XCTestCase {

    func testUSLayoutMatchesLettersAndDigits() {
        XCTAssertEqual(GlobalShortcut.match(unshifted: "b", shifted: "B", keyCode: 11), .startBreak)
        XCTAssertEqual(GlobalShortcut.match(unshifted: "l", shifted: "L", keyCode: 37), .startLongBreak)
        XCTAssertEqual(GlobalShortcut.match(unshifted: "p", shifted: "P", keyCode: 35), .togglePause)
        XCTAssertEqual(GlobalShortcut.match(unshifted: "1", shifted: "!", keyCode: 18), .postponeOneMinute)
        XCTAssertEqual(GlobalShortcut.match(unshifted: "5", shifted: "%", keyCode: 23), .postponeFiveMinutes)
        XCTAssertNil(GlobalShortcut.match(unshifted: "k", shifted: "K", keyCode: 40))
    }

    /// On Dvorak the US "B" position types "x", and "b" sits on the US "N" key.
    func testDvorakFollowsThePrintedLetterNotTheKeyPosition() {
        XCTAssertNil(GlobalShortcut.match(unshifted: "x", shifted: "X", keyCode: 11), "⌘⇧X on Dvorak must not start a break")
        XCTAssertEqual(GlobalShortcut.match(unshifted: "b", shifted: "B", keyCode: 45), .startBreak)
        XCTAssertEqual(GlobalShortcut.match(unshifted: "p", shifted: "P", keyCode: 15), .togglePause)
    }

    /// AZERTY's top row types "&", "(" unshifted; the digits are shifted.
    func testAZERTYDigitsComeFromTheShiftedCharacter() {
        XCTAssertEqual(GlobalShortcut.match(unshifted: "&", shifted: "1", keyCode: 18), .postponeOneMinute)
        XCTAssertEqual(GlobalShortcut.match(unshifted: "(", shifted: "5", keyCode: 23), .postponeFiveMinutes)
    }

    /// With no Latin character to go on, keep the US key positions.
    func testNonLatinLayoutFallsBackToUSKeyPositions() {
        XCTAssertEqual(GlobalShortcut.match(unshifted: "и", shifted: "И", keyCode: 11), .startBreak)
        XCTAssertEqual(GlobalShortcut.match(unshifted: "з", shifted: "З", keyCode: 35), .togglePause)
        XCTAssertNil(GlobalShortcut.match(unshifted: "л", shifted: "Л", keyCode: 40))
        XCTAssertEqual(GlobalShortcut.match(unshifted: nil, shifted: nil, keyCode: 37), .startLongBreak)
    }
}
