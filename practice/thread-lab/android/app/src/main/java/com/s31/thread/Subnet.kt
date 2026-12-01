package com.s31.thread

import java.net.Inet4Address
import java.net.InetAddress
import java.nio.ByteBuffer

/** IPv4 subnet arithmetic for the border router discovery broadcast. */
object Subnet {

    private const val PREFIX_MAX = 32
    private const val MASK_ALL = 0xffffffffL

    /**
     * Subnet-directed broadcast address of the network holding [address]/[prefix]
     * (10.64.93.255 for 10.64.93.4/24). Null for non-IPv4 input or a bad prefix length.
     */
    fun broadcast(address: InetAddress, prefix: Int): InetAddress? {
        if (address !is Inet4Address || prefix !in 0..PREFIX_MAX) return null
        val host = ByteBuffer.wrap(address.address).int.toLong() and MASK_ALL
        val mask = if (prefix == 0) 0L else (MASK_ALL shl (PREFIX_MAX - prefix)) and MASK_ALL
        val broadcast = host or (mask xor MASK_ALL)
        return InetAddress.getByAddress(ByteBuffer.allocate(4).putInt(broadcast.toInt()).array())
    }
}
