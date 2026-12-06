import XCTest
@testable import glance

/// Guards the String Catalogs: every key is translated into every shipped
/// language without dropping or scrambling format arguments, and the build
/// compiles the translations into the app bundle.
final class LocalizationTests: XCTestCase {
    static let languages = ["de", "es", "fr", "ja", "pt-BR", "zh-Hans"]
    /// CLDR gives these languages a single plural form ("other").
    static let otherOnlyPlurals: Set<String> = ["ja", "zh-Hans"]

    private static let sourceDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("glance")

    private func strings(inCatalog name: String) throws -> [String: [String: Any]] {
        let data = try Data(contentsOf: Self.sourceDirectory.appendingPathComponent(name))
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(catalog["sourceLanguage"] as? String, "en")
        return try XCTUnwrap(catalog["strings"] as? [String: [String: Any]])
    }

    /// The format arguments in `text` as sorted "position:type" pairs, so
    /// `%@ … %lld` matches `%2$lld … %1$@` but not `%lld … %@`.
    static func formatArguments(_ text: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: #"%(?:(\d+)\$)?(lld|ld|d|@)"#)
        let text = text.replacingOccurrences(of: "%%", with: "")
        var position = 0
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            position += 1
            let explicit = Range(match.range(at: 1), in: text).flatMap { Int(text[$0]) }
            let type = Range(match.range(at: 2), in: text).map { String(text[$0]) } ?? ""
            return "\(explicit ?? position):\(type)"
        }.sorted()
    }

    /// (variant, state, value) for each string unit in one localization;
    /// variant is "" for a plain string or an App Shortcut phrase, or the
    /// plural category.
    private func units(_ localization: [String: Any]) -> [(variant: String, state: String?, value: String?)] {
        if let unit = localization["stringUnit"] as? [String: Any] {
            return [("", unit["state"] as? String, unit["value"] as? String)]
        }
        if let set = localization["stringSet"] as? [String: Any] {
            let values = set["values"] as? [String] ?? []
            return values.isEmpty ? [("", nil, nil)] : values.map { ("", set["state"] as? String, $0) }
        }
        let plural = (localization["variations"] as? [String: Any])?["plural"] as? [String: [String: Any]] ?? [:]
        return plural.map { category, variant in
            let unit = variant["stringUnit"] as? [String: Any]
            return (category, unit?["state"] as? String, unit?["value"] as? String)
        }
    }

    private func checkCatalog(_ name: String) throws {
        let strings = try strings(inCatalog: name)
        XCTAssertFalse(strings.isEmpty, "\(name) has no strings")
        var problems: [String] = []

        for (key, entry) in strings where entry["shouldTranslate"] as? Bool != false {
            let localizations = entry["localizations"] as? [String: [String: Any]] ?? [:]
            // The English text is the key unless the catalog gives it a value
            // (Info.plist keys, plural variants).
            let english = localizations["en"].map(units)?.first { $0.variant == "" || $0.variant == "other" }?.value ?? key
            let expected = Self.formatArguments(english)

            for language in Self.languages {
                guard let localization = localizations[language] else {
                    problems.append("\(language) missing: \(key)")
                    continue
                }
                let found = units(localization)
                if localization["variations"] != nil {
                    let required: Set = Self.otherOnlyPlurals.contains(language) ? ["other"] : ["one", "other"]
                    let missing = required.subtracting(found.map(\.variant))
                    if !missing.isEmpty { problems.append("\(language) lacks plural \(missing.sorted()): \(key)") }
                }
                for unit in found {
                    guard unit.state == "translated", let value = unit.value, !value.isEmpty else {
                        problems.append("\(language) not translated: \(key)")
                        continue
                    }
                    if Self.formatArguments(value) != expected {
                        problems.append("\(language) format arguments differ: \(key) → \(value)")
                    }
                }
            }
        }
        XCTAssert(problems.isEmpty, "\(name): \(problems.count) problem(s):\n" + problems.sorted().prefix(25).joined(separator: "\n"))
    }

    func testLocalizableCatalogIsCompleteInEveryLanguage() throws {
        try checkCatalog("Localizable.xcstrings")
    }

    func testInfoPlistCatalogIsCompleteInEveryLanguage() throws {
        try checkCatalog("InfoPlist.xcstrings")
    }

    func testAppShortcutPhrasesAreCompleteInEveryLanguage() throws {
        try checkCatalog("AppShortcuts.xcstrings")
        // Siri only accepts phrases that name the app.
        for (key, entry) in try strings(inCatalog: "AppShortcuts.xcstrings") {
            let localizations = entry["localizations"] as? [String: [String: Any]] ?? [:]
            for language in Self.languages {
                for unit in units(localizations[language] ?? [:]) {
                    XCTAssert(unit.value?.contains("${applicationName}") == true, "\(language): \(key) → \(unit.value ?? "nil")")
                }
            }
        }
    }

    func testFormatArgumentComparison() {
        XCTAssertEqual(Self.formatArguments("%@ of %lld"), Self.formatArguments("%2$lld sur %1$@"))
        XCTAssertNotEqual(Self.formatArguments("%@ of %lld"), Self.formatArguments("%lld sur %@"))
        XCTAssertNotEqual(Self.formatArguments("Break in %@"), Self.formatArguments("Pause"))
        XCTAssertEqual(Self.formatArguments("100%% done"), [])
    }

    /// The build compiles both catalogs into each language's .lproj.
    func testAppBundleShipsEveryLanguage() throws {
        let catalog = try strings(inCatalog: "Localizable.xcstrings")
        let key = "Quit Glance"
        let localizations = try XCTUnwrap(catalog[key]?["localizations"] as? [String: [String: Any]])
        for language in Self.languages {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"), "\(language).lproj not in the app bundle")
            let bundle = try XCTUnwrap(Bundle(path: path))
            let expected = try XCTUnwrap(units(try XCTUnwrap(localizations[language])).first?.value)
            XCTAssertEqual(bundle.localizedString(forKey: key, value: nil, table: nil), expected, language)
            XCTAssertNotNil(bundle.path(forResource: "InfoPlist", ofType: "strings"), "\(language) InfoPlist.strings")
        }
    }

    func testEnglishPluralVariations() throws {
        let path = try XCTUnwrap(Bundle.main.path(forResource: "en", ofType: "lproj"))
        let format = try XCTUnwrap(Bundle(path: path)).localizedString(forKey: "%lld breaks skipped in a row", value: nil, table: nil)
        let english = Locale(identifier: "en")
        XCTAssertEqual(String(format: format, locale: english, 1), "1 break skipped in a row")
        XCTAssertEqual(String(format: format, locale: english, 2), "2 breaks skipped in a row")
    }

    /// project.yml pins the test scheme to English so tests that compare
    /// against English UI text pass on Macs set to any language.
    func testTestsRunInEnglish() {
        XCTAssertEqual(Bundle.main.preferredLocalizations.first, "en")
        XCTAssertEqual(String(localized: "Calendar Event"), "Calendar Event")
    }
}
