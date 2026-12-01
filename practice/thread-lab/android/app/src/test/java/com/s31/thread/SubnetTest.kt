package com.s31.thread

import java.net.InetAddress
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class SubnetTest {

    @Test
    fun hostBitsAreSetForCommonPrefixLengths() {
        // Android hotspot defaults: randomized /24 today, 192.168.43.x class-C historically.
        assertEquals("10.64.93.255", broadcast("10.64.93.4", 24))
        assertEquals("192.168.43.255", broadcast("192.168.43.1", 24))
        assertEquals("192.168.255.255", broadcast("192.168.1.20", 16))
        assertEquals("10.0.0.7", broadcast("10.0.0.5", 30))
    }

    @Test
    fun extremePrefixLengthsAndNonZeroLastOctet() {
        assertEquals("10.64.93.219", broadcast("10.64.93.219", 32))
        assertEquals("255.255.255.255", broadcast("10.64.93.219", 0))
        assertEquals("10.64.93.127", broadcast("10.64.93.100", 25))
        assertEquals("10.64.93.255", broadcast("10.64.93.200", 25))
    }

    @Test
    fun rejectsNonIpv4AndBadPrefix() {
        assertNull(Subnet.broadcast(InetAddress.getByName("fe80::1"), 64))
        assertNull(Subnet.broadcast(InetAddress.getByName("10.64.93.4"), 33))
        assertNull(Subnet.broadcast(InetAddress.getByName("10.64.93.4"), -1))
    }

    private fun broadcast(address: String, prefix: Int): String? =
        Subnet.broadcast(InetAddress.getByName(address), prefix)?.hostAddress
}
