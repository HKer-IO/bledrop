package org.bledrop.share

import org.bledrop.urlAuthority

/** What copied or shared text is taken for. It holds none of the text. */
enum class TextKind { Link, Text, Secret }

/**
 * What the sheet takes [text] for before the user says otherwise. The first row that fits wins:
 *
 *   flagged sensitive by the app it came from                         -> Secret
 *   a URL                                                             -> Link
 *   one token, all digits, 4 to 10 of them                            -> Secret
 *   an email address                                                  -> Text
 *   one token of 8 or more that mixes two of lower case, upper case,
 *   digits and symbols                                                -> Secret
 *   anything else                                                     -> Text
 *
 * A token is the text without the white space around it, when none is left inside. A token of
 * letters alone counts as mixed only with a capital after its first letter, so a capitalised
 * word is text. A wrong guess toward Secret only hides the preview, and a wrong guess toward
 * Text shows a secret on the PC, so the Secret rows are otherwise wide. They apply only to
 * text the secret envelope takes. Flagged text is a secret even when the envelope refuses it, because the share is then
 * refused and never sent as text.
 */
fun guessKind(text: CharSequence?, flaggedSensitive: Boolean): TextKind {
    val body = sharedBody(text)
    return when {
        flaggedSensitive -> TextKind.Secret
        urlAuthority(body) != null -> TextKind.Link
        looksSecret(body) && ShareSecret.parse(text, from = "") is ShareSecret.Parsed.Ok -> TextKind.Secret
        else -> TextKind.Text
    }
}

private fun looksSecret(token: String): Boolean {
    if (token.isEmpty() || token.any { it.isWhitespace() }) return false
    if (token.all { it in '0'..'9' }) return token.length in 4..10
    if (isEmail(token)) return false
    if (token.all { it.isLetter() } && token.drop(1).none { it.isUpperCase() }) return false
    val classes = listOf<(Char) -> Boolean>(
        { it.isLowerCase() },
        { it.isUpperCase() },
        { it.isDigit() },
        { !it.isLetterOrDigit() },
    )
    return token.codePointCount(0, token.length) >= 8 && classes.count { token.any(it) } >= 2
}

/** One @ with a dot somewhere after it, and beside letters and digits only the symbols an address is made of. */
private fun isEmail(token: String): Boolean {
    val name = token.substringBefore('@')
    val domain = token.substringAfter('@', "")
    return name.isNotEmpty() && '.' in domain && '@' !in domain &&
        domain.split('.').none { it.isEmpty() } &&
        (name + domain).all { it.isLetterOrDigit() || it in "._+-" }
}
