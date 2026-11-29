import Foundation

enum AppLanguage: String, CaseIterable {
    case chinese = "zh-Hans"
    case english = "en"

    static let preference = "desktopLanguage"
    static var current: Self { UserDefaults.standard.string(forKey: preference).flatMap(Self.init(rawValue:)) ?? .chinese }
    var locale: Locale { Locale(identifier: rawValue) }
    var webCode: String { self == .chinese ? "zh-CN" : "en" }
}

func L(_ key: String) -> String {
    guard AppLanguage.current == .english,
          key.unicodeScalars.contains(where: { (0x3400...0x9FFF).contains($0.value) }) else { return key }
    return EnglishStrings.translate(key)
}

func formatBytes(_ bytes: Int64) -> String {
    bytes.formatted(.byteCount(style: .file).locale(AppLanguage.current.locale))
}

private enum EnglishStrings {
    private static let bundle: Bundle? = Bundle.main.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:))
    private static let diagnostics: [(NSRegularExpression, String)] = {
        guard let url = bundle?.url(forResource: "Localizable", withExtension: "strings"),
              let data = try? Data(contentsOf: url),
              let strings = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: String] else { return [] }
        return strings.keys.filter { $0.contains("%@") && !$0.contains("%lld") }
            .sorted { $0.count > $1.count }.compactMap { key in
                let escaped = key.components(separatedBy: "%@").map(NSRegularExpression.escapedPattern(for:))
                guard let format = strings[key],
                      let pattern = try? NSRegularExpression(pattern: "\\A" + escaped.joined(separator: "(.*?)") + "\\z",
                                                             options: .dotMatchesLineSeparators) else { return nil }
                return (pattern, format)
            }
    }()

    static func translate(_ key: String) -> String {
        let translated = bundle?.localizedString(forKey: key, value: key, table: nil) ?? key
        if translated != key { return translated }
        let range = NSRange(key.startIndex..<key.endIndex, in: key)
        for (pattern, format) in diagnostics {
            guard let match = pattern.firstMatch(in: key, range: range) else { continue }
            let captures = (1..<match.numberOfRanges).map {
                Range(match.range(at: $0), in: key).map { L(String(key[$0])) } ?? ""
            }
            return String(format: format, arguments: captures)
        }
        return key
    }
}
