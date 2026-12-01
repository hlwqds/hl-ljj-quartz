package com.s31.thread

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class DevicesParserTest {

    @Test
    fun parsesNormalPayloadFromProtocol() {
        val raw = """
            {
              "network": "OpenThread-5832",
              "panid": 12286,
              "channel": 15,
              "role": "leader",
              "nodes": [
                {"name": "S31-BR", "role": "leader", "rloc16": "0xfc00", "extaddr": "fe7bb701f5f1125d"},
                {"name": "C6-NODE", "role": "router", "rloc16": "0x1c00", "extaddr": "0a1b2c3d4e5f6071"}
              ]
            }
        """.trimIndent()

        val info = DevicesParser.parse(raw)

        assertNotNull(info)
        info!!
        assertEquals("OpenThread-5832", info.network)
        assertEquals(12286, info.panid)
        assertEquals(15, info.channel)
        assertEquals("leader", info.role)
        assertEquals(2, info.nodes.size)

        val s31 = info.nodes[0]
        assertEquals("S31-BR", s31.name)
        assertEquals("leader", s31.role)
        assertEquals("0xfc00", s31.rloc16)
        assertEquals("fe7bb701f5f1125d", s31.extaddr)

        val c6 = info.nodes[1]
        assertEquals("C6-NODE", c6.name)
        assertEquals("router", c6.role)
        assertEquals("0x1c00", c6.rloc16)
    }

    @Test
    fun emptyObjectFallsBackToDefaults() {
        val info = DevicesParser.parse("{}")

        assertNotNull(info)
        info!!
        assertEquals("", info.network)
        assertEquals(DevicesParser.UNAVAILABLE, info.panid)
        assertEquals(DevicesParser.UNAVAILABLE, info.channel)
        assertEquals("", info.role)
        assertTrue(info.nodes.isEmpty())
    }

    @Test
    fun emptyNodesListYieldsNoRows() {
        val raw = """{"network":"OpenThread-5832","panid":12286,"channel":15,"role":"leader","nodes":[]}"""

        val info = DevicesParser.parse(raw)

        assertNotNull(info)
        assertTrue(info!!.nodes.isEmpty())
    }

    @Test
    fun nodeWithoutNameFallsBackToExtaddrSuffix() {
        val raw = """{"nodes":[{"role":"child","rloc16":"0x4001","extaddr":"aabbccddeeff0012"}]}"""

        val info = DevicesParser.parse(raw)

        assertNotNull(info)
        assertEquals(1, info!!.nodes.size)
        assertEquals("node-0012", info.nodes[0].name)
        assertEquals("child", info.nodes[0].role)
    }

    @Test
    fun nullAndMissingFieldsAreNormalized() {
        val raw = """{"network":null,"panid":12286,"channel":15,"role":"leader",
            "nodes":[{"name":null,"role":null,"rloc16":null,"extaddr":null}]}"""

        val info = DevicesParser.parse(raw)

        assertNotNull(info)
        info!!
        assertEquals("", info.network)
        assertEquals(1, info.nodes.size)
        assertEquals("node-????", info.nodes[0].name)
        assertEquals("", info.nodes[0].role)
        assertEquals("", info.nodes[0].rloc16)
        assertEquals("", info.nodes[0].extaddr)
    }

    @Test
    fun nonArrayAndMalformedNodeEntriesAreIgnored() {
        val raw = """{"network":"n","nodes":"oops"}"""
        val info1 = DevicesParser.parse(raw)
        assertNotNull(info1)
        assertTrue(info1!!.nodes.isEmpty())

        val raw2 = """{"nodes":[null,42,{"name":"ok","role":"router","rloc16":"0x0800","extaddr":"1122334455667788"},"junk"]}"""
        val info2 = DevicesParser.parse(raw2)
        assertNotNull(info2)
        assertEquals(1, info2!!.nodes.size)
        assertEquals("ok", info2.nodes[0].name)
    }

    @Test
    fun invalidJsonReturnsNull() {
        assertNull(DevicesParser.parse("not json at all"))
        assertNull(DevicesParser.parse(""))
        assertNull(DevicesParser.parse("[1,2,3]"))
    }

    @Test
    fun discoveryReplyYieldsAnnouncedHttpPort() {
        assertEquals(80, DevicesParser.parseDiscovery("""{"device":"s31-thread-br","port":80}"""))
        assertEquals(8080, DevicesParser.parseDiscovery("""{"device":"s31-thread-br","port":8080}"""))
    }

    @Test
    fun discoveryRejectsDatagramsFromOtherSources() {
        // Another host on the hotspot must not be mistaken for the border router.
        assertNull(DevicesParser.parseDiscovery("""{"device":"c6-node","port":80}"""))
        assertNull(DevicesParser.parseDiscovery("""{"port":80}"""))
        assertNull(DevicesParser.parseDiscovery("""{"device":"s31-thread-br","port":0}"""))
        assertNull(DevicesParser.parseDiscovery("""{"device":"s31-thread-br","port":70000}"""))
        assertNull(DevicesParser.parseDiscovery("not json"))
        assertNull(DevicesParser.parseDiscovery(""))
    }
}
