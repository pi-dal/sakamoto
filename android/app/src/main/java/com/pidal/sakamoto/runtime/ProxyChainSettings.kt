package com.pidal.sakamoto.runtime

import io.nekohasekai.mobilecore.Mobilecore
import org.json.JSONObject

/** Profile-owned chain intent. The saved base keeps its original groups and credentials. */
data class ProxyChainSettings(val enabled: Boolean = false, val upstream: String = "MainProxy", val exit: String = "") {
    fun json(): JSONObject = JSONObject().put("enabled", enabled).put("upstream", upstream).put("exit", exit)

    fun applying(content: String): String =
        if (!enabled) content else bridge.applyProxyChainJSON(content, upstream, exit)

    companion object {
        internal interface Bridge {
            fun importedProxyChainJSON(configJSON: String): String
            fun unchainConfigJSON(configJSON: String): String
            fun applyProxyChainJSON(configJSON: String, upstream: String, exit: String): String
        }

        internal var bridge: Bridge = object : Bridge {
            override fun importedProxyChainJSON(configJSON: String): String =
                Mobilecore.importedProxyChainJSON(configJSON)

            override fun unchainConfigJSON(configJSON: String): String =
                Mobilecore.unchainConfigJSON(configJSON)

            override fun applyProxyChainJSON(configJSON: String, upstream: String, exit: String): String =
                Mobilecore.applyProxyChainJSON(configJSON, upstream, exit)
        }

        fun decode(row: JSONObject?): ProxyChainSettings? = row?.let {
            ProxyChainSettings(it.optBoolean("enabled"), it.optString("upstream", "MainProxy"), it.optString("exit"))
        }

        fun imported(content: String): ProxyChainSettings? {
            if (content.isBlank()) return null
            val raw = bridge.importedProxyChainJSON(content)
            if (raw.isBlank()) return null
            return decode(JSONObject(raw))
        }

        fun unchained(content: String): String =
            if (content.isBlank()) content else bridge.unchainConfigJSON(content)
    }
}
