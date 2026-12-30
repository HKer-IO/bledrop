package org.bledrop.ble

import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull

/** An operation fails after 30 seconds with no response. */
internal const val RESPONSE_TIMEOUT_MS = 30_000L

/** A Bluetooth failure. [status] is the GATT status or the advertising or scan error code, when there is one. */
class BluetoothException(message: String, val status: Int? = null) : IOException(message)

/** The receiver has no Bluetooth channel (`psm` 0, Windows): join its local network to reach it. */
const val NO_CHANNEL = "no Bluetooth channel: join the receiver's network"

/**
 * One Bluetooth operation in flight. Android drops a GATT call made while another one waits,
 * so [run] starts each operation only after the previous one ends. The first of [finish],
 * [fail], the timeout, or [close] ends an operation. A timeout or a cancelled caller closes
 * the slot, so a response that arrives late cannot finish a later operation. Bluetooth
 * callbacks may call [finish], [fail], and [close] from any thread.
 */
internal class Pending<T : Any>(private val timeoutMs: Long = RESPONSE_TIMEOUT_MS) {
    private val turn = Mutex()
    private val lock = Any()
    private var waiting: CompletableDeferred<T>? = null
    private var closed: BluetoothException? = null

    /** Calls [start], which returns false when the stack refuses the call, then waits for the callback. */
    suspend fun run(start: () -> Boolean): T = turn.withLock {
        val result = CompletableDeferred<T>()
        synchronized(lock) {
            closed?.let { throw it }
            waiting = result
        }
        try {
            if (!start()) throw BluetoothException("the Bluetooth stack refused the operation")
            withTimeoutOrNull(timeoutMs) { result.await() }
                ?: throw BluetoothException("no response in 30 seconds").also(::close)
        } catch (e: CancellationException) {
            close(BluetoothException("cancelled"))
            throw e
        } finally {
            synchronized(lock) { if (waiting === result) waiting = null }
        }
    }

    fun finish(value: T) {
        take()?.complete(value)
    }

    fun fail(cause: BluetoothException) {
        take()?.completeExceptionally(cause)
    }

    fun close(cause: BluetoothException) {
        synchronized(lock) { closed = cause }
        fail(cause)
    }

    private fun take(): CompletableDeferred<T>? = synchronized(lock) { waiting.also { waiting = null } }
}
