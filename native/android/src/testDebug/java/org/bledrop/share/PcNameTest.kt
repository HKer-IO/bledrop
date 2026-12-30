package org.bledrop.share

import org.junit.Assert.assertEquals
import org.junit.Test

class PcNameTest {
    @Test fun `an ordinary name is kept as it is`() {
        assertEquals("Studio-PC", pcName("Studio-PC"))
        assertEquals("Mika's MacBook Air", pcName("Mika's MacBook Air"))
        assertEquals("書斎のPC", pcName("書斎のPC"))
    }

    @Test fun `newlines, tabs and runs of spaces become one space`() {
        assertEquals("Studio PC 2", pcName("  Studio\r\nPC\t   2\n"))
        assertEquals("Studio PC", pcName("Studio PC"))
    }

    @Test fun `control characters are dropped`() {
        assertEquals("StudioPC", pcName("Stu\u0007dio\u0000PC\u007f\u009b"))
    }

    @Test fun `bidi overrides and isolates are dropped so the name reads in the order it was sent`() {
        assertEquals("Studiognp.exe", pcName("Studio‮gnp.exe"))
        assertEquals("Studio-PC", pcName("⁦Studio⁩-‏PC؜"))
    }

    @Test fun `a name padded with invisible characters is the name without them`() {
        assertEquals("Studio-PC", pcName("Stu​dio-‍PC﻿⁠"))
    }

    @Test fun `a long name is cut at 20 characters, never inside one`() {
        assertEquals("a".repeat(20), pcName("a".repeat(500)))
        assertEquals("😀".repeat(20), pcName("😀".repeat(30)))
        assertEquals("a".repeat(19), pcName("a".repeat(19) + " b"))
    }

    @Test fun `a name with nothing left is Unnamed PC`() {
        assertEquals("Unnamed PC", pcName(""))
        assertEquals("Unnamed PC", pcName(" \n\t"))
        assertEquals("Unnamed PC", pcName("‮​\u0007"))
    }
}
