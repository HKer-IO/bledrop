package org.bledrop

import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction

internal fun plaintext(message: Message): ByteArray {
    val type = quote(message.payload.type)
    val json = "{\"from\":${quote(message.from)},\"type\":$type,$type:${quote(message.payload.body)}}"
    return json.toByteArray(Charsets.UTF_8)
}

internal fun quote(s: String) = buildString {
    append('"')
    for (c in s) {
        when (c) {
            '"' -> append("\\\"")
            '\\' -> append("\\\\")
            '\n' -> append("\\n")
            '\r' -> append("\\r")
            '\t' -> append("\\t")
            else -> append(c)
        }
    }
    append('"')
}

internal class JsonException : Exception()

private const val MAX_DEPTH = 64

/**
 * Reads a plaintext as one RFC 8259 object. Rejects invalid UTF-8, a byte order mark,
 * trailing commas, unpaired surrogate escapes, and repeated member names.
 */
internal fun readJsonObject(bytes: ByteArray): Map<String, Any?> {
    val text = Charsets.UTF_8.newDecoder()
        .onMalformedInput(CodingErrorAction.REPORT)
        .onUnmappableCharacter(CodingErrorAction.REPORT)
        .decode(ByteBuffer.wrap(bytes))
        .toString()
    val reader = JsonReader(text)
    val members = reader.obj()
    reader.skipSpace()
    if (reader.i != text.length) throw JsonException()
    return members
}

private class JsonReader(val s: String) {
    var i = 0
    var depth = 0

    fun skipSpace() {
        while (i < s.length && s[i] in " \t\n\r") i++
    }

    fun eat(c: Char): Boolean {
        if (i >= s.length || s[i] != c) return false
        i++
        return true
    }

    fun take(c: Char): Boolean {
        skipSpace()
        return eat(c)
    }

    fun expect(c: Char) {
        if (!take(c)) throw JsonException()
    }

    fun open(c: Char) {
        expect(c)
        if (++depth > MAX_DEPTH) throw JsonException()
    }

    fun value(): Any? {
        skipSpace()
        if (i >= s.length) throw JsonException()
        return when (s[i]) {
            '{' -> obj()
            '[' -> array()
            '"' -> string()
            't' -> literal("true", true)
            'f' -> literal("false", false)
            'n' -> literal("null", null)
            else -> number()
        }
    }

    fun obj(): Map<String, Any?> {
        open('{')
        val members = LinkedHashMap<String, Any?>()
        if (!take('}')) {
            do {
                val name = string()
                expect(':')
                if (members.containsKey(name)) throw JsonException()
                members[name] = value()
            } while (take(','))
            expect('}')
        }
        depth--
        return members
    }

    fun array(): List<Any?> {
        open('[')
        val items = ArrayList<Any?>()
        if (!take(']')) {
            do items += value() while (take(','))
            expect(']')
        }
        depth--
        return items
    }

    fun string(): String {
        expect('"')
        val out = StringBuilder()
        while (i < s.length) {
            val c = s[i++]
            when {
                c == '"' -> return out.toString()
                c == '\\' -> escape(out)
                c < ' ' -> throw JsonException()
                else -> out.append(c)
            }
        }
        throw JsonException()
    }

    fun escape(out: StringBuilder) {
        if (i >= s.length) throw JsonException()
        when (val c = s[i++]) {
            '"', '\\', '/' -> out.append(c)
            'b' -> out.append('\b')
            'f' -> out.append('\u000C')
            'n' -> out.append('\n')
            'r' -> out.append('\r')
            't' -> out.append('\t')
            'u' -> {
                val unit = hex4()
                when (unit) {
                    in 0xD800..0xDBFF -> {
                        if (!eat('\\') || !eat('u')) throw JsonException()
                        val low = hex4()
                        if (low !in 0xDC00..0xDFFF) throw JsonException()
                        out.append(unit.toChar()).append(low.toChar())
                    }
                    in 0xDC00..0xDFFF -> throw JsonException()
                    else -> out.append(unit.toChar())
                }
            }
            else -> throw JsonException()
        }
    }

    fun hex4(): Int {
        if (i + 4 > s.length) throw JsonException()
        var v = 0
        repeat(4) {
            val c = s[i++]
            v = v * 16 + when (c) {
                in '0'..'9' -> c - '0'
                in 'a'..'f' -> c - 'a' + 10
                in 'A'..'F' -> c - 'A' + 10
                else -> throw JsonException()
            }
        }
        return v
    }

    fun <T> literal(word: String, value: T): T {
        for (c in word) if (!eat(c)) throw JsonException()
        return value
    }

    fun digits(): Int {
        val start = i
        while (i < s.length && s[i] in '0'..'9') i++
        return i - start
    }

    fun number(): Double {
        val start = i
        eat('-')
        if (!eat('0') && digits() == 0) throw JsonException()
        if (eat('.') && digits() == 0) throw JsonException()
        if (eat('e') || eat('E')) {
            if (!eat('+')) eat('-')
            if (digits() == 0) throw JsonException()
        }
        return s.substring(start, i).toDouble()
    }
}
