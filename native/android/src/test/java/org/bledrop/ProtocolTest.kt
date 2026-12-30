package org.bledrop

import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.util.UUID
import kotlin.coroutines.Continuation
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.startCoroutine
import org.bledrop.ProtocolException.Reason
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** Keep in step with native/ios/Tests/BledropProtocolTests/ProtocolTests.swift. */
val CASES: List<Pair<String, Payload>> = listOf(
    "x" to Payload.Text("x"),
    "https://example.com/a?b=c&d=%20e#frag" to Payload.Url("https://example.com/a?b=c&d=%20e#frag"),
    "  https://example.com/ \n" to Payload.Url("https://example.com/"),
    "see https://example.com/" to Payload.Text("see https://example.com/"),
    "héllo 你好 🙂 ".repeat(20) to Payload.Text("héllo 你好 🙂 ".repeat(20)),
    "a".repeat(2000) to Payload.Text("a".repeat(2000)),
    "https://example.com:8443/a?b=c#d" to Payload.Url("https://example.com:8443/a?b=c#d"),
    "http://[::1]:8080/" to Payload.Url("http://[::1]:8080/"),
    "https://a.com" to Payload.Url("https://a.com"),
    "https://a.com/x@y" to Payload.Url("https://a.com/x@y"),
    "https://user@evil.com/" to Payload.Text("https://user@evil.com/"),
    "https://" to Payload.Text("https://"),
    "https:///etc" to Payload.Text("https:///etc"),
    "HTTPS://EXAMPLE.COM/" to Payload.Text("HTTPS://EXAMPLE.COM/"),
    "https://例え.jp/" to Payload.Text("https://例え.jp/"),
    "https://a.com/\u200b" to Payload.Text("https://a.com/\u200b"),
    "https://a.com/\"" to Payload.Text("https://a.com/\""),
    "https://a.com/a\u0085b" to Payload.Text("https://a.com/a\u0085b"),
    "\u00a0https://a.com/" to Payload.Text("\u00a0https://a.com/"),
    "\u001chttps://a.com/" to Payload.Text("\u001chttps://a.com/"),
)
val UNSENDABLE = setOf("https://a.com/a\u0085b", "\u001chttps://a.com/")

fun assertReason(reason: Reason, block: () -> Unit) {
    assertEquals(reason, assertThrows(ProtocolException::class.java) { block() }.reason)
}

class ProtocolTest {
    /** Keep in step with the test of the same name in native/core/src/protocol.rs. */
    @Test
    fun theTrustedSenderAllowlistOpensLocalAndPlainLinksAndNeverThisMachine() {
        fun open(s: String) = trustedOpen(s)?.let { it.plainHttp to it.local }
        // Ordinary https opens for anyone, and also here.
        assertEquals(false to false, open("https://example.com/"))
        assertFalse(opensOnlyWhenTrusted("https://example.com/"))
        // Local network and plain http, with why.
        assertEquals(true to true, open("http://192.168.1.50:8080/"))
        assertEquals(false to true, open("https://10.0.0.2/"))
        assertEquals(true to true, open("http://172.16.0.1/"))
        assertEquals(true to true, open("http://100.64.0.1/"))
        assertEquals(true to true, open("http://169.254.10.1/"))
        assertEquals(true to true, open("http://[fd12::1]:8123/"))
        assertEquals(true to true, open("http://[fe80::1]/"))
        assertEquals(true to true, open("http://nas.local/"))
        assertEquals(true to true, open("http://NAS.Local./"))
        assertEquals(true to true, open("http://nas/"))
        assertEquals(true to false, open("http://example.com/"))
        assertEquals(true to false, open("http://203.0.113.5/"))
        assertEquals(true to false, open("http://[2001:db8::1]/"))
        assertTrue(opensOnlyWhenTrusted("http://nas.local/"))
        // This machine, its metadata services, and what is not one address.
        for (
            refused in listOf(
                "http://localhost:3000/", "http://LOCALHOST./", "http://app.localhost/",
                "http://127.0.0.1/", "http://127.1.2.3/", "http://[::1]/", "http://0.0.0.0/", "http://[::]/",
                "http://169.254.169.254/latest/", "http://[fd00:ec2::254]/", "http://224.0.0.1/",
                "http://255.255.255.255/", "http://[ff02::1]/", "http://[::ffff:127.0.0.1]/",
                "http://0.1.2.3/",
                // Numbers a browser reads as an address, in forms that hide which.
                "http://2130706433/", "http://0x7f000001/", "http://0x7f.1/", "http://127.1/",
                "http://010.0.0.1/", "http://192.168.1.256/", "http://1.2.3.4.5/",
                "http://127%2E0%2E0%2E1/", "http://a:b:c/",
                "nas.local", "ftp://nas.local/",
            )
        ) {
            assertNull(refused, trustedOpen(refused))
        }
        assertNull(trustedOpen("http://${"a".repeat(60)}.local/"))
    }

    @Test
    fun payloadForMatchesCases() {
        for ((typed, expected) in CASES) assertEquals(typed, expected, payloadFor(typed))
    }

    @Test
    fun everyCaseIsSendableUnlessItHasAForbiddenCharacter() {
        for ((typed, expected) in CASES) {
            val message = Message("Pixel", expected)
            if (typed in UNSENDABLE) {
                assertReason(Reason.FORBIDDEN_CHARACTER) { sealable(message) }
            } else {
                sealable(message)
            }
        }
    }

    @Test
    fun forbiddenCharactersRejected() {
        val cases = listOf(
            "Pi\u0000xel" to "hello",
            "Pixel" to "a\u0000b",
            "\ud800" to "hello",
            "Pixel" to "x\udfff",
            "Pixel" to "\ude42\ud83d",
            "Pi\u202exel" to "hello",
            "Pixel" to "a\u0007b",
        )
        for ((from, text) in cases) {
            assertReason(Reason.FORBIDDEN_CHARACTER) { sealable(Message(from, Payload.Text(text))) }
        }
        sealable(Message("Pixel", Payload.Text("🙂\tline\r\n")))
    }

    @Test
    fun urlRule() {
        for (good in listOf("https://example.com/x", "http://[::1]:8080/", "https://a.com/x@y")) {
            assertTrue(good, isUrl(good))
            sealable(Message("Pixel", Payload.Url(good)))
        }
        val bad = listOf(
            "file:///etc/passwd", "javascript:alert(1)", "https://a.com and more", "https://a.com\n",
            " https://a.com", "https://user@evil.com/", "https://", "https:///x", "HTTPS://A.COM/",
            "https://例え.jp/", "https://a.com/\u200b", "https://a.com/a\u0085b", "https://a.com/\"",
            "https://a.com/\\", "https://a.com/\u0301", "https://a.com/\ud800",
        )
        for (url in bad) {
            assertFalse(url, isUrl(url))
            assertReason(Reason.NOT_URL) { sealable(Message("Pixel", Payload.Url(url))) }
        }
    }

    @Test
    fun lengthLimits() {
        for (body in listOf("", "a".repeat(2001))) {
            assertReason(Reason.BAD_LENGTH) { sealable(Message("Pixel", Payload.Text(body))) }
        }
        // With from "Pixel", 1981 two-byte characters are the longest text: what filled one
        // 4096-byte envelope before v3.
        sealable(Message("Pixel", Payload.Text("é".repeat(1981))))
        assertReason(Reason.TOO_LARGE) { sealable(Message("Pixel", Payload.Text("é".repeat(1982)))) }
    }

    @Test
    fun openAllowlist() {
        assertTrue(isOpenableUrl("https://example.com/a"))
        assertTrue(isOpenableUrl("https://a.co"))
        assertFalse(isOpenableUrl("http://example.com/"))
        assertFalse(isOpenableUrl("https://localhost/x"))
        assertFalse(isOpenableUrl("https://192.168.1.1/"))
        assertFalse(isOpenableUrl("https://intranet/"))
        assertEquals(Payload.Text("door-code"), payloadFor("door-code"))
    }
}
