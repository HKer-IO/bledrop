import Foundation

/// The text of the app in the user's language. The models that word a screen or a notification
/// take one, so tests run them against any language the app ships.
///
/// A key is the name of the string or plural in Android's strings.xml, so a grep finds the same
/// words on both. Keys starting `ios_` are iOS-only: iOS words those things differently.
/// Resources: Shared/Localization/<language>.lproj, Localizable.strings and .stringsdict.
protocol Words {
    func text(_ key: String, _ args: [CVarArg]) -> String

    /// The form of `key` for `n` things. `n` is not printed unless it is also among `args`.
    func count(_ key: String, _ n: Int, _ args: [CVarArg]) -> String
}

extension Words {
    func text(_ key: String, _ args: CVarArg...) -> String { text(key, args) }

    func count(_ key: String, _ n: Int, _ args: CVarArg...) -> String { count(key, n, args) }

    /// A count too large for an Int still picks the form of a large number.
    func count<N: BinaryInteger>(_ key: String, _ n: N, _ args: CVarArg...) -> String {
        count(key, Int(clamping: n), args)
    }
}

/// `Words` from the app's own resources: those of the user's language, or of one chosen.
struct BundleWords: Words {
    /// The user's language, as iOS picked it among the ones this app ships.
    static let user = BundleWords()

    private let bundle: Bundle
    private let english: Bundle?
    private let locale: Locale

    private init() {
        bundle = .main
        english = Self.lproj("en", in: .main)
        locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
    }

    /// `language` as its .lproj folder is named, such as "de" or "zh-Hant". Nil when the app does not ship it.
    init?(language: String, in main: Bundle = .main) {
        guard let bundle = Self.lproj(language, in: main) else { return nil }
        self.bundle = bundle
        english = Self.lproj("en", in: main)
        locale = Locale(identifier: language)
    }

    private static func lproj(_ language: String, in main: Bundle) -> Bundle? {
        main.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:))
    }

    func text(_ key: String, _ args: [CVarArg]) -> String {
        String(format: format(key), locale: locale, arguments: args)
    }

    /// The stringsdict takes the count after the arguments the text prints, and picks the form by
    /// the rules of `locale`. Its `%N$#@n@` must name the argument that is the count, 1 or 2: iOS
    /// picks "other" for every count when `N` is 3, whatever the count is.
    func count(_ key: String, _ n: Int, _ args: [CVarArg]) -> String {
        String(format: format(key), locale: locale, arguments: args + [n])
    }

    /// What is missing in a language is said in English, and a key missing everywhere shows itself.
    private func format(_ key: String) -> String {
        let found = bundle.localizedString(forKey: key, value: Self.missing, table: nil)
        guard found == Self.missing else { return found }
        return english?.localizedString(forKey: key, value: key, table: nil) ?? key
    }

    private static let missing = "\u{0}missing"
}
