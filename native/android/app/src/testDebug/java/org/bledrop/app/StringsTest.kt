package org.bledrop.app

import java.io.File
import org.bledrop.share.FakePcs.STUDIO
import org.bledrop.share.Pc
import org.bledrop.share.ShareCard
import org.bledrop.share.SharePreview
import org.bledrop.share.ShareUiState
import org.bledrop.share.UNNAMED_PC
import org.bledrop.share.pcName
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * What a translation must keep. A string that loses a placeholder shows a prompt without the
 * sender's name or a key, and those are what the user checks before trusting a sender.
 */
class StringsTest {
    private val english = StringsFile("values")
    private val translations = File("src/main/res").listFiles().orEmpty()
        .filter { it.name.startsWith("values-") && File(it, "strings.xml").exists() }
        .map { StringsFile(it.name) }
        .sortedBy { it.folder }

    private val placeholder = Regex("""%\d+\$[sd]""")

    private fun placeholders(text: String) = placeholder.findAll(text).map { it.value }.sorted().toList()

    @Test fun `the eight languages ship`() {
        assertEquals(
            listOf("de", "es", "fr", "ja", "ko", "pt-rBR", "zh-rCN", "zh-rTW").map { "values-$it" },
            translations.map { it.folder },
        )
    }

    @Test fun `every language has every string of English and no other`() {
        for (file in translations) {
            assertEquals(file.folder, english.strings.keys - english.untranslatable, file.strings.keys)
            assertEquals(file.folder, english.plurals.keys, file.plurals.keys)
        }
    }

    @Test fun `every string keeps the placeholders of English`() {
        for (file in translations) {
            for ((name, text) in file.strings) {
                assertEquals("${file.folder} $name", placeholders(english.strings.getValue(name)), placeholders(text))
            }
        }
    }

    @Test fun `every plural has the form other, and every form keeps the placeholders of English`() {
        for (file in translations + english) {
            for ((name, forms) in file.plurals) {
                val expected = placeholders(english.plurals.getValue(name).getValue("other"))
                assertTrue("${file.folder} $name has no other", "other" in forms)
                for ((quantity, text) in forms) {
                    assertTrue("${file.folder} $name $quantity", quantity in setOf("zero", "one", "two", "few", "many", "other"))
                    assertEquals("${file.folder} $name $quantity", expected, placeholders(text))
                }
            }
        }
    }

    // The resource compiler drops a bare quotation mark without a word, and Android fills only what String.format can.
    @Test fun `no string has a percent sign outside a positional placeholder, or a bare apostrophe or quotation mark`() {
        for (file in translations + english) {
            val texts = file.strings.map { it.key to it.value } +
                file.plurals.flatMap { (name, forms) -> forms.map { "$name ${it.key}" to it.value } }
            for ((name, text) in texts) {
                assertFalse("${file.folder} $name", "%" in placeholder.replace(text, ""))
                assertFalse("${file.folder} $name", Regex("""(?<!\\)['"]""").containsMatchIn(text.replace("\\\\", "")))
                assertTrue("${file.folder} $name", text.isNotBlank())
            }
        }
    }

    @Test fun `in every language a prompt names its sender and the sender's key`() {
        val files = Arrival.Transfer(
            from = "akyl",
            items = listOf(Arrival.Transfer.Item("a.txt", 12)),
            source = Arrival.Transfer.Source.LocalNetwork("http://192.168.1.5:8080/x"),
            senderKey = "e23f7162",
        )
        val arrivals = listOf(Arrival.Secret("akyl", 14, "e23f7162"), files) + Arrival.Link("akyl", "http://nas.local/", "nas.local", senderKey = "e23f7162", reach = org.bledrop.Reach(plainHttp = true, local = true))
        for (file in translations + english) {
            val words = ResourceWords(file.folder)
            for (arrival in arrivals) {
                val prompt = presentPrompt(words, arrival)
                assertTrue("${file.folder} $arrival", "\"akyl\"" in prompt.title)
                assertTrue("${file.folder} $arrival", prompt.lines.any { "e23f7162" in it })
            }
            assertTrue(file.folder, "\"akyl\"" in presentPrompt(words, Arrival.Text("akyl", "hi")).title)
            assertTrue(file.folder, "\"akyl\"" in presentPrompt(words, Arrival.Link("akyl", "https://example.org", "example.org")).title)
        }
    }

    @Test fun `a PC that sent no name is called unnamed in the user's language, and a named one keeps its name`() {
        val unnamed = Pc(pcName(""), STUDIO)
        for (file in translations) {
            val words = ResourceWords(file.folder)
            fun sentTo(pc: Pc) = present(words, ShareUiState.Sent(pc), ShareCard(SharePreview.Text("hi"))).title!!
            assertFalse(file.folder, unnamed.name in sentTo(unnamed))
            assertTrue(file.folder, "Studio-PC" in sentTo(Pc("Studio-PC", STUDIO)))
        }
    }
}
