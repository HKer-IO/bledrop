package org.bledrop.ble

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class PendingTest {
    private suspend fun failure(block: suspend () -> Unit): BluetoothException {
        try {
            block()
        } catch (e: BluetoothException) {
            return e
        }
        throw AssertionError("no BluetoothException")
    }

    @Test
    fun operationsStartOneAtATimeInCallOrder() = runTest {
        val pending = Pending<Int>()
        val started = mutableListOf<Int>()
        val first = async { pending.run { started += 1; true } }
        val second = async { pending.run { started += 2; true } }
        runCurrent()
        assertEquals(listOf(1), started)
        pending.finish(10)
        runCurrent()
        assertEquals(listOf(1, 2), started)
        pending.finish(20)
        assertEquals(10 to 20, first.await() to second.await())
    }

    @Test
    fun attErrorFailsOneOperationAndTheNextStillRuns() = runTest {
        val pending = Pending<Int>()
        val error = failure { pending.run { pending.fail(BluetoothException("ATT error", 3)); true } }
        assertEquals(3, error.status)
        assertEquals(7, pending.run { pending.finish(7); true })
    }

    @Test
    fun refusedCallFailsAtOnce() = runTest {
        val pending = Pending<Int>()
        failure { pending.run { false } }
        assertEquals(0L, currentTime)
    }

    @Test
    fun timeoutFailsAfter30SecondsAndALateResponseCannotFinishALaterOperation() = runTest {
        val pending = Pending<Int>()
        val timeout = failure { pending.run { true } }
        assertEquals(30_000L, currentTime)
        assertNull(timeout.status)
        pending.finish(1)
        assertEquals(timeout, failure { pending.run { pending.finish(2); true } })
    }

    @Test
    fun disconnectFailsTheWaitingOperationAndEveryLaterOne() = runTest {
        val pending = Pending<Int>()
        val waiting = async { failure { pending.run { true } } }
        runCurrent()
        val disconnected = BluetoothException("disconnected", 8)
        pending.close(disconnected)
        assertEquals(disconnected, waiting.await())
        assertEquals(disconnected, failure { pending.run { true } })
        assertEquals(0L, currentTime)
    }
}
