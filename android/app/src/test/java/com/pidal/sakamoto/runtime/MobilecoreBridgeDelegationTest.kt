package com.pidal.sakamoto.runtime

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class MobilecoreBridgeDelegationTest {

    private lateinit var originalChainBridge: ProxyChainSettings.Companion.Bridge
    private lateinit var originalNodeBridge: NodeLinkEditing.Bridge
    private lateinit var originalGroupBridge: ConfigEdits.GroupSelectionBridge

    @Before
    fun setUp() {
        originalChainBridge = ProxyChainSettings.bridge
        originalNodeBridge = NodeLinkEditing.bridge
        originalGroupBridge = ConfigEdits.groupSelectionBridge
    }

    @After
    fun tearDown() {
        ProxyChainSettings.bridge = originalChainBridge
        NodeLinkEditing.bridge = originalNodeBridge
        ConfigEdits.groupSelectionBridge = originalGroupBridge
    }

    @Test
    fun proxyChainSettingsDelegatesImportedUnchainedAndApplyingToBridge() {
        val calls = mutableListOf<String>()
        ProxyChainSettings.bridge = object : ProxyChainSettings.Companion.Bridge {
            override fun importedProxyChainJSON(configJSON: String): String {
                calls += "imported"
                return if (configJSON.contains("chained")) """{"enabled":true,"upstream":"MainProxy","exit":"Landing"}""" else ""
            }

            override fun unchainConfigJSON(configJSON: String): String {
                calls += "unchain"
                return """{"unchained":true}"""
            }

            override fun applyProxyChainJSON(configJSON: String, upstream: String, exit: String): String {
                calls += "apply:$upstream->$exit"
                if (exit == "Missing") error("choose an existing upstream and leaf proxy exit for the proxy chain")
                return """{"applied":"$exit","upstream":"$upstream"}"""
            }
        }

        assertNull(ProxyChainSettings.imported("""{"plain":true}"""))
        assertEquals(
            ProxyChainSettings(enabled = true, upstream = "MainProxy", exit = "Landing"),
            ProxyChainSettings.imported("""{"chained":true}"""),
        )
        assertEquals("""{"unchained":true}""", ProxyChainSettings.unchained("""{"chained":true}"""))

        val disabled = ProxyChainSettings(enabled = false, upstream = "MainProxy", exit = "Landing")
        assertEquals("""{"base":true}""", disabled.applying("""{"base":true}"""))

        val enabled = ProxyChainSettings(enabled = true, upstream = "MainProxy", exit = "Landing")
        assertEquals("""{"applied":"Landing","upstream":"MainProxy"}""", enabled.applying("""{"base":true}"""))

        var threw = false
        try {
            ProxyChainSettings(enabled = true, upstream = "MainProxy", exit = "Missing").applying("""{"base":true}""")
        } catch (_: IllegalStateException) {
            threw = true
        }
        assertTrue(threw)
        assertEquals(listOf("imported", "imported", "unchain", "apply:MainProxy->Landing", "apply:MainProxy->Missing"), calls)
    }

    @Test
    fun nodeLinkEditingDelegatesInspectAndUpdateAndValidatesPortBounds() {
        val updatePorts = mutableListOf<Long>()
        NodeLinkEditing.bridge = object : NodeLinkEditing.Bridge {
            override fun inspectNodeLinkJSON(raw: String): String = when {
                raw.contains("mport=") -> """{"remark":"RangeNode","server":"192.0.2.10","port":0,"has_port":false}"""
                else -> """{"remark":"Relay","server":"198.51.100.1","port":8443,"has_port":true}"""
            }

            override fun updateNodeLink(raw: String, remark: String, server: String, port: Long): String {
                updatePorts += port
                return "vless://00000000-0000-0000-0000-000000000001@$server:${if (port > 0) port else 443}#$remark"
            }
        }

        assertEquals(
            NodeLinkEditing.Endpoint("Relay", "198.51.100.1", 8443),
            NodeLinkEditing.endpoint("vless://00000000-0000-0000-0000-000000000001@198.51.100.1:8443#Relay"),
        )
        assertEquals(
            NodeLinkEditing.Endpoint("RangeNode", "192.0.2.10", null),
            NodeLinkEditing.endpoint("hysteria2://pass@192.0.2.10:443?mport=20000-30000#RangeNode"),
        )

        val updatedWithPort = NodeLinkEditing.update("vless://fixture", "NewName", "203.0.113.1", 9443)
        assertEquals("vless://00000000-0000-0000-0000-000000000001@203.0.113.1:9443#NewName", updatedWithPort)

        NodeLinkEditing.update("hysteria2://fixture", "KeepPort", "192.0.2.10", null)
        assertEquals(listOf(9443L, 0L), updatePorts)

        for (badPort in listOf(0, -1, 65536)) {
            var rejected = false
            try {
                NodeLinkEditing.update("vless://fixture", "Bad", "192.0.2.1", badPort)
            } catch (_: IllegalArgumentException) {
                rejected = true
            }
            assertTrue("Port $badPort must be rejected before bridge call", rejected)
        }
        assertEquals(2, updatePorts.size)
    }

    @Test
    fun configEditsGroupDefaultDelegatesToMobilecoreBridge() {
        val calls = mutableListOf<Triple<String, String, String>>()
        ConfigEdits.groupSelectionBridge = object : ConfigEdits.GroupSelectionBridge {
            override fun applyGroupSelectionJSON(configJSON: String, groupTag: String, selectedTag: String): String {
                calls += Triple(configJSON, groupTag, selectedTag)
                if (groupTag == "Auto") error("automatic groups choose by latency")
                return """{"selected":"$selectedTag"}"""
            }
        }

        assertEquals("""{"selected":"NodeB"}""", ConfigEdits.groupDefault("""{"base":true}""", "MainProxy", "NodeB"))

        var threw = false
        try {
            ConfigEdits.groupDefault("""{"base":true}""", "Auto", "NodeB")
        } catch (_: IllegalStateException) {
            threw = true
        }
        assertTrue(threw)
        assertEquals(2, calls.size)
    }
}
