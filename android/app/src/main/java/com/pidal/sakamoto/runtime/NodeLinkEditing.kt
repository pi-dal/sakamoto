package com.pidal.sakamoto.runtime

import io.nekohasekai.mobilecore.Mobilecore
import org.json.JSONObject

object NodeLinkEditing {
    data class Endpoint(val remark: String, val server: String, val port: Int?)

    internal interface Bridge {
        fun inspectNodeLinkJSON(raw: String): String
        fun updateNodeLink(raw: String, remark: String, server: String, port: Long): String
    }

    internal var bridge: Bridge = object : Bridge {
        override fun inspectNodeLinkJSON(raw: String): String =
            Mobilecore.inspectNodeLinkJSON(raw)

        override fun updateNodeLink(raw: String, remark: String, server: String, port: Long): String =
            Mobilecore.updateNodeLink(raw, remark, server, port)
    }

    fun endpoint(raw: String): Endpoint {
        val obj = JSONObject(bridge.inspectNodeLinkJSON(raw))
        val port = if (obj.optBoolean("has_port", false)) obj.getInt("port") else null
        return Endpoint(obj.optString("remark"), obj.optString("server"), port)
    }

    fun update(raw: String, remark: String, server: String, port: Int?): String {
        require(port == null || port in 1..65535) { "Port must be 1–65535" }
        return bridge.updateNodeLink(raw, remark, server, (port ?: 0).toLong())
    }
}
