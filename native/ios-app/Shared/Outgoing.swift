import Foundation
import BledropShare

/// Room for the file list in the setup message, whose envelope holds 16384 bytes with the
/// keys and the signature. Counted as each name's UTF-8 bytes plus `itemOverhead`.
let itemsBudget = 8000
let itemOverhead = 64

/// File names a receiver will take: one path component each, nothing that hides or reorders
/// text, and no two alike. Receivers refuse a whole transfer over one bad or repeated name,
/// so the sender repairs names instead of passing on whatever the sharing app called them.
func sendableNames(_ names: [String?]) -> [String] {
    var taken = Set<String>()
    return names.map { raw in
        // Scalar by scalar, as receivers check them: "\r\n" is one Character of two controls.
        var scalars = String.UnicodeScalarView()
        for u in visible(raw ?? "").unicodeScalars {
            scalars.append(u == "/" || u == "\\" || u.value < 0x20 || u.value == 0x7F ? "_" : u)
        }
        var kept = String(scalars)
        kept = kept.replacingOccurrences(of: "..", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        kept = utf16Prefix(kept, 120)
        // "." alone (". " trimmed) names no file: receivers refuse it, and with it the whole offer.
        let name = kept.isEmpty || kept == "." ? "file" : kept
        var unique = name
        var n = 2
        while !taken.insert(unique.lowercased()).inserted {
            if let dot = name.lastIndex(of: "."), dot != name.startIndex {
                unique = "\(name[..<dot]) (\(n))\(name[dot...])"
            } else {
                unique = "\(name) (\(n))"
            }
            n += 1
        }
        return unique
    }
}

/// At most `units` UTF-16 units, as Android's `take` counts, never half of a surrogate pair.
func utf16Prefix(_ text: String, _ units: Int) -> String {
    var kept = String.UnicodeScalarView()
    var used = 0
    for u in text.unicodeScalars {
        used += u.utf16.count
        if used > units { break }
        kept.append(u)
    }
    return String(kept)
}

/// What stops files with these names before any is read. Size never does.
func sendProblem(_ names: [String]) -> FileProblem? {
    if names.isEmpty { return .empty }
    if names.reduce(0, { $0 + $1.utf8.count + itemOverhead }) > itemsBudget { return .tooMany }
    return nil
}

/// What a tap on Paste does with what was copied.
enum Paste: Equatable, CustomStringConvertible {
    /// `sensitive`: the app it was copied from marked it concealed. What was copied never prints.
    case copied(text: String, sensitive: Bool)
    /// Nothing to send. The home offers a field to type it instead.
    case empty

    var description: String {
        switch self {
        case .copied(_, let sensitive): return "Paste.copied(sensitive: \(sensitive))"
        case .empty: return "Paste.empty"
        }
    }
}

/// Far past what any envelope takes, so the sheet still says "too long", and small enough
/// that a copied book does not sit in memory twice.
let pasteMost = 20_000

func paste(_ copied: String?, sensitive: Bool) -> Paste {
    guard let copied, !copied.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .empty }
    // Cut in UTF-16 units as Android does, never inside a surrogate pair.
    let units = Array(copied.utf16.prefix(pasteMost))
    var end = units.count
    if end > 0, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
    return .copied(text: String(decoding: units[..<end], as: UTF16.self), sensitive: sensitive)
}
