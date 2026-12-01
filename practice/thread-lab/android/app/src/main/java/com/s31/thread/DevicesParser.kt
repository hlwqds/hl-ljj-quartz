package com.s31.thread

import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

data class ThreadNode(
    val name: String,
    val role: String,
    val rloc16: String,
    val extaddr: String,
)

data class DevicesInfo(
    val network: String,
    val panid: Int,
    val channel: Int,
    val role: String,
    val nodes: List<ThreadNode>,
)

/**
 * Parses the `GET /devices` payload described in practice/thread-lab/PROTOCOL.md.
 * Missing fields degrade to defaults instead of throwing; null-typed values arrive
 * as the string "null" from org.json and are normalized away.
 */
object DevicesParser {

    const val UNAVAILABLE = -1

    /** `device` id of the S31 border router (PROTOCOL.md `GET /status` and discovery). */
    const val BORDER_ROUTER_DEVICE = "s31-thread-br"

    fun parse(raw: String): DevicesInfo? {
        val root = try {
            JSONObject(raw)
        } catch (e: JSONException) {
            return null
        }

        val nodes = mutableListOf<ThreadNode>()
        val array = root.optJSONArray("nodes")
        if (array != null) {
            for (i in 0 until array.length()) {
                parseNode(array.optJSONObject(i))?.let { nodes.add(it) }
            }
        }

        return DevicesInfo(
            network = optString(root, "network"),
            panid = root.optInt("panid", UNAVAILABLE),
            channel = root.optInt("channel", UNAVAILABLE),
            role = optString(root, "role"),
            nodes = nodes,
        )
    }

    /**
     * Parses the UDP discovery reply (PROTOCOL.md): the HTTP port announced by a border
     * router, or null when the datagram did not come from one (other device id, bad JSON,
     * unusable port).
     */
    fun parseDiscovery(raw: String): Int? {
        val root = try {
            JSONObject(raw)
        } catch (e: JSONException) {
            return null
        }
        if (optString(root, "device") != BORDER_ROUTER_DEVICE) return null
        val port = root.optInt("port", -1)
        return if (port in 1..65535) port else null
    }

    private fun parseNode(obj: JSONObject?): ThreadNode? {
        if (obj == null) return null
        val extaddr = optString(obj, "extaddr")
        val name = optString(obj, "name").ifEmpty { fallbackName(extaddr) }
        return ThreadNode(
            name = name,
            role = optString(obj, "role"),
            rloc16 = optString(obj, "rloc16"),
            extaddr = extaddr,
        )
    }

    /** PROTOCOL.md: devices without a reported name use `node-<last 4 of extaddr>`. */
    fun fallbackName(extaddr: String): String =
        if (extaddr.length >= 4) "node-" + extaddr.takeLast(4) else "node-????"

    private fun optString(obj: JSONObject, key: String): String {
        val value = obj.optString(key, "")
        return if (value == "null" || value == JSONObject.NULL.toString()) "" else value
    }
}
