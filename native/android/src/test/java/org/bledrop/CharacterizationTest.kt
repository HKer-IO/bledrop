package org.bledrop

import java.io.File
import java.security.MessageDigest
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * Behaviour snapshots for paths the vector tests do not reach: here, every URL and address
 * rule. Each test compares its snapshot with `src/test/golden/<name>.txt`. Run with
 * `BLEDROP_UPDATE_GOLDEN=1` to rewrite the goldens after an intended behaviour change.
 */
class CharacterizationTest {
    private val out = StringBuilder()

    private fun snap(name: String, block: () -> Any?) {
        out.append(name).append(" = ").append(outcome(block)).append('\n')
    }

    private fun outcome(block: () -> Any?): String =
        try {
            show(block())
        } catch (e: ProtocolException) {
            "!${e.reason}"
        } catch (e: Exception) {
            "!other"
        }

    private fun golden(name: String) {
        val file = File("src/test/golden/$name.txt")
        val actual = out.toString()
        if (System.getenv("BLEDROP_UPDATE_GOLDEN") == "1") {
            file.parentFile.mkdirs()
            file.writeText(actual)
        }
        val expected = if (file.isFile) file.readText() else ""
        if (expected != actual) File("build/$name.actual.txt").writeText(actual)
        assertEquals(expected, actual)
    }

    private fun show(v: Any?): String =
        when (v) {
            null -> "null"
            is ByteArray -> if (v.size <= 24) "x'${v.hex()}'" else "bytes[${v.size}]:" +
                MessageDigest.getInstance("SHA-256").digest(v).hex().take(16)
            is String -> "\"$v\""
            else -> v.toString()
        }

    @Test
    fun urlRules() {
        val urls =
            listOf(
                "https://example.com/a", "http://example.com/", "https://EXAMPLE.com:443/p?q#f", "https://x.co?y", "https://x.co#y",
                "https://", "http://", "http://a", "https://a@b/", "https://a/@b", "ftp://a.com/", "HTTPS://a.com/", "https://a b/",
                "https://a.com/é", "https://a.com/{x}", "https://intranet/", "https://a.local/", "https://localhost/",
                "http://localhost:8080/", "https://a.localhost:1/", "https://LOCALHOST/", "https://a:b:c/", "http://:80/",
                "https://host:/", "https://host:443", "https://1.2.3/", "https://1.2.3.4.5/", "https://256.1.1.1/",
                "http://192.168.1.5:8080/b/transfer", "https://192.168.1.5/", "http://10.0.0.1", "http://172.16.0.1/",
                "http://172.32.0.1/", "http://169.254.1.1/", "http://169.254.169.254/", "http://100.64.0.1/", "http://100.128.0.1/",
                "http://127.0.0.1/", "http://127.1.2.3:9/", "http://0.0.0.0/", "http://224.0.0.1/", "http://255.255.255.255/",
                "http://8.8.8.8/", "https://8.8.8.8/", "http://[]/", "http://[x/", "http://[::1]/", "https://[::1]:8080/x",
                "http://[::]/", "http://[fe80::1]/", "http://[fc00::1]/", "http://[fd00:ec2::254]/", "http://[FD00:EC2::254]/",
                "https://[2001:db8::1]/", "http://[::ffff:169.254.169.254]/", "http://[::ffff:10.0.0.1]/", "http://[ff02::1]/",
                "http://[fec0::1]/", "https://[::1", "http://[::1]x/", "http://1.2.3.4:5:6/", "https://" + "a".repeat(62) + ".co/",
                "https://" + "a".repeat(61) + ".co/",
            )
        for (url in urls) {
            snap("isUrl($url)") { isUrl(url) }
            snap("urlAuthority($url)") { urlAuthority(url) }
            snap("isOpenableUrl($url)") { isOpenableUrl(url) }
            snap("classify($url)") { BulkUrls.classifyBulkHttpUrl(url) }
        }
        val hosts =
            listOf(
                "example.com", "1.2.3.4", "10.1.2.3", "192.168.0.1", "172.31.255.255", "169.254.0.1", "169.254.169.254",
                "100.64.0.1", "100.127.255.255", "100.63.0.1", "127.0.0.1", "0.0.0.0", "239.1.1.1", "::1", "::", "fe80::1",
                "fc00::1", "fd00:ec2::254", "FD00:EC2::254", "::ffff:169.254.169.254", "::FFFF:169.254.169.254",
                "::ffff:127.0.0.1", "::ffff:192.168.1.1", "2001:db8::1", "ff02::1", "1.2.3", "01.2.3.4", "999.1.1.1", "",
            )
        for (h in hosts) {
            snap("isRefusedIp($h)") { BulkUrls.isRefusedIp(h) }
            snap("classifyIpLiteral($h)") { BulkUrls.classifyIpLiteral(h) }
        }
        for (input in listOf("https://a.com/", " https://a.com/\n", "\u000Bhttps://a.com/", "x https://a.com/", "", " https://a.com/")) {
            snap("payloadFor(${show(input)})") { payloadFor(input) }
        }
        // The trusted-sender allowlist (SPEC.md §7.2), after every line above so those stay put.
        for (url in urls + listOf("http://nas/", "http://nas.local./", "http://[::ffff:10.0.0.1]:80/", "http://0x7f.1/")) {
            snap("trustedOpen($url)") { trustedOpen(url) }
        }
        golden("urlRules")
    }
}
