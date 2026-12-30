package org.bledrop.app

import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.IOException
import java.io.OutputStream
import java.net.Socket
import org.bledrop.V3Bulk
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking

class OutgoingTest {
    /** A file whose content may stop matching the size it was offered at. */
    private class Bytes(var content: ByteArray) : HeldFile {
        override val size = content.size.toLong()
        var closed = false

        override fun read(position: Long, into: ByteArray, length: Int): Int {
            if (position >= content.size) return -1
            val n = minOf(length, content.size - position.toInt())
            content.copyInto(into, 0, position.toInt(), position.toInt() + n)
            return n
        }

        override fun close() {
            closed = true
        }
    }

    private val big = ByteArray(700_001) { (it * 31).toByte() }
    private val files = listOf(Bytes("hello".toByteArray()), Bytes(ByteArray(0)), Bytes(big))
    private val key = ByteArray(32) { 5 }
    private val total = V3Bulk.bodyLength(files.sumOf { it.size })

    private fun sealed(): ByteArray = ByteArrayOutputStream().also { sealV3(files, key, it) }.toByteArray()

    @Test fun `the v3 body is as long as the offer says`() {
        assertEquals(total, sealed().size.toLong())
    }

    @Test fun `a file that is no longer the size it was offered at ends the body before its last chunk`() {
        val whole = sealed().size
        for (now in listOf(big.copyOf(big.size - 1), big + 1, ByteArray(0))) {
            files[2].content = now
            val out = ByteArrayOutputStream()
            assertThrows(IOException::class.java) { sealV3(files, key, out) }
            assertTrue(out.size() < whole)
        }
    }

    @Test fun `a file that grew to the same bytes and more is still not sent`() {
        // The first bytes are the ones offered, so only the look past the end can tell.
        files[0].content = "hello!".toByteArray()
        assertThrows(IOException::class.java) { sealV3(files, key, ByteArrayOutputStream()) }
    }

    @Test fun `an offer made for a caller cancelled meanwhile is closed, not lost`() = runBlocking {
        val closed = ArrayList<String>()
        val started = CompletableDeferred<Unit>()
        val release = CountDownLatch(1)
        val job = launch(Dispatchers.Default) {
            madeOrClosed({ it: String -> closed += it }) {
                started.complete(Unit)
                release.await()
                "offer"
            }
        }
        started.await()
        job.cancel()
        release.countDown()
        job.join()
        assertEquals(listOf("offer"), closed)

        assertEquals("kept", madeOrClosed({ it: String -> closed += it }) { "kept" })
        assertEquals(listOf("offer"), closed)
    }

    @Test fun `a send that seals as it is fetched never shows the preparing, and ending it lets the files go`() {
        val sealsFirst = SendService.Serving(Outbound.One("a.mp4"), 0)
        sealsFirst.prepared = 12
        assertEquals(12L, sealsFirst.preparing)

        val streamed = SendService.Serving(Outbound.One("a.mp4"), 5, sealsFirst = false)
        assertNull(streamed.preparing)
        val server = BulkHttpServer(total, "/v3/x") { sealV3(files, key, it) }.apply { start() }
        streamed.server = server
        streamed.held = Closeable { files.forEach { it.close() } }
        assertNull(streamed.preparing)
        assertFalse(files.any { it.closed })

        streamed.drop()
        assertTrue(files.all { it.closed })
        assertThrows(IOException::class.java) { Socket("127.0.0.1", server.port).close() }
    }
}
