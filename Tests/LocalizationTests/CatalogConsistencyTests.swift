import Foundation
import Testing

/// Every string the code asks for is in that target's catalog, translated into both languages, with
/// the same placeholders, and the catalogs hold nothing the code no longer uses.
@Suite(.timeLimit(.minutes(1))) struct CatalogConsistencyTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static let targets: [(source: String, catalog: String)] = [
        ("Sources/DesignSystem", "Sources/DesignSystem/Resources"),
        ("Sources/FeatureHosts", "Sources/FeatureHosts/Resources"),
        ("Sources/FeatureKeys", "Sources/FeatureKeys/Resources"),
        ("Sources/FeatureWorkspace", "Sources/FeatureWorkspace/Resources"),
        ("Sources/FeatureTerminal", "Sources/FeatureTerminal/Resources"),
        ("Sources/FeatureFiles", "Sources/FeatureFiles/Resources"),
        ("Sources/FeatureNotifications", "Sources/FeatureNotifications/Resources"),
        ("Sources/AppComposition", "Sources/AppComposition/Resources"),
        ("Apps/NyaMac", "Apps/NyaMac"),
    ]

    private func usedKeys(in directory: String) throws -> Set<String> {
        let base = Self.root.appendingPathComponent(directory)
        var keys = Set<String>()
        let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)
        let call = try Regex(#"L10n\.text\("((?:[^"\\]|\\\([^)]*\))*)"\)"#)
        let interpolation = try Regex(#"\\\([^)]*\)"#)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            for match in text.matches(of: call) {
                let raw = String(text[match.range]).dropFirst("L10n.text(\"".count).dropLast(2)
                keys.insert(String(raw).replacing(interpolation, with: "%@"))
            }
        }
        return keys
    }

    private func catalog(at directory: String) throws -> [String: [String: String]] {
        let url = Self.root.appendingPathComponent(directory).appendingPathComponent("Localizable.xcstrings")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let strings = object?["strings"] as? [String: [String: Any]] ?? [:]
        return strings.mapValues { entry in
            let localizations = entry["localizations"] as? [String: [String: [String: String]]] ?? [:]
            return localizations.compactMapValues { $0["stringUnit"]?["value"] }
        }
    }

    @Test(arguments: targets.map(\.source).indices)
    func codeAndCatalogAgree(index: Int) throws {
        let target = Self.targets[index]
        let used = try usedKeys(in: target.source)
        let table = try catalog(at: target.catalog)
        #expect(used.subtracting(table.keys).sorted() == [], "missing from \(target.catalog)")
        #expect(Set(table.keys).subtracting(used).sorted() == [], "unused in \(target.catalog)")
    }

    @Test(arguments: targets.map(\.catalog))
    func everyStringIsTranslatedWithMatchingPlaceholders(directory: String) throws {
        for (key, values) in try catalog(at: directory) {
            let english = try #require(values["en"], "\(key) has no English")
            let chinese = try #require(values["zh-Hans"], "\(key) has no Chinese")
            #expect(!chinese.isEmpty)
            let placeholders = try Regex(#"%(\d\$)?@"#)
            #expect(english.matches(of: placeholders).count == key.matches(of: placeholders).count, "\(key)")
            #expect(chinese.matches(of: placeholders).count == key.matches(of: placeholders).count, "\(key)")
        }
    }
}
