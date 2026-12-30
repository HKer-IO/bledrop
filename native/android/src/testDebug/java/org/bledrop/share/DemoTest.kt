package org.bledrop.share

import kotlin.time.Duration.Companion.seconds
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runTest
import org.bledrop.share.ShareUiState.Failed.Why
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class DemoTest {
    /** Exhaustive on purpose: a new state, failure or radio problem without a demo does not compile. */
    private fun demoFor(state: ShareUiState, card: ShareCard): Demo = when (state) {
        ShareUiState.Looking -> Demo.looking
        is ShareUiState.Countdown -> if (card.preview is SharePreview.Secret && card.flips) Demo.secret_guess else Demo.countdown
        is ShareUiState.Pick -> when {
            state.rows.any { it.mark == PcRow.Mark.DifferentKey } -> Demo.different_key
            state.rows.size == 1 -> Demo.pick_first
            state.rows.size == 8 -> Demo.many
            else -> Demo.pick
        }
        is ShareUiState.Sending -> Demo.sending
        is ShareUiState.Offered -> Demo.files_offered
        is ShareUiState.Sent -> Demo.sent
        ShareUiState.NoPcNearby -> Demo.none
        is ShareUiState.Blocked -> when (state.problem) {
            RadioProblem.BluetoothOff -> Demo.bt_off
            RadioProblem.PermissionMissing -> Demo.no_permission
            RadioProblem.PermissionRefused -> Demo.no_permission_settings
            RadioProblem.LocationOff -> Demo.location_off
        }
        is ShareUiState.Failed -> when (state.why) {
            is Why.CouldNotSend -> Demo.failed
            is Why.KeyChanged -> Demo.key_changed
            is Why.Unsendable -> Demo.too_long
            is Why.NotFetched -> Demo.files_not_fetched
            is Why.CannotOffer -> Demo.files_refused
            is Why.NeedsUpdate -> Demo.needs_update
            is Why.PairFirst -> Demo.pair_first
            is Why.PairingOff -> Demo.pairing_off
            is Why.Refused -> if ((state.why as Why.Refused).tooLarge) Demo.files_no_room else Demo.files_busy
        }
    }

    @Test fun `every demo comes to rest on the state it is named for with no tap`() = runTest {
        val rested = Demo.entries.associateWith { demo ->
            val session = ShareSession(
                demo.radio(),
                demo.lastPc(),
                demo.shared(Shared.Text("https://transit.example.org/planner")),
                from = "Pixel 9",
                demo.timings(),
            )
            backgroundScope.launch { session.run() }
            advanceTimeBy(5.seconds)
            val shown = session.state.value
            assertTrue("$demo shows $shown", demo.shows(shown))
            advanceTimeBy(20.seconds)
            assertEquals("$demo stays put", shown, session.state.value)
            shown to session.card.value
        }
        assertEquals(Demo.entries.toList(), rested.map { (_, shown) -> demoFor(shown.first, shown.second) })
    }
}
