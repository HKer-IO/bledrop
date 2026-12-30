import BledropProtocol

/// What copied or shared text is taken for. It holds none of the text.
public enum TextKind: Equatable, Sendable {
    case link
    case text
    case secret
}

/// What the sheet takes `text` for before the user says otherwise. The first row that fits wins:
///
///     flagged sensitive by the app it came from                         -> secret
///     a URL                                                             -> link
///     one token, all digits, 4 to 10 of them                            -> secret
///     an email address                                                  -> text
///     one token of 8 or more that mixes two of lower case, upper case,
///     digits and symbols                                                -> secret
///     anything else                                                     -> text
///
/// A token is the text without the white space around it, when none is left inside. A token of
/// letters alone counts as mixed only with a capital after its first letter, so a capitalised
/// word is text. A wrong guess toward secret only hides the preview, and a wrong guess toward
/// text shows a secret on the PC, so the secret rows are otherwise wide. They apply only to
/// text the secret envelope takes. Flagged text is a secret even when the envelope refuses it,
/// because the share is then refused and never sent as text.
///
/// The character classes are the Android app's, which judges UTF-16 units one at a time: half
/// of a surrogate pair is neither letter nor digit, so it counts as a symbol. The 8 is counted
/// in code points. Both apps then guess the same for the same text.
public func guessKind(_ text: String?, flaggedSensitive: Bool) -> TextKind {
    let body = sharedBody(text)
    if flaggedSensitive { return .secret }
    if urlAuthority(body) != nil { return .link }
    if looksSecret(body), case .success = ShareSecret.parse(text, from: "") { return .secret }
    return .text
}

private func looksSecret(_ token: String) -> Bool {
    let units = Array(token.utf16)
    if units.isEmpty || units.contains(where: { isWhitespace(unit: $0) }) { return false }
    if units.allSatisfy({ (0x30...0x39).contains($0) }) { return (4...10).contains(units.count) }
    if isEmail(token) { return false }
    if units.allSatisfy(isLetter), !units.dropFirst().contains(where: isUpperCase) { return false }
    let classes: [(UInt16) -> Bool] = [isLowerCase, isUpperCase, isDigit, { !isLetterOrDigit($0) }]
    return token.unicodeScalars.count >= 8 && classes.filter { units.contains(where: $0) }.count >= 2
}

/// One @ with a dot somewhere after it, and beside letters and digits only the symbols an address is made of.
private func isEmail(_ token: String) -> Bool {
    guard let at = token.firstIndex(of: "@") else { return false }
    let name = token[..<at]
    let domain = token[token.index(after: at)...]
    return !name.isEmpty && domain.contains(".") && !domain.contains("@") &&
        !domain.split(separator: ".", omittingEmptySubsequences: false).contains(where: \.isEmpty) &&
        (name + domain).utf16.allSatisfy { isLetterOrDigit($0) || "._+-".utf16.contains($0) }
}

// Kotlin's Char predicates: one UTF-16 unit, so a surrogate half matches none of them.

private func scalar(_ unit: UInt16) -> Unicode.Scalar? {
    Unicode.Scalar(unit)
}

private func isWhitespace(unit: UInt16) -> Bool {
    scalar(unit).map(isWhitespace) ?? false
}

private func isLetter(_ unit: UInt16) -> Bool {
    switch scalar(unit)?.properties.generalCategory {
    case .uppercaseLetter?, .lowercaseLetter?, .titlecaseLetter?, .modifierLetter?, .otherLetter?: return true
    default: return false
    }
}

private func isUpperCase(_ unit: UInt16) -> Bool {
    scalar(unit)?.properties.isUppercase ?? false
}

private func isLowerCase(_ unit: UInt16) -> Bool {
    scalar(unit)?.properties.isLowercase ?? false
}

private func isDigit(_ unit: UInt16) -> Bool {
    scalar(unit)?.properties.generalCategory == .decimalNumber
}

private func isLetterOrDigit(_ unit: UInt16) -> Bool {
    isLetter(unit) || isDigit(unit)
}
