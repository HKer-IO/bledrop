package org.bledrop.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.file.Files

class OldKeysTest {
    @Test
    fun oldKeysGoAndTheRestStays() {
        val dir = Files.createTempDirectory("old-keys").toFile()
        try {
            val kept = listOf("profileInstalled", "bench", "pairs.json")
            (OldKeys.files + kept).forEach { java.io.File(dir, it).writeText("x") }
            assertEquals(OldKeys.files.toSet(), OldKeys.dropFiles(dir).toSet())
            assertEquals(emptyList<String>(), OldKeys.dropFiles(dir)) // nothing left: no error
            OldKeys.files.forEach { assertFalse(it, java.io.File(dir, it).exists()) }
            kept.forEach { assertTrue(it, java.io.File(dir, it).exists()) }
        } finally {
            dir.deleteRecursively()
        }
    }
}
