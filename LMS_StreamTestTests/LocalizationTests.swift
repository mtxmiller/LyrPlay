import Foundation
import Testing

/// Reads the catalogs and the app's Swift sources (the simulator sees the Mac's files).
struct LocalizationTests {
    private static let languages = ["de", "fr", "it", "nl"]
    private static let appFolder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("LMS_StreamTest")

    private static func catalog(_ name: String) throws -> [String: [String: Any]] {
        let data = try Data(contentsOf: appFolder.appendingPathComponent("\(name).xcstrings"))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try #require(json["strings"] as? [String: [String: Any]])
    }

    /// The text of a language, or every plural form of it. Empty when one is missing or unfinished.
    private static func texts(_ entry: [String: Any], _ language: String) -> [String] {
        guard let localization = (entry["localizations"] as? [String: [String: Any]])?[language] else { return [] }
        let units: [[String: Any]]
        if let plural = (localization["variations"] as? [String: Any])?["plural"] as? [String: [String: Any]] {
            guard plural["other"] != nil, plural["one"] != nil else { return [] }
            units = plural.values.compactMap { $0["stringUnit"] as? [String: Any] }
        } else {
            units = [localization["stringUnit"] as? [String: Any] ?? [:]]
        }
        let done = units.filter { $0["state"] as? String == "translated" }.compactMap { $0["value"] as? String }
        guard done.count == units.count,
              done.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return [] }
        return done
    }

    /// The capture groups of every match.
    private static func matches(_ pattern: String, _ text: String) -> [[String?]] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (1..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
        }
    }

    /// Argument number and type of each placeholder: "%lld of %@" and "%2$@ %1$lld" both give ["1lld", "2@"].
    private static func placeholders(_ text: String) -> [String] {
        matches(#"%(?:(\d+)\$)?(lld|@|d|f|lf|ld|s)"#, text).enumerated()
            .map { "\($1[0] ?? String($0 + 1))\($1[1] ?? "")" }
            .sorted()
    }

    @Test func everyTextHasAllFourLanguages() throws {
        for (name, minimum) in [("Localizable", 400), ("InfoPlist", 2)] {
            let strings = try Self.catalog(name)
            #expect(strings.count >= minimum)
            for (key, entry) in strings where entry["shouldTranslate"] as? Bool != false {
                let english = Self.texts(entry, "en").first ?? key
                for language in Self.languages {
                    let texts = Self.texts(entry, language)
                    #expect(!texts.isEmpty, "\(name): no finished \(language) for “\(key)”")
                    for text in texts {
                        #expect(Self.placeholders(text) == Self.placeholders(english), "\(name) \(language): “\(text)”")
                    }
                }
            }
        }
    }

    /// Finds a literal that starts an argument of a SwiftUI text call, `String(localized:)` or a
    /// CarPlay title. A text that reaches the screen through a String variable is not found.
    @Test func everyTextInTheSourcesIsInTheCatalog() throws {
        // The type of an interpolated value is not visible here, so any placeholder matches any other.
        let known = Set(try Self.catalog("Localizable").keys.map { 
            $0.replacingOccurrences(of: "%(?:lld|@)", with: "%?", options: .regularExpression)
        })
        let literal = #""((?:[^"\\]|\\.)*)""#
        let calls = [
            "Text", "Button", "Label", "Toggle", "Picker", "TextField", "SecureField", "Section", "Link", "ProgressView",
            "NavigationLink", "DisclosureGroup", "LabeledContent", "navigationTitle", "alert", "confirmationDialog",
            "accessibilityLabel", "accessibilityHint", "accessibilityValue",
        ].joined(separator: "|")
        let swiftUI = #"\b(?:String\(\s*localized:|(?:"# + calls + #")\()\s*(?:[^"\n()]*\?\s*)?"# + literal + #"(?:\s*:\s*"# + literal + ")?"
        let carPlay = #"\b(?:title|text|detailText|header|titleVariants|emptyViewTitleVariants|emptyViewSubtitleVariants):\s*\[?"# + literal

        var found = 0
        for name in try FileManager.default.contentsOfDirectory(atPath: Self.appFolder.path) where name.hasSuffix(".swift") {
            var source = try String(contentsOf: Self.appFolder.appendingPathComponent(name), encoding: .utf8)
                .replacingOccurrences(of: #"(?m)^\s*//.*$"#, with: "", options: .regularExpression)
            // Unused functions, still in English.
            for unused in ["buildHomeTemplate", "buildPlaylistImageRow"] {
                source = source.replacingOccurrences(
                    of: #"(?s)    private func "# + unused + #"\(.*?\n    \}\n"#, with: "", options: .regularExpression)
            }
            func texts(_ pattern: String) -> [String] {
                Self.matches(pattern, source).joined().compactMap { $0 }.map(Self.key)
                    .filter { $0.replacingOccurrences(of: "%?", with: "").contains(where: \.isLetter) }
            }
            for text in texts(swiftUI) {
                found += 1
                #expect(known.contains(text), "\(name): “\(text)” is not in the catalog")
            }
            if name == "CarPlaySceneDelegate.swift" {
                for text in texts(carPlay) {
                    #expect(text == "LyrPlay", "\(name): “\(text)” is not localized")
                }
            }
        }
        #expect(found > 300)
    }

    /// The catalog key of a literal's source text, with "%?" for each interpolation.
    private static func key(_ literal: String) -> String {
        var key = ""
        var rest = Substring(literal)
        while let character = rest.popFirst() {
            guard character == "\\", let escaped = rest.popFirst() else { key.append(character); continue }
            switch escaped {
            case "n": key.append("\n")
            case "(":
                var depth = 1
                while depth > 0, let next = rest.popFirst() { depth += next == "(" ? 1 : next == ")" ? -1 : 0 }
                key += "%?"
            default: key.append(escaped)
            }
        }
        return key
    }
}
