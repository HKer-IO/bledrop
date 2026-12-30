import XCTest
import BledropShare
@testable import Sidepass

/// Port of the Android `StringsTest`, and the check that iOS says what Android says.
///
/// What a translation must keep. A string that loses a placeholder shows a prompt without the
/// sender's name or a key, and those are what the user checks before trusting a sender.
final class StringsTests: XCTestCase {
    private static let languages = ["de", "en", "es", "fr", "ja", "ko", "pt-BR", "zh-Hans", "zh-Hant"]
    private static let android = [
        "en": "values", "de": "values-de", "es": "values-es", "fr": "values-fr", "ja": "values-ja",
        "ko": "values-ko", "pt-BR": "values-pt-rBR", "zh-Hans": "values-zh-rCN", "zh-Hant": "values-zh-rTW",
    ]

    /// One language as the app ships it: its strings, and its plurals by CLDR category.
    private struct Shipped {
        let language: String
        let strings: [String: String]
        let plurals: [String: [String: String]]
        /// The format of each plural, which names the argument that picks the form.
        let pluralFormats: [String: String]

        init(_ language: String) throws {
            self.language = language
            let folder = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"), language)
            strings = try XCTUnwrap(NSDictionary(contentsOfFile: folder + "/Localizable.strings") as? [String: String], language)
            let dict = try XCTUnwrap(NSDictionary(contentsOfFile: folder + "/Localizable.stringsdict") as? [String: [String: Any]], language)
            var plurals: [String: [String: String]] = [:]
            var formats: [String: String] = [:]
            for (key, entry) in dict {
                formats[key] = entry["NSStringLocalizedFormatKey"] as? String
                let variable = entry["n"] as? [String: String] ?? [:]
                plurals[key] = variable.filter { !$0.key.hasPrefix("NSString") }
            }
            self.plurals = plurals
            pluralFormats = formats
        }
    }

    private let english = try! Shipped("en")
    private let translations = StringsTests.languages.filter { $0 != "en" }.map { try! Shipped($0) }

    private let placeholder = try! NSRegularExpression(pattern: #"%\d+\$(@|lld)"#)

    private func placeholders(_ text: String) -> [String] {
        placeholder.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .map { (text as NSString).substring(with: $0.range) }
            .sorted()
    }

    func testTheEightLanguagesShipAndTheAppOffersThem() {
        let folders = Bundle.main.paths(forResourcesOfType: "lproj", inDirectory: nil)
            .map { ($0 as NSString).lastPathComponent.replacingOccurrences(of: ".lproj", with: "") }
            .filter { $0 != "Base" }
        XCTAssertEqual(Self.languages, folders.sorted())
        let offered = Bundle.main.object(forInfoDictionaryKey: "CFBundleLocalizations") as? [String]
        XCTAssertEqual(Self.languages, offered?.sorted())
    }

    func testEveryLanguageHasEveryStringOfEnglishAndNoOther() {
        for file in translations {
            XCTAssertEqual(Set(english.strings.keys), Set(file.strings.keys), file.language)
            XCTAssertEqual(Set(english.plurals.keys), Set(file.plurals.keys), file.language)
        }
    }

    func testEveryStringKeepsThePlaceholdersOfEnglish() {
        for file in translations {
            for (key, text) in file.strings {
                XCTAssertEqual(placeholders(english.strings[key] ?? ""), placeholders(text), "\(file.language) \(key)")
            }
        }
    }

    func testEveryPluralHasTheFormOtherAndEveryFormKeepsThePlaceholdersOfEnglish() {
        let categories: Set = ["zero", "one", "two", "few", "many", "other"]
        for file in translations + [english] {
            for (key, forms) in file.plurals {
                let expected = placeholders(english.plurals[key]?["other"] ?? "")
                XCTAssertNotNil(forms["other"], "\(file.language) \(key) has no other")
                for (quantity, text) in forms {
                    XCTAssertTrue(categories.contains(quantity), "\(file.language) \(key) \(quantity)")
                    XCTAssertEqual(expected, placeholders(text), "\(file.language) \(key) \(quantity)")
                }
                // The count is argument 1 or 2: iOS takes "other" for any count named at 3 once a string comes before it.
                XCTAssertTrue(["%1$#@n@", "%2$#@n@"].contains(file.pluralFormats[key]), "\(file.language) \(key)")
            }
        }
    }

    func testNoStringHasAPercentSignOutsideAPositionalPlaceholderOrIsBlank() {
        for file in translations + [english] {
            let texts = file.strings.map { ($0.key, $0.value) }
                + file.plurals.flatMap { key, forms in forms.map { ("\(key) \($0.key)", $0.value) } }
            for (key, text) in texts {
                let bare = placeholder.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
                XCTAssertFalse(bare.contains("%"), "\(file.language) \(key)")
                XCTAssertFalse(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(file.language) \(key)")
            }
        }
    }

    /// Every string not marked iOS-only is Android's own, in every language: the phones say the same.
    func testEveryStringButTheIosOnesIsAndroidsWordForWord() throws {
        let res = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("android/app/src/main/res")
        guard FileManager.default.fileExists(atPath: res.path) else { throw XCTSkip("no Android sources at \(res.path)") }
        for file in translations + [english] {
            let android = try AndroidStrings(res.appendingPathComponent(Self.android[file.language]! + "/strings.xml"))
            let ours = file.strings.filter { !$0.key.hasPrefix("ios_") }
            XCTAssertEqual(Set(android.strings.keys), Set(ours.keys), file.language)
            for (key, text) in ours {
                XCTAssertEqual(android.strings[key], text, "\(file.language) \(key)")
            }
            XCTAssertEqual(android.plurals, file.plurals, file.language)
        }
    }

    func testEveryKeyTheCodeNamesIsAString() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: app.appendingPathComponent("Shared").path) else {
            throw XCTSkip("no sources at \(app.path)")
        }
        // Keys a view names in snake case, and the few in one word.
        let snake = try NSRegularExpression(pattern: #""([a-z][a-z0-9]*(?:_[a-z0-9]+)+)""#)
        let word = try NSRegularExpression(pattern: #"(?:text|count)\("([a-z]+)""#)
        // And the v3 ACK statuses the core reports.
        // A v3 status over TCP (`not_nearby`) and a debug bench flag (`share_anon`) too.
        let notWords: Set = [
            "known_pcs_v1", "known_pcs_v3", "last_pc_key", "last_pc_name", "nearlink_app_group_probe", "nearlink_keep_receiving", "too_large",
            "not_nearby", "share_anon", "pair_again_told",
        ]
        let known = Set(english.strings.keys).union(english.plurals.keys)
        var named = Set<String>()
        for folder in ["Shared", "Sources", "ShareExtension"] {
            let dir = app.appendingPathComponent(folder)
            for name in try FileManager.default.contentsOfDirectory(atPath: dir.path)
            where name.hasSuffix(".swift") && name != "ContentView.swift" && name != "Demo.swift" {
                let source = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
                for pattern in [snake, word] {
                    for match in pattern.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                        named.insert((source as NSString).substring(with: match.range(at: 1)))
                    }
                }
            }
        }
        XCTAssertTrue(named.count > 100, "\(named.count) keys found")
        XCTAssertEqual([], named.subtracting(known).subtracting(notWords).sorted())
    }

    func testInEveryLanguageAPromptNamesItsSenderAndTheSendersKey() {
        let files = Arrival.transfer(Arrival.Transfer(
            from: "akyl",
            items: [Arrival.Transfer.Item(name: "a.txt", size: 12)],
            source: .localNetwork("http://192.168.1.5:8080/x"),
            senderKey: "e23f7162"
        ))
        let arrivals: [Arrival] = [
            .secret(from: "akyl", length: 14, senderKey: "e23f7162"),
            files,
            .trustedLink(from: "akyl", url: "http://192.168.1.5:8080/", authority: "192.168.1.5:8080", senderKey: "e23f7162"),
        ]
        for language in Self.languages {
            let words = BundleWords(language: language)!
            for arrival in arrivals {
                let prompt = presentPrompt(words, arrival)
                XCTAssertTrue(prompt.title.contains("\"akyl\""), "\(language) \(arrival)")
                XCTAssertTrue(prompt.lines.contains { $0.contains("e23f7162") }, "\(language) \(arrival)")
            }
            XCTAssertTrue(presentPrompt(words, .text(from: "akyl", body: "hi")).title.contains("\"akyl\""), language)
            let link = Arrival.link(from: "akyl", url: "https://example.org", authority: "example.org")
            XCTAssertTrue(presentPrompt(words, link).title.contains("\"akyl\""), language)
        }
    }

    func testAPcThatSentNoNameIsCalledUnnamedInTheUsersLanguageAndANamedOneKeepsItsName() {
        let unnamed = Pc(name: pcName(""), key: FakePcs.studio)
        for language in Self.languages where language != "en" {
            let words = BundleWords(language: language)!
            func sentTo(_ pc: Pc) -> String { presentSheet(words, .sent(pc), card: ShareCard(preview: .text("hi"))).title ?? "" }
            XCTAssertFalse(sentTo(unnamed).contains(unnamed.name), language)
            XCTAssertTrue(sentTo(Pc(name: "Studio-PC", key: FakePcs.studio)).contains("Studio-PC"), language)
        }
        XCTAssertEqual("An Unbenanntes Gerät gesendet", presentSheet(BundleWords(language: "de")!, .sent(unnamed), card: ShareCard(preview: .text("hi"))).title)
    }

    func testEveryScreenInEveryLanguageIsFilledIn() {
        let studio = Pc(name: "Studio-PC", key: FakePcs.studio)
        let states: [ShareUiState] = [
            .looking,
            .countdown(pc: studio, window: 3, restarts: 0),
            .pick(rows: [PcRow(pc: studio, mark: .lastUsed, bars: 3), PcRow(pc: studio, mark: .differentKey, bars: 1)], chosen: studio.key, stillLooking: true),
            .sending(studio), .offered(studio), .sent(studio), .noPcNearby,
            .failed(.couldNotSend(studio)), .failed(.couldNotSend(nil)), .failed(.notFetched(studio)),
            .failed(.keyChanged(chosen: studio, now: FakePcs.studioReinstalled)),
            .failed(.needsUpdate(studio)), .failed(.pairFirst(studio)), .failed(.pairingOff(studio)),
        ] + allRadioProblems.map { .blocked($0) } + allTextProblems.map { .failed(.unsendable($0)) }
            + allFileProblems.map { .failed(.cannotOffer($0)) }
        let previews: [SharePreview] = [.text("hi"), .secret(chars: 3), .files(names: ["a.jpg", "b.jpg"], bytes: 2048)]
        for language in Self.languages {
            let words = BundleWords(language: language)!
            var said = states.flatMap { state in
                previews.map { presentSheet(words, state, card: ShareCard(preview: $0, flips: true), reader: true).words }
            }
            said += [ReceiveMode.on, .needsPermission, .needsNotifications].map {
                "\(presentReceive(words, $0, name: "Pixel 8", key: "54d0d493"))"
            }
            said += [sendNote(words, .many(2), pc: "Studio-PC", sent: 5, total: 10), sendNote(words, .one("a.jpg"), pc: nil, sent: nil, total: 10, preparing: 3)]
                .map { $0.title + "\n" + $0.text }
            for text in said {
                XCTAssertFalse(text.contains("%") || text.contains("#@"), "\(language): \(text)")
                XCTAssertFalse(text.split(separator: "\n").contains { $0.range(of: #"^[a-z]+(_[a-z0-9]+)+$"#, options: .regularExpression) != nil }, "\(language): \(text)")
            }
        }
    }

    /// Android's plural rules are CLDR's, and so are iOS's: French and Portuguese count 0 as one, Japanese has one form.
    func testPluralsFollowTheRulesOfTheLanguage() {
        let en = BundleWords(language: "en")!, fr = BundleWords(language: "fr")!, de = BundleWords(language: "de")!
        let ja = BundleWords(language: "ja")!
        XCTAssertEqual("0 files", en.count("files_count", 0, 0))
        XCTAssertEqual("1 file", en.count("files_count", 1, 1))
        XCTAssertEqual("0 fichier", fr.count("files_count", 0, 0))
        XCTAssertEqual("2 fichiers", fr.count("files_count", 2, 2))
        XCTAssertEqual("1 Datei, 2.0 KB", de.count("files_count_size", 1, 1, bytes(2048)))
        XCTAssertEqual("5 Dateien, 2.0 KB", de.count("files_count_size", 5, 5, bytes(2048)))
        XCTAssertEqual(ja.count("files_count", 1, 1), "1 個のファイル")
        // The count that picks the form need not be the first number printed.
        XCTAssertEqual("Cut short: 302 characters, 1 line in all", en.count("cut_short", 1, 302, 1))
        XCTAssertEqual("Studio-PC did not take 2 files", en.count("pc_refused_files", 2, 2, "Studio-PC"))
        // A string among the arguments must not change the form.
        XCTAssertEqual("Studio-PC did not take 1 file", en.count("pc_refused_files", 1, 1, "Studio-PC"))
        XCTAssertEqual("Sent 1 file to Studio-PC", en.count("sent_files_to", 1, 1, "Studio-PC"))
        XCTAssertEqual("Sending to Studio-PC. Sends in 1 second", en.count("countdown_spoken", 1, "Studio-PC", 1))
    }

    func testTheUsersWordsAreTheAppsOwn() {
        XCTAssertFalse(BundleWords.user.text("cancel").isEmpty)
        XCTAssertNotEqual("cancel", BundleWords.user.text("cancel"))
        XCTAssertNil(BundleWords(language: "xx"))
    }
}

/// One Android strings.xml as the phone shows it: white space collapsed, escapes undone, and
/// placeholders in the form iOS writes them. Strings marked translatable="false" are left out.
private final class AndroidStrings: NSObject, XMLParserDelegate {
    private(set) var strings: [String: String] = [:]
    private(set) var plurals: [String: [String: String]] = [:]
    private var name: String?
    private var plural: String?
    private var quantity: String?
    private var skip = false
    private var text = ""

    init(_ url: URL) throws {
        super.init()
        let parser = try XCTUnwrap(XMLParser(contentsOf: url))
        parser.delegate = self
        XCTAssertTrue(parser.parse(), "\(url.path): \(String(describing: parser.parserError))")
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        text = ""
        switch element {
        case "string":
            name = attributes["name"]
            skip = attributes["translatable"] == "false"
        case "plurals": plural = attributes["name"]
        case "item": quantity = attributes["quantity"]
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        switch element {
        case "string":
            if let name, !skip { strings[name] = Self.shown(text) }
            name = nil
        case "item":
            if let plural, let quantity { plurals[plural, default: [:]][quantity] = Self.shown(text) }
        case "plurals": plural = nil
        default: break
        }
    }

    private static func shown(_ raw: String) -> String {
        var collapsed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        var out = ""
        var escaped = false
        for c in collapsed {
            if escaped {
                out.append(c == "n" ? "\n" : c == "t" ? "\t" : c)
                escaped = false
            } else if c == "\\" {
                escaped = true
            } else {
                out.append(c)
            }
        }
        collapsed = out.replacingOccurrences(of: #"%(\d+)\$s"#, with: "%$1\\$@", options: .regularExpression)
        return collapsed.replacingOccurrences(of: #"%(\d+)\$d"#, with: "%$1\\$lld", options: .regularExpression)
    }
}
