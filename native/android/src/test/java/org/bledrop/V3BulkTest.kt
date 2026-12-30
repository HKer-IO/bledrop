package org.bledrop

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.OutputStream
import java.security.MessageDigest
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** vectors/v3-files.json (SPEC.md §8.3) and the files a v3 body carries. */
class V3BulkTest {
    private val json = readJsonObject(File("../../vectors/v3-files.json").readBytes())
    private val key = hex(json["bulk_key"] as String)

    @Suppress("UNCHECKED_CAST")
    private val cases = json["cases"] as List<Map<String, Any?>>

    private fun plain(n: Long) = ByteArray(n.toInt()) { (it % 251).toByte() }

    private fun sealed(key: ByteArray, plain: ByteArray, piece: Int = 7000): ByteArray {
        val out = ByteArrayOutputStream()
        val sealer = V3Bulk.Sealer(key, plain.size.toLong()) { out.write(it) }
        var at = 0
        while (at < plain.size) {
            val n = minOf(piece, plain.size - at)
            sealer.write(plain, at, n)
            at += n
        }
        sealer.finish()
        return out.toByteArray()
    }

    @Test
    fun sealsEachVectorCaseToItsBody() {
        for (c in cases) {
            val n = (c["plain_len"] as Number).toLong()
            val body = sealed(key, plain(n))
            assertEquals((c["body_len"] as Number).toLong(), body.size.toLong())
            assertEquals(V3Bulk.bodyLength(n), body.size.toLong())
            (c["body"] as String?)?.let { assertArrayEquals(hex(it), body) }
            val sha = MessageDigest.getInstance("SHA-256").digest(body).joinToString("") { "%02x".format(it) }
            assertEquals(c["body_sha256"], sha)
            assertArrayEquals(hex(c["last_tag"] as String), body.copyOfRange(body.size - 16, body.size))
        }
    }

    @Test
    fun opensWhatItSealedInAnyPieces() {
        for (n in listOf(0L, 5L, 65536L, 65541L, 200_000L)) {
            val p = plain(n)
            val body = sealed(key, p, piece = 9999)
            val out = ByteArrayOutputStream()
            val opener = V3Bulk.Opener(key, n) { b, o, c -> out.write(b, o, c) }
            var at = 0
            while (at < body.size) {
                val k = minOf(3333, body.size - at)
                opener.write(body, at, k)
                at += k
            }
            opener.finish()
            assertArrayEquals(p, out.toByteArray())
        }
    }

    @Test
    fun aCutAFlipOrAnotherKeyOpensNothing() {
        val n = 65541L
        val body = sealed(key, plain(n))
        fun opens(bytes: ByteArray, k: ByteArray = key, count: Int = bytes.size): Boolean = runCatching {
            val opener = V3Bulk.Opener(k, n) { _, _, _ -> }
            opener.write(bytes, 0, count)
            opener.finish()
        }.isSuccess
        assertTrue(opens(body))
        assertFalse(opens(body, count = 65552))
        assertFalse(opens(body.copyOf().also { it[100] = (it[100].toInt() xor 1).toByte() }))
        assertFalse(opens(body, k = ByteArray(32) { 9 }))
    }

    private class MemorySink : FileSink {
        val files = ArrayList<ByteArrayOutputStream>()
        var published = false
        var discarded = false

        override fun open(index: Int, item: TransferItem): OutputStream = ByteArrayOutputStream().also { files += it }

        override fun publish() {
            published = true
        }

        override fun discard() {
            discarded = true
        }
    }

    private fun offer(items: List<TransferItem>) = V3FilesOffer("akyl", null, items, listOf("http://192.168.1.5:9/v3/00"), key)

    @Test
    fun aBodyLandsAsItsFilesOnlyWhenEveryChunkOpened() {
        val a = plain(70_000)
        val b = ByteArray(5) { 7 }
        val items = listOf(TransferItem("a.bin", a.size.toLong(), null), TransferItem("empty", 0, null), TransferItem("b.txt", 5, null))
        val body = sealed(key, a + b)
        val sink = MemorySink()
        receiveV3Files(offer(items), ByteArrayInputStream(body), sink)
        assertTrue(sink.published)
        assertEquals(3, sink.files.size)
        assertArrayEquals(a, sink.files[0].toByteArray())
        assertEquals(0, sink.files[1].size())
        assertArrayEquals(b, sink.files[2].toByteArray())

        val cut = MemorySink()
        assertThrows(ProtocolException::class.java) {
            receiveV3Files(offer(items), ByteArrayInputStream(body.copyOf(body.size - 1)), cut)
        }
        assertTrue(cut.discarded)
        assertFalse(cut.published)
    }

    /** Plays the offer's channel: once FETCH is asked, passes [body] on in 16 KiB records. */
    private fun serveCoc(coc: V3CocFetch, body: ByteArray): Thread =
        Thread {
            val out = coc.decision(5_000) ?: return@Thread
            var at = 0
            while (at < body.size) {
                val n = minOf(16_384, body.size - at)
                out.push(body.copyOfRange(at, at + n))
                at += n
            }
            out.end()
        }.also { it.start() }

    @Test
    fun aBodyComesOverTheCocWhenNoUrlCanBeFetched() {
        val a = plain(150_000)
        val items = listOf(TransferItem("a.bin", a.size.toLong(), null))
        val coc = V3CocFetch()
        // Loopback fails the address policy: the fetch goes to the CoC.
        val offer = V3FilesOffer("akyl", null, items, listOf("http://127.0.0.1:9/v3/00", V3_AT_L2CAP), key, coc = coc)
        assertEquals(listOf("http", "l2cap"), offer.transferOffer().at.map { it.via })
        serveCoc(coc, sealed(key, a, piece = 70_000))
        val sink = MemorySink()
        var seen = 0L
        acceptV3Files(offer, sink) { done, _ -> seen = done }
        assertTrue(sink.published)
        assertArrayEquals(a, sink.files[0].toByteArray())
        assertEquals(V3Bulk.bodyLength(a.size.toLong()), seen)
        // The one fetch is spent.
        assertThrows(java.io.IOException::class.java) { coc.fetch() }
    }

    @Test
    fun aCocCutShortLeavesNothingAndACloseNeverFetches() {
        val a = plain(150_000)
        val items = listOf(TransferItem("a.bin", a.size.toLong(), null))
        val coc = V3CocFetch()
        val offer = V3FilesOffer("akyl", null, items, listOf(V3_AT_L2CAP), key, coc = coc)
        serveCoc(coc, sealed(key, a, piece = 70_000).copyOf(70_000))
        val sink = MemorySink()
        assertThrows(ProtocolException::class.java) { acceptV3Files(offer, sink) }
        assertTrue(sink.discarded)
        assertFalse(sink.published)

        // Closed (Decline, or a fetch over HTTP): the channel's wait ends with no fetch.
        val closed = V3CocFetch()
        closed.close()
        assertNull(closed.decision(1_000))
        // Nobody decides: the wait ends at its hold.
        assertNull(V3CocFetch().decision(200))
    }

    @Test
    fun anUnsafeNameIsRefusedBeforeAnythingIsWritten() {
        val sink = MemorySink()
        assertThrows(ProtocolException::class.java) {
            receiveV3Files(offer(listOf(TransferItem("../x", 1, null))), ByteArrayInputStream(sealed(key, ByteArray(1))), sink)
        }
        assertTrue(sink.files.isEmpty())
        assertTrue(sink.discarded)
    }

    @Test
    fun anOfferIsPutToThePromptsAsATransferThatCarriesIt() {
        val items = listOf(TransferItem("a.txt", 5, null))
        val t = offer(items).transferOffer()
        assertEquals(items, t.items)
        assertEquals("http://192.168.1.5:9/v3/00", t.at.single().url)
        assertTrue(t.senderId.isEmpty())
        assertFalse(t.v3.expired)
    }
}
