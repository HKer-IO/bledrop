package org.bledrop

import java.io.OutputStream

/**
 * Where the files of a transfer go while they arrive. What is written is not yet known to
 * be what the sender sealed: nothing may show under its own name before [publish].
 */
interface FileSink {
    /** Opens the place item [index] is written to. Called once per item, in order. */
    fun open(index: Int, item: TransferItem): OutputStream

    /** Every check passed: give the files their names. */
    fun publish()

    /** A check failed or the fetch broke: remove everything written. May follow a failed [publish]. */
    fun discard()
}
