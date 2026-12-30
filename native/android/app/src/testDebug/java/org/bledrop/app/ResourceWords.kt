package org.bledrop.app

import java.io.File
import java.util.Locale
import javax.xml.parsers.DocumentBuilderFactory
import org.w3c.dom.Element

/** One strings.xml as it is written: the text still escaped, the plurals by quantity. */
class StringsFile(val folder: String) {
    val strings = LinkedHashMap<String, String>()
    val plurals = LinkedHashMap<String, Map<String, String>>()
    val untranslatable = HashSet<String>()

    init {
        val file = File("src/main/res/$folder/strings.xml")
        val root = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(file).documentElement
        for (node in root.children()) {
            val name = node.getAttribute("name")
            if (node.getAttribute("translatable") == "false") untranslatable += name
            when (node.tagName) {
                "string" -> strings[name] = node.textContent
                "plurals" -> plurals[name] = node.children().associate { it.getAttribute("quantity") to it.textContent }
                else -> error("$file: unexpected <${node.tagName}>")
            }
        }
    }

    private fun Element.children(): List<Element> =
        (0 until childNodes.length).map(childNodes::item).filterIsInstance<Element>()
}

/**
 * [Words] off the phone, read from the strings.xml the phone reads. It does what Android does
 * to a string on the way to the screen: white space collapses, escapes are undone, and
 * positional placeholders are filled.
 */
class ResourceWords(folder: String = "values") : Words {
    private val file = StringsFile(folder)
    private val english = if (folder == "values") file else StringsFile("values")
    private val zeroIsOne = folder in setOf("values-fr", "values-pt-rBR")

    override fun text(id: Int, vararg args: Any): String {
        val name = stringNames.getValue(id)
        return shown(file.strings[name] ?: english.strings.getValue(name), args)
    }

    override fun count(id: Int, n: Int, vararg args: Any): String {
        val forms = pluralNames.getValue(id).let { file.plurals[it] ?: english.plurals.getValue(it) }
        val one = forms["one"].takeIf { n == 1 || (n == 0 && zeroIsOne) }
        return shown(one ?: forms.getValue("other"), args)
    }

    private fun shown(raw: String, args: Array<out Any>): String {
        val text = raw.trim().replace(Regex("\\s+"), " ").replace(Regex("\\\\(.)")) {
            when (val escaped = it.groupValues[1]) {
                "n" -> "\n"
                "t" -> "\t"
                else -> escaped
            }
        }
        return if (args.isEmpty()) text else String.format(Locale.ROOT, text, *args)
    }

    private companion object {
        val stringNames = names(R.string::class.java)
        val pluralNames = names(R.plurals::class.java)

        fun names(type: Class<*>): Map<Int, String> = type.fields.associate { it.getInt(null) to it.name }
    }
}
