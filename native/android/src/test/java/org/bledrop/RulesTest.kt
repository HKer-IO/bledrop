package org.bledrop

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Test

/** The rules v3 keeps from before it: the bulk URL address policy (`vectors/bulk-url.json`). */
class RulesTest {
    @Test
    fun ipv6LocalRangesMatchSpec() {
        val want =
            mapOf(
                "http://[fbff::1]/" to "reject",
                "http://[fc00::]/" to "local_confirm",
                "http://[fc00::1]/" to "local_confirm",
                "http://[fdff::1]/" to "local_confirm",
                "http://[fe00::1]/" to "reject",
                "http://[fe80::1]/" to "local_confirm",
                "http://[febf::1]/" to "local_confirm",
                "http://[fec0::1]/" to "reject",
                "http://[fd00:ec2::254]/" to "reject",
                "http://[FD00:EC2:0:0:0:0:0:254]/" to "reject",
                "http://[fd00:ec2::0.0.2.84]/" to "reject",
                "http://[::ffff:169.254.169.254]/" to "reject",
                "http://[::ffff:a9fe:a9fe]/" to "reject",
                "http://[::ffff:10.0.0.1]/" to "local_confirm",
            )
        for ((url, decision) in want) {
            assertEquals(url, decision, BulkUrls.classifyBulkHttpUrl(url).wire)
        }
    }

    @Test
    fun bulkUrlsFollowTheAddressRule() {
        val root = readJsonObject(File("../../vectors/bulk-url.json").readBytes())
        @Suppress("UNCHECKED_CAST")
        val cases = root["address_cases"] as List<Map<String, Any?>>
        assertEquals(20, cases.size)
        for (c in cases) {
            val got = BulkUrls.classifyBulkHttpUrl(c["url"] as String)
            assertEquals("url=${c["url"]} note=${c["note"]}", c["decision"] as String, got.wire)
        }
    }
}
